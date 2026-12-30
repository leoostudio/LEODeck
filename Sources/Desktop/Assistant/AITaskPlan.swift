import Foundation

/// A local material plan. No model output is trusted as a resource name, command or read permission.
struct AITaskPlan: Sendable, Identifiable {
    enum Intent: Equatable, Sendable {
        case knowledge, history, live, compare, diagnose

        enum Reference { case warning, log, error, container, selection }

        static func reference(in question: String) -> Reference? {
            let q = question.trimmed.lowercased()
            func matches(_ pattern: String) -> Bool { q.range(of: pattern, options: .regularExpression) != nil }
            guard matches(#"这|那|此|该|这些|所选|选中|上面|下面|这里|刚才|\b(?:this|that|those|these|here|above|selected|highlighted)\b"#) else { return nil }
            if matches(#"告警|警告|事件|\b(?:warnings?|alerts?|events?)\b"#) { return .warning }
            if matches(#"日志|\blogs?\b"#) { return .log }
            if matches(#"报错|错误|\berrors?\b"#) { return .error }
            if matches(#"容器|\bcontainers?\b"#) { return .container }
            return .selection
        }

        static func classify(_ question: String) -> Self {
            let q = question.trimmed.lowercased()
            func matches(_ pattern: String) -> Bool {
                q.range(of: pattern, options: .regularExpression) != nil
            }
            if matches(#"下一步|为什么|为何|根因|排查|原因|\b(?:next step|why|root cause|check first|troubleshoot)\b"#) {
                return .diagnose
            }
            // A question about live recovery takes precedence over a mention of an earlier incident.
            if matches(#"(?<!验证)(?<!核验)(?<!检查)(?:恢复|就绪|正常|健康|好了|能用|安全)了?[吗么没？?]|(?:现在|当前|此刻|最新|实时).{0,12}(?:恢复|就绪|正常|状态|健康|好转)|状态如何|状态怎样|什么状态|(?:可以|能否|能).{0,8}(?:上线|发布|切流|放量|恢复)|\b(?:live status|current status|(?:ready|healthy|recovered|resolved) now|is .{1,30} (?:ready|healthy|resolved)|can (?:we|i) (?:resume|deploy|release))\b|^(?:ready|healthy|resolved|好了)[?？。 ]*$"#) {
                return .live
            }
            if matches(#"对比|比较|差异|发布.{0,10}(?:改了|变化)|\b(?:compare|comparison|diff|what changed)\b"#) {
                return .compare
            }
            if matches(#"复盘|总结.{0,16}(?:排障|对话|历史|诊断|刚才)|原快照|历史快照|(?:解释|回顾).{0,8}(?:上次|上轮|之前|刚才)|\b(?:recap|summari[sz]e|historical snapshot|previous answer)\b"#) {
                return .history
            }
            // Only clear definition requests can leave the resource context.
            if reference(in: q) == nil,
               !matches(#"当前|日志|为什么|为何|状态|原因|[\r\n，,。；;]|\b(?:our|my|why|now|logs?|wrong|status|causing|issue|happening|failure|latest)\b"#),
               matches(#"^(?:请问|请)?(?:什么是|解释一下|介绍一下).{1,48}[?？]?$|^.{1,48}(?:是什么(?:意思|含义)?|的概念)[?？]?$|^(?:what (?:is|are) (?:an? )?.{1,48}|what does .{1,40} mean|define .{1,48})\??$"#) {
                return .knowledge
            }
            return .diagnose
        }
    }

    struct Selection: Sendable, Equatable {
        var events = true
        var relations = false
        var previousLog = false
        var exit: CrashExit?
    }

    let id = UUID()
    let intent: Intent
    let goal: String
    let selection: Selection
    let needsApproval: Bool
    let offerEvents: Bool
    let offerRelations: Bool
    let relationLabel: String?

    static func existingOnly(_ text: String) -> Bool {
        text.range(of: #"(?:只|仅)(?:分析|使用|用|看|依据|根据)(?:当前)?已有|\b(?:use|analyze|analyse) (?:only (?:the )?existing|(?:the )?existing (?:evidence|information|data) only)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Remove only delivery clauses. A second instruction such as “don't read logs”
    /// must still block local use of both the log and findings derived from it.
    private static let localLog = #"(?:不要|别|无需|不用|禁止|不再|不)(?:再)?(?:发送|发给|发出|传给|上传|外发|分享|附带|发)(?:给模型|给\s*AI)?(?:上次|当前|容器|原始|的|\s)*日志|(?:不要|别|禁止|不)(?:将|把)?(?:上次|当前|容器|原始|的|\s)*日志(?:发给|发送|上传|外发)|日志(?:不要|别|禁止|不)(?:发|上传|外发)|(?:只|仅)(?:在)?本机(?:分析|核对|查看|读取)?日志|日志(?:只|仅)(?:在)?本机|\b(?:do not|don't|never) (?:send|upload|share) (?:the )?(?:previous |current |raw )?logs?\b"#

    static func readExclusions(in question: String) -> Set<AIEvidence.Kind> {
        exclusions(in: question.replacingOccurrences(of: localLog, with: "", options: [.regularExpression, .caseInsensitive]))
    }

    /// Restrictions can narrow a grant, never enlarge it. The UI remains the authority for adding sources.
    static func exclusions(in question: String) -> Set<AIEvidence.Kind> {
        let q = question.lowercased()
        func matches(_ pattern: String) -> Bool { q.range(of: pattern, options: .regularExpression) != nil }
        var result = Set<AIEvidence.Kind>()
        if matches(#"(?:只|仅)(?:看|查|核对|使用)(?:当前|已有)?状态|\b(?:status only|only (?:read|check) status)\b"#) {
            return [.event, .log]
        }
        if matches(localLog.lowercased()) || matches(#"(?:不要|别|无需|不用|禁止|不再|不(?:读|查|看|发|附|采|使用)|跳过|排除|去掉|移除)[^，,。；;？?\n]{0,8}日志|日志(?:不要|别|禁止|不)(?:读|看|查)|\b(?:no|without|skip|exclude|remove|(?:do not|don't|never) (?:read|send)) (?:the )?(?:previous |current |raw )?logs?\b"#) {
            result.insert(.log)
        }
        if matches(#"(?:不要|别|无需|不用|禁止|不再|不(?:读|查|看|发|附|采|使用)|跳过|排除|去掉|移除)[^，,。；;？?\n]{0,8}(?:告警|事件)|\b(?:no|without|skip|exclude|remove|do not (?:read|send)|don't (?:read|send)) (?:the )?(?:events|warnings)\b"#) {
            result.insert(.event)
        }
        return result
    }

    init(question: String, scope: AIPodScope, snapshot: AIPodSnapshot?, excluded: Set<AIEvidence.Kind>,
         latest: AIDiagnosisTurn? = nil, refreshRequired: Bool = false, pageFocus: AIPageFocus? = nil) {
        let intent = Intent.classify(question)
        self.intent = intent
        let q = question.lowercased()
        func matches(_ pattern: String) -> Bool { q.range(of: pattern, options: .regularExpression) != nil }
        let diagnose = (intent == .diagnose || intent == .compare) && scope.mode == .resource
        let excluded = excluded.union(Self.exclusions(in: question))
        let focused = Self.existingOnly(question) || matches(#"(?:只|仅)(?:看|查|核对|使用)(?:当前|已有)?状态|\b(?:status only|only (?:read|check) status)\b"#)
        let selectedWarning = pageFocus?.warningUID
        let selectedLog = pageFocus?.isLogSelection == true
        let events = diagnose && !focused && !selectedLog && !excluded.contains(.event) &&
            (intent != .compare || matches(#"告警|事件|\b(?:warnings?|events?)\b"#))
        let relations = diagnose && !focused && selectedWarning == nil && !scope.isPod && !excluded.contains(.status) &&
            !matches(#"(?:别|不要|无需|不用|不).{0,6}关联|\b(?:no|without|skip) related\b"#)
        let exit = snapshot?.failure
        let logCandidate = diagnose && !focused && !selectedLog && selectedWarning == nil && scope.isPod && !excluded.contains(.log) &&
            (pageFocus?.container == nil || pageFocus?.container == exit?.container) &&
            exit?.previous != nil && exit?.pod == scope.pod &&
            snapshot?.hasMatchingLog(.previousLog) != true &&
            ((exit?.kind == .crash && intent == .diagnose) || matches(#"日志|\blogs?\b"#))
        let missingSelection = selectedWarning.map { uid in
            snapshot?.evidence.contains(where: { $0.eventUID == uid }) != true
        } ?? false
        var offerEvents = events && (refreshRequired || snapshot?.collectedEvents != true || missingSelection)
        var offerRelations = relations && (refreshRequired || snapshot?.collectedRelations != true)
        var offerLog = logCandidate
        if let latest {
            // Request only missing, allowlisted sources. A missingInformation string never selects a target.
            let checks = Set(latest.diagnosis.checks ?? [])
            let missing = latest.diagnosis.missingInformation?.lowercased() ?? ""
            offerEvents = offerEvents && (checks.contains("events") || missing.contains("事件") ||
                                            missing.contains("告警") || missing.contains("event"))
            offerRelations = offerRelations && !missing.isEmpty
            offerLog = offerLog && (checks.contains("previousLog") || missing.contains("日志") || missing.contains("log"))
        }
        self.offerEvents = offerEvents
        self.offerRelations = offerRelations
        self.selection = Selection(events: offerEvents || (events && snapshot?.collectedEvents == true),
                                   relations: offerRelations || (relations && snapshot?.collectedRelations == true),
                                   exit: offerLog ? exit : nil)
        needsApproval = offerEvents || offerRelations || offerLog
        relationLabel = selection.relations ? Self.relationLabel(scope.pod.kind) : nil
        goal = switch intent {
        case .knowledge: studioText("解释概念，不附加集群数据")
        case .history: studioText("回顾已有诊断")
        case .live: studioText("核对最新状态")
        case .compare: studioText("核对变更前后的差异")
        case .diagnose:
            if offerLog { studioText("定位上次容器退出的原因") }
            else if scope.isPod && exit?.kind == .image { studioText("核对镜像拉取失败的原因") }
            else if scope.isPod && exit?.kind == .memory { studioText("核对内存限制和退出记录") }
            else if scope.mode == .cluster { studioText("核对集群异常") }
            else { studioText("定位异常原因") }
        }
    }

    private static func relationLabel(_ kind: DesktopResourceKind) -> String {
        switch kind {
        case .services: studioText("EndpointSlice 就绪数量")
        case .ingresses: studioText("后端 Service 端口匹配数量")
        case .deployments: studioText("关联 ReplicaSet 和 Pod 状态汇总")
        case .cronjobs: studioText("关联 Job 状态汇总")
        default: studioText("关联 Pod 状态汇总")
        }
    }

    /// Reuse existing bounded readers. In particular a grant for one exit must never follow another restart.
    static func collect(_ scope: AIPodScope, selection: Selection, log: AILogEvidence?, metric: DesktopPodMetric?,
                        revisionEvidence: AIEvidence?, strict: Bool, preferredUID: String? = nil) async throws
        -> (snapshot: AIPodSnapshot, log: AILogEvidence?) {
        try Task.checkCancellation()
        guard scope.mode == .resource, scope.pod.uid?.isEmpty == false,
              scope.pod.kind.clusterScoped || scope.workspaceNamespace.contains(scope.pod.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        if !scope.isPod {
            guard !selection.previousLog else { throw ResourceMutationFailure.targetChanged }
            let snapshot = try await AIResourceDiagnosis.read(scope, includeEvents: selection.events,
                                                              includeRelations: selection.relations, preferredUID: preferredUID)
            return (snapshot, nil)
        }
        var attached = log
        var missingLog: AIToolObservation?
        if selection.previousLog {
            guard let exit = selection.exit, exit.pod == scope.pod, exit.previous != nil else {
                throw ResourceMutationFailure.targetChanged
            }
            do {
                attached = try await CrashReader.previousLog(scope, exit: exit, strict: strict)
            } catch let error as ResourceMutationFailure {
                throw error
            } catch {
                try Task.checkCancellation()
                attached = nil
                missingLog = .init(outcome: .failure(error), capturedAt: .now)
            }
        }
        try Task.checkCancellation()
        var snapshot = try await AIPodSnapshot.read(scope, log: attached, metric: metric,
                                                    revisionEvidence: revisionEvidence, includeEvents: selection.events,
                                                    preferredUID: preferredUID)
        if selection.previousLog && snapshot.failure != selection.exit { throw ResourceMutationFailure.conflict }
        if let missingLog {
            snapshot.recordUnavailable(.previousLog, outcome: missingLog.outcome, at: missingLog.capturedAt)
        }
        return (snapshot, attached)
    }
}
