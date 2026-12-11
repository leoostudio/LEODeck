import Foundation

struct DesktopCompute: Decodable, Sendable {
    var cpu: String?
    var memory: String?
    var other: [String: String] = [:]

    init(cpu: String? = nil, memory: String? = nil) {
        self.cpu = cpu
        self.memory = memory
    }

    init(resources: [String: String]) {
        self.init(cpu: resources["cpu"], memory: resources["memory"])
        other = resources.filter { $0.key != "cpu" && $0.key != "memory" }
    }

    private enum CodingKeys: String, CodingKey { case cpu, memory }

    var title: String {
        let compute = [cpu.map { "CPU " + $0 }, memory.map { studioText("内存") + " " + $0 }].compactMap { $0 }
        return (compute + other.sorted(by: { $0.key < $1.key }).map { $0.key + " " + $0.value }).joined(separator: " · ")
    }

    func percentages(of budget: Self) -> String {
        let ratios = [(cpu, budget.cpu, "CPU"), (memory, budget.memory, studioText("内存"))]
        return ratios.compactMap { value, limit, name -> String? in
            guard let value, let limit, let usage = Self.quantity(value), let total = Self.quantity(limit),
                  total > 0, (usage / total).isFinite else { return nil }
            return name + " " + (usage / total).formatted(.percent.precision(.fractionLength(0)))
        }.joined(separator: " · ")
    }

    static func quantity(_ value: String) -> Double? {
        let units: [(String, Double)] = [("Ki", 1024), ("Mi", 1048576), ("Gi", 1073741824),
            ("Ti", 1099511627776), ("Pi", 1125899906842624), ("Ei", 1152921504606846976),
            ("n", 1e-9), ("u", 1e-6), ("m", 1e-3), ("k", 1e3), ("K", 1e3), ("M", 1e6),
            ("G", 1e9), ("T", 1e12), ("P", 1e15), ("E", 1e18)]
        if let (suffix, multiplier) = units.first(where: { value.hasSuffix($0.0) }) {
            return Double(value.dropLast(suffix.count)).map { $0 * multiplier }
        }
        return Double(value)
    }
}

struct DesktopPodMetric: Decodable, Sendable {
    struct Metadata: Decodable, Sendable { let name: String; let namespace: String }
    struct Container: Decodable, Sendable { let name: String; let usage: DesktopCompute }

    let metadata: Metadata
    let timestamp: String?
    let containers: [Container]

    var key: String { metadata.namespace + "/" + metadata.name }

    struct UsageSummary: Equatable {
        var cpu: Double = 0
        var memory: Double = 0
        var samples = 0
    }

    static func summarize(_ metrics: [String: Self], for pods: [DesktopResourceRow], now: Date) -> UsageSummary {
        pods.reduce(into: UsageSummary()) { summary, pod in
            guard let metric = metrics[pod.namespace + "/" + pod.reference.name],
                  let timestamp = DesktopCronJobTiming.timestamp(metric.timestamp),
                  (-10...120).contains(now.timeIntervalSince(timestamp)),
                  metric.applies(to: pod), !metric.containers.isEmpty else { return }
            var usage = UsageSummary()
            for container in metric.containers {
                guard let cpu = container.usage.cpu.flatMap(DesktopCompute.quantity), cpu.isFinite, cpu >= 0,
                      let memory = container.usage.memory.flatMap(DesktopCompute.quantity), memory.isFinite, memory >= 0 else { return }
                usage.cpu += cpu
                usage.memory += memory
            }
            guard (summary.cpu + usage.cpu).isFinite, (summary.memory + usage.memory).isFinite else { return }
            summary.cpu += usage.cpu
            summary.memory += usage.memory
            summary.samples += 1
        }
    }

    var total: DesktopCompute {
        let cpu = containers.compactMap { $0.usage.cpu.flatMap(DesktopCompute.quantity) }
        let memory = containers.compactMap { $0.usage.memory.flatMap(DesktopCompute.quantity) }
        return .init(cpu: cpu.isEmpty ? nil : (cpu.reduce(0, +) * 1000).formatted(.number.precision(.fractionLength(0...1))) + "m",
                     memory: memory.isEmpty ? nil : (memory.reduce(0, +) / 1048576).formatted(.number.precision(.fractionLength(0...1))) + "Mi")
    }

    func applies(to row: DesktopResourceRow) -> Bool {
        guard let sampled = DesktopCronJobTiming.timestamp(timestamp),
              let creation = DesktopCronJobTiming.timestamp(row.created) else { return true }
        return sampled >= creation
    }

    static func list(in connection: DesktopConnection, namespace: DesktopNamespace) async throws -> [String: Self] {
        if let names = namespace.configuredNames {
            var result: [String: Self] = [:]
            for name in names {
                let metrics = try await DesktopReadError.scoped(to: name) {
                    try await list(in: connection, namespace: .named(name))
                }
                result.merge(metrics) { _, latest in latest }
            }
            return result
        }
        struct List: Decodable { let items: [DesktopPodMetric] }
        let base = "/apis/metrics.k8s.io/v1beta1"
        let path = base + (namespace.name.map { "/namespaces/" + $0 } ?? "") + "/pods"
        let command = connection.command(["get", "--raw", path], historyScope: .from(arguments: namespace.listArguments),
                                         historyResource: "pods.metrics.k8s.io", historyCategory: .diagnostics)
        let data = try await DesktopResourceReader.read(command)
        let items = try JSONDecoder().decode(List.self, from: data).items
        let scoped = items.filter { namespace.contains($0.metadata.namespace) }
        return Dictionary(scoped.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }
}

struct DesktopNodeMetric: Decodable, Sendable {
    struct Metadata: Decodable, Sendable { let name: String }
    private struct List: Decodable { let items: [DesktopNodeMetric] }

    let metadata: Metadata
    let timestamp: String
    let usage: DesktopCompute

    func fraction(_ key: KeyPath<DesktopCompute, String?>, of node: DesktopResourceRow, now: Date) -> Double? {
        guard let date = DesktopCronJobTiming.timestamp(timestamp), (-10...120).contains(now.timeIntervalSince(date)),
              DesktopCronJobTiming.timestamp(node.created).map({ date >= $0 }) != false,
              let usage = usage[keyPath: key].flatMap(DesktopCompute.quantity),
              let limit = node.nodeStatus?.allocatable[keyPath: key].flatMap(DesktopCompute.quantity),
              usage >= 0, limit > 0, usage.isFinite, limit.isFinite else { return nil }
        let fraction = usage / limit
        return fraction.isFinite ? fraction : nil
    }

    static func list(in connection: DesktopConnection) async throws -> [Self] {
        let command = connection.command(["get", "--raw", "/apis/metrics.k8s.io/v1beta1/nodes"],
            historyScope: .cluster, historyResource: "nodes.metrics.k8s.io", historyCategory: .diagnostics)
        let data = try await DesktopResourceReader.read(command)
        return try JSONDecoder().decode(List.self, from: data).items
    }
}
