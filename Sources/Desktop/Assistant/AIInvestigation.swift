import Foundation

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
                            client: (any AIModelClient)? = nil) {
        let state = current
        let text = question.trimmed
        let intent = AITaskPlan.Intent.classify(text)
        guard isEnabled, !expired, phase == .idle, !state.hasTask, state.queue.isEmpty,
              failedTarget == nil, !state.unfinishedLimitReached, state.recoverySource == nil,
              let scope, scope.mode == .resource, scope.isPod, scope.pod.uid?.isEmpty == false,
              let snapshot, snapshot.identity == scope.pod, !excluded.contains(.status),
              !historicalMode, !compare, related.isEmpty, !text.isEmpty, !questionTooLong,
              intent == .diagnose || intent == .compare, provider(for: state) == config,
              client != nil || canInvestigate(config), !offlineOnly || config.mode == .cli
        else { return }
        excluded.formUnion(AITaskPlan.exclusions(in: text))
        guard let draft = preview(for: config), draft.canSend,
              let resolved = try? config.resolvedForConversation(), resolved == draft.configuration,
              let identity = try? AIConnectionIdentity(resolved)
        else {
            state.issue = preview(for: config)?.issue ?? studioText("请先核对目标和 AI 服务，问题已保留。")
            return
        }
        let run = AIInvestigationRun(owner: self, state: state, scope: scope, snapshot: snapshot,
            config: config, identity: identity, seed: draft, events: events,
            automatic: automatic, goalMode: goalMode, goalLogGrant: goalLogGrant, client: client)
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

    func approveInvestigation(_ id: UUID) { answerInvestigation(id, approved: true) }
    func skipInvestigation(_ id: UUID) { answerInvestigation(id, approved: false) }

    private func answerInvestigation(_ id: UUID, approved: Bool) {
        let state = current
        guard let run = state.investigation, run.phase == .awaitingApproval,
              run.approvalID == id, state.generation == run.id, let waiter = state.decisionWaiter else { return }
        state.decisionWaiter = nil
        state.investigation?.clearApproval()
        state.investigation?.phase = .preparing
        waiter.resume(returning: approved)
    }
}

enum AIGoalLogTarget: Equatable, Sendable {
    case previous(PreviousExit)
    case current(CurrentLogTarget)

