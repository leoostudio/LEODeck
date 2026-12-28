import Combine
import Foundation

@MainActor
final class HealthMonitor: ObservableObject {
    let feed = HealthFeed()
    let notifications = HealthNotifications()
    @Published var settings: HealthSettings {
        didSet {
            guard settings != oldValue else { return }
            store.save(settings, named: "Settings.plist")
            if settings.history != oldValue.history || settings.retentionHours != oldValue.retentionHours {
                prune(at: .now)
                lastPruned = .distantPast
                persist()
            }
            configure(scope: scope, visible: visible, sleeping: sleeping)
            evaluate(at: .now)
        }
    }

    @Published private(set) var scope: KubernetesLookupScope?
    @Published private(set) var badge = Badge()
    private(set) var pods = HealthSummary()
    private(set) var nodes = HealthSummary()
    private(set) var issues: [HealthAlert] = []
    private(set) var alerts: [HealthAlert] = []
    private(set) var observing: [HealthAlert] = []
    private(set) var muted: [HealthAlert] = []
    private(set) var recovered: [HealthAlert] = []
    private(set) var correlatedNodes: [HealthAlert] = []
    private var incidentCache: [DesktopResourceKind: [HealthAlert]] = [:]

    // Build only for visible charts, once per change to the authorized alert set.
    func incidents(for kind: DesktopResourceKind) -> [HealthAlert] {
        guard settings.history, kind == .pods ? pods.available : nodes.available else { return [] }
        if let cached = incidentCache[kind] { return cached }
        let items = issues.filter { $0.resource.kind == kind } + recovered.filter { $0.resource.kind == kind }
        incidentCache[kind] = items
        return items
    }
    var podHistory: [HealthSample] { pods.available || (mode == .stopped && scope != nil && podHistoryAllowed) ? history.samples(for: podKey) : [] }
    private var podHistoryAllowed = false
    var nodeHistory: [HealthSample] { nodes.available ? history.samples(for: nodeKey) : [] }

    struct Badge: Equatable {
        var count = 0
        var critical = false
        var incomplete = false
    }

    private let store: HealthStore
    private var history: HealthHistory
    private var podKey = ""
    private var nodeKey = ""
    private var podState = HealthTracker()
    private var nodeState = HealthTracker()
    private struct Correlations {
        var restartMembers: [String: [DesktopResourceReference]] = [:]
        var byNode: [DesktopResourceReference: [DesktopResourceReference]] = [:]
    }
    private var correlations: Correlations?
    private var mode = HealthFeed.Mode.stopped
    private var maximumSampleAge: TimeInterval { mode == .economy ? 165 : 85 }
    private var visible = false
    private var sleeping = false
    private var timer: Task<Void, Never>?
    private var processing: [DesktopResourceKind: Task<Void, Never>] = [:]
    private var notified: [String: [String: Date]] = [:]
    private var lastPruned = Date.distantPast
    private var lastSaved = Date.distantPast
    private var dirty = false
    private var lostSent = false
    var deliver: (String, String, String) -> Void

    init(directory: URL) {
        let storage = HealthStore(directory: directory)
        store = storage
        settings = storage.load(HealthSettings.self, named: "Settings.plist") ?? HealthSettings()
        history = storage.load(HealthHistory.self, named: "History.plist") ?? HealthHistory()
        deliver = { [weak notifications] in notifications?.send(title: $0, body: $1, identifier: $2) }
        prune(at: .now)
        feed.overviewSamples = { [weak self] connection in
            guard let self, self.scope?.connection == connection, self.settings.history else { return [] }
            return self.nodeHistory
        }
        feed.receive = { [weak self] in self?.receive($0, namespace: $1, kind: $2, result: $3, at: $4) }
    }

    deinit { timer?.cancel(); for task in processing.values { task.cancel() } }

