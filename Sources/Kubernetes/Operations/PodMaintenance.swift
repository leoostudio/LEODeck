import Foundation

struct PodRebuildRequest: Identifiable, Sendable {
    let id = UUID()
    let target: MaintenanceTarget
    let workspaceNamespace: DesktopNamespace
}

enum PodMaintenance {
    struct ReplicaStatus: Equatable, Sendable {
        let ready: Int
        let available: Int
        let desired: Int?
    }

    struct RebuildPreview: Sendable {
        let requestID: UUID
        let workload: DesktopResourceReference
        let replicas: ReplicaStatus
    }

    static func workload(for pod: MaintenanceTarget) async throws -> DesktopResourceReference {
        let object = try await readPod(pod)
        return try await resolveWorkload(pod, object: object)
    }

    static func prepare(_ request: PodRebuildRequest) async throws -> RebuildPreview {
        let target = request.target
        let workload = try await rebuildWorkload(target)
        let replicas = try await replicaStatus(of: workload, in: target.connection)
        try await WorkloadMaintenance.requireAccess("create", resource: target.argument, subresource: "eviction",
                                                    target: target)
        return .init(requestID: request.id, workload: workload, replicas: replicas)
    }

    @MainActor
    static func rebuild(_ request: PodRebuildRequest, preview: RebuildPreview, validate: () throws -> Void) async throws {
        guard preview.requestID == request.id else { throw ResourceMutationFailure.targetChanged }
        try validate()
        let target = request.target
        let workload = try await rebuildWorkload(target)
        guard workload == preview.workload else { throw ResourceMutationFailure.conflict }
        _ = try await replicaStatus(of: workload, in: target.connection)
        try validate()
        do {
            try await evict(target)
        } catch let error as DesktopReadError {
            let detail = error.localizedDescription
            if detail.localizedCaseInsensitiveContains("disruption budget") || detail.localizedCaseInsensitiveContains("TooManyRequests") {
                let reason = detail.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? detail
                throw DesktopReadError(studioText("PodDisruptionBudget 或驱逐限流阻止了驱逐。") + " " + reason)
            }
            throw error
        }
    }

    @MainActor
    static func waitForRecovery(_ request: PodRebuildRequest, preview: RebuildPreview, wait: Duration = .seconds(45),
                                onOldPodRemoved: () -> Void) async throws -> ReplicaStatus? {
        let target = request.target
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait)
        var oldPodRemoved = false
        let stateful = preview.workload.kind == .statefulsets

