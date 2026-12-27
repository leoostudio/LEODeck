import Combine
import Foundation
import Observation

extension AIProviderConfiguration {
    func resolvedForConversation() throws -> Self {
        if case .agentCLI(let config) = self { return .agentCLI(try config.refreshedForConversation()) }
        return self
    }
}

/// Only redacted text from an approved source. Never promote a prior diagnosis to evidence.
struct AIHistoricNote: Encodable, Sendable {
    let turn: Int
    let revision: Int
    let capturedAt: Date
    let question: String
    let assessment: String
    let outstanding: String?
    let suggestedChecks: [String]
}

struct AIMemoryPlan: Sendable {
    enum Reason: Sendable {
        case full, summary, omitted, privateTurn, route, privacy, evidence, budget, dependency
        var title: String {
            switch self {
            case .full: studioText("完整问答")
            case .summary: studioText("历史摘要")
            case .omitted: studioText("已排除")
            case .privateTurn: studioText("仅本轮可见")
            case .route: studioText("服务或模型已切换")
            case .privacy: studioText("脱敏策略已变化")
            case .evidence: studioText("证据未授权或日志已变更")
            case .budget: studioText("容量不足")
            case .dependency: studioText("依赖已排除的问答")
            }
        }
    }

    var reasons: [UUID: Reason] = [:]
    var required = Set<UUID>()
    var reference: UUID?
    var invalidReference = false
    var incompleteOriginal = false
    var choices = [AIFollowUp.Item]()
    var item: AIFollowUp.Item?
    var full = [UUID]()
    var summarized = [UUID]()
    var revision = 0
    var sessionID: UUID?
    var historical = false
    var remember = true
    var related: [DesktopResourceReference] = []
    var relationVersion: [Date] = []
    var included: Set<UUID> { Set(full + summarized) }
    var excluded: [UUID] {
        let sent = included
        return reasons.keys.filter { !sent.contains($0) }
    }
    var label: String {
        studioText("上下文") + " " + String(full.count) + " · " + studioText("摘要") + " " + String(summarized.count)
    }

    // Only follow the contiguous active route. A -> B -> A must not resurrect the first branch.
    init() {}
    init(turns: [AIDiagnosisTurn], configuration: AIProviderConfiguration, policy: AIPrivacyPolicy,
         keys: String, selected: Set<AIEvidence.Kind>, logTime: Date?, omitted: Set<UUID>,
         enabled: Bool, pinned: Set<UUID>, reference: UUID?, question: String, captured: Date, itemID: String? = nil, original: UUID? = nil, firstIncomplete: Bool = false) {
        var boundary = false
        var candidates = [AIDiagnosisTurn]()
        for turn in turns.reversed() {
            if turn.configuration != configuration { boundary = true }
            if boundary { reasons[turn.id] = .route }
            else if !turn.allowedForMemory { reasons[turn.id] = .privateTurn }
            else if turn.privacy != policy || turn.customKeys != keys { reasons[turn.id] = .privacy }
            else if !enabled || omitted.contains(turn.id) { reasons[turn.id] = .omitted }
            else if !turn.sources.isDisjoint(with: omitted) { reasons[turn.id] = .dependency }
            else if !Set(turn.input.evidence.map(\.kind)).isSubset(of: selected)
                        || (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != logTime)
                        || turn.relatedEvidence {
                reasons[turn.id] = .evidence
            } else { candidates.append(turn) }
        }
        guard enabled else { return }
        let result = AIFollowUp.resolve(question: question, turns: turns, explicit: reference, itemID: itemID, original: original)
        incompleteOriginal = firstIncomplete && result.missingOriginal
        invalidReference = result.invalid
        self.reference = result.target
        if let target = result.target {
            if candidates.contains(where: { $0.id == target }) {
                choices = result.choices
                item = result.selected
                required.insert(target)
            } else { invalidReference = true }
        }
        required.formUnion(pinned.intersection(Set(candidates.map(\.id))))
        for turn in candidates {
            if required.contains(turn.id) || (turn.input.capturedAt == captured && full.count < 10) {
                full.append(turn.id)
                reasons[turn.id] = .full
            } else if summarized.count < 24 {
                summarized.append(turn.id)
                reasons[turn.id] = .summary
            } else { reasons[turn.id] = .budget }
        }
        full.reverse()
        summarized.reverse()
    }
}

