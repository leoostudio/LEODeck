import Combine
import Foundation
import Synchronization

extension DesktopResourceKind {
    var supportsGroupLogs: Bool {
        [.deployments, .replicasets, .statefulsets, .daemonsets, .jobs].contains(self)
    }
}

/// The same reservations control admission and drive the cross-window list.
/// A tab gets a new run ID on reconnect, so an old stop action cannot target its replacement.
@MainActor
final class DesktopGroupLogUsage: ObservableObject {
    static let shared = DesktopGroupLogUsage()

    struct Entry: Identifiable, Equatable {
        let id: UUID
        let sessionID: UUID
        let context: String
        let namespace: String
        let owners: [String]
        let kind: String
        let count: Int
        let windowNumber: Int?
        let started: ContinuousClock.Instant

        func elapsedText(at now: ContinuousClock.Instant) -> String {
            let seconds = max(0, started.duration(to: now).components.seconds)
            return String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }

        @MainActor var title: String {
            DesktopLogSession.groupTitle(name: owners.first ?? "", namespace: namespace, count: owners.count)
        }
    }

    private struct Reservation: Sendable {
        weak var session: DesktopLogSession?
        var started: ContinuousClock.Instant?
        var count = 0
    }

    private nonisolated static let reservations = Mutex<[UUID: Reservation]>([:])
    @Published private(set) var entries: [Entry] = []
    var used: Int { entries.reduce(0) { $0 + $1.count } }

    private init() {}

    fileprivate static func register(_ session: DesktopLogSession, id: UUID) {
        reservations.withLock { $0[id] = Reservation(session: session) }
    }

    fileprivate nonisolated static func reserve(_ count: Int, id: UUID) -> Bool {
        reservations.withLock { reservations in
            guard let previous = reservations[id]?.count,
                  reservations.values.reduce(0, { $0 + $1.count }) - previous + count <= DesktopGroupLogCollector.liveLimit else {
                return false
            }
            if previous != count {
                // Exclude inventory discovery. Retries and replica changes keep
                // this run's first admission time, even after an empty interval.
                if count > 0 && reservations[id]?.started == nil { reservations[id]?.started = .now }
                reservations[id]?.count = count
                Task { @MainActor in shared.refresh() }
            }
            return true
        }
    }

    fileprivate nonisolated static func release(_ id: UUID) {
        if reservations.withLock({ $0.removeValue(forKey: id) }) != nil {
            Task { @MainActor in shared.refresh() }
        }
    }

    fileprivate func refresh() {
        // Read the current ledger on the main actor rather than replaying queued deltas.
        let next = Self.reservations.withLock { $0 }.compactMap { id, item -> Entry? in
            guard item.count > 0, let started = item.started, let session = item.session else { return nil }
            return Entry(id: id, sessionID: session.id, context: session.connection.context.name,
                         namespace: session.target.namespace,
                         owners: session.groupOwners.map(\.name), kind: session.target.kind.title,
                         count: item.count, windowNumber: session.groupWindowNumber, started: started)
        }.sorted { $0.started < $1.started }
        if entries != next { entries = next }
    }

    func session(for entry: Entry) -> DesktopLogSession? {
        guard let item = Self.reservations.withLock({ $0[entry.id] }), item.count > 0,
              let session = item.session, session.id == entry.sessionID,
              session.isInScope, session.groupLive, session.running else { return nil }
        return session
    }

    func stop(_ entry: Entry) {
        session(for: entry)?.stop()
    }
}

/// Each run owns its own processes. Closing a group must not stop a Pod tab for the same target.
@MainActor
final class DesktopGroupLogCollector {
    nonisolated static let liveLimit = 10
    nonisolated static let snapshotLimit = 5

    struct Snapshot: Sendable {
        var pods: [DesktopResourceReference] = []
        var podNames: [String] { pods.map(\.name) }
        var revisions: [String: String] = [:]
        var total = 0
        var supportsLive: Bool { total <= DesktopGroupLogCollector.liveLimit }
        var liveCapacityExceeded = false
        var retryCapacityExceeded = false
        var waitingForSnapshot = false
        var succeeded = 0
        var failures: [String] = []
        var issue: String?
        var running = false
        var truncated = false
        fileprivate var records: [GroupLogRecord] = []
        fileprivate var merged = ""
        private struct ErrorSource: Sendable {
            let uid, name: String
            let revision: String?
            var lines = 0
            var patterns = [String: Int]()
            var first, last: Date?
        }
        private var errorSources = [ErrorSource]()

