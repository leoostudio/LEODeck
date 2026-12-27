import Foundation

struct ResourceOperationPolicy: Codable, Equatable, Sendable {
    enum Environment: String, Codable, Sendable { case standard, important, production }
    var environment: Environment = .standard
    var confirmDeletion = false
    var confirmBatch = false
    var confirmCluster = false
    var confirmScaleZero = true
    var prohibitNamespaceDeletion = false

    func requiresConfirmation(for target: DesktopResourceReference, deleting: Bool = false,
                              scalingToZero: Bool = false, batch: Bool = false) -> Bool {
        let namespace = target.kind == .namespaces ? target.name : target.namespace
        return environment == .production || (scalingToZero && confirmScaleZero) || namespace.hasPrefix("kube-")
            || (environment == .important && (batch || deleting || scalingToZero || target.kind.clusterScoped))
            || (batch && confirmBatch) || (confirmCluster && target.kind.clusterScoped)
            || (deleting && (batch || confirmDeletion || target.kind.clusterScoped || target.kind == .persistentvolumeclaims))
    }
}

extension ResourceOperationPolicy {
    func deletionBlock(for target: DesktopResourceReference, impact: ResourceOperationImpact?, batch: Bool = false) -> String? {
        if target.kind == .namespaces {
            if prohibitNamespaceDeletion { return studioText("当前 Context 禁止删除命名空间。") }
            if batch { return studioText("命名空间需逐个核对并确认删除。") }
        }
        if target.kind == .persistentvolumeclaims, impact?.mounted == true {
            return studioText("仍有 Pod 引用此 PVC，请先解除挂载并重新核对。")
        }
        if impact?.unknown == true, requiresConfirmation(for: target, deleting: true, batch: batch) {
            return studioText("无法完整核对影响范围，请检查读取权限后重试。")
        }
        return nil
    }

    static func scalesToZero(_ patch: Data?) -> Bool {
        guard let patch, let operations = try? JSONSerialization.jsonObject(with: patch) as? [[String: Any]] else { return false }
        return operations.contains {
            $0["path"] as? String == "/spec/replicas" && $0["op"] as? String != "test" && $0["value"] as? Int == 0
        }
    }
}

/// Only safe display strings escape the analysis. Never include command output, Secret data or Pod environment values.
struct ResourceOperationImpact: Sendable {
    var messages: [String] = []
    var unknown = false
    var mounted = false

    static func references(_ target: DesktopResourceReference, row: DesktopResourceRow) -> Bool {
        guard row.namespace == target.namespace else { return false }
        if target.kind == .secrets, row.ingress?.tls.contains(where: { $0.secretName == target.name }) == true { return true }
        if target.kind == .persistentvolumeclaims, row.pvcVolumes.contains(where: { $0.claim == target.name }) { return true }
        return row.configurationReferences.contains(.init(kind: target.kind, name: target.name,
                                                          namespace: target.namespace, uid: nil))
    }

    static func matches(_ selector: [String: Any], labels: [String: String]) throws -> Bool {
        for (key, value) in selector["matchLabels"] as? [String: String] ?? [:] where labels[key] != value { return false }
        for expression in selector["matchExpressions"] as? [[String: Any]] ?? [] {
            guard let key = expression["key"] as? String else { throw ResourceMutationFailure.targetChanged }
            let values = expression["values"] as? [String] ?? []
            switch expression["operator"] as? String {
            case "In": if labels[key].map(values.contains) != true { return false }
            case "NotIn": if labels[key].map(values.contains) == true { return false }
            case "Exists": if labels[key] == nil { return false }
            case "DoesNotExist": if labels[key] != nil { return false }
            default: throw ResourceMutationFailure.targetChanged
            }
        }
        return true
    }

    private mutating func recordUnknown(_ scope: String) {
        unknown = true
        messages.append(scope + " · " + studioText("影响未知，可能缺少读取权限"))
    }

