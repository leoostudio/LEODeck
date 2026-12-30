import Foundation

enum DesktopBatchTroubleshooting {
    case paused, overlapping, missed, invalidSchedule, invalidTimeZone, jobCreation
    case podCreation, retries, executionDeadline, podFailure, podStartup, clusterAlreadyExists

    static let scheduleTopics: [Self] = [.paused, .overlapping, .missed, .invalidSchedule, .invalidTimeZone, .jobCreation, .clusterAlreadyExists]
    static let jobTopics: [Self] = [.clusterAlreadyExists, .podCreation, .retries, .executionDeadline, .podFailure, .podStartup]

    static func event(reason: String?, message: String?, for kind: DesktopResourceKind) -> Self? {
        guard kind == .cronjobs || kind == .jobs else { return nil }
        if mentionsClusterAlreadyExists(reason) || mentionsClusterAlreadyExists(message) { return .clusterAlreadyExists }
        if kind == .cronjobs {
            return switch reason {
            case "JobAlreadyActive": .overlapping
            case "MissSchedule", "TooManyMissedTimes": .missed
            case "InvalidSchedule", "UnparseableSchedule": .invalidSchedule
            case "UnknownTimeZone": .invalidTimeZone
            case "FailedCreate": .jobCreation
            default: nil
            }
        }
        return reason == "FailedCreate" ? .podCreation : job(reason: reason, message: nil)
    }

    static func job(reason: String?, message: String?) -> Self? {
        if mentionsClusterAlreadyExists(reason) || mentionsClusterAlreadyExists(message) { return .clusterAlreadyExists }
        return switch reason {
        case "BackoffLimitExceeded", "FailedIndexes", "MaxFailedIndexesExceeded": .retries
        case "DeadlineExceeded": .executionDeadline
        case "PodFailurePolicy": .podFailure
        default: nil
        }
    }

    static func mentionsClusterAlreadyExists(_ text: String?) -> Bool {
        guard let text, text.range(of: "CLUSTER_ALREADY_EXISTS", options: [.caseInsensitive, .literal]) != nil else { return false }
        return text.range(of: #"(?<![A-Za-z0-9_])CLUSTER_ALREADY_EXISTS(?![A-Za-z0-9_])"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    var title: StudioMessage {
        switch self {
        case .paused: "自动调度已暂停"
        case .overlapping: "上一次 Job 仍在运行"
        case .missed: "错过计划时间"
        case .invalidSchedule: "Cron 表达式无效"
        case .invalidTimeZone: "调度时区无效或与预期不符"
        case .jobCreation: "控制器创建 Job 失败"
        case .podCreation: "Job 创建 Pod 失败"
        case .retries: "Pod 失败达到重试限制"
        case .executionDeadline: "Job 超过运行时限"
        case .podFailure: "Pod 命中失败策略"
        case .podStartup: "Pod 一直未启动"
        case .clusterAlreadyExists: "CLUSTER_ALREADY_EXISTS · 集群已存在"
        }
    }

    var resolution: StudioMessage {
        switch self {
        case .paused: "确认可以补跑后，打开自动调度开关。恢复时，符合条件的错过任务可能立即运行。"
        case .overlapping: "并发策略为 Forbid 时会跳过重叠的执行。检查上一次 Job 的运行时长，放宽周期或缩短运行时间。"
        case .missed: "检查控制器运行状态和时钟同步。启动窗口过短时，增大 startingDeadlineSeconds。积压过多时，按业务允许的补跑范围设置该字段。"
        case .invalidSchedule: "在配置周期中选用预设，或检查自定义表达式的五个字段及其取值范围。"
        case .invalidTimeZone: "在 YAML 的 spec.timeZone 中填写有效的 IANA 时区，例如 Asia/Shanghai。未设置时按控制器本地时区执行。"
        case .jobCreation: "根据 CronJob 事件原文检查 Job 模板、命名空间配额、权限或准入策略，修正拒绝创建的原因。"
        case .podCreation: "根据 Job 事件原文检查 Pod 模板、服务账户、配额或准入策略，修正拒绝创建的原因。"
        case .retries: "打开关联 Pod 的日志和退出状态，修复应用错误、缺失配置或内存不足，再重新运行。"
        case .executionDeadline: "检查 Pod 日志和外部依赖以定位耗时步骤。确认任务确实需要更长时间后，再调整 activeDeadlineSeconds。"
        case .podFailure: "检查 Pod 的退出码和状态条件，对照 podFailurePolicy 找到触发规则并修复对应问题。"
        case .podStartup: "查看关联 Pod 的事件。核对镜像地址和拉取凭据、节点容量、资源请求及 PVC 绑定。"
        case .clusterAlreadyExists: "用发起请求的账号和环境核对已有集群。确认归属、配置匹配且集群就绪后，使用现有集群 ID 继续。如果仍在创建，等待就绪。归属或配置不符时，暂停重试并核对任务目标。"
        }
    }

    var prevention: StudioMessage? {
        self == .clusterAlreadyExists ? "将批处理改为先查询再创建。同一批次重试时沿用集群名和幂等键。创建超时或发生冲突后，重新查询集群状态。" : nil
    }
}

struct DesktopResourceRelation: Hashable, Identifiable, Sendable {
    let label: String
    let target: DesktopResourceReference

