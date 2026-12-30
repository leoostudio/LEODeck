import Foundation

extension AIPodScope {
    var supportsGoalMode: Bool {
        mode == .resource && pod.uid?.isEmpty == false && workspaceNamespace.contains(pod.namespace) &&
            [.pods, .deployments, .replicasets, .statefulsets, .daemonsets, .services, .ingresses, .jobs, .cronjobs]
                .contains(pod.kind)
    }
}

extension DesktopAIAssistant {
    func canInvestigate(_ config: AIProviderConfiguration) -> Bool {
        guard isEnabled, !expired, provider(for: current) == config,
              !offlineOnly || config.mode == .cli,
              let identity = try? AIConnectionIdentity(config.resolvedForConversation()) else { return false }
        return coordinator.verified.contains(identity.digest)
    }

    /// Verification is opt-in and bound to the resolved provider, including local file identities.
    func probeInvestigation(_ config: AIProviderConfiguration) async throws {
        let state = current
        let resolved = try config.resolvedForConversation()
        let identity = try AIConnectionIdentity(resolved)
        let lease = try await coordinator.models.acquire()
        defer { coordinator.models.release(lease) }
        try Task.checkCancellation()
        guard current === state, !expired, isEnabled, provider(for: state) == config,
              !offlineOnly || config.mode == .cli, identity.matches(try config.resolvedForConversation())
        else { throw AIModelError.invalidResponse }
        try await AIDecisionProtocol.probe(resolved.makeClient(frozen: true))
        try Task.checkCancellation()
        guard current === state, !expired, isEnabled, provider(for: state) == config,
              identity.matches(try config.resolvedForConversation()) else { throw AIModelError.invalidResponse }
        coordinator.verified.insert(identity.digest)
        objectWillChange.send()
    }

    func startInvestigation(_ config: AIProviderConfiguration, events: Bool,
                            automatic: Bool, goalMode: Bool = false, goalLogGrant: AIGoalLogTarget? = nil,
                            readDuration: AIGrantDuration = .once, sendDuration: AIGrantDuration = .once,
                            reuseRead: Bool = true, reuseSend: Bool = true, localOnly: Bool = false,
                            related: Bool = false, guidedRepair: Bool = false,
                            client: (any AIModelClient)? = nil) {
        let state = current
        let text = question.trimmed
        let intent = AITaskPlan.Intent.classify(text)
        guard isEnabled, !expired, phase == .idle, !state.hasTask, state.queue.isEmpty,
              failedTarget == nil, !state.unfinishedLimitReached, state.recoverySource == nil,
              let scope, scope.supportsGoalMode, goalMode || scope.isPod,
              let snapshot, snapshot.identity == scope.pod, !excluded.contains(.status),
              !historicalMode, !compare, self.related.isEmpty, !text.isEmpty, !questionTooLong,
              intent == .diagnose || intent == .compare, provider(for: state) == config,
              !localOnly || goalMode, localOnly || client != nil || canInvestigate(config),
              !offlineOnly || config.mode == .cli
        else { return }
        guard let draft = preview(for: config), draft.canSend,
              let resolved = try? config.resolvedForConversation(), resolved == draft.configuration,
              let identity = try? AIConnectionIdentity(resolved)
        else {
            state.issue = preview(for: config)?.issue ?? studioText("请先核对目标和 AI 服务，问题已保留。")
            return
        }
        let run = AIInvestigationRun(owner: self, state: state, scope: scope, snapshot: snapshot,
            config: config, identity: identity, seed: draft, events: events,
            automatic: automatic, goalMode: goalMode, goalLogGrant: goalLogGrant,
            readDuration: readDuration, sendDuration: sendDuration,
            reuseRead: reuseRead, reuseSend: reuseSend, localOnly: localOnly,
            related: related, guidedRepair: guidedRepair, client: client)
        run.start()
    }

    /// A supplement can replace an unsent preview, never an in-flight request.
    /// The run keeps its original provider, grants, history and remaining budgets.
    func supplementInvestigation(_ text: String) {
        let state = current
        guard let run = state.investigation, run.active, run.calls == 0,
              let original = state.preflightDraft, let scope, let snapshot, let policy = state.sendPolicy else { return }
        let combined = original + "\n" + text
        guard combined.utf8.count <= 2048 else {
            state.issue = studioText("问题太长，请缩短后再发送。")
            return
        }
        state.preflightDraft = combined
        state.investigation?.question = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: policy).mask(combined)
        state.investigation?.goalRevision += 1
        state.question = ""
        if run.phase == .awaitingApproval { answerInvestigation(run.approvalID, approved: false) }
    }

    func approveInvestigation(_ id: UUID, duration: AIGrantDuration = .once) {
        answerInvestigation(id, approved: true, duration: duration)
    }
    func skipInvestigation(_ id: UUID) { answerInvestigation(id, approved: false) }

    private func answerInvestigation(_ id: UUID, approved: Bool, duration: AIGrantDuration = .once) {
        let state = current
        guard let run = state.investigation, run.phase == .awaitingApproval,
              run.approvalID == id, state.generation == run.id, let waiter = state.decisionWaiter else { return }
        state.decisionWaiter = nil
        state.investigation?.approvalDuration = duration
        state.investigation?.clearApproval()
        state.investigation?.phase = .preparing
        waiter.resume(returning: approved)
    }
}

enum AIGoalLogTarget: Equatable, Sendable {
    case previous(PreviousExit)
    case current(CurrentLogTarget)

    init?(_ snapshot: AIPodSnapshot) { self.init(snapshot, question: "") }

    static func planned(in snapshot: AIPodSnapshot, question: String, focus: AIPageFocus?) -> Self? {
        guard focus?.warningUID == nil else { return nil }
        let selected = snapshot.focusingCurrentLog(on: focus?.container)
        if case .log(let log) = focus?.source, log.previous, selected.failure == nil {
            guard let previous = selected.previousLogTarget, previous.container == log.container else { return nil }
            return .previous(previous)
        }
        guard let target = Self(selected, question: question),
              focus?.container == nil || focus?.container == target.container else { return nil }
        return target
    }

