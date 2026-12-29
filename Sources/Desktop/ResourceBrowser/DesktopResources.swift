import Combine
import Foundation

enum DesktopBetaFeature: String, CaseIterable, Identifiable {
    case cluster, rbac, tools, aiAssistant, projects

    var id: Self { self }
    var defaultsKey: String { "desktop.betaFeatures." + rawValue }

    var title: String {
        switch self {
        case .cluster: studioText("集群")
        case .rbac: "RBAC"
        case .tools: studioText("工具")
        case .aiAssistant: studioText("AI 助手")
        case .projects: studioText("项目工作台")
        }
    }
}

@MainActor
final class DesktopBetaPreferences: ObservableObject {
    static let projectID = "desktopYAMLProjects"
    @Published private(set) var enabled: Set<DesktopBetaFeature>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = Set(DesktopBetaFeature.allCases.filter { defaults.bool(forKey: $0.defaultsKey) })
        // Existing Beta users keep their rail as-is until they opt in to the new shortcut.
        if enabled.contains(.projects), !defaults.bool(forKey: "desktop.projects.sidebarIntroduced") {
            let key = "desktop.sidebarHiddenItems"
            var hidden = Set((defaults.string(forKey: key) ?? "").split(separator: ",").map(String.init))
            hidden.insert(Self.projectID)
            defaults.set(hidden.sorted().joined(separator: ","), forKey: key)
            defaults.set(true, forKey: "desktop.projects.sidebarIntroduced")
        }
    }

    func setEnabled(_ isEnabled: Bool, for feature: DesktopBetaFeature) {
        guard enabled.contains(feature) != isEnabled else { return }
        defaults.set(isEnabled, forKey: feature.defaultsKey)
        if feature == .projects, isEnabled { defaults.set(true, forKey: "desktop.projects.sidebarIntroduced") }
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

    // Navigation groups both job kinds and uses plural English names for resource lists.
    var navigationTitle: String {
        switch self {
        case .jobs, .cronjobs: "Jobs & CronJobs"
        case .nodes: StudioLanguage.preference.resolved() == .english ? title : "节点"
        case .namespaces: StudioLanguage.preference.resolved() == .english ? title : "命名空间"
        case .events: studioText("事件")
        default: title
        }
    }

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

    // Keep localized and legacy navigation terms out of the resource spelling parser.
    var navigationAliases: [String] {
        let terms = aliases + [rawValue]
        switch self {
        case .jobs, .cronjobs:
            return ["批处理", "Batch", "Batch Workloads", "jobs", "cronjobs"] + Self.jobs.aliases + Self.cronjobs.aliases
        case .nodes: return terms + ["节点"]
        case .namespaces: return terms + ["命名空间"]
        case .events: return terms + ["事件"]
        case .horizontalpodautoscalers: return terms + ["自动伸缩", "水平自动伸缩", "Autoscaling", "Horizontal Pod Autoscaler"]
        default: return terms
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
    let involvedUID: String?
    let containerField: String?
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
        containerField = reference["fieldPath"] as? String
        involvedUID = reference["uid"] as? String
        let kindName = reference["kind"] as? String ?? ""
        let name = reference["name"] as? String ?? ""
        let namespace = reference["namespace"] as? String ?? ""
        targetName = [kindName, name].filter { !$0.isEmpty }.joined(separator: "/")
        if let kind = DesktopResourceKind(spelling: kindName), KubernetesResourceName.valid(name, kind: kind),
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

struct DesktopNodeStatus: Sendable {
    enum Readiness: Sendable { case ready, notReady, unknown }

    let readiness: Readiness
    let transitions: [String]
    let taints: [String]
    let schedulingDisabled: Bool
    let conditions: [String]
    let allocatable: DesktopCompute
    let internalIP: String?
    let podCapacity: String?
    let osImage: String?
    let kubeletVersion: String?
    let changes: [(date: Date, type: String, condition: String)]

    init(spec: [String: Any], status: [String: Any]) {
        let reported = status["conditions"] as? [[String: Any]] ?? []
        let info = status["nodeInfo"] as? [String: Any]
        osImage = info?["osImage"] as? String
        kubeletVersion = info?["kubeletVersion"] as? String
        let ready = reported.first { $0["type"] as? String == "Ready" }?["status"] as? String
        switch ready {
        case "True": readiness = .ready
        case "False": readiness = .notReady
        default: readiness = .unknown
        }
        schedulingDisabled = spec["unschedulable"] as? Bool == true
        let pressureTypes: Set<String> = ["MemoryPressure", "DiskPressure", "PIDPressure", "NetworkUnavailable"]
        changes = reported.compactMap { condition in
            guard let type = condition["type"] as? String, type == "Ready" || pressureTypes.contains(type),
                  let date = DesktopCronJobTiming.timestamp(condition["lastTransitionTime"] as? String) else { return nil }
            let fields = [type, condition["status"] as? String, condition["reason"] as? String].compactMap { $0 }
            return (date, type, fields.joined(separator: " · "))
        }.sorted { $0.date > $1.date }
        transitions = reported.compactMap { condition in
            guard let type = condition["type"] as? String, type == "Ready" || pressureTypes.contains(type) else { return nil }
            return [type, condition["status"] as? String ?? "—", condition["reason"] as? String ?? "",
                    condition["lastTransitionTime"] as? String ?? "—"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        taints = (spec["taints"] as? [[String: Any]] ?? []).compactMap { taint in
            guard let key = taint["key"] as? String, let effect = taint["effect"] as? String else { return nil }
            return key + ":" + effect
        }.sorted()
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
