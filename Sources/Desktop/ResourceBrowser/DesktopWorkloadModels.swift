import Foundation

struct DesktopWorkloadProgress: Sendable {
    let desired: Int?
    let current: Int?
    let updated: Int?
    let ready: Int?
    let available: Int?
    let currentGeneration: Bool?

    var readiness: String { "\(ready?.formatted() ?? "—")/\(desired?.formatted() ?? "—")" }

    var readinessSegments: (available: Double, readyOnly: Double)? {
        guard let desired, desired > 0, let ready, let available, currentGeneration != false else { return nil }
        let readyFraction = Double(min(max(ready, 0), desired)) / Double(desired)
        let availableFraction = min(readyFraction, Double(max(available, 0)) / Double(desired))
        return (availableFraction, readyFraction - availableFraction)
    }

    init?(kind: DesktopResourceKind, metadata: [String: Any], spec: [String: Any], state: [String: Any]) {
        if let generation = metadata["generation"] as? Int {
            currentGeneration = (state["observedGeneration"] as? Int).map { $0 >= generation } ?? (kind.hasReplicaWorkbench ? false : nil)
        } else {
            currentGeneration = nil
        }
        // These optional counters are omitted by the API when zero. Before the controller
        // observes the spec, an omitted counter has no confirmed value.
        let observed = currentGeneration == true || (currentGeneration == nil && state["replicas"] is Int)
        let zero: Int? = kind.hasReplicaWorkbench && observed ? 0 : nil
        switch kind {
        case .deployments, .replicasets, .statefulsets:
            desired = (spec["replicas"] as? Int) ?? (kind.hasReplicaWorkbench ? 1 : nil)
            current = (state["replicas"] as? Int) ?? zero
            updated = (state["updatedReplicas"] as? Int) ?? (kind == .deployments ? zero : nil)
            ready = (state["readyReplicas"] as? Int) ?? zero
            available = (state["availableReplicas"] as? Int) ?? zero
        case .daemonsets:
            desired = state["desiredNumberScheduled"] as? Int
            current = state["currentNumberScheduled"] as? Int
            updated = state["updatedNumberScheduled"] as? Int
            ready = state["numberReady"] as? Int
            available = state["numberAvailable"] as? Int
        default:
            return nil
        }
    }
}

extension DesktopResourceKind {
    var hasReplicaWorkbench: Bool { self == .deployments || self == .replicasets }
}

enum DesktopWorkloadStatus: String, CaseIterable, Identifiable, Sendable {
    case healthy, rolling, adjusting, paused, attention, failed, idle, unknown

    var id: Self { self }

    static func states(for kind: DesktopResourceKind) -> [Self] {
        kind == .deployments ? [.healthy, .rolling, .paused, .attention, .failed, .idle, .unknown]
            : [.healthy, .adjusting, .attention, .failed, .idle, .unknown]
    }

    var title: String {
        switch self {
        case .healthy: studioText("正常")
        case .rolling: studioText("发布中")
        case .adjusting: studioText("副本调整中")
        case .paused: studioText("已暂停")
        case .attention: studioText("可用性不足")
        case .failed: studioText("失败")
        case .idle: studioText("已缩至零")
        case .unknown: studioText("状态待确认")
        }
    }

    var severity: StudioStatusSeverity {
        switch self {
        case .healthy: .healthy
        case .attention: .attention
        case .failed: .failure
        default: .neutral
        }
    }
}

struct DesktopWorkloadHealth: Sendable {
    let status: DesktopWorkloadStatus
    var reason: String? = nil
    var message: String? = nil

