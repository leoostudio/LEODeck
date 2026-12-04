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
    var links: [DesktopResourceRelation] = []
    var issue: String?
    var workloadChildren: [DesktopResourceRow] = []
    static let endpointSlice = DesktopResourceKind.discovered(.init(name: "endpointslices",
        kind: "EndpointSlice", group: "discovery.k8s.io", version: "v1", namespaced: true))

    struct CronJobRunHistory: Sendable {
        let runs: [DesktopResourceRow]
        let lastStarted: Date?
        let lastManuallyTriggered: Date?

        init(runs: [DesktopResourceRow]) {
            self.runs = DesktopBatchOutline.recentFirst(runs)
            lastStarted = runs.compactMap { $0.jobRun?.started }.max()
            lastManuallyTriggered = runs.lazy
                .filter { $0.annotations["cronjob.kubernetes.io/instantiate"] == "manual" }
                .compactMap { DesktopCronJobTiming.timestamp($0.created) }.max()
        }
    }

    struct EndpointReadiness: Equatable, Sendable {
        let ready: Int
        let total: Int
    }

    static func endpointReadiness(for service: DesktopResourceReference, in connection: DesktopConnection) async -> EndpointReadiness? {
        guard service.kind == .services, !service.namespace.isEmpty,
              let associated = try? await slices(for: service, in: connection), !associated.isEmpty else { return nil }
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

    static func load(for row: DesktopResourceRow, in connection: DesktopConnection, tree: Bool = false) async throws -> Self {
        let source = row.reference
        if source.kind.group == .access && source.kind != .serviceaccounts {
            return try await DesktopRBACDetails.relations(for: row, in: connection)
        }
        var links: [DesktopResourceRelation] = []
        if let owner = row.owner { links.append(.init(label: "上级资源", target: owner)) }
        if let node = row.node, KubernetesResourceKind.validName(node) {
            links.append(.init(label: "运行节点", target: .init(kind: .nodes, name: node, namespace: "", uid: nil)))
        }
        links += row.configurationReferences.map { .init(label: "引用的配置", target: $0) }
        var issues: [String] = []
        var workloadChildren: [DesktopResourceRow] = []
        if source.kind == .serviceaccounts && !tree {
            let access = try await DesktopRBACDetails.relations(for: row, in: connection)
            links += access.links
            if let issue = access.issue { issues.append(issue) }
        }
        if source.kind == .pods && !tree {
            async let deployment = deploymentOwner(of: row, in: connection)
            async let services = matchingServices(for: row, in: connection)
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
                let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .all,
                                                                 fieldSelector: "spec.nodeName=" + source.name)
                targets = pods.filter { $0.node == source.name }.map(\.reference)
                label = "节点上的 Pod"
            case .configmaps, .secrets, .persistentvolumeclaims, .serviceaccounts:
                targets = try await usedBy(source, in: connection)
                label = "引用此配置的 Pod"
            case .deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs:
                if source.kind.hasReplicaWorkbench {
                    workloadChildren = try await Self.workloadChildren(of: source, in: connection)
                    targets = workloadChildren.map(\.reference)
                } else {
                    targets = try await children(of: source, in: connection)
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
        }
        return .init(links: sorted(links), issue: issues.isEmpty ? nil : issues.joined(separator: "\n\n"),
                     workloadChildren: workloadChildren)
    }

    static func usedBy(_ source: DesktopResourceReference, in connection: DesktopConnection) async throws -> [DesktopResourceReference] {
        let reference = DesktopResourceReference(kind: source.kind, name: source.name, namespace: source.namespace, uid: nil)
        return try await DesktopResourceReader.list(.pods, in: connection, namespace: .named(source.namespace))
            .filter { $0.configurationReferences.contains(reference) }.map(\.reference)
    }

    private static func sorted(_ links: [DesktopResourceRelation]) -> [DesktopResourceRelation] {
        Set(links).sorted {
            ($0.label, $0.target.kind.title, $0.target.namespace, $0.target.name) <
                ($1.label, $1.target.kind.title, $1.target.namespace, $1.target.name)
        }
    }

    private static func deploymentOwner(of row: DesktopResourceRow, in connection: DesktopConnection)
        async throws -> DesktopResourceReference? {
        guard let replicaSet = row.owner, replicaSet.kind == .replicasets, replicaSet.uid != nil else { return nil }
        let parent = try await DesktopResourceReader.row(replicaSet, in: connection)
        return parent.owner?.kind == .deployments ? parent.owner : nil
    }

    private static func matchingServices(for row: DesktopResourceRow, in connection: DesktopConnection)
        async throws -> [DesktopResourceReference] {
        guard !row.labels.isEmpty, KubernetesResourceKind.validNamespace(row.namespace) else { return [] }
        return try await DesktopResourceReader.list(.services, in: connection, namespace: .named(row.namespace))
            .filter { service in
                !service.serviceSelector.isEmpty && service.serviceSelector.allSatisfy { row.labels[$0.key] == $0.value }
            }
            .map(\.reference)
    }

    private static func children(of owner: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> [DesktopResourceReference] {
        let kind: DesktopResourceKind = switch owner.kind {
        case .deployments: .replicasets
        case .cronjobs: .jobs
        default: .pods
        }
        return try await owned(kind, by: owner, in: connection).map(\.reference)
    }

    static func cronJobRunHistory(for owner: DesktopResourceReference, in connection: DesktopConnection) async throws -> CronJobRunHistory {
        guard owner.kind == .cronjobs else { return .init(runs: []) }
        return .init(runs: try await owned(.jobs, by: owner, in: connection))
    }

    static func jobPods(for owner: DesktopResourceReference, in connection: DesktopConnection) async throws -> [DesktopResourceRow] {
        guard owner.kind == .jobs else { return [] }
        return try await owned(.pods, by: owner, in: connection).sorted { $0.name < $1.name }
    }

    static func workloadChildren(of owner: DesktopResourceReference, in connection: DesktopConnection) async throws -> [DesktopResourceRow] {
        guard owner.kind.hasReplicaWorkbench, owner.uid?.isEmpty == false,
              KubernetesResourceKind.validNamespace(owner.namespace) else { return [] }
        let kind: DesktopResourceKind = owner.kind == .deployments ? .replicasets : .pods
        return try await DesktopResourceReader.list(kind, in: connection, namespace: .named(owner.namespace))
            .filter { $0.namespace == owner.namespace && $0.controllerOwner == owner }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func owned(_ kind: DesktopResourceKind, by owner: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> [DesktopResourceRow] {
        guard owner.uid?.isEmpty == false, KubernetesResourceKind.validNamespace(owner.namespace) else { return [] }
        return try await DesktopResourceReader.list(kind, in: connection, namespace: .named(owner.namespace))
            .filter { (owner.kind == .cronjobs ? $0.cronJobOwner : $0.owner) == owner }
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