    static func requestsPrevious(_ question: String) -> Bool {
        question.range(of: #"(?:上次|上一次|上个实例|重启前|重启之前|刚才重启|刚重启|为何重启|为什么重启)|\b(?:previous (?:instance|container|logs?|exit)|before (?:the )?restart|last (?:exit|restart)|why .{0,40}restart(?:ed)?)\b"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    init?(_ snapshot: AIPodSnapshot, question: String) {
        switch snapshot.failure?.kind {
        case .crash:
            guard let target = snapshot.previousLogTarget else { return nil }
            self = .previous(target)
        case .memory, .image, .configuration:
            return nil
        case nil:
            if Self.requestsPrevious(question) {
                guard let target = snapshot.previousLogTarget else { return nil }
                self = .previous(target)
                return
            }
            guard let target = snapshot.currentLogTarget else { return nil }
            self = .current(target)
        }
    }

    var action: AIDecisionAction {
        switch self {
        case .previous: .previousLog
        case .current: .currentLog
        }
    }

    var container: String {
        switch self {
        case .previous(let target): target.container
        case .current(let target): target.container
        }
    }

    var label: String {
        switch self {
        case .previous(let target): target.container + " · " + target.finished
        case .current(let target): target.container + " · " + studioText("当前实例 · 最近 5 分钟")
        }
    }

    func matches(_ row: DesktopResourceRow) -> Bool {
        switch self {
        case .previous(let target): PreviousExit(row, container: target.container) == target
        case .current(let target): target.matches(row)
        }
    }
}

/// Run-local policy. Each read is consumed at most once (including refusals).
/// Only the registry can resolve the model's opaque per-request handles.
struct AIInvestigationPolicy {
    let grants: Set<AIDecisionAction>
    let automatic: Bool
    let primaryOnly: Bool
    var consumed = Set<AIDecisionAction>()
    var calls = 0
    var reads = 0
    var clusterReads = 0
    var refreshes = 0
    var outcomes = [String]()
    var review = false
    var finalOnly = false

    func context(_ scope: AIPodScope, _ snapshot: AIPodSnapshot, _ excluded: Set<AIEvidence.Kind>,
                 goalMode: Bool = false) -> AIDecisionContext {
        let options: [AIDecisionOption]
        if calls >= 2 || reads >= 2 || finalOnly {
            options = []
        } else {
            let available = AIToolRegistry.available(scope: scope, snapshot: snapshot, excluded: excluded)
            options = available.filter { action in
                (!goalMode || action == .podWarnings) &&
                    !consumed.contains(action) && !(action == .relatedSummary && primaryOnly) &&
                    clusterReads + AIToolRegistry.cost(action, scope: scope) + 2 <= 12
            }.map { action in
                .init(id: "op" + UUID().uuidString, kind: action, target: "T1",
                      access: grants.contains(action) ? "granted" : "ask")
            }
        }
        // The model must not see local log actions, outcomes, or extracted findings.
        let visible = goalMode ? outcomes.filter { $0.hasPrefix(AIDecisionAction.podWarnings.rawValue + ":") } : outcomes
        return .init(options: options, callsRemaining: options.isEmpty ? 1 : 3 - calls, outcomes: visible)
    }

    func needsReview(_ draft: AIRequestPreview) -> Bool {
        guard automatic, !review, !draft.requiresConfirmation, draft.plan.included.isEmpty,
              draft.input.logCapturedAt == nil else { return true }
        return draft.input.evidence.contains {
            $0.kind == .log || $0.source != .primary || ($0.kind == .event && !grants.contains(.podWarnings))
        }
    }

    mutating func call() throws {
        guard calls < 3 else { throw Stop.budget }
        calls += 1
    }

    mutating func check() throws {
        guard clusterReads < 12 else { throw Stop.budget }
        clusterReads += 1
    }

    mutating func refreshed() throws {
        guard refreshes < 2 else { throw Stop.changed }
        refreshes += 1
        review = true
    }

    mutating func consume(_ action: AIDecisionAction, allowed: Bool, scope: AIPodScope, localOnly: Bool = false,
                          podRelation: AIPodRelationPath? = nil) throws {
        guard calls < 3, reads < 2, consumed.insert(action).inserted else { throw Stop.budget }
        guard allowed else {
            outcomes.append(action.rawValue + ":unavailable")
            return
        }
        let cost = AIToolRegistry.cost(action, scope: scope, podRelation: podRelation)
        guard clusterReads + cost + 1 <= 12 else { throw Stop.budget }
        clusterReads += cost
        reads += 1
        if !localOnly && !grants.contains(action) { review = true }
    }

    enum Stop: Error { case budget, changed, revoked, declined, expired }
}

/// A run retains its origin for its entire lifetime. The current tab is never
/// consulted when preparing inputs, choosing a target, or committing results.
@MainActor
private final class AIInvestigationRun {
    typealias Stop = AIInvestigationPolicy.Stop
    let id = UUID()
    let turnID = UUID()
    let submitted = Date()
    let owner: DesktopAIAssistant
    let state: AIConversationSession
    let scope: AIPodScope
    let config: AIProviderConfiguration
    let identity: AIConnectionIdentity
    let seed: AIRequestPreview
    let excluded: Set<AIEvidence.Kind>
    let keys: String
    let supplied: (any AIModelClient)?
    let history: [AIDiagnosisTurn]
    let goalMode: Bool
    let localOnly: Bool
    let readDuration: AIGrantDuration
    let sendDuration: AIGrantDuration
    let reuseRead: Bool
    let reuseSend: Bool
    let guidedRepair: Bool
    private var deepService: Bool { guidedRepair && scope.pod.kind == .services }
    let relationPath: AIPodRelationPath?
    var relationIssue: String?
    var localRelation: AIPodSnapshot?
    let goalLogGrant: AIGoalLogTarget?
    var goalLog: (target: AIGoalLogTarget, evidence: AILogEvidence)?
    var analysis: CrashLoopEvidence.LogAnalysis?
    var goalLogIssue: String?
    var goalEventIssue: String?
    let language = StudioLanguage.preference.resolved()
    let investigation: CrashLoopCase?
    var policy: AIInvestigationPolicy
    var snapshot: AIPodSnapshot
    var log: AILogEvidence?
    var revision: Int
    var remaining = Duration.seconds(240)
    var timer: Task<Void, Never>?
    var runningSince = ContinuousClock.now

