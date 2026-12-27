import Foundation

extension DesktopResourceKind {
    var hasClusterWorkbench: Bool { group == .cluster }

    static let resourceQuota: Self = .discovered(.init(name: "resourcequotas", kind: "ResourceQuota",
                                                       group: "", version: "v1", namespaced: true))
}

struct DesktopClusterSupplement: Sendable {
    let request: DesktopListRequest
    let namespaceScope: DesktopNamespace
    var metrics: [String: DesktopNodeMetric] = [:]
    var podsByNode: [String: [DesktopResourceRow]]?
    var quotasByNamespace: [String: [DesktopResourceQuota]]?
    var metricsIssue: String?
    var inventoryIssue: String?
    var metricsAccess: DesktopInventoryAccess.Stamp?
    var inventoryAccess: DesktopInventoryAccess.Stamp?
}

struct DesktopResourceQuota: Identifiable, Decodable, Sendable {
    struct Metadata: Decodable, Sendable {
        let name: String
        let namespace: String
        let uid: String
    }
    struct Limits: Decodable, Sendable {
        let hard: [String: String]?
        let used: [String: String]?
    }
    struct Spec: Decodable, Sendable {
        let hard: [String: String]?
        let scopes: [String]?
        let scopeSelector: ScopeSelector?
    }
    struct ScopeSelector: Decodable, Sendable {
        let matchExpressions: [Expression]?
        struct Expression: Decodable, Sendable {
            let scopeName: String
            let `operator`: String
            let values: [String]?
        }
    }

    let metadata: Metadata
    let spec: Spec
    let status: Limits?

    var id: String { metadata.uid }
    var hardLimits: [String: String] { spec.hard ?? [:] }
    var reference: DesktopResourceReference {
        .init(kind: .resourceQuota, name: metadata.name, namespace: metadata.namespace, uid: id)
    }

    var scopeDescription: String {
        ((spec.scopes ?? []) + (spec.scopeSelector?.matchExpressions ?? []).map { expression in
            ([expression.scopeName, expression.operator] + (expression.values ?? [])).joined(separator: " ")
        }).joined(separator: " · ")
    }

    func podHeadroom(adding extra: Int) -> (used: Int, limit: Int, left: Int, deficit: Int)? {
        guard extra >= 0, let limit = hardLimits["pods"].flatMap(Int.init), limit >= 0,
              let used = status?.used?["pods"].flatMap(Int.init), used >= 0, used <= Int.max - extra else { return nil }
        return (used, limit, max(0, limit - used), max(0, used + extra - limit))
    }

    func utilization(_ key: String) -> Double? {
        guard let used = status?.used?[key].flatMap(DesktopCompute.quantity),
              let hard = hardLimits[key].flatMap(DesktopCompute.quantity), used.isFinite, hard.isFinite,
              used >= 0, hard >= 0 else { return nil }
        if hard == 0 { return used == 0 ? 0 : 1 }
        let ratio = used / hard
        return ratio.isFinite ? ratio : nil
    }

    static func list(in connection: DesktopConnection, namespace: DesktopNamespace) async throws -> [Self] {
        if let names = namespace.configuredNames {
            var result: [Self] = []
            for name in names {
                try Task.checkCancellation()
                result += try await DesktopReadError.scoped(to: name) {
                    try await list(in: connection, namespace: .named(name))
                }
            }
            return result
        }
        struct List: Decodable { let items: [DesktopResourceQuota] }
        let command = connection.command(["get", "resourcequotas", "-o", "json"], namespace: namespace.listArguments,
                                         requestTimeout: "15s")
        let data = try await DesktopResourceReader.read(command, timeout: 20)
        let rows = try JSONDecoder().decode(List.self, from: data).items
        guard rows.allSatisfy({
            namespace.contains($0.metadata.namespace) && KubernetesResourceKind.validNamespace($0.metadata.namespace)
                && KubernetesResourceKind.validName($0.metadata.name) && !$0.id.isEmpty
        }) else { throw ResourceMutationFailure.targetChanged }
        return rows.sorted { $0.metadata.name.localizedStandardCompare($1.metadata.name) == .orderedAscending }
    }
}

struct DesktopHPADetails: Sendable {
    struct Metric: Identifiable, Sendable {
        let id: Int
        let name: String
        let type: String
        let field: String?
        let goal: String?
        let current: String?

