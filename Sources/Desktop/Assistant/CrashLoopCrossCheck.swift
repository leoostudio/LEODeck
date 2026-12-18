import Foundation

/// Cross-check only the masked evidence that survived selection and the request size limit.
/// The local exit and log metadata bind the sample. They cannot supply missing fields.
struct CrashLoopCrossCheck: Sendable {
    enum Kind: String, Sendable {
        case observation, hypothesis, summary

        var label: String {
            switch self {
            case .observation: studioText("AI 观察")
            case .hypothesis: studioText("AI 推测")
            case .summary: studioText("AI 摘要")
            }
        }
    }

    enum Verdict: CaseIterable, Sendable {
        case supported, conflict, insufficient, stale

        var label: String {
            switch self {
            case .supported: studioText("有证据支持")
            case .conflict: studioText("存在冲突")
            case .insufficient: studioText("证据不足")
            case .stale: studioText("快照过期")
            }
        }
    }

    struct Item: Identifiable, Sendable {
        let kind: Kind
        let index: Int
        let text: String
        let evidenceIDs: [String]
        let verdict: Verdict
        let reason: String
        var id: String { "\(kind.rawValue)-\(index)" }
    }

    let items: [Item]
    var report: String {
        Verdict.allCases.map { verdict in
            "\(verdict.label) \(items.filter { $0.verdict == verdict }.count)"
        }.joined(separator: " · ")
    }

    init(turn: AIDiagnosisTurn, exit: CrashExit, stale: Bool, now: Date = Date(),
         containerAlias: String? = nil, eventTimes: [String: Date] = [:]) {
        let diagnosis = turn.diagnosis
        let input = turn.input
        let age = now.timeIntervalSince(input.capturedAt)
        let expired = stale || turn.historical || age < 0 || age >= 30
            || (input.pod != exit.pod.name && !(turn.privacy.strict && input.pod == "[RESOURCE]"))
            || (input.namespace != exit.pod.namespace && !(turn.privacy.strict && input.namespace == "[NAMESPACE]"))
        let sent = Dictionary(grouping: input.evidence, by: \.id)
        let container = turn.privacy.strict ? containerAlias : exit.container
        func make(_ finding: AIDiagnosis.Finding, kind: Kind, index: Int) -> Item {
            let ids = finding.evidenceIDs
            let result: (Verdict, String)
            if expired {
                result = (.stale, studioText("历史或已变更的快照，请刷新后重新分析。"))
            } else if ids.isEmpty || Set(ids).count != ids.count ||
                        !ids.allSatisfy({ diagnosis.evidenceIDs.contains($0) && sent[$0]?.count == 1 }) {
                result = (.insufficient, studioText("引用与本次发送的证据不匹配。"))
            } else {
                result = Self.check(finding.text, ids: ids, turn: turn, exit: exit, container: container,
                                    eventTimes: eventTimes, now: now)
            }
            let caution = kind == .hypothesis && result.0 == .supported ? " " + studioText("仅支持推测，尚未确认根因。") : ""
            return Item(kind: kind, index: index, text: finding.text, evidenceIDs: ids,
                        verdict: result.0, reason: result.1 + caution)
        }
        let observations = (diagnosis.observations ?? []).enumerated().map { make($1, kind: .observation, index: $0) }
        let hypotheses = (diagnosis.hypotheses ?? []).enumerated().map { make($1, kind: .hypothesis, index: $0) }
        let summary = make(.init(text: diagnosis.summary, evidenceIDs: diagnosis.evidenceIDs), kind: .summary, index: 0)
        items = [summary] + observations + hypotheses
    }

    private static func check(_ text: String, ids: [String], turn: AIDiagnosisTurn, exit: CrashExit,
                              container: String?, eventTimes: [String: Date], now: Date) -> (Verdict, String) {
        let cited = turn.input.evidence.filter { ids.contains($0.id) }
        let unknown = (Verdict.insufficient, studioText("无法逐项核实此表述，请对照原始引用。"))
        guard !text.contains(where: \.isNewline) else { return unknown }
        if let claim = StatusClaim(text) {
            guard let status = cited.first(where: { $0.id == "S1" && $0.kind == .status }),
                  let container else { return (.insufficient, studioText("需引用目标容器的 S1 状态记录。")) }
            return claim.compare(status, exit: exit, container: container)
        }
        if let variable = CrashLoopEvidence.missingVariables(in: text).first {
            guard let source = cited.first(where: { $0.id == "L1" && $0.kind == .log }),
                  let log = turn.log, log.previous, let previous = log.exit else {
                return (.insufficient, studioText("需引用已核实退出实例的上次日志 L1。"))
            }
            guard log.container == exit.container, previous == exit.previous, log.capturedAt == turn.input.logCapturedAt else {
                return (.stale, studioText("L1 不属于本次退出实例，请重新采集。"))
            }
            guard CrashLoopEvidence.missingVariables(in: source.text).contains(variable) else {
                return (.insufficient, studioText("发送的 L1 片段没有同名变量缺失的明确报错。"))
            }
            return (.supported, studioText("上次日志 L1 明确报告同名变量缺失，未核实配置来源。"))
        }
        // E numbers are assigned in request order. They do not encode a local rule or container.
        if let reason = fields(text, Grammar.event)?.first {
            let events = cited.filter {
                $0.kind == .event && $0.id.hasPrefix("E") && Int($0.id.dropFirst()) != nil &&
                $0.title.caseInsensitiveCompare(reason) == .orderedSame
            }
            guard let finished = DesktopCronJobTiming.timestamp(exit.finished), events.contains(where: { event in
                // A missing structured timestamp must not be replaced by a date in the message body.
                guard let observed = eventTimes[event.id],
                      observed.ISO8601Format() == event.text.components(separatedBy: " · ").first
                else { return false }
                return (-120...15).contains(observed.timeIntervalSince(finished))
            }) else { return (.insufficient, studioText("引用的事件中未找到退出时间附近的同类告警。")) }
            return (.supported, studioText("该 Pod 在退出时间附近有同类告警，无法据此判定容器或根因。"))
        }
        if let revision = cited.first(where: { $0.id == "R1" && $0.kind == .status }) {
            guard let requested = readiness(text) else {
                return (.insufficient, studioText("R1 仅含修订归属与就绪数，无法证明配置变更或因果关系。"))
            }
            guard let date = DesktopCronJobTiming.timestamp(revision.title.components(separatedBy: " · ").last),
                  (0..<30).contains(now.timeIntervalSince(date)) else {
                return (.stale, studioText("请重新对比修订后再核对 R1。"))
            }
            let matches = revision.text.components(separatedBy: "\n").compactMap(readiness).filter { $0[0] == requested[0] }
            guard matches.count == 1 else { return unknown }
            return matches[0] == requested
                ? (.supported, studioText("与 R1 中该修订的就绪数一致。"))
                : (.conflict, studioText("与 R1 中该修订的就绪数不符。"))
        }
        return unknown
    }

