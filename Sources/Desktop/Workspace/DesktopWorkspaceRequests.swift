import Combine
import Foundation
import OSLog

struct DesktopPulseScope: Equatable, Sendable {
    let connection: DesktopConnection
    let namespace: String?

    func namespace(for kind: DesktopResourceKind) -> DesktopNamespace? {
        kind.clusterScoped ? .all : namespace.map(DesktopNamespace.named)
    }
}

struct DesktopInventoryAccess {
    enum Resource: Hashable { case list(DesktopResourceKind), podMetrics, nodeMetrics }

    struct Scope: Hashable, Sendable {
        let resource: Resource
        let namespace: DesktopNamespace

        static func list(_ kind: DesktopResourceKind, namespace: DesktopNamespace) -> Self {
            .init(resource: .list(kind), namespace: kind.inventoryNamespace(namespace))
        }

        func depends(on scope: Self) -> Bool {
            if self == scope { return true }
            guard resource == scope.resource, let name = scope.namespace.name else { return false }
            return namespace.configuredNames?.contains(name) == true
        }

        var namespaceMembers: [Self] {
            (namespace.configuredNames ?? []).map { .init(resource: resource, namespace: .named($0)) }
        }
    }

    struct Ticket: Hashable, Sendable {
        let identity: UUID
        let scope: UUID?
        let memberVersions: [UUID?]
    }

    struct Stamp: Equatable, Sendable {
        let scope: Scope
        let ticket: Ticket

        func isVisible(in access: DesktopInventoryAccess) -> Bool {
            access.allows(scope) && access.ticket(for: scope) == ticket
        }
    }

    private(set) var identity = UUID()
    private(set) var authenticationIssue: String?
    private var versions: [Scope: UUID] = [:]
    private var denied: Set<Scope> = []

    func ticket(for scope: Scope) -> Ticket {
        .init(identity: identity, scope: versions[scope], memberVersions: scope.namespaceMembers.map { versions[$0] })
    }

    func stamp(for scope: Scope) -> Stamp { .init(scope: scope, ticket: ticket(for: scope)) }

    func allows(_ scope: Scope) -> Bool {
        authenticationIssue == nil && !denied.contains(scope) && !scope.namespaceMembers.contains(where: denied.contains)
    }

    mutating func reject(_ scope: Scope, denial: DesktopAccessDenial, issue: String) {
        switch denial {
        case .unauthorized:
            self = .init()
            authenticationIssue = issue
        case .forbidden:
            versions[scope] = UUID()
            denied.insert(scope)
        }
    }

    mutating func confirm(_ scope: Scope) {
        authenticationIssue = nil
        denied.remove(scope)
        denied.subtract(scope.namespaceMembers)
    }
}

struct DesktopInventorySnapshot<Value: Sendable>: Sendable {
    let value: Value
    let revision: Int
    let receivedAt: ContinuousClock.Instant
    let updatedAt: Date

    init(_ value: Value, revision: Int) {
        self.value = value
        self.revision = revision
        receivedAt = .now
        updatedAt = .now
    }

    func map<Output: Sendable>(_ transform: (Value) -> Output) -> DesktopInventorySnapshot<Output> {
        .init(value: transform(value), revision: revision, receivedAt: receivedAt, updatedAt: updatedAt)
    }

    init(value: Value, revision: Int, receivedAt: ContinuousClock.Instant, updatedAt: Date) {
        self.value = value
        self.revision = revision
        self.receivedAt = receivedAt
        self.updatedAt = updatedAt
    }

    func isRecent(within age: Duration) -> Bool { receivedAt.duration(to: .now) < age }

    func confirmed() -> Self {
        .init(value: value, revision: revision, receivedAt: .now, updatedAt: updatedAt)
    }
}

struct DesktopInventoryCache<Key: Hashable, Value: Sendable> {
    private struct Entry {
        let snapshot: DesktopInventorySnapshot<Value>
        let cost: Int
    }

    private var entries: [Key: Entry] = [:]
    let maxAge: Duration
    let maxEntries: Int
    let maxCost: Int

    init(maxAge: Duration, maxEntries: Int, maxCost: Int) {
        self.maxAge = maxAge
        self.maxEntries = maxEntries
        self.maxCost = maxCost
    }

    subscript(key: Key) -> DesktopInventorySnapshot<Value>? {
        guard let entry = entries[key], entry.snapshot.isRecent(within: maxAge) else { return nil }
        return entry.snapshot
    }

    mutating func store(_ snapshot: DesktopInventorySnapshot<Value>, for key: Key, cost: Int) {
        entries[key] = nil
        guard cost <= maxCost else { return }
        entries = entries.filter { $0.value.snapshot.isRecent(within: maxAge) }
        var total = entries.values.reduce(0) { $0 + $1.cost }
        while entries.count >= maxEntries || total + cost > maxCost {
            guard let oldest = entries.min(by: { $0.value.snapshot.receivedAt < $1.value.snapshot.receivedAt }) else { break }
            entries[oldest.key] = nil
            total -= oldest.value.cost
        }
        entries[key] = Entry(snapshot: snapshot, cost: cost)
    }