    static func analyze(_ target: MaintenanceTarget, scope: DesktopNamespace = .all) async throws -> Self {
        let ref = target.resource
        var result = Self()
        switch ref.kind {
        case .pods:
            let object = try await WorkloadMaintenance.readObject(target)
            let metadata = object["metadata"] as? [String: Any]
            let labels = metadata?["labels"] as? [String: String] ?? [:]
            if (metadata?["annotations"] as? [String: String])?["kubernetes.io/config.mirror"] != nil {
                result.messages.append(studioText("静态 Pod 由节点管理。"))
            }
            if let owner = DesktopResourceRow(kind: .pods, object: object)?.controllerOwner,
               [.replicasets, .daemonsets, .statefulsets, .deployments].contains(owner.kind) {
                do {
                    let row = try await DesktopResourceReader.row(owner, in: target.connection)
                    if let progress = row.workloadProgress {
                        result.messages.append(owner.kind.objectKind + "/" + owner.name + " · " + studioText("可用副本")
                            + " " + (progress.available?.formatted() ?? "—"))
                    }
                } catch { result.recordUnknown(owner.kind.objectKind) }
            }
            let volumes = (object["spec"] as? [String: Any])?["volumes"] as? [[String: Any]] ?? []
            if volumes.contains(where: { $0["emptyDir"] != nil }) {
                result.messages.append(studioText("此 Pod 的 emptyDir 数据将丢失。"))
            }
            result.messages.append(studioText("直接删除不会检查 PDB。需要遵守中断预算时请使用重建（驱逐）。"))
            do {
                let data = try await DesktopResourceReader.read(target.command(["get", "poddisruptionbudgets.policy", "-o", "json"]))
                let response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let items = response?["items"] as? [[String: Any]] else { throw ResourceMutationFailure.targetChanged }
                for item in items {
                    guard let selector = (item["spec"] as? [String: Any])?["selector"] as? [String: Any],
                          try matches(selector, labels: labels) else { continue }
                    let name = (item["metadata"] as? [String: Any])?["name"] as? String ?? "?"
                    let allowed = (item["status"] as? [String: Any])?["disruptionsAllowed"] as? Int
                    result.messages.append("PDB/" + name + " · disruptionsAllowed = " + (allowed.map(String.init) ?? "?"))
                }
            } catch { result.recordUnknown("PDB") }
        case .configmaps, .secrets, .persistentvolumeclaims:
            if ref.kind == .persistentvolumeclaims {
                let row = try await DesktopResourceReader.row(ref, in: target.connection)
                result.messages.append("StorageClass · " + (row.pvc?.storageClass ?? "—") + " · " + DesktopPVCStorage.format(row.pvc?.requested))
                let reclaim = await DesktopPVCInventory.reclaimPolicy(for: row, in: target.connection)
                if let volume = row.pvc?.volumeName {
                    result.messages.append("PV/" + volume + " · reclaimPolicy = " + (reclaim ?? "?"))
                    if reclaim == nil { result.recordUnknown("PV") }
                    if reclaim == "Delete" { result.messages.append(studioText("删除 PVC 可能同时销毁底层存储及数据。")) }
                } else { result.messages.append(studioText("未绑定 PV")) }
            }
            var kinds: [DesktopResourceKind] = [.pods, .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs]
            if ref.kind == .secrets { kinds.append(.ingresses) }
            var consumers: [String] = []
            for kind in kinds {
                try Task.checkCancellation()
                do {
                    let rows = try await DesktopResourceReader.list(kind, in: target.connection, namespace: .named(ref.namespace))
                    for row in rows where references(ref, row: row) {
                        if kind == .pods, ref.kind == .persistentvolumeclaims { result.mounted = true }
                        consumers.append(kind.objectKind + "/" + row.name)
                    }
                } catch { result.recordUnknown(kind.objectKind) }
            }
            if !result.unknown || !consumers.isEmpty {
                result.messages.insert(studioText("已识别的引用") + " · " + consumers.count.formatted(), at: 0)
            }
            result.messages += consumers.sorted()
        case .namespaces:
            result.messages.append(studioText("此命名空间中的所有资源和数据都可能被删除。"))
            for kind in [DesktopResourceKind.pods, .deployments, .statefulsets, .daemonsets, .jobs, .cronjobs,
                         .services, .ingresses, .persistentvolumeclaims, .configmaps, .secrets] {
                try Task.checkCancellation()
                do {
                    let rows = try await DesktopResourceReader.list(kind, in: target.connection, namespace: .named(ref.name))
                    result.messages.append(kind.objectKind + " · " + rows.count.formatted())
                } catch { result.recordUnknown(kind.objectKind) }
            }
        case .roles, .clusterroles:
            let kinds: [DesktopResourceKind] = ref.kind == .roles ? [.rolebindings] : [.rolebindings, .clusterrolebindings]
            for kind in kinds {
                let bindingScope = ref.kind == .roles ? DesktopNamespace.named(ref.namespace) : scope
                do {
                    let rows = try await DesktopResourceReader.list(kind, in: target.connection, namespace: bindingScope)
                    for row in rows where row.access?.role?.kind == ref.kind && row.access?.role?.name == ref.name {
                        let title = [row.namespace, kind.objectKind + "/" + row.name].filter { !$0.isEmpty }.joined(separator: " / ")
                        result.messages.append(title + " → " + (row.access?.subjects.map(\.title).joined(separator: ", ") ?? "—"))
                    }
                } catch { result.recordUnknown(kind.objectKind) }
            }
            if ref.kind == .clusterroles, scope.configuredNames != nil { result.recordUnknown("RoleBinding") }
            if result.messages.isEmpty { result.messages.append(studioText("已识别的引用") + " · 0") }
        case .deployments, .daemonsets, .statefulsets, .nodes, .services, .ingresses, .replicasets:
            let row = try await DesktopResourceReader.row(ref, in: target.connection)
            if let progress = row.workloadProgress {
                result.messages.append(studioText("就绪副本") + " · " + progress.readiness)
            }
            if ref.kind == .nodes {
                result.messages.append(studioText("删除节点前请先排空。"))
                if let node = row.nodeStatus {
                    result.messages.append(studioText(node.schedulingDisabled ? "已禁止节点调度" : "允许调度"))
                }
                if scope.configuredNames != nil { result.recordUnknown("Pod") }
            }
            if ref.kind == .services {
                result.messages.append(studioText("删除服务可能中断访问。"))
                do {
                    let ns = DesktopNamespace.named(ref.namespace)
                    let routes = try await DesktopResourceReader.list(.ingresses, in: target.connection, namespace: ns)
                    for route in routes {
                        guard let ingress = route.ingress else { continue }
                        if ingress.defaultBackend?.serviceName == ref.name || ingress.rules.contains(where: { $0.backend?.serviceName == ref.name }) {
                            result.messages.append("Ingress/" + route.name)
                        }
                    }
                    let endpoints = try await DesktopResourceRelations.load(for: row, in: target.connection, tree: true)
                    if endpoints.issue != nil { result.recordUnknown("EndpointSlice") }
                    else { result.messages.append("EndpointSlice · " + endpoints.links.count.formatted()) }
                } catch { result.recordUnknown("Ingress") }
            }
            if let ingress = row.ingress {
                if let name = ingress.defaultBackend?.serviceName { result.messages.append("defaultBackend → " + name) }
                for rule in ingress.rules { result.messages.append(rule.address + " → " + (rule.backend?.serviceName ?? "—")) }
            }
            do {
                let relations = try await DesktopResourceRelations.load(for: row, in: target.connection, crossNamespaceScope: scope)
                if relations.issue != nil { result.recordUnknown(ref.kind.objectKind) }
                if ref.kind == .deployments || ref.kind == .statefulsets || ref.kind == .daemonsets {
                    try await result.addWorkloadImpact(row, relations: relations, connection: target.connection)
                }
                for link in relations.links {
                    result.messages.append([link.target.namespace, link.target.kind.objectKind + "/" + link.target.name]
                        .filter { !$0.isEmpty }.joined(separator: " / "))
                }
            } catch { result.recordUnknown(ref.kind.objectKind) }
        default: break
        }
        try Task.checkCancellation()
        return result
    }

