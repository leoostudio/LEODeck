import Foundation

struct DesktopPVCStorage: Equatable, Sendable {
    enum Resize: Equatable, Sendable {
        case pending, inProgress, fileSystemPending, failed

        var title: String {
            switch self {
            case .pending: studioText("等待扩容")
            case .inProgress: studioText("扩容中")
            case .fileSystemPending: studioText("等待文件系统扩容")
            case .failed: studioText("扩容失败")
            }
        }
    }

    let requested: Double?
    let allocated: Double?
    let storageClass: String?
    let volumeName: String?
    let volumeMode: String
    let accessModes: [String]
    let resize: Resize?
    let terminating: Bool
    let unhealthy: Bool

    init(spec: [String: Any], status: [String: Any], metadata: [String: Any]) {
        let resources = spec["resources"] as? [String: Any]
        requested = Self.bytes((resources?["requests"] as? [String: String])?["storage"])
        allocated = status["phase"] as? String == "Bound" ? Self.bytes((status["capacity"] as? [String: String])?["storage"]) : nil
        storageClass = spec["storageClassName"] as? String ?? (metadata["annotations"] as? [String: String])?["volume.beta.kubernetes.io/storage-class"]
        volumeName = (spec["volumeName"] as? String).flatMap { KubernetesResourceKind.validName($0) ? $0 : nil }
        volumeMode = spec["volumeMode"] as? String ?? "Filesystem"
        let reportedAccess = status["accessModes"] as? [String] ?? []
        accessModes = reportedAccess.isEmpty ? (spec["accessModes"] as? [String] ?? []) : reportedAccess
        terminating = metadata["deletionTimestamp"] is String
        unhealthy = (status["healthStatus"] as? [String: Any])?["abnormal"] as? Bool == true
        let conditions = (status["conditions"] as? [[String: String]] ?? []).compactMap {
            $0["status"] == "True" ? $0["type"] : nil
        }
        switch (status["allocatedResourceStatuses"] as? [String: String])?["storage"] {
        case "ControllerResizeFailed", "NodeResizeFailed": resize = .failed
        case "NodeResizePending": resize = .fileSystemPending
        case "ControllerResizeInProgress", "NodeResizeInProgress": resize = .inProgress
        default:
            if conditions.contains("FileSystemResizePending") { resize = .fileSystemPending }
            else if conditions.contains("Resizing") { resize = .inProgress }
            else if status["phase"] as? String == "Bound", let requested, let allocated, requested > allocated { resize = .pending }
            else { resize = nil }
        }
    }

    var accessTitle: String {
        let abbreviations = ["ReadWriteOnce": "RWO", "ReadOnlyMany": "ROX", "ReadWriteMany": "RWX", "ReadWriteOncePod": "RWOP"]
        return (accessModes.map { abbreviations[$0] ?? $0 } + [volumeMode]).joined(separator: " · ")
    }

    private static func bytes(_ quantity: String?) -> Double? {
        quantity.flatMap(DesktopCompute.quantity).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    static func format(_ bytes: Double?) -> String {
        guard let bytes else { return "—" }
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
        let index = units.indices.last { bytes >= pow(1024, Double($0)) } ?? 0
        let value = bytes / pow(1024, Double(index))
        return value.formatted(.number.precision(.fractionLength(0...2))) + " " + units[index]
    }
}

struct DesktopPodPVCVolume: Sendable {
    let claim: String
    let paths: [String]
    let ephemeral: Bool
    var volumeName: String? = nil

    static func read(from spec: [String: Any], podName: String) -> [Self] {
        let volumes = (spec["volumes"] as? [[String: Any]] ?? []).filter {
            $0["persistentVolumeClaim"] != nil || $0["ephemeral"] != nil
        }
        guard !volumes.isEmpty else { return [] }
        var pathsByVolume: [String: Set<String>] = [:]
        for key in ["containers", "initContainers", "ephemeralContainers"] {
            for container in spec[key] as? [[String: Any]] ?? [] {
                for (field, pathField) in [("volumeMounts", "mountPath"), ("volumeDevices", "devicePath")] {
                    for mount in container[field] as? [[String: Any]] ?? [] {
                        guard let name = mount["name"] as? String, let path = mount[pathField] as? String, !path.isEmpty else { continue }
                        pathsByVolume[name, default: []].insert(path)
                    }
                }
            }
        }
        return volumes.compactMap { volume in
            guard let name = volume["name"] as? String else { return nil }
            let ephemeral = volume["ephemeral"] is [String: Any]
            let claim = ephemeral ? podName + "-" + name : (volume["persistentVolumeClaim"] as? [String: Any])?["claimName"] as? String
            guard let claim, KubernetesResourceKind.validName(claim) else { return nil }
            return .init(claim: claim, paths: pathsByVolume[name, default: []].sorted(), ephemeral: ephemeral, volumeName: name)
        }
    }
}

struct DesktopPVCMetric: Equatable, Sendable {
    let used: UInt64
    let available: UInt64
    let capacity: UInt64
    let sampledAt: Date

