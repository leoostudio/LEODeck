import Foundation

enum ClusterResourceEditMode: Sendable {
    case labels, quota, autoscaler

    var title: String {
        switch self {
        case .labels: studioText("编辑标签")
        case .quota: studioText("编辑配额")
        case .autoscaler: studioText("编辑伸缩策略")
        }
    }

    func allows(_ resource: DesktopResourceReference) -> Bool {
        switch self {
        case .labels: resource.kind == .nodes || (resource.kind == .namespaces && !resource.name.hasPrefix("kube-"))
        case .quota: resource.kind == .resourceQuota && !resource.namespace.hasPrefix("kube-")
        case .autoscaler: resource.kind == .horizontalpodautoscalers
        }
    }
}

struct ClusterEditDifference: Identifiable, Equatable, Sendable {
    let id: String
    let before: String?
    let after: String?
    var label: String? = nil
    var unit = ""
}

struct ClusterResourceDraft: Equatable, Sendable {
    struct Field: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        var value: String
        var unit = ""
    }

    let mode: ClusterResourceEditMode
    let reservedLabels: [String: String]
    var labelText: String
    var fields: [Field]

    init(mode: ClusterResourceEditMode, object: [String: Any]) throws {
        self.mode = mode
        let metadata = Self.fields(object["metadata"])
        let labels = metadata["labels"] as? [String: String] ?? [:]
        reservedLabels = mode == .labels ? labels.filter { Self.reserved($0.key) } : [:]
        labelText = mode == .labels ? labels.keys.sorted().filter { !Self.reserved($0) }
            .map { $0 + "=" + (labels[$0] ?? "") }.joined(separator: "\n") : ""
        let spec = Self.fields(object["spec"])
        switch mode {
        case .labels:
            fields = []
        case .quota:
            guard let hard = spec["hard"] as? [String: String], !hard.isEmpty else {
                throw ResourceMutationFailure.protectedFields
            }
            fields = hard.keys.sorted().map { .init(id: $0, label: $0, value: hard[$0] ?? "") }
        case .autoscaler:
            guard object["apiVersion"] as? String == "autoscaling/v2", let max = spec["maxReplicas"] as? Int else {
                throw DesktopReadError(studioText("结构化编辑需要 autoscaling/v2。"))
            }
            let hpa = DesktopHPADetails(spec: spec, status: [:])
            fields = [
                .init(id: "minReplicas", label: studioText("最少副本"), value: hpa.minimum.map(String.init) ?? ""),
                .init(id: "maxReplicas", label: studioText("最多副本"), value: String(max)),
                .init(id: "stabilizationWindowSeconds", label: studioText("缩容稳定窗口（秒）"),
                      value: hpa.stabilization.map(String.init) ?? "")
            ]
            for metric in hpa.metrics {
                guard let goal = metric.goal, metric.field != nil else { continue }
                let name = metric.name == "cpu" ? "CPU" : metric.name
                let target = metric.field == "averageUtilization" ? studioText("目标利用率")
                    : metric.field == "averageValue" ? studioText("目标平均值") : studioText("目标值")
                fields.append(.init(id: "metric.\(metric.id)", label: name + " · " + target, value: goal, unit: metric.suffix))
            }
        }
    }

    func edited(_ object: [String: Any]) throws -> (value: [String: Any], differences: [ClusterEditDifference]) {
        let original = try Self(mode: mode, object: object)
        guard fields.map(\.id) == original.fields.map(\.id) else { throw ResourceMutationFailure.protectedFields }
        var edited = object
        if mode == .labels {
            var metadata = Self.fields(object["metadata"])
            let before = metadata["labels"] as? [String: String] ?? [:]
            let after = try Self.parseLabels(labelText).merging(original.reservedLabels) { _, system in system }
            metadata["labels"] = after
            edited["metadata"] = metadata
            let differences = Set(before.keys).union(after.keys).sorted().compactMap { key -> ClusterEditDifference? in
                guard before[key] != after[key] else { return nil }
                return .init(id: key, before: before[key], after: after[key])
            }
            return (edited, differences)
        }
        let changes = zip(original.fields, fields).filter { $0.0.value != $0.1.value.trimmed }
        var spec = Self.fields(object["spec"])
        switch mode {
        case .labels: break
        case .quota:
            var limits = spec["hard"] as? [String: String] ?? [:]
            for (_, field) in changes { limits[field.id] = try Self.quantity(field.value) }
            spec["hard"] = limits
        case .autoscaler:
            try updateAutoscaler(&spec, changes: changes.map { $0.1 })
        }
        edited["spec"] = spec
        return (edited, changes.map { before, after in
            .init(id: before.id,
                  before: before.value.isEmpty ? nil : before.value,
                  after: after.value.trimmed.isEmpty ? nil : after.value.trimmed, label: before.label, unit: before.unit)
        })
    }

    private func updateAutoscaler(_ spec: inout [String: Any], changes: [Field]) throws {
        for field in changes {
            let value = field.value.trimmed
            switch field.id {
            case "minReplicas":
                spec[field.id] = try value.isEmpty ? nil : Self.integer(value, range: 0...Int(Int32.max))
            case "maxReplicas":
                spec[field.id] = try Self.integer(value, range: 1...Int(Int32.max))
            case "stabilizationWindowSeconds":
                var behavior = Self.fields(spec["behavior"])
                var scaleDown = Self.fields(behavior["scaleDown"])
                scaleDown[field.id] = try value.isEmpty ? nil : Self.integer(value, range: 0...3600)
                behavior["scaleDown"] = scaleDown.isEmpty ? nil : scaleDown
                spec["behavior"] = behavior.isEmpty ? nil : behavior
            default:
                guard let index = Int(field.id.dropFirst(7)), var metrics = spec["metrics"] as? [[String: Any]],
                      metrics.indices.contains(index), let type = metrics[index]["type"] as? String else {
                    throw ResourceMutationFailure.protectedFields
                }
                let key = type.prefix(1).lowercased() + type.dropFirst()
                var source = Self.fields(metrics[index][key])
                var target = Self.fields(source["target"])
                if target["averageUtilization"] != nil {
                    target["averageUtilization"] = try Self.integer(value, range: 1...Int(Int32.max))
                } else if let metricField = ["averageValue", "value"].first(where: { target[$0] != nil }) {
                    target[metricField] = try Self.quantity(value, positive: true)
                } else {
                    throw ResourceMutationFailure.protectedFields
                }
                source["target"] = target
                metrics[index][key] = source
                spec["metrics"] = metrics
            }
        }
        guard let maximum = spec["maxReplicas"] as? Int, (spec["minReplicas"] as? Int ?? 1) <= maximum else {
            throw DesktopReadError(studioText("最少副本不能超过最多副本。"))
        }
    }

    static func parseLabels(_ text: String) throws -> [String: String] {
        var labels: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) where !line.trimmed.isEmpty {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).trimmed }
            guard parts.count == 2 else { throw invalidLabels }
            let key = parts[0]
            let value = parts[1]
            let split = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard split.count <= 2, let name = split.last, validLabelValue(name), !name.isEmpty,
                  split.count == 1 || (split[0].count <= 253
                    && split[0].split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                        KubernetesResourceKind.validNamespace(String($0))
                    }),
                  validLabelValue(value), !reserved(key), labels[key] == nil else { throw invalidLabels }
            labels[key] = value
        }
        return labels
    }

    static func validLabelValue(_ value: String) -> Bool {
        value.isEmpty || (value.count <= 63 && value.range(of: #"\A[A-Za-z0-9](?:[-_.A-Za-z0-9]*[A-Za-z0-9])?\z"#,
                                                             options: .regularExpression) != nil)
    }

    private static var invalidLabels: DesktopReadError {
        .init(studioText("每行填写一个有效且唯一的 key=value。系统保留标签不可编辑。"))
    }

    private static func reserved(_ key: String) -> Bool {
        guard let slash = key.firstIndex(of: "/") else { return false }
        let domain = key[..<slash]
        return domain == "kubernetes.io" || domain == "k8s.io"
            || domain.hasSuffix(".kubernetes.io") || domain.hasSuffix(".k8s.io")
    }

    private static func fields(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    private static func integer(_ value: String, range: ClosedRange<Int>) throws -> Int {
        guard let parsed = Int(value), range.contains(parsed) else {
            throw DesktopReadError(studioText("请输入范围内的整数") + " · " + "\(range.lowerBound)…\(range.upperBound)")
        }
        return parsed
    }

    private static func quantity(_ value: String, positive: Bool = false) throws -> String {
        let value = value.trimmed
        guard value.range(of: #"\A\+?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+|[numkMGTPE]|[KMGTPE]i)?\z"#,
                          options: .regularExpression) != nil,
              let amount = DesktopCompute.quantity(value), amount.isFinite, positive ? amount > 0 : amount >= 0 else {
            throw DesktopReadError(studioText("请输入有效的 Kubernetes 数量") + " · " + value)
        }
        return value
    }
}

