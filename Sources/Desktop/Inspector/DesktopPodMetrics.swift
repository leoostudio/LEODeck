import Foundation

struct DesktopCompute: Decodable, Sendable {
    var cpu: String?
    var memory: String?

    init(cpu: String? = nil, memory: String? = nil) {
        self.cpu = cpu
        self.memory = memory
    }

    var title: String {
        [cpu.map { "CPU " + $0 }, memory.map { studioText("内存") + " " + $0 }]
            .compactMap { $0 }.joined(separator: " · ")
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

    var total: DesktopCompute {
        let cpu = containers.compactMap { $0.usage.cpu.flatMap(DesktopCompute.quantity) }
        let memory = containers.compactMap { $0.usage.memory.flatMap(DesktopCompute.quantity) }
        return .init(cpu: cpu.isEmpty ? nil : (cpu.reduce(0, +) * 1000).formatted(.number.precision(.fractionLength(0...1))) + "m",
                     memory: memory.isEmpty ? nil : (memory.reduce(0, +) / 1048576).formatted(.number.precision(.fractionLength(0...1))) + "Mi")
    }

    func applies(to row: DesktopResourceRow) -> Bool {
        guard let timestamp else { return true }
        func date(_ string: String) -> Date? {
            (try? Date(string, strategy: .iso8601))
                ?? (try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        guard let sampled = date(timestamp), let creation = date(row.created) else { return true }
        return sampled >= creation
    }

    static func list(in connection: DesktopConnection, namespace: DesktopNamespace) async throws -> [String: Self] {
        struct List: Decodable { let items: [DesktopPodMetric] }
        let base = "/apis/metrics.k8s.io/v1beta1"
        let path: String
        switch namespace {
        case .all: path = base + "/pods"
        case .named(let name): path = base + "/namespaces/" + name + "/pods"
        }
        let command = connection.command(["get", "--raw", path], historyScope: .from(arguments: namespace.listArguments),
                                         historyResource: "pods.metrics.k8s.io", historyCategory: .diagnostics)
        let data = try await DesktopResourceReader.read(command)
        let items = try JSONDecoder().decode(List.self, from: data).items
        let scoped = items.filter { item in
            if case .named(let requested) = namespace { return item.metadata.namespace == requested }
            return true
        }
        return Dictionary(scoped.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }
}