        repeat {
            try Task.checkCancellation()
            if !oldPodRemoved || stateful {
                let data = try await DesktopResourceReader.read(target.command(
                    ["get", target.argument, "--ignore-not-found", "-o", "json"]))
                let object = data.isEmpty ? [:] : fields(try JSONSerialization.jsonObject(with: data))
                let row = DesktopResourceRow(kind: .pods, object: object)
                if !data.isEmpty {
                    guard let row, row.name == target.resource.name, row.namespace == target.resource.namespace,
                          row.reference.uid?.isEmpty == false else { throw ResourceMutationFailure.targetChanged }
                }
                if !oldPodRemoved, row?.reference.uid != target.resource.uid {
                    oldPodRemoved = true
                    onOldPodRemoved()
                }
                if stateful, oldPodRemoved, let row, row.reference.uid?.isEmpty == false,
                   row.reference.uid != target.resource.uid, row.controllerOwner == preview.workload,
                   fields(object["metadata"])["deletionTimestamp"] == nil {
                    let conditions = fields(object["status"])["conditions"] as? [[String: Any]] ?? []
                    if conditions.contains(where: { $0["type"] as? String == "Ready" && $0["status"] as? String == "True" }) {
                        return try await replicaStatus(of: preview.workload, in: target.connection)
                    }
                }
            }
            if oldPodRemoved, !stateful {
                let replicas = try await replicaStatus(of: preview.workload, in: target.connection)
                if let desired = replicas.desired, desired > 0, replicas.available >= desired { return replicas }
            }
            if clock.now >= deadline { return nil }
            try await Task.sleep(for: .seconds(2))
        } while true
    }

    static func evict(_ target: MaintenanceTarget) async throws {
        let pod = target.resource
        guard pod.kind == .pods, let uid = pod.uid, !uid.isEmpty,
              KubernetesResourceKind.validName(pod.name), KubernetesResourceKind.validNamespace(pod.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        let path = "/api/v1/namespaces/" + pod.namespace + "/pods/" + pod.name + "/eviction"
        let manifest: [String: Any] = ["apiVersion": "policy/v1", "kind": "Eviction",
            "metadata": ["name": pod.name, "namespace": pod.namespace], "deleteOptions": ["preconditions": ["uid": uid]]]
        try await WorkloadMaintenance.runWrite(target.command(["create", "--raw", path, "-f", "-"]),
                                               input: try JSONSerialization.data(withJSONObject: manifest))
    }

    private static func readPod(_ target: MaintenanceTarget) async throws -> [String: Any] {
        guard target.resource.kind == .pods, target.resource.uid?.isEmpty == false,
              KubernetesResourceKind.validName(target.resource.name),
              KubernetesResourceKind.validNamespace(target.resource.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        return try await WorkloadMaintenance.readObject(target)
    }

    private static func rebuildWorkload(_ target: MaintenanceTarget) async throws -> DesktopResourceReference {
        let object = try await readPod(target)
        guard fields(object["metadata"])["deletionTimestamp"] == nil else {
            throw DesktopReadError(studioText("Pod 正在终止。"))
        }
        let volumes = fields(object["spec"])["volumes"] as? [[String: Any]] ?? []
        guard !volumes.contains(where: { $0["emptyDir"] != nil }) else {
            throw DesktopReadError(studioText("Pod 使用 emptyDir 本地数据"))
        }
        return try await resolveWorkload(target, object: object)
    }

    private static func resolveWorkload(_ target: MaintenanceTarget, object: [String: Any]) async throws -> DesktopResourceReference {
        guard let pod = DesktopResourceRow(kind: .pods, object: object) else { throw ResourceMutationFailure.targetChanged }
        guard pod.annotations["kubernetes.io/config.mirror"] == nil else {
            throw DesktopReadError(studioText("静态 Pod 由节点管理。"))
        }
        guard let controller = pod.controllerOwner else {
            throw DesktopReadError(studioText(pod.hasUnresolvedController ? "此 Pod 的控制器暂不受支持。" : "无控制器的 Pod"))
        }
        guard controller.uid?.isEmpty == false else { throw ResourceMutationFailure.targetChanged }
        switch controller.kind {
        case .statefulsets, .daemonsets:
            return controller
        case .replicasets:
            if let owner = try await DesktopResourceRelations.deploymentOwner(of: pod, in: target.connection) { return owner }
            throw DesktopReadError(studioText("此 Pod 的 ReplicaSet 没有所属 Deployment。"))
        case .jobs:
            throw DesktopReadError(studioText("此 Pod 属于 Job。若由 CronJob 创建，可从 CronJob 发起新任务。"))
        default:
            throw DesktopReadError(studioText("此 Pod 的控制器暂不受支持。"))
        }
    }

    private static func replicaStatus(of resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> ReplicaStatus {
        let object = try await WorkloadMaintenance.readObject(.init(connection: connection, resource: resource))
        guard fields(object["metadata"])["deletionTimestamp"] == nil else {
            throw DesktopReadError(studioText("所属工作负载正在删除。"))
        }
        let status = fields(object["status"])
        if resource.kind == .daemonsets {
            return .init(ready: status["numberReady"] as? Int ?? 0, available: status["numberAvailable"] as? Int ?? 0,
                         desired: status["desiredNumberScheduled"] as? Int)
        }
        return .init(ready: status["readyReplicas"] as? Int ?? 0, available: status["availableReplicas"] as? Int ?? 0,
                     desired: fields(object["spec"])["replicas"] as? Int)
    }

    private static func fields(_ object: Any?) -> [String: Any] { object as? [String: Any] ?? [:] }
}