    init(owner: DesktopAIAssistant, state: AIConversationSession, scope: AIPodScope, snapshot: AIPodSnapshot,
         config: AIProviderConfiguration, identity: AIConnectionIdentity, seed: AIRequestPreview, events: Bool,
         automatic: Bool, goalMode: Bool, goalLogGrant: AIGoalLogTarget?,
         readDuration: AIGrantDuration, sendDuration: AIGrantDuration, reuseRead: Bool, reuseSend: Bool,
         localOnly: Bool, related: Bool, guidedRepair: Bool, client: (any AIModelClient)?) {
        self.owner = owner
        self.state = state
        self.scope = scope
        self.snapshot = snapshot
        self.config = config
        self.identity = identity
        self.seed = seed
        self.supplied = client
        self.goalMode = goalMode
        self.localOnly = localOnly
        self.guidedRepair = goalMode && guidedRepair
        relationPath = goalMode && scope.isPod && !AIWorkRequest.primaryOnly(state.question)
            ? AIPodRelationPath.suggested(for: state.question) ?? (related ? .owner : nil) : nil
        self.readDuration = readDuration
        self.sendDuration = sendDuration
        self.reuseRead = reuseRead
        self.reuseSend = reuseSend
        let target = AIGoalLogTarget.planned(in: snapshot, question: state.question, focus: seed.pageFocus)
        self.goalLogGrant = goalMode && goalLogGrant == target ? goalLogGrant : nil
        excluded = state.excluded
        keys = owner.customKeys
        history = goalMode ? [] : state.turns.filter { seed.plan.included.contains($0.id) }
        revision = state.revision
        log = goalMode || excluded.contains(.log) || AITaskPlan.exclusions(in: state.question).contains(.log) ? nil : state.log
        investigation = owner.activeInvestigation?().flatMap { $0.scope == scope && snapshot.capturedAt >= $0.started ? $0 : nil }
        var grants = Set<AIDecisionAction>()
        if events { grants.insert(.podWarnings) }
        if goalMode && related { grants.insert(.relatedSummary) }
        policy = .init(grants: grants, automatic: automatic, primaryOnly: AIWorkRequest.primaryOnly(state.question))
        policy.finalOnly = AITaskPlan.existingOnly(state.question)
        policy.review = seed.requiresConfirmation || state.needsReview || state.refreshSummary?.isEmpty == false
        if goalMode, !excluded.contains(.log), let target, let attached = state.log,
           snapshot.focusingCurrentLog(on: seed.pageFocus?.container).hasMatchingLog(target.action),
           (seed.pageFocus?.isLogSelection != true || seed.pageFocus?.matches(attached) == true),
           (!seed.policy.strict || attached.strictAtCapture), attached.customKeysAtCapture == keys {
            goalLog = (target, attached)
        }
    }

    func start() {
        state.generation = id
        state.investigation = .init(id: id, question: seed.input.question)
        state.investigation?.localLogOnly = goalMode
        state.investigation?.guidedRepair = guidedRepair
        state.investigation?.relationPath = relationPath
        if goalMode {
            owner.rememberStatus(state, duration: readDuration, goal: id)
            if policy.grants.contains(.podWarnings), goalReadStillAllowed(.podWarnings) {
                owner.rememberRead(state, action: .podWarnings, duration: readDuration, goal: id)
            }
            if !scope.isPod, !deepService, policy.grants.contains(.relatedSummary), goalReadStillAllowed(.relatedSummary) {
                owner.rememberRead(state, action: .relatedSummary, duration: readDuration, goal: id)
            }
            if let target = goalLogGrant, goalReadStillAllowed(target.action) {
                owner.rememberRead(state, action: target.action, target: target, duration: readDuration, goal: id)
            }
        }
        state.questionCount += 1
        if state.firstQuestion == nil { state.firstQuestion = turnID }
        state.timeline.begin(id: id, turnID: turnID, provider: seed.configuration, historical: false,
            snapshot: snapshot.capturedAt, bytes: 0, evidence: seed.input.evidence.count,
            full: seed.plan.full, summarized: seed.plan.summarized, excluded: seed.plan.excluded,
            question: state.questionCount, revision: revision,
            sourceNumbers: Dictionary(uniqueKeysWithValues: state.turns.map { ($0.id, $0.number) }))
        state.preflightDraft = state.question
        state.question = ""
        state.retry = nil
        state.issue = nil
        state.sendingConfiguration = config
        state.sendPolicy = seed.policy
        state.sendKeys = keys
        state.phase = .sending
        state.page = .conversation
        state.collectionStarted = .now
        state.progressText = studioText("正在核对证据…")
        state.task = Task { await self.execute() }
    }

    private var goal: String { state.investigation?.question ?? seed.input.question }
    private var requestText: String { state.preflightDraft ?? goal }
    private var plannedLog: AIGoalLogTarget? {
        AIGoalLogTarget.planned(in: snapshot, question: requestText, focus: seed.pageFocus)
    }

    private func source(for action: AIDecisionAction) -> AIPodSnapshot {
        if deepService && action == .relatedSummary { return snapshot.withoutServiceRelation() }
        if goalMode && action == .currentLog { return snapshot.focusingCurrentLog(on: seed.pageFocus?.container) }
        return snapshot
    }
    private var sendExclusions: Set<AIEvidence.Kind> {
        excluded.union(AITaskPlan.exclusions(in: requestText))
    }
    private var goalRevision: Int { state.investigation?.goalRevision ?? 0 }

    private func verify() throws {
        try Task.checkCancellation()
        guard state.generation == id, state.investigation?.active == true, owner.isEnabled, !state.expired,
              state.scope == scope, state.excluded == excluded, state.related.isEmpty,
              state.omitted.isDisjoint(with: seed.plan.included), owner.customKeys == keys,
              AIPrivacyPolicy.load(scope.connection, from: owner.defaults) == seed.policy,
              owner.provider(for: state) == config, identity.matches(try config.resolvedForConversation())
        else { throw Stop.revoked }
        if let log, (seed.policy.strict && !log.strictAtCapture) || log.customKeysAtCapture != keys {
            throw Stop.revoked
        }
    }

    private func transition(_ phase: AIInvestigation.Phase, _ title: String) {
        state.investigation?.phase = phase
        state.investigation?.stage = title
        state.progressText = title
    }

    private func armTimer(waiting: Bool = false) {
        timer?.cancel()
        let now = ContinuousClock.now
        if waiting { remaining -= runningSince.duration(to: now) }
        else { runningSince = now }
        let duration = waiting ? Duration.seconds(600) : remaining
        timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, state.generation == id, state.investigation?.active == true else { return }
            let task = state.task
            state.decisionWaiter?.resume(throwing: Stop.expired)
            state.decisionWaiter = nil
            end(Stop.expired)
            task?.cancel()
        }
    }

