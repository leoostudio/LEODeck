import Darwin
import Foundation
import os

struct DesktopWatchSource: Sendable {
    let request: DesktopListRequest

    init?(_ request: DesktopListRequest) {
        // The metadata-only Secret reader and owner-filtered lists keep their existing polling.
        let scope = request.kind.inventoryNamespace(request.namespace)
        guard scope.configuredNames == nil, request.kind != .secrets, request.owner == nil,
              !request.includesBatchResources else { return nil }
        self.request = request
    }

    func path(resourceVersion: String? = nil) -> String {
        let kind = request.kind
        var components = URLComponents()
        let api = kind.apiGroup.isEmpty ? "/api/" + kind.apiVersion : "/apis/" + kind.apiGroup + "/" + kind.apiVersion
        var namespace = ""
        if !kind.clusterScoped, case .named(let name) = request.namespace { namespace = "/namespaces/" + name }
        components.path = api + namespace + "/" + kind.resourcePlural
        var query: [URLQueryItem] = []
        if !request.selector.isEmpty { query.append(.init(name: "labelSelector", value: request.selector)) }
        if let resourceVersion {
            query += [.init(name: "watch", value: "true"), .init(name: "resourceVersion", value: resourceVersion),
                      .init(name: "allowWatchBookmarks", value: "true"), .init(name: "timeoutSeconds", value: "45")]
        }
        if !query.isEmpty {
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.string ?? components.path
    }

    func snapshot() async throws -> (rows: [DesktopResourceRow], version: String) {
        let scope = request.kind.clusterScoped ? CommandHistory.Scope.cluster : .from(arguments: request.namespace.listArguments)
        let command = request.connection.command(["get", "--raw", path()], requestTimeout: "30s",
            historyScope: scope, historyResource: request.kind.rawValue)
        let data = try await DesktopResourceReader.read(command, timeout: 35, outputLimit: 64 * 1024 * 1024)
        let list = try DesktopResourceRow.decodeList(data, kind: request.kind)
        guard let version = list.version else {
            throw DesktopReadError(studioText("集群返回了无法识别的资源列表。"))
        }
        guard list.rows.allSatisfy(matchesNamespace) else { throw ResourceMutationFailure.changedScope }
        return (list.rows, version)
    }

    struct Event: Sendable {
        enum Change: Sendable {
            case upsert(DesktopResourceRow), delete(DesktopResourceRow), bookmark
        }

        let change: Change
        let version: String
    }

    func event(_ line: Data) throws -> Event {
        guard let event = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw DesktopReadError(studioText("无法读取 Watch 事件。"))
        }
        if event["kind"] as? String == "Status" { throw DesktopWatchFailure.status(event) }
        guard let object = event["object"] as? [String: Any], let type = event["type"] as? String else {
            throw DesktopReadError(studioText("无法读取 Watch 事件。"))
        }
        if type == "ERROR" { throw DesktopWatchFailure.status(object) }
        guard let version = Self.resourceVersion(in: object) else {
            throw DesktopReadError(studioText("无法读取 Watch 事件。"))
        }
        if type == "BOOKMARK" { return Event(change: .bookmark, version: version) }
        guard ["ADDED", "MODIFIED", "DELETED"].contains(type),
              let row = DesktopResourceRow(kind: request.kind, object: object), row.reference.uid != nil,
              matchesNamespace(row) else { throw DesktopReadError(studioText("无法读取 Watch 事件。")) }
        return Event(change: type == "DELETED" ? .delete(row) : .upsert(row), version: version)
    }

    func subscribe(version: String, deadline: Duration = .seconds(60)) throws -> DesktopWatchSubscription {
        let command = request.connection.command(["get", "--raw", path(resourceVersion: version)], requestTimeout: "55s")
        return try WatchProcess.events(command, deadline: deadline, decode: { try event($0) })
    }

    private static func resourceVersion(in object: [String: Any]) -> String? {
        guard let metadata = object["metadata"] as? [String: Any], let version = metadata["resourceVersion"] as? String,
              !version.isEmpty, version != "0" else { return nil }
        return version
    }

    private func matchesNamespace(_ row: DesktopResourceRow) -> Bool {
        if request.kind.clusterScoped { return row.namespace.isEmpty }
        if case .named(let expected) = request.namespace { return row.namespace == expected }
        return KubernetesResourceKind.validNamespace(row.namespace)
    }
}

enum DesktopWatchFailure: LocalizedError {
    case expired(String), disconnected(String), unavailable(String), accessDenied(DesktopAccessDenial, String)
    case overflow

    var errorDescription: String? {
        switch self {
        case .expired(let message), .disconnected(let message), .unavailable(let message), .accessDenied(_, let message): message
        case .overflow: studioText("Watch 更新过快，正在重新读取资源。")
        }
    }

    static func status(_ status: [String: Any]) -> Self {
        let message = status["message"] as? String ?? studioText("Watch 连接已中断。")
        let code = status["code"] as? Int
        let reason = status["reason"] as? String
        if code == 410 || reason == "Expired" || reason == "Gone" { return .expired(message) }
        if code == 401 || reason == "Unauthorized" { return .accessDenied(.unauthorized, message) }
        if code == 403 || reason == "Forbidden" { return .accessDenied(.forbidden, message) }
        if code == 504 || reason == "Timeout" || reason == "ServerTimeout" { return .disconnected(message) }
        return .unavailable(message)
    }

