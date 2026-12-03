import Foundation

enum NodeMaintenanceAction: String, CaseIterable, Identifiable, Sendable {
    case cordon, uncordon, drain

    var id: Self { self }

    var title: String {
        switch self {
        case .cordon: studioText("禁止节点调度")
        case .uncordon: studioText("恢复节点调度")
        case .drain: studioText("排空节点")
        }
    }

    var icon: String {
        switch self {
        case .cordon: "pause.circle"
        case .uncordon: "play.circle"
        case .drain: "arrow.up.forward.square"
        }
    }
}

struct NodeMaintenanceRequest: Identifiable, Sendable {
    let id = UUID()
    let action: NodeMaintenanceAction
    let target: MaintenanceTarget
}

struct NodeMaintenancePreview: Sendable {
    let requestID: UUID
    let uid: String
    let version: String
    let isCordoned: Bool
    let pods: [DrainPod]
}

struct DrainPod: Identifiable, Sendable {
    enum Disposition: Equatable, Sendable {
        case evict, terminating, excluded(String), blocked(String)

        var isCandidate: Bool { self == .evict || self == .terminating }
        var isBlocked: Bool { if case .blocked = self { return true }; return false }

        var title: String {
            switch self {
            case .evict: studioText("将请求驱逐")
            case .terminating: studioText("正在终止")
            case .excluded(let reason), .blocked(let reason): reason
            }
        }
    }

    let reference: DesktopResourceReference
    let disposition: Disposition

    var id: DesktopResourceReference { reference }
    var title: String { reference.namespace + " / " + reference.name }
}

enum NodeMaintenance {
    static func prepare(_ request: NodeMaintenanceRequest) async throws -> NodeMaintenancePreview {
        let target = request.target
        try await WorkloadMaintenance.requireAccess("patch", resource: target.argument, target: target)
        let node = try await readNode(target)
        let pods = request.action == .drain ? try await readPods(target) : []
        for pod in pods where pod.disposition == .evict {
            try await WorkloadMaintenance.requireAccess("create", resource: "pods/" + pod.reference.name,
                subresource: "eviction", target: .init(connection: target.connection, resource: pod.reference))
        }
        return .init(requestID: request.id, uid: node.uid, version: node.version, isCordoned: node.unschedulable, pods: pods)
    }

    @MainActor
    static func execute(_ request: NodeMaintenanceRequest, preview: NodeMaintenancePreview,
                        drainWait: Duration = .seconds(20), validate: () throws -> Void) async throws -> String {
        guard request.id == preview.requestID, request.target.resource.uid == preview.uid else {
            throw ResourceMutationFailure.targetChanged
        }
        try validate()
        let node = try await readNode(request.target)
        guard node.version == preview.version, node.unschedulable == preview.isCordoned else {
            throw ResourceMutationFailure.conflict
        }
        if request.action == .drain {
            return try await drain(request.target, preview: preview, wait: drainWait, validate: validate)
        }

        let cordoned = request.action == .cordon
        guard preview.isCordoned != cordoned else { throw ResourceMutationFailure.noChanges }
        try validate()
        try await setScheduling(request.target, preview: preview, cordoned: cordoned)
        guard let updated = try? await readNode(request.target), updated.unschedulable == cordoned else {
            throw DesktopReadError(studioText("已提交节点变更，暂未能核实调度状态。"))
        }
        return cordoned ? studioText("已禁止节点调度") : studioText("已恢复节点调度")
    }

    @MainActor
    private static func drain(_ target: MaintenanceTarget, preview: NodeMaintenancePreview,
                              wait: Duration, validate: () throws -> Void) async throws -> String {
        let pods = try await readPods(target)
        guard !preview.pods.contains(where: { $0.disposition.isBlocked }),
              !pods.contains(where: { $0.disposition.isBlocked }) else {
            throw DesktopReadError(studioText("节点上有阻止排空的 Pod。请处理后重新预览。"))
        }
        let reviewed = Set(preview.pods.filter { $0.disposition.isCandidate }.map(\.reference))
        let candidates = pods.filter { $0.disposition.isCandidate }
        guard candidates.allSatisfy({ reviewed.contains($0.reference) }) else { throw ResourceMutationFailure.conflict }

        try validate()
        if !preview.isCordoned { try await setScheduling(target, preview: preview, cordoned: true) }
        var accepted = 0
        do {
            for pod in candidates where pod.disposition == .evict {
                try validate()
                // Pod eviction cannot carry a Node precondition. Recheck the reviewed Node before every request.
                try await requireCordonedNode(target)
                try validate()
                try await evict(pod.reference, connection: target.connection)
                accepted += 1
            }
            let clock = ContinuousClock()
            let until = clock.now.advanced(by: wait)
            repeat {
                try validate()
                let remaining = try await readPods(target).filter { $0.disposition.isCandidate || $0.disposition.isBlocked }
                try await requireCordonedNode(target)
                try validate()
                if remaining.isEmpty {
                    return studioText("节点已排空并保持禁止调度")
                }
                if remaining.contains(where: { !reviewed.contains($0.reference) }) {
                    throw ResourceMutationFailure.conflict
                }
                if clock.now >= until {
                    throw DesktopReadError(studioText("仍有 Pod 等待终止，请刷新后核对。"))
                }
                try await Task.sleep(for: .seconds(1))
            } while true
        } catch {
            let detail = error.localizedDescription
            let state = (try? await readNode(target).unschedulable) == true
                ? studioText("排空未完成，节点已禁止调度。") : studioText("排空未完成，请核对节点调度状态。")
            let reason: String
            if detail.localizedCaseInsensitiveContains("disruption budget") || detail.localizedCaseInsensitiveContains("TooManyRequests") {
                let serverMessage = detail.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? detail
                reason = studioText("PodDisruptionBudget 或驱逐限流阻止了驱逐。") + " " + serverMessage
            } else { reason = detail }
            throw DesktopReadError(state + " " + studioText("已确认接受的驱逐请求：\(accepted)。") + " " + reason)
        }
    }