struct AIConversationAttempt: Sendable, Identifiable {
    let id: UUID
    let turnID: UUID
    let configuration: AIProviderConfiguration
    let preview: AIRequestPreview
    let historical: Bool
    let keys: String
    let excluded: Set<AIEvidence.Kind>
    let ordinal: Int
    let createdAt = Date()
    let started = ContinuousClock.now
    var reason: String?
    var statusLabel: String {
        switch stage {
        case .checking, .preparing: studioText("尚未发送")
        case .waiting, .receiving: studioText("已调用，结果未确认")
        case .validating: studioText("回复未通过校验")
        }
    }
    var stage = Stage.checking
    var stopped = false
    enum Stage: Int, Sendable { case checking, preparing, waiting, receiving, validating }
}

struct AIRelatedSnapshot: Identifiable {
    let id: UUID
    let scope: AIPodScope
    let snapshot: AIPodSnapshot
}

/// The workbench creates different SwiftUI trees for the sidebar and focused
/// console. Keep the open trace in the live session only, never in its archive.
@MainActor @Observable
final class AITracePresentation {
    enum Order: CaseIterable { case earliest, latest, longest, shortest }

    var execution = false
    var turn: UUID?
    var lane: AIConversationTimeline.Execution.Lane?
    var issues = false
    var search = ""
    var order = Order.earliest
    var selected: AIConversationTimeline.Execution.Event.ID?
    var anchorIndex = 0
    var cursor: TimeInterval?
    var playing = false
    var speed = 1.0
}

/// Each in-flight task captures this object, never the currently displayed session.
@MainActor
final class AIConversationSession: Identifiable {
    let id: UUID
    init(id: UUID = UUID()) { self.id = id }

