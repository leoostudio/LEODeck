import CryptoKit
import Foundation

/// A previous log belongs to one terminated instance, including when the next one is running.
struct PreviousExit: Equatable, Sendable {
    let pod: DesktopResourceReference
    let container: String
    let restarts: Int
    let finished: String
    let reason: String?
    let code: Int?
    let containerID: String?

    init?(_ row: DesktopResourceRow, container: String) {
        guard row.reference.kind == .pods, row.reference.uid?.isEmpty == false,
              let item = row.pod?.containers.first(where: { $0.name == container }),
              item.health?.state != "Terminated", item.observedRestarts, item.restarts > 0,
              let time = item.terminatedAt, DesktopCronJobTiming.timestamp(time) != nil else { return nil }
        pod = row.reference
        self.container = container
        restarts = item.restarts
        finished = time
        reason = item.terminationReason
        code = item.terminationExitCode
        containerID = item.terminatedContainerID
    }

    static func runningTarget(_ row: DesktopResourceRow) -> Self? {
        guard row.podPhase == "Running", let pod = row.pod else { return nil }
        let restarted = pod.containers.filter {
            $0.isRunning && $0.health?.participatesInReadiness == true && $0.observedRestarts && $0.restarts > 0
        }
        guard restarted.count == 1, let item = restarted.first,
              KubernetesResourceKind.validName(item.name) else { return nil }
        return Self(row, container: item.name)
    }

    func matches(_ row: DesktopResourceRow, failure: CrashExit?) -> Bool {
        if let failure {
            return failure.previous == self && CrashExit(row, container: container) == failure
        }
        return CrashExit(row) == nil && Self.runningTarget(row) == self
    }
}

struct CurrentLogTarget: Equatable, Sendable {
    let pod: DesktopResourceReference
    let container: String
    private let containerID: String
    private let restarts: Int
    let startedAt: String?

    init?(pod: DesktopResourceReference, container: PodResult.Container) {
        guard pod.kind == .pods, pod.uid?.isEmpty == false, container.isRunning,
              container.observedRestarts, let id = container.containerID, !id.isEmpty,
              KubernetesResourceKind.validName(container.name) else { return nil }
        self.pod = pod
        self.container = container.name
        containerID = id
        restarts = container.restarts
        startedAt = container.startedAt
    }

    func matches(_ row: DesktopResourceRow) -> Bool {
        guard row.reference == pod, let item = row.pod?.containers.first(where: { $0.name == container }) else {
            return false
        }
        return Self(pod: row.reference, container: item) == self
    }
}

enum PodFailureKind: String, Sendable {
    case crash = "CrashLoopBackOff", memory = "OOMKilled", image = "ImagePullBackOff", configuration = "CreateContainerConfigError"

    static func classify(_ item: PodResult.Container) -> Self? {
        guard let health = item.health, health.participatesInReadiness else { return nil }
        switch (health.state, health.reason) {
        case ("Waiting", "CrashLoopBackOff"): return item.terminationReason == "OOMKilled" ? .memory : .crash
        case ("Terminated", "OOMKilled"), ("Waiting", "OOMKilled"): return .memory
        case ("Waiting", "ErrImagePull"), ("Waiting", "ImagePullBackOff"), ("Waiting", "InvalidImageName"): return .image
        case ("Waiting", "CreateContainerConfigError"): return .configuration
        default: return nil
        }
    }

    var guidance: String {
        switch self {
        case .crash: studioText("先查退出前的错误，再核对探针和发布差异。")
        case .memory: studioText("先核对内存限制与退出时间。重启后的用量无法说明退出前的峰值。")
        case .image: studioText("镜像尚未拉取成功。先查拉取事件，再核对镜像版本和仓库权限。")
        case .configuration: studioText("检查创建容器失败的事件，核对配置来源和必需的键。")
        }
    }

    var action: String {
        switch self {
        case .crash: studioText("对照启动日志核查入口命令、依赖和探针。仅在确认发布引入故障后考虑回退。")
        case .memory: studioText("对比退出前的内存峰值、节点压力和同版本副本。先排查持续增长，再按容量评估限制。")
        case .image: studioText("核对当前镜像和拉取事件。若仅仓库认证或网络失败，优先修复访问路径。")
        case .configuration: studioText("核对引用对象、命名空间和键。缺失的外部配置应在配置源恢复。")
        }
    }