    var id: Self { self }
}

enum DesktopRelationCategory {
    case reference, network, configuration

    init(label: String) {
        switch label {
        case "服务端点", "服务后端", "匹配的 Service": self = .network
        case "引用的配置", "引用此配置的 Pod", "绑定的角色", "授权绑定": self = .configuration
        default: self = .reference
        }
    }
}

struct DesktopResourceRelations: Sendable {
    typealias Inventory = @Sendable (DesktopResourceKind, DesktopNamespace) async throws -> [DesktopResourceRow]

    var links: [DesktopResourceRelation] = []
    var roleGrants: [DesktopRBACDetails.Grant] = []
    var issue: String?
    var workloadChildren: [DesktopResourceRow] = []
    var usage: [String] = []
    var inventoryFailure: InventoryFailure?
    static let endpointSlice = DesktopResourceKind.discovered(.init(name: "endpointslices",
        kind: "EndpointSlice", group: "discovery.k8s.io", version: "v1", namespaced: true))

    static func inventoryScope(for source: DesktopResourceReference,
                               crossNamespaceScope: DesktopNamespace = .all) -> DesktopInventoryAccess.Scope? {
        let kind: DesktopResourceKind
        switch source.kind {
        case .pods: kind = .services
        case .services: kind = endpointSlice
        case .deployments: kind = .replicasets
        case .cronjobs: kind = .jobs
        case .nodes: return .list(.pods, namespace: crossNamespaceScope)
        case .replicasets, .jobs, .statefulsets, .daemonsets, .configmaps, .secrets, .persistentvolumeclaims, .serviceaccounts:
            kind = .pods
        default: return nil
        }
        return .list(kind, namespace: .named(source.namespace))
    }

    func visible(for source: DesktopResourceReference, stamp: DesktopInventoryAccess.Stamp?,
                 access: DesktopInventoryAccess) -> Self {
        guard let stamp, !stamp.isVisible(in: access) else { return self }
        return .init(links: links.filter { $0.label != Self.inventoryLabel(for: source.kind) }, issue: studioText("权限不足"))
    }

    func retainingInventory(from previous: Self, for source: DesktopResourceReference) -> Self {
        guard case .transient = inventoryFailure else { return self }
        let label = Self.inventoryLabel(for: source.kind)
        var retained = self
        retained.links = Self.sorted(links + previous.links.filter { $0.label == label })
        retained.workloadChildren = previous.workloadChildren
        return retained
    }

    private static func inventoryLabel(for kind: DesktopResourceKind) -> String {
        switch kind {
        case .pods: "匹配的 Service"
        case .services: "服务后端"
        case .nodes: "节点上的 Pod"
        case .configmaps, .secrets, .persistentvolumeclaims, .serviceaccounts: "引用此配置的 Pod"
        default: "下级资源"
        }
    }

    enum InventoryFailure: Sendable {
        case transient
        case denied(DesktopReadError)

        init(_ error: Error) {
            if let denied = error as? DesktopReadError, denied.isAccessDenied { self = .denied(denied) }
            else { self = .transient }
        }
    }

