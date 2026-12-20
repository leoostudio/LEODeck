import Foundation

/// Each branch gets a value copy. Records contain only trusted identifiers, dates and closed
/// choices. A navigation is never evidence of a positive or negative diagnosis.
struct AIVerificationLedger: Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case hypothesis, nextStep, recovery, observation

        func values(_ diagnosis: AIDiagnosis) -> [String] {
            switch self {
            case .hypothesis: diagnosis.hypotheses?.map(\.text) ?? []
            case .nextStep: diagnosis.nextSteps
            case .recovery: diagnosis.recoveryChecks ?? []
            case .observation: diagnosis.observations?.map(\.text) ?? []
            }
        }

        var title: String {
            switch self {
            case .hypothesis: studioText("待核验假设")
            case .nextStep: studioText("建议")
            case .recovery: studioText("恢复检查")
            case .observation: studioText("AI 观察")
            }
        }
    }

    struct Key: Hashable, Sendable {
        let turnID: UUID
        let kind: Kind
        let index: Int

        func text(in turn: AIDiagnosisTurn) -> String? {
            guard turnID == turn.id else { return nil }
            let values = kind.values(turn.diagnosis)
            guard values.indices.contains(index) else { return nil }
            return values[index]
        }
    }

    enum Verdict: String, CaseIterable, Sendable {
        case supported, refuted, insufficient

        var title: String {
            switch self {
            case .supported: studioText("已支持")
            case .refuted: studioText("已推翻")
            case .insufficient: studioText("仍缺证据")
            }
        }

        var symbol: String {
            switch self {
            case .supported: "checkmark.circle"
            case .refuted: "xmark.circle"
            case .insufficient: "questionmark.circle"
            }
        }
    }

    /// Used only for suggesting one of two read-only destinations. Never execute or export
    /// model text, use it to authorize a navigation or make it a verified fact.
    enum Topic: Sendable {
        case probe, image, resources, scheduling, storage, termination, events, status

        init(_ text: String) {
            let value = text.lowercased()
            func has(_ words: String...) -> Bool { words.contains { value.contains($0) } }
            if has("探针", "probe", "readiness", "liveness", "unhealthy") { self = .probe }
            else if has("镜像", "image", "pull") { self = .image }
            else if has("oom", "memory", "cpu", "limit", "内存", "资源限制") { self = .resources }
            else if has("调度", "schedul", "node", "节点") { self = .scheduling }
            else if has("卷", "挂载", "mount", "pvc", "volume") { self = .storage }
            else if has("退出", "终止", "重启", "restart", "exit", "crash", "terminat") { self = .termination }
            else if has("事件", "告警", "event", "warning") { self = .events }
            else { self = .status }
        }

        var target: PodCheck {
            switch self {
            case .resources, .termination, .status: .resources
            case .probe, .image, .scheduling, .storage, .events: .events
            }
        }

        var title: String {
            switch self {
            case .probe: studioText("探针异常事件")
            case .image: studioText("镜像拉取事件")
            case .resources: studioText("容器资源与限制")
            case .scheduling: studioText("调度事件")
            case .storage: studioText("卷挂载事件")
            case .termination: studioText("容器退出与重启")
            case .events: studioText("Pod 警告事件")
            case .status: studioText("容器状态")
            }
        }
    }

    struct Record: Sendable, Equatable {
        let id = UUID()
        let check: PodCheck
        let revision: Int
        let capturedAt: Date
        let openedAt: Date
        let summary: String
        fileprivate(set) var verdict: Verdict?
        fileprivate(set) var checkedAt: Date?
    }

    private(set) var records: [Key: Record] = [:]

    mutating func opened(_ key: Key, check: PodCheck, revision: Int, capturedAt: Date, summary: String = "", at now: Date = Date()) {
        guard key.index >= 0, revision > 0, check == .events || check == .resources,
              (0..<30).contains(now.timeIntervalSince(capturedAt)) else { return }
        records[key] = Record(check: check, revision: revision, capturedAt: capturedAt, openedAt: now, summary: summary)
    }

    @discardableResult
    mutating func record(_ verdict: Verdict, for key: Key, opened id: UUID, at now: Date = Date()) -> Bool {
        guard var record = records[key], record.id == id, now >= record.openedAt,
              now >= (record.checkedAt ?? record.openedAt) else { return false }
        record.verdict = verdict
        record.checkedAt = now
        records[key] = record
        return true
    }

    mutating func retain(_ ids: Set<UUID>) {
        records = records.filter { ids.contains($0.key.turnID) }
    }

    struct Item: Identifiable {
        let id: Key
        let number: Int
        let revision: Int
        let capturedAt: Date
        let text: String
        let record: Record?
        var topic: Topic { Topic(text) }
        var unresolved: Bool { record?.verdict == nil || record?.verdict == .insufficient }
        var reference: String {
            "#\(number) · V\(revision) · " + id.kind.title + " \(id.index + 1)"
        }
    }

    /// No independent text cache. Every read re-applies source eligibility, including any
    /// transitive revocations, to just the current branch's actual turns.
    func checklist(turns: [AIDiagnosisTurn], omitted: Set<UUID>, policy: AIPrivacyPolicy,
                   customKeys: String, expired: Bool) -> [Item] {
        guard !expired else { return [] }
        return turns.reversed().flatMap { turn -> [Item] in
            guard turn.allowedForMemory, !turn.relatedEvidence, !omitted.contains(turn.id),
                  turn.sources.isDisjoint(with: omitted), turn.privacy == policy, turn.customKeys == customKeys else { return [] }
            var items = [Item]()
            for kind in Kind.allCases {
                for (index, text) in kind.values(turn.diagnosis).enumerated() {
                    let key = Key(turnID: turn.id, kind: kind, index: index)
                    guard kind != .observation || records[key] != nil else { continue }
                    items.append(Item(id: key, number: turn.number, revision: turn.revision,
                                      capturedAt: turn.input.capturedAt, text: text, record: records[key]))
                }
            }
            return items
        }
    }

    struct Facts: Equatable {
        let revision: Int
        let capturedAt: Date
        let restarts: Int?
        let warningCount: Int?
    }

    /// Separate from the technical trace. Emit only native counters, observations of
    /// operator checks, source indexes and suggested UI destinations. No free text.
    static func handoff(items: [Item], facts: Facts?) -> String {
        var confirmed = [String]()
        var pending = [String]()
        if let facts {
            let stamp = "V\(facts.revision) · " + facts.capturedAt.ISO8601Format()
            if let count = facts.restarts { confirmed.append(stamp + " · " + studioText("Pod 重启计数 \(count)")) }
            if let count = facts.warningCount { confirmed.append(stamp + " · " + studioText("警告事件 \(count) 条")) }
        }
        for item in items {
            if item.record?.verdict == .refuted { continue }
            let origin = item.reference + " · " + item.capturedAt.ISO8601Format()
            let topic = item.topic
            var row = origin + " · " + topic.title
            if let record = item.record, let checked = record.checkedAt, let verdict = record.verdict {
                row += " · " + studioText("人工核对") + " · " + verdict.title
                row += " · \(record.check.title) · V\(record.revision) · " + record.capturedAt.ISO8601Format()
                row += " · " + studioText("核对时间") + " " + checked.ISO8601Format()
            }
            if item.record?.verdict == .supported { confirmed.append(row) }
            else { pending.append(row + " → " + topic.target.title) }
        }
        func section(_ title: String, _ lines: [String]) -> String {
            let rows = lines.isEmpty ? [studioText("暂无记录")] : lines
            return "## " + title + "\n\n" + rows.map { "- " + $0 }.joined(separator: "\n")
        }
        return ["# " + studioText("Pod 排障交接"),
                studioText("仅记录采集时的事实和人工核对结果。请重新核对当前状态。"),
                section(studioText("已确认事实与人工核对记录"), confirmed),
                section(studioText("未核验项与只读下一步"), pending)]
            .joined(separator: "\n\n") + "\n"
    }
}