    static func read(kind: DesktopResourceKind, progress: DesktopWorkloadProgress, spec: [String: Any], state: [String: Any])
        -> Self {
        let deployment = kind == .deployments
        guard progress.currentGeneration != false else { return .init(status: .unknown) }
        let conditions = state["conditions"] as? [[String: Any]] ?? []
        func condition(_ type: String, _ value: String) -> [String: Any]? {
            conditions.first { $0["type"] as? String == type && $0["status"] as? String == value }
        }
        func health(_ status: DesktopWorkloadStatus, _ condition: [String: Any]) -> Self {
            .init(status: status, reason: condition["reason"] as? String, message: condition["message"] as? String)
        }
        if deployment, let blocked = condition("Progressing", "False"),
           blocked["reason"] as? String == "ProgressDeadlineExceeded" { return health(.failed, blocked) }
        if let failure = condition("ReplicaFailure", "True") { return health(.failed, failure) }
        if deployment, spec["paused"] as? Bool == true { return .init(status: .paused) }
        guard let desired = progress.desired, let current = progress.current else { return .init(status: .unknown) }
        if desired == 0, current == 0 { return .init(status: .idle) }
        if deployment, let unavailable = condition("Available", "False") { return health(.attention, unavailable) }
        guard let available = progress.available, let ready = progress.ready else { return .init(status: .unknown) }
        if deployment {
            if let updated = progress.updated, updated != desired || current != updated { return .init(status: .rolling) }
            if let progressing = condition("Progressing", "True"),
               ["NewReplicaSetCreated", "FoundNewReplicaSet", "ReplicaSetUpdated"].contains(progressing["reason"] as? String ?? ""),
               available < desired { return .init(status: .rolling) }
            return .init(status: available >= desired && ready >= desired ? .healthy : .attention)
        }
        if current != desired { return .init(status: .adjusting) }
        return .init(status: available >= desired && ready >= desired ? .healthy : .attention)
    }
}

enum DesktopDeploymentReplicaDisplay: Equatable {
    case waiting
    case summary(String)
    case details(note: String?)

    init(progress: DesktopWorkloadProgress, status: DesktopWorkloadStatus) {
        guard progress.currentGeneration != false else { self = .waiting; return }
        guard let desired = progress.desired else { self = .details(note: nil); return }

        // Keep the counts visible during surges and while a failure or pause is active.
        if progress.current == desired, progress.ready == desired,
           progress.available == desired, progress.updated == desired {
            if status == .idle {
                self = .summary(studioText("已缩至零，无运行副本"))
                return
            }
            if status == .healthy {
                self = .summary(desired == 1 ? studioText("1 个副本已就绪、可用且已更新")
                    : studioText("\(desired.formatted()) 个副本均已就绪、可用且已更新"))
                return
            }
        }

        if let available = progress.available, available < desired {
            self = .details(note: studioText("可用副本比目标少 \((desired - available).formatted()) 个"))
        } else if let updated = progress.updated, updated < desired {
            self = .details(note: studioText("还有 \((desired - updated).formatted()) 个目标副本待更新"))
        } else {
            self = .details(note: nil)
        }
    }

    func showsMetrics(expanded: Bool) -> Bool {
        switch self {
        case .waiting: false
        case .summary: expanded
        case .details: true
        }
    }
}

enum DesktopReplicaOwnership: String, CaseIterable, Identifiable {
    case managed, independent, unavailable, other

    var id: Self { self }

    var title: String {
        switch self {
        case .managed: studioText("由 Deployment 管理")
        case .independent: studioText("独立 ReplicaSet")
        case .unavailable: studioText("上级不可见")
        case .other: studioText("其他控制器")
        }
    }
}

struct DesktopDeploymentRevisions {
    let active: [DesktopResourceRow]
    let history: [DesktopResourceRow]

    init(deployment: DesktopResourceRow, replicas: [DesktopResourceRow]) {
        let revisions = replicas.sorted {
            if ($0.workloadRevision ?? 0) != ($1.workloadRevision ?? 0) {
                return ($0.workloadRevision ?? 0) > ($1.workloadRevision ?? 0)
            }
            return ($0.created, $0.name) > ($1.created, $1.name)
        }
        let historical = revisions.filter { replica in
            guard let revision = replica.workloadRevision, let current = deployment.workloadRevision,
                  revision < current, let progress = replica.workloadProgress else { return false }
            return progress.currentGeneration != false && progress.desired == 0 && progress.current == 0
        }
        let archived = Set(historical.map(\.id))
        active = revisions.filter { !archived.contains($0.id) }
        history = historical
    }

    static func role(of replica: DesktopResourceRow, in deployment: DesktopResourceRow) -> String? {
        guard let revision = replica.workloadRevision, let current = deployment.workloadRevision else { return nil }
        if revision == current {
            return studioText(deployment.workloadStatus == .rolling ? "新修订" : "当前修订")
        }
        return revision < current ? studioText("旧修订") : nil
    }
}

enum DesktopWorkloadDetails: Sendable {
    struct Rollout: Sendable {
        let strategy: String?
        let maxSurge: String?
        let maxUnavailable: String?
        let revision: String?
        let images: [String]
    }

