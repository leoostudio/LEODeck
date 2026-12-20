import Foundation

extension DesktopAIAssistant {
    enum OpenResult: Equatable {
        case created, restored, capacity, unavailable
        var opened: Bool { self == .created || self == .restored }
    }

    var failures: [AIConversationAttempt] { current.failures }
    var detachedLog: AILogEvidence? { current.detachedLog }
    var oneShot: Bool {
        get { current.oneShot }
        set {
            if newValue { current.locked = false }
            current.oneShot = newValue
        }
    }

    func restoreDetachedLog() {
        guard let scope, let detachedLog, phase == .idle, !expired else { return }
        _ = open(scope, log: detachedLog)
    }

    func discardDetachedLog() { current.detachedLog = nil }

    func discardFailure(_ id: UUID) {
        guard let failure = failures.first(where: { $0.id == id }) else { return }
        current.failures.removeAll { $0.id == id }
        if current.retry?.id == id { current.retry = nil }
        if current.recoverySource?.id == id { current.recoverySource = nil }
        if current.restoredQuestion == failure.turnID {
            current.question = ""
            current.restoredQuestion = nil
        }
    }

    /// Rebuild a draft using only the redacted question. A separate branch protects the
    /// operator's next draft. No recovery action invokes a model or restores removed evidence.
    func recoverFailure(_ id: UUID, refresh: Bool = false, historical: Bool = false) {
        guard let scope, !expired, phase == .idle, let failure = failures.first(where: { $0.id == id }),
              failure.preview.policy == policy, failure.keys == customKeys else { return }
        let source = current
        if historical && source.snapshot?.capturedAt != failure.preview.input.capturedAt {
            source.issue = studioText("原快照已变化，请更新证据并重新预览。")
            return
        }
        if !question.isEmpty && source.restoredQuestion != failure.turnID {
            guard create(scope) else { return }
            current.parent = source.id
            current.parentTurn = source.turns.last?.number
            current.clusterSummary = source.clusterSummary
            current.snapshot = source.snapshot
            current.revision = source.revision
            current.log = source.log
            current.revisionEvidence = source.revisionEvidence
            current.revisionCapturedAt = source.revisionCapturedAt
            current.excluded = source.excluded
            if let snapshot { current.timeline.snapshot(snapshot.capturedAt, revision: current.revision) }
            // A new session starts with no implicit authorization to import old answers.
            current.includeHistory = false
        } else {
            current.includeHistory = !failure.preview.plan.included.isEmpty
            current.reference = failure.preview.plan.reference
        }
        current.excluded.formUnion(failure.excluded)
        current.question = failure.preview.input.question
        current.remember = failure.preview.plan.remember
        current.reviewDraft = true
        current.recoverySource = failure
        current.oneShot = historical
        current.locked = false
        current.page = .conversation
        current.issue = nil
        if refresh || snapshot == nil { self.refresh() }
    }

    /// Compare against the frozen request even after a refresh or service change.
    func recoveryNotices(for preview: AIRequestPreview) -> [String] {
        guard let previous = current.recoverySource?.preview else { return [] }
        var notices = [String]()
        if previous.configuration != preview.configuration { notices.append(studioText("接入服务或模型已变化。")) }
        if previous.input.capturedAt != preview.input.capturedAt { notices.append(studioText("已重新采集资源快照。")) }
        if previous.input.evidence != preview.input.evidence || previous.input.logCapturedAt != preview.input.logCapturedAt {
            notices.append(studioText("本次附加证据已变化，请核对后再发送。"))
        }
        if previous.plan.included != preview.plan.included { notices.append(studioText("本次引用的问答已变化。")) }
        return notices
    }

    /// IDs referenced by another live branch survive body eviction. Unreachable IDs cannot
    /// be revoked by another branch and can be pruned without retaining any prompt content.
    func pruneAncestry() {
        var reachable = Set(sessions.flatMap { $0.turns.map(\.id) })
        for state in sessions { reachable.formUnion(state.omitted) }
        for state in sessions {
            for index in state.turns.indices where !state.turns[index].sources.isSubset(of: reachable) {
                state.turns[index].sources.formIntersection(reachable)
            }
            state.verification.retain(Set(state.turns.map(\.id)))
        }
    }

    /// The model cannot establish live readiness from old evidence. Keep the historical
    /// explanation but replace direct operational assurances in any response field.
    static func historicalText(_ text: String) -> String {
        let assurance = #"(?:现在|当前|已经|现已|已).{0,10}(?:恢复|就绪|解除|正常|健康)|可以.{0,5}(?:恢复流量|发布|上线|切流|放量)|\b(?:is|are|has|have) (?:now |already |fully )?(?:recovered|ready|healthy|resolved|safe)\b|\b(?:safe to|can now|you can|go ahead and) (?:resume|deploy|release|restore|roll out|route)\b"#
        guard text.range(of: assurance, options: [.regularExpression, .caseInsensitive]) != nil else { return text }
        return studioText("历史快照不能确认当前状态或操作安全性。")
    }

    static func requiresLiveEvidence(_ question: String) -> Bool {
        let terms = #"(现在.{0,12}(恢复|正常|健康|就绪)|当前.{0,12}(恢复|正常|健康|就绪)|此刻|最新状态|实时状态|恢复流量|恢复服务|解除故障|故障.{0,8}解除|(?:可以|能否|能).{0,6}(?:上线|发布|切流|放量|恢复)|(?<!验证)(?<!核验)(?<!检查)(?:恢复|好了|就绪|正常|能用|安全)了?[吗么没？?]|\b(?:recovered|healthy|ready|resolved|safe) now\b|\blive status\b|\b(?:resume|restore|shift|route|send) (?:the )?traffic\b|\b(?:can|should|may) (?:we|i) (?:deploy|release|resume|roll out)\b|\b(?:is|has|are) .{0,30}\b(?:recovered|ready|healthy|resolved|safe)\b)"#
        return question.range(of: terms, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
