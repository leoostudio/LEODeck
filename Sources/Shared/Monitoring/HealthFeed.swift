import Foundation

/// One producer per selected Kubernetes query. The menu, overview and history consume the
/// same confirmed snapshots. A live unfiltered desktop Watch takes priority over our own.
@MainActor
final class HealthFeed {
    enum Mode { case stopped, visible, standard, economy }
    typealias Rows = [DesktopResourceRow]
    typealias Snapshot = DesktopInventorySnapshot<Rows>
    var overviewSamples: ((KubernetesConnection) -> [HealthSample])?
    var receive: ((KubernetesConnection, DesktopNamespace, DesktopResourceKind, Result<Rows, Error>, Date) -> Void)?

    // Share only an in-flight LIST, never an earlier result or partially applied Watch.
    // DesktopResourceReads keeps cancellation local to each subscribing task.
    @MainActor
    private final class Load {
        let started = ContinuousClock.now
        let query: DesktopListRequest
        let source: DesktopWatchSource?
        let reads = DesktopResourceReads<DesktopListRequest, DesktopResourceList>()
        let ticket: DesktopInventoryAccess.Ticket

        init(_ query: DesktopListRequest, source: DesktopWatchSource?) {
            self.query = query
            self.source = source
            ticket = DesktopInventoryAccess().ticket(for: .list(query.kind, namespace: query.namespace))
        }

        func read() async throws -> DesktopResourceList {
            try await reads.read(query, revision: 0, ticket: ticket) { [query, source] in
                if let source {
                    let list = try await source.snapshot()
                    return .init(rows: list.rows, version: list.version)
                }
                return try await DesktopResourceReader.listSnapshot(query.kind, in: query.connection, namespace: query.namespace)
            }.value
        }
    }

    private final class Channel {
        let query: DesktopListRequest
        let mode: Mode
        var task: Task<Void, Never>?
        weak var owner: DesktopWorkspace?
        var pending: Load?
        var latest: Snapshot?
        var blocked = false

        init(_ query: DesktopListRequest, mode: Mode) {
            self.query = query
            self.mode = mode
        }

        func cancel() {
            task?.cancel()
            task = nil
            pending = nil
            owner = nil
        }
    }

    private var channels: [DesktopResourceKind: Channel] = [:]
    private var desktopLoads: [DesktopListRequest: Load] = [:]
    private let workspaces = NSHashTable<DesktopWorkspace>.weakObjects()

    deinit { for channel in channels.values { channel.task?.cancel() } }

    func configure(scope: KubernetesLookupScope?, mode: Mode) {
        for kind in [DesktopResourceKind.nodes, .pods] {
            guard mode != .stopped, let scope, KubernetesResourceKind.validNamespace(scope.namespace) else {
                channels.removeValue(forKey: kind)?.cancel()
                continue
            }
            let query = DesktopListRequest(connection: scope.connection, namespace: kind.inventoryNamespace(.named(scope.namespace)),
                                           kind: kind, selector: "", owner: nil)
            if let old = channels[kind], old.query == query, old.mode == mode { continue }
            channels[kind]?.cancel()
            let channel = Channel(query, mode: mode)
            channels[kind] = channel
            resume(channel)
        }
    }

    func refresh(_ kind: DesktopResourceKind? = nil) {
        for channel in channels.values where channel.pending == nil && (kind == nil || channel.query.kind == kind) {
            channel.blocked = false
            // Don't open another stream on top of a live desktop Watch.
            if let workspace = channel.owner, matches(workspace, channel) {
                borrow(workspace, for: channel)
            } else {
                start(channel)
            }
        }
    }

    func latest(for query: DesktopListRequest, freshFor age: Duration) -> Snapshot? {
        guard let channel = channels[query.kind], channel.query == query,
              let snapshot = channel.latest, snapshot.isRecent(within: age) else { return nil }
        return snapshot
    }

    /// Expose an in-progress desktop LIST to a monitor opened while the request is
    /// running. Manual desktop refreshes still start a new read after their cutoff.
    func sharedRead(_ query: DesktopListRequest, since cutoff: ContinuousClock.Instant,
                    source: DesktopWatchSource?) async throws -> DesktopResourceList? {
        guard query.kind == .nodes || query.kind == .pods, query.selector.isEmpty,
              query.owner == nil, !query.includesBatchResources else { return nil }
        if let load = channels[query.kind]?.pending, load.query == query,
           load.started >= cutoff, source == nil || load.source != nil {
            return try await load.read()
        }
        let load = Load(query, source: source)
        desktopLoads[query] = load
        defer { if desktopLoads[query] === load { desktopLoads[query] = nil } }
        return try await load.read()
    }