    var prevention: String {
        switch self {
        case .crash: studioText("发布前验证启动流程、依赖和探针。")
        case .memory: studioText("在代表性负载下记录内存峰值与增长趋势，复查内存预算。")
        case .image: studioText("发布前验证目标平台的镜像可用性和仓库访问权限。")
        case .configuration: studioText("发布前校验必需的配置引用。")
        }
    }
}

/// Identity and symptoms of the selected failing container. A pull failure may have no exit at all.
struct CrashExit: Equatable, Sendable {
    let pod: DesktopResourceReference
    let container: String
    let kind: PodFailureKind
    let status: String
    let restarts: Int
    let finished: String?
    let reason: String?
    let code: Int?
    let previous: PreviousExit?

    init?(_ row: DesktopResourceRow, container: String? = nil) {
        guard row.reference.kind == .pods, row.reference.uid?.isEmpty == false, let details = row.pod,
              row.podPhase != "Terminating", row.podPhase != "Succeeded" else { return nil }
        let failing = details.containers.filter { PodFailureKind.classify($0) != nil }
        let preferred = failing.first { $0.name == (container ?? details.health?.blockingContainer) }
        guard let item = preferred ?? (container == nil ? failing.first : nil),
              let type = PodFailureKind.classify(item) else { return nil }
        pod = row.reference
        self.container = item.name
        kind = type
        status = item.health?.reason ?? type.rawValue
        restarts = item.restarts
        finished = item.terminatedAt
        reason = item.terminationReason
        code = item.terminationExitCode
        previous = (type == .crash || type == .memory) ? PreviousExit(row, container: item.name) : nil
    }

    var title: String { kind == .memory ? kind.rawValue : status }
}

enum PodCheck: String, Codable, Sendable {
    case previousLog, events, resources, compare
    var title: String {
        switch self {
        case .previousLog: studioText("读取上次日志（最多 100 行）")
        case .events: studioText("打开 Pod 事件")
        case .resources: studioText("查看容器详情")
        case .compare: studioText("对比部署配置")
        }
    }
}

/// Keep only bounded, redacted local context. The model has its own explicit evidence selection.
struct PodFindings: Sendable {
    let resources: String
    let probes: [String]
    let image: String
    let event: String?
    let hint: String?
    let containers: [String]

    init(row: DesktopResourceRow, exit: CrashExit, warnings: [DesktopResourceRow]?, metric: DesktopPodMetric?) {
        let budget = row.containerResources[exit.container]
        var text = studioText("内存请求 \(budget?.requests.memory ?? "—") · 限制 \(budget?.limits.memory ?? "—")")
        if let metric, DesktopPodMetric.summarize([metric.key: metric], for: [row], now: Date()).samples == 1,
           let value = metric.containers.first(where: { $0.name == exit.container })?.usage.memory {
            text += "\n" + studioText("最近采样 \(value) · \(metric.timestamp ?? "—")")
        }
        resources = text
        probes = row.containerProbes[exit.container] ?? []
        let items = row.pod?.containers ?? []
        image = items.first(where: { $0.name == exit.container })?.image ?? "—"
        containers = items.filter { PodFailureKind.classify($0) != nil }.map(\.name)
        let related = warnings?.filter { item in
            guard item.warning, let detail = item.eventDetail, detail.target == row.reference else { return false }
            if let field = detail.containerField, !field.isEmpty {
                return field == "spec.containers{\(exit.container)}" || field == "spec.initContainers{\(exit.container)}"
            }
            // Unscoped Pod messages cannot identify one of several failing containers.
            return items.count == 1
        } ?? []
        let candidates = related.filter { item in
            switch exit.kind {
            case .image: ["Failed", "InspectFailed", "FailedToRetrieveImagePullSecret", "BackOff"].contains(item.name)
            case .configuration: item.name == "Failed"
            case .crash, .memory: ["Unhealthy", "Killing", "BackOff", "OOMKilling"].contains(item.name)
            }
        }
        let selected = candidates.first(where: { $0.name != "BackOff" }) ?? candidates.first
        let message = selected?.eventDetail?.message ?? ""
        event = selected.map { AIPodSnapshot.event($0, index: 1).text }
        if warnings == nil {
            hint = studioText("无法读取事件，请检查权限或连接。")
        } else if exit.kind == .image {
            hint = exit.status == "InvalidImageName" ? Self.pullHint("invalid reference") : Self.pullHint(message)
        } else if selected?.name == "Unhealthy" || selected?.name == "Killing" {
            hint = studioText("对照探针失败和退出时间。就绪探针失败本身不会触发重启。")
        } else if exit.kind == .crash && exit.code == 0 {
            hint = studioText("进程正常退出。检查启动命令和工作负载是否应常驻。")
        } else if exit.kind == .crash && exit.code == 137 {
            hint = studioText("退出码 137 不能单独证明内存不足，请核对终止原因。")
        } else { hint = nil }
    }

