import Combine
import Foundation

enum DesktopBetaFeature: String, CaseIterable, Identifiable {
    case cluster, rbac, tools, aiAssistant

    var id: Self { self }
    var defaultsKey: String { "desktop.betaFeatures." + rawValue }

    var title: String {
        switch self {
        case .cluster: studioText("集群")
        case .rbac: "RBAC"
        case .tools: studioText("工具")
        case .aiAssistant: studioText("AI 助手")
        }
    }
}

@MainActor
final class DesktopBetaPreferences: ObservableObject {
    @Published private(set) var enabled: Set<DesktopBetaFeature>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = Set(DesktopBetaFeature.allCases.filter { defaults.bool(forKey: $0.defaultsKey) })
    }

    func setEnabled(_ isEnabled: Bool, for feature: DesktopBetaFeature) {
        guard enabled.contains(feature) != isEnabled else { return }
        defaults.set(isEnabled, forKey: feature.defaultsKey)
        if isEnabled { enabled.insert(feature) } else { enabled.remove(feature) }
    }
}

enum DesktopResourceGroup: String, CaseIterable {
    case workloads = "工作负载"
    case network = "网络"
    case storage = "存储"
    case configuration = "配置"
    case cluster = "集群"
    case access = "RBAC"
    case discovered = "更多资源"

    var betaFeature: DesktopBetaFeature? {
        switch self {
        case .cluster: .cluster
        case .access: .rbac
        case .workloads, .network, .storage, .configuration, .discovered: nil
        }
    }
}

enum DesktopResourceKind: Hashable, Identifiable, Sendable {
    case pods, deployments, replicasets, statefulsets, daemonsets, jobs, cronjobs
    case services, ingresses, persistentvolumeclaims, configmaps, secrets
    case nodes, namespaces, events, horizontalpodautoscalers
    case serviceaccounts, roles, rolebindings, clusterroles, clusterrolebindings
    case discovered(DesktopAPIResource)

    static let allCases: [Self] = [.pods, .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs,
        .services, .ingresses, .persistentvolumeclaims, .configmaps, .secrets, .nodes, .namespaces, .events, .horizontalpodautoscalers,
        .serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings]

    var rawValue: String {
        switch self {
        case .pods: "pods"
        case .deployments: "deployments"
        case .replicasets: "replicasets"
        case .statefulsets: "statefulsets"
        case .daemonsets: "daemonsets"
        case .jobs: "jobs"
        case .cronjobs: "cronjobs"
        case .services: "services"
        case .ingresses: "ingresses"
        case .persistentvolumeclaims: "persistentvolumeclaims"
        case .configmaps: "configmaps"
        case .secrets: "secrets"
        case .nodes: "nodes"
        case .namespaces: "namespaces"
        case .events: "events"
        case .horizontalpodautoscalers: "horizontalpodautoscalers"
        case .serviceaccounts: "serviceaccounts"
        case .roles: "roles"
        case .rolebindings: "rolebindings"
        case .clusterroles: "clusterroles"
        case .clusterrolebindings: "clusterrolebindings"
        case .discovered(let api): api.argument
        }
    }

    init?(rawValue: String) {
        guard let candidate = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = candidate
    }

    var apiGroup: String {
        switch self {
        case .deployments, .replicasets, .statefulsets, .daemonsets: "apps"
        case .jobs, .cronjobs: "batch"
        case .ingresses: "networking.k8s.io"
        case .horizontalpodautoscalers: "autoscaling"
        case .roles, .rolebindings, .clusterroles, .clusterrolebindings: "rbac.authorization.k8s.io"
        case .discovered(let api): api.group
        default: ""
        }
    }

    var resourcePlural: String {
        if case .discovered(let api) = self { return api.name }
        return rawValue
    }

    var apiVersion: String {
        if case .discovered(let api) = self { return api.version }
        return self == .horizontalpodautoscalers ? "v2" : "v1"
    }

    var supportsSharedSnapshot: Bool {
        switch self {
        case .pods, .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs, .services, .nodes, .events: true
        default: false
        }
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .pods: "Pods"
        case .deployments: "Deployments"
        case .replicasets: "ReplicaSets"
        case .statefulsets: "StatefulSets"
        case .daemonsets: "DaemonSets"
        case .jobs: "Jobs"
        case .cronjobs: "CronJobs"
        case .services: "Services"
        case .ingresses: "Ingress"
        case .persistentvolumeclaims: "PVCs"
        case .configmaps: "ConfigMaps"
        case .secrets: "Secrets"
        case .nodes: "Nodes"
        case .namespaces: "Namespaces"
        case .events: "Events"
        case .horizontalpodautoscalers: "HPA"
        case .serviceaccounts: "ServiceAccounts"
        case .roles: "Roles"
        case .rolebindings: "RoleBindings"
        case .clusterroles: "ClusterRoles"
        case .clusterrolebindings: "ClusterRoleBindings"
        case .discovered(let api): api.kind
        }
    }

    var aliases: [String] {
        switch self {
        case .pods: ["po", "pod"]
        case .deployments: ["dp", "deploy", "deployment"]
        case .replicasets: ["rs", "replicaset"]
        case .statefulsets: ["sts", "statefulset"]
        case .daemonsets: ["ds", "daemonset"]
        case .jobs: ["job"]
        case .cronjobs: ["cj", "cronjob"]
        case .services: ["svc", "service"]
        case .ingresses: ["ing", "ingress"]
        case .persistentvolumeclaims: ["pvc", "persistentvolumeclaim"]
        case .configmaps: ["cm", "configmap"]
        case .secrets: ["sec", "secret"]
        case .nodes: ["no", "node"]
        case .namespaces: ["ns", "namespace"]
        case .events: ["ev", "event"]
        case .horizontalpodautoscalers: ["hpa", "horizontalpodautoscaler"]
        case .serviceaccounts: ["sa", "serviceaccount"]
        case .roles: ["role"]
        case .rolebindings: ["rb", "rolebinding"]
        case .clusterroles: ["cr", "clusterrole"]
        case .clusterrolebindings: ["crb", "clusterrolebinding"]
        case .discovered(let api): [api.name, api.singularName, api.group, api.groupVersion] + api.shortNames
        }
    }

    var group: DesktopResourceGroup {
        switch self {
        case .pods, .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs: .workloads
        case .services, .ingresses: .network
        case .persistentvolumeclaims: .storage
        case .configmaps, .secrets: .configuration
        case .nodes, .namespaces, .events, .horizontalpodautoscalers: .cluster
        case .serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings: .access
        case .discovered: .discovered
        }
    }

    var symbol: String {
        switch self {
        case .pods: "shippingbox"
        case .deployments: "square.stack.3d.up"
        case .replicasets: "square.on.square"
        case .statefulsets: "square.stack"
        case .daemonsets: "square.grid.2x2"
        case .jobs: "checkmark.circle"
        case .cronjobs: "clock"
        case .services: "point.3.connected.trianglepath.dotted"
        case .ingresses: "arrow.triangle.branch"
        case .persistentvolumeclaims: "internaldrive"
        case .configmaps: "list.bullet.rectangle"
        case .secrets: "lock"
        case .nodes: "server.rack"
        case .namespaces: "folder"
        case .events: "clock.arrow.circlepath"
        case .horizontalpodautoscalers: "arrow.up.and.down"
        case .serviceaccounts: "person.crop.circle"
        case .roles, .clusterroles: "lock.shield"
        case .rolebindings, .clusterrolebindings: "link"
        case .discovered: "square.stack.3d.up"
        }
    }

    var clusterScoped: Bool {
        if case .discovered(let api) = self { return !api.namespaced }
        return [.nodes, .namespaces, .clusterroles, .clusterrolebindings].contains(self)
    }

    var configurationKind: KubernetesResourceKind? {
        switch self {
        case .configmaps: .configMap
        case .secrets: .secret
        default: nil
        }
    }

    init?(spelling: String) {
        let normalized = spelling.lowercased()
        guard let match = Self.allCases.first(where: { $0.rawValue == normalized || $0.aliases.contains(normalized) })
        else { return nil }
        self = match
    }

    var presetKind: KubernetesResourceKind? {
        switch self {
        case .pods: .pod
        case .deployments: .deployment
        case .replicasets: .replicaSet
        case .statefulsets: .statefulSet
        case .daemonsets: .daemonSet
        case .services: .service
        default: nil
        }
    }

    var query: Query? {
        switch self {
        case .pods: .pods
        case .deployments: .deployments
        case .services: .services
        case .ingresses: .ingress
        case .persistentvolumeclaims: .claims
        case .nodes: .nodes
        case .events: .events
        case .horizontalpodautoscalers: .autoscalers
        default: nil
        }
    }
}

