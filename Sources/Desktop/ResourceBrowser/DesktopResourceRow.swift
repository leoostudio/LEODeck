import Foundation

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
    private(set) var deletionStarted: Date?
    private(set) var immutableConfiguration = false
    private(set) var updateStrategy: String?
    private(set) var updatePartition: Int?
    private(set) var mixedRevisions = false
    private(set) var podManagementPolicy: String?
    private(set) var targetRevision: String?
    private(set) var readinessGates: Set<String> = []
    var pod: PodResult? = nil
    var owner: DesktopResourceReference? = nil
    var controllerOwner: DesktopResourceReference? = nil
    private(set) var hasUnresolvedController = false
    var access: DesktopRBACDetails? = nil
    var configurationReferences: Set<DesktopResourceReference> = []
    var connections = DesktopPodConnections()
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
    private(set) var finderImages: [String] = []
    private(set) var finderAddresses: [String] = []
    var servicePorts: [String] = []
    var eventDetail: DesktopEventDetail?
    var autoscaler: DesktopHPADetails?
    var namespaceTerminating: Bool { reference.kind == .namespaces && status == "Terminating" }
    var workloadProgress: DesktopWorkloadProgress?
    var workloadDetails: DesktopWorkloadDetails?
    private(set) var workloadHealth: DesktopWorkloadHealth?
    private(set) var batchStatus: DesktopBatchStatus?
    private(set) var jobRequestSummary: String?
    // A process-local comparison key only. Do not retain command arguments or environment values.
    private(set) var jobTemplateKey: Int?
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
        summary.connections = connections
        summary.serviceSelector = serviceSelector
        summary.ingress = ingress
        summary.ingressAddresses = ingressAddresses
        summary.pvc = pvc
        summary.service = service
        summary.finderImages = finderImages
        summary.finderAddresses = finderAddresses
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
            immutableConfiguration = object["immutable"] as? Bool == true
            configurationKeyCount = ((object["data"] as? [String: String])?.count ?? 0)
                + ((object["binaryData"] as? [String: String])?.count ?? 0)
        }
        pod = rendered?.pod
        if let time = metadata["deletionTimestamp"] as? String { deletionStarted = DesktopCronJobTiming.timestamp(time) }
        if kind == .statefulsets || kind == .daemonsets {
            if kind == .statefulsets {
                podManagementPolicy = spec["podManagementPolicy"] as? String ?? "OrderedReady"
                targetRevision = state["updateRevision"] as? String
            }
            let strategy = spec["updateStrategy"] as? [String: Any]
            updateStrategy = strategy?["type"] as? String
            updatePartition = (strategy?["rollingUpdate"] as? [String: Any])?["partition"] as? Int
            if let before = state["currentRevision"] as? String, let after = state["updateRevision"] as? String {
                mixedRevisions = before != after
            }
        }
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
        if kind == .nodes {
            finderAddresses = (state["addresses"] as? [[String: String]] ?? []).compactMap {
                ["InternalIP", "ExternalIP"].contains($0["type"] ?? "") ? $0["address"] : nil
            }
        }
        if kind == .pods {
            readinessGates = Set((spec["readinessGates"] as? [[String: Any]] ?? []).compactMap { $0["conditionType"] as? String })
            finderAddresses = pod?.addresses ?? []
            finderImages = Self.images(in: spec)
            configurationReferences = Self.configurationReferences(in: spec, namespace: namespace)
            connections = DesktopPodConnections(spec)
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
            finderImages = Self.images(in: podSpec)
            configurationReferences = Self.configurationReferences(in: podSpec, namespace: namespace)
            connections = DesktopPodConnections(podSpec)
            if kind == .jobs, let containers = podSpec["containers"] as? [[String: Any]] {
                if !containers.isEmpty, containers.allSatisfy({ ($0["image"] as? String)?.isEmpty == false }) {
                    var inputs = spec.filter { !["selector", "template"].contains($0.key) }
                    inputs["pod"] = podSpec
                    if JSONSerialization.isValidJSONObject(inputs) {
                        jobTemplateKey = (try? JSONSerialization.data(withJSONObject: inputs, options: .sortedKeys))?.hashValue
                    }
                }
                let requests = containers.compactMap { container -> String? in
                    guard let name = container["name"] as? String,
                          let resources = container["resources"] as? [String: Any],
                          let values = resources["requests"] as? [String: String] else { return nil }
                    let budget = DesktopCompute(cpu: values["cpu"], memory: values["memory"]).title
                    return budget.isEmpty ? nil : name + " · " + budget
                }
                if !requests.isEmpty { jobRequestSummary = requests.joined(separator: "\n") }
            }
        }
        if kind == .cronjobs, let job = spec["jobTemplate"] as? [String: Any], let jobSpec = job["spec"] as? [String: Any],
           let template = jobSpec["template"] as? [String: Any], let podSpec = template["spec"] as? [String: Any] {
            finderImages = Self.images(in: podSpec)
            configurationReferences = Self.configurationReferences(in: podSpec, namespace: namespace)
            connections = DesktopPodConnections(podSpec)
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

    private static func images(in spec: [String: Any]) -> [String] {
        ["containers", "initContainers", "ephemeralContainers"].flatMap { key in
            (spec[key] as? [[String: Any]] ?? []).compactMap { $0["image"] as? String }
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