    static func pullHint(_ message: String) -> String {
        let text = message.lowercased()
        if text.contains("no matching manifest") { return studioText("核对镜像支持的平台与节点架构。") }
        if text.contains("unauthorized") || text.contains("denied") || text.contains("403") || text.contains("401") {
            return studioText("核对仓库授权和 imagePullSecrets 引用，不要粘贴凭据。")
        }
        if text.contains("manifest unknown") || text.contains("not found") || text.contains("invalid reference") {
            return studioText("核对镜像路径、标签或摘要是否已发布。")
        }
        if text.contains("x509") { return studioText("核对仓库证书、域名和节点信任链。") }
        if text.contains("no such host") { return studioText("核对节点到仓库的 DNS 解析。") }
        if text.contains("timeout") || text.contains("connection refused") { return studioText("核对节点到镜像仓库的网络连接。") }
        if text.contains("too many requests") || text.contains("429") { return studioText("检查仓库限流和认证状态。") }
        return studioText("尚无明确的拉取错误，请查看事件详情。")
    }

    static func missing(_ variable: String, in log: String) -> Bool {
        CrashLoopEvidence.missingVariables(in: log).contains(variable)
    }
}

/// Only project the selected container. Raw manifests and environment values never enter the case or model.
struct CrashTemplate: Sendable {
    typealias Object = [String: Any]
    struct Reference: Equatable, Sendable {
        let variable: String
        let source: String
        let name: String
        let key: String
        let optional: Bool

        var description: String { "\(variable) ← \(source) · \(name) / \(key)" }
    }
    let digest: Data
    let container: String
    let image: String
    let memoryLimit: String?
    let goalProbes: AIGoalProbe.Settings
    let references: [String: Reference]
    let variables: Set<String>
    let hasImports: Bool
    let section: String

    static func template(_ data: Data) throws -> Object {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? Object else { throw ResourceMutationFailure.targetChanged }
        return (obj["spec"] as? Object)?["template"] as? Object ?? obj
    }

