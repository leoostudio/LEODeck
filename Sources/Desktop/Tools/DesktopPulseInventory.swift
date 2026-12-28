import Foundation

struct PulseNode: Identifiable {
    let row: DesktopResourceRow
    let pods: [DesktopResourceRow]?
    let problems: [DesktopResourceRow]
    let cpu: Double?
    let memory: Double?
    let host: PulseHost?
    let sampleTime: Date?
    var id: DesktopResourceReference { row.reference }
    var ready: Int? { pods?.count { DesktopPodState($0) == .ready } }
    var control: Bool {
        row.labels["node-role.kubernetes.io/control-plane"] != nil || row.labels["node-role.kubernetes.io/master"] != nil
    }
    var roleTitle: String { control ? studioText("控制平面") : studioText("工作节点") }
    var zone: String? { row.labels["topology.kubernetes.io/zone"] ?? row.labels["failure-domain.beta.kubernetes.io/zone"] }
    var priority: Int {
        guard row.nodeStatus?.readiness == .ready else { return row.nodeStatus?.readiness == .notReady ? 0 : 1 }
        if row.nodeStatus?.conditions.isEmpty == false { return 2 }
        if !problems.isEmpty { return 3 }
        return row.nodeStatus?.schedulingDisabled == true ? 4 : 5
    }
    var state: StudioStatus {
        switch priority {
        case 0: .init(title: studioText("未就绪"), severity: .failure)
        case 1: .init(title: studioText("状态待确认"), severity: .neutral)
        case 2: .init(title: row.nodeStatus?.conditions.first ?? "—", severity: .attention)
        case 3: .init(title: studioText("Pod 异常"), severity: .attention)
        case 4: .init(title: studioText("已封锁调度"), severity: .attention)
        default: .init(title: studioText("就绪"), severity: .healthy)
        }
    }

    func matches(_ event: DesktopEventDetail) -> Bool {
        guard let target = event.target, let uid = target.uid, !uid.isEmpty else { return false }
        return target == id || pods?.contains(where: { $0.reference == target }) == true
    }
}

struct PulseInventory {
    let nodes: [PulseNode]
    let byName: [String: PulseNode]
    let metrics: [String: DesktopNodeMetric]
    let pods: [DesktopResourceRow]?
    let ready: Int
    let controls: Int

    init(rows: [DesktopResourceRow], pods: [DesktopResourceRow]?, samples: [DesktopNodeMetric],
         hosts: [String: PulseHost], now: Date, native: [DesktopResourceReference: PulseKubelet] = [:]) {
        self.pods = pods
        let grouped = pods.map { Dictionary(grouping: $0, by: { $0.node ?? "" }) }
        let readings = Dictionary(samples.compactMap { sample -> (String, (date: Date, value: DesktopNodeMetric))? in
            guard let date = DesktopCronJobTiming.timestamp(sample.timestamp),
                  (-10...120).contains(now.timeIntervalSince(date)) else { return nil }
            return (sample.metadata.name, (date, sample))
        }, uniquingKeysWith: { $0.date >= $1.date ? $0 : $1 })
        metrics = readings.mapValues(\.value)
        nodes = rows.map { row in
            let associated = grouped.map { $0[row.name] ?? [] }
            let problems = (associated ?? []).filter {
                let state = DesktopPodState($0)
                return state == .failure || state == .unready || (state == .waiting && $0.podSchedulingBlocked)
            }
            let sample = readings[row.name]
            let cpu = sample?.value.fraction(\.cpu, of: row, now: now)
            let memory = sample?.value.fraction(\.memory, of: row, now: now)
            let host: PulseHost?
            if let reading = native[row.reference], (0...120).contains(now.timeIntervalSince(reading.sampledAt)) {
                host = reading.host
            } else {
                host = hosts[row.name] ?? row.nodeStatus?.internalIP.flatMap { hosts[$0] }
            }
            return PulseNode(row: row, pods: associated, problems: problems, cpu: cpu, memory: memory, host: host,
                             sampleTime: cpu != nil || memory != nil ? sample?.date : nil)
        }.sorted {
            $0.priority == $1.priority ? $0.row.name.localizedStandardCompare($1.row.name) == .orderedAscending
                : $0.priority < $1.priority
        }
        byName = Dictionary(nodes.map { ($0.row.name, $0) }, uniquingKeysWith: { a, _ in a })
        ready = nodes.count { $0.row.nodeStatus?.readiness == .ready }
        controls = nodes.count(where: \.control)
    }
}

/// One actual observation per minute. Gaps stay empty, including across sleep or a refresh failure.
struct PulseHistory {
    struct Point {
        let cpu: Double?
        let memory: Double?
        var io: Double?
    }
    enum State { case ready, pressure, unavailable, unknown }
    private var availability: [Int: State] = [:]
    private var values: [Int: [DesktopResourceReference: Point]] = [:]
    static func minute(_ time: Date) -> Int { Int(time.timeIntervalSince1970 / 60) }

    mutating func record(_ inventory: PulseInventory, at time: Date, now: Date, includeIO: Bool = true) {
        let current = Self.minute(now)
        let minute = Self.minute(time)
        let window = (current - 59)...current
        availability = availability.filter { window.contains($0.key) }
        values = values.filter { window.contains($0.key) }
        guard window.contains(minute), !inventory.nodes.isEmpty else { return }
        let first = inventory.nodes.first?.priority
        availability[minute] = first == 0 ? .unavailable : first == 1 ? .unknown : first == 2 ? .pressure : .ready
        for node in inventory.nodes where node.id.uid?.isEmpty == false {
            if let stamp = node.sampleTime {
                let key = min(current, Self.minute(stamp))
                let io = values[key]?[node.id]?.io
                values[key, default: [:]][node.id] = Point(cpu: node.cpu, memory: node.memory, io: io)
            }
            if includeIO, let io = node.host?.throughput {
                values[minute, default: [:]][node.id, default: Point(cpu: nil, memory: nil)].io = io
            }
        }
    }

    mutating func recordIO(_ io: Double, for id: DesktopResourceReference, at time: Date) {
        let minute = Self.minute(time)
        values[minute, default: [:]][id, default: Point(cpu: nil, memory: nil)].io = io
    }

    mutating func clearIO() {
        values = values.mapValues { bucket in
            bucket.mapValues { Point(cpu: $0.cpu, memory: $0.memory) }
        }
    }

    func states(now: Date, monitor: [HealthSample]) -> [State?] {
        var merged = availability
        for sample in monitor.suffix(61) where sample.total > 0 {
            let key = Self.minute(sample.date)
            if merged[key] == nil {
                merged[key] = sample.ready == sample.total ? .ready : sample.failures > 0 ? .unavailable : .unknown
            }
        }
        let last = Self.minute(now)
        return ((last - 59)...last).map { merged[$0] }
    }

    func series(_ id: DesktopResourceReference, now: Date) -> [Point?] {
        let last = Self.minute(now)
        return ((last - 59)...last).map { values[$0]?[id] }
    }
}