struct ClusterNamespaceCreation: Equatable, Sendable {
    let name: String
    let team: String

    init(name: String, team: String) throws {
        let name = name.trimmed
        let team = team.trimmed
        guard KubernetesResourceKind.validNamespace(name), !name.hasPrefix("kube-") else {
            throw DesktopReadError(studioText("请输入有效的命名空间名称，且不能使用 kube- 前缀。"))
        }
        guard ClusterResourceDraft.validLabelValue(team) else {
            throw DesktopReadError(studioText("请输入有效的团队标签值。"))
        }
        self.name = name
        self.team = team
    }

    func target(in connection: DesktopConnection) -> MaintenanceTarget {
        .init(connection: connection, resource: .init(kind: .namespaces, name: name, namespace: "", uid: nil))
    }

    @MainActor
    func submit(in connection: DesktopConnection, dryRun: Bool, validate: () throws -> Void) async throws -> DesktopResourceRow {
        try validate()
        let target = target(in: connection)
        try await WorkloadMaintenance.requireAccess("create", resource: "namespaces", target: target)
        try validate()
        var metadata: [String: Any] = ["name": name]
        if !team.isEmpty { metadata["labels"] = ["team": team] }
        let manifest = try JSONSerialization.data(withJSONObject: ["apiVersion": "v1", "kind": "Namespace", "metadata": metadata])
        let arguments = ["create", "-f", "-", "-o", "json"] + (dryRun ? ["--dry-run=server"] : [])
        let data = try await WorkloadMaintenance.runWrite(target.command(arguments), input: manifest, dryRun: dryRun)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "Namespace", object["apiVersion"] as? String == "v1",
              let row = DesktopResourceRow(kind: .namespaces, object: object),
              row.reference.name == name, row.namespace.isEmpty, dryRun || row.reference.uid?.isEmpty == false else {
            if dryRun { throw DesktopReadError(studioText("无法核对服务端预览。")) }
            throw WorkloadMaintenance.WriteUnverified(message: studioText("创建请求已提交，暂未能核实新命名空间。"))
        }
        return row
    }
}