    static func digest(_ template: Object) throws -> Data {
        var normalized = template
        var meta = normalized["metadata"] as? Object ?? [:]
        var labels = meta["labels"] as? [String: String] ?? [:]
        labels.removeValue(forKey: "pod-template-hash")
        meta["labels"] = labels
        normalized["metadata"] = meta
        let data = try JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys])
        return Data(SHA256.hash(data: data))
    }

    init(_ template: Object, container: String) throws {
        guard let spec = template["spec"] as? Object else { throw ResourceMutationFailure.targetChanged }
        let matches = ["containers", "initContainers"].flatMap { section in
            (spec[section] as? [Object] ?? []).filter { $0["name"] as? String == container }.map { (section, $0) }
        }
        guard matches.count == 1 else { throw ResourceMutationFailure.targetChanged }
        let (section, item) = matches[0]
        goalProbes = .init(container: item)
        self.section = section
        self.container = container
        digest = try Self.digest(template)
        image = item["image"] as? String ?? "—"
        let limits = (item["resources"] as? Object)?["limits"] as? Object
        memoryLimit = limits?["memory"] as? String
        hasImports = !(item["envFrom"] as? [Object] ?? []).isEmpty
        let env = item["env"] as? [Object] ?? []
        let grouped = Dictionary(grouping: env) { $0["name"] as? String ?? "" }
        variables = Set(grouped.keys)
        var refs: [String: Reference] = [:]
        for (variable, entries) in grouped where entries.count == 1 && !variable.isEmpty {
            guard let from = entries[0]["valueFrom"] as? Object, from.count == 1,
                  let source = from.keys.first, ["secretKeyRef", "configMapKeyRef"].contains(source),
                  let ref = from[source] as? Object, let name = ref["name"] as? String,
                  KubernetesResourceKind.validName(name), let key = ref["key"] as? String, !key.isEmpty else { continue }
            refs[variable] = Reference(variable: variable, source: source, name: name, key: key,
                                       optional: ref["optional"] as? Bool == true)
        }
        references = refs
    }

    /// An explicit choice prepares an editable draft. Never copy literals, envFrom or the entire old template.
    func restoring(_ ref: Reference, in original: Data, container: String) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: original) as? Object,
              var spec = root["spec"] as? Object, var template = spec["template"] as? Object,
              try Self.digest(template) == digest, !hasImports, !variables.contains(ref.variable),
              var pod = template["spec"] as? Object, var items = pod[section] as? [Object],
              let index = items.firstIndex(where: { $0["name"] as? String == container })
        else { throw ResourceMutationFailure.conflict }
        var env = items[index]["env"] as? [Object] ?? []
        var source: Object = ["name": ref.name, "key": ref.key]
        if ref.optional { source["optional"] = true }
        env.append(["name": ref.variable, "valueFrom": [ref.source: source]])
        items[index]["env"] = env
        pod[section] = items
        template["spec"] = pod
        spec["template"] = template
        root["spec"] = spec
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }
}

struct CrashComparison: Sendable {
    let target: MaintenanceTarget
    let pod: DesktopResourceReference
    let exit: CrashExit
    let revision: Int64
    let current: CrashTemplate
    let previousRevision: Int64?
    let previous: CrashTemplate?
    let previousReady: Int
    let previousCount: Int
    let currentReady: Int
    let currentCount: Int
    let onCurrent: Bool
    let capturedAt: Date
    var replicaSetCreatedAt: Date? = nil
    var observedImage: String? = nil
    var observedMemoryLimit: String? = nil
    var previousImageVerified = false

    var removed: [CrashTemplate.Reference] {
        guard let previous, previous.section == current.section else { return [] }
        return previous.references.values.filter { !current.variables.contains($0.variable) }.sorted { $0.variable < $1.variable }
    }

    func rollbackFields(_ preview: MaintenancePreview) throws -> [String] {
        guard preview.uid == target.resource.uid, preview.currentRevision == revision,
              let previous, let previousRevision,
              let before = preview.revisions.first(where: { $0.id == revision }),
              let after = preview.revisions.first(where: { $0.id == previousRevision }),
              try CrashTemplate.digest(CrashTemplate.template(before.template)) == current.digest,
              try CrashTemplate.digest(CrashTemplate.template(after.template)) == previous.digest
        else { throw ResourceMutationFailure.conflict }
        func manifest(_ version: WorkloadRevision) throws -> Data {
            let template = try CrashTemplate.template(version.template)
            let resource: [String: Any] = ["kind": "Deployment", "apiVersion": "apps/v1", "spec": ["template": template]]
            return try JSONSerialization.data(withJSONObject: resource, options: [.sortedKeys])
        }
        let paths = try YAMLMergeEngine.differences(from: manifest(before), to: manifest(after)).map(\.path)
        guard !paths.isEmpty else { throw ResourceMutationFailure.noChanges }
        return paths
    }

    var summary: String {
        var lines = [studioText("修订 \(revision) 就绪 \(currentReady)/\(currentCount)")]
        if let previousRevision {
            lines.append(studioText("修订 \(previousRevision) 就绪 \(previousReady)/\(previousCount)"))
        }
        lines.append(onCurrent ? studioText("故障 Pod 属于当前修订。") : studioText("故障 Pod 不属于当前修订。"))
        return lines.joined(separator: "\n")
    }
}

/// Construct a single, bounded field restoration using only the preceding
/// ReplicaSet. The caller separately checks failure events and requests approval.
enum AIGoalRevisionRepair: Equatable, Sendable {
    case memory, image