    static func command(_ message: String) -> Self {
        // kubectl renders an HTTP failure before the stream opens as a diagnostic on stderr.
        let lower = message.lowercased()
        if ["error from server (gone)", "error from server (expired)", "410 gone", "410 (gone)", "http 410",
            "status code 410", "too old resource version"]
            .contains(where: lower.contains) { return .expired(message) }
        if let denial = DesktopAccessDenial(diagnostic: message) { return .accessDenied(denial, message) }
        if lower == "eof" || lower.hasSuffix(": eof") ||
            ["unexpected eof", "connection reset", "connection refused", "broken pipe", "connection lost", "i/o timeout",
             "context deadline exceeded", "client.timeout exceeded", "transport is closing", "stream error:"]
            .contains(where: lower.contains) { return .disconnected(message) }
        return .unavailable(message.isEmpty ? studioText("Watch 连接已中断。") : message)
    }
}

final class DesktopWatchSubscription: Sendable {
    let events: AsyncThrowingStream<DesktopWatchSource.Event, Error>
    private let cancel: @Sendable () -> Void
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let invalidation: OSAllocatedUnfairLock<DesktopWatchFailure?>

    init(events: AsyncThrowingStream<DesktopWatchSource.Event, Error>,
         invalidation: OSAllocatedUnfairLock<DesktopWatchFailure?>,
         cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.invalidation = invalidation
        self.cancel = cancel
    }

    deinit { stop() }

    var isStopped: Bool { stopped.withLock { $0 } }
    var invalidatingFailure: DesktopWatchFailure? { invalidation.withLock { $0 } }

    func stop() {
        let shouldCancel = stopped.withLock { stopped in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldCancel { cancel() }
    }
}

private enum WatchProcess {
    static func events(_ command: Command, deadline: Duration,
                       decode: @escaping @Sendable (Data) throws -> DesktopWatchSource.Event) throws -> DesktopWatchSubscription {
        let pipe = Pipe()
        let errors = Pipe()
        let process = CommandRunner.makeProcess(command)
        process.standardOutput = pipe
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let lifetime = CommandRunner.ProcessLifetime()
        try lifetime.start(process)
        let (events, output) = AsyncThrowingStream<DesktopWatchSource.Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let invalidation = OSAllocatedUnfairLock<DesktopWatchFailure?>(initialState: nil)
        let finish: @Sendable (Error) -> Void = { error in
            // AsyncThrowingStream can deliver already-buffered events before surfacing the error.
            if let failure = error as? DesktopWatchFailure {
                switch failure {
                case .accessDenied, .overflow: invalidation.withLock { $0 = failure }
                default: break
                }
            }
            output.finish(throwing: error)
        }
        let timeout = Task.detached {
            do { try await Task.sleep(for: deadline) } catch { return }
            finish(DesktopWatchFailure.disconnected(studioText("Watch 连接已中断。")))
        }
        output.onTermination = { _ in
            timeout.cancel()
            lifetime.cancel()
        }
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
            func send(_ line: Data) throws {
                switch output.yield(try decode(line)) {
                case .enqueued: return
                case .dropped: throw DesktopWatchFailure.overflow
                case .terminated: throw CancellationError()
                @unknown default: throw CancellationError()
                }
            }
            do {
                let remainder = try readLines(pipe.fileHandleForReading, send: send)
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    // The leader may have exited while a descendant still holds stderr open.
                    lifetime.cancel()
                    Task {
                        let message = await diagnostic.value
                        finish(DesktopWatchFailure.command(message))
                        lifetime.finish()
                    }
                } else {
                    if !remainder.isEmpty { try send(remainder) }
                    output.finish()
                    lifetime.finish()
                }
            } catch {
                finish(error)
                lifetime.cancel()
                process.waitUntilExit()
                lifetime.finish()
            }
        }
        return DesktopWatchSubscription(events: events, invalidation: invalidation) {
            lifetime.cancel()
            output.finish()
        }
    }

    private static func readLines(_ handle: FileHandle, send: (Data) throws -> Void) throws -> Data {
        let limit = 8 * 1024 * 1024
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            // One pipe read delivers available bytes while the Watch still has stdout open.
            let count = chunk.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count == 0 { return buffer }
            if count < 0 {
                let error = errno
                if error == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
            }
            // The retained prefix was already scanned. A large record can span
            // hundreds of pipe reads, so search only the newly received bytes.
            var unscanned = buffer.endIndex
            buffer.append(contentsOf: chunk.prefix(count))
            var start = buffer.startIndex
            while let end = buffer[unscanned...].firstIndex(of: 10) {
                guard buffer.distance(from: start, to: end) <= limit else {
                    throw DesktopReadError(studioText("集群响应过大"))
                }
                if start != end { try send(Data(buffer[start..<end])) }
                start = buffer.index(after: end)
                unscanned = start
            }
            if start != buffer.startIndex { buffer.removeSubrange(..<start) }
            guard buffer.count <= limit else { throw DesktopReadError(studioText("集群响应过大")) }
        }
    }
}
