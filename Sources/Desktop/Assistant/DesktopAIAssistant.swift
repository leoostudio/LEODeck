import Combine
import Foundation

struct AIPodScope: Equatable, Sendable {
    let connection: DesktopConnection
    let workspaceNamespace: DesktopNamespace
    let pod: DesktopResourceReference

    var mode: AIChatMode = .resource

    // Non-resource scopes have no Kubernetes UID and can never authorize a resource read.
    static func chat(_ mode: AIChatMode, connection: DesktopConnection, namespace: DesktopNamespace) -> Self {
        .init(connection: connection, workspaceNamespace: namespace,
              pod: .init(kind: .namespaces, name: "", namespace: "", uid: nil), mode: mode)
    }

    var title: String {
        if mode == .general { return mode.title }
        let components = mode == .cluster ? [connection.context.label, workspaceNamespace.name ?? studioText("节点")]
            : [connection.context.label, pod.namespace, pod.name]
        return components.filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

struct AIEvidence: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case status, event, log

        var title: String {
            switch self {
            case .status: studioText("容器状态")
            case .event: studioText("Warning 事件")
            case .log: studioText("日志片段")
            }
        }
    }

    let id: String
    let kind: Kind
    let title: String
    let text: String
    var truncated = false
    var source: AIEvidenceSource = .primary
    var eventUID: String?

    // Provenance controls local selection. Citation aliases and wire shape stay stable.
    private enum CodingKeys: String, CodingKey { case id, kind, title, text, truncated }
}

struct AIDiagnosisTurn: Identifiable, Sendable {
    var id = UUID()
    var createdAt = Date()
    var number = 0
    var questionOrdinal = 0
    var revision = 0
    var allowedForMemory = true
    var sources = Set<UUID>()
    var relatedEvidence = false
    let configuration: AIProviderConfiguration
    let input: AIDiagnosisInput
    let diagnosis: AIDiagnosis
    let log: AILogEvidence?
    var historical = false
    var privacy = AIPrivacyPolicy()
    var customKeys = ""
    var failure: CrashExit?
    var revisionCapturedAt: Date?
    var excluded: Set<AIEvidence.Kind> = []
}

@MainActor
final class DesktopAIAssistant: ObservableObject {
    enum Phase { case idle, collecting, sending }
    enum Page: CaseIterable, Identifiable {
        case overview, conversation, evidence, timeline

        var id: Self { self }
    }

    @Published private(set) var failedTarget: String?
    @Published private(set) var current = AIConversationSession()
    @Published private(set) var sessions: [AIConversationSession] = []
    private(set) var scope: AIPodScope? { get { current.scope } set { current.scope = newValue } }
    private(set) var log: AILogEvidence? { get { current.log } set { current.log = newValue } }
    private(set) var snapshot: AIPodSnapshot? { get { current.snapshot } set { current.snapshot = newValue } }
    private(set) var phase: Phase { get { current.phase } set { current.phase = newValue } }
    private(set) var turns: [AIDiagnosisTurn] { get { current.turns } set { current.turns = newValue } }
    private(set) var expired: Bool { get { current.expired } set { current.expired = newValue } }
    private(set) var issue: String? { get { current.issue } set { current.issue = newValue } }
    var page: Page { get { current.page } set { current.page = newValue } }
    var question: String { get { current.question } set { current.question = newValue } }
    var excluded: Set<AIEvidence.Kind> { get { current.excluded } set { current.excluded = newValue } }
    var includeHistory: Bool { get { current.includeHistory } set { current.includeHistory = newValue } }
    var remember: Bool { get { current.remember } set { current.remember = newValue } }
    var reference: UUID? { get { current.reference } set { current.itemID = nil; current.reference = newValue } }
    var comparisonVersion: Int? { get { current.comparisonVersion } set { current.comparisonVersion = newValue } }
    var locked: Bool { get { current.locked } set { current.oneShot = false; current.locked = newValue } }
    var compare: Bool { get { current.compare } set { current.compare = newValue } }
    var pinnedTurns: Set<UUID> { get { current.pinnedTurns } set { current.pinnedTurns = newValue } }
    var omitted: Set<UUID> { get { current.omitted } set { current.omitted = newValue } }
    var related: [AIRelatedSnapshot] { get { current.related } set { current.related = newValue } }
    private(set) var needsReview: Bool { get { current.needsReview } set { current.needsReview = newValue } }
    private(set) var progressText: String { get { current.progressText } set { current.progressText = newValue } }
    private(set) var changes: [String] { get { current.changes } set { current.changes = newValue } }
    private(set) var savedReports: [AILocalReport] { get { current.savedReports } set { current.savedReports = newValue } }
    private(set) var timeline: AIConversationTimeline { get { current.timeline } set { current.timeline = newValue } }
    private(set) var pending: AIConversationAttempt? { get { current.pending } set { current.pending = newValue } }
    private(set) var retry: AIConversationAttempt? { get { current.retry } set { current.retry = newValue } }
    private(set) var priorSnapshot: AIPodSnapshot? { get { current.priorSnapshot } set { current.priorSnapshot = newValue } }
    private(set) var revisionEvidence: AIEvidence? { get { current.revisionEvidence } set { current.revisionEvidence = newValue } }
    private(set) var revisionCapturedAt: Date? { get { current.revisionCapturedAt } set { current.revisionCapturedAt = newValue } }
    var didDiagnose: ((AIDiagnosisTurn, AIConversationSession, CrashLoopCase?) -> Void)?
    var activeInvestigation: (() -> CrashLoopCase?)?
    let defaults: UserDefaults
    let coordinator = AIRunCoordinator()
    private var privacyObserver: AnyCancellable?
    private var cached: (CacheKey, AIRequestPreview)?
    private var previewRoute: (provider: AIProviderConfiguration, resolved: AIProviderConfiguration, at: ContinuousClock.Instant)?
    var providerForScope: ((AIPodScope) -> AIProviderConfiguration?)?
    var savedProviders: () -> [AIProviderConfiguration] = { [] }
    @Published private(set) var discoveredAgents: [AIAgentCLIInstallation]?
    private(set) var changedAgents: [AIProviderConfiguration] = []
    @Published private(set) var scanningAgents = false
    var readSummary: (() async throws -> AIClusterSummary)?
    var validSummary: ((AIClusterSummary) -> Bool)?
    var conversationVisible: (() -> Bool)?
    var cachedStatus: ((AIPodScope) -> AIPodSnapshot?)?
    var metricForScope: ((AIPodScope) -> DesktopPodMetric?)?
    var visibleFocus: ((AIPodScope) -> AIPageFocus?)?

    private struct CacheKey: Equatable {
        let configuration: AIProviderConfiguration
        let question: String
        let captured: Date
        let excluded: Set<AIEvidence.Kind>
        let includeHistory: Bool
        let latest: UUID?
        let language: StudioLanguage
        let policy: AIPrivacyPolicy
        let customKeys: String
        let session: UUID
        let reference: UUID?
        let omitted: Set<UUID>
        let pinned: Set<UUID>
        let remember: Bool
        let historical: Bool
        let compare: Bool
        let comparisonVersion: Int?
        let itemID: String?
        let reviewDraft: Bool
        let reviewProviderChange: Bool
        let firstIncomplete: Bool
        let unfinishedLimitReached: Bool
        let related: [UUID]
        let relationVersion: [Date]
        let pageFocus: AIPageFocus?
    }

    // Writes must outlive their windows. A new window or a normal quit waits for the same queue.
    private static var archiveWrites: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private let archive: AIConversationArchive?
    private var archiveObserver: AnyCancellable?
    private(set) var isEnabled: Bool
    private var chatNumber = 0