    func proposal(_ comparison: CrashComparison, original: Data) throws -> (edited: Data, change: String)? {
        typealias Object = CrashTemplate.Object
        let current = comparison.current
        let resource = comparison.target.resource
        let exit = comparison.exit
        guard resource.kind == .deployments, resource.uid?.isEmpty == false,
              resource.namespace == exit.pod.namespace, comparison.pod == exit.pod, comparison.onCurrent,
              comparison.currentReady < comparison.currentCount, comparison.previousReady == comparison.previousCount,
              comparison.revision > 1, comparison.previousRevision == comparison.revision - 1,
              let prior = comparison.previous, prior.section == current.section, prior.container == current.container,
              current.container == exit.container, current.image == comparison.observedImage
        else { return nil }
        guard var root = try JSONSerialization.jsonObject(with: original) as? Object,
              root["kind"] as? String == "Deployment", root["apiVersion"] as? String == "apps/v1",
              let metadata = root["metadata"] as? Object, metadata["name"] as? String == resource.name,
              metadata["namespace"] as? String == resource.namespace,
              let annotations = metadata["annotations"] as? [String: String],
              annotations["deployment.kubernetes.io/revision"] == String(comparison.revision),
              var spec = root["spec"] as? Object, var template = spec["template"] as? Object,
              try CrashTemplate.digest(template) == current.digest, var pod = template["spec"] as? Object,
              var items = pod[current.section] as? [Object],
              let index = items.firstIndex(where: { $0["name"] as? String == exit.container })
        else { throw ResourceMutationFailure.conflict }
        let change: String
        switch self {
        case .memory:
            guard exit.kind == .memory, exit.reason == "OOMKilled", exit.code != 0,
                  let finished = exit.finished, DesktopCronJobTiming.timestamp(finished) != nil,
                  let from = current.memoryLimit, from == comparison.observedMemoryLimit, let to = prior.memoryLimit,
                  let smaller = Self.memoryBytes(from), let larger = Self.memoryBytes(to),
                  larger > smaller, larger <= 2 * smaller,
                  var resources = items[index]["resources"] as? Object, var limits = resources["limits"] as? Object
            else { return nil }
            limits["memory"] = to
            resources["limits"] = limits
            items[index]["resources"] = resources
            change = "resources.limits.memory · \(from) → \(to)"
        case .image:
            guard exit.kind == .image, exit.status == "ImagePullBackOff" || exit.status == "ErrImagePull",
                  let from = Self.versionedImage(current.image), let to = Self.versionedImage(prior.image),
                  from.repository == to.repository, from != to,
                  from.digest == nil || (to.digest != nil && from.digest != to.digest),
                  to.digest != nil || (comparison.previousReady > 0 && comparison.previousImageVerified)
            else { return nil }
            items[index]["image"] = prior.image
            change = "image · \(from.fullName) → \(to.fullName)"
        }
        pod[current.section] = items
        template["spec"] = pod
        // Do not roll an unrelated field back, or mix a historical image with a
        // different command, environment or mount layout.
        guard try CrashTemplate.digest(template) == prior.digest else { return nil }
        spec["template"] = template
        root["spec"] = spec
        return (try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]), change)
    }

    private static func memoryBytes(_ value: String) -> Double? {
        guard value.range(of: #"\A[1-9][0-9]{0,18}(?:[KMGT]i|[kMGT])?\z"#, options: .regularExpression) != nil,
              let bytes = DesktopCompute.quantity(value), bytes < Double(Int64.max) else { return nil }
        return bytes
    }

    private static func versionedImage(_ value: String) -> PodImageReference? {
        guard value.utf8.count <= 512, let ref = PodImageReference(value), ref.fullName == value,
              ref.repository.utf8.count <= 255, ref.repository.range(
                of: #"\A(?:[a-z0-9][a-z0-9.-]*:[0-9]{1,5}/)?[a-z0-9]+(?:[._/-][a-z0-9]+)*\z"#,
                options: .regularExpression) != nil,
              ref.tag != nil || ref.digest != nil,
              ref.repository + (ref.tag.map { ":" + $0 } ?? "") + (ref.digest.map { "@" + $0 } ?? "") == value
        else { return nil }
        if let tag = ref.tag {
            guard tag.lowercased() != "latest", tag.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z"#,
                options: .regularExpression) != nil else { return nil }
        }
        if let digest = ref.digest, digest.range(of: #"\Asha256:[0-9a-f]{64}\z"#, options: .regularExpression) == nil {
            return nil
        }
        return ref
    }
}

