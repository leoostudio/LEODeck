import Foundation

/// Only allow-listed local summaries are recorded. Neither a log, model reply,
/// raw Kubernetes event nor an object name travels into the timeline or report.
struct CrashLoopTimeline: Sendable {
    enum Kind: Sendable {
        case replicaSetCreated, exit, warning, detected, containerChanged, revision, log
        case crossCheck, confirmed, withdrawn, submitted, uncertain
        case verifying, interrupted, reset, ready, stable, endpoints
        case businessPassed, businessFailed, businessUnknown

        var source: String {
            switch self {
            case .replicaSetCreated, .exit, .warning: studioText("集群记录")
            case .containerChanged, .confirmed, .businessPassed, .businessFailed, .businessUnknown: studioText("用户操作")
            default: studioText("本机记录")
            }
        }

        var symbol: String {
            switch self {
            case .replicaSetCreated, .revision: "square.stack.3d.up"
            case .exit, .interrupted: "stop.circle"
            case .warning, .uncertain, .businessFailed: "exclamationmark.triangle"
            case .detected, .containerChanged: "scope"
            case .log: "doc.text"
            case .crossCheck: "checklist"
            case .confirmed: "person.crop.circle.badge.checkmark"
            case .withdrawn: "arrow.uturn.backward"
            case .submitted: "paperplane"
            case .verifying: "timer"
            case .reset: "arrow.counterclockwise"
            case .ready: "waveform.path.ecg"
            case .stable, .businessPassed: "checkmark.circle"
            case .endpoints: "network"
            case .businessUnknown: "questionmark.circle"
            }
        }
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: Int
        let at: Date
        let kind: Kind
        let title: String
        let round: Int
        var source: String { kind.source }
        var symbol: String { kind.symbol }
    }

    static let limit = 64
    private(set) var entries: [Entry] = []
    private(set) var round = 0
    private(set) var truncated = false
    private var sequence = 0
    private var lastRevision: String?

    mutating func begin(_ exit: CrashExit, at start: Date) {
        round += 1
        lastRevision = nil
        detect(exit, at: start)
    }

    mutating func detect(_ exit: CrashExit, at date: Date = Date()) {
        if (exit.kind == .crash || exit.kind == .memory), let finish = DesktopCronJobTiming.timestamp(exit.finished) {
            let code = exit.code.map(String.init) ?? "—"
            record(.exit, studioText("容器退出 · 退出码 \(code)"), at: finish)
        }
        record(.detected, studioText("观察到 \(exit.kind.rawValue) · 重启 \(exit.restarts) 次"), at: date)
    }

    mutating func warnings(_ events: [DesktopResourceRow], exit: CrashExit) {
        let times = CrashLoopEvidence.warningTimes(events, exit: exit)
        for reason in ["BackOff", "Unhealthy"] {
            if let occurred = times[reason] {
                record(.warning, studioText("Pod 告警 · \(reason) · 最近一次"), at: occurred)
            }
        }
    }

    mutating func snapshot(_ result: CrashComparison) {
        if let created = result.replicaSetCreatedAt {
            record(.replicaSetCreated, studioText("当前修订对应的 ReplicaSet 创建"), at: created)
        }
        let title = studioText("修订 \(result.revision) 就绪 \(result.currentReady)/\(result.currentCount)")
        guard title != lastRevision else { return }
        lastRevision = title
        record(.revision, title, at: result.capturedAt)
    }

    mutating func record(_ kind: Kind, _ title: String, at date: Date = Date()) {
        if kind == .exit || kind == .warning || kind == .replicaSetCreated {
            guard !entries.contains(where: { $0.round == round && $0.kind == kind && $0.at == date && $0.title == title })
            else { return }
        }
        sequence += 1
        entries.append(Entry(id: sequence, at: date, kind: kind, title: String(title.prefix(240)), round: round))
        // Evict by insertion order, even if cluster and local clocks disagree.
        if entries.count > Self.limit, let oldest = entries.indices.min(by: { entries[$0].id < entries[$1].id }) {
            entries.remove(at: oldest)
            truncated = true
        }
        entries.sort { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
    }

    var roundReport: String {
        var lines = ["### \(studioText("故障时间线")) · \(round)"]
        if truncated { lines.append(studioText("部分早期记录已省略。")) }
        for entry in entries where entry.round == round {
            lines.append("- \(entry.at.ISO8601Format()) · \(entry.source) · \(entry.title)")
        }
        return lines.joined(separator: "\n")
    }
}