    struct CronJobRunHistory: Sendable {
        enum Latest {
            case job(DesktopResourceRow)
            case unavailable(Date?)
            case empty
        }

        let runs: [DesktopResourceRow]
        let lastStarted: Date?
        let lastManuallyTriggered: Date?
        let succeededCount: Int
        let failedCount: Int

        init(runs: [DesktopResourceRow]) {
            self.runs = DesktopBatchOutline.recentFirst(runs)
            succeededCount = runs.count { $0.batchStatus == .succeeded }
            failedCount = runs.count { $0.batchStatus == .failed }
            lastStarted = runs.compactMap { $0.jobRun?.started }.max()
            lastManuallyTriggered = runs.lazy.filter(\.isManuallyTriggeredJob)
                .compactMap { DesktopCronJobTiming.timestamp($0.created) }.max()
        }

        func latest(for timing: DesktopCronJobTiming) -> Latest {
            let visibleUIDs = Set(runs.compactMap(\.reference.uid))
            guard timing.activeJobUIDs.isSubset(of: visibleUIDs) else { return .unavailable(timing.lastScheduled) }
            guard let latest = runs.first else {
                return timing.lastScheduled.map { .unavailable($0) } ?? .empty
            }
            if let scheduled = timing.lastScheduled {
                let automatic = runs.filter { !$0.isManuallyTriggeredJob }
                if !automatic.contains(where: { $0.jobScheduledAt == scheduled }) {
                    // Older clusters omit the scheduled timestamp. Only an automatically
                    // created Job can account for a recorded automatic schedule.
                    let mayBeLegacy = !automatic.contains { $0.jobScheduledAt != nil }
                        && automatic.contains { DesktopCronJobTiming.timestamp($0.created).map { $0 >= scheduled } ?? false }
                    if !mayBeLegacy { return .unavailable(scheduled) }
                }
            }
            return .job(latest)
        }
    }

    struct EndpointReadiness: Equatable, Sendable {
        let ready: Int
        let total: Int

        init(ready: Int, total: Int) {
            self.ready = ready
            self.total = total
        }

        init(_ endpoints: [ServiceEndpoint]) {
            self.init(ready: endpoints.count(where: \.ready), total: endpoints.count)
        }
    }

    struct ServiceEndpoint: Identifiable, Sendable {
        let address: String
        let ready: Bool
        let pod: DesktopResourceReference?

        var id: String { address }
    }

    struct ServiceEndpointInventory: Sendable {
        fileprivate let slicesByNamespace: [String: [String: [EndpointSlice]]]

        func readiness(for service: DesktopResourceReference) -> EndpointReadiness {
            let slices = slicesByNamespace[service.namespace]?[service.name] ?? []
            return .init(DesktopResourceRelations.serviceEndpoints(in: slices.filter { $0.belongs(to: service) },
                                                                   namespace: service.namespace))
        }
    }

    static func endpointReadiness(for service: DesktopResourceReference, in connection: DesktopConnection) async -> EndpointReadiness? {
        try? await readEndpointReadiness(for: service, in: connection)
    }

    static func readEndpointReadiness(for service: DesktopResourceReference, in connection: DesktopConnection) async throws -> EndpointReadiness? {
        guard service.kind == .services, !service.namespace.isEmpty else { return nil }
        let associated = try await slices(for: service, in: connection)
        guard !associated.isEmpty else { return nil }
        return .init(serviceEndpoints(in: associated, namespace: service.namespace))
    }