    func denied(_ scope: DesktopInventoryAccess.Scope, in connection: KubernetesConnection,
                denial: DesktopAccessDenial, issue: String) {
        for channel in channels.values {
            let q = channel.query
            guard q.connection == connection, denial == .unauthorized || scope == .list(q.kind, namespace: q.namespace),
                  !channel.blocked else { continue }
            desktopLoads[q] = nil
            channel.blocked = true
            channel.pending?.reads.cancelAll()
            channel.cancel()
            publish(.failure(DesktopWatchFailure.accessDenied(denial, issue)), to: channel)
        }
    }

    // Keep only weak references while monitoring is disabled. No second snapshot is
    // retained for windows whose scope isn't being monitored.
    func observed(_ workspace: DesktopWorkspace, request: DesktopListRequest) {
        guard request.kind == .pods || request.kind == .nodes, request.selector.isEmpty,
              request.owner == nil, !request.includesBatchResources else { return }
        if !workspaces.contains(workspace) { workspaces.add(workspace) }
        guard let channel = channels[request.kind], matches(workspace, channel),
              channel.owner == nil || channel.owner === workspace else { return }
        channel.blocked = false
        borrow(workspace, for: channel)
    }

    func withdraw(_ workspace: DesktopWorkspace) {
        workspaces.remove(workspace)
        for channel in channels.values where channel.owner === workspace {
            channel.cancel()
            channel.latest = nil
            resume(channel)
        }
    }

    private func matches(_ workspace: DesktopWorkspace, _ channel: Channel) -> Bool {
        guard !workspace.closed, workspace.autoRefresh, workspace.watchVersion != nil,
              workspace.watchIssue == nil, workspace.listError == nil,
              let request = workspace.displayedRequest, workspace.activeListRequest == request,
              request.owner == nil, !request.includesBatchResources,
              workspace.resourceQuery(request) == channel.query,
              workspace.inventoryAccess.allows(.list(request.kind, namespace: request.namespace)),
              let confirmed = workspace.watchConfirmedAt else { return false }
        return confirmed.duration(to: workspace.inventoryNow()) < .seconds(55)
    }

    private func resume(_ channel: Channel) {
        if let workspace = workspaces.allObjects.first(where: { matches($0, channel) }) {
            borrow(workspace, for: channel)
        } else {
            start(channel)
        }
    }

    private func borrow(_ workspace: DesktopWorkspace, for channel: Channel) {
        guard let confirmed = workspace.watchConfirmedAt else { return }
        if channel.owner !== workspace {
            channel.cancel()
            channel.owner = workspace
            // A desktop subscription normally renews at 45 s. If a window is suspended
            // without an explicit teardown, never rely on its last value indefinitely.
            channel.task = Task { [weak self, weak workspace] in
                while !Task.isCancelled {
                    let age = workspace?.watchConfirmedAt.map { $0.duration(to: .now) } ?? .seconds(60)
                    if age >= .seconds(60) { break }
                    do { try await Task.sleep(for: .seconds(60) - age) } catch { return }
                }
                guard !Task.isCancelled else { return }
                channel.latest = nil
                self?.start(channel)
            }
        }
        let age = max(.zero, confirmed.duration(to: workspace.inventoryNow()))
        publish(.success(workspace.rows), to: channel, age: age)
    }

    private func publish(_ result: Result<Rows, Error>, to channel: Channel, age: Duration = .zero) {
        let query = channel.query
        guard channels[query.kind] === channel else { return }
        let date = Date.now.addingTimeInterval(-(age / .seconds(1)))
        channel.latest = (try? result.get()).map {
            Snapshot(value: $0, revision: 0, receivedAt: .now - age, updatedAt: date)
        }
        receive?(query.connection, query.namespace, query.kind, result, date)
    }

