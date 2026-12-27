import Combine
import Foundation

private struct BatchArchiveLocation: Codable, Hashable {
    let scope: DesktopContextKey
    let namespace: String
}

struct BatchLogRun: Codable, Identifiable {
    let id: UUID
    fileprivate let location: BatchArchiveLocation
    let jobUID: String
    let name: String
    let cronUID: String?
    let cronName: String?
    let manual: Bool
    let started: Date
    var ended: Date?
    var pinned = false
    var workload: String?
    var removed: Bool?
    var issue: String?
    var streams: [Stream] = []

    var namespace: String { location.namespace }
    var context: String { location.scope.context }

    // Streams are stored in discovery order. A later retry can sort before the first Pod by name.
    var preferredStream: Stream? {
        streams.last { $0.bytes > 0 } ?? streams.last
    }

    struct Stream: Codable, Identifiable {
        var id = UUID()
        let podUID: String
        let pod: String
        let container: String
        let attempt: Int
        var bytes: UInt64 = 0
        var state: State = .reading
        var issue: String?

        enum State: String, Codable { case reading, complete, interrupted }

        static var removedMessage: String { studioText("Pod 已被删除，已保留此前收到的日志。") }

        var podWasRemoved: Bool {
            issue == Self.removedMessage || issue?.localizedCaseInsensitiveContains("Error from server (NotFound): pods") == true
        }
    }

    var status: String {
        if ended == nil, !streams.contains(where: { $0.state == .interrupted }), issue == nil {
            return streams.isEmpty ? studioText("等待 Pod 日志") : studioText("采集中")
        }
        if issue != nil || streams.contains(where: { $0.state != .complete }) {
            return streams.contains(where: { $0.bytes > 0 }) ? studioText("部分日志") : studioText("未能归档日志")
        }
        return streams.contains(where: { $0.bytes > 0 }) ? studioText("已归档") : studioText("没有容器输出")
    }
}

private struct BatchArchiveRule: Codable, Hashable {
    let location: BatchArchiveLocation
    let uid: String
    let enabledAt: Date
}

private final class BatchArchiveDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var used: UInt64 = 0
    private var limit: UInt64 = 512 * 1024 * 1024

    func configure(used: UInt64? = nil, limit: UInt64) {
        lock.withLock {
            if let used { self.used = used }
            self.limit = limit
        }
    }

    func release(_ size: UInt64) { lock.withLock { used -= min(size, used) } }

    func close(_ file: FileHandle) {
        lock.withLock {
            try? file.synchronize()
            try? file.close()
        }
    }

    func append(_ data: Data, to file: FileHandle) throws {
        try lock.withLock {
            guard UInt64(data.count) <= limit - min(used, limit) else {
                throw DesktopReadError(studioText("本地归档已达到容量上限。"))
            }
            try file.write(contentsOf: data)
            used += UInt64(data.count)
        }
    }
}

@MainActor
final class BatchLogArchive: ObservableObject {
    private struct Index: Codable {
        var runs: [BatchLogRun] = []
        var rules: [BatchArchiveRule] = []
        var days = 14
        var capacityMiB = 512
    }

    private struct PodObservation {
        let row: DesktopResourceRow
        let deleted: Bool
        var received = Date()
    }

    private struct Capture {
        let run: UUID
        let stream: UUID
        let pod: DesktopResourceRow
        let container: PodResult.Container
        let previous: Bool
    }

    @Published private(set) var revision = 0
    @Published private(set) var issue: String?
    private(set) var issueIsPermissionDenied = false
    private var watchIssues: [BatchArchiveLocation: [DesktopResourceKind: String]] = [:]
    private var index = Index()
    private let directory: URL
    private let disk = BatchArchiveDisk()
    private var available = false
    private var connections: [DesktopContextKey: DesktopConnection] = [:]
    private var jobs: [BatchArchiveLocation: Task<Void, Never>] = [:]
    private var pods: [BatchArchiveLocation: Task<Void, Never>] = [:]
    private var observations: [BatchArchiveLocation: [String: PodObservation]] = [:]
    private var finishAfter: [UUID: Date] = [:]
    private var attempts: [UUID: Date] = [:]
    private var captures: [UUID: Task<Void, Never>] = [:]
    private var captureOwners: [UUID: UUID] = [:]
    private var scheduler: Task<Void, Never>?