    mutating func remove(_ key: Key) { entries[key] = nil }
    mutating func confirm(_ key: Key, receivedAt: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        guard let entry = entries[key], entry.snapshot.receivedAt == receivedAt else { return nil }
        let confirmed = entry.snapshot.confirmed()
        entries[key] = .init(snapshot: confirmed, cost: entry.cost)
        return confirmed.receivedAt
    }
    mutating func remove(where matches: (Key) -> Bool) { entries = entries.filter { !matches($0.key) } }
    mutating func removeAll() { entries.removeAll() }
}

struct DesktopInspectorCacheObservation {
    private struct Latency {
        let ticket: DesktopInventoryAccess.Ticket
        let sampledAt: ContinuousClock.Instant
        let samples: Int
        let averageSeconds: Double

        func isRecent(at now: ContinuousClock.Instant) -> Bool { sampledAt.duration(to: now) < .seconds(600) }
    }

    private static let log = Logger(subsystem: "com.github.leoostudio.leodeck", category: "InspectorCache")
    private let window = UUID().uuidString
    private var latencies: [DesktopListRequest: Latency] = [:]
    private(set) var successfulKubectlCalls = 0
    private(set) var potentiallyAvoidableKubectlCalls = 0

    func candidateAge(for query: DesktopListRequest, ticket: DesktopInventoryAccess.Ticket,
                      at now: ContinuousClock.Instant) -> Duration {
        guard let latency = latencies[query], latency.ticket == ticket, latency.samples >= 5,
              latency.isRecent(at: now) else { return .seconds(5) }
        return .seconds(min(10, 5 + 2 * max(0, latency.averageSeconds - 0.5)))
    }

    mutating func record(_ query: DesktopListRequest, ticket: DesktopInventoryAccess.Ticket, startedAt: ContinuousClock.Instant,
                         completedAt: ContinuousClock.Instant, candidateHit: Bool) {
        // Shared LISTs use one kubectl per configured namespace, or one for an ordinary scope.
        let calls = query.namespace.configuredNames?.count ?? 1
        guard calls > 0 else { return }
        latencies = latencies.filter { $0.value.isRecent(at: completedAt) }
        let previous = latencies[query].flatMap { $0.ticket == ticket ? $0 : nil }
        let elapsed = startedAt.duration(to: completedAt) / .seconds(1)
        let average = previous.map { $0.averageSeconds * 0.8 + elapsed * 0.2 } ?? elapsed
        latencies[query] = Latency(ticket: ticket, sampledAt: completedAt, samples: (previous?.samples ?? 0) + 1,
                                   averageSeconds: average)
        successfulKubectlCalls += calls
        if candidateHit { potentiallyAvoidableKubectlCalls += calls }

        let candidateSeconds = candidateAge(for: query, ticket: ticket, at: completedAt) / .seconds(1)
        let windowID = window
        let successfulCalls = successfulKubectlCalls
        let avoidableCalls = potentiallyAvoidableKubectlCalls
        Self.log.info("""
            window=\(windowID, privacy: .public) kind=\(query.kind.rawValue, privacy: .public) \
            elapsedSeconds=\(elapsed, privacy: .public) averageSeconds=\(average, privacy: .public) \
            candidateSeconds=\(candidateSeconds, privacy: .public) candidateHit=\(candidateHit, privacy: .public) \
            successfulKubectlCalls=\(successfulCalls, privacy: .public) potentiallyAvoidableKubectlCalls=\(avoidableCalls, privacy: .public)
            """)
    }
}

@MainActor
final class DesktopResourceReads<Key: Hashable & Sendable, Value: Sendable> {
    typealias Response = DesktopInventorySnapshot<Value>

