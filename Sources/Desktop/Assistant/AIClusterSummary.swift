import Foundation

enum AIChatMode: String, CaseIterable, Identifiable, Sendable {
    case general, cluster, resource
    var id: Self { self }
    var title: String {
        switch self {
        case .general: studioText("通用对话")
        case .cluster: studioText("集群对话")
        case .resource: studioText("资源诊断")
        }
    }
    var symbol: String {
        switch self {
        case .general: "bubble.left.and.bubble.right"
        case .cluster: "server.rack"
        case .resource: "shippingbox"
        }
    }
}

/// Only counts and closed-set status labels enter the model payload. Targets stay on this Mac.
struct AIClusterSummary: Sendable {
    var capturedAt: Date = .now
    var evidence: [AIEvidence] = []
    var notices: [String] = []
    var alerts: [String] = []
    var questions: [String] = []
    var categories: Set<DesktopResourceKind> = []
    var targets: [DesktopResourceReference] = []
    var stamps: [DesktopInventoryAccess.Stamp] = []
    var generation: UUID?
    var namespace: DesktopNamespace?

    mutating func include(_ kind: DesktopResourceKind, rows: [DesktopResourceRow], at now: Date) {
        var issues = [DesktopResourceRow]()
        var parts = ["total=\(rows.count)"]
        switch kind {
        case .nodes:
            issues = rows.filter { $0.nodeStatus?.readiness == .notReady || $0.nodeStatus?.conditions.isEmpty == false }
            parts.append("ready=\(rows.count { $0.nodeStatus?.readiness == .ready })")
            parts.append("notReady=\(rows.count { $0.nodeStatus?.readiness == .notReady })")
            parts.append("conditions=\(rows.count { $0.nodeStatus?.conditions.isEmpty == false })")
        case .pods:
            var counts: [DesktopPodState: Int] = [:]
            for row in rows {
                let state = DesktopPodState(row)
                counts[state, default: 0] += 1
                if state == .unready || state == .failure || (state == .waiting && row.podSchedulingBlocked) { issues.append(row) }
            }
            parts += DesktopPodState.allCases.compactMap { state in counts[state].map { "\(state.rawValue)=\($0)" } }
            parts.append("schedulingBlocked=\(rows.count { $0.podSchedulingBlocked })")
        case .jobs:
            issues = rows.filter {
                guard $0.batchStatus == .failed, let finished = $0.jobRun?.finished else { return false }
                return (0...86_400).contains(now.timeIntervalSince(finished))
            }
            parts += DesktopBatchStatus.primaryExecutions.map { status in "\(status.rawValue)=\(rows.count { $0.batchStatus == status })" }
            parts.append("failedLast24h=\(issues.count)")
        case .events:
            issues = rows.filter {
                guard $0.warning, let time = $0.eventDetail?.lastObserved else { return false }
                return (0...1800).contains(now.timeIntervalSince(time))
            }
            parts = ["warningsLast30m=\(issues.count)"]
        default: return
        }
        let isEvent = kind == .events
        evidence.append(.init(id: isEvent ? "E1" : "S\(evidence.count + 1)", kind: isEvent ? .event : .status,
                              title: kind.title, text: parts.joined(separator: " · "), source: .aggregate))
        if !issues.isEmpty {
            categories.insert(kind)
            alerts.append(kind.title + " × \(issues.count)")
            if !isEvent {
                targets += issues.prefix(6).map(\.reference).filter { $0.uid?.isEmpty == false }
            }
        }
    }