    // Match entire affirmative statements only. A code embedded in speculation, a negation,
    // another container's diagnosis or a multi-part sentence cannot verify that sentence.
    private enum Grammar {
        static func exact(_ pattern: String) -> NSRegularExpression {
            try! NSRegularExpression(pattern: "^(?:" + pattern + ")[.。]?$", options: .caseInsensitive)
        }
        static let event = exact(#"(?:Pod\h*出现\h*)?(BackOff|Unhealthy)\h*(?:event|事件|告警)"#)
        static let ready = exact(#"(?:修订|Revision)\h*([0-9]+)\h*(?:·\h*)?(?:就绪|Ready)\h*([0-9]+)/([0-9]+)"#)
        static let code = exact(#"(?:上次退出码|退出码|(?:last )?exit code)\h*(?:[:：=]|为|is)?\h*(-?[0-9]+)"#)
        static let restarts = exact(#"重启\h*([0-9]+)\h*次|([0-9]+)\h+restarts?"#)
        static let reason = exact(#"(?:最近终止原因|Latest termination reason)\h*[:：]?\h*(Error|Completed|OOMKilled|ContainerCannotRun|StartError)|(OOMKilled)"#)
        static let state = exact(#"(?:容器处于\h*|Container in )?CrashLoopBackOff"#)
    }

    private static func fields(_ text: String, _ regex: NSRegularExpression) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }

    private static func readiness(_ text: String) -> [String]? {
        fields(text, Grammar.ready)
    }

    private enum StatusClaim {
        case code(String), restarts(String), reason(String), state

        init?(_ text: String) {
            if let code = fields(text, Grammar.code)?.first {
                self = .code(code)
            } else if let count = fields(text, Grammar.restarts)?.first {
                self = .restarts(count)
            } else if let reason = fields(text, Grammar.reason)?.first {
                self = .reason(reason)
            } else if fields(text, Grammar.state) != nil {
                self = .state
            } else {
                return nil
            }
        }

        func compare(_ status: AIEvidence, exit: CrashExit, container: String) -> (Verdict, String) {
            let rows = status.text.components(separatedBy: "\n").map { $0.components(separatedBy: " · ") }
                .filter { $0.first == container && $0.count >= 4 && $0[2] == "Waiting" }
            let missing = (Verdict.insufficient, studioText("S1 缺少目标容器的对应字段。"))
            guard rows.count == 1, let row = rows.first else { return missing }
            let restarts = ["重启 \(exit.restarts) 次", "\(exit.restarts) restarts"]
            guard row[3] == exit.status, row.contains(where: restarts.contains),
                  let time = DesktopCronJobTiming.timestamp(exit.finished), row.contains(time.ISO8601Format()) else {
                return (.stale, studioText("S1 与目标退出实例不匹配，请刷新。"))
            }
            let agrees: Bool
            switch self {
            case .code(let value):
                guard let code = exit.code, row.contains("退出码 \(code)") || row.contains("Exit code \(code)") else { return missing }
                guard let claimed = Int(value) else { return missing }
                guard claimed == code else {
                    return (.conflict, studioText("S1 记录的上次退出码为 \(code)，请核对目标容器。"))
                }
                agrees = true
            case .restarts(let count):
                guard let claimed = Int(count) else { return missing }
                guard claimed == exit.restarts else {
                    return (.conflict, studioText("S1 记录的重启次数为 \(exit.restarts)，请核对采集时间。"))
                }
                agrees = true
            case .reason(let reason):
                guard let actual = exit.reason,
                      row.contains("最近终止原因 \(actual)") || row.contains("Latest termination reason \(actual)") else { return missing }
                agrees = actual.caseInsensitiveCompare(reason) == .orderedSame
            case .state:
                agrees = exit.status == "CrashLoopBackOff"
            }
            return agrees
                ? (.supported, studioText("与 S1 中目标容器的字段一致。"))
                : (.conflict, studioText("与 S1 中目标容器的字段冲突，请先核对退出记录。"))
        }
    }
}