enum DesktopNamespace: Codable, Hashable, Sendable {
    case named(String)
    case all
    case configured([String])

    var name: String? {
        if case .named(let name) = self { return name }
        return nil
    }

    var title: String {
        switch self {
        case .named(let name): name
        case .all: studioText("全部命名空间")
        case .configured(let names): studioText("已配置的 \(names.count.formatted()) 个命名空间")
        }
    }

    var isAggregate: Bool { name == nil }

    var configuredNames: [String]? {
        if case .configured(let names) = self { return names }
        return nil
    }

    func contains(_ name: String) -> Bool {
        switch self {
        case .named(let selected): name == selected
        case .all: true
        case .configured(let names): names.contains(name)
        }
    }

    var listArguments: [String] {
        switch self {
        case .named(let name): ["--namespace", name]
        case .all: ["--all-namespaces"]
        case .configured: preconditionFailure("Read each configured namespace separately.")
        }
    }
}

extension DesktopResourceKind {
    func inventoryNamespace(_ namespace: DesktopNamespace) -> DesktopNamespace {
        if !clusterScoped || (self == .namespaces && namespace.configuredNames != nil) { return namespace }
        return .all
    }
}

struct DesktopListRequest: Hashable, Sendable {
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let kind: DesktopResourceKind
    let selector: String
    let owner: DesktopResourceReference?
    var includesBatchResources = false
}

struct DesktopResourceList: Sendable {
    let rows: [DesktopResourceRow]
    let version: String?
}

struct DesktopResourceReference: Hashable, Sendable {
    let kind: DesktopResourceKind
    let name: String
    let namespace: String
    let uid: String?
}

enum DesktopBatchStatus: String, CaseIterable, Identifiable, Sendable {
    case enabled, paused, running, succeeded, failed, waiting, suspended, finishing

    var id: Self { self }
    static let schedules: [Self] = [.enabled, .paused]
    static let primaryExecutions: [Self] = [.running, .succeeded, .failed, .waiting]

    var title: String {
        switch self {
        case .enabled: studioText("调度启用")
        case .paused: studioText("调度已暂停")
        case .running: studioText("运行中")
        case .succeeded: studioText("成功")
        case .failed: studioText("失败")
        case .waiting: studioText("等待中")
        case .suspended: studioText("已挂起")
        case .finishing: studioText("收尾中")
        }
    }

    init?(kind: DesktopResourceKind, spec: [String: Any], status: [String: Any]) {
        let suspended = spec["suspend"] as? Bool == true
        switch kind {
        case .cronjobs:
            self = suspended ? .paused : .enabled
        case .jobs:
            let conditions = Set((status["conditions"] as? [[String: Any]] ?? []).compactMap {
                $0["status"] as? String == "True" ? $0["type"] as? String : nil
            })
            if conditions.contains("Failed") { self = .failed }
            else if conditions.contains("Complete") { self = .succeeded }
            else if suspended || conditions.contains("Suspended") { self = .suspended }
            else if !conditions.isDisjoint(with: ["FailureTarget", "SuccessCriteriaMet"]) { self = .finishing }
            else if (status["active"] as? Int ?? 0) > 0 { self = .running }
            else { self = .waiting }
        default:
            return nil
        }
    }
}

struct DesktopBatchOutline {
    struct Plan: Identifiable {
        let row: DesktopResourceRow
        let runs: [DesktopResourceRow]
        var id: DesktopResourceRow.ID { row.id }
    }

    let plans: [Plan]
    let standalone: [DesktopResourceRow]
    let ungrouped: [DesktopResourceRow]

    private(set) var matchingIDs: Set<DesktopResourceRow.ID> = []
    private(set) var matchCount = 0
    private(set) var matchingPlanCount = 0
    private(set) var counts: [DesktopBatchStatus: Int] = [:]

    init(plans availablePlans: [DesktopResourceRow], candidates: [DesktopResourceRow], statuses: Set<DesktopBatchStatus>,
         sort: ([DesktopResourceRow]) -> [DesktopResourceRow]) {
        let owners = Set(availablePlans.lazy.filter { $0.reference.uid != nil }.map(\.reference))
        var matchingPlans: Set<DesktopResourceReference> = []
        var children: [DesktopResourceReference: [DesktopResourceRow]] = [:]
        var standalone: [DesktopResourceRow] = []
        var ungrouped: [DesktopResourceRow] = []
        for row in candidates {
            if let status = row.batchStatus { counts[status, default: 0] += 1 }
            guard statuses.isEmpty || row.batchStatus.map(statuses.contains) == true else { continue }
            matchCount += 1
            matchingIDs.insert(row.id)
            if row.reference.kind == .cronjobs {
                matchingPlans.insert(row.reference)
                matchingPlanCount += 1
            } else if let owner = row.cronJobOwner {
                if owners.contains(owner) { children[owner, default: []].append(row) }
                else { ungrouped.append(row) }
            } else {
                standalone.append(row)
            }
        }
        plans = availablePlans.compactMap { plan in
            let runs = children[plan.reference] ?? []
            guard matchingPlans.contains(plan.reference) || !runs.isEmpty else { return nil }
            return Plan(row: plan, runs: Self.recentFirst(runs))
        }
        self.standalone = sort(standalone)
        self.ungrouped = sort(ungrouped)
    }

    static func recentFirst(_ jobs: [DesktopResourceRow]) -> [DesktopResourceRow] {
        jobs.map { ($0, DesktopCronJobTiming.timestamp($0.created) ?? .distantPast) }
            .sorted { ($0.1, $0.0.id) > ($1.1, $1.0.id) }.map(\.0)
    }
}

struct DesktopEventDetail: Sendable {
    let target: DesktopResourceReference?
    let targetName: String
    let reason: String?
    private(set) var message: String
    let lastObserved: Date?
    let firstObserved: Date?
    let count: Int?
    private(set) var source: String?

    var sharedSummary: Self {
        var summary = self
        summary.message = ""
        summary.source = nil
        return summary
    }

    init(_ object: [String: Any], lastObserved: Date?) {
        let reference = (object["involvedObject"] ?? object["regarding"]) as? [String: Any] ?? [:]
        let kindName = reference["kind"] as? String ?? ""
        let name = reference["name"] as? String ?? ""
        let namespace = reference["namespace"] as? String ?? ""
        targetName = [kindName, name].filter { !$0.isEmpty }.joined(separator: "/")
        if let kind = DesktopResourceKind(spelling: kindName), KubernetesResourceKind.validName(name),
           kind.clusterScoped || KubernetesResourceKind.validNamespace(namespace),
           (reference["apiVersion"] as? String).map({
               $0.contains("/") ? !$0.hasPrefix("/") && $0.hasPrefix(kind.apiGroup + "/") : kind.apiGroup.isEmpty
           }) ?? true {
            target = .init(kind: kind, name: name, namespace: kind.clusterScoped ? "" : namespace, uid: reference["uid"] as? String)
        } else {
            target = nil
        }
        reason = object["reason"] as? String
        message = object["message"] as? String ?? object["note"] as? String ?? ""
        self.lastObserved = lastObserved
        firstObserved = DesktopCronJobTiming.timestamp((object["firstTimestamp"] ?? object["deprecatedFirstTimestamp"]
            ?? object["eventTime"] ?? (object["metadata"] as? [String: Any])?["creationTimestamp"]) as? String)
        let series = object["series"] as? [String: Any]
        let reportedCount = series?["count"] as? Int ?? object["count"] as? Int ?? object["deprecatedCount"] as? Int
        count = reportedCount.flatMap { $0 > 0 ? $0 : nil }
        let origin = (object["source"] ?? object["deprecatedSource"]) as? [String: Any]
        source = [origin?["component"] as? String, object["reportingController"] as? String, object["reportingComponent"] as? String]
            .compactMap { $0 }.first { !$0.isEmpty }
    }
}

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

struct DesktopNodeStatus: Sendable {
    enum Readiness: Sendable { case ready, notReady, unknown }

    let readiness: Readiness
    let schedulingDisabled: Bool
    let conditions: [String]
    let allocatable: DesktopCompute
    let internalIP: String?
    let podCapacity: String?

