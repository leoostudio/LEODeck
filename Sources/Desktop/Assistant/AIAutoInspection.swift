import Combine
import Foundation

/// Share a read budget across windows without retaining a connection, credential or conversation.
struct AIInspectionSchedule {
    struct Scope: Hashable {
        let environment: DesktopContextKey
        let namespace: DesktopNamespace
    }

    private struct Record {
        var next: ContinuousClock.Instant
        var published: [String] = []
        var affected = Set<String>()
        var sources = Set<DesktopInventoryAccess.Resource>()
    }

    static let interval = Duration.seconds(300)
    private var records: [Scope: Record] = [:]

    /// Reserve before awaiting kubectl. Failures and repeated setting changes still respect the interval.
    mutating func reserve(_ scope: Scope, now: ContinuousClock.Instant = .now) -> Duration {
        records = records.filter { $0.value.next.duration(to: now) < Self.interval * 2 }
        if let record = records[scope], now < record.next { return now.duration(to: record.next) }
        records[scope, default: .init(next: now)].next = now.advanced(by: Self.interval)
        return .zero
    }

    /// Don't treat missing data as recovery or lose an alert when the window has no free session.
    mutating func accept(_ summary: AIClusterSummary, in scope: Scope, now: Date = .now,
                         publish: (String) -> Bool) {
        guard let record = records[scope], !summary.evidence.isEmpty,
              (0..<30).contains(now.timeIntervalSince(summary.capturedAt)) else { return }
        let sources = Set(summary.stamps.map(\.scope.resource))
        if summary.alerts.isEmpty {
            // A node-only overview or a cluster without metrics may always have notices.
            // Recovery needs coverage of the affected sources, not every possible source.
            if summary.notices.isEmpty || (!record.sources.isEmpty && record.sources.isSubset(of: sources)) {
                records[scope] = Record(next: record.next)
            }
            return
        }
        let alerts = summary.alerts.sorted()
        let affected = Set(summary.targets.compactMap(\.uid))
        guard alerts != record.published || affected != record.affected,
              publish(Self.analysis(of: summary)) else { return }
        let relevant = sources.filter {
            if case .list(let kind) = $0 { return summary.categories.contains(kind) }
            return $0 == .nodeMetrics && summary.categories.contains(.nodes)
        }
        records[scope] = Record(next: record.next, published: alerts, affected: affected, sources: relevant)
    }

    private static func analysis(of summary: AIClusterSummary) -> String {
        var lines = summary.alerts
        if summary.categories.contains(.nodes) {
            lines.append(studioText("先检查未就绪节点的条件和资源压力，再核对异常 Pod 是否集中在同一节点。"))
        }
        if summary.categories.contains(.pods) {
            lines.append(studioText("按工作负载查看异常 Pod，核对最近发布、调度事件和容器退出原因。"))
        }
        if summary.categories.contains(.jobs) {
            lines.append(studioText("检查失败 Job 的重试次数和最后一个 Pod 的退出状态。"))
        }
        if summary.categories.contains(.events) || summary.categories.isEmpty {
            lines.append(studioText("按时间核对告警和资源状态，确认异常是否仍在持续。"))
        }
        if !summary.notices.isEmpty {
            lines.append(studioText("部分数据不可用，以上建议仅基于已读取的状态。"))
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class AIAutoInspection {
    static let enabledKey = "aiAutoInspection.enabled"
    static let offlineKey = "aiAutoInspection.offlineIdentity"
    private static var schedule = AIInspectionSchedule()

    /// Bind opt-in to the exact local executable, arguments and model. No API or agent CLI fallback.
    static func allowsOffline(_ provider: AIProviderConfiguration, defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: enabledKey), case .cli = provider,
              let approved = defaults.string(forKey: offlineKey), !approved.isEmpty,
              let identity = try? AIConnectionIdentity(provider) else { return false }
        return approved == identity.digest
    }

    private weak var workspace: DesktopWorkspace?
    private let defaults: UserDefaults
    private var updates: AnyCancellable?
    private var task: Task<Void, Never>?
    private var runningPolicy: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func start(_ workspace: DesktopWorkspace) {
        guard self.workspace !== workspace else { synchronize(); return }
        stop()
        self.workspace = workspace
        let settings = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .map { _ in () }
        updates = workspace.$windowMinimized.dropFirst().map { _ in () }
            .merge(with: settings)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.synchronize() }
        synchronize()
    }

    func stop() {
        updates = nil
        cancel()
        workspace = nil
    }

    private func cancel() {
        guard runningPolicy != nil else { return }
        runningPolicy = nil
        task?.cancel()
        task = nil
        workspace?.aiAssistant.stopAutomaticAnalysis()
    }

    private func policy(for workspace: DesktopWorkspace) -> String? {
        guard !workspace.closed, workspace.shows(.aiAssistant), workspace.connection != nil,
              !workspace.windowMinimized, defaults.bool(forKey: Self.enabledKey) else { return nil }
        return defaults.string(forKey: Self.offlineKey) ?? ""
    }

    private func synchronize() {
        guard let workspace else { return }
        let policy = policy(for: workspace)
        guard policy != runningPolicy else { return }
        cancel()
        guard let policy else { return }
        runningPolicy = policy
        task = Task { [weak self] in
            while !Task.isCancelled, let wait = await self?.inspect() {
                do { try await Task.sleep(for: wait) } catch { return }
            }
        }
    }

    private func inspect() async -> Duration? {
        guard let workspace, !workspace.closed else { return nil }
        let interval = AIInspectionSchedule.interval
        guard let connection = workspace.pulseScope?.connection,
              workspace.inventoryAccess.authenticationIssue == nil,
              let runningPolicy, policy(for: workspace) == runningPolicy else { return interval }
        let scope = AIInspectionSchedule.Scope(environment: connection.environmentScope, namespace: workspace.namespace)
        let wait = Self.schedule.reserve(scope)
        guard wait == .zero else { return wait }
        let generation = workspace.connectionGeneration
        let summary = try? await CommandHistory.$source.withValue(.backgroundRefresh) {
            try await workspace.aiClusterSummary()
        }
        guard !Task.isCancelled, let summary, policy(for: workspace) == runningPolicy,
              workspace.connectionGeneration == generation, workspace.pulseScope?.connection == connection,
              workspace.namespace == scope.namespace, workspace.inventoryAccess.authenticationIssue == nil else { return interval }
        Self.schedule.accept(summary, in: scope) { workspace.postAIInspection(summary, analysis: $0) }
        return interval
    }
}