    // Archived summaries are display-only. Never synthesize evidence or model turns from them.
    var restoredEntries: [AIConversationArchive.Entry] = [] { willSet { notify?() } }
    var restoredPolicy: AIPrivacyPolicy?
    var restoredKeys = ""
    var archivedLiveIDs = Set<UUID>()
    var notify: (() -> Void)?
    // A temporary choice belongs to this live conversation, never to its archive or branches.
    var providerOverride: AIProviderConfiguration? { willSet { notify?() } }
    var temporaryAgents: [AIAgentCLIConfiguration] = []
    var observedProvider: AIProviderConfiguration?
    var reviewProviderChange = false
    var title = "" { willSet { notify?() } }
    var pinned = false { willSet { notify?() } }
    var archived = false { willSet { notify?() } }
    var unread = false { willSet { notify?() } }
    var parent: UUID?
    var parentTurn: Int?
    var anchor: UUID?
    var reading: UUID?
    var revisions = [Int: AIPodSnapshot]()
    var comparisonVersion: Int? { willSet { notify?() } }
    var itemID: String? { willSet { notify?() } }
    var receipts = [UUID: AIRequestPreview]()
    var verification = AIVerificationLedger() { willSet { notify?() } }
    var detachedLog: AILogEvidence? { willSet { notify?() } }
    var failures: [AIConversationAttempt] = [] { willSet { notify?() } }
    var reviewDraft = false
    var recoverySource: AIConversationAttempt?
    var oneShot = false { willSet { notify?() } }
    var questionCount = 0
    var firstQuestion: UUID?
    var firstIncomplete: Bool { firstQuestion != nil && failures.contains { $0.turnID == firstQuestion } }
    var continuingFailure: AIConversationAttempt? {
        if let recoverySource {
            return recoverySource.preview.plan.sessionID == id ? recoverySource : nil
        }
        guard let restoredQuestion else { return nil }
        return failures.first { $0.turnID == restoredQuestion }
    }
    // Reserve room before sending so a failure never has to evict another unfinished draft.
    var unfinishedLimitReached: Bool { failures.count >= 100 && continuingFailure == nil }
    var scope: AIPodScope? { willSet { notify?() } }
    var log: AILogEvidence? { willSet { notify?() } }
    var snapshot: AIPodSnapshot? { willSet { notify?() } }
    var messageMode = AIMessageMode.supplement { willSet { notify?() } }
    var queue = [AIQueuedMessage]() { willSet { notify?() } }
    var investigation: AIInvestigation? { willSet { notify?() } }
    var decisionWaiter: CheckedContinuation<Bool, Error>?
    var submission: AIWorkRequest? { willSet { notify?() } }
    var taskPlan: AITaskPlan? { willSet { notify?() } }
    var approval: AIRequestPreview? { willSet { notify?() } }
    var submittedQuestion: String? { submission.map { AIEvidenceText.redact($0.text) } }
    var hasTask: Bool { submission != nil }
    var localAnswers = [AILocalAnswer]() { willSet { notify?() } }
    var supplementCount = 0
    var declinedMaterials = false
    var canSupplement: Bool { !declinedMaterials && supplementCount < 2 && !hasTask && phase == .idle && !expired }
    var phase = DesktopAIAssistant.Phase.idle { willSet { notify?() } }
    var turns: [AIDiagnosisTurn] = [] { willSet { notify?() } }
    var expired = false { willSet { notify?() } }
    var issue: String? { willSet { notify?() } }
    var tracePresentation = AITracePresentation()
    var page = DesktopAIAssistant.Page.conversation {
        willSet { notify?() }
        didSet {
            if oldValue == .timeline && page != .timeline { tracePresentation = AITracePresentation() }
        }
    }
    var question = "" {
        willSet { notify?() }
        didSet {
            if oldValue != question {
                restoredQuestion = nil
                if itemID != nil { itemID = nil }
            }
        }
    }
    var excluded: Set<AIEvidence.Kind> = [] { willSet { notify?() } }
    var includeHistory = true { willSet { notify?() } }
    var remember = true { willSet { notify?() } }
    var omitted: Set<UUID> = [] { willSet { notify?() } }
    var pinnedTurns: Set<UUID> = [] { willSet { notify?() } }
    var reference: UUID? { willSet { notify?() } }
    var needsReview = false { willSet { notify?() } }
    var locked = false { willSet { notify?() } }
    // Only controls page following. Independent of saving a chat or locking its snapshot.
    var targetPinned = false { willSet { notify?() } }
    var compare = false { willSet { notify?() } }
    var collectionStarted = ContinuousClock.now
    var progressText = "" { willSet { notify?() } }
    var changes: [String] = [] { willSet { notify?() } }
    var savedReports: [AILocalReport] = [] { willSet { notify?() } }
    var timeline = AIConversationTimeline() { willSet { notify?() } }
    var refreshSummary: [String]? { willSet { notify?() } }
    var revisionEvidence: AIEvidence?
    var revisionCapturedAt: Date?
    var priorSnapshot: AIPodSnapshot?
    var revision = 0
    var number = 0
    var task: Task<Void, Never>?
    var generation = UUID()
    var restoredQuestion: UUID?
    var preflightDraft: String?
    var pending: AIConversationAttempt? { willSet { notify?() } }
    var retry: AIConversationAttempt? { willSet { notify?() } }
    var related: [AIRelatedSnapshot] = [] { willSet { notify?() } }
    var sendingConfiguration: AIProviderConfiguration?
    var sendPolicy: AIPrivacyPolicy?
    var sendKeys = ""
    var mode: AIChatMode { scope?.mode ?? .resource }
    var clusterSummary: AIClusterSummary?
    var inspectionAnalysis: String?
    var chatNumber = 0
    var isInspection: Bool { inspectionAnalysis != nil }
    var automaticAnalysis = false
    var displayTitle: String {
        if !title.isEmpty { return title }
        if mode == .resource { return scope?.pod.name ?? "—" }
        return mode.title + " #\(chatNumber)"
    }
    private var confirmedRevision: Int? { willSet { notify?() } }
    var recoveryConfirmed: Bool {
        !expired && mode == .resource && snapshot != nil && !needsReview && confirmedRevision == revision
    }
    func toggleRecovery() {
        guard !expired, mode == .resource, phase == .idle, !needsReview, let snapshot,
              (0..<30).contains(Date().timeIntervalSince(snapshot.capturedAt)) else { return }
        confirmedRevision = recoveryConfirmed ? nil : revision
    }

