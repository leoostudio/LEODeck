import Foundation

enum PulseHostSource: Equatable, Sendable {
    case kubelet
    case prometheus(PulsePrometheus)

    var title: String {
        switch self {
        case .kubelet: "Kubernetes"
        case .prometheus: "Prometheus"
        }
    }
}

struct PulseHost: Equatable, Sendable {
    var read: Double?
    var write: Double?
    var boot: Date?
    var throughput: Double? {
        guard let read, let write, (read + write).isFinite else { return nil }
        return read + write
    }
}

/// Optional node-exporter readings, queried through a user-selected in-cluster Service.
/// The proxy path never contains a caller-supplied URL or expression.
struct PulsePrometheus: Equatable, Sendable {
    let namespace: String
    let service: String
    let port: UInt16

    init?(namespace: String, service: String, port: String) {
        guard KubernetesResourceKind.validNamespace(namespace), KubernetesResourceKind.validNamespace(service),
              let port = UInt16(port), port > 0 else { return nil }
        self.namespace = namespace
        self.service = service
        self.port = port
    }

    // Sum rates per target, retaining the node label when the scrape configuration supplies it.
    var path: String {
        let selectors = [("read", "rate(node_disk_read_bytes_total[5m])"),
                         ("write", "rate(node_disk_written_bytes_total[5m])"), ("boot", "node_boot_time_seconds")]
        let expression = selectors.map { key, metric in
            let operation = key == "boot" ? "max" : "sum"
            return "label_replace(\(operation) by (node,instance,job,cluster) (\(metric)),\"pulse\",\"\(key)\",\"instance\",\".*\")"
        }.joined(separator: " or ")
        let encoded = expression.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        return "/api/v1/namespaces/\(namespace)/services/\(service):\(port)/proxy/api/v1/query?query=" + encoded
    }

    func read(in connection: DesktopConnection) async throws -> [String: PulseHost] {
        let command = connection.command(["get", "--raw", path], requestTimeout: "8s",
            historyScope: .namespace(namespace), historyResource: "services/proxy", historyCategory: .diagnostics)
        let data = try await DesktopResourceReader.read(command, timeout: 10, outputLimit: 4 * 1024 * 1024)
        return try Self.decode(data, now: .now)
    }

    static func decode(_ data: Data, now: Date) throws -> [String: PulseHost] {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              response["status"] as? String == "success", let payload = response["data"] as? [String: Any],
              let results = payload["result"] as? [[String: Any]] else { throw DesktopReadError("Prometheus") }
        var values: [String: PulseHost] = [:]
        var ambiguous = Set<String>()
        var targets: [String: [String]] = [:]
        for result in results {
            guard let labels = result["metric"] as? [String: String], let key = labels["pulse"],
                  let pair = result["value"] as? [Any], pair.count == 2, let timestamp = pair[0] as? Double,
                  (-10...120).contains(now.timeIntervalSince1970 - timestamp),
                  let text = pair[1] as? String, let number = Double(text), number.isFinite, number >= 0 else { continue }
            var host = labels["node"] ?? ""
            if host.isEmpty, let instance = labels["instance"] {
                if instance.hasPrefix("["), let end = instance.firstIndex(of: "]") {
                    host = String(instance[instance.index(after: instance.startIndex)..<end])
                } else if instance.filter({ $0 == ":" }).count == 1 {
                    host = String(instance.prefix { $0 != ":" })
                } else { host = instance }
            }
            guard !host.isEmpty else { continue }
            let target = ["cluster", "job", "instance"].map { labels[$0] ?? "" }
            if let prior = targets[host], prior != target { ambiguous.insert(host); continue }
            targets[host] = target
            switch key {
            case "read": values[host, default: PulseHost()].read = number / 1_048_576
            case "write": values[host, default: PulseHost()].write = number / 1_048_576
            case "boot" where number > 0 && number <= now.timeIntervalSince1970:
                values[host, default: PulseHost()].boot = Date(timeIntervalSince1970: number)
            default: break
            }
        }
        return values.filter { !ambiguous.contains($0.key) }
    }
}

/// The full kubelet summary supplies boot time. Its IO pressure is not a byte counter.
struct PulseKubelet: Sendable {
    struct Counters: Sendable {
        let time: Date
        let reads: [String: Double]
        let writes: [String: Double]