    init?(_ snapshot: AIPodSnapshot) {
        switch snapshot.failure?.kind {
        case .crash:
            guard let target = snapshot.previousLogTarget else { return nil }
            self = .previous(target)
        case .memory, .image, .configuration:
            return nil
        case nil:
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

    func context(_ scope: AIPodScope, _ snapshot: AIPodSnapshot, _ excluded: Set<AIEvidence.Kind>) -> AIDecisionContext {
        let options: [AIDecisionOption]
        if calls >= 2 || reads >= 2 || finalOnly {
            options = []
        } else {
            let available = AIToolRegistry.available(scope: scope, snapshot: snapshot, excluded: excluded)
            options = available.filter { action in
                !consumed.contains(action) && !(action == .relatedSummary && primaryOnly) &&
                    clusterReads + AIToolRegistry.cost(action, scope: scope) + 2 <= 12
            }.map { action in
                .init(id: "op" + UUID().uuidString, kind: action, target: "T1",
                      access: grants.contains(action) ? "granted" : "ask")
            }
        }
        return .init(options: options, callsRemaining: 3 - calls, outcomes: outcomes)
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

    mutating func consume(_ action: AIDecisionAction, allowed: Bool, scope: AIPodScope) throws {
        guard calls < 3, reads < 2, consumed.insert(action).inserted else { throw Stop.budget }
        guard allowed else {
            outcomes.append(action.rawValue + ":unavailable")
            return
        }
        let cost = AIToolRegistry.cost(action, scope: scope)
        guard clusterReads + cost + 1 <= 12 else { throw Stop.budget }
        clusterReads += cost
        reads += 1
        if !grants.contains(action) { review = true }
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
    let goalLogGrant: AIGoalLogTarget?
    var goalLog: (target: AIGoalLogTarget, evidence: AILogEvidence)?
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
         automatic: Bool, goalMode: Bool, goalLogGrant: AIGoalLogTarget?, client: (any AIModelClient)?) {
        self.owner = owner
        self.state = state
        self.scope = scope
        self.snapshot = snapshot
        self.config = config
        self.identity = identity
        self.seed = seed
        self.supplied = client
        self.goalMode = goalMode
        self.goalLogGrant = goalMode && goalLogGrant == AIGoalLogTarget(snapshot) ? goalLogGrant : nil
        excluded = state.excluded
        keys = owner.customKeys
        history = goalMode ? [] : state.turns.filter { seed.plan.included.contains($0.id) }
        revision = state.revision
        log = goalMode || excluded.contains(.log) ? nil : state.log
        investigation = owner.activeInvestigation?().flatMap { $0.scope == scope && snapshot.capturedAt >= $0.started ? $0 : nil }
        var grants = Set<AIDecisionAction>()
        if events { grants.insert(.podWarnings) }
        policy = .init(grants: grants, automatic: automatic, primaryOnly: AIWorkRequest.primaryOnly(state.question))
        policy.finalOnly = AITaskPlan.existingOnly(state.question)
        policy.review = seed.requiresConfirmation || state.needsReview || state.refreshSummary?.isEmpty == false
        if goalMode, !excluded.contains(.log), let target = AIGoalLogTarget(snapshot), let attached = state.log,
           snapshot.hasMatchingLog(target.action),
           (!seed.policy.strict || attached.strictAtCapture), attached.customKeysAtCapture == keys {
            goalLog = (target, attached)
        }
    }

    func start() {
        state.generation = id
        state.investigation = .init(id: id, question: seed.input.question)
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
        state.investigation?.approval = send
        state.investigation?.requested = read
        state.investigation?.purpose = purpose
        if let read, goalMode, let target = AIGoalLogTarget(snapshot), read == target.action {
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
        let exclusions = goalMode ? goalReadExclusions : excluded
        let items = snapshot.evidence.filter {
            !exclusions.contains($0.kind) && !(goalMode && $0.kind == .log) &&
                !(policy.primaryOnly && ($0.source == .related || $0.source == .revision))
        }
        // A previous question, reply, or selected finding may quote a log.
        // Goal mode uses only sources from this run.
        var plan = goalMode ? AIMemoryPlan() : seed.plan
        plan.remember = seed.plan.remember
        plan.revision = revision
        let draft = try builder.build(configuration: seed.configuration, question: goal,
            evidence: items, notices: (exclusions.contains(.event) ? [] : snapshot.notices) +
                (goalMode || exclusions.contains(.log) ? [] : snapshot.logNotices),
            logTime: log?.capturedAt, history: history, changes: [], language: language,
            plan: plan, decision: context)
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
                  !snapshot.differs(from: row) || policy.calls == 0 && log == nil else { throw Stop.changed }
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
        snapshot = try AIPodSnapshot.pod(row: row, warnings: nil, log: log, metric: owner.metricForScope?(scope))
        revision += 1
        policy.outcomes.removeAll()
        state.investigation?.record(studioText("已重新采集资源快照。"))
        return false
    }

    private var fresh: Bool { (0..<30).contains(Date().timeIntervalSince(snapshot.capturedAt)) }

    private func decide(_ draft: AIRequestPreview, context: AIDecisionContext, goalVersion: Int) async throws -> AIDecision? {
        let pool = owner.coordinator.models
        let lease = try await slot(pool)
        defer { pool.release(lease) }
        guard goalVersion == goalRevision, try await preflight(), goalVersion == goalRevision else { return nil }
        try verify()
        let client = try supplied ?? seed.configuration.makeClient(frozen: true)
        try policy.call()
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
        let allowed: Bool
        if policy.grants.contains(action) || (goalTarget != nil && goalTarget == goalLogGrant) { allowed = true }
        else { allowed = try await ask(read: action, purpose: purpose) }
        try verify()
        // An operator or a slow model may have spent the lifetime of S1.
        // Refresh it before acquiring new evidence so that the new observation survives.
        if allowed && !fresh { _ = try await preflight() }
        try policy.consume(action, allowed: allowed, scope: scope)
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
        if let goalTarget, AIGoalLogTarget(snapshot) != goalTarget { throw Stop.changed }
        guard AIToolRegistry.available(scope: scope, snapshot: snapshot, excluded: excluded,
                                      includeCurrentLog: goalMode).contains(action)
        else { throw Stop.revoked }
        transition(.reading, title)
        state.investigation?.reads = policy.reads
        let began = ContinuousClock.now
        let result = try await AIToolRegistry.execute(action, scope: scope, snapshot: snapshot,
                                                      strict: seed.policy.strict, includeCurrentLog: goalMode)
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
        if goalMode && result.outcome != .successWithData && result.outcome != .successEmpty {
            recordGoalIssue(action, detail: detail)
        }
        policy.outcomes.append(action.rawValue + ":" + result.outcome.rawValue)
        state.investigation?.record(title, detail: detail, since: began)
    }

    private func recordGoalIssue(_ action: AIDecisionAction, detail: String) {
        switch action {
        case .previousLog, .currentLog: goalLogIssue = detail
        case .podWarnings: goalEventIssue = detail
        case .relatedSummary: break
        }
    }

    private var goalReadExclusions: Set<AIEvidence.Kind> {
        excluded.union(AITaskPlan.exclusions(in: state.preflightDraft ?? goal))
    }

    private func goalReadStillAllowed(_ action: AIDecisionAction) -> Bool {
        guard !AITaskPlan.existingOnly(state.preflightDraft ?? goal) else { return false }
        return !goalReadExclusions.contains(action == .podWarnings ? .event : .log)
    }

    private var goalEventsRequired: Bool {
        switch snapshot.failure?.kind {
        case .memory, .image, .configuration: true
        case .crash, nil: false
        }
    }

    private func prepareGoalEvidence() async throws {
        guard !AITaskPlan.existingOnly(state.preflightDraft ?? goal), !policy.finalOnly else { return }
        if let target = AIGoalLogTarget(snapshot), goalLog?.target != target, !goalReadExclusions.contains(.log) {
            try await prepareGoalRead(target.action, purpose: studioText("核对故障容器的日志并在本机提取线索。"),
                                      target: target)
        }
        if (goalEventsRequired || policy.grants.contains(.podWarnings)), !snapshot.collectedEvents,
           !goalReadExclusions.contains(.event) {
            try await prepareGoalRead(.podWarnings, purpose: studioText("核对与当前 Pod 相关的告警和时间。"))
        }
    }

    private func prepareGoalRead(_ action: AIDecisionAction, purpose: String,
                                 target: AIGoalLogTarget? = nil) async throws {
        guard !policy.consumed.contains(action),
              AIToolRegistry.available(scope: scope, snapshot: snapshot, excluded: goalReadExclusions,
                                       includeCurrentLog: true).contains(action) else { return }
        guard policy.reads < 2, policy.clusterReads + AIToolRegistry.cost(action, scope: scope) + 2 <= 12 else {
            recordGoalIssue(action, detail: studioText("已达调查次数上限"))
            return
        }
        try await read(action, purpose: purpose, goalTarget: target)
    }

    private var goalEvidenceGap: String? {
        if let target = AIGoalLogTarget(snapshot), goalLog?.target != target || goalReadExclusions.contains(.log) {
            let reason: String
            if goalReadExclusions.contains(.log) { reason = studioText("本轮排除了日志") }
            else if AITaskPlan.existingOnly(goal) { reason = studioText("本轮仅分析已有证据") }
            else { reason = goalLogIssue ?? studioText("尚未取得匹配容器实例的日志") }
            return studioText("日志证据缺失 · \(reason)")
        }
        if snapshot.failure?.kind == .crash && snapshot.previousLogTarget == nil {
            return studioText("缺少可核对的退出记录，无法确定要读取的上次日志。")
        }
        if snapshot.failure == nil && snapshot.isRunningPod && AIGoalLogTarget(snapshot) == nil {
            return studioText("无法唯一确定运行中的目标容器。请选择故障容器及对应时间的日志。")
        }
        if goalEventsRequired && (!snapshot.collectedEvents || goalReadExclusions.contains(.event)) {
            let reason = goalReadExclusions.contains(.event) ? studioText("本轮排除了事件")
                : goalEventIssue ?? studioText("尚未核对 Pod 告警")
            return studioText("事件证据缺失 · \(reason)")
        }
        return nil
    }

    private var goalLocalFinding: String? {
        if !goalReadExclusions.contains(.log), let goalLog {
            let heading = goalLog.target.label + " · " + studioText("已在本机核对日志")
            let excerpt = goalLog.evidence.evidence
            var findings = [heading] + CrashLoopEvidence.localLogFindings(in: excerpt.text)
            if excerpt.truncated { findings.append(studioText("日志已截取。")) }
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
                }
                let goalVersion = goalRevision
                if goalVersion > 0 { policy.review = true }
                let context = goalMode ? AIDecisionContext(options: [], callsRemaining: 1, outcomes: [])
                    : policy.context(scope, snapshot, excluded)
                let draft = try build(context)
                if policy.needsReview(draft) {
                    let accepted = try await ask(send: draft)
                    guard goalVersion == goalRevision else { continue }
                    guard accepted else { throw Stop.declined }
                }
                guard let decision = try await decide(draft, context: context, goalVersion: goalVersion) else { continue }
                try verify()
                switch decision {
                case .read(let option, let purpose):
                    try await read(option.kind, purpose: purpose)
                case .final(let answer):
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
        let gap = goalMode ? goalEvidenceGap : nil
        let final: AIDiagnosis
        if let gap {
            state.investigation?.record(studioText("证据不完整"), detail: gap)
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
            historical: false, keys: keys, excluded: excluded, ordinal: state.questionCount)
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
                         excluded.contains(.event) ? nil : snapshot.warningCount.map { studioText("告警事件") + " \($0)" }]
            let local = goalMode ? [goalLocalFinding, goalEvidenceGap].compactMap { $0 } : []
            let summary = ([facts.compactMap { $0 }.joined(separator: " · "), reason] + local).joined(separator: "\n")
            appendLocalFinding(summary)
        }
        state.unread = owner.current !== state
        state.finish()
    }
}