    private func ask(send: AIRequestPreview? = nil, read: AIDecisionAction? = nil, purpose: String? = nil) async throws -> Bool {
        try verify()
        armTimer(waiting: true)
        let began = ContinuousClock.now
        let title = send == nil ? studioText("等待确认读取") : studioText("等待确认发送")
        transition(.awaitingApproval, title)
        state.unread = owner.current !== state
        state.investigation?.approvalID = UUID()
        state.approvalDuration = .once
        state.investigation?.approval = send
        state.investigation?.requested = read
        state.investigation?.purpose = purpose
        if let read, goalMode, let target = plannedLog, read == target.action {
            state.investigation?.logLabel = target.label
        } else if read == .previousLog, let exit = snapshot.failure {
            state.investigation?.logLabel = exit.container + " · " + (exit.finished ?? exit.status)
        }
        let revision = goalRevision
        let granted = try await withCheckedThrowingContinuation { state.decisionWaiter = $0 }
        try verify()
        armTimer()
        if goalRevision != revision {
            state.investigation?.record(studioText("发送内容已变化，请重新预览。"), since: began)
            return false
        }
        state.investigation?.record(title, detail: granted ? studioText("已允许") : studioText("已拒绝"), since: began)
        return granted
    }

    private func slot(_ pool: AIRunCoordinator.Pool) async throws -> UUID {
        try verify()
        let waiting = !pool.hasCapacity
        let start = ContinuousClock.now
        if waiting {
            transition(.queued, studioText("正在排队…"))
            armTimer(waiting: true)
        }
        let lease = try await pool.acquire()
        do {
            try verify()
            if waiting {
                armTimer()
                state.investigation?.record(studioText("排队"), since: start)
            }
            return lease
        } catch {
            pool.release(lease)
            throw error
        }
    }

    private var builder: AIRequestBuilder {
        AIRequestBuilder(scope: scope, snapshot: snapshot, policy: seed.policy)
    }

    private func build(_ context: AIDecisionContext) throws -> AIRequestPreview {
        let exclusions = sendExclusions
        let items = snapshot.evidence.filter {
            !exclusions.contains($0.kind) && !(goalMode && ($0.kind == .log || ((scope.isPod || deepService) && $0.source == .related))) &&
                !(policy.primaryOnly && ($0.source == .related || $0.source == .revision))
        }
        // A previous question, reply, or selected finding may quote a log.
        // Goal mode uses only sources from this run.
        var plan = goalMode ? AIMemoryPlan() : seed.plan
        plan.sessionID = state.id
        plan.remember = seed.plan.remember
        plan.revision = revision
        let draft = try builder.build(configuration: seed.configuration, question: goal,
            evidence: items, notices: (exclusions.contains(.event) ? [] : snapshot.notices) +
                (policy.primaryOnly || exclusions.contains(.status) ? [] : snapshot.relationNotices) +
                (goalMode || exclusions.contains(.log) ? [] : snapshot.logNotices),
            logTime: log?.capturedAt, history: history, changes: [], language: language,
            plan: plan, decision: context, pageFocus: seed.pageFocus?.isLogSelection == true && goalMode ? nil : seed.pageFocus)
        guard draft.canSend else { throw AIModelError.requestTooLarge }
        return draft
    }

    /// Before every invocation, including after waiting for a slot, verify the
    /// same UID and the exact exit. A refresh never replays optional reads.
    private func preflight() async throws -> Bool {
        let pool = owner.coordinator.tools
        let lease = try await slot(pool)
        defer { pool.release(lease) }
        try verify()
        try policy.check()
        let began = ContinuousClock.now
        let title = studioText("核对当前资源")
        transition(.checking, title)
        state.timeline.beginRead(id: id, kind: scope.pod.kind, related: false)
        let row: DesktopResourceRow
        do {
            row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            try verify()
            guard row.reference == scope.pod,
                  !(localRelation?.differs(from: row) ?? false), !snapshot.differs(from: row) || policy.calls == 0 && log == nil else { throw Stop.changed }
            if let exit = log?.exit, PreviousExit(row, container: exit.container) != exit { throw Stop.changed }
            if let target = goalLog?.target, !target.matches(row) { throw Stop.changed }
        } catch {
            state.timeline.endRead(id: id, result: .changed)
            try verify()
            throw Stop.changed
        }
        state.timeline.endRead(id: id, result: .verified)
        state.investigation?.record(title, since: began)
        guard snapshot.differs(from: row) || !fresh else { return true }
        try policy.refreshed()
        // Rebuild current state from this very read, never relabel older
        // metrics, relation summaries or events with a fresh timestamp.
        snapshot = scope.isPod
            ? try AIPodSnapshot.pod(row: row, warnings: nil, log: log, metric: owner.metricForScope?(scope))
            : AIResourceDiagnosis.statusSnapshot(row)
        localRelation = nil
        state.investigation?.relationSummary = nil
        revision += 1
        policy.outcomes.removeAll()
        state.investigation?.record(studioText("已重新采集资源快照。"))
        return false
    }

    private var fresh: Bool { (0..<30).contains(Date().timeIntervalSince(snapshot.capturedAt)) }

    private func decide(_ draft: AIRequestPreview, context: AIDecisionContext, goalVersion: Int,
                        reusingSend: Bool, duration: AIGrantDuration) async throws -> AIDecision? {
        let pool = owner.coordinator.models
        let lease = try await slot(pool)
        defer { pool.release(lease) }
        guard goalVersion == goalRevision, try await preflight(), goalVersion == goalRevision else { return nil }
        try verify()
        if reusingSend && !owner.allowsSend(state, draft: draft, goal: id) { throw Stop.revoked }
        let client = try supplied ?? seed.configuration.makeClient(frozen: true)
        try policy.call()
        if goalMode && !reusingSend {
            owner.rememberSend(state, draft: draft, duration: duration, goal: id)
        }
        state.preflightDraft = nil
        state.investigation?.calls = policy.calls
        let title = studioText("模型决策") + " #\(policy.calls)"
        transition(.invoking, title)
        state.timeline.advance(id: id, to: .preparing)
        state.timeline.account(id: id, bytes: draft.byteCount, evidence: draft.input.evidence.count)
        let began = ContinuousClock.now
        let response = try await client.complete(draft.messages) { [weak self] event in
            await self?.progress(event)
        }
        try verify()
        transition(.validating, studioText("正在校验回复…"))
        state.investigation?.record(title, detail: "\(draft.byteCount) B", since: began)
        return try AIDecision.decode(response, options: context.options, evidence: draft.input.evidence) { text in
            let masked = self.builder.mask(text)
            return self.fresh ? masked : DesktopAIAssistant.historicalText(masked)
        }
    }