        var suffix: String { field == "averageUtilization" ? "%" : "" }
        var goalDisplay: String { goal.map { $0 + suffix } ?? "—" }
        var currentDisplay: String { current.map { $0 + suffix } ?? "—" }
    }

    struct Condition: Sendable {
        let type: String
        let status: String
        let reason: String
        let message: String
    }

    let targetKind: String
    let targetName: String
    let targetAPIVersion: String
    let minimum: Int?
    let maximum: Int?
    let current: Int?
    let desired: Int?
    let lastScale: Date?
    let stabilization: Int?
    let metrics: [Metric]
    let conditions: [Condition]

    var metricsUnavailable: Bool {
        conditions.contains { $0.type == "ScalingActive" && $0.status != "True" }
            || (!metrics.isEmpty && metrics.allSatisfy { $0.current == nil })
    }
    var limited: Bool { conditions.contains { $0.type == "ScalingLimited" && $0.status == "True" } }
    var targetDisplay: String { [targetKind, targetName].filter { !$0.isEmpty }.joined(separator: "/") }

    func target(in namespace: String) -> DesktopResourceReference? {
        guard let kind = DesktopResourceKind(spelling: targetKind), !kind.clusterScoped,
              KubernetesResourceKind.validName(targetName), KubernetesResourceKind.validNamespace(namespace),
              kind.apiGroup == targetAPIVersion.split(separator: "/").dropLast().joined(separator: "/"),
              !targetAPIVersion.isEmpty else { return nil }
        return .init(kind: kind, name: targetName, namespace: namespace, uid: nil)
    }

    init(spec: [String: Any], status: [String: Any]) {
        func dictionary(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
        let target = dictionary(spec["scaleTargetRef"])
        targetKind = target["kind"] as? String ?? ""
        targetName = target["name"] as? String ?? ""
        targetAPIVersion = target["apiVersion"] as? String ?? ""
        minimum = spec["minReplicas"] as? Int
        maximum = spec["maxReplicas"] as? Int
        current = status["currentReplicas"] as? Int
        desired = status["desiredReplicas"] as? Int
        lastScale = DesktopCronJobTiming.timestamp(status["lastScaleTime"] as? String)
        stabilization = dictionary(dictionary(spec["behavior"])["scaleDown"])["stabilizationWindowSeconds"] as? Int
        conditions = (status["conditions"] as? [[String: Any]] ?? []).compactMap { condition in
            guard let name = condition["type"] as? String, let value = condition["status"] as? String else { return nil }
            return .init(type: name, status: value, reason: condition["reason"] as? String ?? "",
                         message: condition["message"] as? String ?? "")
        }
        let currentMetrics = status["currentMetrics"] as? [[String: Any]] ?? []
        func sourceKey(_ type: String) -> String { type.prefix(1).lowercased() + type.dropFirst() }
        func identity(_ source: [String: Any]) -> Data? {
            let fields = source.filter { $0.key != "target" && $0.key != "current" }
            return try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        }
        func display(_ value: Any?) -> String? {
            (value as? String) ?? (value as? Int).map(String.init)
        }
        if let entries = spec["metrics"] as? [[String: Any]], !entries.isEmpty {
            metrics = entries.enumerated().map { index, entry in
                let type = entry["type"] as? String ?? ""
                let key = sourceKey(type)
                let source = dictionary(entry[key])
                let target = dictionary(source["target"])
                let field = ["averageUtilization", "averageValue", "value"].first { target[$0] != nil }
                let match = currentMetrics.first {
                    $0["type"] as? String == type && identity(dictionary($0[key])) == identity(source)
                }
                let latest = dictionary(dictionary(match?[key])["current"])
                let name = (source["name"] as? String) ?? (dictionary(source["metric"])["name"] as? String) ?? type
                return .init(id: index, name: name, type: type, field: field, goal: field.flatMap { display(target[$0]) },
                             current: field.flatMap { display(latest[$0]) })
            }
        } else if let cpu = spec["targetCPUUtilizationPercentage"] as? Int {
            metrics = [.init(id: 0, name: "cpu", type: "Resource", field: "averageUtilization",
                             goal: String(cpu), current: display(status["currentCPUUtilizationPercentage"]))]
        } else {
            metrics = []
        }
    }
}
