import Foundation

extension AIPodScope {
    var isPod: Bool { pod.kind == .pods }
    var resourceTitle: String { mode == .resource ? (pod.kind.aiResourceTitle ?? pod.kind.title) : mode.title }
}

extension DesktopResourceKind {
    /// Deliberate allowlist. Configuration values, credentials and arbitrary custom objects are never serialized.
    var aiResourceTitle: String? {
        switch self {
        case .pods: "Pod"
        case .deployments: "Deployment"
        case .replicasets: "ReplicaSet"
        case .statefulsets: "StatefulSet"
        case .daemonsets: "DaemonSet"
        case .jobs: "Job"
        case .cronjobs: "CronJob"
        case .services: "Service"
        case .ingresses: "Ingress"
        case .persistentvolumeclaims: "PersistentVolumeClaim"
        case .nodes: "Node"
        case .namespaces: "Namespace"
        default: nil
        }
    }
}

/// Live Service verification keeps local identity and readiness information.
/// Neither a model reply nor the redacted S2 text can supply these facts.
struct AIGoalService: Equatable, Sendable {
    private enum Mode: Sendable { case external, manual, selected }
    private let target: DesktopResourceReference
    private let route: Int
    private let mode: Mode
    private let endpointCount: Int
    private var restarts: [DesktopResourceReference: Int] = [:]
    private var podReady = 0
    private var unresolvedPorts = 0
    private var unexpected = 0
    private(set) var readyPods = Set<DesktopResourceReference>()

    var needsVerification: Bool { mode == .selected }
    var healthy: Bool {
        needsVerification && !readyPods.isEmpty && unexpected == 0 && readyPods.count == restarts.count
    }

    var summary: String {
        switch mode {
        case .external: return studioText("ExternalName 通过 DNS 转发，不使用 Pod 端点。")
        case .manual: return studioText("Service 无选择器，EndpointSlice 中有 \(endpointCount) 条端点记录。")
        case .selected:
            return studioText("选择器匹配 \(restarts.count) 个活跃 Pod，就绪 \(podReady) 个，已核实就绪端点覆盖 \(readyPods.count) 个。")
        }
    }

    var guidance: String {
        switch mode {
        case .external:
            return studioText("从调用方核对 DNS 解析、目标域名和端口。请在配置源修正域名，不要补加选择器。")
        case .manual:
            return studioText("先确认后端是否由外部系统管理。在配置源核对 EndpointSlice 的服务标签、地址与端口，不要猜测选择器。")
        case .selected:
            if restarts.isEmpty {
                return studioText("核对工作负载副本数、Pod 模板标签和 Service 选择器。确认流量目标后，在配置源修正不匹配项，再检查端点。")
            }
            if podReady == 0 {
                return studioText("先排查匹配 Pod 的就绪探针、启动日志和依赖。在配置源修复后等待 Pod 就绪，不要绕过就绪检查。")
            }
            if unresolvedPorts > 0 {
                return studioText("有就绪 Pod 无法匹配命名 targetPort。核对端口名、协议和监听端口，在配置源修正后重新检查。")
            }
            if unexpected > 0 {
                return studioText("端点与当前就绪 Pod 身份不一致。核对发布进度、选择器和 EndpointSlice 来源，避免流量误投。")
            }
            if readyPods.isEmpty {
                return studioText("Pod 已就绪但缺少可核实的端点。核对 EndpointSlice 的所属 Service、目标 Pod、就绪条件和控制器同步。")
            }
            if !healthy {
                return studioText("只有部分副本有就绪端点。逐一核对未就绪 Pod 和发布进度，再检查端点同步。")
            }
            return studioText("就绪端点已覆盖所有匹配副本。请从调用方验证 DNS、网络策略、目标端口和实际业务请求。")
        }
    }

    static func diagnose(_ snapshot: AIPodSnapshot) -> Self? {
        guard let service = snapshot.goalService, snapshot.identity == service.target,
              snapshot.observations[.relatedSummary]?.isFresh(at: .now) == true,
              snapshot.evidence.contains(where: { $0.source == .related && !$0.truncated }) else { return nil }
        return service
    }

