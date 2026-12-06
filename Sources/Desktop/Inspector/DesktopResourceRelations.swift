import Foundation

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
    var issue: String?
    var workloadChildren: [DesktopResourceRow] = []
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

        init(runs: [DesktopResourceRow]) {
            self.runs = DesktopBatchOutline.recentFirst(runs)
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
    }

    static func endpointReadiness(for service: DesktopResourceReference, in connection: DesktopConnection) async -> EndpointReadiness? {
        try? await readEndpointReadiness(for: service, in: connection)
    }

    static func readEndpointReadiness(for service: DesktopResourceReference, in connection: DesktopConnection) async throws -> EndpointReadiness? {
        guard service.kind == .services, !service.namespace.isEmpty else { return nil }
        let associated = try await slices(for: service, in: connection)
        guard !associated.isEmpty else { return nil }
        var readiness: [String: Bool] = [:]
        for endpoint in associated.flatMap(\.endpoints) {
            guard let address = endpoint.addresses?.first, !address.isEmpty else { return nil }
            // Endpoint conditions treat an omitted ready as true. Keep the explicit value for
            // Services that publish not-ready addresses, which may also have terminating endpoints.
            let ready = endpoint.conditions?.ready ?? true
            readiness[address] = readiness[address] == true || ready
        }
        return EndpointReadiness(ready: readiness.values.filter { $0 }.count, total: readiness.count)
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
                targets = try await usedBy(source, in: connection, inventory: inventory)
                label = "引用此配置的 Pod"
            case .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs:
                if source.kind.hasReplicaWorkbench {
                    workloadChildren = try await Self.workloadChildren(of: source, in: connection, inventory: inventory)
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
                     workloadChildren: workloadChildren, inventoryFailure: inventoryFailure)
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

    private static func matchingServices(for row: DesktopResourceRow, among rows: [DesktopResourceRow]) -> [DesktopResourceReference] {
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

    private struct EndpointSlice: Decodable {
        struct Metadata: Decodable {
            struct Owner: Decodable { let uid: String; let kind: String }
            let name: String
            let namespace: String
            let uid: String?
            let labels: [String: String]?
            let ownerReferences: [Owner]?
        }
        struct Endpoint: Decodable {
            struct Conditions: Decodable { let ready: Bool? }
            struct Target: Decodable {
                let kind: String?
                let namespace: String?
                let name: String?
                let uid: String?
            }
            let addresses: [String]?
            let conditions: Conditions?
            let targetRef: Target?
        }
        let metadata: Metadata
        let endpoints: [Endpoint]

        func backends(namespace: String) -> [DesktopResourceReference] {
            endpoints.compactMap { endpoint in
                guard let target = endpoint.targetRef, target.kind == "Pod",
                      let name = target.name, KubernetesResourceKind.validName(name),
                      target.namespace == nil || target.namespace == namespace else { return nil }
                return .init(kind: .pods, name: name, namespace: namespace, uid: target.uid)
            }
        }
    }

    private static func slices(for service: DesktopResourceReference, in connection: DesktopConnection) async throws -> [EndpointSlice] {
        struct SliceList: Decodable { let items: [EndpointSlice] }
        let args = ["get", "endpointslices.discovery.k8s.io", "--selector", "kubernetes.io/service-name=" + service.name, "-o", "json"]
        let command = connection.command(args, namespace: DesktopNamespace.named(service.namespace).listArguments)
        let data = try await DesktopResourceReader.read(command)
        let slices = try JSONDecoder().decode(SliceList.self, from: data)
        return slices.items.filter { slice in
            let metadata = slice.metadata
            guard metadata.namespace == service.namespace,
                  metadata.labels?["kubernetes.io/service-name"] == service.name else { return false }
            let owners = metadata.ownerReferences?.filter { $0.kind == "Service" } ?? []
            if let uid = service.uid, !owners.isEmpty, !owners.contains(where: { $0.uid == uid }) { return false }
            return true
        }
    }
}