    mutating func includeMetrics(_ samples: [DesktopNodeMetric], nodes: [DesktopResourceRow], at now: Date) {
        let byName = Dictionary(nodes.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var parts = [String]()
        for (name, key) in [("CPU", \DesktopCompute.cpu), ("memory", \DesktopCompute.memory)] {
            let ratios = samples.compactMap { sample in
                byName[sample.metadata.name].flatMap { sample.fraction(key, of: $0, now: now) }
            }
            guard let maximum = ratios.max() else { continue }
            let high = ratios.count { $0 >= 0.9 }
            parts.append("\(name) max/allocatable=\(maximum.formatted(.percent)) · ≥90%=\(high)/\(ratios.count)")
            if high > 0 {
                categories.insert(.nodes)
                alerts.append("\(name) ≥90% × \(high)")
            }
        }
        if !parts.isEmpty {
            evidence.append(.init(id: "M1", kind: .status, title: studioText("节点资源"),
                                  text: parts.joined(separator: " · "), source: .aggregate))
        } else { notices.append(studioText("无可用的节点用量采样。")) }
    }

    static func recommendedQuestions(categories: Set<DesktopResourceKind>, hasMetrics: Bool) -> [String] {
        var questions = [studioText("当前有哪些异常迹象？应优先检查什么？")]
        if categories.contains(.pods) { questions.append(studioText("哪些 Pod 状态需要优先排查？")) }
        if categories.contains(.jobs) { questions.append(studioText("如何排查近期失败的 Job？")) }
        if categories.contains(.events) { questions.append(studioText("这些告警还需要哪些信息才能定位？")) }
        if hasMetrics { questions.append(studioText("节点是否存在资源压力？")) }
        if questions.count == 1 { questions.append(studioText("当前数据还缺少哪些检查？")) }
        return questions
    }
}

extension DesktopWorkspace {
    func aiClusterSummary() async throws -> AIClusterSummary {
        guard shows(.aiAssistant), let scope = pulseScope, !closed,
              inventoryAccess.authenticationIssue == nil else { throw CancellationError() }
        let version = revision
        let capturedNamespace = namespace
        var summary = AIClusterSummary(generation: connectionGeneration, namespace: namespace)
        var nodes = [DesktopResourceRow]()
        if scope.namespace == nil { summary.notices.append(studioText("未选择单一命名空间，仅汇总节点。")) }
        for kind in [DesktopResourceKind.nodes, .pods, .jobs, .events] {
            try Task.checkCancellation()
            guard let ns = scope.namespace(for: kind) else { continue }
            let access = DesktopInventoryAccess.Scope.list(kind, namespace: ns)
            do {
                guard inventoryAccess.allows(access) else { throw DesktopReadError(studioText("读取失败")) }
                let result = try await sharedResources(kind, in: scope.connection, namespace: ns,
                                                       revision: version, freshFor: .seconds(8))
                summary.stamps.append(inventoryAccess.stamp(for: access))
                summary.capturedAt = min(summary.capturedAt, result.updatedAt)
                summary.include(kind, rows: result.value, at: .now)
                if kind == .nodes { nodes = result.value }
            } catch {
                try Task.checkCancellation()
                summary.notices.append(studioText("无法汇总 \(kind.title)，请勿推断其状态。"))
            }
            guard !closed, scope == pulseScope, namespace == capturedNamespace, version == revision,
                  inventoryAccess.authenticationIssue == nil else { throw CancellationError() }
        }
        let metrics = DesktopInventoryAccess.Scope(resource: .nodeMetrics, namespace: .all)
        if !nodes.isEmpty && inventoryAccess.allows(metrics) {
            let ticket = inventoryAccess.ticket(for: metrics)
            let samples = try? await DesktopNodeMetric.list(in: scope.connection)
            if let samples, inventoryAccess.ticket(for: metrics) == ticket {
                summary.stamps.append(.init(scope: metrics, ticket: ticket))
                summary.includeMetrics(samples, nodes: nodes, at: .now)
            } else { summary.notices.append(studioText("无可用的节点用量采样。")) }
        }
        try Task.checkCancellation()
        guard scope == pulseScope, validAISummary(summary), !summary.evidence.isEmpty else {
            throw DesktopReadError(studioText("无法读取集群概览，请检查连接和读取权限。"))
        }
        summary.questions = AIClusterSummary.recommendedQuestions(categories: summary.categories,
            hasMetrics: summary.evidence.contains { $0.id == "M1" })
        return summary
    }

    func validAISummary(_ summary: AIClusterSummary) -> Bool {
        !closed && shows(.aiAssistant) && pulseScope != nil && namespace == summary.namespace &&
            connectionGeneration == summary.generation && inventoryAccess.authenticationIssue == nil &&
            summary.stamps.allSatisfy { $0.isVisible(in: inventoryAccess) }
    }
}