    /// Comparison-only key for this process. Do not retain raw selector terms.
    private static func routing(_ row: DesktopResourceRow) -> Int {
        var key = Hasher()
        key.combine(row.serviceSelector)
        key.combine(row.service?.displayType)
        for port in row.service?.ports ?? [] {
            key.combine(port.name)
            key.combine(port.number)
            key.combine(port.protocolName)
            key.combine(port.target)
            key.combine(port.nodePort)
        }
        return key.finalize()
    }

    func matches(_ row: DesktopResourceRow) -> Bool {
        target == row.reference && route == Self.routing(row)
    }

    static func read(_ row: DesktopResourceRow, in connection: DesktopConnection) async throws -> Self {
        guard row.reference.kind == .services, row.reference.uid?.isEmpty == false,
              row.resourceVersion?.isEmpty == false, let service = row.service, service.kind != nil
        else { throw ResourceMutationFailure.targetChanged }
        let route = routing(row)
        if service.kind == .externalName {
            return Self(target: row.reference, route: route, mode: .external, endpointCount: 0)
        }
        let endpoints = try await DesktopResourceRelations.verifiedServiceBackends(for: row.reference, in: connection)
        let selector = row.serviceSelector
        guard !selector.isEmpty else {
            return Self(target: row.reference, route: route, mode: .manual, endpointCount: endpoints.count)
        }
        // The reader only accepts the equality conjunction of this Service's
        // validated labels. Never fall back to an unfiltered Pod list.
        let terms = try selector.keys.sorted().map { key -> String in
            let parts = key.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count <= 2, let name = parts.last, !name.isEmpty, ClusterResourceDraft.validLabelValue(String(name)),
                  parts.count == 1 || KubernetesResourceKind.validName(String(parts[0])),
                  let value = selector[key], ClusterResourceDraft.validLabelValue(value)
            else { throw ResourceMutationFailure.targetChanged }
            return key + "=" + value
        }
        try Task.checkCancellation()
        let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named(row.namespace),
                                                       selector: terms.joined(separator: ","))
        var result = Self(target: row.reference, route: route, mode: .selected, endpointCount: endpoints.count)
        var seen = Set<String>()
        for pod in pods {
            guard pod.namespace == row.namespace, let uid = pod.reference.uid, !uid.isEmpty, seen.insert(uid).inserted,
                  selector.allSatisfy({ pod.labels[$0.key] == $0.value }), let status = pod.pod
            else { throw ResourceMutationFailure.conflict }
            guard pod.podPhase != "Succeeded", pod.podPhase != "Failed", pod.podPhase != "Terminating" else { continue }
            result.restarts[pod.reference] = pod.restarts
            guard DesktopPodState(pod) == .ready, status.conditions.contains(where: { $0.type == "Ready" && $0.status == "True" })
            else { continue }
            result.podReady += 1
            guard service.ports.allSatisfy({ Int($0.target) != nil || !pod.connections.destinations(for: $0).isEmpty })
            else { result.unresolvedPorts += 1; continue }
            if endpoints.pods.contains(pod.reference) { result.readyPods.insert(pod.reference) }
        }
        result.unexpected = endpoints.pods.subtracting(result.readyPods).count
        return result
    }

    static func recheck(_ scope: AIPodScope) async throws -> Self {
        guard scope.mode == .resource, scope.pod.kind == .services, scope.pod.uid?.isEmpty == false,
              scope.workspaceNamespace.contains(scope.pod.namespace) else { throw ResourceMutationFailure.changedScope }
        let budget = DesktopResourceReader.readBudget ?? .init(maximum: 4)
        return try await DesktopResourceReader.$readBudget.withValue(budget) {
            try Task.checkCancellation()
            let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            let result = try await read(row, in: scope.connection)
            try Task.checkCancellation()
            let last = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            guard result.matches(last), last.resourceVersion == row.resourceVersion else { throw ResourceMutationFailure.conflict }
            try Task.checkCancellation()
            return result
        }
    }
}

enum AIResourceDiagnosis {
    static func statusSnapshot(_ row: DesktopResourceRow, capturedAt: Date = .now) -> AIPodSnapshot {
        .resource(row: row, status: status(row), capturedAt: capturedAt)
    }