        // Reindex only when the retained buffer changes, off the UI thread.
        // Preserve the first occurrence for navigation and never copy the text.
        fileprivate mutating func merge() {
            var indexes: [String: Int] = [:]
            errorSources.removeAll(keepingCapacity: true)
            merged = ""
            for record in records {
                merged += record.text
                guard record.isError, !record.podUID.isEmpty else { continue }
                let index = indexes[record.podUID] ?? errorSources.count
                if index == errorSources.count {
                    indexes[record.podUID] = index
                    errorSources.append(.init(uid: record.podUID, name: record.pod, revision: record.revision))
                }
                errorSources[index].lines += 1
                errorSources[index].patterns[record.pattern, default: 0] += 1
                if let time = record.time {
                    errorSources[index].first = min(errorSources[index].first ?? time, time)
                    errorSources[index].last = max(errorSources[index].last ?? time, time)
                }
            }
        }

        func guidance(id: UUID, output: UUID, pod: String?, revision: String?) -> DesktopGroupLogFocus {
            let visible = pods.filter { (pod == nil || pod == $0.name) && (revision == nil || revisions[$0.name] == revision) }
            var byID: [String: DesktopResourceReference] = [:]
            for item in visible {
                if let uid = item.uid, !uid.isEmpty { byID[uid] = item }
            }
            var errors: [DesktopResourceReference] = []
            var counts: [String: Int] = [:]
            var lines = 0
            var patterns = [String: Int]()
            var first, last: Date?
            for source in errorSources {
                guard let target = byID[source.uid], target.name == source.name,
                      revision == nil || source.revision == revision else { continue }
                errors.append(target)
                if let revision = source.revision { counts[revision, default: 0] += source.lines }
                lines += source.lines
                patterns.merge(source.patterns, uniquingKeysWith: +)
                if let time = source.first { first = min(first ?? time, time) }
                if let time = source.last { last = max(last ?? time, time) }
            }
            return .init(id: id, output: output, pod: pod, revision: revision, visible: visible.count,
                         failed: failures.count + (issue == nil ? 0 : 1), total: pods.count, truncated: truncated,
                         errors: errors, revisions: counts, lines: lines, patterns: patterns, firstError: first, lastError: last)
        }

        func output(pod: String? = nil, revision: String? = nil) -> String {
            guard pod != nil || revision != nil else { return merged }
            return records.reduce(into: "") { text, record in
                if (pod == nil || record.pod == pod) && (revision == nil || record.revision == revision) {
                    text += record.text
                }
            }
        }
    }

    private let connection: DesktopConnection
    private let owners: Set<DesktopResourceReference>
    private var run: GroupLogRun?
    private var generation = UUID()

    convenience init(connection: DesktopConnection, owner: DesktopResourceReference) {
        self.init(connection: connection, owners: [owner])
    }

    init(connection: DesktopConnection, owners: [DesktopResourceReference]) {
        self.connection = connection
        self.owners = Set(owners)
    }

    nonisolated static func resolvePods(owners: [DesktopResourceReference],
                                        in connection: DesktopConnection) async throws -> [DesktopResourceRow] {
        try await GroupLogRun.resolve(owners: Set(owners), in: connection).pods
    }

    func start(session: DesktopLogSession, range: PodLogRange, allContainers: Bool, live: Bool,
               onUpdate: @escaping @MainActor (Snapshot) -> Void) {
        stop()
        let id = generation
        let current = GroupLogRun(connection: connection, owners: owners, range: range,
                                  allContainers: allContainers, live: live) { [weak self] snapshot in
            guard self?.generation == id else { return }
            onUpdate(snapshot)
        }
        if live { DesktopGroupLogUsage.register(session, id: current.runID) }
        run = current
        Task { await current.start() }
    }

    func retryFailed() {
        if let run { Task { await run.retryFailed() } }
    }

