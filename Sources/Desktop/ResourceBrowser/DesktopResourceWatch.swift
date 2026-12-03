import Darwin
import Foundation

struct DesktopWatchSource: Sendable {
    let request: DesktopListRequest

    init?(_ request: DesktopListRequest) {
        // The metadata-only Secret reader and owner-filtered lists keep their existing polling.
        guard request.kind != .secrets, request.owner == nil else { return nil }
        self.request = request
    }

    func path(resourceVersion: String? = nil) -> String {
        let kind = request.kind
        var components = URLComponents()
        var version = kind == .horizontalpodautoscalers ? "v2" : "v1"
        var resourceName = kind.rawValue
        if case .discovered(let resource) = kind {
            version = resource.version
            resourceName = resource.name
        }
        let api = kind.apiGroup.isEmpty ? "/api/" + version : "/apis/" + kind.apiGroup + "/" + version
        var namespace = ""
        if !kind.clusterScoped, case .named(let name) = request.namespace { namespace = "/namespaces/" + name }
        components.path = api + namespace + "/" + resourceName
        var query: [URLQueryItem] = []
        if !request.selector.isEmpty { query.append(.init(name: "labelSelector", value: request.selector)) }
        if let resourceVersion {
            query += [.init(name: "watch", value: "true"), .init(name: "resourceVersion", value: resourceVersion),
                      .init(name: "allowWatchBookmarks", value: "true"), .init(name: "timeoutSeconds", value: "45")]
        }
        if !query.isEmpty { components.queryItems = query }
        return components.string ?? components.path
    }

    func snapshot() async throws -> (rows: [DesktopResourceRow], version: String) {
        let command = request.connection.command(["get", "--raw", path()], requestTimeout: "30s")
        let data = try await DesktopResourceReader.read(command, timeout: 35, outputLimit: 64 * 1024 * 1024)
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = document["metadata"] as? [String: Any],
              let version = metadata["resourceVersion"] as? String, !version.isEmpty else {
            throw DesktopReadError(studioText("集群返回了无法识别的资源列表。"))
        }
        let rows = try DesktopResourceRow.decode(data, kind: request.kind)
        guard rows.allSatisfy(matchesNamespace) else { throw ResourceMutationFailure.changedScope }
        return (rows, version)
    }

    enum Event {
        case upsert(DesktopResourceRow), delete(DesktopResourceRow), bookmark
    }

    func event(_ line: Data) throws -> Event {
        guard let event = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let object = event["object"] as? [String: Any], let type = event["type"] as? String else {
            throw DesktopReadError(studioText("无法读取 Watch 事件。"))
        }
        if type == "ERROR" {
            throw DesktopReadError(object["message"] as? String ?? studioText("Watch 连接已中断。"))
        }
        if type == "BOOKMARK" { return .bookmark }
        guard ["ADDED", "MODIFIED", "DELETED"].contains(type),
              let row = DesktopResourceRow(kind: request.kind, object: object), row.reference.uid != nil,
              matchesNamespace(row) else { throw DesktopReadError(studioText("无法读取 Watch 事件。")) }
        return type == "DELETED" ? .delete(row) : .upsert(row)
    }

    func subscribe(version: String) throws -> DesktopWatchSubscription {
        // Start from the list snapshot so the watch can deliver changes between the two requests.
        let command = request.connection.command(["get", "--raw", path(resourceVersion: version)], requestTimeout: "55s")
        return try WatchProcess.lines(command)
    }

    private func matchesNamespace(_ row: DesktopResourceRow) -> Bool {
        if request.kind.clusterScoped { return row.namespace.isEmpty }
        if case .named(let expected) = request.namespace { return row.namespace == expected }
        return KubernetesResourceKind.validNamespace(row.namespace)
    }
}

final class DesktopWatchSubscription: Sendable {
    let events: AsyncThrowingStream<Data, Error>
    private let cancel: @Sendable () -> Void

    init(events: AsyncThrowingStream<Data, Error>, cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.cancel = cancel
    }

    func stop() { cancel() }
}

private enum WatchProcess {
    static func lines(_ command: Command) throws -> DesktopWatchSubscription {
        let pipe = Pipe()
        let errors = Pipe()
        let process = CommandRunner.makeProcess(command)
        process.standardOutput = pipe
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let group = getpgid(pid) == pid ? pid : nil
        let stop: @Sendable () -> Void = {
            guard process.isRunning else { return }
            if let group { kill(-group, SIGTERM) } else { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(group.map { -$0 } ?? pid, SIGKILL) }
            }
        }
        let events = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(256)) { output in
            output.onTermination = { _ in stop() }
            let diagnostic = Task.detached {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        var data = Data()
                        while true {
                            let chunk = errors.fileHandleForReading.availableData
                            if chunk.isEmpty { break }
                            data.append(chunk.prefix(max(0, 8_192 - data.count)))
                        }
                        continuation.resume(returning: String(decoding: data, as: UTF8.self).trimmed)
                    }
                }
            }
            DispatchQueue.global(qos: .utility).async {
                do {
                    var buffer = Data()
                    while true {
                        let chunk = pipe.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        buffer.append(chunk)
                        while let end = buffer.firstIndex(of: 10) {
                            let line = Data(buffer[..<end])
                            buffer.removeSubrange(...end)
                            if !line.isEmpty { try send(line, to: output) }
                        }
                        guard buffer.count <= 8 * 1024 * 1024 else {
                            throw DesktopReadError(studioText("集群响应过大"))
                        }
                    }
                    if !buffer.isEmpty { try send(buffer, to: output) }
                    process.waitUntilExit()
                    if process.terminationStatus != 0 {
                        Task {
                            let message = await diagnostic.value
                            output.finish(throwing: DesktopReadError(message.isEmpty ? studioText("Watch 连接已中断。") : message))
                        }
                    } else {
                        output.finish()
                    }
                } catch { output.finish(throwing: error) }
            }
        }
        return DesktopWatchSubscription(events: events, cancel: stop)
    }

    private static func send(_ line: Data, to output: AsyncThrowingStream<Data, Error>.Continuation) throws {
        switch output.yield(line) {
        case .enqueued: return
        case .dropped: throw DesktopReadError(studioText("Watch 更新过快，正在重新读取资源。"))
        case .terminated: throw CancellationError()
        @unknown default: throw CancellationError()
        }
    }
}