    var canArchive: Bool { available }
    var bytes: UInt64 { index.runs.flatMap(\.streams).reduce(0) { $0 + $1.bytes } }
    var days: Int { index.days }
    var capacityMiB: Int { index.capacityMiB }

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("Batch Logs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
            } catch where Self.isMissingFile(error) {
                // The first launch starts without an index.
            }
            for run in index.runs.indices {
                for stream in index.runs[run].streams.indices {
                    let value = index.runs[run].streams[stream]
                    let url = logURL(index.runs[run].id, value.id)
                    index.runs[run].streams[stream].bytes = Self.size(url)
                    if value.state == .reading { index.runs[run].streams[stream].state = .interrupted }
                }
            }
            available = true
            disk.configure(used: bytes, limit: byteLimit)
            prune()
        } catch { recordIssue(error) }
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var byteLimit: UInt64 { UInt64(max(1, index.capacityMiB)) * 1024 * 1024 }

    private func runURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func logURL(_ run: UUID, _ stream: UUID) -> URL { runURL(run).appendingPathComponent(stream.uuidString + ".log") }

    private static func size(_ url: URL) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func fileErrorCode(_ error: Error?) -> CocoaError.Code? {
        guard let error else { return nil }
        let bridged = error as NSError
        guard bridged.domain == NSCocoaErrorDomain else { return nil }
        return CocoaError.Code(rawValue: bridged.code)
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let code = fileErrorCode(error)
        return code == .fileNoSuchFile || code == .fileReadNoSuchFile
    }

    private func persist() {
        do {
            try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
            recordIssue(nil)
        } catch { recordIssue(error) }
        revision += 1
    }

    private func recordIssue(_ error: Error?) {
        let code = Self.fileErrorCode(error)
        issueIsPermissionDenied = code == .fileReadNoPermission || code == .fileWriteNoPermission
        issue = error?.localizedDescription
    }

    func runs(scope: DesktopContextKey, namespace: DesktopNamespace) -> [BatchLogRun] {
        index.runs.filter { $0.location.scope == scope && namespace.contains($0.namespace) }.sorted { $0.started > $1.started }
    }

    func run(_ id: UUID) -> BatchLogRun? { index.runs.first { $0.id == id } }

    func run(for job: DesktopResourceReference, connection: DesktopConnection) -> BatchLogRun? {
        index.runs.first { $0.location == location(connection, job.namespace) && $0.jobUID == job.uid }
    }

    func history(for cron: DesktopResourceReference, connection: DesktopConnection) -> [BatchLogRun] {
        runs(scope: connection.environmentScope, namespace: .named(cron.namespace)).filter { $0.cronUID == cron.uid }
    }

    func trackingIssue(for cron: DesktopResourceReference, connection: DesktopConnection) -> String? {
        watchIssues[location(connection, cron.namespace)]?.values.first
    }

    func tracks(_ cron: DesktopResourceReference, connection: DesktopConnection) -> Bool {
        index.rules.contains { $0.location == location(connection, cron.namespace) && $0.uid == cron.uid }
    }

    func setTracking(_ enabled: Bool, cron: DesktopResourceReference, connection: DesktopConnection) {
        guard available, cron.kind == .cronjobs, let uid = cron.uid, !uid.isEmpty else { return }
        let location = location(connection, cron.namespace)
        let previous = index.rules
        index.rules.removeAll { $0.location == location && $0.uid == uid }
        if enabled {
            // Kubernetes Job creation timestamps have whole-second precision.
            let cutoff = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            index.rules.append(.init(location: location, uid: uid, enabledAt: cutoff))
        }
        persist()
        if issue != nil { index.rules = previous; return }
        connections[location.scope] = connection
        updateWatchers()
    }

    func updateConnections(_ current: [DesktopConnection]) {
        let updated = Dictionary(current.map { ($0.environmentScope, $0) }, uniquingKeysWith: { first, _ in first })
        for location in Array(jobs.keys) where updated[location.scope] != connections[location.scope] {
            stopWatching(location)
        }
        for (stream, owner) in captureOwners where run(owner).map({ updated[$0.location.scope] != connections[$0.location.scope] }) == true {
            captures[stream]?.cancel()
        }
        connections = updated
        updateWatchers()
    }

    func registerManualJob(_ job: DesktopResourceRow, cron: DesktopResourceReference, connection: DesktopConnection) {
        guard available, job.namespace == cron.namespace else { return }
        connections[connection.environmentScope] = connection
        register(job, cron: cron, manual: true, location: location(connection, job.namespace))
        updateWatchers()
    }

    func stop() {
        for location in Array(jobs.keys) { stopWatching(location) }
        for task in captures.values { task.cancel() }
        scheduler?.cancel()
        scheduler = nil
    }

    func setPolicy(days: Int, capacityMiB: Int) {
        guard available, [7, 14, 30].contains(days), [256, 512, 1024].contains(capacityMiB) else { return }
        index.days = days
        index.capacityMiB = capacityMiB
        disk.configure(limit: byteLimit)
        remove(cleanupCandidates(days: days, limit: byteLimit))
    }

    func cleanupCount(days: Int, capacityMiB: Int) -> Int {
        cleanupCandidates(days: days, limit: UInt64(capacityMiB) * 1024 * 1024).count
    }

    struct PolicyPreview {
        var recording = 0
        var pinned = 0
        var kept = 0
        var removable = 0
        var interrupted = 0
        var reclaimed: UInt64 = 0
        var remaining: UInt64 = 0
    }

    /// Plan with the same candidates as setPolicy, without touching files or the index.
    func policyPreview(days: Int, capacityMiB: Int) -> PolicyPreview {
        let candidates = Set(cleanupCandidates(days: days, limit: UInt64(capacityMiB) * 1024 * 1024))
        var preview = PolicyPreview()
        for run in index.runs {
            if run.issue != nil || run.streams.contains(where: { $0.state == .interrupted }) { preview.interrupted += 1 }
            if run.ended == nil { preview.recording += 1 }
            else if run.pinned { preview.pinned += 1 }
            else if candidates.contains(run.id) {
                preview.removable += 1
                preview.reclaimed += run.streams.reduce(0) { $0 + $1.bytes }
            } else { preview.kept += 1 }
        }
        preview.remaining = bytes - preview.reclaimed
        return preview
    }

    func pin(_ id: UUID) {
        guard let i = index.runs.firstIndex(where: { $0.id == id }) else { return }
        index.runs[i].pinned.toggle()
        persist()
    }

    func remove(_ ids: [UUID]) {
        guard available else { return }
        var removalError: Error?
        for id in ids where captureOwners.values.contains(id) == false {
            guard let i = index.runs.firstIndex(where: { $0.id == id && $0.ended != nil }) else { continue }
            do { try removeFiles(index.runs[i]) }
            catch { removalError = error; break }
            index.runs.remove(at: i)
            finishAfter[id] = nil
        }
        persist()
        if let removalError { recordIssue(removalError) }
    }

    func text(run: UUID, stream: UUID) throws -> String {
        do {
            return String(decoding: try Self.tail(logURL(run, stream), limit: 1024 * 1024), as: UTF8.self)
        } catch where Self.isMissingFile(error) {
            return ""
        }
    }

    func file(run: UUID, stream: UUID) -> URL { logURL(run, stream) }

    private func location(_ connection: DesktopConnection, _ namespace: String) -> BatchArchiveLocation {
        .init(scope: connection.environmentScope, namespace: namespace)
    }

    private func register(_ job: DesktopResourceRow, cron: DesktopResourceReference?, manual: Bool, location: BatchArchiveLocation) {
        guard let uid = job.reference.uid, !uid.isEmpty,
              !index.runs.contains(where: { $0.location == location && $0.jobUID == uid }) else { return }
        index.runs.append(.init(id: UUID(), location: location, jobUID: uid, name: job.name,
            cronUID: cron?.uid, cronName: cron?.name, manual: manual,
            started: DesktopCronJobTiming.timestamp(job.created) ?? .now, workload: job.batchStatus?.rawValue))
        persist()
    }

    private func updateWatchers() {
        guard available else { return }
        let needed = Set(index.rules.map(\.location) + index.runs.filter { $0.ended == nil }.map(\.location))
            .filter { connections[$0.scope] != nil }
        for location in Array(jobs.keys) where !needed.contains(location) { stopWatching(location) }
        for location in needed where jobs[location] == nil {
            guard let connection = connections[location.scope] else { continue }
            jobs[location] = watch(.jobs, location: location, connection: connection)
            pods[location] = watch(.pods, location: location, connection: connection)
        }
        if !needed.isEmpty, scheduler == nil {
            scheduler = Task { [weak self] in
                while !Task.isCancelled {
                    guard self?.jobs.isEmpty == false else { self?.scheduler = nil; return }
                    self?.reconcile()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private func stopWatching(_ location: BatchArchiveLocation) {
        jobs.removeValue(forKey: location)?.cancel()
        pods.removeValue(forKey: location)?.cancel()
        observations[location] = nil
        watchIssues[location] = nil
    }

    private func watch(_ kind: DesktopResourceKind, location: BatchArchiveLocation, connection: DesktopConnection) -> Task<Void, Never> {
        Task { [weak self] in
            let request = DesktopListRequest(connection: connection, namespace: .named(location.namespace),
                                             kind: kind, selector: "", owner: nil)
            guard let source = DesktopWatchSource(request) else { return }
            var version: String?
            while !Task.isCancelled {
                do {
                    if version == nil {
                        let snapshot = try await CommandHistory.$source.withValue(.backgroundRefresh) {
                            try await source.snapshot()
                        }
                        try Task.checkCancellation()
                        self?.receiveSnapshot(snapshot.rows, kind: kind, location: location)
                        version = snapshot.version
                    }
                    guard let cursor = version else { return }
                    let feed = try source.subscribe(version: cursor)
                    defer { feed.stop() }
                    for try await event in feed.events {
                        try Task.checkCancellation()
                        if let failure = feed.invalidatingFailure { throw failure }
                        self?.receive(event.change, kind: kind, location: location)
                        self?.setWatchIssue(nil, kind: kind, location: location)
                        version = event.version
                    }
                    self?.setWatchIssue(nil, kind: kind, location: location)
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled else { return }
                    self?.setWatchIssue(error.localizedDescription, kind: kind, location: location)
                    if let failure = error as? DesktopWatchFailure, case .disconnected = failure {
                        // Retain the cursor across a transport interruption.
                    } else { version = nil }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
    }

    private func setWatchIssue(_ issue: String?, kind: DesktopResourceKind, location: BatchArchiveLocation) {
        guard watchIssues[location]?[kind] != issue else { return }
        watchIssues[location, default: [:]][kind] = issue
        revision += 1
    }

    private func receiveSnapshot(_ rows: [DesktopResourceRow], kind: DesktopResourceKind, location: BatchArchiveLocation) {
        if kind == .pods {
            let present = Set(rows.compactMap { $0.reference.uid })
            for (uid, pod) in observations[location] ?? [:] where !present.contains(uid) {
                observations[location]?[uid] = .init(row: pod.row, deleted: true)
            }
        }
        for row in rows { receive(.upsert(row), kind: kind, location: location) }
        if kind == .jobs {
            let present = Set(rows.compactMap { $0.reference.uid })
            var changed = false
            for i in index.runs.indices where index.runs[i].location == location && !present.contains(index.runs[i].jobUID) {
                if index.runs[i].ended == nil {
                    markEnding(index.runs[i].id)
                } else if index.runs[i].removed != true {
                    index.runs[i].removed = true
                    changed = true
                }
            }
            if changed { persist() }
        }
        setWatchIssue(nil, kind: kind, location: location)
    }

    private func receive(_ change: DesktopWatchSource.Event.Change, kind: DesktopResourceKind, location: BatchArchiveLocation) {
        let row: DesktopResourceRow
        let deleted: Bool
        switch change {
        case .upsert(let item): row = item; deleted = false
        case .delete(let item): row = item; deleted = true
        case .bookmark: return
        }
        guard let uid = row.reference.uid else { return }
        if kind == .pods {
            guard row.controllerOwner?.kind == .jobs else { return }
            observations[location, default: [:]][uid] = .init(row: row, deleted: deleted)
            return
        }
        if let cron = row.cronJobOwner, let created = DesktopCronJobTiming.timestamp(row.created),
           let rule = index.rules.first(where: { $0.location == location && $0.uid == cron.uid }),
           created >= rule.enabledAt {
            register(row, cron: cron, manual: row.annotations["cronjob.kubernetes.io/instantiate"] == "manual", location: location)
        }
        guard let i = index.runs.firstIndex(where: { $0.location == location && $0.jobUID == uid }) else { return }
        let changed = index.runs[i].workload != row.batchStatus?.rawValue || (deleted && index.runs[i].removed != true)
        if changed {
            index.runs[i].workload = row.batchStatus?.rawValue
            if deleted { index.runs[i].removed = true }
            persist()
        }
        guard index.runs[i].ended == nil else { return }
        if deleted || row.batchStatus == .failed || row.batchStatus == .succeeded { markEnding(index.runs[i].id) }
        else { finishAfter[index.runs[i].id] = nil }
    }

    private func markEnding(_ id: UUID) {
        if finishAfter[id] == nil { finishAfter[id] = .now.addingTimeInterval(15) }
    }

    private func reconcile() {
        prune()
        let now = Date()
        let recent = now.addingTimeInterval(-120)
        for location in observations.keys {
            observations[location] = observations[location]?.filter { !$0.value.deleted || $0.value.received >= recent }
        }
        for i in index.runs.indices where index.runs[i].ended == nil {
            let run = index.runs[i]
            guard let connection = connections[run.location.scope] else { continue }
            if let deadline = finishAfter[run.id], deadline <= now {
                let active = captureOwners.filter { $0.value == run.id }
                if !active.isEmpty {
                    for stream in active.keys { captures[stream]?.cancel() }
                    continue
                }
                index.runs[i].ended = now
                if index.runs[i].streams.isEmpty { index.runs[i].issue = studioText("任务结束前未发现可读取日志的容器。") }
                finishAfter[run.id] = nil
                for stream in run.streams { attempts[stream.id] = nil }
                persist()
                continue
            }
            let entries = observations[run.location]?.values.filter { $0.row.controllerOwner?.uid == run.jobUID } ?? []
            for pod in entries.sorted(by: { $0.deleted && !$1.deleted }) {
                schedule(pod, runIndex: i, connection: connection, now: now)
            }
        }
        updateWatchers()
    }

    private func schedule(_ pod: PodObservation, runIndex: Int, connection: DesktopConnection, now: Date) {
        guard let uid = pod.row.reference.uid, let details = pod.row.pod else { return }
        for container in details.containers {
            let canRead = container.isRunning || container.health?.state == "Terminated"
            if container.restarts > 0, container.termination != nil || canRead {
                scheduleStream(pod, uid: uid, container: container, previous: true, runIndex: runIndex, connection: connection, now: now)
            }
            if canRead {
                scheduleStream(pod, uid: uid, container: container, previous: false, runIndex: runIndex, connection: connection, now: now)
            }
        }
    }

    private func scheduleStream(_ pod: PodObservation, uid: String, container: PodResult.Container, previous: Bool,
                                runIndex: Int, connection: DesktopConnection, now: Date) {
        let runID = index.runs[runIndex].id
        let number = container.restarts - (previous ? 1 : 0)
        let streams = index.runs[runIndex].streams
        let stream: BatchLogRun.Stream
        if let existing = streams.first(where: { $0.podUID == uid && $0.container == container.name && $0.attempt == number }) {
            stream = existing
        } else {
            stream = .init(podUID: uid, pod: pod.row.name, container: container.name, attempt: number)
            index.runs[runIndex].streams.append(stream)
            persist()
        }
        guard stream.state != .complete, captures[stream.id] == nil else { return }
        if pod.deleted {
            updateStream(runID, stream.id, state: .interrupted, issue: BatchLogRun.Stream.removedMessage)
            return
        }
        guard captures.count < 12, attempts[stream.id].map({ $0 <= now }) ?? true else { return }
        attempts[stream.id] = now.addingTimeInterval(4)
        let capture = Capture(run: runID, stream: stream.id, pod: pod.row, container: container, previous: previous)
        captureOwners[stream.id] = runID
        captures[stream.id] = Task { [weak self] in await self?.collect(capture, connection: connection) }
    }

    private func updateStream(_ run: UUID, _ stream: UUID, state: BatchLogRun.Stream.State, issue: String?) {
        guard let i = index.runs.firstIndex(where: { $0.id == run }),
              let j = index.runs[i].streams.firstIndex(where: { $0.id == stream }) else { return }
        let previous = index.runs[i].streams[j]
        let location = index.runs[i].location
        let wasDeleted = observations[location]?[previous.podUID]?.deleted == true
        let issue = state == .interrupted && wasDeleted ? BatchLogRun.Stream.removedMessage : issue
        let bytes = Self.size(logURL(run, stream))
        guard previous.bytes != bytes || previous.state != state || previous.issue != issue else { return }
        index.runs[i].streams[j].bytes = bytes
        index.runs[i].streams[j].state = state
        index.runs[i].streams[j].issue = issue
        if previous.state != state || previous.issue != issue { persist() }
        else { revision += 1 }
    }

    private func collect(_ capture: Capture, connection: DesktopConnection) async {
        defer {
            captures[capture.stream] = nil
            captureOwners[capture.stream] = nil
        }
        do {
            let pod = try await DesktopResourceReader.row(capture.pod.reference, in: connection)
            try Task.checkCancellation()
            guard pod.reference == capture.pod.reference,
                  let container = pod.pod?.containers.first(where: { $0.name == capture.container.name }),
                  container.restarts == capture.container.restarts else {
                throw DesktopReadError(studioText("Pod 或容器实例已经更换。"))
            }
            let terminated = capture.previous || container.health?.state == "Terminated"
            guard terminated || container.isRunning else {
                throw DesktopReadError(studioText("容器当前无法读取日志。"))
            }
            let fileURL = logURL(capture.run, capture.stream)
            try FileManager.default.createDirectory(at: runURL(capture.run), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if !FileManager.default.fileExists(atPath: fileURL.path),
               !FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
                throw CocoaError(.fileWriteUnknown)
            }
            let saved = try Self.tail(fileURL, limit: 512 * 1024)
            let complete = saved.lastIndex(of: 10).map { saved.prefix(through: $0) } ?? Data()
            let lastLine = complete.dropLast().split(separator: 10).last
            let timestamp = lastLine?.split(separator: 32, maxSplits: 1).first.map { String(decoding: $0, as: UTF8.self) }
            let since = timestamp.flatMap { DesktopCronJobTiming.timestamp($0) == nil ? nil : $0 }
            let disk = self.disk
            let file = try FileHandle(forWritingTo: fileURL)
            defer { disk.close(file) }
            _ = try file.seekToEnd()
            // Preserve an incomplete final record already on disk if an earlier stream disconnected mid-line.
            if !saved.isEmpty, saved.last != 10 { try disk.append(Data([10]), to: file) }
            var arguments = ["logs", "pod/" + pod.name, "--container", container.name, "--timestamps=true"]
            if let since { arguments.append("--since-time=" + since) }
            if capture.previous { arguments.append("--previous=true") }
            if !terminated { arguments.append("--follow=true") }
            let command = connection.command(arguments, namespace: DesktopNamespace.named(pod.namespace).listArguments,
                                             requestTimeout: terminated ? "15s" : "120s")
            let stream = try CommandLogProcess(command, removingReplayOf: since == nil ? "" : String(decoding: complete, as: UTF8.self),
                                               archiveOutput: { try disk.append($0, to: file) })
            defer { stream.stop() }
            // Do not overwrite an interruption while a retry is still negotiating its connection.
            var lastBytes = Self.size(fileURL)
            var logRevision = -1
            while true {
                try Task.checkCancellation()
                if let (next, snapshot) = stream.snapshot(after: logRevision) {
                    logRevision = next
                    if let issue = snapshot.archiveError { throw DesktopReadError(issue) }
                    if let status = snapshot.status {
                        if status == 0, terminated {
                            updateStream(capture.run, capture.stream, state: .complete, issue: nil)
                        } else {
                            let issue = snapshot.stderr.trimmed
                            updateStream(capture.run, capture.stream, state: .interrupted,
                                         issue: issue.isEmpty ? studioText("日志流已中断，保留已收到的内容。") : issue)
                        }
                        return
                    }
                }
                let bytes = Self.size(fileURL)
                if bytes != lastBytes {
                    lastBytes = bytes
                    updateStream(capture.run, capture.stream, state: .reading, issue: nil)
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch {
            if error is CancellationError {
                updateStream(capture.run, capture.stream, state: .interrupted, issue: studioText("采集已停止，保留已收到的日志。"))
            } else {
                updateStream(capture.run, capture.stream, state: .interrupted, issue: error.localizedDescription)
            }
        }
    }

    private static func tail(_ url: URL, limit: UInt64) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        try file.seek(toOffset: length > limit ? length - limit : 0)
        let bytes = try file.read(upToCount: Int(limit)) ?? Data()
        if length > limit, let firstLine = bytes.firstIndex(of: 10) {
            return Data(bytes.suffix(from: bytes.index(after: firstLine)))
        }
        return bytes
    }

    private func expired(_ run: BatchLogRun, days: Int) -> Bool {
        guard let ended = run.ended, !run.pinned else { return false }
        return ended <= Date().addingTimeInterval(-Double(days) * 86_400)
    }

    private func prune() {
        let candidates = cleanupCandidates(days: index.days, limit: byteLimit)
        if !candidates.isEmpty { remove(candidates) }
    }

    private func cleanupCandidates(days: Int, limit: UInt64) -> [UUID] {
        let candidates = index.runs.filter { $0.ended != nil && !$0.pinned }
            .sorted { ($0.ended ?? .distantFuture) < ($1.ended ?? .distantFuture) }
        var total = bytes
        var removed: [UUID] = []
        for run in candidates {
            guard expired(run, days: days) || total >= limit else { continue }
            let bytes = run.streams.reduce(UInt64(0)) { $0 + $1.bytes }
            removed.append(run.id)
            total -= min(total, bytes)
        }
        return removed
    }

    private func removeFiles(_ run: BatchLogRun) throws {
        let folder = runURL(run.id)
        let bytes = run.streams.reduce(UInt64(0)) { $0 + Self.size(logURL(run.id, $1.id)) }
        do {
            try FileManager.default.removeItem(at: folder)
            disk.release(bytes)
        } catch where Self.isMissingFile(error) {}
    }
}
