import Foundation

enum AIMessageMode: Equatable, CaseIterable { case supplement, redirect, next }

struct AILocalAnswer: Identifiable {
    let id = UUID()
    let date = Date()
    let question: String
    let summary: String
    var isSupplement = false
}

/// Unsent messages live only in their original session. Never persist drafts in the timeline.
struct AIQueuedMessage: Identifiable {
    let id = UUID()
    let text: String
    let mode: AIMessageMode
    let configuration: AIProviderConfiguration?
    let client: (any AIModelClient)?
    let history: Bool
    let remember: Bool
    var pageFocus: AIPageFocus?
}

struct AIWorkRequest {
    let id = UUID()
    var text: String
    let configuration: AIProviderConfiguration?
    let client: (any AIModelClient)?
    let policy: AIPrivacyPolicy
    let keys: String
    let reference: UUID?
    let itemID: String?
    let history: Bool
    let remember: Bool
    var historical: Bool
    var knowledge = false
    var standaloneSnapshot: AIPodSnapshot?
    var pageFocus: AIPageFocus?
    // A cached observation is never a grant. Recheck borrowed permissions after queueing.
    var grant: AITaskPlan.Selection?
    var reusedReads = Set<AIDecisionAction>()
    var reusedSend = false
    var review = false
    var forceReview = false
    var planned = false
    var refreshes = 0
    // A preflight refresh is another attempt at the same question.
    var retryIdentity: (turnID: UUID, ordinal: Int)?
    var originalDraft: String?
    var restoredText: String {
        if let originalDraft, originalDraft.trimmed == text { return originalDraft }
        return text
    }
    var primaryOnly: Bool { Self.primaryOnly(text) }
    static func primaryOnly(_ text: String) -> Bool {
        text.range(of: #"(?:只|仅)(?:看|查|核对|使用)(?:当前|已有)?状态|(?:别|不要|无需|不用|不).{0,6}关联|\b(?:status only|only (?:read|check) status|(?:no|without|skip) related)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }
    var hasCollected = false
}

extension AIConversationSession {
    var taskPresentation: [UUID?] {
        [submission?.id, taskPlan?.id, approval?.id, queue.last?.id, localAnswers.last?.id, investigation?.id, investigation?.approvalID]
    }

    func releaseSubmission(restore: Bool) {
        if restore { clearGoalGrants() }
        if restore, let work = submission {
            if question.isEmpty {
                question = work.restoredText
                reference = work.reference
                itemID = work.itemID
                includeHistory = work.history
                remember = work.remember
            } else {
                queue.insert(.init(text: work.restoredText, mode: .next, configuration: work.configuration,
                                   client: work.client, history: work.history, remember: work.remember,
                                   pageFocus: work.pageFocus), at: 0)
            }
        }
        submission = nil
        taskPlan = nil
        approval = nil
        messageMode = .supplement
    }
}

extension DesktopAIAssistant {
    /// Accept first, then resolve the evidence required to answer. A frozen model invocation
    /// is never mutated in place, even if a provider supports streaming.
    func submit(_ configuration: AIProviderConfiguration?, mode: AIMessageMode, client: (any AIModelClient)? = nil,
                reviewTarget: Bool = false) {
        let state = current
        guard isEnabled, scope != nil, !expired, failedTarget == nil, !question.trimmed.isEmpty, !questionTooLong else { return }
        let text = question.trimmed
        let revoked = AITaskPlan.exclusions(in: text)
        let narrower = !revoked.isEmpty || AIWorkRequest.primaryOnly(text) || AITaskPlan.existingOnly(text)
        state.messageMode = .supplement
        state.issue = nil
        if mode == .supplement, let run = state.investigation, run.active, narrower,
           !(run.localLogOnly && revoked == [.log] && AITaskPlan.readExclusions(in: text).isEmpty &&
             !AIWorkRequest.primaryOnly(text) && !AITaskPlan.existingOnly(text)) {
            state.cancel()
            state.issue = studioText("读取范围已更改，调查已停止。")
            return
        }
        if mode == .supplement, let run = state.investigation, run.active, run.calls == 0 {
            supplementInvestigation(text)
            return
        }
        if mode == .supplement, let pending = state.pending,
           pending.stage == .checking || pending.stage == .preparing {
            let textWithContext = pending.preview.input.question + "\n" + text
            guard textWithContext.utf8.count <= 2048 else {
                state.issue = studioText("问题太长，请缩短后再发送。")
                return
            }
            state.cancel()
            state.remember = pending.preview.plan.remember
            state.includeHistory = !pending.preview.plan.included.isEmpty
            beginSubmission(textWithContext, configuration: configuration, client: client,
                            review: true, consumeDraft: true)
            return
        }
        if mode == .redirect {
            let invoked = state.pending.map { $0.stage.rawValue >= AIConversationAttempt.Stage.waiting.rawValue } == true
            state.cancel(allowRetry: true)
            state.releaseSubmission(restore: false)
            state.reference = nil
            state.itemID = nil
            state.oneShot = false
            state.locked = false
            state.includeHistory = false
            state.reviewDraft = invoked
        } else if mode == .supplement, var work = state.submission {
            let combined = work.text + "\n" + text
            guard combined.utf8.count <= 2048 else {
                state.issue = studioText("问题太长，请缩短后再发送。")
                return
            }
            work.text = combined
            // Classify the combined question when the current read completes. A new
            // diagnosis may require different sources than an initial status check.
            work.planned = false
            work.review = true
            work.forceReview = true
            work.reusedSend = false
            if narrower {
                work.grant = nil
                work.reusedReads = []
            }
            state.question = ""
            state.approval = nil
            state.taskPlan = nil
            state.submission = work
            if state.phase == .collecting {
                if !narrower { return }
                state.cancel()
            }
            advanceSubmission()
            return
        } else if state.phase != .idle || state.hasTask || !state.queue.isEmpty {
            guard state.queue.count < 100 else {
                state.issue = studioText("待处理消息已满。请先处理或撤回一条，草稿已保留。")
                return
            }
            state.queue.append(.init(text: text, mode: mode, configuration: configuration, client: client,
                                     history: state.includeHistory, remember: state.remember,
                                     pageFocus: resolvedPageFocus(for: text)))
            state.question = ""
            if narrower && mode == .supplement && phase == .sending { replan() }
            else if state.phase == .idle && !state.hasTask { processQueue() }
            return
        }
        beginSubmission(text, configuration: configuration, client: client, review: reviewTarget || mode == .redirect,
                        consumeDraft: true)
    }

    private func beginSubmission(_ text: String, configuration: AIProviderConfiguration?,
                                 client: (any AIModelClient)?, review: Bool, consumeDraft: Bool,
                                 materialPlan: AITaskPlan? = nil, queued: AIQueuedMessage? = nil) {
        let state = current
        state.investigation = nil
        state.clearGoalGrants()
        let item = state.itemID
        let restored = state.restoredQuestion
        var work = AIWorkRequest(text: text, configuration: configuration, client: client,
            policy: policy, keys: customKeys, reference: state.reference, itemID: item,
            history: queued?.history ?? state.includeHistory, remember: queued?.remember ?? state.remember,
            historical: historicalMode, review: review, forceReview: review)
        work.pageFocus = queued == nil ? resolvedPageFocus(for: text) : queued?.pageFocus
        if materialPlan == nil {
            state.supplementCount = 0
            state.declinedMaterials = false
        } else { work.planned = true }
        if consumeDraft {
            // Only restore whitespace when the original submission has not been supplemented.
            if state.question != text && state.question.trimmed == text { work.originalDraft = state.question }
            state.question = ""
            state.restoredQuestion = restored
        }
        state.submission = work
        state.taskPlan = nil
        state.page = .conversation
        state.issue = nil
        if let materialPlan { requestMaterials(materialPlan) }
        else { advanceSubmission() }
    }

    func withdraw(_ id: UUID) {
        guard let i = current.queue.firstIndex(where: { $0.id == id }) else { return }
        let message = current.queue.remove(at: i)
        if question.isEmpty { question = message.text }
    }

    func replan() {
        let state = current
        guard let active = state.pending, state.phase == .sending else { return }
        let additions = state.queue.filter { $0.mode == .supplement }
        guard !additions.isEmpty else { return }
        let text = ([active.preview.input.question] + additions.map(\.text)).joined(separator: "\n")
        guard text.utf8.count <= 2048 else { state.issue = studioText("问题太长，请缩短后再发送。"); return }
        state.cancel(allowRetry: true)
        state.queue.removeAll { $0.mode == .supplement }
        state.includeHistory = !active.preview.plan.included.isEmpty
        state.remember = active.preview.plan.remember
        beginSubmission(text, configuration: additions[0].configuration, client: additions[0].client,
                        review: true, consumeDraft: false)
    }

    func processQueue() {
        let state = current
        guard !expired, isEnabled, failedTarget == nil, !state.hasTask, phase == .idle,
              let next = state.queue.first else { return }
        state.queue.removeFirst()
        var text = next.text
        if next.mode == .supplement {
            while let more = state.queue.first, more.mode == .supplement,
                  more.configuration == next.configuration, next.history == more.history, more.pageFocus == next.pageFocus,
                  next.remember == more.remember, text.utf8.count + more.text.utf8.count < 2048 {
                text += "\n" + state.queue.removeFirst().text
            }
        }
        // A queued follow-up may now include a new answer or use a changed endpoint.
        // Always show the actual payload before an extra invocation.
        beginSubmission(text, configuration: provider(for: state) ?? next.configuration, client: next.client,
                        review: true, consumeDraft: false, queued: next)
    }

    func drainReadyTasks(continueQueue: Bool = true) {
        guard !expired, phase == .idle, failedTarget == nil, !current.archived else { return }
        if current.hasTask { advanceSubmission() }
        else if continueQueue && current.issue == nil { processQueue() }
    }

    func supplementMaterials(_ plan: AITaskPlan) {
        guard current.canSupplement, plan.needsApproval, let last = turns.last,
              let configuration = provider(for: current), !last.historical, last.allowedForMemory,
              last.configuration == (try? configuration.resolvedForConversation()),
              !omitted.contains(last.id), last.sources.isDisjoint(with: omitted),
              last.privacy == policy, last.customKeys == customKeys else { return }
        current.supplementCount += 1
        beginSubmission(last.input.question, configuration: configuration, client: nil, review: true,
                        consumeDraft: false, materialPlan: plan)
    }

    private func requestMaterials(_ plan: AITaskPlan) {
        let state = current
        guard let work = state.submission else { return }
        let events = plan.selection.events && allowsRead(state, action: .podWarnings, goal: work.id)
        let relations = plan.selection.relations && allowsRead(state, action: .relatedSummary, goal: work.id)
        var reused = Set<AIDecisionAction>()
        if events { reused.insert(.podWarnings) }
        if relations { reused.insert(.relatedSummary) }
        state.submission?.reusedReads = reused
        if (plan.offerEvents && !events) || (plan.offerRelations && !relations) || plan.selection.exit != nil {
            state.taskPlan = plan
            return
        }
        // A fresh optional source is not authority to read it again alongside another source.
        let selection = AITaskPlan.Selection(events: events, relations: relations)
        state.submission?.review = true
        state.submission?.grant = selection
        collect(selection)
    }

    func grantsValid(_ state: AIConversationSession, work: AIWorkRequest? = nil) -> Bool {
        guard let request = work ?? state.submission else { return true }
        guard request.reusedReads.allSatisfy({ allowsRead(state, action: $0, goal: request.id) }) else { return false }
        guard request.reusedSend else { return true }
        guard let draft = state.pending?.preview else { return false }
        return allowsSend(state, draft: draft, goal: request.id)
    }

    func approveMaterials(_ selection: AITaskPlan.Selection, duration: AIGrantDuration = .once) {
        guard let plan = current.taskPlan, phase == .idle, !expired, let work = current.submission else { return }
        let blocked = excluded.union(AITaskPlan.exclusions(in: work.text))
        guard !selection.events || (plan.selection.events && !blocked.contains(.event)),
              !selection.relations || (plan.selection.relations && !blocked.contains(.status)),
              !selection.previousLog || (plan.selection.exit != nil && selection.exit == plan.selection.exit && !blocked.contains(.log))
        else { return }
        guard grantsValid(current) else { requestMaterials(plan); return }
        rememberStatus(current, duration: duration, goal: work.id)
        if selection.events && !work.reusedReads.contains(.podWarnings) {
            rememberRead(current, action: .podWarnings, duration: duration, goal: work.id)
        }
        if selection.relations && !work.reusedReads.contains(.relatedSummary) {
            rememberRead(current, action: .relatedSummary, duration: duration, goal: work.id)
        }
        if !selection.events { current.submission?.reusedReads.remove(.podWarnings) }
        if !selection.relations { current.submission?.reusedReads.remove(.relatedSummary) }
        current.taskPlan = nil
        current.submission?.review = true
        current.submission?.grant = selection
        collect(selection)
    }

    func useExistingMaterials() {
        guard current.taskPlan != nil, current.hasTask else { return }
        current.declinedMaterials = true
        current.submission?.review = true
        current.submission?.forceReview = true
        current.submission?.reusedReads = []
        current.taskPlan = nil
        if current.supplementCount > 0 {
            current.releaseSubmission(restore: false)
            return
        }
        advanceSubmission()
    }

    private func collect(_ selection: AITaskPlan.Selection) {
        guard current.hasTask, phase == .idle else { return }
        current.submission?.refreshes += 1
        refreshForTask(selection)
    }

    func collected(_ state: AIConversationSession, planned: Bool) {
        if planned {
            guard state.hasTask else { return }
            if state.issue != nil || state.snapshot == nil {
                state.releaseSubmission(restore: true)
                state.unread = current !== state
                return
            }
            if state.supplementCount > 0, let prior = state.priorSnapshot, let snapshot = state.snapshot,
               !AIEvidenceStore.changed(from: prior, to: snapshot) {
                state.releaseSubmission(restore: true)
                state.declinedMaterials = true
                state.issue = studioText("未获得新证据，已保留原判断，没有再次调用模型。")
                return
            }
            state.submission?.hasCollected = true
            if state.refreshSummary?.isEmpty == false { state.submission?.review = true }
        }
        if current === state { drainReadyTasks() }
        else if state.hasTask || !state.queue.isEmpty { state.unread = true }
    }

    func cancelApproval() {
        current.releaseSubmission(restore: true)
    }

    func confirmApproval(_ draft: AIRequestPreview) {
        guard current.approval?.id == draft.id, current.submission != nil, draft.canSend else { return }
        let duration = current.approvalDuration
        current.approval = nil
        advanceSubmission(approved: draft, duration: duration)
    }

    func advanceSubmission(approved: AIRequestPreview? = nil, duration: AIGrantDuration = .once) {
        let state = current
        guard isEnabled, let scope, phase == .idle, !expired, failedTarget == nil,
              state.taskPlan == nil, state.approval == nil, var work = state.submission else { return }
        guard work.keys == customKeys, work.policy == policy,
              work.client != nil || work.configuration == nil || providerForScope == nil || work.configuration == provider(for: state) else {
            state.releaseSubmission(restore: true)
            state.issue = studioText("发送内容已变化，请重新预览。")
            return
        }
        let blocked = excluded.union(AITaskPlan.exclusions(in: work.text))
        let plan = AITaskPlan(question: work.text, scope: scope, snapshot: snapshot, excluded: blocked,
                              refreshRequired: isStale || needsReview, pageFocus: work.pageFocus)
        if !work.planned {
            work.planned = true
            work.knowledge = scope.mode != .general && plan.intent == .knowledge && work.reference == nil && !compare
            if work.knowledge {
                work.historical = false
                if snapshot == nil { work.standaloneSnapshot = .chat(scope, summary: nil) }
            }
            else if scope.mode != .general && plan.intent == .history && !Self.requiresLiveEvidence(work.text) {
                work.historical = true
                work.review = true
            }
            state.submission = work
            if plan.needsApproval && !work.historical && work.grant == nil && !state.declinedMaterials {
                requestMaterials(plan)
                return
            }
        }
        let localStatus = scope.mode == .resource && !work.historical && !excluded.contains(.status) &&
            plan.intent == .live && Self.simpleStatus(work.text)
        if !work.knowledge && scope.mode != .general && !work.historical &&
            (snapshot == nil || needsReview || isStale || (localStatus && !work.hasCollected)) {
            guard work.refreshes < 2 else {
                state.releaseSubmission(restore: true)
                state.issue = studioText("资源持续变化，暂时无法确认当前状态。请稍后重试或查看历史快照。")
                return
            }
            work.reusedSend = false
            state.submission = work
            collect(.init(events: !localStatus && work.grant?.events == true && !blocked.contains(.event),
                          relations: !localStatus && !work.primaryOnly && work.grant?.relations == true && !blocked.contains(.status)))
            return
        }
        if localStatus, let snapshot {
            var result = snapshot.status.title
            if scope.isPod { result += " · " + studioText("就绪容器") + " " + snapshot.ready + " · " + studioText("重启 \(snapshot.restarts) 次") }
            if let prior = state.priorSnapshot, scope.isPod && prior.restarts != snapshot.restarts {
                result += " · " + studioText("重启次数 \(prior.restarts) → \(snapshot.restarts)")
            }
            result += " · " + studioText("单次检查无法确认持续恢复。")
            state.localAnswers.append(.init(question: AIEvidenceText.redact(work.text), summary: result))
            if state.localAnswers.count > 100 { state.localAnswers.removeFirst() }
            state.releaseSubmission(restore: false)
            processQueue()
            return
        }
        guard let configuration = work.configuration, let draft = preview(for: configuration, historical: work.historical, work: work) else {
            state.releaseSubmission(restore: true)
            state.issue = studioText("请先核对目标和 AI 服务，问题已保留。")
            return
        }
        if state.unfinishedLimitReached {
            state.releaseSubmission(restore: true)
            state.issue = draft.issue
            return
        }
        let changed = approved.map { previous in
            previous.configuration != draft.configuration || previous.policy != draft.policy ||
            previous.plan.remember != draft.plan.remember || previous.plan.included != draft.plan.included ||
            previous.plan.related != draft.plan.related || previous.plan.relationVersion != draft.plan.relationVersion ||
            !previous.messages.elementsEqual(draft.messages, by: { $0.role == $1.role && $0.content == $1.content })
        } ?? false
        let reviewMaterials = work.review || state.refreshSummary?.isEmpty == false ||
            (configuration.mode != .cli && draft.input.logCapturedAt != nil)
        work.reusedSend = approved == nil && reviewMaterials && !work.forceReview &&
            allowsSend(state, draft: draft, goal: work.id)
        if !draft.canSend || changed || (approved == nil && (draft.requiresConfirmation || (reviewMaterials && !work.reusedSend))) {
            state.approval = draft
            return
        }
        state.issue = nil
        if approved != nil { rememberSend(state, draft: draft, duration: duration, goal: work.id) }
        start(configuration, historical: work.historical, client: work.client, approved: approved ?? draft, work: work)
        if state.phase == .idle && state.hasTask { state.releaseSubmission(restore: true) }
    }

    private static func simpleStatus(_ text: String) -> Bool {
        let query = text.trimmed.lowercased()
        return query.range(of: #"^(?:(?:这个|该)?(?:pod|容器|服务)?\s*(?:现在|当前|最新)?(?:恢复|正常|健康|就绪|好了|状态如何|状态怎样|什么状态)(?:了)?[吗么没]?|(?:is it )?(?:healthy|ready|resolved)(?: now)?|current status)[?？。 ]*$"#, options: .regularExpression) != nil
    }
}