    var fraction: Double { Double(used) / Double(capacity) }
    var percent: String { fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)) }
    var severity: StudioStatusSeverity { fraction >= 0.9 ? .failure : fraction >= 0.8 ? .attention : .healthy }

    func isCurrent(at now: Date) -> Bool { (-30...300).contains(now.timeIntervalSince(sampledAt)) }

    func preferred(over other: Self) -> Bool {
        sampledAt == other.sampledAt ? available < other.available : sampledAt > other.sampledAt
    }
}

enum DesktopPVCMetricIssue: Int, Hashable, Sendable {
    case notBound, podAccessDenied, podReadFailed, noPodReference, noScheduledPod
    case nodeAccessDenied, nodeAuthenticationFailed, nodeReadFailed, invalidSummary
    case incompleteSample, staleSample, noVolumeSample

    var title: String {
        switch self {
        case .notBound: studioText("PVC 尚未绑定到可用的 PV。")
        case .podAccessDenied: studioText("没有权限读取此命名空间的 Pod，无法定位卷所在节点。")
        case .podReadFailed: studioText("无法读取引用此卷的 Pod。")
        case .noPodReference: studioText("当前没有 Pod 引用此 PVC。")
        case .noScheduledPod: studioText("没有可供采样的已调度 Pod。")
        case .nodeAccessDenied: studioText("Kubernetes 拒绝访问该节点的 Kubelet 指标（nodes/proxy）。")
        case .nodeAuthenticationFailed: studioText("读取 Kubelet 指标时身份验证失败。")
        case .nodeReadFailed: studioText("读取节点的 Kubelet 指标失败。")
        case .invalidSummary: studioText("Kubelet 返回了无法解析的指标响应。")
        case .incompleteSample: studioText("卷采样缺少有效的时间、总容量、已用量或剩余空间。")
        case .staleSample: studioText("卷采样已过期、时钟不一致，或早于当前 PVC 或 Pod 的创建时间。")
        case .noVolumeSample: studioText("Kubelet 未返回此 PVC 的卷用量采样。")
        }
    }
}

struct DesktopPVCInventory: Sendable {
    struct Consumer: Sendable {
        let pod: DesktopResourceReference
        let paths: [String]
    }

    struct Claim: Sendable {
        let volumeName: String?
        var consumers: [Consumer] = []
        var reading = Reading()
    }

    struct Reading: Sendable {
        var metric: DesktopPVCMetric?
        var issues: Set<DesktopPVCMetricIssue> = []

        mutating func merge(_ other: Self) {
            if let candidate = other.metric, metric.map({ candidate.preferred(over: $0) }) ?? true { metric = candidate }
            issues.formUnion(other.issues)
        }
    }

    private(set) var claims: [DesktopResourceReference: Claim]

    private struct Target: Sendable {
        let claim: DesktopResourceReference
        let createdAt: Date?
    }

    private struct PodKey: Hashable, Decodable, Sendable {
        let namespace: String
        let name: String
        let uid: String
    }

    private struct SampleResponse: Decodable {
        struct Pod: Decodable {
            let podRef: PodKey
            let volume: [Volume]?
        }

        struct Volume: Decodable {
            struct Reference: Decodable { let namespace: String; let name: String }
            let pvcRef: Reference?
            let time: String?
            let usedBytes: UInt64?
            let availableBytes: UInt64?
            let capacityBytes: UInt64?
        }

        let pods: [Pod]?
    }

