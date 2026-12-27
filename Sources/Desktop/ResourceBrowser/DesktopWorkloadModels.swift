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
        var activeDeadlineSeconds: Int? = nil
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
                activeDeadlineSeconds: spec["activeDeadlineSeconds"] as? Int,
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

extension DesktopResourceRow {
    /// Restrict summaries to the rows already selected by the caller's access and filter checks.
    var podStage: String {
        if podPhase == "Succeeded" { return studioText("已完成") }
        if deletionStarted != nil { return studioText("终止中") }
        if podPhase == "Pending" && node?.isEmpty != false { return studioText("尚未调度") }
        if pendingInitContainer != nil { return studioText("初始化") }
        if DesktopPodState(self) == .ready { return studioText("就绪") }
        if pod?.applicationContainers.contains(where: { $0.health?.state == "Terminated" ||
            (!$0.isRunning && $0.terminationExitCode != nil) }) == true { return studioText("应用容器退出") }
        return DesktopPodState(self).title
    }

    var pendingInitContainer: PodResult.Container? {
        guard podPhase == "Pending", node?.isEmpty == false else { return nil }
        return pod?.containers.first {
            $0.health?.isInitialization == true && !$0.isRunning && $0.health?.reason != "Completed"
        }
    }

    var blockingCondition: String? {
        let conditions = pod?.conditions ?? []
        for type in ["PodScheduled", "PodReadyToStartContainers", "Initialized", "ContainersReady"] {
            if conditions.contains(where: { $0.type == type && $0.status != "True" }) { return type }
        }
        if let gate = readinessGates.sorted().first(where: { type in
            !conditions.contains(where: { $0.type == type && $0.status == "True" })
        }) { return gate }
        return conditions.first { $0.type == "Ready" && $0.status != "True" }?.type
    }

    static func stageCounts(_ pods: [Self]) -> [String] {
        Dictionary(grouping: pods, by: \.podStage).map { $0.key + " · " + String($0.value.count) }.sorted()
    }

    static func imageDifferences(_ siblings: [Self]) -> [String] {
        let names = Set(siblings.flatMap { $0.pod?.containers.map(\.name) ?? [] })
        var lines = [String]()
        for name in names.sorted() {
            var examples = [String: String]()
            var missing = 0
            for sibling in siblings {
                let value = sibling.pod?.containers.first { $0.name == name }?.imageID
                guard let value, !value.isEmpty else { missing += 1; continue }
                examples[value] = sibling.name
            }
            guard examples.count > 1 || missing > 0 else { continue }
            lines.append(name + " · " + studioText("同修订的可见副本有 \(examples.count) 种镜像标识，未上报 \(missing) 个。先核对容器平台和镜像来源。"))
            lines += examples.keys.sorted().prefix(3).map { (examples[$0] ?? "—") + " · " + $0 }
        }
        return lines
    }

    func eligibleChildren(_ children: [Self]) -> [Self] {
        guard reference.uid?.isEmpty == false else { return [] }
        return children.filter {
            $0.reference.kind == .pods && $0.namespace == namespace && $0.controllerOwner == reference &&
                $0.reference.uid?.isEmpty == false
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func batchWindow(at date: Date?, runs: [Self]?) -> [String] {
        guard case .cronJob(let policy) = workloadDetails, let timing = cronTiming else { return [] }
        let zone = timing.timeZoneName ?? studioText("未知")
        let deadline = policy.startingDeadline.map { String($0) + "s" } ?? "—"
        var lines = [
            studioText("时区 \(zone) · 启动期限 \(deadline)"),
            studioText("保留成功 \(policy.successfulHistoryLimit) 次 · 失败 \(policy.failedHistoryLimit) 次")
        ]
        if let ttl = policy.historyTTL { lines.append("TTL · \(ttl)s") }
        if let date, !timing.suspended, let next = timing.prediction(after: date).date {
            let remaining = Int(next.timeIntervalSince(date).rounded(.up))
            lines.append(studioText("距离下次预计触发 \(remaining) 秒"))
        }
        switch timing.concurrencyPolicy {
        case "Forbid": lines.append(studioText("Forbid · 上次仍在运行时跳过本次。"))
        case "Replace": lines.append(studioText("Replace · 到期时替换未完成的运行。"))
        case "Allow": lines.append(studioText("Allow · 同一计划允许并发。"))
        default: lines.append(timing.concurrencyPolicy)
        }
        guard reference.uid?.isEmpty == false, let runs, let date else { return lines }
        let owned = runs.filter { $0.cronJobOwner == reference && $0.namespace == namespace }
        for run in owned where timing.activeJobUIDs.contains(run.reference.uid ?? "") {
            if let started = run.jobRun?.started, started <= date, run.jobRun?.finished == nil {
                lines.append(run.name + " · " + studioText("已运行 \(Int(date.timeIntervalSince(started))) 秒"))
            }
        }
        if let last = timing.lastScheduled, !owned.contains(where: { !$0.isManuallyTriggeredJob && $0.jobScheduledAt == last }) {
            lines.append(studioText("未匹配 \(last.formatted()) 的预定时间。核对时间戳缺失、历史清理及读取范围。"))
        }
        return lines
    }
}