    var suggestedQuestions: [String] {
        let initial: [String] = switch mode {
        case .general: [studioText("Pod 和 Deployment 有什么区别？"), studioText("如何理解就绪探针？"), studioText("什么是 OOMKilled？")]
        case .cluster: clusterSummary?.questions ?? []
        case .resource: snapshot?.suggestedQuestions ?? []
        }
        guard !turns.isEmpty else { return initial }
        var next = [String]()
        if mode == .resource, let snapshot {
            if recoveryConfirmed {
                return [studioText("总结这次排障过程和后续观察项。"), studioText("如何预防同类问题再次发生？")]
                    .filter { question in !turns.contains { $0.allowedForMemory && !omitted.contains($0.id) && $0.input.question == question } }
            }
            if (snapshot.status.severity == .healthy && snapshot.guide == nil && priorSnapshot?.status.needsAttention == true) {
                next += [studioText("怎么确认问题已经解决？"), studioText("总结这次排障过程和后续观察项。")]
            } else if verification.records.values.contains(where: { $0.revision == revision && $0.verdict != nil }) {
                next.append(studioText("还需哪些独立证据来验证这个判断？"))
            } else if snapshot.guide != nil { next += initial.dropFirst().prefix(1) }
            if snapshot.collectedEvents && snapshot.warningCount == nil { next.append(studioText("缺少事件会影响哪些判断？")) }
        }
        if mode == .cluster && clusterSummary?.notices.isEmpty == false {
            next.append(studioText("缺少的指标会影响哪些判断？"))
        }
        next.append(studioText("如何验证上面的建议？"))
        next.append(studioText("有哪些容易忽略的风险？"))
        var used = Set(turns.filter { $0.allowedForMemory && !omitted.contains($0.id) }.map { $0.input.question.trimmed })
        return (next + initial).filter { used.insert($0).inserted }
    }

    enum Entry: Identifiable {
        case answer(AIDiagnosisTurn)
        case local(AILocalAnswer)
        case failed(AIConversationAttempt)
        case previous(AIConversationTimeline.Attempt)
        var id: UUID {
            switch self {
            case .local(let answer): answer.id
            case .answer(let turn): turn.id
            case .failed(let attempt): attempt.id
            case .previous(let event): event.id
            }
        }
        var date: Date {
            switch self {
            case .local(let answer): answer.date
            case .answer(let turn): turn.createdAt
            case .failed(let attempt): attempt.createdAt
            case .previous(let event): event.date
            }
        }
    }