        func rate(after prior: Self) -> (read: Double, write: Double)? {
            let seconds = time.timeIntervalSince(prior.time)
            guard (1...120).contains(seconds), reads.keys == prior.reads.keys else { return nil }
            var read = 0.0, write = 0.0
            for (device, value) in reads {
                guard let before = prior.reads[device], let written = writes[device], let old = prior.writes[device],
                      value >= before, written >= old else { return nil }
                read += value - before
                write += written - old
            }
            let divisor = seconds * 1_048_576
            guard (read + write).isFinite else { return nil }
            return (read / divisor, write / divisor)
        }

        // Only the root cgroup describes the host. Summing Pods as well would duplicate IO.
        static func parse(_ data: Data, now: Date) -> Self? {
            var reads: [String: Double] = [:], writes: [String: Double] = [:]
            var time: Date?
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard !Task.isCancelled else { return nil }
                let read = line.hasPrefix("container_fs_reads_bytes_total{")
                guard read || line.hasPrefix("container_fs_writes_bytes_total{"),
                      let start = line.firstIndex(of: "{"), let end = line.lastIndex(of: "}"),
                      start < end else { continue }
                let labels = line[line.index(after: start)..<end].split(separator: ",")
                guard labels.contains("id=\"/\"") else { continue }
                let fields = line[line.index(after: end)...].split(whereSeparator: { $0.isWhitespace })
                guard let label = labels.first(where: { $0.hasPrefix("device=\"") && $0.hasSuffix("\"") }),
                      (1...2).contains(fields.count), let bytes = Double(fields[0]), bytes.isFinite, bytes >= 0 else { return nil }
                let device = String(label.dropFirst(8).dropLast())
                guard !device.isEmpty else { return nil }
                var stamp = now
                if fields.count == 2 {
                    guard let milliseconds = Double(fields[1]), milliseconds.isFinite else { return nil }
                    stamp = Date(timeIntervalSince1970: milliseconds / 1000)
                    guard (-10...120).contains(now.timeIntervalSince(stamp)) else { return nil }
                }
                guard time == nil || time == stamp else { return nil }
                time = stamp
                if read {
                    guard reads.updateValue(bytes, forKey: device) == nil else { return nil }
                } else {
                    guard writes.updateValue(bytes, forKey: device) == nil else { return nil }
                }
            }
            guard let time, !reads.isEmpty, reads.keys == writes.keys else { return nil }
            return Self(time: time, reads: reads, writes: writes)
        }
    }

    var host = PulseHost()
    var counters: Counters?
    var denied = false
    var sampledAt = Date.now

    static func bootTime(_ data: Data, node: String, now: Date) -> Date? {
        struct Summary: Decodable {
            struct Node: Decodable { let nodeName: String; let startTime: String }
            let node: Node
        }
        guard let result = try? JSONDecoder().decode(Summary.self, from: data),
              result.node.nodeName == node,
              let date = DesktopCronJobTiming.timestamp(result.node.startTime),
              date.timeIntervalSince1970 > 0, date <= now else { return nil }
        return date
    }

    static func read(_ node: String, in connection: DesktopConnection, previous: Self?) async -> Self {
        var sample = Self()
        guard KubernetesResourceKind.validName(node) else { return sample }
        func get(_ endpoint: String) async throws -> Data {
            let command = connection.command(["get", "--raw", "/api/v1/nodes/\(node)/proxy/\(endpoint)"],
                requestTimeout: "8s", historyScope: .cluster, historyResource: "nodes/proxy", historyCategory: .diagnostics)
            return try await DesktopResourceReader.read(command, timeout: 10, outputLimit: 16 * 1024 * 1024)
        }
        do {
            let data = try await get("stats/summary")
            sample.host.boot = bootTime(data, node: node, now: .now)
        } catch {
            if (error as? DesktopReadError)?.accessDenial != nil {
                sample.denied = true
                return sample
            }
        }
        guard !Task.isCancelled else { return sample }
        do {
            let data = try await get("metrics/cadvisor")
            sample.sampledAt = .now
            sample.counters = Counters.parse(data, now: sample.sampledAt)
            if let previous, previous.host.boot == sample.host.boot, let prior = previous.counters,
               let rates = sample.counters?.rate(after: prior) {
                sample.host.read = rates.read
                sample.host.write = rates.write
            }
        } catch {
            sample.denied = (error as? DesktopReadError)?.accessDenial != nil
        }
        return sample
    }
}