    private func start(_ channel: Channel) {
        channel.cancel()
        let initial = desktopLoads[channel.query]
        channel.task = Task(priority: .utility) { [weak self] in
            await CommandHistory.$source.withValue(.backgroundRefresh) {
                await Self.run(channel, initial: initial) { [weak self] result in
                    guard let self, !Task.isCancelled else { return }
                    if case .failure(let error) = result {
                        let denial: DesktopAccessDenial?
                        if case .accessDenied(let value, _) = error as? DesktopWatchFailure { denial = value }
                        else { denial = (error as? DesktopReadError)?.accessDenial }
                        if let denial {
                            let q = channel.query
                            denied(.list(q.kind, namespace: q.namespace), in: q.connection, denial: denial,
                                   issue: error.localizedDescription)
                            return
                        }
                    }
                    publish(result, to: channel)
                }
            }
        }
    }

    private static func run(_ channel: Channel, initial: Load?, emit: @escaping @MainActor (Result<Rows, Error>) -> Void) async {
        let query = channel.query
        let source = DesktopWatchSource(query)
        var useWatch = channel.mode == .standard && source != nil
        let pollSeconds = channel.mode == .economy ? 120 : query.kind == .pods ? 15 : 30
        var failures = 0
        var first = initial
        while !Task.isCancelled {
            var delay = pollSeconds
            do {
                let load = first ?? Load(query, source: useWatch ? source : nil)
                first = nil
                channel.pending = load
                let list = try await load.read()
                try Task.checkCancellation()
                channel.pending = nil
                emit(.success(list.rows))
                if useWatch, let source, let version = list.version {
                    // A desktop Watch that joined this initial request has precedence.
                    await Task.yield()
                    try Task.checkCancellation()
                    let started = ContinuousClock.now
                    do {
                        try await stream(source, rows: list.rows, version: version, emit: emit)
                        return
                    } catch DesktopWatchFailure.accessDenied(.forbidden, _), DesktopWatchFailure.unavailable {
                        // LIST and WATCH have separate RBAC verbs. Keep an authorized
                        // LIST visible without launching a failed watch every poll.
                        useWatch = false
                        failures = 0
                    } catch {
                        if started.duration(to: .now) >= .seconds(40) { failures = 0 }
                        throw error
                    }
                } else {
                    failures = 0
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                channel.pending = nil
                emit(.failure(error))
                failures = min(7, failures + 1)
                delay = max(channel.mode == .economy ? 120 : 2, 1 << failures)
            }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    private static func stream(_ source: DesktopWatchSource, rows: Rows, version: String,
                               emit: @escaping @MainActor (Result<Rows, Error>) -> Void) async throws {
        var rows = rows
        var cursor = version
        while !Task.isCancelled {
            let subscription = try source.subscribe(version: cursor)
            defer { subscription.stop() }
            let started = ContinuousClock.now
            var pending: [DesktopWatchSource.Event.Change] = []
            var timer: Task<Void, Never>?
            defer { timer?.cancel() }
            func flush() {
                timer?.cancel()
                timer = nil
                guard !Task.isCancelled, subscription.invalidatingFailure == nil else { return }
                if !pending.isEmpty {
                    rows = DesktopWorkspace.updatingInventory(rows, with: pending)
                    pending.removeAll(keepingCapacity: true)
                }
                emit(.success(rows))
            }
            try await withTaskCancellationHandler {
                for try await event in subscription.events {
                    try Task.checkCancellation()
                    if let failure = subscription.invalidatingFailure { throw failure }
                    cursor = event.version
                    switch event.change {
                    case .bookmark: break
                    case .delete, .upsert: pending.append(event.change)
                    }
                    if pending.count >= 256 {
                        flush()
                        await Task.yield()
                    } else if timer == nil {
                        timer = Task {
                            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                            guard !Task.isCancelled, !subscription.isStopped else { return }
                            timer = nil
                            flush()
                        }
                    }
                }
            } onCancel: {
                subscription.stop()
            }
            try Task.checkCancellation()
            if let failure = subscription.invalidatingFailure { throw failure }
            guard started.duration(to: .now) >= .seconds(40) else {
                throw DesktopWatchFailure.disconnected(studioText("Watch 连接已中断。"))
            }
            // A clean API timeout confirms even a quiet list. Reconnect from the
            // cursor, without another full LIST. Failures re-list through run().
            flush()
        }
    }
}