    private func progress(_ event: AIModelProgress) {
        guard state.generation == id, state.investigation?.phase == .invoking else { return }
        switch event {
        case .invoking: state.timeline.advance(id: id, to: .waiting)
        case .receiving: state.timeline.advance(id: id, to: .receiving)
        }
    }

    private func read(_ action: AIDecisionAction, purpose: String, goalTarget: AIGoalLogTarget? = nil) async throws {
        let title: String = switch action {
        case .podWarnings: AIEvidence.Kind.event.title
        case .previousLog: PodCheck.previousLog.title
        case .currentLog: studioText("读取当前日志（最近 5 分钟，最多 100 行）")
        case .relatedSummary: studioText("关联资源")
        }
        let granted = policy.grants.contains(action) || (goalTarget != nil && goalTarget == goalLogGrant)
        let privateRelation = goalMode && (scope.isPod || deepService) && action == .relatedSummary
        let remembered = !privateRelation && !granted && goalMode && reuseRead &&
            owner.allowsRead(state, action: action, target: goalTarget, goal: id)
        let allowed: Bool
        if granted || remembered { allowed = true }
        else {
            allowed = try await ask(read: action, purpose: purpose)
            if allowed && goalMode && !privateRelation {
                owner.rememberRead(state, action: action, target: goalTarget,
                                   duration: state.investigation?.approvalDuration ?? .once, goal: id)
            }
        }
        try verify()
        // An operator or a slow model may have spent the lifetime of S1.
        // Refresh it before acquiring new evidence so that the new observation survives.
        if allowed && !fresh { _ = try await preflight() }
        try policy.consume(action, allowed: allowed, scope: scope, localOnly: goalTarget != nil || privateRelation,
                           podRelation: relationPath)
        guard allowed else {
            state.investigation?.record(title, detail: studioText("已拒绝"))
            if goalMode { recordGoalIssue(action, detail: studioText("用户跳过本次读取")) }
            return
        }
        let pool = owner.coordinator.tools
        let lease = try await slot(pool)
        defer { pool.release(lease) }
        try verify()
        if goalMode && !goalReadStillAllowed(action) { return }
        if remembered && !owner.allowsRead(state, action: action, target: goalTarget, goal: id) { throw Stop.revoked }
        if let goalTarget, plannedLog != goalTarget { throw Stop.changed }
        let source = source(for: action)
        guard AIToolRegistry.available(scope: scope, snapshot: source, excluded: goalMode ? goalReadExclusions : sendExclusions,
                                      includeCurrentLog: goalMode, podRelation: relationPath).contains(action)
        else { throw Stop.revoked }
        transition(.reading, title)
        state.investigation?.reads = policy.reads
        let began = ContinuousClock.now
        let result = try await AIToolRegistry.execute(action, scope: scope, snapshot: source,
                                                      strict: seed.policy.strict, includeCurrentLog: goalMode,
                                                      preferredUID: seed.pageFocus?.warningUID, podRelation: relationPath,
                                                      serviceBackends: deepService)
        try verify()
        if goalMode && !goalReadStillAllowed(action) { return }
        transition(.observing, title)
        let detail: String
        switch result.outcome {
        case .successWithData, .successEmpty:
            if let goalTarget {
                if let evidence = result.log {
                    goalLog = (goalTarget, evidence)
                    detail = studioText("已获取匹配的日志，仅在本机分析")
                } else {
                    detail = studioText("对应容器没有可用日志输出")
                    recordGoalIssue(action, detail: detail)
                }
                break
            }
            if privateRelation {
                // Never promote a one-time owner/endpoint check to the
                // conversation snapshot. A subsequent question must not inherit it.
                localRelation = result.snapshot
                detail = result.outcome == .successEmpty ? studioText("已检查，0 条") : studioText("已获取证据")
                break
            }
            guard AIEvidenceStore.changed(from: snapshot, to: result.snapshot) else {
                policy.finalOnly = true
                state.investigation?.record(title, detail: studioText("没有新证据"), since: began)
                return
            }
            snapshot = result.snapshot
            if let attached = result.log { log = attached }
            revision += 1
            detail = result.outcome == .successEmpty ? studioText("已检查，0 条") : studioText("已获取证据")
        case .forbidden: detail = studioText("无读取权限")
        case .timeout: detail = studioText("连接超时")
        case .unavailable: detail = studioText("无法读取")
        case .changed: throw Stop.changed
        }
        if result.outcome != .successWithData && result.outcome != .successEmpty {
            if goalMode { recordGoalIssue(action, detail: detail) }
            if action == .podWarnings || (action == .relatedSummary && !privateRelation), AIEvidenceStore.changed(from: snapshot, to: result.snapshot) {
                snapshot = result.snapshot
                revision += 1
            }
        }
        policy.outcomes.append(action.rawValue + ":" + result.outcome.rawValue)
        state.investigation?.record(title, detail: detail, since: began)
    }

    private func recordGoalIssue(_ action: AIDecisionAction, detail: String) {
        switch action {
        case .previousLog, .currentLog: goalLogIssue = detail
        case .podWarnings: goalEventIssue = detail
        case .relatedSummary: relationIssue = detail
        }
    }

    private var goalReadExclusions: Set<AIEvidence.Kind> {
        excluded.union(AITaskPlan.readExclusions(in: requestText))
    }

    private func goalReadStillAllowed(_ action: AIDecisionAction) -> Bool {
        guard !AITaskPlan.existingOnly(requestText) else { return false }
        if action == .relatedSummary {
            return !policy.primaryOnly && !AIWorkRequest.primaryOnly(requestText) &&
                !goalReadExclusions.contains(.status) && (!scope.isPod || relationPath != nil)
        }
        return !goalReadExclusions.contains(action == .podWarnings ? .event : .log)
    }