    func stop() {
        generation = UUID()
        guard let run else { return }
        run.cancel()
        self.run = nil
        if run.live { DesktopGroupLogUsage.shared.refresh() }
    }

    deinit { run?.cancel() }
}

/// FIFO for finite reads. Live runs reserve their full group separately, but
/// replacements also wait here for cancelled processes to actually exit.
private actor GroupLogSlots {
    static let snapshots = GroupLogSlots(DesktopGroupLogCollector.snapshotLimit)
    static let streams = GroupLogSlots(DesktopGroupLogCollector.liveLimit)
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(_ limit: Int) { available = limit }

    func withSlot(_ read: @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        defer {
            if waiters.isEmpty { available += 1 }
            else { waiters.removeFirst().continuation.resume() }
        }
        try Task.checkCancellation()
        try await read()
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

private struct GroupLogRecord: Sendable {
    let sourceTag: String
    let podUID: String
    let pod: String
    let revision: String?
    let sortKey: String
    let text: String
    let isError: Bool
    let pattern: String
    let time: Date?
}

private actor GroupLogRun {
    typealias Snapshot = DesktopGroupLogCollector.Snapshot

    let runID = UUID()

    private struct Source: Hashable {
        let pod: DesktopResourceReference
        let container: String
        let restarts: Int
        var label: String { pod.name + "/" + container }
        var tag: String { [pod.uid ?? "", container, String(restarts)].joined(separator: "/") }
    }

    private let connection: DesktopConnection
    private let owners: Set<DesktopResourceReference>
    private let range: PodLogRange
    private let allContainers: Bool
    let live: Bool
    private let publish: @MainActor @Sendable (Snapshot) -> Void
    private let cancelled = Mutex(false)
    private nonisolated var stopped: Bool { cancelled.withLock { $0 } }
    private var sources: [Source] = []
    private var pending: [Source] = []
    private var retries: Set<Source> = []
    private var tasks: [Source: Task<Void, Never>] = [:]
    private var activeSnapshots = 0
    private var ready: Set<Source> = []
    private var failures: [Source: String] = [:]
    private var membership: Task<Void, Never>?
    private var flush: Task<Void, Never>?
    private var snapshot = Snapshot()
    private var bufferedBytes = 0
    private var needsMerge = false
    private static let byteLimit = 8 * 1024 * 1024
    // Keep live updates within PodLogDisplayBuffer's incremental index.
    private var recordLimit: Int { live ? 16_384 : 50_000 }

    init(connection: DesktopConnection, owners: Set<DesktopResourceReference>, range: PodLogRange,
         allContainers: Bool, live: Bool, publish: @escaping @MainActor @Sendable (Snapshot) -> Void) {
        self.connection = connection
        self.owners = owners
        self.range = range
        self.allContainers = allContainers
        self.live = live
        self.publish = publish
    }

    private func reserveLive(_ count: Int) -> Bool {
        DesktopGroupLogUsage.reserve(count, id: runID)
    }

    private nonisolated func revoke() {
        // The FIFO might hand off a slot before the actor can cancel its tasks.
        cancelled.withLock { $0 = true }
        if live { DesktopGroupLogUsage.release(runID) }
    }

    nonisolated func cancel() {
        revoke()
        Task { await stop() }
    }

    private nonisolated func checkActive() throws {
        if stopped || Task.isCancelled { throw CancellationError() }
    }

    func start() {
        guard !stopped else { return }
        membership = Task {
            do {
                repeat {
                    let members = try await Self.resolve(owners: owners, in: connection)
                    try checkActive()
                    reconcile(members.pods, revisions: members.revisions)
                    if !live || stopped { return }
                    try await Task.sleep(for: .seconds(15))
                } while !Task.isCancelled
            } catch {
                guard !stopped, !Task.isCancelled else { return }
                // Never keep following cached membership if its authorization or identity is lost.
                fail(error.localizedDescription)
            }
        }
    }

    private func stop() {
        revoke()
        membership?.cancel()
        flush?.cancel()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        pending.removeAll()
    }

    private func fail(_ message: String) {
        stop()
        failures.removeAll()
        snapshot.retryCapacityExceeded = false
        ready.removeAll()
        snapshot.issue = message
        snapshot.running = false
        flush = nil
        schedulePublish()
    }

    /// Resolve the entire namespace, not the filtered rows or the inspector's five-row preview.
    static func resolve(owners: Set<DesktopResourceReference>, in connection: DesktopConnection) async throws
        -> (pods: [DesktopResourceRow], revisions: [String: String]) {
        guard let first = owners.first, KubernetesResourceKind.validNamespace(first.namespace),
              owners.allSatisfy({ $0.uid?.isEmpty == false && $0.namespace == first.namespace
                  && KubernetesResourceKind.validName($0.name) && $0.kind == first.kind }),
              first.kind.supportsGroupLogs,
              owners.count == 1 || first.kind == .deployments else { throw ResourceMutationFailure.targetChanged }
        let scope = DesktopNamespace.named(first.namespace)
        let workloads: [DesktopResourceRow]
        if owners.count == 1 {
            workloads = [try await DesktopResourceReader.row(first, in: connection)]
        } else {
            workloads = try await DesktopResourceReader.list(.deployments, in: connection, namespace: scope)
                .filter { owners.contains($0.reference) }
            guard Set(workloads.map(\.reference)) == owners else { throw ResourceMutationFailure.targetChanged }
        }
        let controllers: [DesktopResourceRow]
        if first.kind == .deployments {
            let replicas = try await DesktopResourceReader.list(.replicasets, in: connection, namespace: scope)
            controllers = replicas.filter { $0.reference.uid?.isEmpty == false && $0.controllerOwner.map(owners.contains) == true }
        } else {
            controllers = workloads
        }
        let references = Set(controllers.map(\.reference))
        let all = try await DesktopResourceReader.list(.pods, in: connection, namespace: scope)
        try Task.checkCancellation()
        let pods: [DesktopResourceRow]
        if first.kind == .deployments && owners.count == 1 {
            pods = DesktopResourceRelations.deploymentPods(of: first, replicas: controllers, pods: all)
        } else {
            pods = all.filter { $0.controllerOwner.map(references.contains) == true }
        }
        guard Set(pods.map(\.name)).count == pods.count else { throw ResourceMutationFailure.targetChanged }
        let versions = Dictionary(controllers.compactMap { row in
            row.workloadRevision.map { (row.reference, "#" + String($0)) }
        }, uniquingKeysWith: { first, _ in first })
        let revisions = Dictionary(uniqueKeysWithValues: pods.compactMap { pod in
            pod.controllerOwner.flatMap { versions[$0] }.map { (pod.name, $0) }
        })
        return (pods.sorted { $0.name < $1.name }, revisions)
    }

    private func reconcile(_ members: [DesktopResourceRow], revisions: [String: String]) {
        let next = members.flatMap { row -> [Source] in
            let pod = row.pod
            let selected = allContainers ? (pod?.applicationContainers ?? [])
                : (pod?.containers.filter { $0.name == pod?.defaultContainer } ?? [])
            if selected.isEmpty { return [Source(pod: row.reference, container: "", restarts: 0)] }
            return selected.map { Source(pod: row.reference, container: $0.name, restarts: $0.restarts) }
        }
        guard !snapshot.running || next != sources || revisions != snapshot.revisions else { return }
        // A StatefulSet can recreate a Pod with the same name even after an empty
        // inventory. Never attribute retained records to that replacement.
        let identities = Dictionary(uniqueKeysWithValues: members.map { ($0.name, $0.reference.uid ?? "") })
        var removedBytes = 0
        snapshot.records.removeAll { record in
            guard let uid = identities[record.pod], uid != record.podUID else { return false }
            removedBytes += record.text.utf8.count
            return true
        }
        if removedBytes > 0 {
            bufferedBytes -= removedBytes
            snapshot.truncated = true
            needsMerge = true
        }
        snapshot.pods = members.map(\.reference)
        snapshot.revisions = revisions
        let previous = Set(sources)
        sources = next
        snapshot.total = sources.count
        let current = Set(sources)
        for source in previous.subtracting(current) {
            tasks.removeValue(forKey: source)?.cancel()
            ready.remove(source)
            failures.removeValue(forKey: source)
        }
        if failures.isEmpty { snapshot.retryCapacityExceeded = false }
        if live && !snapshot.supportsLive {
            fail(studioText("实时跟踪最多支持 10 路日志，请切换到快照或缩小范围。"))
            return
        }
        snapshot.issue = members.isEmpty ? studioText("暂无关联 Pod") : nil
        pending = sources.filter { !previous.contains($0) }.reversed()
        if live && !reserveLive(tasks.count + pending.count) {
            snapshot.liveCapacityExceeded = true
            fail(studioText("实时跟踪待重试"))
            return
        }
        pump()
    }

    func retryFailed() {
        guard !stopped, !failures.isEmpty else { return }
        if live && !reserveLive(tasks.count + failures.count) {
            // A retry must not interrupt the other sources that are still following.
            snapshot.retryCapacityExceeded = true
            schedulePublish()
            return
        }
        snapshot.retryCapacityExceeded = false
        retries.formUnion(failures.keys)
        pending.append(contentsOf: sources.filter { failures[$0] != nil }.reversed())
        failures.removeAll()
        pump()
    }

    private func pump() {
        guard !stopped else { return }
        let limit = live ? DesktopGroupLogCollector.liveLimit : DesktopGroupLogCollector.snapshotLimit
        let slots = live ? GroupLogSlots.streams : GroupLogSlots.snapshots
        while tasks.count < limit, let source = pending.popLast() {
            let retry = retries.remove(source) != nil
            tasks[source] = Task {
                do {
                    try await slots.withSlot { try await self.read(source, retrying: retry) }
                    try checkActive()
                    ready.insert(source)
                } catch {
                    guard !stopped, !Task.isCancelled else { return }
                    ready.remove(source)
                    failures[source] = String(error.localizedDescription.prefix(1200))
                }
                tasks.removeValue(forKey: source)
                if live { _ = reserveLive(tasks.count) }
                pump()
            }
        }
        snapshot.running = live || !tasks.isEmpty
        schedulePublish()
    }

    private func read(_ source: Source, retrying: Bool) async throws {
        try checkActive()
        if !live {
            activeSnapshots += 1
            schedulePublish()
        }
        defer { if !live { activeSnapshots -= 1 } }
        guard !source.container.isEmpty else { throw DesktopReadError(studioText("没有可选容器")) }
        let pod = source.pod
        guard let uid = pod.uid, !uid.isEmpty, KubernetesResourceKind.validName(pod.name),
              KubernetesResourceKind.validName(source.container) else { throw ResourceMutationFailure.targetChanged }
        let scope = DesktopNamespace.named(pod.namespace).listArguments
        let current = try await DesktopResourceReader.text(["get", "pod/" + pod.name, "-o", "jsonpath={.metadata.uid}"],
                                                          in: connection, namespace: scope)
        guard current == uid else { throw DesktopReadError(studioText("该 Pod 已被替换。请从资源表重新打开日志。")) }
        try checkActive()
        var arguments = ["logs", "pod/" + pod.name, "--container", source.container, "--timestamps=true", range.argument]
        if live { arguments.append("--follow=true") }
        let command = connection.command(arguments, namespace: scope, requestTimeout: live ? "0" : "12s")
        var consumed = 0
        if !live {
            // Finite commands wait for exit on their launch thread. A failed
            // snapshot publishes no partial stdout, so retrying cannot replay it.
            let result = try await CommandRunner.logSnapshot(command)
            try checkActive()
            guard result.succeeded else {
                if result.timedOut { throw DesktopReadError(studioText("连接超时")) }
                throw DesktopReadError(result.errorText.isEmpty ? studioText("读取失败") : result.errorText)
            }
            append(.init(stdout: String(decoding: result.stdout, as: UTF8.self), truncated: result.truncated,
                         status: result.status), source: source, consumed: &consumed)
            return
        }
        // The log API can replay a range on reconnect. Suppress only retained, identical
        // records of this exact Pod UID, container and restart, including their multiplicity.
        var retained = ""
        if retrying {
            let tag = source.tag
            for record in snapshot.records where record.sourceTag == tag {
                if let end = record.text.range(of: "] ")?.upperBound {
                    retained += record.text[end...]
                }
            }
        }
        let replay = retained
        let stream = try await MainActor.run {
            try self.checkActive()
            return try CommandLogProcess(command, removingReplayOf: replay)
        }
        var revision = -1
        while !Task.isCancelled {
            if let (next, value) = stream.snapshot(after: revision) {
                revision = next
                append(value, source: source, consumed: &consumed)
                if let status = value.status {
                    if status != 0 {
                        throw DesktopReadError(value.stderr.trimmed.isEmpty ? studioText("读取失败") : value.stderr.trimmed)
                    }
                    throw DesktopReadError(studioText("日志连接已结束"))
                }
                if !value.stdout.isEmpty && ready.insert(source).inserted { schedulePublish() }
            }
            try? await Task.sleep(for: .milliseconds(240))
        }
        stream.stop()
        await stream.waitForExit()
        throw CancellationError()
    }

    /// stdout is a sliding window. Consume complete records only, even when UTF-8 spans pipe reads.
    private func append(_ value: CommandLogProcess.Snapshot, source: Source, consumed: inout Int) {
        snapshot.truncated = snapshot.truncated || value.truncated
        let bytes = value.stdout.utf8
        let start = max(0, consumed - value.stdoutOffset)
        guard start < bytes.count else { return }
        let remaining = bytes.dropFirst(start)
        let end = value.status == nil ? remaining.lastIndex(of: 10).map { bytes.index(after: $0) } : bytes.endIndex
        guard let end else { return }
        var data = remaining[..<end]
        consumed = max(consumed, value.stdoutOffset) + data.count
        let version = snapshot.revisions[source.pod.name]
        let prefix = "[" + (version.map { $0 + " " } ?? "") + source.label + "] "
        let tag = source.tag
        // Bound the number of substrings before splitting. A single 512 KiB pipe buffer
        // can hold hundreds of thousands of tiny records, each expanded by a source label.
        let maximum = min(recordLimit, (Self.byteLimit - data.count) / (prefix.utf8.count + 1))
        if data.count > maximum {
            var count = 0
            for index in data.indices.reversed() where data[index] == 10 {
                count += 1
                if count > maximum {
                    data = data[data.index(after: index)...]
                    snapshot.truncated = true
                    break
                }
            }
        }
        for line in data.split(separator: 10) {
            let raw = String(decoding: line, as: UTF8.self)
            // kubectl emits UTC RFC3339Nano. Dropping Z orders varying fractional precision correctly.
            let token = raw.prefix { $0 != " " }
            let key = token.last == "Z" ? String(token.dropLast()) : ""
            let text = prefix + raw + "\n"
            let error = PodLogStyle.parse(raw as NSString, needsMarker: false)?.level == .error
            snapshot.records.append(.init(sourceTag: tag, podUID: source.pod.uid ?? "", pod: source.pod.name,
                                          revision: version, sortKey: key, text: text,
                                          isError: error, pattern: error ? DesktopLogSummary.pattern(raw) : "",
                                          time: error ? DesktopLogSummary.date(raw) : nil))
            bufferedBytes += text.utf8.count
        }
        needsMerge = true
        if bufferedBytes > Self.byteLimit || snapshot.records.count > recordLimit { sortAndTrim() }
        schedulePublish()
    }

    private func sortAndTrim() {
        // Stable sort keeps duplicate messages and the original order of equal timestamps.
        snapshot.records.sort { $0.sortKey < $1.sortKey }
        var removed = 0
        while bufferedBytes > Self.byteLimit || snapshot.records.count - removed > recordLimit {
            bufferedBytes -= snapshot.records[removed].text.utf8.count
            removed += 1
        }
        if removed > 0 {
            snapshot.truncated = true
            snapshot.records.removeFirst(removed)
        }
    }

    private func schedulePublish() {
        guard flush == nil else { return }
        flush = Task {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !Task.isCancelled else { return }
            flush = nil
            if needsMerge {
                sortAndTrim()
                snapshot.merge()
                needsMerge = false
            }
            snapshot.succeeded = ready.count
            snapshot.waitingForSnapshot = !live && snapshot.running && activeSnapshots == 0
            snapshot.failures = sources.compactMap { source in failures[source].map { source.label + " · " + $0 } }
            await publish(snapshot)
        }
    }
}