    init(isEnabled: Bool, defaults: UserDefaults = .standard, archive: AIConversationArchive? = nil) {
        self.archive = archive ?? (defaults === UserDefaults.standard ? .shared : nil)
        self.isEnabled = isEnabled
        self.defaults = defaults
        archiveObserver = NotificationCenter.default.publisher(for: AIConversationArchive.didChange)
            .map { $0.object as? UUID }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.pruneRestoredEntries(removed: id) }
        privacyObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.privacyChanged() }
    }

    var policy: AIPrivacyPolicy {
        get { scope.map { .load($0.connection, from: defaults) } ?? .init() }
        set {
            guard let scope, !expired, policy != newValue else { return }
            objectWillChange.send()
            newValue.save(scope.connection, to: defaults)
            privacyChanged()
        }
    }

    var customKeys: String { defaults.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? "" }

    private func privacyChanged() {
        pruneRestoredEntries()
        for state in sessions {
            guard let target = state.scope else { continue }
            if !state.savedReports.isEmpty && defaults.data(forKey: AILocalReport.key(for: target)) == nil {
                state.savedReports = []
            }
            if let work = state.submission, work.policy != AIPrivacyPolicy.load(target.connection, from: defaults) || work.keys != customKeys {
                state.releaseSubmission(restore: true)
                if state.phase == .collecting { state.cancel() }
            }
            if let frozen = state.sendPolicy,
               frozen != AIPrivacyPolicy.load(target.connection, from: defaults) || state.sendKeys != customKeys {
                state.cancel()
            }
            if state.failures.contains(where: { $0.preview.policy != AIPrivacyPolicy.load(target.connection, from: defaults) || $0.keys != customKeys }) {
                state.clearFailures()
            }
            if let previous = state.turns.last,
               previous.privacy != AIPrivacyPolicy.load(target.connection, from: defaults) || previous.customKeys != customKeys {
                if state.locked { state.locked = false }
                state.receipts.removeAll()
            }
        }
        guard let key = cached?.0, key.policy != policy || key.customKeys != customKeys else { return }
        cached = nil
        objectWillChange.send()
    }

    func strictPrivacy(for connection: DesktopConnection) -> Bool {
        AIPrivacyPolicy.load(connection, from: defaults).strict
    }

    var strictPrivacy: Bool {
        get { policy.strict }
        set { policy.strict = newValue }
    }

    var offlineOnly: Bool {
        get { policy.offlineOnly }
        set { policy.offlineOnly = newValue }
    }

    var confirmExternal: Bool {
        get { policy.confirmExternal }
        set { policy.confirmExternal = newValue }
    }

    var isStale: Bool { current.mode != .general && (snapshot.map { Date().timeIntervalSince($0.capturedAt) >= 30 } ?? false) }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled { close() }
    }

    var questionTooLong: Bool { question.utf8.count > 2048 }
    var questionPreview: String { questionTooLong ? "" : AIEvidenceText.redact(question).trimmed }
    var evidence: [AIEvidence] { snapshot?.evidence.filter { !excluded.contains($0.kind) } ?? [] }

    func dismissOpenFailure() {
        failedTarget = nil
        if issue == studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。") { issue = nil }
    }

    @discardableResult
    func open(_ scope: AIPodScope, log: AILogEvidence? = nil, comparison: CrashComparison? = nil,
              resume: Bool = false) -> OpenResult {
        dismissOpenFailure()
        guard scope.mode == .resource, scope.pod.uid?.isEmpty == false else { return .unavailable }
        guard isEnabled, scope.pod.kind.aiResourceTitle != nil, scope.isPod || log == nil else { return .unavailable }
        if let exit = log?.exit, exit.pod != scope.pod || exit.container != log?.container || log?.previous != true { return .unavailable }
        let aggregate: AIEvidence?
        if let comparison, comparison.target.connection == scope.connection,
           comparison.target.resource.namespace == scope.pod.namespace, comparison.pod == scope.pod {
            let date = comparison.capturedAt.ISO8601Format()
            aggregate = AIEvidence(id: "R1", kind: .status, title: studioText("修订快照 · \(date)"),
                                   text: comparison.summary, source: .revision)
        } else { aggregate = nil }
        let revisionDate = aggregate == nil ? nil : comparison?.capturedAt
        if let previous = self.scope, !expired && (previous.connection != scope.connection || previous.workspaceNamespace != scope.workspaceNamespace) {
            close()
        }
        if let existing = sessions.first(where: { $0.scope == scope && !$0.archived && !$0.expired }) {
            if resume || (existing.hasTask && log == nil) {
                select(existing)
                if snapshot == nil && phase == .idle { refresh() }
                return .restored
            }
            guard existing.phase != .sending, !existing.hasTask else {
                issue = studioText("目标会话仍在请求模型，请等待完成后再重新诊断。")
                return .unavailable
            }
            select(existing)
            if phase == .collecting { current.cancel() }
            if question.trimmed.isEmpty || question == defaultQuestion(for: self.log) {
                question = defaultQuestion(for: log)
            }
            if log == nil, let old = self.log { current.detachedLog = old }
            if log != nil { current.detachedLog = nil; excluded.remove(.log) }
            self.log = log
            revisionEvidence = aggregate
            revisionCapturedAt = revisionDate
            current.related.removeAll()
            refresh()
            return .restored
        }
        guard create(scope) else { return .capacity }
        revisionEvidence = aggregate
        revisionCapturedAt = revisionDate
        self.log = log
        question = defaultQuestion(for: log)
        if log == nil, comparison == nil, let seed = cachedStatus?(scope) {
            // Keep the inventory timestamp. Opening the panel must never make an old row look fresh.
            current.snapshot = seed
            current.revision = 1
            current.timeline.snapshot(seed.capturedAt, revision: current.revision)
            current.savedReports = localReports(for: scope)
        } else {
            refresh()
        }
        return .created
    }

    var hasResourceDraft: Bool {
        !question.trimmed.isEmpty && question != defaultQuestion(for: log)
    }

    var keepsResourceTarget: Bool {
        // History and snapshot locking belong to the old session. Only active work,
        // an explicit pin or unsent material keeps its composer alongside another page.
        current.targetPinned || hasResourceDraft || phase != .idle || log != nil || !related.isEmpty ||
            current.hasTask || current.approval != nil || !current.queue.isEmpty ||
            current.investigation?.active == true || needsReview || retry != nil ||
            revisionEvidence != nil || current.preflightDraft != nil
    }

    private func defaultQuestion(for log: AILogEvidence?, in target: AIPodScope? = nil) -> String {
        if let scope = target ?? scope, !scope.isPod {
            return studioText("这个 \(scope.resourceTitle) 存在哪些异常？请根据证据给出优先检查项。")
        }
        if log?.previous == true {
            return studioText("请结合退出记录、上次日志和可用的修订快照，区分直接证据和推测。先核对什么？如何验证恢复？")
        }
        return log == nil ? studioText("这个 Pod 当前是什么状态？下一步先检查什么？")
            : studioText("这段容器日志说明了什么？下一步先检查什么？")
    }

    func refresh() { refreshForTask(nil) }

    func refreshForTask(_ selection: AITaskPlan.Selection?) {
        guard isEnabled, let scope, !expired, phase == .idle, selection != nil || !current.hasTask else { return }
        // The previous snapshot records what was observed, never permission for another read.
        let permitted = selection ?? .init(events: false, relations: false)
        let state = current
        if selection == nil, scope.mode == .cluster { state.clusterSummary = nil }
        if let restored = state.restoredQuestion, let failed = failures.first(where: { $0.turnID == restored }) {
            state.reviewDraft = true
            state.recoverySource = failed
        }
        state.issue = nil
        state.needsReview = false
        if selection == nil {
            state.locked = false
            state.oneShot = false
            state.compare = false
            state.comparisonVersion = nil
        }
        state.retry = nil
        if let snapshot {
            state.priorSnapshot = snapshot
            state.revisions[state.revision] = snapshot
            if state.revisions.count > 8, let oldest = state.revisions.keys.min() {
                state.revisions[oldest] = nil
            }
        }
        state.refreshSummary = nil
        state.changes = []
        cached = nil
        if selection == nil { state.snapshot = nil }
        let generation = UUID()
        state.generation = generation
        state.collectionStarted = .now
        state.phase = .collecting
        state.progressText = permitted.previousLog ? studioText("正在读取上次容器日志…")
            : permitted.events ? studioText("正在采集资源状态和告警事件…") : studioText("正在核对资源状态…")
        if scope.mode == .general {
            state.installChatSnapshot(nil)
            return
        }
        if scope.mode == .cluster { state.progressText = studioText("正在汇总集群概览…") }
        let metric = metricForScope?(scope)
        let strict = strictPrivacy
        let keysAtStart = customKeys
        state.task = Task { [weak self, weak state] in
            guard let state else { return }
            defer {
                if state.generation == generation && !Task.isCancelled {
                    self?.collected(state, planned: selection != nil)
                }
            }
            do {
                guard let pool = self?.coordinator.tools else { return }
                let lease = try await pool.acquire()
                defer { pool.release(lease) }
                try Task.checkCancellation()
                guard state.generation == generation, !state.expired else { return }
                guard self?.grantsValid(state) == true else {
                    state.cancel()
                    state.releaseSubmission(restore: true)
                    return
                }
                if scope.mode == .cluster {
                    guard let read = self?.readSummary else { throw CancellationError() }
                    let summary = try await read()
                    guard state.generation == generation, !Task.isCancelled else { return }
                    state.installChatSnapshot(summary)
                    return
                }
                let (snapshot, attached) = try await AITaskPlan.collect(scope, selection: permitted, log: state.log,
                    metric: metric, revisionEvidence: state.revisionEvidence, strict: strict,
                    preferredUID: state.submission?.pageFocus?.warningUID)
                guard let self, state.generation == generation, !Task.isCancelled else { return }
                guard self.customKeys == keysAtStart, self.strictPrivacy(for: scope.connection) == strict else {
                    state.issue = studioText("脱敏设置已变化，请重新附加日志或取消勾选。")
                    state.finish()
                    return
                }
                state.log = attached
                state.snapshot = snapshot
                state.revision += 1
                state.timeline.snapshot(snapshot.capturedAt, revision: state.revision)
                state.savedReports = self.localReports(for: scope)
                if let previous = state.priorSnapshot {
                    state.changes = snapshot.changes(since: previous)
                    state.refreshSummary = snapshot.changes(since: previous, differencesOnly: true)
                }
                state.finish()
            } catch {
                guard state.generation == generation, !Task.isCancelled else { return }
                if case ResourceMutationFailure.targetChanged = error {
                    state.issue = studioText("资源身份已变化或无法核实。请重新选择资源，原对话保留供参考。")
                    state.finish()
                    return
                }
                state.issue = scope.mode == .cluster ? studioText("无法读取集群概览，请检查连接和读取权限。")
                    : studioText("无法读取原资源。它可能已被替换，或当前身份无权读取。")
                state.finish()
            }
        }
    }

    private struct EvidenceFilter {
        let excluded: Set<AIEvidence.Kind>
        let primaryOnly: Bool

        init(question: String, excluded: Set<AIEvidence.Kind>) {
            self.excluded = excluded.union(AITaskPlan.exclusions(in: question))
            primaryOnly = AIWorkRequest.primaryOnly(question)
        }

        func allows(_ item: AIEvidence) -> Bool {
            !excluded.contains(item.kind) && (!primaryOnly || (item.source != .related && item.source != .revision))
        }
    }

    private func plan(for configuration: AIProviderConfiguration, history: Bool, historical: Bool,
                      filter: EvidenceFilter, work: AIWorkRequest? = nil) -> AIMemoryPlan {
        let selection = Set((snapshot?.evidence ?? []).filter(filter.allows).map(\.kind))
        var result = AIMemoryPlan(turns: turns, configuration: configuration, policy: policy, keys: customKeys,
            selected: selection, logTime: selection.contains(.log) ? log?.capturedAt : nil,
            omitted: omitted, enabled: history && !filter.primaryOnly, pinned: pinnedTurns, reference: work.map(\.reference) ?? reference, question: work?.text ?? question,
            captured: snapshot?.capturedAt ?? .distantPast, itemID: work.map(\.itemID) ?? current.itemID,
            original: current.firstQuestion, firstIncomplete: current.firstIncomplete)
        result.revision = current.revision
        result.sessionID = current.id
        result.historical = historical
        result.remember = work?.remember ?? remember
        if !filter.primaryOnly {
            result.related = related.map { $0.scope.pod }
            result.relationVersion = related.map { $0.snapshot.capturedAt }
        }
        return result
    }

    func history(for configuration: AIProviderConfiguration, honoringPreference: Bool = true) -> [AIDiagnosisTurn] {
        guard !turns.isEmpty, let resolved = try? configuration.resolvedForConversation() else { return [] }
        let filter = EvidenceFilter(question: question, excluded: excluded)
        let eligible = plan(for: resolved, history: !honoringPreference || includeHistory, historical: locked, filter: filter).included
        return turns.filter { eligible.contains($0.id) }
    }

    private func allows(_ link: AIRelatedSnapshot, for scope: AIPodScope) -> Bool {
        guard scope.mode == .resource, link.scope.mode == .resource, scope != link.scope, scope.connection == link.scope.connection,
              scope.workspaceNamespace == link.scope.workspaceNamespace else { return false }
        return sessions.contains { source in
            source.id == link.id && source.scope == link.scope && !source.expired && !source.archived &&
            source.snapshot?.capturedAt == link.snapshot.capturedAt && !source.excluded.contains(.status)
        }
    }

    var historicalMode: Bool { current.mode != .general && (locked || oneShot) }

    func resolvedPageFocus(for text: String) -> AIPageFocus? {
        guard let scope, scope.mode == .resource, !historicalMode, !compare, reference == nil,
              let intent = AITaskPlan.Intent.reference(in: text), let focus = visibleFocus?(scope),
              focus.target == scope.pod else { return nil }
        // A reference to the whole resource does not implicitly select an open log or event.
        if intent == .selection && text.range(of: #"(?i)(?:这个|这个页面的|该|此|当前)\s*(?:Pod|资源|对象|工作负载|服务)|\b(?:this|that|the selected) (?:pod|resource|workload|service|deployment)\b"#, options: .regularExpression) != nil {
            return nil
        }
        let omitted = excluded.union(AITaskPlan.exclusions(in: text))
        switch focus.source {
        case .warning:
            guard intent != .log, intent != .container, !omitted.contains(.event) else { return nil }
        case .log, .attachment:
            guard intent != .warning, !omitted.contains(.log) else { return nil }
        case .container, .section:
            guard !omitted.contains(.status), intent != .log else { return nil }
        case .unavailable, .choose:
            if intent == .selection { return nil }
        }
        return focus
    }

    func preview(for requested: AIProviderConfiguration, historical: Bool? = nil, work: AIWorkRequest? = nil) -> AIRequestPreview? {
        let question = work?.text ?? self.question
        let questionTooLong = question.utf8.count > 2048
        let filter = EvidenceFilter(question: question, excluded: self.excluded)
        let excluded = filter.excluded
        let includeHistory = !filter.primaryOnly && (work?.history ?? self.includeHistory)
        guard let scope, isEnabled, !expired, failedTarget == nil else { return nil }
        let knowledge = work?.knowledge ?? (scope.mode != .general && reference == nil && !compare &&
            AITaskPlan.Intent.classify(question) == .knowledge)
        guard let snapshot = snapshot ?? work?.standaloneSnapshot else { return nil }
        let configuration: AIProviderConfiguration
        // Coalesce view updates while typing. Every send reopens and compares the configuration.
        do {
            if let route = previewRoute, route.provider == requested, route.at.duration(to: .now) < .milliseconds(400) {
                configuration = route.resolved
            } else {
                configuration = try requested.resolvedForConversation()
                previewRoute = (requested, configuration, .now)
            }
        }
        catch {
            return AIRequestPreview(configuration: requested, policy: policy,
                input: .init(question: "", namespace: "", pod: "", capturedAt: snapshot.capturedAt,
                             logCapturedAt: nil, evidence: [], notices: []),
                messages: [], byteCount: 0, historyCount: 0, reduced: false, notices: [], issue: error.localizedDescription)
        }
        let key = CacheKey(configuration: configuration, question: question, captured: snapshot.capturedAt,
                           excluded: excluded, includeHistory: includeHistory, latest: turns.last?.id,
                           language: StudioLanguage.preference.resolved(), policy: policy, customKeys: customKeys,
                           session: current.id, reference: reference, omitted: omitted, pinned: pinnedTurns,
                           remember: remember, historical: historical ?? historicalMode, compare: compare,
                           comparisonVersion: comparisonVersion, itemID: current.itemID,
                           reviewDraft: current.reviewDraft, reviewProviderChange: current.reviewProviderChange,
                           firstIncomplete: current.firstIncomplete,
                           unfinishedLimitReached: current.unfinishedLimitReached, related: related.map(\.id),
                           relationVersion: related.map { $0.snapshot.capturedAt },
                           pageFocus: work == nil ? resolvedPageFocus(for: question) : work?.pageFocus)
        if work == nil, let cached, cached.0 == key { return cached.1 }
        func reviewed(_ draft: AIRequestPreview) -> AIRequestPreview {
            var preview = draft
            preview.reviewDraft = key.reviewDraft
            if key.reviewProviderChange, configuration.mode != .cli,
               key.reviewDraft || !preview.input.evidence.isEmpty || preview.historyCount > 0 {
                preview.reviewDraft = true
                preview.notices.append(studioText("已切换 AI 服务，请核对接收方和发送内容。"))
            }
            preview.notices += recoveryNotices(for: preview)
            if key.unfinishedLimitReached {
                preview.issue = studioText("已有 100 个未完成的问题。请先完成或放弃其中一个，当前草稿已保留。")
            }
            if work == nil { cached = (key, preview) }
            return preview
        }
        if knowledge {
            let general = AIPodScope.chat(.general, connection: scope.connection, namespace: scope.workspaceNamespace)
            let builder = AIRequestBuilder(scope: general, snapshot: snapshot, policy: policy)
            var memory = AIMemoryPlan()
            memory.sessionID = current.id
            memory.remember = work?.remember ?? remember
            memory.revision = current.revision
            let masked = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: policy).mask(question)
            guard let draft = try? builder.build(configuration: configuration, question: questionTooLong ? "" : masked,
                evidence: [], notices: [], logTime: nil, history: [], changes: [],
                language: key.language, plan: memory) else { return nil }
            return reviewed(draft)
        }
        let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: key.policy)
        let memory = plan(for: configuration, history: includeHistory, historical: key.historical, filter: filter, work: work)
        let included = memory.included
        let comparison: [String]
        if includeHistory, let priorSnapshot, !excluded.contains(.status),
           compare || turns.last.map({ included.contains($0.id) && $0.input.capturedAt == priorSnapshot.capturedAt &&
                                        $0.input.evidence.contains(where: { $0.kind == .status }) }) == true {
            let includeEvents = !excluded.contains(.event) && (compare || turns.last?.input.evidence.contains { $0.kind == .event } == true)
            if compare {
                let first = comparisonVersion ?? (current.revision - 1)
                var versions = current.revisions.filter { $0.key >= first }
                versions[current.revision] = snapshot
                let ordered = versions.keys.sorted()
                var changes = [String]()
                for (a, b) in zip(ordered, ordered.dropFirst()) {
                    guard let before = versions[a], let after = versions[b] else { continue }
                    let delta = after.changes(since: before, includingEvents: includeEvents)
                    changes.append("V\(a) \(before.capturedAt.ISO8601Format()) → V\(b) \(after.capturedAt.ISO8601Format()) · " + delta.joined(separator: " · "))
                }
                comparison = changes
            } else { comparison = snapshot.changes(since: priorSnapshot, includingEvents: includeEvents) }
        } else { comparison = [] }
        var items = snapshot.evidence.filter(filter.allows)
        if key.pageFocus?.warningUID != nil || (key.pageFocus?.isLogSelection == true && key.pageFocus?.matches(log) != true) {
            items.removeAll { $0.kind == .log }
        }
        let sendingLog = items.contains { $0.kind == .log }
        guard scope.mode == .resource || related.isEmpty else { return nil }
        if !excluded.contains(.status), !filter.primaryOnly {
            for (index, link) in related.enumerated() {
                guard let status = link.snapshot.evidence.first(where: { $0.kind == .status }) else { continue }
                let relatedBuilder = AIRequestBuilder(scope: link.scope, snapshot: link.snapshot, policy: key.policy)
                let alias = key.policy.strict ? "[RESOURCE_\(index + 2)]" : link.scope.pod.name
                items.append(.init(id: "A\(index + 1)", kind: .status,
                    title: link.scope.resourceTitle + " · " + alias + " · " + link.snapshot.capturedAt.ISO8601Format(),
                    text: relatedBuilder.mask(status.text), truncated: status.truncated, source: .related))
            }
        }
        guard var preview = try? builder.build(configuration: configuration, question: questionTooLong ? "" : question,
            evidence: items, notices: (excluded.contains(.event) ? [] : snapshot.notices)
                + (excluded.contains(.status) || filter.primaryOnly ? [] : snapshot.relationNotices)
                + (excluded.contains(.log) ? [] : snapshot.logNotices),
            logTime: sendingLog ? log?.capturedAt : nil, history: turns.filter { included.contains($0.id) },
            changes: comparison, language: key.language, plan: memory,
            comparing: compare && includeHistory && !excluded.contains(.status) && priorSnapshot != nil,
            pageFocus: key.pageFocus) else { return nil }
        if key.pageFocus?.source == .choose {
            preview.issue = key.pageFocus?.label
        } else if key.pageFocus?.source == .unavailable {
            preview.issue = studioText("选区已变化，请重新选择。")
        } else if key.pageFocus?.isLogSelection == true && !sendingLog {
            preview.issue = studioText("请先附加所选日志片段。")
        } else if work != nil, let uid = key.pageFocus?.warningUID,
                  !items.contains(where: { $0.kind == .event && $0.eventUID == uid }) {
            preview.issue = studioText("当前证据未匹配所选告警，请重新选择。")
        }
        if let log, !excluded.contains(.log), log.capturedAt < (priorSnapshot?.capturedAt ?? .distantPast) {
            preview.notices.append(studioText("刷新未更新已附加的日志，请核对日志时间。"))
        }
        if key.historical, Self.requiresLiveEvidence(question) || AITaskPlan.Intent.classify(question) == .live {
            preview.issue = studioText("判断当前状态请先更新证据，原快照只能用于解释历史。")
        }
        if !memory.related.isEmpty && excluded.contains(.status) {
            preview.issue = studioText("关联分析需要附加资源状态。")
        }
        if let log, !excluded.contains(.log),
           (key.policy.strict && !log.strictAtCapture) || key.customKeys != log.customKeysAtCapture {
            preview.issue = studioText("脱敏设置已变化，请重新附加日志或取消勾选。")
        }
        return reviewed(preview)
    }

    func send(configuration: AIProviderConfiguration) {
        start(configuration, historical: historicalMode)
    }

    func sendConfirmed(configuration: AIProviderConfiguration, historical: Bool, preview: AIRequestPreview,
                       client: (any AIModelClient)? = nil) {
        start(configuration, historical: historical, client: client, approved: preview)
    }

    func send(configuration: AIProviderConfiguration, client: any AIModelClient, historical: Bool = false) {
        start(configuration, historical: historical || historicalMode, client: client)
    }

    /// A retry uses the reviewed, frozen payload. The next draft is never reused or cleared.
    func retryFailed(_ attempt: UUID, configuration: AIProviderConfiguration, client: (any AIModelClient)? = nil) {
        guard let retry, retry.id == attempt else { return }
        start(configuration, historical: retry.historical, client: client, approved: retry.preview, retrying: retry)
    }

    func start(_ configuration: AIProviderConfiguration, historical: Bool,
                       client suppliedClient: (any AIModelClient)? = nil, approved: AIRequestPreview? = nil,
                       retrying: AIConversationAttempt? = nil, work: AIWorkRequest? = nil) {
        let state = current
        guard isEnabled, let scope, let snapshot = snapshot ?? work?.standaloneSnapshot,
              !expired, failedTarget == nil, phase == .idle,
              work != nil || !state.hasTask, retrying != nil || work != nil || !questionTooLong, !historical || historicalMode || needsReview || retrying != nil || work?.historical == true else { return }
        let changed = studioText("发送内容已变化，请重新预览。")
        previewRoute = nil
        guard let draft = retrying?.preview ?? preview(for: configuration, historical: historical, work: work) else { return }
        guard draft.canSend else { issue = draft.issue; return }
        guard draft.plan.sessionID == state.id, draft.plan.historical == historical, draft.policy == policy,
              (try? configuration.resolvedForConversation()) == draft.configuration,
              suppliedClient != nil || providerForScope == nil || provider(for: state) == configuration else {
            issue = changed
            return
        }
        if let retrying {
            guard retrying.keys == customKeys, retrying.excluded == excluded,
                  retrying.preview.input.capturedAt == snapshot.capturedAt,
                  retrying.preview.plan.included.isDisjoint(with: omitted), retrying.preview.plan.related == related.map({ $0.scope.pod }),
                  retrying.preview.plan.relationVersion == related.map({ $0.snapshot.capturedAt }) else {
                issue = changed
                return
            }
        }
        if let approved {
            guard approved.configuration == draft.configuration, approved.policy == policy,
                  approved.plan.sessionID == state.id, approved.plan.remember == draft.plan.remember,
                  approved.plan.historical == historical, approved.plan.included == draft.plan.included,
                  approved.plan.related == draft.plan.related, approved.plan.relationVersion == draft.plan.relationVersion,
                  approved.input.capturedAt == snapshot.capturedAt,
                  AIModelMessage.contract(for: approved.messages) == AIModelMessage.contract(for: draft.messages),
                  approved.messages.elementsEqual(draft.messages, by: { $0.role == $1.role && $0.content == $1.content }) else {
                issue = changed
                return
            }
        } else if draft.requiresConfirmation {
            issue = studioText("请先预览并确认发送。")
            return
        }
        launch(state, scope: scope, snapshot: snapshot, configuration: configuration, draft: draft,
               retrying: retrying, suppliedClient: suppliedClient, work: work)
    }

    private func launch(_ state: AIConversationSession, scope: AIPodScope, snapshot: AIPodSnapshot,
                        configuration: AIProviderConfiguration, draft: AIRequestPreview,
                        retrying: AIConversationAttempt? = nil, suppliedClient: (any AIModelClient)? = nil, work: AIWorkRequest? = nil) {
        state.investigation = nil
        if work != nil { state.releaseSubmission(restore: false) }
        let knowledge = draft.input.chatMode == AIChatMode.general.rawValue
        let historical = draft.plan.historical
        let selectedExclusions = state.excluded
        let revisionDate = state.revisionCapturedAt
        let changed = studioText("发送内容已变化，请重新预览。")
        let input = draft.input
        let automatic = state.automaticAnalysis
        // Retention starts with the question, even if the user opts in while the model is running.
        let submittedAt = Date()
        let sourceLog = input.logCapturedAt == nil ? nil : state.log
        let keys = customKeys
        let generation = UUID()
        let continuing = work?.retryIdentity ?? (retrying ?? state.continuingFailure).map { (turnID: $0.turnID, ordinal: $0.ordinal) }
        if continuing == nil { state.questionCount += 1 }
        let attempt = AIConversationAttempt(id: generation, turnID: continuing?.turnID ?? UUID(),
            configuration: draft.configuration, preview: draft, historical: historical, keys: keys, excluded: selectedExclusions,
            ordinal: continuing?.ordinal ?? state.questionCount)
        if state.firstQuestion == nil { state.firstQuestion = attempt.turnID }
        let activeCase = activeInvestigation?()
        let investigation = activeCase.flatMap { $0.scope == scope && input.capturedAt >= $0.started ? $0 : nil }
        let links = draft.plan.related.isEmpty ? [] : state.related
        state.timeline.begin(id: generation, turnID: attempt.turnID, provider: draft.configuration,
            historical: historical, snapshot: snapshot.capturedAt, bytes: draft.byteCount,
            evidence: input.evidence.count, full: draft.plan.full, summarized: draft.plan.summarized,
            excluded: draft.plan.excluded, checksEvidence: !knowledge, question: attempt.ordinal, revision: state.revision,
            sourceNumbers: Dictionary(uniqueKeysWithValues: state.turns.map { ($0.id, $0.number) }))
        state.generation = generation
        state.refreshSummary = nil
        state.pending = attempt
        state.failures.removeAll { $0.turnID == attempt.turnID }
        state.retry = nil
        state.oneShot = false
        state.reviewDraft = false
        // A definition with no cluster data cannot authorize a later diagnostic upload.
        if !knowledge || scope.mode == .general { state.reviewProviderChange = false }
        state.recoverySource = nil
        state.sendingConfiguration = configuration
        state.sendPolicy = draft.policy
        state.sendKeys = keys
        state.issue = nil
        state.progressText = scope.mode == .resource && !knowledge ? studioText("正在核对证据…") : studioText("正在准备请求…")
        state.phase = .sending
        if retrying == nil && work == nil {
            state.preflightDraft = state.question
            state.question = ""
        }
        state.task = Task { [weak self, weak state] in
            guard let state else { return }
            defer {
                if state.generation == generation && !Task.isCancelled { self?.drainReadyTasks() }
            }
            @MainActor func block(_ reason: String, cause: AIConversationTimeline.ReviewReason, review: Bool = false) {
                if review, let work, let self, work.refreshes < 2, sourceLog?.exit == nil {
                    state.timeline.finish(id: generation, outcome: .blocked, reviewReason: cause)
                    state.finish(preserveGrants: true)
                    state.submission = work
                    state.submission?.retryIdentity = (attempt.turnID, attempt.ordinal)
                    state.submission?.review = true
                    state.needsReview = true
                    if self.current === state { self.advanceSubmission() }
                    else { state.unread = true }
                    return
                }
                state.issue = reason
                state.needsReview = review
                state.retainFailure(reason)
                state.unread = self?.isReading(state) != true
                state.timeline.finish(id: generation, outcome: state.timeline.attempts.last?.wasCalled == true ? .failed : .blocked,
                                      reviewReason: cause)
                state.finish()
            }
            @MainActor func authorized() -> Bool {
                guard let self else { return false }
                return state.generation == generation && !state.expired && !Task.isCancelled &&
                    self.grantsValid(state, work: work) &&
                    AIPrivacyPolicy.load(scope.connection, from: self.defaults) == draft.policy &&
                    self.customKeys == keys && state.excluded == selectedExclusions &&
                    (!automatic || AIAutoInspection.allowsOffline(configuration, defaults: self.defaults)) &&
                    (knowledge || scope.mode != .cluster || state.clusterSummary.map { self.validSummary?($0) == true } == true) &&
                    links.allSatisfy { self.allows($0, for: scope) } &&
                    (suppliedClient != nil || self.providerForScope == nil || self.provider(for: state) == configuration)
            }
            @MainActor func checkedRow(_ target: DesktopResourceReference, related: Bool) async throws -> DesktopResourceRow {
                guard let pool = self?.coordinator.tools else { throw CancellationError() }
                let lease = try await pool.acquire()
                defer { pool.release(lease) }
                try Task.checkCancellation()
                guard state.generation == generation, !state.expired else { throw CancellationError() }
                state.timeline.beginRead(id: generation, kind: target.kind, related: related)
                do {
                    let row = try await DesktopResourceReader.row(target, in: scope.connection)
                    state.timeline.endRead(id: generation, result: .verified)
                    return row
                } catch {
                    let changed = (error as? ResourceMutationFailure).map { failure in
                        if case .targetChanged = failure { return true }
                        return false
                    } ?? false
                    state.timeline.endRead(id: generation, result: Task.isCancelled ? .stopped : changed ? .changed : .failed)
                    throw error
                }
            }
            do {
                guard let pool = self?.coordinator.models else { return }
                let progress = state.progressText
                if !pool.hasCapacity {
                    state.progressText = studioText("已排队，当前有两个会话正在请求模型。")
                }
                let lease = try await pool.acquire()
                defer { pool.release(lease) }
                try Task.checkCancellation()
                guard state.generation == generation, !state.expired else { return }
                guard authorized() else {
                    block(changed, cause: .authorizationChanged)
                    return
                }
                state.progressText = progress
                var changedResource = false
                // A historical request may use older facts but still belongs to the same UID.
                if scope.mode == .resource && !knowledge {
                    let row = try await checkedRow(scope.pod, related: false)
                    guard state.generation == generation, !Task.isCancelled else { return }
                    if let exit = sourceLog?.exit, !historical, PreviousExit(row, container: exit.container) != exit {
                        block(studioText("容器又发生了变化。可分析原快照，或重新采集上次日志。"), cause: .containerChanged, review: true)
                        return
                    }
                    changedResource = snapshot.differs(from: row)
                }
                guard let self, state.generation == generation, !Task.isCancelled else { return }
                if !knowledge && !historical && (Date().timeIntervalSince(snapshot.capturedAt) >= 30 || changedResource) {
                    block(studioText("资源已变化或快照超过 30 秒，请更新证据或明确选择分析原快照。"),
                          cause: changedResource ? .resourceChanged : .stale, review: true)
                    return
                }
                state.pending?.stage = .preparing
                state.timeline.advance(id: generation, to: .preparing)
                state.progressText = studioText("正在准备请求…")
                for link in links {
                    guard self.allows(link, for: scope) else {
                        block(studioText("关联证据已过期或变化。请刷新对应资源后重新选择。"), cause: .related)
                        return
                    }
                    let linked = try await checkedRow(link.scope.pod, related: true)
                    guard state.generation == generation, !Task.isCancelled else { return }
                    guard link.scope.connection == scope.connection, !link.snapshot.differs(from: linked),
                          Date().timeIntervalSince(link.snapshot.capturedAt) < 30 else {
                        block(studioText("关联证据已过期或变化。请刷新对应资源后重新选择。"), cause: .related)
                        return
                    }
                }
                guard authorized(), try configuration.resolvedForConversation() == draft.configuration else {
                    block(changed, cause: .authorizationChanged)
                    return
                }
                let client: any AIModelClient = try suppliedClient ?? draft.configuration.makeClient(frozen: true)
                state.needsReview = false

                if state.page != .timeline { state.page = .conversation }
                if retrying == nil {
                    state.preflightDraft = nil
                    state.reference = nil
                    state.includeHistory = true
                    state.remember = true
                }
                let response = try await client.complete(draft.messages) { event in
                    await state.advance(event, generation: generation)
                }
                guard state.generation == generation, !Task.isCancelled else {
                    state.timeline.discarded(id: generation)
                    return
                }
                guard authorized(), try configuration.resolvedForConversation() == draft.configuration else {
                    block(changed, cause: .authorizationChanged)
                    return
                }
                state.pending?.stage = .validating
                state.timeline.advance(id: generation, to: .validating)
                state.progressText = studioText("正在校验回复…")
                let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: draft.policy)
                let diagnosis = try AIDiagnosis.decode(response, allowedIDs: Set(input.evidence.map(\.id)),
                                                       evidence: input.evidence, general: knowledge) { text in
                    let redacted = builder.mask(text)
                    return historical ? Self.historicalText(redacted) : redacted
                }
                self.commitAnswer(state, attempt: attempt, snapshot: snapshot, submittedAt: submittedAt,
                                  sourceLog: sourceLog, diagnosis: diagnosis, investigation: investigation, revisionDate: revisionDate)
            } catch {
                guard state.generation == generation, !Task.isCancelled else { return }
                let cause = error as? AIModelError
                if case .agentCLI(let cli) = configuration, cli.tool == .codex, let cause {
                    let help = AICodexDiagnostics(cause)
                    let reason = cause.localizedDescription
                    state.issue = "\(help.code) · " + reason + (help.advice == reason ? "" : "\n" + help.advice)
                } else {
                    state.issue = cause?.localizedDescription
                        ?? studioText("无法验证资源身份。请重新打开该资源后再试。")
                }
                let invoked = state.timeline.attempts.last?.wasCalled == true
                state.timeline.finish(id: generation, outcome: invoked ? .failed : .blocked, error: cause)
                state.retainFailure(state.issue)
                state.unread = self?.isReading(state) != true
                state.finish()
            }
        }
    }

    /// The sole commit point for single diagnoses and the final answer of an investigation.
    /// A late attempt may neither append a duplicate turn nor finish a newer task.
    func commitAnswer(_ state: AIConversationSession, attempt: AIConversationAttempt, snapshot: AIPodSnapshot,
                      submittedAt: Date, sourceLog: AILogEvidence?, diagnosis: AIDiagnosis,
                      investigation: CrashLoopCase?, revisionDate: Date?) {
        guard state.generation == attempt.id, !state.expired, !Task.isCancelled,
              !state.turns.contains(where: { $0.id == attempt.turnID }) else { return }
        let draft = attempt.preview
        var stored = draft.input
        let knowledge = stored.chatMode == AIChatMode.general.rawValue
        stored.priorTurns = nil
        let included = draft.plan.included
        var sources = included
        for turn in state.turns where included.contains(turn.id) { sources.formUnion(turn.sources) }
        state.number += 1
        let turn = AIDiagnosisTurn(id: attempt.turnID, createdAt: submittedAt, number: state.number,
            questionOrdinal: attempt.ordinal, revision: state.revision,
            allowedForMemory: draft.plan.remember, sources: sources, relatedEvidence: !draft.plan.related.isEmpty,
            configuration: draft.configuration, input: stored, diagnosis: diagnosis, log: sourceLog,
            historical: attempt.historical, privacy: draft.policy, customKeys: attempt.keys,
            failure: knowledge ? nil : snapshot.failure, revisionCapturedAt: knowledge ? nil : revisionDate, excluded: attempt.excluded)
        state.related.removeAll()
        if turn.allowedForMemory && !turn.relatedEvidence { state.receipts[turn.id] = draft }
        state.turns.append(turn)
        if state.turns.count > 100 {
            // Always display the newly accepted answer, even when all older answers are pinned.
            let index = state.turns.dropLast().firstIndex { !state.pinnedTurns.contains($0.id) } ?? 0
            let evicted = state.turns.remove(at: index)
            state.collapsedTurns.remove(evicted.id)
            state.expandedTurns.remove(evicted.id)
            state.pinnedTurns.remove(evicted.id)
            state.receipts[evicted.id] = nil
            pruneAncestry()
        }
        state.timeline.finish(id: attempt.id, outcome: .success, answer: turn.number)
        state.touched = Date()
        state.finish()
        persist(state)
        state.unread = !isReading(state)
        didDiagnose?(turn, state, investigation)
    }

    func crossCheck(_ turn: AIDiagnosisTurn, now: Date = Date()) -> CrashLoopCrossCheck? {
        if let session = activeInvestigation?(), session.scope == scope, turn.input.capturedAt >= session.started {
            return session.crossCheck(turn, assistant: self, now: now)
        }
        guard let exit = turn.failure, exit.status == "CrashLoopBackOff" else { return nil }
        return evaluate(turn, exit: exit, stale: turn.revisionCapturedAt != nil, now: now)
    }

    fileprivate func evaluate(_ turn: AIDiagnosisTurn, exit: CrashExit, stale: Bool,
                              in state: AIConversationSession? = nil, now: Date) -> CrashLoopCrossCheck {
        let session = state ?? current
        let expected = session.scope.map { AIPrivacyPolicy.load($0.connection, from: defaults) }
        let outdated = stale || session.expired || session.needsReview || turn.historical || turn.failure != exit
            || session.snapshot?.failure != exit || session.snapshot?.capturedAt != turn.input.capturedAt
            || turn.privacy != expected || turn.customKeys != customKeys || turn.excluded != session.excluded
            || (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != session.log?.capturedAt)
        let alias = session.snapshot?.containerNames.firstIndex(of: exit.container).map { "[CONTAINER_\($0 + 1)]" }
        return CrashLoopCrossCheck(turn: turn, exit: exit, stale: outdated, now: now, containerAlias: alias,
                                   eventTimes: session.snapshot?.eventTimes ?? [:])
    }

    func report(for turn: AIDiagnosisTurn? = nil, summaryOnly: Bool = false) -> String? {
        guard let latest = turn ?? turns.last, turns.contains(where: { $0.id == latest.id }), !omitted.contains(latest.id), latest.sources.isDisjoint(with: omitted) else { return nil }
        let result = latest.diagnosis
        if summaryOnly {
            guard let snapshot, let scope else { return AIEvidenceText.strictRedact(result.summary) }
            return AIRequestBuilder(scope: scope, snapshot: snapshot, policy: policy).mask(result.summary)
        }
        var lines = ["# " + studioText("AI 诊断"), latest.input.capturedAt.ISO8601Format(), "", result.summary,
                     "", studioText("证据") + " · " + result.evidenceIDs.joined(separator: ", ")]
        if latest.historical { lines.insert(studioText("历史快照，仅用于解释当时的状态，当前状态尚未核验。"), at: 1) }
        if let check = crossCheck(latest) {
            lines += ["", "## " + studioText("证据核对"), check.report]
            lines += check.items.map { "- " + $0.kind.label + " " + String($0.index + 1) + " · " + $0.verdict.label + " · " + $0.reason }
        }
        for (title, findings) in [(studioText("AI 观察"), result.observations), (studioText("可能原因"), result.hypotheses)] {
            guard let findings, !findings.isEmpty else { continue }
            lines += ["", "## " + title]
            lines += findings.map { "- " + $0.text + " (" + $0.evidenceIDs.joined(separator: ", ") + ")" }
        }
        if let missing = result.missingInformation { lines.append(missing) }
        if !result.nextSteps.isEmpty { lines += ["", "## " + studioText("下一步")] }
        lines += result.nextSteps.map { "- " + $0 }
        lines += (result.recoveryChecks ?? []).map { "- [ ] " + $0 }
        let text = lines.joined(separator: "\n")
        guard let snapshot, let scope else { return AIEvidenceText.strictRedact(text) }
        return AIRequestBuilder(scope: scope, snapshot: snapshot, policy: policy).mask(text)
    }

    private func localReports(for scope: AIPodScope) -> [AILocalReport] {
        guard let data = defaults.data(forKey: AILocalReport.key(for: scope)) else { return [] }
        return (try? JSONDecoder().decode([AILocalReport].self, from: data)) ?? []
    }

    func saveLatestReport() {
        guard !expired, phase == .idle, let scope, scope.mode == .resource, let latest = turns.last, let snapshot, let text = report() else { return }
        let strict = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: .init(strict: true))
        let report = AILocalReport(id: latest.id, capturedAt: latest.input.capturedAt, text: strict.mask(text))
        let reports = [report] + localReports(for: scope).filter { $0.id != latest.id }.prefix(9)
        guard let data = try? JSONEncoder().encode(reports) else { return }
        defaults.set(data, forKey: AILocalReport.key(for: scope))
        savedReports = reports
    }

    func deleteReport(_ id: UUID) {
        guard let scope, !expired else { return }
        let reports = localReports(for: scope).filter { $0.id != id }
        let key = AILocalReport.key(for: scope)
        if reports.isEmpty { defaults.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(reports) { defaults.set(data, forKey: key) }
        savedReports = reports
    }

    func logSourceClosed(_ id: UUID) {
        for state in sessions {
            if state.detachedLog?.sessionID == id { state.detachedLog = nil }
            guard state.log?.sessionID == id else { continue }
            state.cancel()
            state.releaseSubmission(restore: true)
            state.log = nil
            state.snapshot = nil
            state.clearFailures()
            state.issue = studioText("日志来源已关闭，请重新附加日志或更新资源状态。")
        }
        cached = nil
    }

    func cancel() {
        current.cancel(allowRetry: true)
        current.releaseSubmission(restore: true)
        drainReadyTasks(continueQueue: false)
    }

    var defaultProvider: AIProviderConfiguration? { scope.flatMap { providerForScope?($0) } }

    func scanAgents(refresh: Bool = false) {
        guard !scanningAgents, refresh || discoveredAgents == nil else { return }
        scanningAgents = true
        let saved = (savedProviders() + [defaultProvider].compactMap { $0 }).filter { $0.mode == .agentCLI }
        Task { [weak self] in
            let (found, changed) = await Task.detached(priority: .utility) {
                let changed = saved.filter { choice in
                    guard case .agentCLI(let config) = choice else { return false }
                    return (try? config.validate()) == nil
                }
                return (AIAgentCLIInstallation.assistantInstallations(), changed)
            }.value
            self?.changedAgents = changed
            self?.discoveredAgents = found
            self?.scanningAgents = false
        }
    }

    var newAgents: [AIAgentCLIInstallation] {
        let choices = providerChoices
        return (discoveredAgents ?? []).filter { item in
            !choices.contains { choice in
                guard case .agentCLI(let cli) = choice else { return false }
                return cli.tool == item.tool && cli.options.service == nil
            }
        }
    }

    var providerChoices: [AIProviderConfiguration] {
        var choices = savedProviders()
        if let service = defaultProvider, !choices.contains(service) { choices.append(service) }
        for cli in current.temporaryAgents {
            let choice = AIProviderConfiguration.agentCLI(cli)
            choices.removeAll { $0.selectionID == choice.selectionID && changedAgents.contains($0) }
            if !choices.contains(choice) { choices.append(choice) }
        }
        return choices
    }

    // Always resolve against the sending session, even when another tab has focus.
    func provider(for state: AIConversationSession) -> AIProviderConfiguration? {
        guard let scope = state.scope else { return nil }
        let baseline = providerForScope?(scope)
        guard let chosen = state.providerOverride else { return baseline }
        if case .agentCLI(let cli) = chosen, state.temporaryAgents.contains(cli) { return chosen }
        // Never silently redirect a draft if a saved endpoint was edited or removed.
        return chosen == baseline || savedProviders().contains(chosen) ? chosen : nil
    }

    func canSelectProvider(_ destination: AIProviderConfiguration?) -> Bool {
        guard scope != nil, !expired, phase == .idle, let destination, destination.isReady else { return false }
        return !offlineOnly || destination.mode == .cli
    }

    var canConnectAgent: Bool {
        isEnabled && scope != nil && !expired && phase == .idle && !offlineOnly
    }

    var canFollowDefault: Bool {
        guard let baseline = defaultProvider else { return false }
        return canSelectProvider(baseline) && !changedAgents.contains(baseline)
    }

    func useVerifiedAgent(_ config: AIAgentCLIConfiguration, sessionID: UUID, remember: Bool,
                          workbench: WorkbenchModel) -> Bool {
        guard current.id == sessionID, canConnectAgent, (try? config.validate()) != nil else { return false }
        let choice = AIProviderConfiguration.agentCLI(config)
        if remember {
            guard workbench.saveAIProvider(choice, activate: false) else { return false }
        } else {
            if let old = providerChoices.first(where: { $0.selectionID == choice.selectionID && $0 != choice }),
               case .agentCLI(let previous) = old, (try? previous.validate()) == nil, !changedAgents.contains(old) {
                changedAgents.append(old)
            }
            current.temporaryAgents.removeAll { AIProviderConfiguration.agentCLI($0).selectionID == choice.selectionID }
            current.temporaryAgents.append(config)
        }
        switchProvider(to: choice)
        return provider(for: current) == choice
    }

    func switchProvider(to choice: AIProviderConfiguration?) {
        let destination = choice ?? defaultProvider
        guard let destination, canSelectProvider(destination), providerChoices.contains(destination) else { return }
        current.providerOverride = destination == defaultProvider ? nil : destination
        updateProvider(for: current, to: destination)
    }

    // A default changed in Settings or in another chat can redirect an existing draft too.
    private func updateProvider(for state: AIConversationSession, to destination: AIProviderConfiguration?) {
        guard state.observedProvider != destination else { return }
        if state.hasTask {
            state.releaseSubmission(restore: true)
            if state.phase == .collecting { state.cancel() }
        }
        state.observedProvider = destination
        state.reviewProviderChange = true
        cached = nil
        previewRoute = nil
        // Keep unfinished questions for explicit recovery. A frozen retry belongs to its original service.
        state.retry = nil
        state.itemID = nil
        state.reference = nil
        state.oneShot = false
        state.locked = false
        state.issue = nil
    }

    func providersChanged() {
        previewRoute = nil
        for state in sessions {
            let configuration = provider(for: state)
            updateProvider(for: state, to: configuration)
            if state.locked && state.turns.last?.configuration != (try? configuration?.resolvedForConversation()) {
                state.locked = false
            }
            if state.phase == .sending && state.sendingConfiguration != configuration {
                state.cancel(allowRetry: true)
                state.retry = nil
                state.issue = studioText("发送内容已变化，请重新预览。")
            }
        }
    }

    private(set) var expiredPendingCount = 0

    func expire() {
        guard scope != nil || !sessions.isEmpty else { return }
        guard !sessions.isEmpty || !current.expired else { return }
        expiredPendingCount = sessions.count { state in
            !state.archived && !state.expired && (
                state.phase != .idle || state.hasTask || state.approval != nil || state.investigation?.active == true ||
                state.needsReview || !state.queue.isEmpty || state.retry != nil ||
                (!state.question.trimmed.isEmpty && state.question != defaultQuestion(for: state.log, in: state.scope))
            )
        }
        // Preserve only the visible diagnosis for read-only review, as in the original inspector.
        for state in sessions {
            state.cancel()
            state.retry = nil
            state.related = []
            state.receipts.removeAll()
            state.revisions.removeAll()
            state.clearFailures()
            state.detachedLog = nil
            state.restoredEntries = []
            state.releaseSubmission(restore: false)
            state.queue = []
            state.expired = true
            state.targetPinned = false
            state.notify = nil
        }
        sessions = []
        current.question = ""
        current.expired = current.scope != nil
        cached = nil
        previewRoute = nil
        objectWillChange.send()
    }

    func close() {
        for state in sessions {
            state.cancel()
            state.notify = nil
        }
        failedTarget = nil
        sessions = []
        current = AIConversationSession()
        cached = nil
        previewRoute = nil
    }

    private func isReading(_ state: AIConversationSession) -> Bool {
        current === state && state.page == .conversation && state.reading == nil && (conversationVisible?() ?? true)
    }

    func stopAutomaticAnalysis() {
        for state in sessions where state.automaticAnalysis { state.cancel() }
    }

    /// Keep the operator's selection, draft, attachments and approved request untouched.
    func postInspection(_ scope: AIPodScope, summary: AIClusterSummary, analysis: String) -> Bool {
        guard isEnabled, scope.mode == .cluster, sessions.count < 7, validSummary?(summary) == true,
              !summary.alerts.isEmpty, !summary.evidence.isEmpty else { return false }
        let state = insertSession(scope)
        state.title = studioText("自动巡检") + " · " + summary.alerts.joined(separator: " / ")
        state.inspectionAnalysis = analysis
        state.unread = true
        state.page = .conversation
        state.installChatSnapshot(summary)
        guard let configuration = providerForScope?(scope), configuration.isReady,
              AIAutoInspection.allowsOffline(configuration, defaults: defaults),
              coordinator.models.hasCapacity, let capture = state.snapshot else { return true }
        let builder = AIRequestBuilder(scope: scope, snapshot: capture, policy: .load(scope.connection, from: defaults))
        var plan = AIMemoryPlan()
        plan.sessionID = state.id
        plan.revision = state.revision
        let prompt = studioText("当前有哪些异常迹象？应优先检查什么？")
        guard let draft = try? builder.build(configuration: configuration.resolvedForConversation(),
            question: prompt, evidence: capture.evidence, notices: capture.notices, logTime: nil,
            history: [], changes: [], language: StudioLanguage.preference.resolved(), plan: plan),
            draft.canSend, !draft.requiresConfirmation else { return true }
        state.question = prompt
        state.automaticAnalysis = true
        launch(state, scope: scope, snapshot: capture, configuration: configuration, draft: draft)
        return true
    }

    @discardableResult func create(_ scope: AIPodScope) -> Bool {
        guard sessions.count < 8 else {
            failedTarget = scope.mode == .resource ? scope.pod.name : scope.mode.title
            issue = studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。")
            return false
        }
        select(insertSession(scope))
        return true
    }

    private func insertSession(_ scope: AIPodScope, id: UUID = UUID()) -> AIConversationSession {
        let state = AIConversationSession(id: id)
        state.scope = scope
        state.observedProvider = provider(for: state)
        if scope.mode != .resource {
            chatNumber += 1
            state.chatNumber = chatNumber
            state.page = .conversation
        }
        state.notify = { [weak self] in self?.objectWillChange.send() }
        sessions.insert(state, at: 0)
        return state
    }

    func togglePin(_ id: UUID) {
        if !pinnedTurns.insert(id).inserted { pinnedTurns.remove(id) }
    }

    func select(_ state: AIConversationSession) {
        guard !state.expired, sessions.contains(where: { $0 === state }) else { return }
        if failedTarget != nil { dismissOpenFailure() }
        if current !== state { state.anchor = state.reading }
        current = state
        state.unread = false
        state.archived = false
        state.touched = Date()
        cached = nil
        sessions.sort { $0.touched > $1.touched }
        drainReadyTasks(continueQueue: false)
    }

    func newConversation() {
        guard let scope, !expired, create(scope) else { return }
        page = .conversation
        refresh()
    }

    func beginRelatedAnalysis(_ link: AIRelatedSnapshot) {
        guard let scope, !expired, allows(link, for: scope), create(scope) else { return }
        current.title = studioText("关联分析") + " · " + scope.pod.name
        current.page = .conversation
        current.related = [link]
        current.remember = false
        refresh()
    }

    func fork(at turn: AIDiagnosisTurn, editing: Bool = false) {
        guard let scope, !expired, let index = turns.firstIndex(where: { $0.id == turn.id }) else { return }
        let source = current
        guard create(scope) else { return }
        // Session overrides stay in the parent. Review before sending a copied question
        // to a different default, even in general chat with no attached evidence.
        let changed = current.observedProvider.map { $0 != turn.configuration } ?? false
        current.reviewProviderChange = changed || current.observedProvider != source.observedProvider
        current.reviewDraft = editing && current.reviewProviderChange
        current.clusterSummary = source.clusterSummary
        current.parent = source.id
        current.parentTurn = turn.number
        current.title = studioText("分支") + " · " + source.displayTitle + " #" + String(turn.number)
        current.turns = Array(source.turns.prefix(index + (editing ? 0 : 1)))
        if let last = current.turns.last {
            current.timeline = source.timeline
            current.timeline.fork(through: last.id)
            current.number = last.number
        }
        current.revision = turn.revision
        current.questionCount = current.turns.map { max($0.questionOrdinal, $0.number) }.max() ?? 0
        if !current.turns.isEmpty { current.firstQuestion = source.firstQuestion }
        current.verification = source.verification
        let copied = Set(current.turns.map(\.id))
        current.verification.retain(copied)
        current.receipts = source.receipts.filter { copied.contains($0.key) }
        omitted = source.omitted
        pinnedTurns = source.pinnedTurns.intersection(copied)
        excluded = source.excluded
        page = .conversation
        question = editing ? turn.input.question : ""
        remember = !editing || turn.allowedForMemory
        if source.snapshot?.capturedAt == turn.input.capturedAt {
            current.revisions = source.revisions
            current.priorSnapshot = source.priorSnapshot
            current.log = source.log
            current.snapshot = source.snapshot
            current.revisionEvidence = source.revisionEvidence
            current.revisionCapturedAt = source.revisionCapturedAt
            current.timeline.snapshot(turn.input.capturedAt, revision: current.revision)
            locked = source.locked
        } else { refresh() }
    }

    func deleteSession(_ state: AIConversationSession) {
        guard let scope = state.scope, sessions.contains(where: { $0 === state }) else { return }
        for branch in sessions.filter({ $0.parent == state.id }) { deleteSession(branch) }
        for dependent in sessions where dependent.related.contains(where: { $0.id == state.id }) {
            dependent.cancel()
            dependent.releaseSubmission(restore: true)
            dependent.related.removeAll { $0.id == state.id }
            dependent.clearFailures()
            dependent.issue = studioText("发送内容已变化，请重新预览。")
        }
        state.cancel()
        state.notify = nil
        sessions.removeAll { $0 === state }
        pruneAncestry()
        persist(state, removing: true)
        if current === state {
            if let next = sessions.first(where: { !$0.archived }) ?? sessions.first { select(next) }
            else if create(scope) { refresh() }
        }
    }

    func excludeTurn(_ id: UUID, remove: Bool = false) {
        let revoked = Set(sessions.flatMap { $0.turns }.filter { $0.id == id || $0.sources.contains(id) }.map(\.id)).union([id])
        for state in sessions where state.turns.contains(where: { revoked.contains($0.id) })
            || state.recoverySource?.preview.plan.included.isDisjoint(with: revoked) == false
            || state.failures.contains(where: { !$0.preview.plan.included.isDisjoint(with: revoked) }) {
            state.preflightDraft = nil
            state.cancel()
            state.releaseSubmission(restore: true)
            let affectedIDs = revoked
            state.failures.removeAll { !$0.preview.plan.included.isDisjoint(with: affectedIDs) }
            if let retry = state.retry, !retry.preview.plan.included.isDisjoint(with: affectedIDs) { state.retry = nil }
            if let source = state.recoverySource, !source.preview.plan.included.isDisjoint(with: affectedIDs) {
                state.recoverySource = nil
                state.reviewDraft = false
            }
            state.expandedTurns.subtract(affectedIDs)
            state.collapsedTurns.subtract(affectedIDs)
            for turn in affectedIDs {
                state.receipts[turn] = nil
                state.pinnedTurns.remove(turn)
                if state.reference == turn { state.reference = nil; state.itemID = nil }
            }
            state.omitted.insert(id)
            if remove {
                let affected = state.turns.filter { $0.id == id || $0.sources.contains(id) }
                for item in affected {
                    state.timeline.remove(turnID: item.id)
                    state.pinnedTurns.remove(item.id)
                    if state.reference == item.id { state.reference = nil }
                }
                state.turns.removeAll { affectedIDs.contains($0.id) }
                state.omitted.subtract(affectedIDs)
            }
            state.verification.retain(Set(state.turns.map(\.id)))
            persist(state)
        }
        cached = nil
    }

    func receipt(for turn: AIDiagnosisTurn) -> AIRequestPreview? {
        guard !expired, turn.privacy == policy, turn.customKeys == customKeys,
              !omitted.contains(turn.id), turn.sources.isDisjoint(with: omitted) else { return nil }
        return current.receipts[turn.id]
    }

    static var pendingArchiveWrites: [Task<Void, Never>] { archiveWrites.values.map(\.task) }

    static func finishArchiveWrites() async {
        for task in pendingArchiveWrites { await task.value }
    }

    var archiveEnabled: Bool { archive != nil && AIConversationArchive.enabled(in: defaults) }

    private func pruneRestoredEntries(removed: UUID? = nil) {
        for state in sessions where !state.restoredEntries.isEmpty {
            guard archiveEnabled, state.id != removed, let scope = state.scope,
                  state.restoredPolicy == AIPrivacyPolicy.load(scope.connection, from: defaults),
                  state.restoredKeys == customKeys else {
                state.restoredEntries = []
                continue
            }
            let retained = state.restoredEntries.filter { $0.retained(in: defaults) }
            if retained.count != state.restoredEntries.count { state.restoredEntries = retained }
        }
    }

    func persist(_ state: AIConversationSession, removing: Bool = false) {
        guard archiveEnabled, let archive, let target = state.scope else { return }
        let id = state.id
        let previous = Self.archiveWrites[id]?.task
        let token = UUID()
        let allowed = state.turns.filter { $0.allowedForMemory && !state.omitted.contains($0.id)
            && $0.sources.isDisjoint(with: state.omitted) }
        let liveIDs = state.archivedLiveIDs.union(state.turns.map(\.id))
        let completed: @MainActor @Sendable (String?) -> Void = { [weak state, weak self] error in
            guard Self.archiveWrites[id]?.token == token else { return }
            Self.archiveWrites[id] = nil
            if let error { (removing ? self?.current : state)?.issue = error }
            else { state?.archivedLiveIDs = Set(allowed.map(\.id)) }
        }
        // Termination can run a nested AppKit event loop inside a main-queue callback.
        // Neither the encrypted write nor its predecessor may depend on that queue.
        let task = Task.detached {
            await previous?.value
            let message: String?
            do {
                if removing { try await archive.remove(id, for: target) }
                else { try await archive.save(allowed, for: target, sessionID: id, replacing: liveIDs) }
                message = nil
            } catch { message = error.localizedDescription }
            Task { @MainActor in completed(message) }
        }
        state.archivedLiveIDs = liveIDs
        Self.archiveWrites[id] = (token, task)
    }

    func archiveScope(for mode: AIChatMode) -> AIPodScope? {
        guard isEnabled, !expired, let scope else { return nil }
        if mode == .resource { return scope.mode == .resource ? scope : nil }
        if mode == .cluster && scope.connection == DesktopWorkspace.standaloneAI { return nil }
        return .chat(mode, connection: scope.connection, namespace: scope.workspaceNamespace)
    }

    func archivedSessions(for mode: AIChatMode? = nil) async throws -> [AIConversationArchive.Session] {
        guard archiveEnabled, let archive, let target = archiveScope(for: mode ?? current.mode) else { return [] }
        let state = current
        let expectedPolicy = policy
        let expectedKeys = customKeys
        await Self.finishArchiveWrites()
        guard current === state, !expired, !Task.isCancelled else { return [] }
        if target.mode == .resource {
            _ = try await DesktopResourceReader.row(target.pod, in: target.connection)
        }
        let result = try await archive.load(for: target)
        guard current === state, archiveScope(for: target.mode) == target, expectedPolicy == policy,
              expectedKeys == customKeys, archiveEnabled, !Task.isCancelled else { return [] }
        return result
    }

    func removeArchive(_ id: UUID, for mode: AIChatMode) async throws {
        guard archiveEnabled, let archive, let target = archiveScope(for: mode) else { return }
        try await archive.remove(id, for: target)
        pruneRestoredEntries(removed: id)
    }

    /// Only an explicit restore can create a live chat. Recheck the archive after any time
    /// spent in the picker, then fetch new evidence rather than trusting historical claims.
    func restoreArchive(_ id: UUID, for mode: AIChatMode) async throws -> Bool {
        guard mode != .resource, let target = archiveScope(for: mode),
              let record = try await archivedSessions(for: mode).first(where: { $0.id == id }),
              !Task.isCancelled, archiveScope(for: mode) == target else { return false }
        if let live = sessions.first(where: { $0.id == id }) {
            guard live.scope == target, !live.expired else { return false }
            select(live)
            page = .conversation
            return true
        }
        guard sessions.count < 8 else { throw DesktopReadError(studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。")) }
        let state = insertSession(target, id: id)
        state.restoredPolicy = policy
        state.restoredKeys = customKeys
        state.restoredEntries = record.entries
        state.number = record.entries.count
        state.questionCount = state.number
        select(state)
        refresh()
        return true
    }

}

extension CrashLoopCase {
    func crossCheck(_ turn: AIDiagnosisTurn, assistant: DesktopAIAssistant,
                    in state: AIConversationSession? = nil, now: Date = Date()) -> CrashLoopCrossCheck? {
        let source = state ?? assistant.current
        guard exit.status == "CrashLoopBackOff", source.scope == scope, turn.input.capturedAt >= started,
              source.turns.contains(where: { $0.id == turn.id }) else { return nil }
        let stale = submittedAt != nil || external || verificationStartedAt != nil || operation != nil
            || comparison?.capturedAt != turn.revisionCapturedAt
            || (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != log?.capturedAt)
        return assistant.evaluate(turn, exit: exit, stale: stale, in: source, now: now)
    }
}