    func configure(scope next: KubernetesLookupScope?, visible: Bool, sleeping: Bool = false) {
        self.visible = visible
        self.sleeping = sleeping
        let nextMode: HealthFeed.Mode = if sleeping || next == nil { .stopped }
            else if settings.background { settings.economy ? .economy : .standard }
            else { visible ? .visible : .stopped }
        guard next != scope || nextMode != mode else { return }
        let changed = scope != next
        let newCluster = scope?.connection != next?.connection
        if changed || nextMode == .stopped {
            processing.removeValue(forKey: .pods)?.cancel()
            podState = HealthTracker()
            if newCluster || nextMode == .stopped {
                processing.removeValue(forKey: .nodes)?.cancel()
                nodeState = HealthTracker()
            }
            lostSent = false
        }
        if changed {
            podHistoryAllowed = false
            scope = next
            podKey = next.map { HealthHistory.key(for: $0, nodes: false) } ?? ""
            nodeKey = next.map { HealthHistory.key(for: $0, nodes: true) } ?? ""
        }
        mode = nextMode
        timer?.cancel()
        timer = nil
        evaluate(at: .now)
        feed.configure(scope: next, mode: nextMode)
        if mode != .stopped {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard let self else { return }
                    self.evaluate(at: .now)
                }
            }
        } else if dirty { persist() }
    }

    func shutdown() {
        configure(scope: nil, visible: false)
        store.flush()
    }

    func refresh(_ kind: DesktopResourceKind? = nil) { feed.refresh(kind) }

    private func receive(_ connection: KubernetesConnection, namespace: DesktopNamespace, kind: DesktopResourceKind,
                         result: Result<[DesktopResourceRow], Error>, at date: Date) {
        guard let scope, scope.connection == connection, mode != .stopped,
              namespace == kind.inventoryNamespace(.named(scope.namespace)) else { return }
        processing[kind]?.cancel()
        switch result {
        case .failure(let error):
            let denial: DesktopAccessDenial?
            if case .accessDenied(let value, _) = error as? DesktopWatchFailure { denial = value }
            else { denial = (error as? DesktopReadError)?.accessDenial }
            // Do not surface raw kubectl diagnostics in the menu or the notification center.
            let message = switch denial {
            case .unauthorized: studioText("身份验证失败")
            case .forbidden: studioText("权限不足")
            case nil: studioText("无法更新，请检查集群连接")
            }
            if kind == .pods { podHistoryAllowed = false; podState.invalidate(message, at: date, connectionLost: denial == nil) }
            else { nodeState.invalidate(message, at: date, connectionLost: denial == nil) }
            evaluate(at: date)
        case .success(let rows):
            let reduction = Task.detached(priority: .utility) { HealthAnalysis(rows: rows, kind: kind, date: date) }
            processing[kind] = Task { [weak self] in
                let next = await withTaskCancellationHandler { await reduction.value } onCancel: { reduction.cancel() }
                guard !Task.isCancelled, let self, self.scope?.connection == connection,
                      kind == .nodes || self.scope == scope else { return }
                self.accept(next, kind: kind, at: date, evaluatedAt: .now)
            }
        }
    }

    func accept(_ analysis: HealthAnalysis, kind: DesktopResourceKind, at date: Date, evaluatedAt: Date? = nil) {
        let node = kind == .nodes
        let previous = node ? nodeState.analysis.summary.updatedAt : podState.analysis.summary.updatedAt
        // A borrowed desktop Watch may be older than the last successful LIST.
        // It must not roll back readiness, restart counters or an active episode.
        if let previous, date < previous { return }
        correlations = nil
        let startsSegment = previous.map { date.timeIntervalSince($0) > maximumSampleAge } ?? true
        // A fresh observation may arrive before a delayed expiry tick. Never
        // infer recovery, elapsed fault duration or restart deltas across that gap.
        if startsSegment && previous != nil {
            if node { nodeState.invalidate(nil, at: date) }
            else { podState.invalidate(nil, at: date) }
        }
        if node { nodeState.accept(analysis, at: date) }
        else { podHistoryAllowed = true; podState.accept(analysis, at: date) }
        if settings.history, scope != nil {
            let updated = history.append(analysis.summary, in: node ? nodeKey : podKey,
                                         restarts: node ? 0 : podState.restartDelta, at: date, startsSegment: startsSegment)
            dirty = dirty || updated
        }
        // Keep the observation's timestamp, but evaluate mute deadlines and
        // freshness for both channels at the time the snapshot was applied.
        evaluate(at: evaluatedAt ?? date)
    }

    private func key(_ alert: HealthAlert) -> String { alert.resource.kind == .nodes ? nodeKey : podKey }

    func mute(_ alert: HealthAlert, until date: Date) {
        guard isCurrent(alert) else { return }
        history.silence(alert.id, in: key(alert), until: date)
        persist()
        evaluate(at: .now)
    }

    func unmute(_ alert: HealthAlert) {
        guard isCurrent(alert) else { return }
        history.silence(alert.id, in: key(alert), until: nil)
        persist()
        evaluate(at: .now)
    }

    private func isCurrent(_ alert: HealthAlert) -> Bool {
        issues.contains { $0.id == alert.id && $0.since == alert.since && $0.resource == alert.resource }
    }

    func clearHistory() {
        var disabled = settings
        disabled.history = false
        history.prune(at: .now, settings: disabled)
        persist()
        objectWillChange.send()
        recovered = []
        incidentCache.removeAll()
        pods.restarts = podState.analysis.summary.restarts
    }

    private func prune(at date: Date) {
        history.prune(at: date, settings: settings)
        lastPruned = date
    }

    private func persist() {
        store.save(history, named: "History.plist")
        lastSaved = .now
        dirty = false
    }

    private func correlate(in namespace: String) -> Correlations {
        // Grouped replicas may run on different nodes. Join each member's exact
        // identity with its placement instead of using the first member's node.
        var result = Correlations()
        var affected = Set<DesktopResourceReference>()
        for issue in podState.issues.values {
            if issue.rule == .restarts { result.restartMembers[issue.alert.id] = issue.alert.members }
            for pod in issue.alert.members where pod.kind == .pods && pod.namespace == namespace && pod.uid?.isEmpty == false {
                affected.insert(pod)
            }
        }
        for issue in nodeState.issues.values {
            if affected.isEmpty { break }
            let node = issue.alert.resource
            guard node.uid?.isEmpty == false, let pods = podState.analysis.podsByNode[node.name] else { continue }
            // A Pod has one binding. Consume each exact identity at most once.
            let matched = pods.filter { affected.remove($0) != nil }
            if !matched.isEmpty { result.byNode[node] = matched }
        }
        return result
    }

    func evaluate(at now: Date) {
        if let date = podState.analysis.summary.updatedAt, now.timeIntervalSince(date) > maximumSampleAge {
            podState.invalidate(studioText("数据已过期"), at: now)
        }
        if let date = nodeState.analysis.summary.updatedAt, now.timeIntervalSince(date) > maximumSampleAge {
            nodeState.invalidate(studioText("数据已过期"), at: now)
        }
        let resolvedPods = podState.evaluate(settings, at: now) { history.silence(for: podKey, id: $0, at: now) }
        let resolvedNodes = nodeState.evaluate(settings, at: now) { history.silence(for: nodeKey, id: $0, at: now) }
        let resolved = resolvedPods + resolvedNodes
        if settings.history, !resolved.isEmpty {
            history.record(resolvedPods, in: podKey, at: now)
            history.record(resolvedNodes, in: nodeKey, at: now)
            dirty = true
        }
        let trimmed = now.timeIntervalSince(lastPruned) >= 60
        if trimmed { prune(at: now) }
        var newPods = podState.analysis.summary
        if newPods.available && settings.history {
            newPods.restarts = max(newPods.restarts, history.observedRestarts(in: podKey, at: now))
        }
        var newNodes = nodeState.analysis.summary
        var current: [HealthAlert] = []
        // Only rolling restart groups can change membership between snapshots.
        // Ordinary timer ticks, mute changes and threshold crossings reuse the join.
        let canCorrelate = newPods.available && newNodes.available && !podState.issues.isEmpty && !nodeState.issues.isEmpty
        if !canCorrelate { correlations = nil }
        var restartGroups = 0
        for finding in podState.issues.values {
            current.append(finding.alert)
            if finding.rule == .restarts, let cached = correlations {
                restartGroups += 1
                if cached.restartMembers[finding.alert.id] != finding.alert.members { correlations = nil }
            }
        }
        if let cached = correlations, restartGroups != cached.restartMembers.count { correlations = nil }
        for finding in nodeState.issues.values {
            var alert = finding.alert
            alert.relatedPods = podState.analysis.podsByNode[alert.resource.name] ?? []
            newNodes.affectedPods += alert.relatedPods.count
            if canCorrelate, !alert.relatedPods.isEmpty, let namespace = scope?.namespace {
                if correlations == nil { correlations = correlate(in: namespace) }
                alert.affectedPods = correlations?.byNode[alert.resource] ?? []
            }
            current.append(alert)
        }
        // Keep one ordering for the dashboard, alert center and notification badge.
        current.sort {
            if $0.stage != $1.stage { return $0.stage.rawValue < $1.stage.rawValue }
            if $0.severity != $1.severity { return $0.severity.rawValue > $1.severity.rawValue }
            if $0.since != $1.since { return $0.since < $1.since }
            return $0.id < $1.id
        }
        let issuesChanged = issues != current
        let updateHistory = trimmed || !resolved.isEmpty || pods.available != newPods.available || nodes.available != newNodes.available
        if issuesChanged || updateHistory { incidentCache.removeAll(keepingCapacity: true) }
        if newPods != pods || newNodes != nodes || issuesChanged || updateHistory {
            objectWillChange.send()
            pods = newPods
            nodes = newNodes
        }
        if issuesChanged {
            issues = current
            alerts = current.filter { $0.stage == .active }
            observing = current.filter { $0.stage == .observing }
            muted = current.filter { $0.stage == .muted }
            correlatedNodes = current.filter { !$0.affectedPods.isEmpty }
        }
        if updateHistory {
            let previousPods = pods.available ? history.resolutions(for: podKey, namespace: scope?.namespace ?? "") : []
            let previousNodes = nodes.available ? history.resolutions(for: nodeKey, namespace: "") : []
            recovered = (previousPods + previousNodes).sorted { ($0.recoveredAt ?? .distantPast) > ($1.recoveredAt ?? .distantPast) }
        }
        let next = mode != .stopped && settings.background && settings.showBadge
            ? Badge(count: alerts.count, critical: alerts.first?.severity == .failure,
                    incomplete: pods.error != nil || nodes.error != nil) : Badge()
        if badge != next { badge = next }
        updateNotifications(resolved: resolved, now: now)
        if dirty && (now.timeIntervalSince(lastSaved) >= 60 || !resolved.isEmpty) { persist() }
    }

    func matchesNotification(_ identifier: String) -> Bool {
        guard scope != nil else { return false }
        return identifier == "LEODeck.health.test" || identifier.hasPrefix(podKey + ".") || identifier.hasPrefix(nodeKey + ".")
    }

    private func updateNotifications(resolved: [HealthAlert], now: Date) {
        guard let scope else { return }
        let enabled = settings.notify && settings.background && mode != .stopped
        func identifier(_ item: HealthAlert) -> String {
            key(item) + "." + KubeconfigSnapshotStore.digest(Data(item.id.utf8))
        }
        func send(_ title: String, alert: HealthAlert?, id: String) {
            let detail: String
            if settings.hideDetails { detail = studioText("打开告警中心查看详情。") }
            else if let alert {
                let area = alert.resource.kind == .nodes ? studioText("全集群") : scope.namespace
                let extra = alert.members.count > 1 ? " × \(alert.members.count)" : ""
                detail = "\(scope.context.name) · \(area)\n\(alert.resource.name)\(extra) · \(alert.reason)"
            } else { detail = "\(scope.context.name) · \(scope.namespace)" }
            deliver(title, detail, id)
        }
        for item in resolved {
            let id = identifier(item)
            if notified[key(item)]?[item.id] != nil, enabled, settings.recovery,
               history.silence(for: key(item), id: item.id, at: now) == nil {
                send(studioText("故障已恢复"), alert: item, id: id)
            }
        }
        func reconcile(_ tracker: HealthTracker, in key: String) {
            guard tracker.analysis.summary.available else { return }
            if history.reconcileSilences(in: key, issues: tracker.issues, at: now) { dirty = true }
            if let sent = notified[key] {
                let remaining = sent.filter { tracker.issues[$0.key] != nil }
                notified[key] = remaining.isEmpty ? nil : remaining
            }
        }
        reconcile(podState, in: podKey)
        reconcile(nodeState, in: nodeKey)
        guard enabled else { return }
        let lost = [podState.unavailableSince, nodeState.unavailableSince].compactMap { $0 }.min()
        if let lost {
            if settings.disconnected && !lostSent && now.timeIntervalSince(lost) >= 60 {
                send(studioText("监控连接中断"), alert: nil, id: podKey + ".disconnected")
                lostSent = true
            }
        } else { lostSent = false }
        for item in alerts {
            guard item.severity == .failure ? settings.critical : settings.warning else { continue }
            let area = key(item)
            if let sent = notified[area]?[item.id],
               settings.repeatMinutes <= 0 || now.timeIntervalSince(sent) < Double(settings.repeatMinutes) * 60 { continue }
            if notified.count >= 16, notified[area] == nil,
               let oldest = notified.min(by: { ($0.value.values.max() ?? .distantPast) < ($1.value.values.max() ?? .distantPast) }) {
                notified[oldest.key] = nil
            }
            notified[area, default: [:]][item.id] = now
            send(item.severity == .failure ? studioText("严重故障") : studioText("一般警告"), alert: item, id: identifier(item))
        }
    }
}
