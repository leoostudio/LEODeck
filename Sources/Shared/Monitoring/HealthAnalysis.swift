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
                if !conditions.isEmpty { summary.pressure += 1 }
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
        let owner = row.controllerOwner?.uid ?? ref.uid ?? ref.name
        let key = [ref.kind.rawValue, ref.namespace, owner, rule.rawValue, reason].joined(separator: "/")
        if findings[key] != nil {
            findings[key]?.alert.members.append(ref)
        } else {
            let alert = HealthAlert(id: key, resource: ref, reason: reason, severity: severity,
                                    since: date, node: row.node, restarts: row.restarts, members: [ref])
            findings[key] = .init(alert: alert, rule: rule)
        }
    }
}

struct HealthTracker {
    typealias Counter = HealthAnalysis.Counter
    private struct Restart {
        let time: Date
        let count: Int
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
        analysis = HealthAnalysis()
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

    mutating func evaluate(_ settings: HealthSettings, at now: Date) -> [HealthAlert] {
        guard analysis.summary.available else { return [] }
        var current = analysis.findings
        var total = 0
        var recentByPod: [String: Int] = [:]
        for key in Array(changes.keys) {
            changes[key]?.removeAll { now.timeIntervalSince($0.time) >= 3600 }
            guard let list = changes[key], !list.isEmpty else { changes[key] = nil; continue }
            for change in list {
                total += change.count
                if now.timeIntervalSince(change.time) < 600 { recentByPod[key.podUID, default: 0] += change.count }
            }
        }
        for uid in recentByPod.keys.sorted() {
            guard let recent = recentByPod[uid], recent >= settings.restartCount,
                  let ref = analysis.readyResources[uid] else { continue }
            let id = "restarts/" + (analysis.readyOwners[ref]?.uid ?? uid)
            if current[id] == nil {
                let alert = HealthAlert(id: id, resource: ref, reason: studioText("频繁重启"), severity: .attention,
                                        since: now, restarts: recent, members: [ref])
                current[id] = .init(alert: alert, rule: .restarts)
            } else {
                current[id]?.alert.members.append(ref)
            }
        }
        analysis.summary.restarts = total
        var recovered: [HealthAlert] = []
        for id in fired where current[id] == nil {
            guard var alert = issues[id]?.alert,
                  alert.members.allSatisfy({ analysis.readyResources[$0.uid ?? ""] == $0 }) else { continue }
            alert.recoveredAt = now
            recovered.append(alert)
        }
        fired.removeAll(keepingCapacity: true)
        // An economy poll can be farther apart than the configured threshold.
        // Wait for confirmation instead of firing between two polls on one sample.
        let confirmed = settings.background && settings.economy ? min(now, analysis.summary.updatedAt ?? now) : now
        for (id, item) in current {
            let since = issues[id]?.alert.since ?? item.alert.since
            if since != item.alert.since { current[id]?.alert.since = since }
            if item.rule == .restarts || confirmed.timeIntervalSince(since) >= Double(item.rule.delay(settings)) { fired.insert(id) }
        }
        issues = current
        return recovered
    }
}