    init(spec: [String: Any], status: [String: Any]) {
        let reported = status["conditions"] as? [[String: Any]] ?? []
        let ready = reported.first { $0["type"] as? String == "Ready" }?["status"] as? String
        switch ready {
        case "True": readiness = .ready
        case "False": readiness = .notReady
        default: readiness = .unknown
        }
        schedulingDisabled = spec["unschedulable"] as? Bool == true
        let pressureTypes: Set<String> = ["MemoryPressure", "DiskPressure", "PIDPressure", "NetworkUnavailable"]
        conditions = reported.compactMap { condition in
            guard condition["status"] as? String == "True", let type = condition["type"] as? String,
                  pressureTypes.contains(type) else { return nil }
            return type
        }.sorted()
        allocatable = .init(resources: status["allocatable"] as? [String: String] ?? [:])
        podCapacity = allocatable.other["pods"]
        internalIP = (status["addresses"] as? [[String: String]])?.first { $0["type"] == "InternalIP" }?["address"]
    }
}

struct DesktopServiceDetails: Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case clusterIP = "ClusterIP"
        case loadBalancer = "LoadBalancer"
        case nodePort = "NodePort"
        case headless = "Headless"
        case externalName = "ExternalName"

        var id: Self { self }
    }

    struct Port: Sendable {
        let name: String?
        let number: Int
        let target: String
        let protocolName: String
        let nodePort: Int?

        init?(_ spec: [String: Any]) {
            guard let number = spec["port"] as? Int else { return nil }
            self.number = number
            name = (spec["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            target = spec["targetPort"] as? String ?? (spec["targetPort"] as? Int ?? number).description
            protocolName = spec["protocol"] as? String ?? "TCP"
            nodePort = spec["nodePort"] as? Int
        }
    }

    let type: String
    let clusterIPs: [String]
    let externalIPs: [String]
    let loadBalancerAddresses: [String]
    let externalName: String?
    let ports: [Port]

    var kind: Kind? { clusterIPs.first == "None" && type == "ClusterIP" ? .headless : Kind(rawValue: type) }
    var displayType: String { kind?.rawValue ?? type }
    var waitsForLoadBalancer: Bool { kind == .loadBalancer && loadBalancerAddresses.isEmpty }
    var searchableAddresses: [String] {
        clusterIPs.filter { $0 != "None" } + externalIPs + loadBalancerAddresses + [externalName].compactMap { $0 }
    }

    init(spec: [String: Any], status: [String: Any]) {
        type = spec["type"] as? String ?? "ClusterIP"
        let primaryIP = spec["clusterIP"] as? String
        clusterIPs = (spec["clusterIPs"] as? [String] ?? [primaryIP].compactMap { $0 }).filter { !$0.isEmpty }
        externalIPs = (spec["externalIPs"] as? [String] ?? []).filter { !$0.isEmpty }
        let loadBalancer = status["loadBalancer"] as? [String: Any]
        let ingress = loadBalancer?["ingress"] as? [[String: Any]] ?? []
        var seen: Set<String> = []
        loadBalancerAddresses = ingress.flatMap { [$0["hostname"] as? String, $0["ip"] as? String].compactMap { $0 } }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        externalName = (spec["externalName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ports = (spec["ports"] as? [[String: Any]] ?? []).compactMap(Port.init)
    }
}

struct DesktopResourceRow: Identifiable, Sendable {
    let reference: DesktopResourceReference
    let resourceVersion: String?
    let name: String
    let status: String
    let summary: String
    let created: String
    let warning: Bool
    let labels: [String: String]
    let annotations: [String: String]
    private(set) var configurationKeyCount: Int?
    var pod: PodResult? = nil
    var owner: DesktopResourceReference? = nil
    var controllerOwner: DesktopResourceReference? = nil
    private(set) var hasUnresolvedController = false
    var access: DesktopRBACDetails? = nil
    var configurationReferences: Set<DesktopResourceReference> = []
    var serviceSelector: [String: String] = [:]
    var containerResources: [String: (requests: DesktopCompute, limits: DesktopCompute)] = [:]
    var containerProbes: [String: [String]] = [:]
    var podResources: (requests: DesktopCompute, limits: DesktopCompute)?
    var node: String? = nil
    private(set) var nodeStatus: DesktopNodeStatus?
    var ready = ""
    var restarts = 0
    var cronTiming: DesktopCronJobTiming?
    var tableFields: [String: String] = [:]
    var pvc: DesktopPVCStorage?
    var pvcVolumes: [DesktopPodPVCVolume] = []
    var ingress: IngressConfiguration?
    var ingressAddresses: [String] = []
    var service: DesktopServiceDetails?
    var servicePorts: [String] = []
    var eventDetail: DesktopEventDetail?
    var autoscaler: DesktopHPADetails?
    var namespaceTerminating: Bool { reference.kind == .namespaces && status == "Terminating" }
    var workloadProgress: DesktopWorkloadProgress?
    var workloadDetails: DesktopWorkloadDetails?
    private(set) var workloadHealth: DesktopWorkloadHealth?
    private(set) var batchStatus: DesktopBatchStatus?
    private var reportedStatus: StudioStatus?
    private var reportedPodPhase: String?
    private var reportedSchedulingBlocked = false

    var id: String {
        if let uid = reference.uid { return uid }
        let prefix = reference.kind == .jobs || reference.kind == .cronjobs ? reference.kind.rawValue + "/" : ""
        return "\(prefix)\(namespace)/\(reference.name)"
    }
    var namespace: String { reference.namespace }
    var cronSuspended: Bool { cronTiming?.suspended == true }
    var jobRun: DesktopWorkloadDetails.JobRun? {
        if case .job(let run) = workloadDetails { return run }
        return nil
    }
    var cronJobOwner: DesktopResourceReference? { controllerOwner?.kind == .cronjobs ? controllerOwner : nil }
    var isManuallyTriggeredJob: Bool { annotations["cronjob.kubernetes.io/instantiate"] == "manual" }
    var jobScheduledAt: Date? {
        DesktopCronJobTiming.timestamp(annotations["batch.kubernetes.io/cronjob-scheduled-timestamp"])
    }
    var jobSource: String {
        if isManuallyTriggeredJob { return studioText("手动触发") }
        return studioText(cronJobOwner == nil ? "独立 Job" : "定时调度")
    }
    var presentationStatus: StudioStatus {
        pod?.presentationStatus ?? reportedStatus ?? .resource(status, warning: warning)
    }
    var podPhase: String? { pod?.health?.phase ?? pod?.phase ?? reportedPodPhase }
    var podSchedulingBlocked: Bool { pod?.schedulingBlocked ?? reportedSchedulingBlocked }

    var workloadStatus: DesktopWorkloadStatus { workloadHealth?.status ?? .unknown }

    var workloadRevision: Int? { annotations["deployment.kubernetes.io/revision"].flatMap(Int.init) }

    var deploymentController: DesktopResourceReference? {
        guard reference.kind == .replicasets, controllerOwner?.kind == .deployments else { return nil }
        return controllerOwner
    }

    // Copy only the fields used by search, relationship resolution, and Pulse summaries.
    var sharedSummary: Self {
        var sharedAnnotations: [String: String] = [:]
        if let revision = workloadRevision { sharedAnnotations["deployment.kubernetes.io/revision"] = String(revision) }
        if isManuallyTriggeredJob {
            sharedAnnotations["cronjob.kubernetes.io/instantiate"] = "manual"
        }
        sharedAnnotations["batch.kubernetes.io/cronjob-scheduled-timestamp"] =
            annotations["batch.kubernetes.io/cronjob-scheduled-timestamp"]
        var summary = Self(reference: reference, name: name, status: status, summary: "", created: created,
                           warning: warning, labels: labels, annotations: sharedAnnotations, resourceVersion: resourceVersion)
        summary.configurationKeyCount = configurationKeyCount
        summary.reportedStatus = presentationStatus
        summary.reportedPodPhase = podPhase
        summary.reportedSchedulingBlocked = podSchedulingBlocked
        summary.pvcVolumes = pvcVolumes
        summary.owner = owner
        summary.controllerOwner = controllerOwner
        summary.hasUnresolvedController = hasUnresolvedController
        summary.configurationReferences = configurationReferences
        summary.serviceSelector = serviceSelector
        summary.ingress = ingress
        summary.ingressAddresses = ingressAddresses
        summary.service = service
        summary.servicePorts = servicePorts
        summary.node = node
        summary.nodeStatus = nodeStatus
        summary.ready = ready
        summary.restarts = restarts
        summary.eventDetail = eventDetail?.sharedSummary
        summary.workloadProgress = workloadProgress
        summary.workloadHealth = workloadHealth.map { .init(status: $0.status, reason: $0.reason) }
        summary.batchStatus = batchStatus
        if let job = jobRun {
            summary.workloadDetails = .job(.init(completions: job.completions, succeeded: job.succeeded, active: job.active,
                failed: job.failed, started: job.started, finished: job.finished, images: [],
                failureReason: job.failureReason, failureMessage: job.failureMessage, failureTarget: job.failureTarget))
        }
        return summary
    }

    static func decode(_ data: Data, kind: DesktopResourceKind) throws -> [Self] {
        try decodeList(data, kind: kind).rows
    }

    static func decodeList(_ data: Data, kind: DesktopResourceKind) throws -> DesktopResourceList {
        if kind == .secrets {
            let rows: [Self] = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
                let values = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard values.count >= 6, !values[2].isEmpty else { return nil }
                let fields = values.dropFirst(6)
                // "#" cannot be part of a Kubernetes label key. Older inventory rows may omit the count.
                let countPrefix = "#keys="
                let labels = fields.reduce(into: [String: String]()) { result, label in
                    guard !label.hasPrefix(countPrefix) else { return }
                    let pair = label.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
                }
                var row = Self(reference: .init(kind: kind, name: values[2], namespace: values[1],
                                                uid: values[0].isEmpty ? nil : values[0]),
                               name: values[2], status: values[3], summary: "", created: values[4],
                               warning: false, labels: labels, annotations: [:], resourceVersion: values[5])
                if let field = fields.first, field.hasPrefix(countPrefix),
                   let count = Int(field.dropFirst(countPrefix.count)), count >= 0 {
                    row.configurationKeyCount = count
                }
                return row
            }
            return .init(rows: rows, version: nil)
        }
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = document["items"] as? [[String: Any]] else {
            throw DesktopReadError(studioText("集群返回了无法识别的资源列表。"))
        }
        let version = (document["metadata"] as? [String: Any])?["resourceVersion"] as? String
        return .init(rows: items.compactMap { Self(kind: kind, object: $0) },
                     version: version.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 })
    }

    init(reference: DesktopResourceReference, name: String, status: String, summary: String,
         created: String, warning: Bool, labels: [String: String], annotations: [String: String], resourceVersion: String? = nil) {
        self.reference = reference
        self.resourceVersion = resourceVersion.flatMap { $0.isEmpty || $0 == "<no value>" ? nil : $0 }
        self.name = name
        self.status = status
        self.summary = summary
        self.created = created
        self.warning = warning
        self.labels = labels
        self.annotations = annotations
    }

    init?(kind: DesktopResourceKind, object: [String: Any]) {
        let metadata = object["metadata"] as? [String: Any] ?? [:]
        let spec = object["spec"] as? [String: Any] ?? [:]
        let state = object["status"] as? [String: Any] ?? [:]
        guard let name = metadata["name"] as? String, !name.isEmpty else { return nil }
        let namespace = metadata["namespace"] as? String ?? ""
        let rendered = kind.query.flatMap { RenderedCommandResult.row(for: $0, object: object) }
        let fallback = Self.status(kind, spec: spec, state: state)
        self.init(reference: .init(kind: kind, name: name, namespace: namespace, uid: metadata["uid"] as? String),
                  name: rendered?.name ?? name, status: rendered?.status ?? fallback.status,
                  summary: rendered?.detail ?? fallback.summary,
                  created: metadata["creationTimestamp"] as? String ?? "",
                  warning: rendered?.warning ?? fallback.warning,
                  labels: metadata["labels"] as? [String: String] ?? [:],
                  annotations: (metadata["annotations"] as? [String: String] ?? [:])
                      .filter { $0.key != "kubectl.kubernetes.io/last-applied-configuration" },
                  resourceVersion: metadata["resourceVersion"] as? String)
        if kind == .configmaps {
            configurationKeyCount = ((object["data"] as? [String: String])?.count ?? 0)
                + ((object["binaryData"] as? [String: String])?.count ?? 0)
        }
        pod = rendered?.pod
        reportedStatus = rendered?.presentationStatus
        if kind == .events { eventDetail = .init(object, lastObserved: rendered?.time) }
        if kind == .horizontalpodautoscalers { autoscaler = .init(spec: spec, status: state) }
        workloadProgress = .init(kind: kind, metadata: metadata, spec: spec, state: state)
        if kind.hasReplicaWorkbench, let workloadProgress {
            workloadHealth = .read(kind: kind, progress: workloadProgress, spec: spec, state: state)
        }
        workloadDetails = .init(kind: kind, spec: spec, status: state, annotations: annotations)
        batchStatus = DesktopBatchStatus(kind: kind, spec: spec, status: state)
        ready = pod?.ready ?? ""
        restarts = pod?.restartCount ?? 0
        node = kind == .pods ? spec["nodeName"] as? String : nil
        if kind == .nodes { nodeStatus = .init(spec: spec, status: state) }
        if kind == .cronjobs { cronTiming = .init(spec: spec, status: state, created: created) }
        if kind != .secrets {
            Self.collectTableFields(spec, path: "spec", depth: 0, into: &tableFields)
            Self.collectTableFields(state, path: "status", depth: 0, into: &tableFields)
            // Retain Job start time even when a large template fills the table field budget.
            if kind == .jobs, let startTime = state["startTime"] as? String {
                tableFields["status.startTime"] = String(startTime.prefix(256))
            }
        }
        if kind.group == .access { access = DesktopRBACDetails(object, source: reference) }
        if kind == .services {
            service = DesktopServiceDetails(spec: spec, status: state)
            serviceSelector = spec["selector"] as? [String: String] ?? [:]
            servicePorts = (spec["ports"] as? [[String: Any]] ?? []).flatMap { port in
                let name = (port["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let number = (port["port"] as? Int).map { String($0) }
                return [name, number].compactMap { $0 }
            }
        }
        if kind == .ingresses {
            ingress = IngressConfiguration(spec: spec)
            let loadBalancer = state["loadBalancer"] as? [String: Any]
            ingressAddresses = (loadBalancer?["ingress"] as? [[String: Any]] ?? []).compactMap { entry in
                if let hostname = entry["hostname"] as? String, !hostname.isEmpty { return hostname }
                return entry["ip"] as? String
            }.filter { !$0.isEmpty }
        }
        if kind == .persistentvolumeclaims { pvc = .init(spec: spec, status: state, metadata: metadata) }
        if kind == .pods {
            configurationReferences = Self.configurationReferences(in: spec, namespace: namespace)
            pvcVolumes = DesktopPodPVCVolume.read(from: spec, podName: name)
            if let resources = spec["resources"] as? [String: [String: String]] {
                podResources = Self.computeResources(resources)
            }
            for key in ["containers", "initContainers", "ephemeralContainers"] {
                for container in spec[key] as? [[String: Any]] ?? [] {
                    guard let name = container["name"] as? String else { continue }
                    let values = container["resources"] as? [String: [String: String]] ?? [:]
                    containerResources[name] = Self.computeResources(values)
                    let probes = Self.probeSummaries(container)
                    if !probes.isEmpty { containerProbes[name] = probes }
                }
            }
        }
        if let template = spec["template"] as? [String: Any], let podSpec = template["spec"] as? [String: Any],
           [.deployments, .replicasets, .statefulsets, .daemonsets, .jobs].contains(kind) {
            configurationReferences = Self.configurationReferences(in: podSpec, namespace: namespace)
        }
        if kind == .cronjobs, let job = spec["jobTemplate"] as? [String: Any], let jobSpec = job["spec"] as? [String: Any],
           let template = jobSpec["template"] as? [String: Any], let podSpec = template["spec"] as? [String: Any] {
            configurationReferences = Self.configurationReferences(in: podSpec, namespace: namespace)
        }
        if let references = metadata["ownerReferences"] as? [[String: Any]] {
            let controller = references.first { $0["controller"] as? Bool == true }
            controllerOwner = controller.flatMap { Self.ownerReference($0, namespace: namespace) }
            hasUnresolvedController = controller != nil && controllerOwner == nil
            owner = (controller ?? references.first).flatMap { Self.ownerReference($0, namespace: namespace) }
        }
    }

    // Keep only the check type, numeric ports and timing. Paths, headers and exec arguments can contain secrets.
    private static func probeSummaries(_ container: [String: Any]) -> [String] {
        ["readinessProbe", "livenessProbe", "startupProbe"].compactMap { key in
            guard let probe = container[key] as? [String: Any],
                  let method = ["httpGet", "tcpSocket", "grpc", "exec"].first(where: { probe[$0] is [String: Any] })
            else { return nil }
            var fields = [key, method]
            if let port = (probe[method] as? [String: Any])?["port"] as? Int, (1...65535).contains(port) {
                fields.append("port=\(port)")
            }
            for option in ["timeoutSeconds", "periodSeconds", "failureThreshold", "initialDelaySeconds"] {
                if let value = probe[option] as? Int { fields.append("\(option)=\(value)") }
            }
            return fields.joined(separator: " ")
        }
    }

    private static func computeResources(_ resources: [String: [String: String]]) -> (requests: DesktopCompute, limits: DesktopCompute) {
        (.init(resources: resources["requests"] ?? [:]), .init(resources: resources["limits"] ?? [:]))
    }

    private static func ownerReference(_ value: [String: Any], namespace: String) -> DesktopResourceReference? {
        guard let spelling = value["kind"] as? String, let kind = DesktopResourceKind(spelling: spelling),
              (value["apiVersion"] as? String).map({ apiVersion in
                  apiVersion.split(separator: "/").count == 2 ? apiVersion.hasPrefix(kind.apiGroup + "/") : kind.apiGroup.isEmpty
              }) ?? true,
              let name = value["name"] as? String else { return nil }
        return .init(kind: kind, name: name, namespace: kind.clusterScoped ? "" : namespace, uid: value["uid"] as? String)
    }

    func tableField(_ path: String) -> String? {
        if path.hasPrefix("metadata.labels.") { return labels[String(path.dropFirst("metadata.labels.".count))] }
        if path.hasPrefix("metadata.annotations.") { return annotations[String(path.dropFirst("metadata.annotations.".count))] }
        switch path {
        case "metadata.name": return reference.name
        case "metadata.namespace": return reference.namespace
        case "metadata.uid": return reference.uid
        case "metadata.creationTimestamp": return created
        default: return tableFields[path]
        }
    }

    private static func collectTableFields(_ object: [String: Any], path: String, depth: Int,
                                           into fields: inout [String: String]) {
        guard depth < 6, fields.count < 128 else { return }
        for (key, value) in object {
            if fields.count >= 128 { return }
            let field = path + "." + key
            if let text = value as? String { fields[field] = String(text.prefix(256)) }
            else if let number = value as? NSNumber { fields[field] = number.description }
            else if let nested = value as? [String: Any] {
                collectTableFields(nested, path: field, depth: depth + 1, into: &fields)
            }
        }
    }

    private static func configurationReferences(in pod: [String: Any], namespace: String) -> Set<DesktopResourceReference> {
        var references: Set<DesktopResourceReference> = []
        func add(_ kind: DesktopResourceKind, _ name: Any?) {
            guard let name = name as? String, KubernetesResourceKind.validName(name) else { return }
            references.insert(.init(kind: kind, name: name, namespace: namespace, uid: nil))
        }
        add(.serviceaccounts, pod["serviceAccountName"] ?? pod["serviceAccount"] ?? "default")
        for secret in pod["imagePullSecrets"] as? [[String: Any]] ?? [] { add(.secrets, secret["name"]) }
        for volume in pod["volumes"] as? [[String: Any]] ?? [] {
            add(.persistentvolumeclaims, (volume["persistentVolumeClaim"] as? [String: Any])?["claimName"])
            add(.configmaps, (volume["configMap"] as? [String: Any])?["name"])
            add(.secrets, (volume["secret"] as? [String: Any])?["secretName"])
            let projected = volume["projected"] as? [String: Any]
            for source in projected?["sources"] as? [[String: Any]] ?? [] {
                add(.configmaps, (source["configMap"] as? [String: Any])?["name"])
                add(.secrets, (source["secret"] as? [String: Any])?["name"])
            }
        }
        for key in ["containers", "initContainers", "ephemeralContainers"] {
            for container in pod[key] as? [[String: Any]] ?? [] {
                for source in container["envFrom"] as? [[String: Any]] ?? [] {
                    add(.configmaps, (source["configMapRef"] as? [String: Any])?["name"])
                    add(.secrets, (source["secretRef"] as? [String: Any])?["name"])
                }
                for variable in container["env"] as? [[String: Any]] ?? [] {
                    let source = variable["valueFrom"] as? [String: Any]
                    add(.configmaps, (source?["configMapKeyRef"] as? [String: Any])?["name"])
                    add(.secrets, (source?["secretKeyRef"] as? [String: Any])?["name"])
                }
            }
        }
        return references
    }

    private static func status(_ kind: DesktopResourceKind, spec: [String: Any], state: [String: Any])
        -> (status: String, summary: String, warning: Bool) {
        switch kind {
        case .replicasets, .statefulsets, .daemonsets:
            let desired = kind == .daemonsets ? state["desiredNumberScheduled"] as? Int ?? 0 : spec["replicas"] as? Int ?? 1
            let ready = kind == .daemonsets ? state["numberReady"] as? Int ?? 0 : state["readyReplicas"] as? Int ?? 0
            return (ready >= desired ? studioText("就绪") : studioText("未就绪"), studioText("就绪 \(ready)/\(desired)"), ready < desired)
        case .jobs:
            let conditions = state["conditions"] as? [[String: Any]] ?? []
            let effective = conditions.filter { $0["status"] as? String == "True" }
            let failed = effective.contains { $0["type"] as? String == "Failed" }
            let complete = effective.contains { $0["type"] as? String == "Complete" }
            let suspended = spec["suspend"] as? Bool == true
            let summary = studioText("成功 \(state["succeeded"] as? Int ?? 0) · 失败 \(state["failed"] as? Int ?? 0)")
            return (failed ? studioText("失败") : complete ? studioText("已完成") : suspended ? studioText("已挂起") : studioText("进行中"), summary, failed)
        case .cronjobs:
            let suspended = spec["suspend"] as? Bool == true
            return (suspended ? studioText("已挂起") : studioText("已启用"), spec["schedule"] as? String ?? "", false)
        default:
            return (state["phase"] as? String ?? "", spec["type"] as? String ?? "", false)
        }
    }

    var redactedSecretYAML: String {
        func quoted(_ value: String) -> String {
            let data = (try? JSONEncoder().encode(value)) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
        let labelLines = labels.sorted { $0.key < $1.key }.map { "    \(quoted($0.key)): \(quoted($0.value))" }
        return (["apiVersion: v1", "kind: Secret", "metadata:", "  name: \(quoted(reference.name))",
                 "  namespace: \(quoted(namespace))"] + (labelLines.isEmpty ? [] : ["  labels:"] + labelLines)
                + ["type: \(quoted(status))", studioText("# 敏感字段已隐藏。")]).joined(separator: "\n")
    }
}

enum DesktopAccessDenial: Equatable, Sendable {
    case unauthorized, forbidden

    init?(diagnostic: String) {
        let text = diagnostic.lowercased()
        if ["(forbidden)", "403 forbidden", "http 403", "status code 403", "permission denied", " is forbidden:"].contains(where: text.contains) {
            self = .forbidden
        } else if ["unauthorized", "http 401", "status code 401", "expiredtoken", "token has expired",
                   "you must be logged"].contains(where: text.contains) {
            self = .unauthorized
        } else { return nil }
    }
}

struct DesktopReadError: LocalizedError {
    let errorDescription: String?
    let accessDenial: DesktopAccessDenial?
    private(set) var forbiddenNamespace: String? = nil
    var isAccessDenied: Bool { accessDenial != nil }

    init(_ message: String) {
        errorDescription = message
        accessDenial = nil
    }

    init(result: CommandResult) {
        let detail = result.errorText
        let lower = detail.lowercased()
        let timedOut = result.timedOut || lower.contains("timeout") || lower.contains("deadline exceeded")
        accessDenial = timedOut ? nil : DesktopAccessDenial(diagnostic: detail)
        let message: String
        if timedOut {
            message = studioText("连接超时")
        } else if accessDenial == .forbidden {
            message = studioText("权限不足")
        } else if accessDenial == .unauthorized {
            message = studioText("身份验证失败")
        } else if lower.contains("notfound") || lower.contains("not found") {
            message = studioText("资源不存在或已移除")
        } else if result.truncated {
            message = studioText("集群响应过大")
        } else {
            message = studioText("读取失败")
        }
        errorDescription = detail.isEmpty ? message : message + "\n" + String(detail.prefix(1_200))
    }

    static func scoped<Value>(to namespace: String?, _ read: () async throws -> Value) async throws -> Value {
        do { return try await read() }
        catch var error as DesktopReadError where error.accessDenial == .forbidden && namespace != nil {
            error.forbiddenNamespace = namespace
            throw error
        }
    }
}

enum DesktopPodState: String, CaseIterable, Hashable {
    case ready, waiting, unready, failure, completed, terminating, unknown

    init(_ row: DesktopResourceRow) {
        let phase = row.podPhase
        if phase == "Succeeded" { self = .completed; return }
        if phase == "Terminating" { self = .terminating; return }
        switch row.presentationStatus.severity {
        case .failure: self = .failure
        case .healthy: self = .ready
        case .attention: self = phase == "Pending" ? .waiting : .unready
        case .neutral: self = phase == "Pending" ? .waiting : .unknown
        }
    }

    init(container: PodResult.Container) {
        switch container.presentationStatus.severity {
        case .failure: self = .failure
        case .healthy: self = container.health?.state == "Terminated" ? .completed : .ready
        case .attention: self = container.health?.state == "Waiting" ? .waiting : .unready
        case .neutral: self = .unknown
        }
    }

    var title: String {
        switch self {
        case .ready: studioText("就绪")
        case .waiting: studioText("等待")
        case .unready: studioText("未就绪")
        case .failure: studioText("故障")
        case .completed: studioText("已完成")
        case .terminating: studioText("终止中")
        case .unknown: studioText("未知")
        }
    }
}

struct DesktopPodGroup: Identifiable {
    let owner: DesktopResourceReference
    let members: Members
    let revisions: [Revision]
    let deploymentOwnershipUnknown: Bool
    private let ownershipsByNamespace: [String: [String: Set<OwnershipRevision>]]

    var id: DesktopResourceReference { owner }

    var compactOwnerNames: [String] {
        let names = ownershipsByNamespace[owner.namespace] ?? [:]
        return Self.compactNames(for: owner.name, among: Set(names.keys))
    }

    private static func compactNames(for name: String, among names: Set<String>) -> [String] {
        let peers = names.subtracting([name])
        let indices = Array(name.indices) + [name.endIndex]
        let offsets = indices.indices.dropLast()
        let separators = "-."
        let startsWord: (Int) -> Bool = { $0 == 0 || separators.contains(name[indices[$0 - 1]]) }
        let starts = offsets.filter(startsWord) + offsets.filter { !startsWord($0) }

        // Try whole-word starts before searching within a word, such as for a numeric suffix.
        return stride(from: min(5, offsets.count), through: 3, by: -1).flatMap { length -> [String] in
            for start in starts where start + length <= offsets.count {
                let end = start + length
                let fragment = name[indices[start]..<indices[end]]
                guard let first = fragment.first, let last = fragment.last,
                      !separators.contains(first), !separators.contains(last) else { continue }
                if start == 0, !peers.contains(where: { $0.hasPrefix(fragment) }) {
                    return [String(fragment) + (end == offsets.count ? "" : "…")]
                }
                if end == offsets.count, !peers.contains(where: { $0.hasSuffix(fragment) }) {
                    return ["…" + fragment]
                }
                if start > 0, end < offsets.count, !peers.contains(where: { $0.contains(fragment) }) {
                    return ["…" + fragment + "…", "…" + fragment]
                }
            }
            return []
        }
    }

    enum OwnershipRevision: Hashable {
        case number(Int), replicaSet(String), none

        var number: Int? {
            if case .number(let number) = self { return number }
            return nil
        }
    }

    static func ownershipRevision(for pod: DesktopResourceRow, workload: DesktopResourceReference?,
                                  replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> OwnershipRevision {
        guard workload?.kind == .deployments, let replica = pod.controllerOwner,
              replica.kind == .replicasets else { return .none }
        if let info = replicaSets[replica], info.deployment == workload, let number = info.revision {
            return .number(number)
        }
        return .replicaSet(replica.name)
    }

    func compactOwnershipPaths(showsNamespace: Bool, revision: OwnershipRevision) -> (paths: [String], fallback: String) {
        let abbreviatedNames = compactOwnerNames
        let names = [owner.name] + abbreviatedNames
        let fallbackName = Self.fallbackName(owner.name, abbreviated: abbreviatedNames)
        let namespace = owner.namespace
        guard showsNamespace else { return (names, fallbackName) }
        let qualifiedNames = names.map { namespace + "/" + $0 }
        guard namespace.count > 4 else { return (qualifiedNames, namespace + "/" + fallbackName) }

        let ownNames = Set(names + [fallbackName])
        let longNamespaces = ownershipsByNamespace.keys.filter { $0.count > 4 }.sorted()
        var conflicts: [String: Set<String>] = [:]
        for otherNamespace in longNamespaces where otherNamespace != namespace && otherNamespace.first == namespace.first {
            let workloads = ownershipsByNamespace[otherNamespace] ?? [:]
            let peerNames = Set(workloads.keys)
            for (name, revisions) in workloads where revisions.contains(revision) {
                let abbreviated = Self.compactNames(for: name, among: peerNames)
                let matches = ownNames.intersection([name, Self.fallbackName(name, abbreviated: abbreviated)] + abbreviated)
                for match in matches { conflicts[match, default: []].insert(otherNamespace) }
            }
        }
        let fragments = conflicts.isEmpty ? [:] : Self.namespaceFragments(for: namespace, among: longNamespaces)
        func qualified(_ name: String, length: Int) -> String {
            let prefix = String(namespace.prefix(length))
            if conflicts[name]?.contains(where: { $0.hasPrefix(prefix) }) == true {
                return (fragments[length] ?? namespace) + "/" + name
            }
            return prefix + "…/" + name
        }
        let paths = qualifiedNames + [3, 2, 1].flatMap { length in names.map { qualified($0, length: length) } }
        return (paths, qualified(fallbackName, length: 1))
    }

    private static func fallbackName(_ name: String, abbreviated: [String]) -> String {
        abbreviated.last ?? String(name.prefix(3)) + (name.count > 3 ? "…" : "")
    }

    private static func namespaceFragments(for namespace: String, among namespaces: [String]) -> [Int: String] {
        // Prefer characters after the shared prefix, then try other real fragments for uniqueness.
        let sharedLengths = namespaces.indices.map { index in
            let name = namespaces[index]
            let previous = index > 0 ? name.commonPrefix(with: namespaces[index - 1]).count : 0
            let next = index + 1 < namespaces.count ? name.commonPrefix(with: namespaces[index + 1]).count : 0
            return max(previous, next)
        }
        return [1, 2, 3].reduce(into: [:]) { result, length in
            var used: Set<String> = []
            for (name, sharedLength) in zip(namespaces, sharedLengths) {
                let characters = Array(name)
                let last = characters.count - length
                let start = min(sharedLength, last)
                let offsets = Array(start...last) + Array(0..<start)
                for offset in offsets {
                    let fragment = characters[offset..<(offset + length)]
                    guard fragment.first != "-", fragment.last != "-", used.insert(String(fragment)).inserted else { continue }
                    if name == namespace { result[length] = "…" + String(fragment) }
                    break
                }
            }
        }
    }

    struct ReplicaSetInfo: Equatable {
        let deployment: DesktopResourceReference?
        let revision: Int?
        let deploymentOwnershipUnknown: Bool
    }

    struct Members {
        let pods: [DesktopResourceRow]
        let totalCount: Int
        let imageVersions: [ImageVersion]

        init(visible: [DesktopResourceRow], all: [DesktopResourceRow]) {
            pods = visible
            totalCount = all.count
            let imageCounts = all.reduce(into: [PodImageReference?: Int]()) { counts, pod in
                counts[pod.pod?.primaryApplicationContainer?.declaredImage, default: 0] += 1
            }
            imageVersions = ImageVersion.distribution(imageCounts)
        }

        var states: [DesktopPodState: Int] {
            pods.reduce(into: [:]) { $0[DesktopPodState($1), default: 0] += 1 }
        }

        var hasFailure: Bool {
            pods.contains { DesktopPodState($0) == .failure }
        }

        var prioritizedPods: [DesktopResourceRow] {
            pods.filter { DesktopPodState($0) == .failure } + pods.filter { DesktopPodState($0) != .failure }
        }
    }

    struct Revision: Identifiable {
        let id: DesktopResourceReference
        let number: Int?
        let members: Members

        var title: String { number.map { studioText("修订 #\($0.formatted())") } ?? id.name }
        var disclosure: Disclosure { .init(id: id, hasFailure: members.hasFailure) }
    }

    struct Disclosure {
        let id: DesktopResourceReference
        let hasFailure: Bool

        func isExpanded(whenFiltering: Bool, override: Bool?) -> Bool {
            override ?? (whenFiltering || hasFailure)
        }
    }

    var disclosure: Disclosure { .init(id: id, hasFailure: members.hasFailure) }

    func disclosurePath(to pod: DesktopResourceRow.ID) -> [Disclosure]? {
        guard members.pods.contains(where: { $0.id == pod }) else { return nil }
        if let revision = revisions.first(where: { $0.members.pods.contains { $0.id == pod } }) {
            return [disclosure, revision.disclosure]
        }
        return [disclosure]
    }

    var directPods: [DesktopResourceRow] {
        let pods = members.prioritizedPods
        guard !revisions.isEmpty else { return pods }
        return pods.filter { Self.controller(for: $0)?.kind != .replicasets }
    }

    struct ImageVersion {
        let image: PodImageReference?
        let label: String
        let count: Int

        static func distribution(_ counts: [PodImageReference?: Int]) -> [Self] {
            let sameRepository = Set(counts.keys.compactMap { $0?.repository }).count == 1
            let versions: [Self] = counts.map { image, count in
                let label = image.map { sameRepository ? $0.compactVersion : $0.compactName } ?? studioText("镜像未知")
                return .init(image: image, label: label, count: count)
            }
            let repeated = Dictionary(grouping: versions, by: \.label)
            return versions.map { version in
                guard let image = version.image, (repeated[version.label]?.count ?? 0) > 1 else { return version }
                return .init(image: image, label: image.fullName, count: version.count)
            }.sorted { lhs, rhs in
                if lhs.image == nil { return false }
                if rhs.image == nil { return true }
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                let order = lhs.label.localizedStandardCompare(rhs.label)
                return order == .orderedSame ? (lhs.image?.fullName ?? "") < (rhs.image?.fullName ?? "") : order == .orderedDescending
            }
        }
    }

    enum Item: Identifiable {
        case group(DesktopPodGroup), pod(DesktopResourceRow)

        enum ID: Hashable { case group(DesktopResourceReference), pod(DesktopResourceRow.ID) }

        var id: ID {
            switch self {
            case .group(let group): .group(group.id)
            case .pod(let pod): .pod(pod.id)
            }
        }
    }

    enum Category: CaseIterable {
        case deployments, statefulSets, daemonSets, jobs, replicaSets, otherControllers, independent

        init(_ kind: DesktopResourceKind?) {
            switch kind {
            case .deployments: self = .deployments
            case .statefulsets: self = .statefulSets
            case .daemonsets: self = .daemonSets
            case .jobs: self = .jobs
            case .replicasets: self = .replicaSets
            case nil: self = .independent
            default: self = .otherControllers
            }
        }

        var title: String {
            switch self {
            case .deployments: DesktopResourceKind.deployments.title
            case .statefulSets: DesktopResourceKind.statefulsets.title
            case .daemonSets: DesktopResourceKind.daemonsets.title
            case .jobs: DesktopResourceKind.jobs.title
            case .replicaSets: DesktopResourceKind.replicasets.title
            case .otherControllers: studioText("其他控制器")
            case .independent: studioText("独立 Pods")
            }
        }
    }

    struct Section: Identifiable {
        let id: Category
        let items: [Item]
    }

    static func replicaSetInfo(_ replicas: [DesktopResourceRow]) -> [DesktopResourceReference: ReplicaSetInfo] {
        replicas.reduce(into: [:]) { info, replica in
            guard replica.reference.kind == .replicasets, replica.reference.uid?.isEmpty == false else { return }
            let owner = controller(for: replica)
            let deployment = owner?.kind == .deployments ? owner : nil
            info[replica.reference] = .init(deployment: deployment, revision: replica.workloadRevision,
                deploymentOwnershipUnknown: replica.hasUnresolvedController || (replica.deploymentController != nil && deployment == nil))
        }
    }

    private static func controller(for row: DesktopResourceRow) -> DesktopResourceReference? {
        guard let owner = row.controllerOwner, owner.uid?.isEmpty == false, owner.namespace == row.namespace else { return nil }
        return owner
    }

    static func owner(for pod: DesktopResourceRow, replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> DesktopResourceReference? {
        guard let owner = controller(for: pod) else { return nil }
        return replicaSets[owner]?.deployment ?? owner
    }

    private static func revisions(visible: [DesktopResourceRow], all: [DesktopResourceRow],
                                  replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> [Revision] {
        let byReplica: (DesktopResourceRow) -> DesktopResourceReference? = { pod in
            guard let replica = controller(for: pod), replica.kind == .replicasets else { return nil }
            return replica
        }
        let allByReplica = Dictionary(grouping: all, by: byReplica)
        guard allByReplica.keys.compactMap({ $0 }).count > 1 else { return [] }
        return Dictionary(grouping: visible, by: byReplica).compactMap { key, pods -> Revision? in
            guard let replica = key, let allPods = allByReplica[replica] else { return nil }
            return .init(id: replica, number: replicaSets[replica]?.revision, members: .init(visible: pods, all: allPods))
        }.sorted {
            if $0.number != $1.number { return ($0.number ?? Int.min) > ($1.number ?? Int.min) }
            return ($0.id.name, $0.id.uid ?? "") < ($1.id.name, $1.id.uid ?? "")
        }
    }

    static func sections(visible: [DesktopResourceRow], all: [DesktopResourceRow],
                         replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> [Section] {
        let groupOwner: (DesktopResourceRow) -> DesktopResourceReference? = { owner(for: $0, replicaSets: replicaSets) }
        let inventory = Dictionary(grouping: all, by: groupOwner)
        let ownershipsByNamespace = inventory.reduce(into: [String: [String: Set<OwnershipRevision>]]()) { ownerships, entry in
            guard let owner = entry.key else { return }
            let revisions = Set(entry.value.map { ownershipRevision(for: $0, workload: owner, replicaSets: replicaSets) })
            ownerships[owner.namespace, default: [:]][owner.name, default: []].formUnion(revisions)
        }
        let visibleWithOwners = visible.map { ($0, groupOwner($0)) }
        let visibleByOwner = Dictionary(grouping: visibleWithOwners, by: \.1)
        var categories: [Category: [Item]] = [:]
        var visited: Set<DesktopResourceReference> = []
        for (pod, owner) in visibleWithOwners {
            guard let owner else {
                let category: Category = pod.controllerOwner != nil || pod.hasUnresolvedController ? .otherControllers : .independent
                categories[category, default: []].append(.pod(pod))
                continue
            }
            guard visited.insert(owner).inserted, let pods = visibleByOwner[owner]?.map(\.0) else { continue }
            let allPods = inventory[owner] ?? pods
            let revisions = owner.kind == .deployments ? revisions(visible: pods, all: allPods, replicaSets: replicaSets) : []
            let unknown = owner.kind == .replicasets && (replicaSets[owner]?.deploymentOwnershipUnknown ?? true)
            let group = DesktopPodGroup(owner: owner, members: .init(visible: pods, all: allPods), revisions: revisions,
                                        deploymentOwnershipUnknown: unknown,
                                        ownershipsByNamespace: ownershipsByNamespace)
            categories[Category(owner.kind), default: []].append(.group(group))
        }
        return Category.allCases.compactMap { kind in
            categories[kind].map { Section(id: kind, items: $0) }
        }
    }
}

enum DesktopResourceReader {
    // Emit only identity, type, metadata and a count. Never emit Secret keys or values in the list.
    private static let secretTemplate = #"""
    {{range .items}}{{.metadata.uid}}{{"\t"}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{.type}}{{"\t"}}{{.metadata.creationTimestamp}}{{"\t"}}{{.metadata.resourceVersion}}{{"\t#keys="}}{{if .data}}{{len .data}}{{else}}0{{end}}{{range $key, $value := .metadata.labels}}{{"\t"}}{{$key}}={{$value}}{{end}}{{"\n"}}{{end}}
    """#

    static func row(_ target: DesktopResourceReference, in connection: DesktopConnection) async throws -> DesktopResourceRow {
        guard KubernetesResourceKind.validName(target.name),
              target.kind.clusterScoped ? target.namespace.isEmpty : KubernetesResourceKind.validNamespace(target.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let scope = DesktopNamespace.named(target.namespace)
        let row: DesktopResourceRow?
        if target.kind == .secrets {
            row = try await list(.secrets, in: connection, namespace: scope, fieldSelector: "metadata.name=" + target.name)
                .first { $0.reference.name == target.name }
        } else {
            let data = try await read(connection.command(["get", target.qualifiedName, "-o", "json"],
                namespace: target.kind.clusterScoped ? [] : scope.listArguments))
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            row = object.flatMap { DesktopResourceRow(kind: target.kind, object: $0) }
        }
        guard let row, row.reference.name == target.name, row.namespace == target.namespace,
              target.uid == nil || target.uid == row.reference.uid else { throw ResourceMutationFailure.targetChanged }
        return row
    }

    static func list(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                     namespace: DesktopNamespace, selector: String = "", fieldSelector: String = "") async throws -> [DesktopResourceRow] {
        try await listSnapshot(kind, in: connection, namespace: namespace, selector: selector, fieldSelector: fieldSelector).rows
    }

    static func listSnapshot(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                             namespace: DesktopNamespace, selector: String = "", fieldSelector: String = "") async throws -> DesktopResourceList {
        if case .configured(let names) = namespace, !kind.clusterScoped || kind == .namespaces {
            var rows: [DesktopResourceRow] = []
            for name in names {
                try Task.checkCancellation()
                let fields = kind == .namespaces
                    ? [fieldSelector, "metadata.name=" + name].filter { !$0.isEmpty }.joined(separator: ",")
                    : fieldSelector
                let scope: DesktopNamespace = kind == .namespaces ? .all : .named(name)
                let list = try await DesktopReadError.scoped(to: scope.name) {
                    try await readList(kind, in: connection, namespace: scope, selector: selector, fieldSelector: fields)
                }
                if kind == .namespaces, list.rows.contains(where: { $0.name != name }) {
                    throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
                }
                rows += list.rows
            }
            return .init(rows: rows, version: nil)
        }
        return try await readList(kind, in: connection, namespace: namespace, selector: selector, fieldSelector: fieldSelector)
    }

    private static func readList(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                                 namespace: DesktopNamespace, selector: String, fieldSelector: String) async throws -> DesktopResourceList {
        let format = kind == .secrets ? "go-template=" + secretTemplate : "json"
        let resource = kind.group == .access && !kind.apiGroup.isEmpty ? kind.rawValue + "." + kind.apiGroup : kind.rawValue
        let arguments = ["get", resource, "-o", format] + (selector.isEmpty ? [] : ["--selector", selector])
            + (fieldSelector.isEmpty ? [] : ["--field-selector", fieldSelector])
        let command = connection.command(arguments, namespace: kind.clusterScoped ? [] : namespace.listArguments,
                                         requestTimeout: "30s")
        let data = try await read(command, timeout: 35, outputLimit: 64 * 1024 * 1024)
        return try await Task.detached(priority: .userInitiated) {
            let list = try DesktopResourceRow.decodeList(data, kind: kind)
            if !kind.clusterScoped, case .named(let expected) = namespace,
               list.rows.contains(where: { $0.namespace != expected }) {
                throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
            }
            return list
        }.value
    }

    static func text(_ arguments: [String], in connection: DesktopConnection,
                     namespace: [String] = []) async throws -> String {
        String(decoding: try await read(connection.command(arguments, namespace: namespace)), as: UTF8.self).trimmed
    }

    static func podYAML(_ resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> String {
        guard resource.kind == .pods, let uid = resource.uid, !uid.isEmpty,
              KubernetesResourceKind.validName(resource.name), KubernetesResourceKind.validNamespace(resource.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let namespace = DesktopNamespace.named(resource.namespace).listArguments
        let command = connection.command(["get", resource.qualifiedName, "-o", "json"], namespace: namespace)
        let data = try await read(command)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "Pod", var metadata = object["metadata"] as? [String: Any],
              metadata["uid"] as? String == uid, metadata["name"] as? String == resource.name,
              metadata["namespace"] as? String == resource.namespace else { throw ResourceMutationFailure.targetChanged }
        metadata.removeValue(forKey: "managedFields")
        object["metadata"] = metadata
        return try await ConfigurationYAMLParser.renderResource(JSONSerialization.data(withJSONObject: object))
    }

    static func secretKeys(for resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> [String] {
        let fields = #"{{range $key, $value := .data}}{{$key}}{{"\n"}}{{end}}"#
        let output = try await secretOutput(for: resource, in: connection, fields: fields)
        return output.filter { !$0.isEmpty }.sorted()
    }

    static func secretValue(for key: String, resource: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> ConfigurationEntry {
        guard key.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil else {
            throw ConfigurationFailure.invalidKey
        }
        let fields = #"{{range $key, $value := .data}}{{if eq $key "\#(key)"}}present{{"\n"}}{{$value}}{{end}}{{end}}"#
        let output = try await secretOutput(for: resource, in: connection, fields: fields)
        guard output.count == 2, output[0] == "present" else { throw ConfigurationFailure.read }
        let display = KubernetesConfiguration.displaySecretValue(output[1])
        return ConfigurationEntry(section: .data, format: display.format, key: key, value: display.value)
    }

    private static func secretOutput(for resource: DesktopResourceReference, in connection: DesktopConnection, fields: String)
        async throws -> [String] {
        guard resource.kind == .secrets, let uid = resource.uid, !uid.isEmpty,
              KubernetesResourceKind.validName(resource.name), KubernetesResourceKind.validNamespace(resource.namespace)
        else { throw ConfigurationFailure.environmentChanged }
        let namespace = DesktopNamespace.named(resource.namespace).listArguments
        let identity = #"{{.metadata.name}}{{"\n"}}{{.metadata.namespace}}{{"\n"}}{{.metadata.uid}}{{"\n"}}"#
        let command = connection.command(
            ["get", resource.qualifiedName, "-o", "go-template=" + identity + fields], namespace: namespace)
        // Keep kubectl diagnostics and any response content out of ordinary error displays.
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, timeout: 16, outputLimit: 2 * 1024 * 1024)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ConfigurationFailure.read
        }
        try Task.checkCancellation()
        if !result.succeeded || result.truncated {
            if result.errorText.localizedCaseInsensitiveContains("forbidden") { throw ConfigurationFailure.permission }
            throw ConfigurationFailure.read
        }
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 4, lines[0] == resource.name, lines[1] == resource.namespace, lines[2] == uid else {
            throw ConfigurationFailure.environmentChanged
        }
        return lines.dropFirst(3).map(String.init)
    }

    static func namespaces(in connection: DesktopConnection) async throws -> [String] {
        let values = try await text(
            ["get", "namespaces", "-o", #"jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}"#], in: connection
        )
        return values.split(whereSeparator: \.isNewline).map(String.init).filter(KubernetesResourceKind.validNamespace)
    }

    static func checkPodAccess(in connection: DesktopConnection, namespace: String) async throws -> CommandHistory.Diagnosis {
        guard KubernetesResourceKind.validNamespace(namespace) else { return .failed }
        let command = connection.command(["get", "pods", "-o", "name"], namespace: ["--namespace", namespace],
                                         historySource: .settings)
        let result = try await CommandRunner.runInMemory(command, outputLimit: 64 * 1024)
        if !result.timedOut, !result.succeeded {
            switch DesktopAccessDenial(diagnostic: result.errorText) {
            case .forbidden: return .permission
            case .unauthorized: return .authentication
            case nil: break
            }
            // AWS CLI can report an expired SSO session before Kubernetes returns an HTTP status.
            if result.errorText.localizedCaseInsensitiveContains("sso session") { return .authentication }
        }
        return CommandHistory.Diagnosis(result)
    }

    static func events(for resource: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> [DesktopResourceRow] {
        try await eventOutput(for: resource, in: connection).rows
    }

    static func eventOutput(for resource: DesktopResourceReference, in connection: DesktopConnection,
                            crossNamespaceScope: DesktopNamespace = .all)
        async throws -> (rows: [DesktopResourceRow], raw: String) {
        guard let uid = resource.uid, !uid.isEmpty else { return ([], "") }
        let arguments = ["get", "events", "--field-selector", "involvedObject.uid=" + uid, "-o", "json"]
        let namespace = resource.namespace.isEmpty ? crossNamespaceScope : .named(resource.namespace)
        let data: Data
        if let names = namespace.configuredNames {
            var items: [[String: Any]] = []
            for name in names {
                let response = try await DesktopReadError.scoped(to: name) {
                    try await read(connection.command(arguments, namespace: DesktopNamespace.named(name).listArguments))
                }
                guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                      let events = object["items"] as? [[String: Any]],
                      events.allSatisfy({ ($0["metadata"] as? [String: Any])?["namespace"] as? String == name }) else {
                    throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
                }
                items += events
            }
            data = try JSONSerialization.data(withJSONObject: ["apiVersion": "v1", "kind": "List", "items": items],
                                              options: [.prettyPrinted, .sortedKeys])
        } else {
            data = try await read(connection.command(arguments, namespace: namespace.listArguments))
        }
        return try await Task.detached {
            let rows = try DesktopResourceRow.decode(data, kind: .events).sorted {
                let left = $0.eventDetail?.lastObserved ?? .distantPast
                let right = $1.eventDetail?.lastObserved ?? .distantPast
                return left == right ? $0.created > $1.created : left > right
            }
            return (rows, String(decoding: data, as: UTF8.self))
        }.value
    }

    static func read(_ command: Command, timeout: TimeInterval = 16, outputLimit: Int = 4 * 1024 * 1024)
        async throws -> Data {
        try Task.checkCancellation()
        let result = try await CommandRunner.runInMemory(command, timeout: timeout, outputLimit: outputLimit)
        try Task.checkCancellation()
        guard result.succeeded, !result.truncated else { throw DesktopReadError(result: result) }
        return result.stdout
    }
}