    struct ReplicaTemplate: Sendable {
        let selectors: [String]
        let images: [String]
    }

    struct JobRun: Sendable {
        let completions: Int?
        let succeeded: Int?
        let active: Int?
        let failed: Int?
        let started: Date?
        let finished: Date?
        let images: [String]
        let failureReason: String?
        let failureMessage: String?
        var failureTarget = false

        var completion: String {
            let count = (succeeded ?? 0).formatted()
            return completions.map { count + "/" + $0.formatted() } ?? count
        }
    }

    struct Schedule: Sendable {
        let active: Int?
        let concurrencyPolicy: String?
        let lastSuccessful: Date?
        let successfulHistoryLimit: Int
        let failedHistoryLimit: Int
        let startingDeadline: Int?
        let historyTTL: Int?
    }

    case deployment(Rollout)
    case replicaSet(ReplicaTemplate)
    case job(JobRun)
    case cronJob(Schedule)

    init?(kind: DesktopResourceKind, spec: [String: Any], status: [String: Any], annotations: [String: String]) {
        switch kind {
        case .deployments:
            let strategy = spec["strategy"] as? [String: Any]
            let rolling = strategy?["rollingUpdate"] as? [String: Any]
            self = .deployment(.init(strategy: strategy?["type"] as? String,
                maxSurge: Self.scalar(rolling?["maxSurge"]), maxUnavailable: Self.scalar(rolling?["maxUnavailable"]),
                revision: annotations["deployment.kubernetes.io/revision"], images: Self.images(in: spec)))
        case .replicasets:
            let selector = spec["selector"] as? [String: Any]
            let matchLabels = selector?["matchLabels"] as? [String: String] ?? [:]
            var terms = matchLabels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            for expression in selector?["matchExpressions"] as? [[String: Any]] ?? [] {
                guard let key = expression["key"] as? String, let op = expression["operator"] as? String else { continue }
                let values = expression["values"] as? [String] ?? []
                terms.append(values.isEmpty ? "\(key) \(op)" : "\(key) \(op) (\(values.joined(separator: ", ")))")
            }
            self = .replicaSet(.init(selectors: terms, images: Self.images(in: spec)))
        case .jobs:
            let conditions = (status["conditions"] as? [[String: Any]] ?? []).filter { $0["status"] as? String == "True" }
            let failure = conditions.first { $0["type"] as? String == "Failed" }
                ?? conditions.first { $0["type"] as? String == "FailureTarget" }
            let terminalFailure = conditions.first { $0["type"] as? String == "Failed" }
            self = .job(.init(completions: spec["completions"] as? Int,
                succeeded: status["succeeded"] as? Int, active: status["active"] as? Int, failed: status["failed"] as? Int,
                started: DesktopCronJobTiming.timestamp(status["startTime"] as? String),
                finished: DesktopCronJobTiming.timestamp(status["completionTime"] as? String ?? terminalFailure?["lastTransitionTime"] as? String),
                images: Self.images(in: spec), failureReason: (failure?["reason"] as? String)?.trimmed,
                failureMessage: (failure?["message"] as? String)?.trimmed,
                failureTarget: conditions.contains { $0["type"] as? String == "FailureTarget" }))
        case .cronjobs:
            let template = spec["jobTemplate"] as? [String: Any]
            let jobSpec = template?["spec"] as? [String: Any]
            self = .cronJob(.init(active: (status["active"] as? [[String: Any]])?.count,
                concurrencyPolicy: spec["concurrencyPolicy"] as? String,
                lastSuccessful: DesktopCronJobTiming.timestamp(status["lastSuccessfulTime"] as? String),
                successfulHistoryLimit: spec["successfulJobsHistoryLimit"] as? Int ?? 3,
                failedHistoryLimit: spec["failedJobsHistoryLimit"] as? Int ?? 1,
                startingDeadline: spec["startingDeadlineSeconds"] as? Int,
                historyTTL: jobSpec?["ttlSecondsAfterFinished"] as? Int))
        default:
            return nil
        }
    }

    private static func scalar(_ value: Any?) -> String? {
        (value as? String) ?? (value as? Int)?.description
    }

    private static func images(in spec: [String: Any]) -> [String] {
        let template = spec["template"] as? [String: Any]
        let pod = template?["spec"] as? [String: Any]
        return (pod?["containers"] as? [[String: Any]] ?? []).compactMap { $0["image"] as? String }
    }
}