/// Reads are selector-bounded and rechecked by owner UID. Names and labels alone are insufficient.
enum CrashReader {
    static func deployment(for row: DesktopResourceRow, connection: DesktopConnection) async throws -> MaintenanceTarget {
        guard let owner = try await DesktopResourceRelations.deploymentOwner(of: row, in: connection),
              owner.namespace == row.namespace, KubernetesResourceKind.validName(owner.name) else {
            throw ResourceMutationFailure.targetChanged
        }
        return .init(connection: connection, resource: owner)
    }

    struct Deployment: Sendable {
        let selector: String
        let revision: Int64
        let generation: Int
        let template: CrashTemplate
        let progress: DesktopWorkloadProgress
        let healthy: Bool

        init(_ object: [String: Any], container: String) throws {
            guard let meta = object["metadata"] as? [String: Any], meta["deletionTimestamp"] == nil,
                  let generation = meta["generation"] as? Int, let spec = object["spec"] as? [String: Any],
                  let pod = spec["template"] as? [String: Any],
                  let row = DesktopResourceRow(kind: .deployments, object: object),
                  let revision = row.workloadRevision, revision > 0, let progress = row.workloadProgress
            else { throw ResourceMutationFailure.targetChanged }
            self.generation = generation
            self.revision = Int64(revision)
            self.progress = progress
            selector = try WorkloadMaintenance.labelSelector(spec["selector"])
            template = try CrashTemplate(pod, container: container)
            healthy = row.workloadHealth?.status == .healthy && progress.currentGeneration == true
        }
    }

    static func read(_ target: MaintenanceTarget, container: String) async throws -> Deployment {
        guard target.resource.uid?.isEmpty == false, target.resource.kind == .deployments else {
            throw ResourceMutationFailure.targetChanged
        }
        return try Deployment(await WorkloadMaintenance.readObject(target), container: container)
    }

    static func pods(_ target: MaintenanceTarget, selector: String) async throws -> [DesktopResourceRow] {
        try await DesktopResourceReader.list(.pods, in: target.connection,
                                             namespace: .named(target.resource.namespace), selector: selector)
    }

    static func compare(_ target: MaintenanceTarget, pod: DesktopResourceRow, exit: CrashExit) async throws -> CrashComparison {
        let captured = Date()
        let deployment = try await read(target, container: exit.container)
        guard let uid = target.resource.uid else { throw ResourceMutationFailure.targetChanged }
        async let siblings = pods(target, selector: deployment.selector)
        let history = try await WorkloadMaintenance.revisionHistory(for: target, uid: uid, selector: deployment.selector)
        let rows = try await siblings
        func members(_ rev: WorkloadRevision) -> [DesktopResourceRow] {
            guard let uid = rev.uid, !uid.isEmpty else { return [] }
            let ref = DesktopResourceReference(kind: .replicasets, name: rev.title, namespace: pod.namespace, uid: uid)
            return rows.filter { $0.controllerOwner == ref && $0.podPhase != "Terminating" }
        }
        guard let current = history.first(where: { $0.id == deployment.revision }),
              try CrashTemplate.digest(CrashTemplate.template(current.template)) == deployment.template.digest,
              let original = rows.first(where: { $0.reference == pod.reference }),
              original.controllerOwner == pod.controllerOwner, CrashExit(original, container: exit.container) == exit
        else { throw ResourceMutationFailure.conflict }
        let previous = history.first { $0.id < current.id }
        let prior = previous.flatMap { try? CrashTemplate(CrashTemplate.template($0.template), container: exit.container) }
        let old = previous.map(members) ?? []
        let new = members(current)
        // An admission webhook can rewrite a Pod's image. A ready sibling
        // running a different image cannot establish that this tag worked.
        let previousImageVerified = prior.map { prior in
            !old.isEmpty && old.allSatisfy { row in
                row.pod?.containers.first(where: { $0.name == exit.container })?.image == prior.image
            }
        } ?? false
        return .init(target: target, pod: pod.reference, exit: exit, revision: current.id, current: deployment.template,
                     previousRevision: previous?.id, previous: prior,
                     previousReady: old.count { DesktopPodState($0) == .ready }, previousCount: old.count,
                     currentReady: new.count { DesktopPodState($0) == .ready }, currentCount: new.count,
                     onCurrent: new.contains { $0.reference == pod.reference }, capturedAt: captured,
                     replicaSetCreatedAt: current.createdAt,
                     observedImage: original.pod?.containers.first(where: { $0.name == exit.container })?.image,
                     observedMemoryLimit: original.containerResources[exit.container]?.limits.memory,
                     previousImageVerified: previousImageVerified)
    }

