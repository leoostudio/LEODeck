import Foundation

/// Project a complete LIST (or a confirmed Watch baseline) once, away from SwiftUI.
/// Keep no Pod specs, labels, environment variables or raw kubectl output.
struct HealthAnalysis: Sendable {
    enum Rule: String, Sendable {
        case crash, image, unschedulable, readiness, restarts, node, pressure

        func delay(_ settings: HealthSettings) -> Int {
            switch self {
            case .crash: settings.crashSeconds
            case .image: settings.imageSeconds
            case .unschedulable: settings.schedulingSeconds
            case .readiness: settings.unreadySeconds
            case .restarts: 0
            case .node: settings.nodeSeconds
            case .pressure: settings.pressureSeconds
            }
        }
    }

    struct Finding: Sendable {
        var alert: HealthAlert
        let rule: Rule

        init(alert: HealthAlert, rule: Rule) {
            self.alert = alert
            self.rule = rule
            // Keep the existing alert keys and thresholds, even when a rule
            // represents more than one Kubernetes condition.
            self.alert.triage = switch rule {
            case .crash: .crash
            case .image: .image
            case .unschedulable: .scheduling
            case .readiness: .readiness
            case .restarts: .restarts
            case .node: .node
            case .pressure: alert.reason == "NetworkUnavailable" ? .network : .pressure
            }
        }
    }

    struct Counter: Hashable, Sendable {
        let podUID: String
        let container: String
    }

    var summary = HealthSummary()
    var findings: [String: Finding] = [:]
    var podsByNode: [String: [DesktopResourceReference]] = [:]
    var counters: [Counter: Int] = [:]
    var readyResources: [String: DesktopResourceReference] = [:]
    var readyOwners: [DesktopResourceReference: DesktopResourceReference] = [:]

    init() {}

    init(rows: [DesktopResourceRow], kind: DesktopResourceKind, date: Date) {
        summary.updatedAt = date
        for row in rows {
            if Task.isCancelled { return }
            let ref = row.reference
            if kind == .nodes {
                summary.total += 1
                let status = row.nodeStatus
                if status?.schedulingDisabled == true { summary.cordoned += 1 }
                let conditions = status?.conditions ?? []
                if conditions.contains(where: { $0.hasSuffix("Pressure") }) { summary.pressure += 1 }
                switch status?.readiness {
                case .ready:
                    summary.ready += 1
                    if conditions.isEmpty {
                        if let uid = ref.uid { readyResources[uid] = ref }
                    } else { add(row, .pressure, conditions.joined(separator: ", "), .attention, date) }
                case .notReady:
                    summary.failures += 1
                    add(row, .node, "NotReady", .failure, date)
                default:
                    summary.unknown += 1
                    add(row, .node, "Unknown", .attention, date)
                }
                continue
            }
            let state = DesktopPodState(row)
            if state == .completed { summary.completed += 1; continue }
            if state == .terminating { summary.terminating += 1; continue }
            summary.total += 1
            if let node = row.node, !node.isEmpty { podsByNode[node, default: []].append(ref) }
            if let uid = ref.uid, let containers = row.pod?.containers {
                for container in containers {
                    counters[.init(podUID: uid, container: container.name)] = container.restarts
                }
            }
            switch state {
            case .ready:
                summary.ready += 1
                if let uid = ref.uid { readyResources[uid] = ref }
                if let owner = row.controllerOwner { readyOwners[ref] = owner }
            case .waiting where !row.podSchedulingBlocked:
                summary.waiting += 1
            case .waiting:
                summary.failures += 1
                add(row, .unschedulable, "Unschedulable", .attention, date)
            case .unknown:
                summary.unknown += 1
                add(row, .readiness, "Unknown", .attention, date)
            case .failure, .unready:
                summary.failures += 1
                let reason = row.presentationStatus.title
                if ["ImagePullBackOff", "ErrImagePull", "InvalidImageName"].contains(reason) {
                    add(row, .image, reason, .attention, date)
                } else if state == .failure {
                    add(row, .crash, reason, .failure, date)
                } else {
                    add(row, .readiness, reason, .attention, date)
                }
            case .completed, .terminating: break
            }
        }
    }

    private mutating func add(_ row: DesktopResourceRow, _ rule: Rule, _ reason: String,
                              _ severity: StudioStatusSeverity, _ date: Date) {
        // Group only replicas whose observed controller identity agrees. Never infer a Deployment from its name.
        let ref = row.reference
        let controller = row.controllerOwner
        let owner = controller?.uid ?? ref.uid ?? ref.name
        let key = [ref.kind.rawValue, ref.namespace, owner, rule.rawValue, reason].joined(separator: "/")
        if findings[key] != nil {
            findings[key]?.alert.members.append(ref)
        } else {
            let alert = HealthAlert(id: key, resource: ref, reason: reason, severity: severity,
                                    since: date, node: row.node, restarts: row.restarts, members: [ref],
                                    controllerName: controller?.name)
            findings[key] = .init(alert: alert, rule: rule)
        }
        guard rule == .crash || rule == .readiness, let uid = ref.uid, !uid.isEmpty, let pod = row.pod else { return }
        var container = pod.health?.blockingContainer
        var memoryFailure = false
        if rule == .crash,
           let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: nil),
           guide.issue == .memory, case let .containers(name) = guide.check {
            container = name
            memoryFailure = true
        }
        if let name = container, !name.isEmpty, let restarts = counters[.init(podUID: uid, container: name)] {
            findings[key]?.alert.logTargets[ref] = .init(name: name, hasPrevious: restarts > 0, memoryFailure: memoryFailure)
        }
    }
}

struct HealthTracker {
    typealias Counter = HealthAnalysis.Counter
    private struct Restart {
        let time: Date
        let count: Int
    }
    private struct RecentRestarts {
        var count = 0
        var leading: (name: String, count: Int)?