    /// Re-evaluate after every observation. A permission alone is not a reason to
    /// read a source. Only this controller sees local signals, never the provider.
    private var eventPurpose: String? {
        if seed.pageFocus?.warningUID != nil {
            return studioText("核对所选告警和当前 Pod 是否匹配。")
        }
        if !scope.isPod {
            guard policy.grants.contains(.podWarnings) ||
                    requestText.range(of: #"告警|事件|\b(?:events?|warnings?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            else { return nil }
            return studioText("核对当前资源的告警与时间。")
        }
        switch snapshot.failure?.kind {
        case .memory, .image, .configuration:
            return studioText("核对与当前 Pod 相关的告警和时间。")
        case .crash, nil:
            if guidedRepair && (snapshot.hasUnreadyProbedContainer ||
                requestText.range(of: #"探针|\b(?:readiness|liveness|startup|probes?)\b"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil) {
                return studioText("对照探针告警、容器状态和退出时间。")
            }
            if !snapshot.isRunningPod && snapshot.failure == nil {
                return studioText("检查调度和容器启动事件。")
            }
            if analysis?.needsEvents == true && !goalReadExclusions.contains(.log) {
                return studioText("结合告警时间核对本机日志线索。")
            }
            if snapshot.failure?.code == 137 || goalLogIssue != nil ||
                (analysis?.signals.isEmpty == true && !goalReadExclusions.contains(.log)) {
                return studioText("现有线索不足，核对 Pod 告警。")
            }
            if requestText.range(of: #"告警|事件|\b(?:events?|warnings?)\b"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil {
                return studioText("核对与当前 Pod 相关的告警和时间。")
            }
            return nil
        }
    }

    private func prepareGoalEvidence() async throws {
        if goalLog?.target != plannedLog || goalReadExclusions.contains(.log) {
            goalLog = nil
            analysis = nil
        }
        if let target = plannedLog, goalLog == nil, goalReadStillAllowed(target.action) {
            if seed.pageFocus?.isLogSelection == true, state.log?.container != target.container {
                goalLogIssue = studioText("所选片段与目标容器不匹配，请重新选择。")
            } else {
                try await prepareGoalRead(target.action, purpose: studioText("核对故障容器的日志并在本机提取线索。"),
                                          target: target)
            }
        }
        if let goalLog, goalLog.target == plannedLog, !goalReadExclusions.contains(.log), analysis == nil {
            let title = studioText("在本机分析日志")
            transition(.observing, title)
            analysis = CrashLoopEvidence.localLogAnalysis(in: goalLog.evidence)
            state.investigation?.record(title)
        }
        if goalReadStillAllowed(.relatedSummary), source(for: .relatedSummary).relationOutcome == nil, localRelation == nil {
            try await prepareGoalRead(.relatedSummary, purpose: studioText("核对同一命名空间中直接关联的资源状态。"))
        }
        if let purpose = eventPurpose, snapshot.eventOutcome == nil, goalReadStillAllowed(.podWarnings) {
            try await prepareGoalRead(.podWarnings, purpose: purpose)
        }
    }

    private func prepareGoalRead(_ action: AIDecisionAction, purpose: String,
                                 target: AIGoalLogTarget? = nil) async throws {
        guard !policy.consumed.contains(action), !policy.finalOnly, goalReadStillAllowed(action),
              AIToolRegistry.available(scope: scope, snapshot: source(for: action), excluded: goalReadExclusions,
                                       includeCurrentLog: true, podRelation: relationPath).contains(action) else { return }
        guard policy.reads < 2, policy.clusterReads + AIToolRegistry.cost(action, scope: scope, podRelation: relationPath) + 2 <= 12 else {
            recordGoalIssue(action, detail: studioText("已达调查次数上限"))
            return
        }
        try await read(action, purpose: purpose, goalTarget: target)
    }

    /// A final with an explicit event gap can trigger one bounded retry. Free text
    /// never supplies a target, parameters or a grant. Only retry on new evidence.
    private func supplementFinal(_ answer: AIDiagnosis, context: AIDecisionContext) async throws -> Bool {
        guard goalMode, context.options.contains(where: { $0.kind == .podWarnings }),
              answer.checks?.contains("events") == true ||
                answer.missingInformation?.range(of: #"告警|事件|\b(?:events?|warnings?)\b"#,
                    options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        let old = snapshot
        try await prepareGoalRead(.podWarnings, purpose: studioText("结论仍缺少告警证据，核对后重新判断。"))
        return snapshot.collectedEvents && AIEvidenceStore.changed(from: old, to: snapshot)
    }

    private var goalEvidenceGap: String? {
        var gaps = [String]()
        if goalReadStillAllowed(.relatedSummary) {
            let source = localRelation ?? self.source(for: .relatedSummary)
            if let relationIssue {
                gaps.append(studioText("关联证据缺失 · \(relationIssue)"))
            } else if source.observations[.relatedSummary]?.isFresh(at: .now) != true {
                gaps.append(studioText("未取得有效的关联资源证据。"))
            } else if source.evidence.contains(where: { $0.source == .related && $0.truncated }) {
                gaps.append(studioText("关联检查范围已截断，请继续核对其余对象。"))
            }
        }
        if !fresh { gaps.append(studioText("资源快照已过期，请刷新后再确认当前状态。")) }
        if let target = plannedLog {
            if goalLog?.target != target || goalReadExclusions.contains(.log) {
                let reason: String
                if goalReadExclusions.contains(.log) { reason = studioText("本轮排除了日志") }
                else if AITaskPlan.existingOnly(requestText) { reason = studioText("本轮仅分析已有证据") }
                else { reason = goalLogIssue ?? studioText("尚未取得匹配容器实例的日志") }
                gaps.append(studioText("日志证据缺失 · \(reason)"))
            } else if analysis?.conflict == true ||
                        (analysis?.signals.subtracting([.application]).isEmpty != false && matchedProbe == nil) {
                // Details belong only in the local supplement, never in model history.
                gaps.append(studioText("现有证据不足以确认故障原因，请核对故障时间和容器实例。"))
            }
        } else if seed.pageFocus?.warningUID == nil {
            if snapshot.failure?.kind == .crash || (snapshot.failure == nil && AIGoalLogTarget.requestsPrevious(requestText)) {
                gaps.append(studioText("缺少可核对的退出记录，无法确定要读取的上次日志。"))
            } else if snapshot.failure == nil && snapshot.isRunningPod {
                gaps.append(studioText("无法唯一确定运行中的目标容器。请选择故障容器及对应时间的日志。"))
            }
        }
        if snapshot.failure?.code == 137 && snapshot.failure?.kind != .memory {
            gaps.append(studioText("退出码 137 不能单独证明 OOM。请核对终止原因、内存曲线和强制停止事件。"))
        }
        if eventPurpose != nil || goalEventIssue != nil || policy.consumed.contains(.podWarnings) {
            var reason: String?
            if goalReadExclusions.contains(.event) { reason = studioText("本轮排除了事件") }
            else if let goalEventIssue { reason = goalEventIssue }
            else if !snapshot.collectedEvents {
                switch snapshot.eventOutcome {
                case .forbidden: reason = studioText("无读取权限")
                case .timeout: reason = studioText("连接超时")
                case .unavailable, .changed: reason = studioText("无法读取")
                default: reason = studioText("尚未核对 Pod 告警")
                }
            } else if snapshot.observations[.podWarnings]?.isFresh(at: .now) != true {
                reason = studioText("告警证据已过期，请重新核对。")
            } else if let uid = seed.pageFocus?.warningUID, !snapshot.evidence.contains(where: { $0.eventUID == uid }) {
                reason = studioText("当前证据未匹配所选告警，请重新选择。")
            }
            if let reason { gaps.append(studioText("事件证据缺失 · \(reason)")) }
        }
        return gaps.isEmpty ? nil : gaps.joined(separator: "\n")
    }

    private var goalLocalFinding: String? {
        if !goalReadExclusions.contains(.log), let goalLog, goalLog.target == plannedLog, let analysis {
            let heading = goalLog.target.label + " · " + studioText("已在本机核对日志")
            var findings = [heading] + analysis.findings
            if goalLog.evidence.evidence.truncated { findings.append(studioText("日志已截取。")) }
            return findings.joined(separator: "\n")
        }
        switch snapshot.failure?.kind {
        case .memory:
            return studioText("优先核对终止原因、资源限制和退出前的内存峰值。日志仅作补充。")
        case .image, .configuration:
            return studioText("容器在启动前失败，优先核对事件。")
        case .crash, nil:
            return nil
        }
    }

    private func appendLocalFinding(_ summary: String, isSupplement: Bool = false) {
        state.localAnswers.append(.init(question: goal, summary: builder.mask(summary), isSupplement: isSupplement))
        if state.localAnswers.count > 100 { state.localAnswers.removeFirst() }
    }

    private var matchedProbe: AIGoalProbe? {
        guard guidedRepair, !goalReadExclusions.contains(.event) else { return nil }
        return AIGoalProbe.detect(snapshot)
    }

    private func installFollowUp(complete: Bool) {
        guard goalMode else { return }
        if !policy.primaryOnly, let item = (localRelation ?? source(for: .relatedSummary)).evidence.first(where: { $0.source == .related }) {
            state.investigation?.relationSummary = builder.mask(item.text)
        }
        let container = snapshot.failure?.container ?? plannedLog?.container ??
            (snapshot.containerNames.count == 1 ? snapshot.containerNames.first : nil)
        let target = localRelation?.ownerDeployment ?? scope.pod
        if target.kind == .deployments || (target.kind == .pods && container != nil) {
            state.investigation?.recovery = .init(target: target, container: container)
        }
        guard guidedRepair, !policy.primaryOnly, !AIWorkRequest.primaryOnly(requestText) else { return }
        if deepService {
            guard goalReadStillAllowed(.relatedSummary), let localRelation,
                  let service = AIGoalService.diagnose(localRelation) else { return }
            state.investigation?.repairGuidance = service.guidance
            if service.needsVerification { state.investigation?.recovery = .init(target: target) }
            return
        }
        guard scope.isPod else { return }
        let probe = matchedProbe
        let eventsAllowed = !goalReadExclusions.contains(.event)
        switch snapshot.failure?.kind {
        case .memory:
            state.investigation?.repairGuidance = studioText("已记录 OOMKilled。核对退出前的内存峰值、限制和节点压力。若上限近期下调，可对比上一修订。若占用持续增长，请排查泄漏并复核配额。")
        case .image:
            let issue = eventsAllowed && snapshot.observations[.podWarnings]?.isFresh(at: .now) == true
                ? snapshot.goalImage ?? .unknown : AIGoalImageIssue.unknown
            state.investigation?.repairGuidance = issue.guidance
        case .crash, nil:
            state.investigation?.repairGuidance = probe?.guidance
        case .configuration: break
        }
        guard complete else { return }
        if snapshot.failure?.kind == .crash, probe == nil, !goalReadExclusions.contains(.log),
           analysis?.conflict == false, analysis?.signals.contains(.configuration) == true {
            state.investigation?.repairSignal = .init(exit: snapshot.failure, log: goalLog?.evidence)
        } else if eventsAllowed, snapshot.failure?.kind != .crash ||
                    (analysis?.conflict == false && analysis?.signals.subtracting([.application, .probe]).isEmpty == true) {
            state.investigation?.repairSignal = .init(snapshot: snapshot, probe: probe)
        }
    }

    private func finishLocally() {
        let gap = goalEvidenceGap
        installFollowUp(complete: gap == nil)
        let title = gap == nil ? studioText("本机检查完成") : studioText("已给出初步判断")
        let facts = ["S1 · " + snapshot.status.title + " · " + snapshot.capturedAt.ISO8601Format(),
                     goalReadExclusions.contains(.event) ? nil : snapshot.warningCount.map { studioText("告警事件") + " \($0)" }]
        let result = facts + [goalLocalFinding, state.investigation?.relationSummary, gap]
        appendLocalFinding(result.compactMap { $0 }.joined(separator: "\n"))
        state.investigation?.record(title, detail: gap ?? "")
        transition(gap == nil ? .completed : .partial, title)
        state.timeline.finish(id: id, outcome: .local)
        state.preflightDraft = nil
        state.unread = owner.current !== state
        state.finish()
    }

    private func execute() async {
        armTimer()
        defer {
            timer?.cancel()
            if state.generation == id, !Task.isCancelled { owner.drainReadyTasks() }
        }
        do {
            while policy.calls < 3 {
                try verify()
                transition(.preparing, studioText("正在准备请求…"))
                if !fresh {
                    _ = try await preflight()
                    try verify()
                }
                if goalMode {
                    try await prepareGoalEvidence()
                    try verify()
                    if localOnly {
                        guard try await preflight() else { continue }
                        finishLocally()
                        return
                    }
                }
                let goalVersion = goalRevision
                if goalVersion > 0 { policy.review = true }
                var omitted = goalMode ? goalReadExclusions : sendExclusions
                if goalMode && snapshot.eventOutcome != nil { omitted.insert(.event) }
                if AITaskPlan.existingOnly(requestText) { policy.finalOnly = true }
                let context = policy.context(scope, snapshot, omitted, goalMode: goalMode)
                let draft = try build(context)
                let reusing = goalMode && reuseSend && goalVersion == 0 && !draft.requiresConfirmation &&
                    !seed.requiresConfirmation && !state.reviewProviderChange && owner.allowsSend(state, draft: draft, goal: id)
                var duration = sendDuration
                if !reusing && (policy.needsReview(draft) || (goalMode && draft.policy.strict && config.mode != .cli)) {
                    let accepted = try await ask(send: draft)
                    guard goalVersion == goalRevision else { continue }
                    guard accepted else { throw Stop.declined }
                    duration = state.investigation?.approvalDuration ?? .once
                }
                guard let decision = try await decide(draft, context: context, goalVersion: goalVersion,
                                                      reusingSend: reusing, duration: duration) else { continue }
                try verify()
                switch decision {
                case .read(let option, let purpose):
                    try await read(option.kind, purpose: purpose)
                case .final(let answer):
                    if try await supplementFinal(answer, context: context) { continue }
                    try verify()
                    finish(answer, draft: draft)
                    return
                }
            }
            throw Stop.budget
        } catch {
            if state.generation == id, state.investigation?.active == true { end(error) }
            else if policy.calls > 0 { state.timeline.discarded(id: id) }
        }
    }

    private func finish(_ answer: AIDiagnosis, draft: AIRequestPreview) {
        transition(.committing, studioText("正在校验回复…"))
        state.timeline.advance(id: id, to: .validating)
        if revision != state.revision {
            state.priorSnapshot = state.snapshot
            state.revisions[state.revision] = state.snapshot
            if state.revisions.count > 8, let oldest = state.revisions.keys.min() { state.revisions[oldest] = nil }
            state.revision = revision
            state.snapshot = snapshot
            state.log = snapshot.evidence.contains { $0.kind == .log } ? (log ?? state.log) : nil
            if !snapshot.evidence.contains(where: { $0.source == .revision }) {
                state.revisionEvidence = nil
                state.revisionCapturedAt = nil
            }
            state.timeline.snapshot(snapshot.capturedAt, revision: revision)
        }
        state.refreshSummary = nil
        state.needsReview = false
        state.reviewDraft = false
        state.reviewProviderChange = false
        state.reference = nil
        state.includeHistory = true
        state.remember = true
        state.declinedMaterials = true
        var gap = goalMode ? goalEvidenceGap : nil
        if goalMode, gap == nil, seed.pageFocus?.warningUID != nil,
           !draft.input.evidence.contains(where: { $0.kind == .event && answer.evidenceIDs.contains($0.id) }) {
            gap = studioText("回复未引用所选告警，请对照原始事件核实。")
        }
        installFollowUp(complete: gap == nil && answer.missingInformation == nil)
        let final: AIDiagnosis
        if goalMode && (gap != nil || answer.missingInformation != nil) {
            state.investigation?.record(studioText("证据不完整"), detail: gap ?? studioText("模型提示仍需补充证据。"))
            transition(.partial, studioText("已给出初步判断"))
            final = .init(summary: studioText("初步判断") + " · " + answer.summary,
                          evidenceIDs: answer.evidenceIDs, nextSteps: answer.nextSteps,
                          missingInformation: [gap, answer.missingInformation].compactMap { $0 }.joined(separator: "\n"),
                          observations: answer.observations, hypotheses: answer.hypotheses,
                          recoveryChecks: answer.recoveryChecks, checks: answer.checks)
        } else {
            state.investigation?.record(studioText("调查完成"))
            transition(.completed, studioText("调查完成"))
            final = answer
        }
        let attempt = AIConversationAttempt(id: id, turnID: turnID, configuration: seed.configuration, preview: draft,
            historical: false, keys: keys, excluded: sendExclusions, ordinal: state.questionCount)
        owner.commitAnswer(state, attempt: attempt, snapshot: snapshot, submittedAt: submitted, sourceLog: log,
                           diagnosis: final, investigation: investigation, revisionDate: state.revisionCapturedAt)
        if goalMode, let finding = goalLocalFinding { appendLocalFinding(finding, isSupplement: true) }
    }

    /// No unverified model output is ever used to construct a partial answer.
    private func end(_ error: Error) {
        let reason: String
        let invalid: Bool
        switch error {
        case Stop.changed, is ResourceMutationFailure:
            invalid = true
            reason = studioText("资源身份已变化或无法核实。请重新选择资源，原对话保留供参考。")
        case Stop.revoked:
            invalid = true
            reason = studioText("读取范围已更改，调查已停止。")
        case Stop.declined:
            invalid = false
            reason = studioText("已停止发送，仅保留本机检查结果。")
        case Stop.budget, Stop.expired:
            invalid = false
            reason = studioText("调查已达时间或次数上限。")
        default:
            invalid = false
            reason = (error as? AIModelError)?.localizedDescription ?? studioText("无法读取")
        }
        state.timeline.finish(id: id, outcome: policy.calls > 0 ? .failed : .blocked, error: error as? AIModelError)
        state.investigation?.clearApproval()
        state.investigation?.record(reason)
        if invalid {
            state.needsReview = true
            transition(.invalidated, studioText("调查已停止"))
            state.issue = reason
        } else {
            transition(.partial, studioText("调查未完成"))
            let facts = [snapshot.capturedAt.ISO8601Format(), snapshot.status.title,
                         sendExclusions.contains(.event) ? nil : snapshot.warningCount.map { studioText("告警事件") + " \($0)" }]
            let local = goalMode ? [goalLocalFinding, goalEvidenceGap].compactMap { $0 } : []
            let summary = ([facts.compactMap { $0 }.joined(separator: " · "), reason] + local).joined(separator: "\n")
            appendLocalFinding(summary)
        }
        state.unread = owner.current !== state
        state.finish()
    }
}
