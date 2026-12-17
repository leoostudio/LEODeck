import Foundation

struct HealthSettings: Codable, Equatable, Sendable {
    var background = false
    var economy = false
    var showBadge = true
    var showStatus = true
    var history = true
    var retentionHours = 24
    var notify = false
    var critical = true
    var warning = false
    var recovery = false
    var disconnected = false
    var repeatMinutes = 0
    var hideDetails = true

    var crashSeconds = 60
    var imageSeconds = 120
    var schedulingSeconds = 120
    var unreadySeconds = 180
    var restartCount = 3
    var nodeSeconds = 60
    var pressureSeconds = 180

    var sampleGap: TimeInterval { background && economy ? 180 : 100 }
}

struct HealthSample: Codable, Equatable, Sendable {
    let date: Date
    let ready: Int
    let total: Int
    let failures: Int
    let restarts: Int
    // Older history has no session boundaries. Only those samples need the gap heuristic.
    var startsSegment: Bool?

    func joins(_ previous: HealthSample, fallbackGap: TimeInterval) -> Bool {
        date >= previous.date && !(startsSegment ?? (date.timeIntervalSince(previous.date) > fallbackGap))
    }
}

struct HealthSummary: Equatable, Sendable {
    var updatedAt: Date?
    // During transient failures retain only the timestamp, never the stale counts.
    var lastSuccessAt: Date?
    var error: String?
    var ready = 0
    var total = 0
    var waiting = 0
    var failures = 0
    var unknown = 0
    var completed = 0
    var terminating = 0
    var cordoned = 0
    var pressure = 0
    var affectedPods = 0
    var restarts = 0
    var available: Bool { updatedAt != nil && error == nil }
}

struct HealthAlert: Identifiable, Equatable, Sendable {
    enum Stage: Int { case active, observing, muted, recovered }
    enum Triage: Sendable { case crash, image, scheduling, readiness, restarts, node, pressure, network }

    struct LifecycleEvent: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case detected, triggered, muted, unmuted, expired, recovered }
        let kind: Kind
        let date: Date
    }

    struct LogTarget: Equatable, Sendable {
        let name: String
        let hasPrevious: Bool
        var memoryFailure = false
    }

    let id: String
    let resource: DesktopResourceReference
    var reason: String
    var severity: StudioStatusSeverity
    var since: Date
    var recoveredAt: Date?
    var mutedUntil: Date?
    var node: String?
    var restarts = 0
    var members: [DesktopResourceReference] = []
    var relatedPods: [DesktopResourceReference] = []
    // Pods with their own current finding on this node. Co-location does not establish cause.
    var affectedPods: [DesktopResourceReference] = []
    var controllerName: String?
    var firing = false
    var triage: Triage?
    // Only live findings retain container hints. Replicas can fail in different containers.
    var logTargets: [DesktopResourceReference: LogTarget] = [:]
    var triggeredAt: Date?
    var silenceEvents: [LifecycleEvent] = []
    var archivedEpisodeID: String?

    // Hash only for an open detail or a confirmed recovery. The live group key
    // can contain controller identity and must not be copied into local history.
    var episodeID: String? {
        if recoveredAt != nil { return archivedEpisodeID }
        return KubeconfigSnapshotStore.digest(Data("\(id)/\(since.timeIntervalSinceReferenceDate.bitPattern)".utf8))
    }

    // Assemble the timeline only when someone inspects the alert. Old records
    // without trigger evidence must never acquire a guessed trigger time.
    var lifecycle: [LifecycleEvent] {
        var events = [LifecycleEvent(kind: .detected, date: since)]
        if let triggeredAt { events.append(.init(kind: .triggered, date: triggeredAt)) }
        events.append(contentsOf: silenceEvents)
        if let recoveredAt { events.append(.init(kind: .recovered, date: recoveredAt)) }
        return events.sorted { $0.date < $1.date }
    }

    mutating func recordSilence(_ kind: LifecycleEvent.Kind, at date: Date) {
        // Bound retained actions for flapping or repeatedly muted groups.
        if silenceEvents.count >= 8 { silenceEvents.removeFirst() }
        silenceEvents.append(.init(kind: kind, date: date))
    }

    func logContainer(for member: DesktopResourceReference, previous: Bool) -> String? {
        guard recoveredAt == nil, let target = logTargets[member], !previous || target.hasPrevious else { return nil }
        return target.name
    }

    func isMemoryFailure(for member: DesktopResourceReference) -> Bool {
        recoveredAt == nil && logTargets[member]?.memoryFailure == true
    }

    var stage: Stage {
        if recoveredAt != nil { return .recovered }
        if mutedUntil != nil { return .muted }
        return firing ? .active : .observing
    }

    var displayName: String {
        members.count > 1 ? controllerName ?? resource.name : resource.name
    }
}

/// Estimate coverage from adjacent stored observations, without extrapolating
/// to either edge of the requested window. Gaps require evidence on both sides.
struct HealthCoverage: Equatable, Sendable {
    private(set) var covered: TimeInterval = 0
    private(set) var gaps = 0
    private(set) var count = 0

    init(samples: [HealthSample], hours: Int, now: Date, fallbackGap: TimeInterval) {
        guard hours > 0 else { return }
        let start = now.addingTimeInterval(-Double(hours) * 3600)
        var newer: HealthSample?
        var adjacent = true
        // History is chronological. Read at most one point before the window
        // so an interval crossing its left edge contributes only the overlap.
        for sample in samples.reversed() {
            guard sample.date <= now, newer.map({ sample.date < $0.date }) ?? true else {
                // Never bridge a clock reversal or count a timestamp twice.
                adjacent = false
                continue
            }
            if adjacent, let newer {
                if newer.joins(sample, fallbackGap: fallbackGap) {
                    covered += newer.date.timeIntervalSince(max(sample.date, start))
                } else {
                    gaps += 1
                }
            }
            guard sample.date >= start else { break }
            count += 1
            if sample.date == start { break }
            newer = sample
            adjacent = true
        }
    }
}