    static func comparisonLog(for pod: DesktopResourceReference, in connection: DesktopConnection,
                              container: String, strict: Bool, expected: CrashExit? = nil,
                              expectedExit: PreviousExit? = nil) async throws -> AILogEvidence {
        guard pod.kind == .pods, pod.uid?.isEmpty == false, !container.isEmpty else { throw ResourceMutationFailure.targetChanged }
        let row = try await DesktopResourceReader.row(pod, in: connection)
        func matches(_ row: DesktopResourceRow, exit: PreviousExit) -> Bool {
            guard PreviousExit(row, container: container) == exit else { return false }
            if let expectedExit { return expectedExit == exit && exit.matches(row, failure: expected) }
            return expected.map { exit.matches(row, failure: $0) } ?? true
        }
        guard let exit = PreviousExit(row, container: container), matches(row, exit: exit) else {
            throw ResourceMutationFailure.conflict
        }
        try Task.checkCancellation()
        let command = connection.command(["logs", pod.name, "-c", container, "--previous=true", "--tail=100", "--timestamps=true"],
                                         namespace: DesktopNamespace.named(pod.namespace).listArguments)
        let data = try await DesktopResourceReader.read(command, outputLimit: 512 * 1024)
        let confirmed = try await DesktopResourceReader.row(pod, in: connection)
        guard matches(confirmed, exit: exit) else {
            throw ResourceMutationFailure.conflict
        }
        try Task.checkCancellation()
        guard let log = logEvidence(data, container: container, strict: strict, exit: exit)
        else { throw EmptyPodLog.previous }
        return log
    }

    static func previousLog(_ scope: AIPodScope, exit: CrashExit, strict: Bool) async throws -> AILogEvidence {
        try await comparisonLog(for: scope.pod, in: scope.connection, container: exit.container, strict: strict, expected: exit)
    }

    enum EmptyPodLog: LocalizedError {
        case previous, current

        var errorDescription: String? {
            switch self {
            case .previous: studioText("上次日志不可用。")
            case .current: studioText("容器日志不可用")
            }
        }
    }

    static func currentLog(_ scope: AIPodScope, target: CurrentLogTarget, strict: Bool) async throws -> AILogEvidence {
        let pod = scope.pod
        guard target.pod == pod, scope.workspaceNamespace.contains(pod.namespace)
        else { throw ResourceMutationFailure.changedScope }
        let row = try await DesktopResourceReader.row(pod, in: scope.connection)
        guard target.matches(row) else { throw ResourceMutationFailure.conflict }
        let command = scope.connection.command(
            ["logs", pod.name, "-c", target.container, "--since=5m", "--tail=100", "--timestamps=true"],
            namespace: DesktopNamespace.named(pod.namespace).listArguments)
        let data = try await DesktopResourceReader.read(command, outputLimit: 512 * 1024)
        let confirmed = try await DesktopResourceReader.row(pod, in: scope.connection)
        guard target.matches(confirmed) else { throw ResourceMutationFailure.conflict }
        try Task.checkCancellation()
        guard let log = logEvidence(data, container: target.container, strict: strict, instance: target)
        else { throw EmptyPodLog.current }
        return log
    }