    // Keep readiness and target UID on the same endpoint even when a rollout reuses an address.
    static func readyEndpointPods(for service: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> Set<DesktopResourceReference> {
        let associated = try await slices(for: service, in: connection)
        return readyPods(in: associated, namespace: service.namespace)
    }

    /// A verification baseline must not infer readiness from an address or from
    /// the Service label alone. A slice may predate a Service of the same name.
    static func verifiedServiceBackends(for service: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> (count: Int, pods: Set<DesktopResourceReference>) {
        guard let uid = service.uid, !uid.isEmpty else { throw ResourceMutationFailure.targetChanged }
        let associated = try await slices(for: service, in: connection)
        let verified = associated.filter { slice in
            let owners = slice.metadata.ownerReferences?.filter { $0.kind == "Service" } ?? []
            return owners.count == 1 && owners.first?.uid == uid
        }
        return (associated.reduce(0) { $0 + $1.endpoints.count }, readyPods(in: verified, namespace: service.namespace))
    }

    private static func readyPods(in associated: [EndpointSlice], namespace: String) -> Set<DesktopResourceReference> {
        return Set(associated.flatMap(\.endpoints).compactMap { endpoint in
            guard endpoint.conditions?.ready == true, endpoint.conditions?.terminating != true,
                  endpoint.addresses?.contains(where: { !$0.isEmpty }) == true,
                  let pod = endpoint.pod(in: namespace), pod.uid?.isEmpty == false else { return nil }
            return pod
        })
    }

    static func readServiceEndpoints(for service: DesktopResourceReference, in connection: DesktopConnection) async throws -> [ServiceEndpoint] {
        let associated = try await slices(for: service, in: connection)
        return serviceEndpoints(in: associated, namespace: service.namespace)
            .sorted { $0.address.localizedStandardCompare($1.address) == .orderedAscending }
    }

    static func readServiceEndpointInventory(in connection: DesktopConnection, namespace: DesktopNamespace) async throws -> ServiceEndpointInventory {
        let slices = try await listSlices(in: connection, namespace: namespace)
        var grouped: [String: [String: [EndpointSlice]]] = [:]
        for slice in slices {
            guard namespace.contains(slice.metadata.namespace),
                  let service = slice.metadata.labels?["kubernetes.io/service-name"] else { continue }
            grouped[slice.metadata.namespace, default: [:]][service, default: []].append(slice)
        }
        return .init(slicesByNamespace: grouped)
    }

    private static func serviceEndpoints(in slices: [EndpointSlice], namespace: String) -> [ServiceEndpoint] {
        var endpoints: [String: ServiceEndpoint] = [:]
        for slice in slices {
            for endpoint in slice.endpoints {
                // Endpoint conditions treat an omitted ready as true. Keep explicit values, including
                // those published by Services that include terminating or not-ready endpoints.
                let ready = endpoint.conditions?.ready ?? true
                let pod = endpoint.pod(in: namespace)
                for address in endpoint.addresses ?? [] where !address.isEmpty {
                    let previous = endpoints[address]
                    endpoints[address] = .init(address: address, ready: ready || previous?.ready == true,
                                               pod: previous?.pod ?? pod)
                }
            }
        }
        return Array(endpoints.values)
    }

    static func load(for row: DesktopResourceRow, in connection: DesktopConnection, tree: Bool = false,
                     crossNamespaceScope: DesktopNamespace = .all, inventory: Inventory? = nil) async throws -> Self {
        let source = row.reference
        if source.kind.group == .access && source.kind != .serviceaccounts {
            return try await DesktopRBACDetails.relations(for: row, in: connection, crossNamespaceScope: crossNamespaceScope)
        }
        var links = directLinks(for: row)
        var issues: [String] = []
        var workloadChildren: [DesktopResourceRow] = []
        var usage = [String]()
        var inventoryFailure: InventoryFailure?
        if source.kind == .serviceaccounts && !tree {
            let access = try await DesktopRBACDetails.relations(for: row, in: connection, crossNamespaceScope: crossNamespaceScope)
            links += access.links
            if let issue = access.issue { issues.append(issue) }
        }
        if source.kind == .pods && !tree {
            async let deployment = deploymentOwner(of: row, in: connection)
            async let services = matchingServices(for: row, in: connection, inventory: inventory)
            do {
                if let owner = try await deployment { links.append(.init(label: "上级资源", target: owner)) }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DesktopReadError where error.accessDenial == .unauthorized {
                throw error
            } catch {
                issues.append(error.localizedDescription)
            }
            do {
                links += try await services.map { .init(label: "匹配的 Service", target: $0) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues.append(error.localizedDescription)
                inventoryFailure = .init(error)
            }
        }

        do {
            let targets: [DesktopResourceReference]
            let label: String
            switch source.kind {
            case .services:
                let slices = try await slices(for: source, in: connection)
                targets = tree ? slices.map {
                    .init(kind: endpointSlice, name: $0.metadata.name, namespace: source.namespace, uid: $0.metadata.uid)
                } : slices.flatMap { $0.backends(namespace: source.namespace) }
                label = tree ? "服务端点" : "服务后端"
            case endpointSlice:
                let data = try await DesktopResourceReader.read(connection.command(
                    ["get", source.qualifiedName, "-o", "json"], namespace: DesktopNamespace.named(source.namespace).listArguments))
                let slice = try JSONDecoder().decode(EndpointSlice.self, from: data)
                guard slice.metadata.namespace == source.namespace, slice.metadata.name == source.name,
                      source.uid == nil || source.uid == slice.metadata.uid else { throw ResourceMutationFailure.targetChanged }
                targets = slice.backends(namespace: source.namespace)
                label = "服务后端"
            case .nodes:
                let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: crossNamespaceScope,
                                                                 fieldSelector: "spec.nodeName=" + source.name)
                targets = pods.filter { $0.node == source.name }.map(\.reference)
                label = "节点上的 Pod"
            case .configmaps, .secrets, .persistentvolumeclaims, .serviceaccounts:
                let pods = try await list(.pods, namespace: .named(source.namespace), in: connection, inventory: inventory)
                targets = users(of: source, among: pods)
                if !tree && source.kind != .serviceaccounts {
                    usage = DesktopPodConnections.summary(source, among: pods)
                }
                label = "引用此配置的 Pod"
            case .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs:
                if source.kind.hasReplicaWorkbench {
                    workloadChildren = try await Self.workloadChildren(of: source, in: connection, inventory: inventory)
                    targets = workloadChildren.map(\.reference)
                } else if source.kind == .statefulsets || source.kind == .daemonsets {
                    workloadChildren = try await owned(.pods, by: source, in: connection, inventory: inventory)
                    targets = workloadChildren.map(\.reference)
                } else {
                    targets = try await children(of: source, in: connection, inventory: inventory)
                }
                label = "下级资源"
            default:
                targets = []
                label = ""
            }
            links += targets.map { .init(label: label, target: $0) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            issues.append(error.localizedDescription)
            if inventoryScope(for: source) != nil { inventoryFailure = .init(error) }
        }
        return .init(links: sorted(links), issue: issues.isEmpty ? nil : issues.joined(separator: "\n\n"),
                     workloadChildren: workloadChildren, usage: usage, inventoryFailure: inventoryFailure)
    }

    static func usedBy(_ source: DesktopResourceReference, in connection: DesktopConnection,
                       inventory: Inventory? = nil) async throws -> [DesktopResourceReference] {
        try await users(of: source, among: list(.pods, namespace: .named(source.namespace), in: connection, inventory: inventory))
    }

    private static func users(of source: DesktopResourceReference, among rows: [DesktopResourceRow]) -> [DesktopResourceReference] {
        let reference = DesktopResourceReference(kind: source.kind, name: source.name, namespace: source.namespace, uid: nil)
        return rows.filter { $0.configurationReferences.contains(reference) }.map(\.reference)
    }

    static func preview(for row: DesktopResourceRow, relatedRows: [DesktopResourceRow]) -> Self {
        var links = directLinks(for: row)
        let owner = row.reference
        var workloads: [DesktopResourceRow] = []
        switch owner.kind {
        case .pods:
            links += matchingServices(for: row, among: relatedRows).map { .init(label: "匹配的 Service", target: $0) }
        case .configmaps, .secrets, .persistentvolumeclaims, .serviceaccounts:
            links += users(of: owner, among: relatedRows).map { .init(label: "引用此配置的 Pod", target: $0) }
        case .deployments, .replicasets:
            workloads = workloadChildren(of: owner, among: relatedRows)
        case .statefulsets, .daemonsets:
            links += owned(by: owner, among: relatedRows).map { .init(label: "下级资源", target: $0.reference) }
        default: break
        }
        return .init(links: sorted(links), workloadChildren: workloads)
    }

    private static func directLinks(for row: DesktopResourceRow) -> [DesktopResourceRelation] {
        var links = row.configurationReferences.map { DesktopResourceRelation(label: "引用的配置", target: $0) }
        if let owner = row.owner { links.append(.init(label: "上级资源", target: owner)) }
        if let node = row.node, KubernetesResourceKind.validName(node) {
            links.append(.init(label: "运行节点", target: .init(kind: .nodes, name: node, namespace: "", uid: nil)))
        }
        return links
    }

    private static func sorted(_ links: [DesktopResourceRelation]) -> [DesktopResourceRelation] {
        Set(links).sorted {
            ($0.label, $0.target.kind.title, $0.target.namespace, $0.target.name) <
                ($1.label, $1.target.kind.title, $1.target.namespace, $1.target.name)
        }
    }

    static func deploymentOwner(of row: DesktopResourceRow, in connection: DesktopConnection)
        async throws -> DesktopResourceReference? {
        guard let replicaSet = row.controllerOwner, replicaSet.kind == .replicasets,
              replicaSet.uid?.isEmpty == false else { return nil }
        let parent = try await DesktopResourceReader.row(replicaSet, in: connection)
        guard let deployment = parent.deploymentController, deployment.uid?.isEmpty == false else { return nil }
        return deployment
    }

    private static func matchingServices(for row: DesktopResourceRow, in connection: DesktopConnection, inventory: Inventory?)
        async throws -> [DesktopResourceReference] {
        guard !row.labels.isEmpty, KubernetesResourceKind.validNamespace(row.namespace) else { return [] }
        return try await matchingServices(for: row, among: list(.services, namespace: .named(row.namespace), in: connection, inventory: inventory))
    }

    static func matchingServices(for row: DesktopResourceRow, among rows: [DesktopResourceRow]) -> [DesktopResourceReference] {
        rows.filter { service in
            service.namespace == row.namespace && !service.serviceSelector.isEmpty
                && service.serviceSelector.allSatisfy { row.labels[$0.key] == $0.value }
        }.map(\.reference)
    }

    private static func children(of owner: DesktopResourceReference, in connection: DesktopConnection, inventory: Inventory?)
        async throws -> [DesktopResourceReference] {
        let kind: DesktopResourceKind = switch owner.kind {
        case .deployments: .replicasets
        case .cronjobs: .jobs
        default: .pods
        }
        return try await owned(kind, by: owner, in: connection, inventory: inventory).map(\.reference)
    }

    static func cronJobRunHistory(for owner: DesktopResourceReference, in connection: DesktopConnection,
                                  inventory: Inventory? = nil) async throws -> CronJobRunHistory {
        guard owner.kind == .cronjobs else { return .init(runs: []) }
        return .init(runs: try await owned(.jobs, by: owner, in: connection, inventory: inventory))
    }

    static func jobPods(for owner: DesktopResourceReference, in connection: DesktopConnection,
                        inventory: Inventory? = nil) async throws -> [DesktopResourceRow] {
        guard owner.kind == .jobs else { return [] }
        return try await owned(.pods, by: owner, in: connection, inventory: inventory).sorted { $0.name < $1.name }
    }

    static func workloadChildren(of owner: DesktopResourceReference, in connection: DesktopConnection,
                                 inventory: Inventory? = nil) async throws -> [DesktopResourceRow] {
        guard owner.kind.hasReplicaWorkbench, owner.uid?.isEmpty == false,
              KubernetesResourceKind.validNamespace(owner.namespace) else { return [] }
        let kind: DesktopResourceKind = owner.kind == .deployments ? .replicasets : .pods
        return try await workloadChildren(of: owner, among: list(kind, namespace: .named(owner.namespace), in: connection, inventory: inventory))
    }

    static func workloadChildren(of owner: DesktopResourceReference, among rows: [DesktopResourceRow]) -> [DesktopResourceRow] {
        guard owner.uid?.isEmpty == false else { return [] }
        return rows.filter { $0.namespace == owner.namespace && $0.controllerOwner == owner }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func deploymentPods(of owner: DesktopResourceReference, replicas: [DesktopResourceRow],
                               pods: [DesktopResourceRow]) -> [DesktopResourceRow] {
        let controllers = Set(workloadChildren(of: owner, among: replicas).map(\.reference))
        return pods.filter { pod in
            pod.namespace == owner.namespace && pod.controllerOwner.map(controllers.contains) == true
        }
    }

    static func prioritizedPods(_ pods: [DesktopResourceRow]) -> [DesktopResourceRow] {
        func priority(_ pod: DesktopResourceRow) -> Int {
            switch DesktopPodState(pod) {
            case .failure: 0
            case .unready, .waiting: 1
            case .terminating, .unknown: 2
            case .ready, .completed: 3
            }
        }
        return pods.sorted {
            let lhs = priority($0)
            let rhs = priority($1)
            return lhs == rhs ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : lhs < rhs
        }
    }

    private static func owned(_ kind: DesktopResourceKind, by owner: DesktopResourceReference, in connection: DesktopConnection,
                              inventory: Inventory?)
        async throws -> [DesktopResourceRow] {
        guard owner.uid?.isEmpty == false, KubernetesResourceKind.validNamespace(owner.namespace) else { return [] }
        return try await owned(by: owner, among: list(kind, namespace: .named(owner.namespace), in: connection, inventory: inventory))
    }

    static func owned(by owner: DesktopResourceReference, among rows: [DesktopResourceRow]) -> [DesktopResourceRow] {
        guard owner.uid?.isEmpty == false else { return [] }
        return rows.filter { $0.namespace == owner.namespace && (owner.kind == .cronjobs ? $0.cronJobOwner : $0.owner) == owner }
    }

    private static func list(_ kind: DesktopResourceKind, namespace: DesktopNamespace, in connection: DesktopConnection,
                             inventory: Inventory?) async throws -> [DesktopResourceRow] {
        if let inventory { return try await inventory(kind, namespace) }
        return try await DesktopResourceReader.list(kind, in: connection, namespace: namespace)
    }

    fileprivate struct EndpointSlice: Decodable, Sendable {
        struct Metadata: Decodable, Sendable {
            struct Owner: Decodable, Sendable { let uid: String; let kind: String }
            let name: String
            let namespace: String
            let uid: String?
            let labels: [String: String]?
            let ownerReferences: [Owner]?
        }
        struct Endpoint: Decodable, Sendable {
            struct Conditions: Decodable, Sendable {
                let ready: Bool?
                let terminating: Bool?
            }
            struct Target: Decodable, Sendable {
                let kind: String?
                let namespace: String?
                let name: String?
                let uid: String?
            }
            let addresses: [String]?
            let conditions: Conditions?
            let targetRef: Target?

            func pod(in namespace: String) -> DesktopResourceReference? {
                guard let target = targetRef, target.kind == "Pod",
                      let name = target.name, KubernetesResourceKind.validName(name),
                      target.namespace == nil || target.namespace == namespace else { return nil }
                return .init(kind: .pods, name: name, namespace: namespace, uid: target.uid)
            }
        }
        let metadata: Metadata
        let endpoints: [Endpoint]

        func backends(namespace: String) -> [DesktopResourceReference] {
            endpoints.compactMap { $0.pod(in: namespace) }
        }

        func belongs(to service: DesktopResourceReference) -> Bool {
            guard metadata.namespace == service.namespace,
                  metadata.labels?["kubernetes.io/service-name"] == service.name else { return false }
            guard let uid = service.uid else { return true }
            let owners = metadata.ownerReferences?.filter { $0.kind == "Service" } ?? []
            return owners.isEmpty || owners.contains { $0.uid == uid }
        }
    }

    private static func slices(for service: DesktopResourceReference, in connection: DesktopConnection) async throws -> [EndpointSlice] {
        guard !service.namespace.isEmpty else { return [] }
        return try await listSlices(in: connection, namespace: .named(service.namespace),
                                    selector: "kubernetes.io/service-name=" + service.name)
            .filter { $0.belongs(to: service) }
    }

    private static func listSlices(in connection: DesktopConnection, namespace: DesktopNamespace,
                                   selector: String? = nil) async throws -> [EndpointSlice] {
        struct SliceList: Decodable { let items: [EndpointSlice] }
        let filter = selector.map { ["--selector", $0] } ?? []
        let args = ["get", "endpointslices.discovery.k8s.io"] + filter + ["-o", "json"]
        let command = connection.command(args, namespace: namespace.listArguments, requestTimeout: "15s")
        let data = try await DesktopResourceReader.read(command, timeout: 18, outputLimit: 32 * 1024 * 1024)
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(SliceList.self, from: data).items
        }.value
    }
}
