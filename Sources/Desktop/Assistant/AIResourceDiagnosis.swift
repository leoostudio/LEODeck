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

enum AIResourceDiagnosis {
    static func statusSnapshot(_ row: DesktopResourceRow, capturedAt: Date = .now) -> AIPodSnapshot {
        .resource(row: row, evidence: [status(row)], notices: [], capturedAt: capturedAt,
                  warningCount: nil, eventTimes: [:], collectedEvents: false)
    }

    static func read(_ scope: AIPodScope, includeEvents: Bool = true, includeRelations: Bool = true) async throws -> AIPodSnapshot {
        let target = scope.pod
        guard !scope.isPod, target.kind.aiResourceTitle != nil, target.uid?.isEmpty == false,
              target.kind.clusterScoped || scope.workspaceNamespace.contains(target.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        let row = try await DesktopResourceReader.row(target, in: scope.connection)
        let captured = Date()
        try Task.checkCancellation()
        async let relations = includeRelations ? relatedEvidence(row, scope: scope) : nil
        var evidence = [status(row)]
        var notices = [String]()
        var times = [String: Date]()
        var count: Int?
        if includeEvents {
            do {
                let eventScope = target.kind == .namespaces ? DesktopNamespace.named(target.name) : scope.workspaceNamespace
                let events = try await DesktopResourceReader.eventOutput(for: target, in: scope.connection, crossNamespaceScope: eventScope)
                let warnings = events.rows.filter { $0.warning && $0.eventDetail?.target?.uid == target.uid }
                let check = AIPodSnapshot.warningEvidence(warnings)
                count = warnings.count
                evidence += check.items
                times = check.times
                notices += check.notices
            } catch {
                try Task.checkCancellation()
                notices.append(studioText("无法读取 Warning 事件。"))
            }
        }
        if let related = await relations { evidence.insert(related, at: 1) }
        try Task.checkCancellation()
        return .resource(row: row, evidence: evidence, notices: notices, capturedAt: captured,
                         warningCount: count, eventTimes: times,
                         collectedEvents: includeEvents, collectedRelations: includeRelations)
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
    static func relatedEvidence(_ row: DesktopResourceRow, scope: AIPodScope) async -> AIEvidence? {
        do {
            return try await readRelated(row, scope: scope)?.evidence
        } catch {
            if Task.isCancelled { return nil }
            return .init(id: "S2", kind: .status, title: studioText("关联资源"),
                         text: studioText("无法读取关联资源，不能确认其状态。"), source: .related)
        }
    }

    /// Preserve the error category for the runtime. Only the legacy inspector renders a failed read as a notice.
    static func readRelated(_ row: DesktopResourceRow, scope: AIPodScope) async throws
        -> (evidence: AIEvidence, empty: Bool)? {
        guard row.reference == scope.pod, scope.pod.uid?.isEmpty == false,
              scope.pod.kind.clusterScoped || scope.workspaceNamespace.contains(row.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let target = row.reference
        let connection = scope.connection
        let namespace = DesktopNamespace.named(row.namespace)
        func summary(_ kind: String, _ rows: [DesktopResourceRow]) -> String {
            let counts = Dictionary(grouping: rows, by: { $0.presentationStatus.title }).mapValues(\.count)
            let statuses = counts.keys.sorted().map { "\($0)=\(counts[$0] ?? 0)" }
            return (["\(kind) × \(rows.count)"] + statuses).joined(separator: " · ")
        }
        let text: String
        let empty: Bool
        switch target.kind {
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
        let safe = AIEvidenceText.redact(text)
        let clipped = AIEvidenceText.clip(safe, bytes: 2048)
        let evidence = AIEvidence(id: "S2", kind: .status, title: studioText("关联资源"), text: clipped,
                                  truncated: clipped != safe, source: .related)
        return (evidence, empty)
    }
}