    private static func logEvidence(_ data: Data, container: String, strict: Bool, exit: PreviousExit? = nil,
                                    instance: CurrentLogTarget? = nil) -> AILogEvidence? {
        let source = AILogSource(output: String(decoding: data, as: UTF8.self), bufferID: UUID(), offset: 0,
                                 truncated: true, sessionID: UUID(), container: container, previous: exit != nil,
                                 exit: exit, currentInstance: instance)
        return AILogRequest(source: source, portion: .original, shown: "", matchingLines: nil, strict: strict).prepare()
    }
}

struct CrashSample: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        let pod: DesktopResourceReference
        let restarts: [String: Int]
        let ready: Bool
        var failure: CrashExit? = nil
    }
    let generation: Int?
    let revision: Int64?
    let desired: Int
    let members: [Member]
    let rolloutReady: Bool

    var readyCount: Int { members.count(where: \.ready) }
    var healthy: Bool {
        desired > 0 && members.count == desired && readyCount == desired && rolloutReady
            && Set(members.compactMap { $0.pod.uid }).count == desired
    }

    static func member(_ row: DesktopResourceRow, container: String) throws -> Member {
        guard row.reference.uid?.isEmpty == false, let pod = row.pod else { throw ResourceMutationFailure.targetChanged }
        let tracked = pod.containers.filter { $0.health?.participatesInReadiness == true }
        let ready = tracked.allSatisfy { $0.observedRestarts && $0.restarts >= 0 }
            && DesktopPodState(row) == .ready && pod.conditions.contains { $0.type == "Ready" && $0.status == "True" }
            && pod.containers.contains { $0.name == container && ($0.isRunning || $0.health?.exitCode == 0) }
        return Member(pod: row.reference, restarts: Dictionary(tracked.map { ($0.name, $0.restarts) },
                                                              uniquingKeysWith: max), ready: ready, failure: CrashExit(row, container: container) ?? CrashExit(row))
    }

    static func read(scope: AIPodScope, container: String, target: MaintenanceTarget?, expected: Data?) async throws -> Self {
        guard let target else {
            guard expected == nil else { throw ResourceMutationFailure.targetChanged }
            let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            return try .init(generation: nil, revision: nil, desired: 1, members: [member(row, container: container)], rolloutReady: true)
        }
        let state = try await CrashReader.read(target, container: container)
        guard expected == nil || expected == state.template.digest else { throw ResourceMutationFailure.conflict }
        let namespace = DesktopNamespace.named(target.resource.namespace)
        async let pods = CrashReader.pods(target, selector: state.selector)
        let replicas = try await DesktopResourceReader.list(.replicasets, in: target.connection,
                                                             namespace: namespace, selector: state.selector)
        let matching = DesktopResourceRelations.workloadChildren(of: target.resource, among: replicas).filter {
            $0.reference.uid?.isEmpty == false && $0.workloadRevision == Int(state.revision)
        }
        guard matching.count <= 1 else { throw ResourceMutationFailure.conflict }
        let rows = try await DesktopResourceRelations.deploymentPods(of: target.resource, replicas: matching, pods: pods)
        let members = try rows.filter { $0.podPhase != "Terminating" }.map { try member($0, container: container) }
            .sorted { $0.pod.name < $1.pod.name }
        let p = state.progress
        guard let desired = p.desired, desired > 0 else { throw ResourceMutationFailure.targetChanged }
        return .init(generation: state.generation, revision: state.revision, desired: desired, members: members,
                     rolloutReady: state.healthy && p.current == desired && p.available == desired &&
                        p.updated == desired && p.ready == desired)
    }
}

/// A new UID, rollout, restart or sampling gap invalidates all preceding stable time.
struct CrashObservation {
    private(set) var last: CrashSample?
    private var since: ContinuousClock.Instant?
    private var observed: ContinuousClock.Instant?
    private(set) var seconds = 0
    private(set) var didReset = false
    static let duration = 300

    mutating func record(_ sample: CrashSample, at time: ContinuousClock.Instant) -> Bool {
        didReset = last != sample || observed.map({ time - $0 > .seconds(35) }) != false || !sample.healthy
        if didReset {
            since = sample.healthy ? time : nil
        }
        observed = time
        last = sample
        seconds = since.map { Int((time - $0).components.seconds) } ?? 0
        return seconds >= Self.duration && sample.healthy
    }
}
