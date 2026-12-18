import Combine
import Foundation

struct AIPodScope: Equatable, Sendable {
    let connection: DesktopConnection
    let workspaceNamespace: DesktopNamespace
    let pod: DesktopResourceReference

    var title: String { [connection.context.label, pod.namespace, pod.name].joined(separator: " / ") }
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
}

struct AIDiagnosisTurn: Identifiable, Sendable {
    let id = UUID()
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
        case overview, conversation, evidence

        var id: Self { self }
    }

    @Published private(set) var scope: AIPodScope?
    @Published private(set) var log: AILogEvidence?
    @Published private(set) var snapshot: AIPodSnapshot?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var turns: [AIDiagnosisTurn] = []
    @Published private(set) var expired = false
    @Published private(set) var issue: String?
    @Published var page = Page.overview
    @Published var question = ""
    @Published var excluded: Set<AIEvidence.Kind> = []
    @Published var includeHistory = true

    @Published private(set) var needsReview = false
    @Published private(set) var progressText = ""
    @Published private(set) var changes: [String] = []
    @Published private(set) var savedReports: [AILocalReport] = []
    private var revisionEvidence: AIEvidence?
    private var revisionCapturedAt: Date?
    var didDiagnose: ((AIDiagnosisTurn) -> Void)?
    var activeInvestigation: (() -> CrashLoopCase?)?
    private var priorSnapshot: AIPodSnapshot?
    private let defaults: UserDefaults
    private var privacyObserver: AnyCancellable?
    private var cached: (CacheKey, AIRequestPreview)?
    var providerForScope: ((AIPodScope) -> AIProviderConfiguration?)?
    var metricForScope: ((AIPodScope) -> DesktopPodMetric?)?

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
    }

    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var sendingConfiguration: AIProviderConfiguration?
    private var isEnabled: Bool

    init(isEnabled: Bool, defaults: UserDefaults = .standard) {
        self.isEnabled = isEnabled
        self.defaults = defaults
        privacyObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.privacyChanged() }
    }

    private var policy: AIPrivacyPolicy {
        get { scope.map { .load($0.connection, from: defaults) } ?? .init() }
        set {
            guard let scope, !expired, policy != newValue else { return }
            objectWillChange.send()
            newValue.save(scope.connection, to: defaults)
            privacyChanged()
        }
    }

    private var customKeys: String { UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? "" }

    private func privacyChanged() {
        if let scope, !savedReports.isEmpty, defaults.data(forKey: AILocalReport.key(for: scope)) == nil {
            savedReports = []
        }
        guard let key = cached?.0, key.policy != policy || key.customKeys != customKeys else { return }
        cached = nil
        if phase == .sending { cancel() }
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

    var isStale: Bool { snapshot.map { Date().timeIntervalSince($0.capturedAt) >= 30 } ?? false }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled { close() }
    }

    var questionTooLong: Bool { question.utf8.count > 2048 }
    var questionPreview: String { questionTooLong ? "" : AIEvidenceText.redact(question).trimmed }
    var evidence: [AIEvidence] { snapshot?.evidence.filter { !excluded.contains($0.kind) } ?? [] }

    func open(_ scope: AIPodScope, log: AILogEvidence? = nil, comparison: CrashComparison? = nil) {
        guard isEnabled, scope.pod.kind.aiResourceTitle != nil, scope.isPod || log == nil else { return }
        if let exit = log?.exit, exit.pod != scope.pod || exit.container != log?.container || log?.previous != true { return }
        let aggregate: AIEvidence?
        if let comparison, comparison.target.connection == scope.connection,
           comparison.target.resource.namespace == scope.pod.namespace, comparison.pod == scope.pod {
            let date = comparison.capturedAt.ISO8601Format()
            aggregate = AIEvidence(id: "R1", kind: .status, title: studioText("修订快照 · \(date)"),
                                   text: comparison.summary)
        } else { aggregate = nil }
        let revisionDate = aggregate == nil ? nil : comparison?.capturedAt
        if self.scope == scope, !expired {
            if self.log?.capturedAt != log?.capturedAt || revisionEvidence != aggregate || revisionCapturedAt != revisionDate {
                cancel()
                if question.trimmed.isEmpty || question == defaultQuestion(for: self.log) {
                    question = defaultQuestion(for: log)
                }
                self.log = log
                revisionEvidence = aggregate
                revisionCapturedAt = revisionDate
                if log != nil { excluded.remove(.log) }
                refresh()
            } else if snapshot == nil && phase == .idle { refresh() }
            return
        }
        close()
        self.scope = scope
        revisionEvidence = aggregate
        revisionCapturedAt = revisionDate
        self.log = log
        question = defaultQuestion(for: log)
        refresh()
    }

    private func defaultQuestion(for log: AILogEvidence?) -> String {
        if let scope, !scope.isPod {
            return studioText("这个 \(scope.resourceTitle) 存在哪些异常？请根据证据给出优先检查项。")
        }
        if log?.previous == true {
            return studioText("请结合退出记录、上次日志和可用的修订快照，区分直接证据和推测。先核对什么？如何验证恢复？")
        }
        return log == nil ? studioText("这个 Pod 当前是什么状态？下一步先检查什么？")
            : studioText("这段容器日志说明了什么？下一步先检查什么？")
    }

    func refresh() {
        guard isEnabled, let scope, !expired, phase == .idle else { return }
        issue = nil
        needsReview = false
        if let snapshot { priorSnapshot = snapshot }
        changes = []
        cached = nil
        snapshot = nil
        let generation = UUID()
        self.generation = generation
        phase = .collecting
        progressText = studioText("正在采集资源状态和告警事件…")
        let log = self.log
        let revisionEvidence = self.revisionEvidence
        let metric = metricForScope?(scope)
        task = Task { [weak self] in
            do {
                let snapshot: AIPodSnapshot
                if scope.isPod {
                    snapshot = try await AIPodSnapshot.read(scope, log: log, metric: metric, revisionEvidence: revisionEvidence)
                } else {
                    snapshot = try await AIResourceDiagnosis.read(scope)
                }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.snapshot = snapshot
                self.savedReports = self.localReports(for: scope)
                if let previous = self.priorSnapshot { self.changes = snapshot.changes(since: previous) }
                self.finish()
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.issue = studioText("无法读取原资源。它可能已被替换，或当前身份无权读取。")
                self.finish()
            }
        }
    }

    func history(for configuration: AIProviderConfiguration, honoringPreference: Bool = true) -> [AIDiagnosisTurn] {
        guard !turns.isEmpty, !honoringPreference || includeHistory, let snapshot else { return [] }
        guard let scope else { return [] }
        let currentPolicy = policy
        let keys = customKeys
        let evidence = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: currentPolicy).sanitized(self.evidence)
        return Array(turns.lazy.filter {
            $0.configuration == configuration && $0.privacy == currentPolicy && $0.customKeys == keys
                && $0.input.evidence == evidence && $0.input.logCapturedAt == (evidence.contains { $0.kind == .log } ? self.log?.capturedAt : nil)
        }.suffix(2))
    }

    func preview(for configuration: AIProviderConfiguration) -> AIRequestPreview? {
        guard let scope, let snapshot, isEnabled, !expired else { return nil }
        let key = CacheKey(configuration: configuration, question: question, captured: snapshot.capturedAt,
                           excluded: excluded, includeHistory: includeHistory, latest: turns.last?.id,
                           language: StudioLanguage.preference.resolved(), policy: policy, customKeys: customKeys)
        if let cached, cached.0 == key { return cached.1 }
        let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: key.policy)
        let comparison: [String]
        // Never forward earlier answer text when the evidence set changed. Only deterministic
        // differences from the last approved, same-provider snapshot can cross that boundary.
        if includeHistory, let priorSnapshot, !excluded.contains(.status),
           let last = turns.last, last.configuration == configuration, last.privacy == key.policy,
           last.customKeys == key.customKeys, last.input.capturedAt == priorSnapshot.capturedAt,
           last.input.evidence.contains(where: { $0.kind == .status }) {
            let includeEvents = !excluded.contains(.event) && last.input.evidence.contains { $0.kind == .event }
            comparison = snapshot.changes(since: priorSnapshot, includingEvents: includeEvents)
        } else { comparison = [] }
        guard var preview = try? builder.build(configuration: configuration, question: questionTooLong ? "" : question,
            evidence: evidence, notices: (excluded.contains(.event) ? [] : snapshot.notices)
                + (excluded.contains(.log) ? [] : snapshot.logNotices),
            logTime: excluded.contains(.log) ? nil : log?.capturedAt, history: history(for: configuration),
            changes: comparison, language: key.language) else { return nil }
        if let log, !excluded.contains(.log),
           (key.policy.strict && !log.strictAtCapture) || key.customKeys != log.customKeysAtCapture {
            preview.issue = studioText("脱敏设置已变化，请重新附加日志或取消勾选。")
        }
        cached = (key, preview)
        return preview
    }

    func send(configuration: AIProviderConfiguration) {
        start(configuration, historical: false)
    }

    func sendHistorical(configuration: AIProviderConfiguration) {
        start(configuration, historical: true)
    }

    func sendConfirmed(configuration: AIProviderConfiguration, historical: Bool, preview: AIRequestPreview) {
        start(configuration, historical: historical, approved: preview)
    }

    func send(configuration: AIProviderConfiguration, client: any AIModelClient, historical: Bool = false) {
        start(configuration, historical: historical, client: client)
    }

    private func start(_ configuration: AIProviderConfiguration, historical: Bool,
                       client suppliedClient: (any AIModelClient)? = nil, approved: AIRequestPreview? = nil) {
        let selectedExclusions = excluded
        let revisionDate = revisionCapturedAt
        guard isEnabled, let scope, let snapshot, !expired, phase == .idle,
              let draft = preview(for: configuration), !questionTooLong, !historical || needsReview else { return }
        guard draft.canSend else { issue = draft.issue; return }
        if suppliedClient == nil, let providerForScope, providerForScope(scope) != configuration {
            issue = studioText("发送内容已变化，请重新预览。")
            return
        }
        if let approved {
            guard approved.configuration == configuration, approved.policy == policy,
                  approved.input.capturedAt == snapshot.capturedAt,
                  approved.messages.elementsEqual(draft.messages, by: { $0.role == $1.role && $0.content == $1.content }) else {
                issue = studioText("发送内容已变化，请重新预览。")
                return
            }
        } else if draft.requiresConfirmation {
            issue = studioText("请先预览并确认发送。")
            return
        }
        let client: any AIModelClient
        do { client = try suppliedClient ?? configuration.makeClient() }
        catch { issue = error.localizedDescription; return }
        let input = draft.input
        let sourceLog = input.logCapturedAt == nil ? nil : log
        let keys = customKeys
        let generation = UUID()
        self.generation = generation
        sendingConfiguration = configuration
        issue = nil
        progressText = studioText("正在验证资源身份和证据时效…")
        phase = .sending
        task = Task { [weak self] in
            do {
                let current = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                guard self.policy == draft.policy, self.customKeys == keys,
                      suppliedClient != nil || self.providerForScope == nil || self.providerForScope?(scope) == configuration else {
                    self.issue = studioText("发送内容已变化，请重新预览。")
                    self.finish()
                    return
                }
                if let exit = sourceLog?.exit, !historical, PreviousExit(current, container: exit.container) != exit {
                    self.needsReview = true
                    self.issue = studioText("容器又发生了变化。可分析原快照，或重新采集上次日志。")
                    self.finish()
                    return
                }
                if !historical && (self.isStale || snapshot.differs(from: current)) {
                    self.needsReview = true
                    self.issue = studioText("资源已变化或快照超过 30 秒，请更新证据或明确选择分析原快照。")
                    self.finish()
                    return
                }
                self.needsReview = false
                self.page = .conversation
                self.progressText = studioText("正在等待模型生成诊断…")
                let response = try await client.complete(draft.messages)
                guard self.generation == generation, !Task.isCancelled else { return }
                self.progressText = studioText("正在核对诊断结论与证据…")
                let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: draft.policy)
                let diagnosis = try AIDiagnosis.decode(response, allowedIDs: Set(input.evidence.map(\.id)),
                                                       evidence: input.evidence, mask: builder.mask)
                let turn = AIDiagnosisTurn(configuration: configuration, input: input, diagnosis: diagnosis, log: sourceLog,
                                           historical: historical, privacy: draft.policy, customKeys: keys,
                                           failure: snapshot.failure, revisionCapturedAt: revisionDate, excluded: selectedExclusions)
                self.turns = Array((self.turns + [turn]).suffix(40))
                self.didDiagnose?(turn)
                self.question = ""
                self.finish()
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.issue = (error as? AIModelError)?.localizedDescription
                    ?? studioText("无法验证资源身份。请重新打开该资源后再试。")
                self.finish()
            }
        }
    }

    func crossCheck(_ turn: AIDiagnosisTurn, now: Date = Date()) -> CrashLoopCrossCheck? {
        if let session = activeInvestigation?(), session.scope == scope, turn.input.capturedAt >= session.started {
            return session.crossCheck(turn, assistant: self, now: now)
        }
        guard let exit = turn.failure, exit.status == "CrashLoopBackOff" else { return nil }
        return evaluate(turn, exit: exit, stale: turn.revisionCapturedAt != nil, now: now)
    }

    fileprivate func evaluate(_ turn: AIDiagnosisTurn, exit: CrashExit, stale: Bool, now: Date) -> CrashLoopCrossCheck {
        let outdated = stale || expired || needsReview || turn.failure != exit || snapshot?.failure != exit
            || snapshot?.capturedAt != turn.input.capturedAt || turn.privacy != policy
            || turn.customKeys != customKeys || turn.excluded != excluded
            || (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != log?.capturedAt)
        let alias = snapshot?.containerNames.firstIndex(of: exit.container).map { "[CONTAINER_\($0 + 1)]" }
        return CrashLoopCrossCheck(turn: turn, exit: exit, stale: outdated, now: now, containerAlias: alias,
                                   eventTimes: snapshot?.eventTimes ?? [:])
    }

    func report() -> String? {
        guard let latest = turns.last else { return nil }
        let result = latest.diagnosis
        var lines = ["# " + studioText("AI 诊断"), latest.input.capturedAt.ISO8601Format(), "", result.summary,
                     "", studioText("证据") + " · " + result.evidenceIDs.joined(separator: ", ")]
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
        guard !expired, phase == .idle, let scope, let latest = turns.last, let snapshot, let text = report() else { return }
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

    func cancel() {
        generation = UUID()
        task?.cancel()
        finish()
    }

    func providerChanged(to configuration: AIProviderConfiguration?) {
        if phase == .sending, sendingConfiguration != configuration { cancel() }
    }

    func expire() {
        guard scope != nil else { return }
        cancel()
        expired = true
    }

    func close() {
        cancel()
        scope = nil
        revisionEvidence = nil
        revisionCapturedAt = nil
        log = nil
        snapshot = nil
        priorSnapshot = nil
        changes = []
        cached = nil
        needsReview = false
        turns = []
        savedReports = []
        page = .overview
        expired = false
        issue = nil
        question = ""
        excluded = []
        includeHistory = true
    }

    private func finish() {
        task = nil
        sendingConfiguration = nil
        progressText = ""
        phase = .idle
    }
}

extension CrashLoopCase {
    func crossCheck(_ turn: AIDiagnosisTurn, assistant: DesktopAIAssistant, now: Date = Date()) -> CrashLoopCrossCheck? {
        guard exit.status == "CrashLoopBackOff", assistant.scope == scope, turn.input.capturedAt >= started,
              assistant.turns.contains(where: { $0.id == turn.id }) else { return nil }
        let stale = submittedAt != nil || external || verificationStartedAt != nil || operation != nil
            || comparison?.capturedAt != turn.revisionCapturedAt
            || (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != log?.capturedAt)
        return assistant.evaluate(turn, exit: exit, stale: stale, now: now)
    }
}