    private struct ReadKey: Hashable {
        let query: Key
        // A manual refresh starts a new read even when the same query is already running.
        let revision: Int
        let ticket: DesktopInventoryAccess.Ticket
    }

    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Response, Error>]
    }

    private var pending: [ReadKey: Pending] = [:]

    func isReading(_ query: Key, revision: Int, ticket: DesktopInventoryAccess.Ticket) -> Bool {
        pending[ReadKey(query: query, revision: revision, ticket: ticket)] != nil
    }

    func read(_ query: Key, revision: Int, ticket: DesktopInventoryAccess.Ticket, publish: ((Response) -> Void)? = nil,
              operation: @escaping @Sendable () async throws -> Value) async throws -> Response {
        try Task.checkCancellation()
        let key = ReadKey(query: query, revision: revision, ticket: ticket)
        let waiter = UUID()
        let response: Response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if pending[key] != nil {
                    pending[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task { [weak self] in
                    let result: Result<Response, Error>
                    do {
                        let value = try await operation()
                        result = .success(.init(value, revision: revision))
                    } catch {
                        result = .failure(error)
                    }
                    guard let self, let entry = pending[key], entry.id == id else { return }
                    pending[key] = nil
                    if case .success(let response) = result { publish?(response) }
                    for continuation in entry.waiters.values { continuation.resume(with: result) }
                }
                pending[key] = Pending(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, waiter: waiter) }
        }
        try Task.checkCancellation()
        return response
    }

    private func cancel(_ key: ReadKey, waiter: UUID) {
        guard let continuation = pending[key]?.waiters.removeValue(forKey: waiter) else { return }
        if let entry = pending[key], entry.waiters.isEmpty {
            pending[key] = nil
            entry.task.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    func cancelAll() {
        let entries = pending.values
        pending.removeAll()
        for entry in entries {
            entry.task.cancel()
            for continuation in entry.waiters.values { continuation.resume(throwing: CancellationError()) }
        }
    }
}

struct DesktopResourceFinderRequest: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let escape = PassthroughSubject<Void, Never>()
}

struct DesktopRBACSubjectRequest: Identifiable, Equatable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let selected: DesktopRBACSubject?
    var checkResource: DesktopResourceReference? = nil
}

struct DesktopXRayRequest: Identifiable, Equatable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let root: DesktopResourceReference
}

enum DesktopCustomResourceCatalogScope: Hashable {
    case custom, all
}

struct DesktopCustomResourceBrowserRequest: Identifiable, Equatable {
    let id = UUID()
    let scope: DesktopCustomResourceCatalogScope
}

enum DesktopCatalogGuideState: Equatable {
    case catalog(DesktopCustomResourceCatalogScope, ListState)
    case instances(DesktopCustomResourceCatalog.Entry, DesktopCustomResourceCatalog.Version?, ListState)

    enum ListState: Equatable {
        case loading, ready, empty, filtered, unavailable(String), permissionDenied(String)
    }
}

enum DesktopCustomResourceInspectorTarget {
    case definition(DesktopCustomResourceCatalog.Entry, DesktopCustomResourceCatalog.Version?)
    case instance(DesktopCustomResourceCatalog.Entry, DesktopResourceRow)

    enum Identity: Equatable {
        case definition(String, version: String?)
        case instance(String, DesktopResourceReference)
    }

    var identity: Identity {
        switch self {
        case .definition(let entry, _): .definition(entry.id, version: definitionVersion?.name)
        case .instance(let entry, let row): .instance(entry.id, row.reference)
        }
    }

    var name: String {
        switch self {
        case .definition(let entry, _): entry.definition?.name ?? entry.plural
        case .instance(_, let row): row.name
        }
    }

    var entry: DesktopCustomResourceCatalog.Entry {
        switch self {
        case .definition(let entry, _), .instance(let entry, _): entry
        }
    }

    var row: DesktopResourceRow? {
        if case .instance(_, let row) = self { return row }
        return nil
    }

    var definitionVersion: DesktopCustomResourceCatalog.Version? {
        if case .definition(let entry, let version) = self { return version ?? entry.preferredVersion }
        return nil
    }
}

struct DesktopCatalogInspection: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    var target: DesktopCustomResourceInspectorTarget
    var specializedRow: DesktopResourceRow?
    var allowEditing: Bool
}

enum DesktopAuxiliaryPage: Equatable {
    case snapshots(selecting: UUID? = nil)
    case helm
    case customResources(DesktopCustomResourceBrowserRequest)

    var isSnapshotHistory: Bool {
        if case .snapshots = self { return true }
        return false
    }
}

enum DesktopSessionLaunch {
    case logs(container: String? = nil, previous: Bool = false)
    case forward
    case container(DesktopContainerOperation)

    var requiresWritableContext: Bool {
        if case .logs = self { return false }
        return true
    }

    var title: String {
        switch self {
        case .logs: studioText("打开日志会话")
        case .forward: studioText("新建转发")
        case .container(.shell): studioText("打开 Shell")
        case .container(.attach): DesktopContainerOperation.attach.title
        }
    }

    var kinds: [DesktopResourceKind] {
        switch self {
        case .forward: [.pods, .services, .deployments, .statefulsets, .daemonsets]
        case .container, .logs: [.pods]
        }
    }

    func supports(_ row: DesktopResourceRow) -> Bool {
        guard let uid = row.reference.uid, kinds.contains(row.reference.kind) else { return false }
        switch self {
        case .container: return row.pod?.containers.isEmpty == false
        case .logs: return !uid.isEmpty && row.pod?.containers.isEmpty == false
        case .forward: return true
        }
    }
}