    static func read(_ scope: AIPodScope, includeEvents: Bool = true, includeRelations: Bool = true,
                     preferredUID: String? = nil) async throws -> AIPodSnapshot {
        let target = scope.pod
        guard !scope.isPod, target.kind.aiResourceTitle != nil, target.uid?.isEmpty == false,
              target.kind.clusterScoped || scope.workspaceNamespace.contains(target.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        let row = try await DesktopResourceReader.row(target, in: scope.connection)
        let captured = Date()
        try Task.checkCancellation()
        async let relations = includeRelations ? relatedEvidence(row, scope: scope) : nil
        var snapshot = statusSnapshot(row, capturedAt: captured)
        if includeEvents {
            do {
                let warnings = try await AIToolRegistry.warnings(for: scope)
                snapshot = snapshot.adding(warnings: warnings, preferredUID: preferredUID)
            } catch {
                try Task.checkCancellation()
                snapshot.recordUnavailable(.podWarnings, outcome: .failure(error))
            }
        }
        if let (related, observation) = try await relations {
            if let related {
                snapshot = snapshot.adding(relation: related, empty: observation.outcome == .successEmpty,
                                           observedAt: observation.capturedAt)
            } else {
                snapshot.recordUnavailable(.relatedSummary, outcome: observation.outcome, at: observation.capturedAt)
            }
        }
        try Task.checkCancellation()
        return snapshot
    }

    static func status(_ row: DesktopResourceRow) -> AIEvidence {
        let title = (row.reference.kind.aiResourceTitle ?? "") + " · " + studioText("资源状态")
        var lines = [row.presentationStatus.title]
        if let progress = row.workloadProgress {
            lines.append("ready/desired=\(progress.readiness)")
            if let updated = progress.updated { lines.append("updated=\(updated)") }
            if let available = progress.available { lines.append("available=\(available)") }
            if let current = progress.currentGeneration { lines.append("generationObserved=\(current)") }
        }
        if let reason = row.workloadHealth?.reason { lines.append(reason) }
        if let revision = row.workloadRevision { lines.append("revision=\(revision)") }
        if let run = row.jobRun {
            lines.append("completed=\(run.completion)")
            if let failed = run.failed { lines.append("failed=\(failed)") }
            if let reason = run.failureReason { lines.append(reason) }
        }
        if let service = row.service {
            lines.append("type=\(service.type) selectorTerms=\(row.serviceSelector.count)")
            lines += service.ports.prefix(12).map { "\($0.protocolName) \($0.number) → \($0.target)" }
        }
        if let ingress = row.ingress {
            lines.append("routes=\(ingress.rules.count) TLS=\(ingress.tls.count) addresses=\(row.ingressAddresses.count)")
        }
        if let pvc = row.pvc {
            lines.append("mode=\(pvc.volumeMode) access=\(pvc.accessModes.joined(separator: ",")) unhealthy=\(pvc.unhealthy)")
            if let requested = pvc.requested { lines.append("requestedBytes=\(requested)") }
            if let allocated = pvc.allocated { lines.append("allocatedBytes=\(allocated)") }
            if let resizing = pvc.resize { lines.append(resizing.title) }
        }
        if let node = row.nodeStatus {
            lines.append("schedulingDisabled=\(node.schedulingDisabled) allocatable=\(node.allocatable.title)")
            lines += node.conditions
        }
        let text = AIEvidenceText.redact(lines.joined(separator: "\n"))
        let excerpt = AIEvidenceText.clip(text, bytes: 4096)
        return .init(id: "S1", kind: .status, title: title, text: excerpt, truncated: excerpt != text)
    }

    // Only send counts and state distributions, never a list of related identities, addresses or labels.
    private static func relatedEvidence(_ row: DesktopResourceRow, scope: AIPodScope) async throws
        -> (AIEvidence?, AIToolObservation) {
        do {
            guard let summary = try await readRelated(row, scope: scope) else {
                return (nil, .init(outcome: .unavailable, capturedAt: .now))
            }
            return (summary.evidence, .init(outcome: summary.empty ? .successEmpty : .successWithData, capturedAt: .now))
        } catch let error as ResourceMutationFailure {
            throw error
        } catch {
            try Task.checkCancellation()
            return (nil, .init(outcome: .failure(error), capturedAt: .now))
        }
    }

    struct RelationSummary: Sendable {
        let evidence: AIEvidence
        let empty: Bool
        let ownerDeployment: DesktopResourceReference?

        init(_ text: String, empty: Bool, truncated: Bool = false, ownerDeployment: DesktopResourceReference? = nil) {
            let safe = AIEvidenceText.redact(text)
            let clipped = AIEvidenceText.clip(safe, bytes: 2048)
            evidence = .init(id: "S2", kind: .status, title: studioText("关联资源"), text: clipped,
                             truncated: truncated || clipped != safe, source: .related)
            self.empty = empty
            self.ownerDeployment = ownerDeployment
        }
    }

    /// A failed relation read is never a citable fact about child resources.
    static func readRelated(_ row: DesktopResourceRow, scope: AIPodScope,
                            podRelation: AIPodRelationPath? = nil) async throws -> RelationSummary? {
        guard row.reference == scope.pod, scope.pod.uid?.isEmpty == false,
              scope.pod.kind.clusterScoped || scope.workspaceNamespace.contains(row.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let target = row.reference
        let connection = scope.connection
        let namespace = DesktopNamespace.named(row.namespace)
        func summary(_ kind: String, _ rows: [DesktopResourceRow]) -> String {
            // Raw reason/status strings on child objects are untrusted.
            let counts = Dictionary(grouping: rows) { row in
                switch row.reference.kind {
                case .pods: DesktopPodState(row).title
                case .jobs: row.batchStatus?.title ?? studioText("未知")
                default: row.workloadStatus.title
                }
            }.mapValues(\.count)
            let statuses = counts.keys.sorted().map { "\($0)=\(counts[$0] ?? 0)" }
            return (["\(kind) × \(rows.count)"] + statuses).joined(separator: " · ")
        }
        let text: String
        let empty: Bool
        switch target.kind {
        case .pods:
            switch podRelation {
            case .owner: return try await podOwner(row, in: connection)
            case .services: return try await podServices(row, in: connection)
            case nil: return nil
            }
        case .services:
            guard row.service?.type != "ExternalName" else { return nil }
            let endpoints = try await DesktopResourceRelations.readServiceEndpoints(for: target, in: connection)
            empty = endpoints.isEmpty
            text = "EndpointSlice ready/total=\(endpoints.count(where: \.ready))/\(endpoints.count)"
        case .ingresses:
            guard let ingress = row.ingress else { return nil }
            let backends = (ingress.rules.compactMap(\.backend) + [ingress.defaultBackend].compactMap { $0 })
                .filter { $0.serviceName != nil }
            guard !backends.isEmpty else { return nil }
            let services = try await DesktopResourceReader.list(.services, in: connection, namespace: namespace)
            let matches = backends.count { backend in
                services.contains { service in
                    guard service.namespace == target.namespace, service.name == backend.serviceName else { return false }
                    return service.service?.ports.contains { port in
                        switch backend.port {
                        case .name(let name): port.name == name
                        case .number(let number): port.number == number
                        case nil: false
                        }
                    } == true
                }
            }
            empty = matches == 0
            text = "Service + port matched/total=\(matches)/\(backends.count)"
        case .cronjobs:
            let history = try await DesktopResourceRelations.cronJobRunHistory(for: target, in: connection)
            empty = history.runs.isEmpty
            text = summary("Job", history.runs)
        case .deployments:
            async let replicas = DesktopResourceReader.list(.replicasets, in: connection, namespace: namespace)
            let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: namespace)
            let owned = try await DesktopResourceRelations.workloadChildren(of: target, among: replicas)
            guard owned.allSatisfy({ $0.reference.uid?.isEmpty == false }) else { return nil }
            let children = DesktopResourceRelations.deploymentPods(of: target, replicas: owned, pods: pods)
            empty = owned.isEmpty && children.isEmpty
            text = summary("ReplicaSet", owned) + "\n" + summary("Pod", children)
        case .nodes, .namespaces, .replicasets, .jobs, .daemonsets, .statefulsets, .persistentvolumeclaims:
            let podScope: DesktopNamespace = switch target.kind {
            case .nodes: scope.workspaceNamespace
            case .namespaces: .named(target.name)
            default: namespace
            }
            let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: podScope)
            let related = pods.filter { pod in
                guard podScope.contains(pod.namespace) else { return false }
                switch target.kind {
                case .nodes: return pod.node == target.name
                case .namespaces: return pod.namespace == target.name
                case .persistentvolumeclaims: return pod.pvcVolumes.contains { $0.claim == target.name }
                default: return pod.controllerOwner == target
                }
            }
            empty = related.isEmpty
            text = summary(target.kind == .nodes ? studioText("当前命名空间范围内的 Pod") : "Pod", related)
        default: return nil
        }
        return .init(text, empty: empty)
    }