    private static func requireCordonedNode(_ target: MaintenanceTarget) async throws {
        // readNode also checks the Node UID. Status updates alone may change resourceVersion during a drain.
        guard try await readNode(target).unschedulable else {
            throw DesktopReadError(studioText("节点允许调度，已停止排空。请重新预览。"))
        }
    }

    private struct Node: Decodable {
        struct Metadata: Decodable { let name: String; let uid: String; let resourceVersion: String }
        struct Spec: Decodable { let unschedulable: Bool? }
        let metadata: Metadata
        let spec: Spec?
    }

    private static func readNode(_ target: MaintenanceTarget) async throws -> (uid: String, version: String, unschedulable: Bool) {
        guard target.resource.kind == .nodes, target.resource.namespace.isEmpty,
              KubernetesResourceKind.validName(target.resource.name) else { throw ResourceMutationFailure.targetChanged }
        let data = try await DesktopResourceReader.read(target.command(["get", target.argument, "-o", "json"]))
        let node = try JSONDecoder().decode(Node.self, from: data)
        guard node.metadata.name == target.resource.name, node.metadata.uid == target.resource.uid,
              !node.metadata.resourceVersion.isEmpty else { throw ResourceMutationFailure.targetChanged }
        return (node.metadata.uid, node.metadata.resourceVersion, node.spec?.unschedulable == true)
    }

    private static func setScheduling(_ target: MaintenanceTarget, preview: NodeMaintenancePreview, cordoned: Bool) async throws {
        let changes: [[String: Any]] = [
            ["op": "test", "path": "/metadata/uid", "value": preview.uid],
            ["op": "test", "path": "/metadata/resourceVersion", "value": preview.version],
            ["op": "add", "path": "/spec/unschedulable", "value": cordoned],
        ]
        try await WorkloadMaintenance.runWrite(target.command(["patch", target.argument, "--type=json", "--patch-file=/dev/stdin"]),
                                               input: try JSONSerialization.data(withJSONObject: changes))
    }

    private static func evict(_ pod: DesktopResourceReference, connection: DesktopConnection) async throws {
        guard let uid = pod.uid else { throw ResourceMutationFailure.targetChanged }
        let path = "/api/v1/namespaces/" + pod.namespace + "/pods/" + pod.name + "/eviction"
        let manifest: [String: Any] = ["apiVersion": "policy/v1", "kind": "Eviction",
            "metadata": ["name": pod.name, "namespace": pod.namespace], "deleteOptions": ["preconditions": ["uid": uid]]]
        let target = MaintenanceTarget(connection: connection, resource: pod)
        try await WorkloadMaintenance.runWrite(target.command(["create", "--raw", path, "-f", "-"]),
                                               input: try JSONSerialization.data(withJSONObject: manifest))
    }

    private static func readPods(_ target: MaintenanceTarget) async throws -> [DrainPod] {
        struct PodList: Decodable {
            struct Pod: Decodable {
                struct Metadata: Decodable {
                    struct Owner: Decodable { let kind: String; let controller: Bool? }
                    let uid: String
                    let name: String
                    let namespace: String
                    let deletionTimestamp: String?
                    let annotations: [String: String]?
                    let ownerReferences: [Owner]?
                }
                struct Spec: Decodable {
                    struct Volume: Decodable { struct EmptyDir: Decodable {}; let emptyDir: EmptyDir? }
                    let nodeName: String?
                    let volumes: [Volume]?
                }
                let metadata: Metadata
                let spec: Spec
            }
            let items: [Pod]
        }
        let command = target.command(["get", "pods", "--all-namespaces", "--field-selector",
                                      "spec.nodeName=" + target.resource.name, "-o", "json"])
        let data = try await DesktopResourceReader.read(command, outputLimit: 16 * 1024 * 1024)
        let list = try JSONDecoder().decode(PodList.self, from: data)
        return try list.items.compactMap { pod -> DrainPod? in
            guard pod.spec.nodeName == target.resource.name else { return nil }
            let info = pod.metadata
            guard KubernetesResourceKind.validName(info.name), KubernetesResourceKind.validNamespace(info.namespace),
                  !info.uid.isEmpty else { throw ResourceMutationFailure.targetChanged }
            let reference = DesktopResourceReference(kind: .pods, name: info.name, namespace: info.namespace, uid: info.uid)
            let owner = info.ownerReferences?.first(where: { $0.controller == true })
            let disposition: DrainPod.Disposition
            if info.annotations?["kubernetes.io/config.mirror"] != nil {
                disposition = .excluded(studioText("静态 Pod，保留"))
            } else if owner?.kind == "DaemonSet" {
                disposition = .excluded(studioText("DaemonSet Pod，保留"))
            } else if info.deletionTimestamp != nil {
                disposition = .terminating
            } else if owner == nil {
                disposition = .blocked(studioText("无控制器的 Pod"))
            } else if pod.spec.volumes?.contains(where: { $0.emptyDir != nil }) == true {
                disposition = .blocked(studioText("Pod 使用 emptyDir 本地数据"))
            } else {
                disposition = .evict
            }
            return .init(reference: reference, disposition: disposition)
        }.sorted { $0.title < $1.title }
    }
}