    private mutating func addWorkloadImpact(_ row: DesktopResourceRow, relations: DesktopResourceRelations,
                                            connection: DesktopConnection) async throws {
        let ref = row.reference
        let ns = DesktopNamespace.named(ref.namespace)
        if ref.kind != .daemonsets {
            do {
                let scalers = try await DesktopResourceReader.list(.horizontalpodautoscalers, in: connection, namespace: ns)
                for hpa in scalers where hpa.autoscaler?.targetName == ref.name && hpa.autoscaler?.targetKind == ref.kind.objectKind {
                    messages.append("HPA/" + hpa.name)
                }
            } catch { recordUnknown("HPA") }
        }
        let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: ns)
        let children = ref.kind == .deployments
            ? DesktopResourceRelations.deploymentPods(of: ref, replicas: relations.workloadChildren, pods: pods)
            : DesktopResourceRelations.workloadChildren(of: ref, among: pods)
        switch ref.kind {
        case .deployments:
            if relations.issue == nil { messages.append("Pod · " + children.count.formatted()) }
            messages += children.map { "Pod/" + $0.name }
            do {
                let services = try await DesktopResourceReader.list(.services, in: connection, namespace: ns)
                let matches = Set(children.flatMap { DesktopResourceRelations.matchingServices(for: $0, among: services) })
                messages += matches.map { "Service/" + $0.name }.sorted()
            } catch { recordUnknown("Service") }
        case .daemonsets:
            let nodes = Set(children.compactMap(\.node))
            messages.append("Node · " + nodes.count.formatted())
            messages += nodes.sorted().map { "Node/" + $0 }
        case .statefulsets:
            let retention = row.tableField("spec.persistentVolumeClaimRetentionPolicy.whenDeleted") ?? "Retain"
            messages.append("PVC · whenDeleted = " + retention)
            let claims = Set(children.flatMap { $0.pvcVolumes.map(\.claim) })
            messages += claims.sorted().map { "PVC/" + $0 }
            if retention == "Delete" { messages.append(studioText("删除 PVC 可能同时销毁底层存储及数据。")) }
        default: break
        }
    }
}