    static func read(claims: [DesktopResourceRow], pods: [DesktopResourceRow], in connection: DesktopConnection) async -> Self {
        let entries = claims.map { ($0.reference, Claim(volumeName: $0.pvc?.volumeName)) }
        var inventory = Self(claims: Dictionary(entries, uniquingKeysWith: { first, _ in first }))
        let claimsByName = Dictionary(claims.map { ($0.namespace + "/" + $0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var targetsByNode: [String: [PodKey: [String: Target]]] = [:]
        for pod in pods {
            let volumes = Dictionary(grouping: pod.pvcVolumes, by: \.claim)
            for (name, volumes) in volumes {
                guard let claim = claimsByName[pod.namespace + "/" + name] else { continue }
                let references = volumes.filter { !$0.ephemeral || (pod.reference.uid != nil && claim.controllerOwner == pod.reference) }
                guard !references.isEmpty else { continue }
                let paths = Set(references.flatMap(\.paths)).sorted()
                inventory.claims[claim.reference]?.consumers.append(.init(pod: pod.reference, paths: paths))
                guard claim.status == "Bound", pod.podPhase != "Succeeded", pod.podPhase != "Failed",
                      let node = pod.node, KubernetesResourceKind.validName(node),
                      let uid = pod.reference.uid, !uid.isEmpty else { continue }
                let key = PodKey(namespace: pod.namespace, name: pod.reference.name, uid: uid)
                let createdAt = [pod.created, claim.created].compactMap(DesktopCronJobTiming.timestamp).max()
                targetsByNode[node, default: [:]][key, default: [:]][name] = .init(claim: claim.reference, createdAt: createdAt)
            }
        }

        let nodes = targetsByNode.keys.sorted()
        // A shared PVC can appear on many nodes. Keep a single complete sample for each claim.
        for start in stride(from: 0, to: nodes.count, by: 4) {
            if Task.isCancelled { break }
            await withTaskGroup(of: [DesktopResourceReference: Reading].self) { group in
                for node in nodes[start..<min(start + 4, nodes.count)] {
                    guard let targets = targetsByNode[node] else { continue }
                    group.addTask { await readNode(node, targets: targets, in: connection) }
                }
                for await result in group {
                    for (claim, reading) in result { inventory.claims[claim]?.reading.merge(reading) }
                }
            }
        }
        return inventory
    }

    private static func readNode(_ node: String, targets: [PodKey: [String: Target]], in connection: DesktopConnection)
        async -> [DesktopResourceReference: Reading] {
        let claims = Set(targets.values.flatMap { $0.values.map(\.claim) })
        func failed(_ issue: DesktopPVCMetricIssue) -> [DesktopResourceReference: Reading] {
            Dictionary(uniqueKeysWithValues: claims.map { ($0, Reading(issues: [issue])) })
        }
        let command = connection.command(["get", "--raw", "/api/v1/nodes/\(node)/proxy/stats/summary"], requestTimeout: "8s",
            historyScope: .cluster, historyResource: "nodes/proxy", historyCategory: .diagnostics)
        let data: Data
        do {
            data = try await DesktopResourceReader.read(command, timeout: 10, outputLimit: 16 * 1024 * 1024)
        } catch is CancellationError {
            return [:]
        } catch {
            switch (error as? DesktopReadError)?.accessDenial {
            case .forbidden: return failed(.nodeAccessDenied)
            case .unauthorized: return failed(.nodeAuthenticationFailed)
            case nil: return failed(.nodeReadFailed)
            }
        }
        guard let result = try? JSONDecoder().decode(SampleResponse.self, from: data) else { return failed(.invalidSummary) }
        let now = Date.now
        var samples: [DesktopResourceReference: Reading] = [:]
        for pod in result.pods ?? [] {
            guard let podClaims = targets[pod.podRef] else { continue }
            for volume in pod.volume ?? [] {
                guard let pvc = volume.pvcRef, pvc.namespace == pod.podRef.namespace, let target = podClaims[pvc.name] else { continue }
                guard let time = DesktopCronJobTiming.timestamp(volume.time),
                      let used = volume.usedBytes, let available = volume.availableBytes, let capacity = volume.capacityBytes,
                      capacity > 0, used <= capacity, available <= capacity else {
                    samples[target.claim, default: .init()].issues.insert(.incompleteSample)
                    continue
                }
                let sample = DesktopPVCMetric(used: used, available: available, capacity: capacity, sampledAt: time)
                guard sample.isCurrent(at: now), target.createdAt.map({ time >= $0 }) ?? true else {
                    samples[target.claim, default: .init()].issues.insert(.staleSample)
                    continue
                }
                samples[target.claim, default: .init()].merge(.init(metric: sample))
            }
        }
        for claim in claims where samples[claim] == nil { samples[claim] = .init(issues: [.noVolumeSample]) }
        return samples
    }

    static func reclaimPolicy(for claim: DesktopResourceRow, in connection: DesktopConnection) async -> String? {
        guard let name = claim.pvc?.volumeName, claim.status == "Bound", let uid = claim.reference.uid else { return nil }
        let command = connection.command(["get", "persistentvolume/" + name, "-o", "json"])
        guard let data = try? await DesktopResourceReader.read(command),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let metadata = object["metadata"] as? [String: Any], metadata["name"] as? String == name,
              let spec = object["spec"] as? [String: Any], let reference = spec["claimRef"] as? [String: String],
              reference["uid"] == uid, reference["namespace"] == claim.namespace, reference["name"] == claim.reference.name else { return nil }
        return spec["persistentVolumeReclaimPolicy"] as? String
    }
}

enum DesktopPVCFilter: Equatable, Sendable {
    case attention, missingMetrics

    var title: String {
        self == .attention ? studioText("需要关注") : studioText("已绑定 · 无用量")
    }
}

enum DesktopPVCSort: String, CaseIterable, Identifiable, Sendable {
    case attention, usage, available, allocated

    var id: Self { self }

    var title: String {
        switch self {
        case .attention: studioText("关注优先")
        case .usage: studioText("使用率降序")
        case .available: studioText("剩余空间升序")
        case .allocated: studioText("分配容量降序")
        }
    }
}

struct DesktopPVCEntry: Identifiable {
    let row: DesktopResourceRow
    let inventory: DesktopPVCInventory.Claim?
    let now: Date
    let podIssue: DesktopPVCMetricIssue?

    var id: String { row.id }
    var metric: DesktopPVCMetric? {
        guard row.status == "Bound", let inventory, inventory.volumeName == row.pvc?.volumeName,
              let metric = inventory.reading.metric, metric.isCurrent(at: now) else { return nil }
        return metric
    }
    var metricIssues: [DesktopPVCMetricIssue] {
        if row.status != "Bound" { return [.notBound] }
        if metric != nil { return [] }
        if let podIssue { return [podIssue] }
        guard let inventory, inventory.volumeName == row.pvc?.volumeName else { return [] }
        if inventory.reading.metric != nil { return [.staleSample] }
        let issues = inventory.reading.issues.sorted { $0.rawValue < $1.rawValue }
        if !issues.isEmpty { return issues }
        return inventory.consumers.isEmpty ? [.noPodReference] : [.noScheduledPod]
    }
    var bindingDetail: String? {
        if row.pvc?.terminating == true { return studioText("终止中") }
        if row.status == "Lost" { return studioText("绑定丢失") }
        if row.status == "Pending" { return studioText("等待绑定") }
        if row.pvc?.unhealthy == true { return studioText("卷异常") }
        return row.pvc?.resize?.title
    }
    var needsAttention: Bool { attentionRank <= 2 }

    private var attentionRank: Int {
        if row.status == "Lost" || row.pvc?.unhealthy == true || row.pvc?.resize == .failed { return 0 }
        if metric?.severity == .failure { return 1 }
        if metric?.severity == .attention || row.pvc?.resize != nil { return 2 }
        if row.status == "Pending" || row.pvc?.terminating == true { return 3 }
        return 4
    }

    static func ordered(_ lhs: Self, _ rhs: Self, by sort: DesktopPVCSort) -> Bool {
        func usage(_ entry: Self) -> Double { entry.metric?.fraction ?? -1 }
        switch sort {
        case .attention: break
        case .usage:
            if usage(lhs) != usage(rhs) { return usage(lhs) > usage(rhs) }
        case .available:
            switch (lhs.metric?.available, rhs.metric?.available) {
            case (let left?, let right?) where left != right: return left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        case .allocated:
            let left = lhs.row.pvc?.allocated ?? -1
            let right = rhs.row.pvc?.allocated ?? -1
            if left != right { return left > right }
        }
        if lhs.attentionRank != rhs.attentionRank { return lhs.attentionRank < rhs.attentionRank }
        if usage(lhs) != usage(rhs) { return usage(lhs) > usage(rhs) }
        if lhs.row.name != rhs.row.name { return lhs.row.name.localizedStandardCompare(rhs.row.name) == .orderedAscending }
        return lhs.row.namespace < rhs.row.namespace
    }
}

struct DesktopPVCOverview {
    let allocated: Double?
    let bound: Int
    let covered: Int
    let needsAttention: Int
    let latestSample: Date?
    private let firstSample: DesktopPVCMetric?
    private let measuredAt: Date

    func isCurrent(at now: Date) -> Bool {
        now >= measuredAt && firstSample?.isCurrent(at: now) != false
    }

    init(_ entries: [DesktopPVCEntry]) {
        let bound = entries.filter { $0.row.status == "Bound" }
        let capacities = bound.compactMap { $0.row.pvc?.allocated }
        let measured = bound.compactMap(\.metric)
        allocated = capacities.isEmpty ? nil : capacities.reduce(0, +)
        self.bound = bound.count
        covered = measured.count
        needsAttention = entries.filter(\.needsAttention).count
        latestSample = measured.map(\.sampledAt).max()
        firstSample = measured.min { $0.sampledAt < $1.sampledAt }
        measuredAt = entries.first?.now ?? .now
    }
}