    var conversationEntries: [Entry] {
        var entries = turns.map(Entry.answer)
        entries += localAnswers.map(Entry.local)
        entries += failures.map(Entry.failed)
        let retained = Set(failures.map(\.id))
        let live = Set(turns.map(\.id) + failures.map(\.turnID) + [pending?.turnID].compactMap { $0 })
        for event in timeline.attempts where event.problematic && live.contains(event.turnID) && !retained.contains(event.id) {
            entries.append(.previous(event))
        }
        return entries.sorted { $0.date < $1.date }
    }
    var collapsedTurns = Set<UUID>() { willSet { notify?() } }
    var expandedTurns = Set<UUID>() { willSet { notify?() } }
    func folded(_ id: UUID) -> Bool {
        if anchor == id { return false }
        return collapsedTurns.contains(id) || (turns.count > 5 && !expandedTurns.contains(id) && !turns.suffix(3).contains { $0.id == id })
    }

    func installChatSnapshot(_ summary: AIClusterSummary?) {
        guard let scope, scope.mode != .resource else { return }
        clusterSummary = summary
        let capture = AIPodSnapshot.chat(scope, summary: summary)
        snapshot = capture
        revision += 1
        timeline.snapshot(capture.capturedAt, revision: revision)
        if let priorSnapshot {
            changes = capture.changes(since: priorSnapshot)
            refreshSummary = changes + summaryNoticesChanged(from: priorSnapshot, to: capture)
        }
        finish()
    }
    private func summaryNoticesChanged(from old: AIPodSnapshot, to new: AIPodSnapshot) -> [String] {
        let sameScope = old.evidence.map(\.title) == new.evidence.map(\.title) && old.notices == new.notices
        return sameScope ? [] : [studioText("本次可读取的指标或检查范围有变化")]
    }
    var touched = Date()

    func retainFailure(_ reason: String?) {
        guard var attempt = pending else { return }
        attempt.reason = reason
        failures.removeAll { $0.turnID == attempt.turnID }
        failures.append(attempt)
        retry = attempt.stage.rawValue >= AIConversationAttempt.Stage.waiting.rawValue ? attempt : nil
    }

    func clearFailures() {
        failures.removeAll()
        recoverySource = nil
        reviewDraft = false
        retry = nil
    }

    func finish() {
        if let investigation, !investigation.active { timeline.record(investigation.trace) }
        automaticAnalysis = false
        if let preflightDraft, question.isEmpty {
            question = preflightDraft
            restoredQuestion = pending?.turnID
        }
        preflightDraft = nil
        task = nil
        sendingConfiguration = nil
        sendPolicy = nil
        pending = nil
        progressText = ""
        phase = .idle
    }

    func cancel(allowRetry: Bool = false) {
        automaticAnalysis = false
        generation = UUID()
        task?.cancel()
        if investigation?.active == true {
            investigation?.clearApproval()
            investigation?.phase = .cancelled
            investigation?.stage = studioText("调查已停止")
            if let id = investigation?.id { timeline.finish(id: id, outcome: .stopped) }
            if allowRetry {
                issue = (investigation?.calls ?? 0) > 0
                    ? studioText("已停止本地等待。服务仍可能消耗额度。")
                    : studioText("已停止，尚未调用模型。")
            }
        }
        decisionWaiter?.resume(throwing: CancellationError())
        decisionWaiter = nil
        if var current = pending {
            timeline.finish(id: current.id, outcome: .stopped)
            current.stopped = true
            pending = current
            if allowRetry {
                issue = current.stage.rawValue < AIConversationAttempt.Stage.waiting.rawValue
                    ? studioText("已停止，尚未调用模型。")
                    : studioText("已停止本地等待。服务仍可能消耗额度。")
                retainFailure(issue)
            }
        }
        finish()
    }

    func advance(_ event: AIModelProgress, generation: UUID) {
        guard self.generation == generation, let attempt = pending else { return }
        switch event {
        case .invoking:
            pending?.stage = .waiting
            timeline.advance(id: attempt.id, to: .waiting)
            progressText = studioText("正在等待回复…")
        case .receiving:
            pending?.stage = .receiving
            timeline.advance(id: attempt.id, to: .receiving)
            progressText = studioText("正在接收回复…")
        }
    }
}
