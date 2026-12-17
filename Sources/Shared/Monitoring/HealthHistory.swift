import Foundation

/// No kubeconfig paths, tokens, command output or full rows in the history file.
/// Scope keys include both the context definition and the effective authentication overrides.
struct HealthHistory: Codable, Sendable {
    struct Resolution: Codable, Sendable {
        var name: String
        var uid: String?
        var reason: String
        var since: Date
        var date: Date
        var critical: Bool
        // Optional to decode records written before lifecycle tracking.
        var triggeredAt: Date?
        var silenceEvents: [HealthAlert.LifecycleEvent]?
        var episodeID: String?
    }

    struct Series: Codable, Sendable {
        var samples: [HealthSample] = []
        var resolutions: [Resolution] = []
        var silences: [String: Date] = [:]
        var lastSeen: Date
    }

    private var series: [String: Series] = [:]

    static func key(for scope: KubernetesLookupScope, nodes: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let connection = scope.connection
        var data = (try? encoder.encode(connection.environmentScope)) ?? Data()
        data.append((try? encoder.encode(connection.environmentOverrides.variables)) ?? Data())
        data.append(Data((nodes ? "/nodes" : "/pods/" + scope.namespace).utf8))
        return KubeconfigSnapshotStore.digest(data)
    }

    func samples(for key: String) -> [HealthSample] { series[key]?.samples ?? [] }

    // A rolling hour can intersect 61 minute buckets. Never bridge gaps with a
    // difference of lifetime counters from two independent monitoring sessions.
    func observedRestarts(in key: String, at now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-3600)
        return samples(for: key).suffix(61).reduce(0) { total, sample in
            total + (cutoff < sample.date && sample.date <= now ? sample.restarts : 0)
        }
    }

    func resolutions(for key: String, namespace: String) -> [HealthAlert] {
        (series[key]?.resolutions ?? []).map { record in
            let ref = DesktopResourceReference(kind: namespace.isEmpty ? .nodes : .pods,
                                                name: record.name, namespace: namespace, uid: record.uid)
            return HealthAlert(id: "resolved/\(key)/\(record.name)/\(record.date.timeIntervalSince1970)",
                               resource: ref, reason: record.reason, severity: record.critical ? .failure : .attention,
                               since: record.since, recoveredAt: record.date, members: [ref],
                               triggeredAt: record.triggeredAt, silenceEvents: record.silenceEvents ?? [],
                               archivedEpisodeID: record.episodeID)
        }
    }

    func silence(for key: String, id: String, at now: Date) -> Date? {
        guard let until = series[key]?.silences[id], until > now else { return nil }
        return until
    }

    mutating func silence(_ id: String, in key: String, until: Date?) {
        guard until != nil || series[key]?.silences[id] != nil else { return }
        series[key, default: Series(lastSeen: .now)].silences[id] = until
        series[key]?.lastSeen = .now
    }

    // Only reconcile against a successful observation. A permissions error is not a resolution.
    mutating func reconcileSilences(in key: String, issues: [String: HealthAnalysis.Finding], at now: Date) -> Bool {
        guard let silences = series[key]?.silences, !silences.isEmpty else { return false }
        series[key]?.lastSeen = now
        let kept = silences.filter { $0.value != .distantFuture || issues[$0.key] != nil }
        guard kept.count != silences.count else { return false }
        series[key]?.silences = kept
        return true
    }

    mutating func record(_ resolutions: [HealthAlert], in key: String, at now: Date) {
        guard !resolutions.isEmpty else { return }
        series[key, default: Series(lastSeen: now)].resolutions.append(contentsOf: resolutions.map {
            Resolution(name: $0.resource.name, uid: $0.resource.uid, reason: $0.reason,
                       since: $0.since, date: now, critical: $0.severity == .failure,
                       triggeredAt: $0.triggeredAt, silenceEvents: $0.silenceEvents.isEmpty ? nil : $0.silenceEvents,
                       episodeID: $0.archivedEpisodeID)
        })
        if let count = series[key]?.resolutions.count, count > 100 {
            series[key]?.resolutions.removeFirst(count - 100)
        }
    }

    /// At most one observation per minute. Never interpolate across sleep or lost connectivity.
    mutating func append(_ summary: HealthSummary, in key: String, restarts: Int, at date: Date, startsSegment: Bool) -> Bool {
        guard summary.available else { return false }
        let previous = series[key]?.samples.last
        // A newly borrowed Watch baseline can predate the latest local observation.
        if let previous, previous.date > date { return false }
        let sameMinute = previous.map { floor($0.date.timeIntervalSince1970 / 60) == floor(date.timeIntervalSince1970 / 60) } ?? false
        let boundary = startsSegment || previous == nil ? true : (sameMinute ? previous?.startsSegment : false)
        if sameMinute, previous?.ready == summary.ready, previous?.total == summary.total,
           previous?.failures == summary.failures, previous?.startsSegment == boundary, restarts == 0 { return false }
        let count = restarts + (sameMinute ? previous?.restarts ?? 0 : 0)
        if sameMinute { series[key]?.samples.removeLast() }
        series[key, default: Series(lastSeen: date)].samples.append(.init(
            date: date, ready: summary.ready, total: summary.total, failures: summary.failures,
            restarts: count, startsSegment: boundary))
        series[key]?.lastSeen = date
        return true
    }

    mutating func prune(at now: Date, settings: HealthSettings) {
        let cutoff = now.addingTimeInterval(-Double(settings.retentionHours) * 3600)
        for key in Array(series.keys) {
            guard let last = series[key]?.lastSeen, now.timeIntervalSince(last) <= 86_400 else {
                series[key] = nil
                continue
            }
            series[key]?.samples.removeAll { !settings.history || $0.date < cutoff || $0.date > now }
            series[key]?.resolutions.removeAll { !settings.history || $0.date < cutoff || $0.date > now }
            let active = series[key]?.silences.filter { $0.value > now } ?? [:]
            series[key]?.silences = active
        }
        for key in series.sorted(by: { $0.value.lastSeen > $1.value.lastSeen }).dropFirst(16).map(\.key) {
            series[key] = nil
        }
    }
}

final class HealthStore {
    private let directory: URL
    private let writer = DispatchQueue(label: "LEODeck.HealthHistory", qos: .utility)

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("Monitoring", isDirectory: true)
    }

    func load<Value: Decodable>(_ type: Value.Type, named file: String) -> Value? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(file)) else { return nil }
        return try? PropertyListDecoder().decode(type, from: data)
    }

    func save<Value: Encodable & Sendable>(_ value: Value, named file: String) {
        writer.async { [directory] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try PropertyListEncoder().encode(value).write(to: directory.appendingPathComponent(file), options: .atomic)
            } catch {
                NSLog("LEO Deck: unable to write monitoring data (%@)", file)
            }
        }
    }

    func flush() { writer.sync {} }
}