        mutating func add(_ delta: Int, container name: String?) {
            count += delta
            guard let name, !name.isEmpty else { return }
            // Prefer the largest recent increase, then use a stable tie-break.
            if let leading, leading.count > delta || (leading.count == delta && leading.name <= name) { return }
            leading = (name, delta)
        }
    }
    private var changes: [Counter: [Restart]] = [:]
    private var counts: [Counter: Int] = [:]
    private(set) var analysis = HealthAnalysis()
    private(set) var issues: [String: HealthAnalysis.Finding] = [:]
    private(set) var fired: Set<String> = []
    private(set) var unavailableSince: Date?
    private(set) var restartDelta = 0

    mutating func invalidate(_ error: String?, at now: Date, connectionLost: Bool = true) {
        // Missing observations cannot establish recovery or satisfy a duration threshold.
        if !connectionLost { unavailableSince = nil }
        else if unavailableSince == nil, error != nil { unavailableSince = now }
        let lastSuccess = analysis.summary.updatedAt ?? analysis.summary.lastSuccessAt
        analysis = HealthAnalysis()
        analysis.summary.lastSuccessAt = connectionLost ? lastSuccess : nil
        analysis.summary.error = error
        counts.removeAll()
        changes.removeAll()
        issues.removeAll()
        fired.removeAll()
        restartDelta = 0
    }

    mutating func accept(_ next: HealthAnalysis, at now: Date) {
        unavailableSince = nil
        restartDelta = 0
        for (counter, value) in next.counters {
            guard let previous = counts[counter] else { continue }
            if value < previous { changes[counter] = nil }
            if value > previous {
                let delta = value - previous
                changes[counter, default: []].append(.init(time: now, count: delta))
                restartDelta += delta
            }
        }
        counts = next.counters
        analysis = next
    }

    mutating func evaluate(_ settings: HealthSettings, at now: Date,
                           silence: (String) -> Date? = { _ in nil }) -> [HealthAlert] {
        guard analysis.summary.available else { return [] }
        var current = analysis.findings
        var total = 0
        var recentByPod: [String: RecentRestarts] = [:]
        for key in Array(changes.keys) {
            changes[key]?.removeAll { now.timeIntervalSince($0.time) >= 3600 }
            guard let list = changes[key], !list.isEmpty else { changes[key] = nil; continue }
            var delta = 0
            for change in list {
                total += change.count
                if now.timeIntervalSince(change.time) < 600 { delta += change.count }
            }
            if delta > 0 {
                let name = (analysis.counters[key] ?? 0) > 0 ? key.container : nil
                recentByPod[key.podUID, default: .init()].add(delta, container: name)
            }
        }
        for uid in recentByPod.keys.sorted() {
            guard let recent = recentByPod[uid], recent.count >= settings.restartCount,
                  let ref = analysis.readyResources[uid] else { continue }
            let id = "restarts/" + (analysis.readyOwners[ref]?.uid ?? uid)
            if current[id] == nil {
                let alert = HealthAlert(id: id, resource: ref, reason: studioText("频繁重启"), severity: .attention,
                                        since: now, restarts: recent.count, members: [ref],
                                        controllerName: analysis.readyOwners[ref]?.name)
                current[id] = .init(alert: alert, rule: .restarts)
            } else {
                current[id]?.alert.members.append(ref)
            }
            if let name = recent.leading?.name {
                current[id]?.alert.logTargets[ref] = .init(name: name, hasPrevious: true)
            }
        }
        analysis.summary.restarts = total
        var recovered: [HealthAlert] = []
        for id in fired where current[id] == nil {
            guard var alert = issues[id]?.alert,
                  alert.members.allSatisfy({ analysis.readyResources[$0.uid ?? ""] == $0 }) else { continue }
            if let deadline = alert.mutedUntil, deadline <= now {
                alert.recordSilence(.expired, at: deadline)
            }
            if settings.history { alert.archivedEpisodeID = alert.episodeID }
            alert.recoveredAt = now
            alert.mutedUntil = nil
            alert.firing = false
            alert.triage = nil
            alert.logTargets = [:]
            recovered.append(alert)
        }
        fired.removeAll(keepingCapacity: true)
        // An economy poll can be farther apart than the configured threshold.
        // Wait for confirmation instead of firing between two polls on one sample.
        let confirmed = settings.background && settings.economy ? min(now, analysis.summary.updatedAt ?? now) : now
        for (id, item) in current {
            let previous = issues[id]?.alert
            let since = previous?.since ?? item.alert.since
            if since != item.alert.since { current[id]?.alert.since = since }
            let firing = item.rule == .restarts || confirmed.timeIntervalSince(since) >= Double(item.rule.delay(settings))
            if firing {
                fired.insert(id)
                current[id]?.alert.firing = true
            }
            if let trigger = previous?.triggeredAt ?? (firing ? now : nil) {
                current[id]?.alert.triggeredAt = trigger
            }
            let deadline = silence(id)
            if let deadline { current[id]?.alert.mutedUntil = deadline }
            // A newly observed episode may inherit an active silence. Only show
            // actual transitions that occurred while this group was observed.
            guard let previous else { continue }
            if !previous.silenceEvents.isEmpty { current[id]?.alert.silenceEvents = previous.silenceEvents }
            guard previous.mutedUntil != deadline else { continue }
            if let old = previous.mutedUntil, old <= now {
                current[id]?.alert.recordSilence(.expired, at: old)
            } else if deadline == nil {
                current[id]?.alert.recordSilence(.unmuted, at: now)
            }
            if deadline != nil { current[id]?.alert.recordSilence(.muted, at: now) }
        }
        issues = current
        return recovered
    }
}