    /// Follow controller references with exact UIDs. Never infer a release from a name prefix or label.
    private static func podOwner(_ row: DesktopResourceRow, in connection: DesktopConnection) async throws -> RelationSummary? {
        guard !row.hasUnresolvedController else { return nil }
        guard let controller = row.controllerOwner else {
            return .init(studioText("当前 Pod 没有所属控制器。"), empty: true)
        }
        guard [.replicasets, .statefulsets, .daemonsets, .jobs].contains(controller.kind),
              controller.namespace == row.namespace, controller.uid?.isEmpty == false,
              let kind = controller.kind.aiResourceTitle else { return nil }
        let direct = try await DesktopResourceReader.row(controller, in: connection)
        var lines = ["Pod → " + kind]
        var deployment: DesktopResourceReference?
        if controller.kind == .replicasets {
            guard !direct.hasUnresolvedController else { return nil }
            if let revision = direct.workloadRevision, revision > 0 {
                lines.append(studioText("ReplicaSet 修订 \(revision)"))
            }
            if let parent = direct.controllerOwner {
                guard parent.kind == .deployments, parent.namespace == row.namespace,
                      parent.uid?.isEmpty == false else { return nil }
                let workload = try await DesktopResourceReader.row(parent, in: connection)
                deployment = workload.reference
                lines[0] += " → Deployment"
                if let revision = workload.workloadRevision, revision > 0 {
                    lines.append(studioText("Deployment 修订 \(revision)"))
                }
                if let progress = workload.workloadProgress {
                    lines.append(studioText("Deployment 就绪 \(progress.readiness)"))
                }
            }
        }
        let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named(row.namespace))
        let members = DesktopResourceRelations.workloadChildren(of: controller, among: pods)
        guard members.contains(where: { $0.reference == row.reference }) else { throw ResourceMutationFailure.conflict }
        guard members.allSatisfy({ $0.reference.uid?.isEmpty == false }),
              Set(members.compactMap(\.reference.uid)).count == members.count else { return nil }
        let ready = members.count { DesktopPodState($0) == .ready }
        let restarted = members.count { $0.restarts > 0 }
        lines.append(studioText("同一控制器下的 Pod 就绪 \(ready)/\(members.count)，有重启记录 \(restarted) 个。"))
        return .init(lines.joined(separator: "\n"), empty: false, ownerDeployment: deployment)
    }

    /// Select locally, then check each Service independently. Only an explicit ready,
    /// non-terminating endpoint whose target matches this Pod UID counts as coverage.
    private static func podServices(_ row: DesktopResourceRow, in connection: DesktopConnection) async throws -> RelationSummary? {
        let services = try await DesktopResourceReader.list(.services, in: connection, namespace: .named(row.namespace))
        let matches = DesktopResourceRelations.matchingServices(for: row, among: services.filter { $0.service?.type != "ExternalName" })
            .sorted { $0.name < $1.name }
        guard !matches.isEmpty else { return .init(studioText("没有选择器匹配当前 Pod 的 Service。"), empty: true) }
        let checked = matches.prefix(AIPodRelationPath.serviceLimit)
        var covered = 0
        for service in checked {
            try Task.checkCancellation()
            guard service.uid?.isEmpty == false, KubernetesResourceKind.validName(service.name) else { return nil }
            let targets = try await DesktopResourceRelations.readyEndpointPods(for: service, in: connection)
            if targets.contains(row.reference) { covered += 1 }
        }
        let text = studioText("匹配 \(matches.count) 个 Service，已核对 \(checked.count) 个。EndpointSlice 中当前 Pod 就绪覆盖 \(covered)/\(checked.count)。")
        return .init(text, empty: false, truncated: checked.count < matches.count)
    }
}
