import CryptoKit
import Foundation

/// Persist only flags indexed by a digest of the configured cluster, never diagnostics or credentials.
struct AIPrivacyPolicy: Equatable, Sendable {
    var strict = false
    var offlineOnly = false
    var confirmExternal = false

    static func key(_ connection: DesktopConnection) -> String {
        let scope = connection.environmentScope
        let identity = scope.preferenceTarget.map { "server:" + $0 }
            ?? [scope.kubeconfig, scope.cluster ?? scope.context].joined(separator: "\u{0}")
        return "aiPrivacy." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    static func load(_ connection: DesktopConnection, from defaults: UserDefaults) -> Self {
        let flags = defaults.integer(forKey: key(connection))
        return .init(strict: flags & 1 != 0, offlineOnly: flags & 2 != 0, confirmExternal: flags & 4 != 0)
    }

    func save(_ connection: DesktopConnection, to defaults: UserDefaults) {
        defaults.set((strict ? 1 : 0) | (offlineOnly ? 2 : 0) | (confirmExternal ? 4 : 0), forKey: Self.key(connection))
    }
}

struct AIRequestPreview: Sendable {
    let id = UUID()
    let configuration: AIProviderConfiguration
    let policy: AIPrivacyPolicy
    let input: AIDiagnosisInput
    let messages: [AIModelMessage]
    let byteCount: Int
    let historyCount: Int
    let reduced: Bool
    var notices: [String]
    var issue: String?
    var plan = AIMemoryPlan()
    var pageFocus: AIPageFocus?

    var reviewDraft = false
    var fits: Bool { byteCount <= AIModelLimits.request }
    var requiresConfirmation: Bool { reviewDraft || reduced || (policy.confirmExternal && configuration.mode != .cli) }
    var canSend: Bool { fits && issue == nil && (input.chatMode == AIChatMode.general.rawValue || !input.evidence.isEmpty) && !input.question.trimmed.isEmpty }
}

struct AIRequestBuilder {
    let scope: AIPodScope
    let snapshot: AIPodSnapshot
    let policy: AIPrivacyPolicy

    static func cliData(_ messages: [AIModelMessage]) -> Data {
        Data(messages.map { "[\($0.role.uppercased())]\n\($0.content)" }.joined(separator: "\n\n").utf8)
    }

    func mask(_ text: String) -> String {
        guard policy.strict else { return AIEvidenceText.redact(text) }
        var masked = text
        let identifiers = [(scope.pod.name, "[RESOURCE]"), (scope.pod.namespace, "[NAMESPACE]")]
            + snapshot.containerNames.enumerated().map { ($0.element, "[CONTAINER_\($0.offset + 1)]") }
        for (identifier, alias) in identifiers.sorted(by: { $0.0.count > $1.0.count }) where !identifier.isEmpty && masked.contains(identifier) {
            let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: identifier) + "(?![a-z0-9])"
            masked = masked.replacingOccurrences(of: pattern, with: alias, options: .regularExpression)
        }
        return AIEvidenceText.strictRedact(masked)
    }

    func sanitized(_ items: [AIEvidence]) -> [AIEvidence] {
        items.map {
            .init(id: $0.id, kind: $0.kind, title: mask($0.title), text: mask($0.text), truncated: $0.truncated, source: $0.source)
        }
    }

    func build(configuration: AIProviderConfiguration, question: String, evidence: [AIEvidence],
               notices: [String], logTime: Date?, history: [AIDiagnosisTurn], changes: [String],
               language: StudioLanguage, plan initialPlan: AIMemoryPlan? = nil, comparing: Bool = false,
               decision: AIDecisionContext? = nil, pageFocus: AIPageFocus? = nil) throws -> AIRequestPreview {
        var evidence = evidence
        var notices = notices
        if let pageFocus {
            guard scope.mode == .resource, scope.pod == pageFocus.target, snapshot.identity == scope.pod else {
                throw ResourceMutationFailure.targetChanged
            }
            if let uid = pageFocus.warningUID {
                // Aliases can change between reads. Only match the local UID, then
                // discard it before serialization and retain the actual citation ID.
                evidence.removeAll { $0.kind == .event && $0.eventUID != uid }
                if let event = evidence.first(where: { $0.kind == .event }) {
                    notices.append(studioText("请优先解释所选告警并引用 \(event.id)。"))
                } else {
                    notices.append(studioText("未附加所选告警，不能用其他事件代替。"))
                }
            } else if pageFocus.isLogSelection {
                if let log = evidence.first(where: { $0.kind == .log }) {
                    notices.append(studioText("所选错误仅指日志片段 \(log.id)。"))
                }
            } else if pageFocus.source != .unavailable {
                notices.append(studioText("当前查看 · \(pageFocus.label)"))
            }
        }
        var items = sanitized(evidence)
        var selection = initialPlan ?? AIMemoryPlan()
        var context = initialPlan == nil ? history : history.filter { selection.full.contains($0.id) }
        var compact = history.filter { selection.summarized.contains($0.id) }
        var compacted = false
        var notesByID = [UUID: AIHistoricNote]()
        func note(_ turn: AIDiagnosisTurn) -> AIHistoricNote {
            func clip(_ text: String) -> String { AIEvidenceText.clip(mask(text), bytes: 240) }
            if let cached = notesByID[turn.id] { return cached }
            let result = AIHistoricNote(turn: turn.number, revision: turn.revision, capturedAt: turn.input.capturedAt,
                         question: clip(turn.input.question), assessment: clip(turn.diagnosis.summary),
                         outstanding: turn.diagnosis.missingInformation.map(clip),
                         suggestedChecks: turn.diagnosis.nextSteps.prefix(2).map(clip))
            notesByID[turn.id] = result
            return result
        }
        var notes = [String]()
        if !changes.isEmpty { notes.append(studioText("包含上次快照与本次状态的对比。")) }
        if let logTime, snapshot.capturedAt.timeIntervalSince(logTime) > 30 {
            notes.append(studioText("日志早于当前快照，刷新资源不会更新已附加的日志。"))
        }
        let adjusted = mask(question).trimmed
        let previous = changes.map(mask)
        let safeNotices = notices.map(mask)
        let namespace = policy.strict && !scope.pod.namespace.isEmpty ? "[NAMESPACE]" : mask(scope.pod.namespace)
        let name = scope.mode != .resource ? "" : (policy.strict ? "[RESOURCE]" : mask(scope.pod.name))
        while true {
            var input = AIDiagnosisInput(question: adjusted, namespace: namespace, pod: name, capturedAt: snapshot.capturedAt,
                                         logCapturedAt: logTime, evidence: items, notices: safeNotices)
            input.previousObservations = previous
            input.resourceKind = scope.resourceTitle
            if scope.mode != .resource { input.chatMode = scope.mode.rawValue }
            if !compact.isEmpty { input.priorTurns = compact.map(note) }
            if let ref = selection.reference { input.focusTurn = context.first { $0.id == ref }?.number }
            if let item = selection.item { input.focusItem = mask(item.label + " · " + item.text) }
            if selection.revision > 0 { input.revision = selection.revision }
            if selection.historical { input.historicalSnapshot = true }
            if comparing { input.comparison = true }
            let messages: [AIModelMessage]
            if let decision {
                messages = try AIDecisionProtocol.messages(input: input, history: context, options: decision.options,
                    callsRemaining: decision.callsRemaining, outcomes: decision.outcomes, language: language)
            } else {
                messages = try input.messages(history: context, language: language)
            }
            let count: Int
            switch configuration {
            case .api(let api):
                count = try AIChatCompletionsClient.requestData(model: api.model, messages: messages, configuration: api).count
            case .agentCLI, .cli:
                count = Self.cliData(messages).count
            }
            if count > AIModelLimits.request {
                if let index = context.firstIndex(where: { !selection.required.contains($0.id) }),
                   initialPlan != nil, context.count > 2, compact.count < 24 {
                    let turn = context.remove(at: index)
                    selection.reasons[turn.id] = .summary
                    compact.append(turn)
                    compact.sort { $0.number < $1.number }
                    compacted = true
                    continue
                }
                if !compact.isEmpty {
                    selection.reasons[compact.removeFirst().id] = .budget
                    continue
                }
                if let index = context.firstIndex(where: { !selection.required.contains($0.id) }) {
                    selection.reasons[context.remove(at: index).id] = .budget
                    continue
                }
                // Preserve the user's log selection and at least one item of each selected kind.
                if let last = items.lastIndex(where: { $0.kind == .event }),
                   items[..<last].contains(where: { $0.kind == .event }) {
                    items.remove(at: last)
                    continue
                }
            }
            selection.full = context.map(\.id)
            selection.summarized = compact.map(\.id)
            let dropped = initialPlan == nil ? history.count - context.count : selection.reasons.values.filter { $0 == .budget }.count
            if compacted { notes.append(studioText("容量有限，部分较早问答已改用摘要。")) }
            if dropped > 0 {
                notes.append(studioText("受容量限制，已省略较早的问答。") + " (" + String(dropped) + ")")
            }
            if items.count < evidence.count {
                notes.append(studioText("受容量限制，已省略 \(evidence.count - items.count) 条事件，请核对预览。"))
            }
            var issue: String?
            if !selection.choices.isEmpty && selection.item == nil {
                issue = studioText("请选择要追问的具体内容。")
            } else if selection.incompleteOriginal {
                issue = studioText("最初的问题尚未完成。可选择引用第 1 轮已完成的回答。")
            } else if selection.invalidReference {
                issue = studioText("引用的问答不可用或已排除。请检查上下文或取消引用。")
            } else if policy.offlineOnly && configuration.mode != .cli {
                issue = studioText("此集群只允许离线诊断，请在 AI 设置中选择离线 CLI。")
            } else if count > AIModelLimits.request {
                issue = AIModelError.requestTooLarge.localizedDescription
            } else { issue = nil }
            return .init(configuration: configuration, policy: policy, input: input, messages: messages, byteCount: count, historyCount: context.count,
                         reduced: dropped > 0 || compacted || items.count < evidence.count || !selection.related.isEmpty,
                         notices: notes, issue: issue, plan: selection, pageFocus: pageFocus)
        }
    }
}

/// Only reports explicitly saved by the operator. Never used to construct model context.
struct AILocalReport: Codable, Identifiable {
    let id: UUID
    let capturedAt: Date
    let text: String

    static let prefix = "aiSavedReports."

    static func clearAll(in defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }

    static func key(for scope: AIPodScope) -> String {
        let fields = [AIPrivacyPolicy.key(scope.connection), scope.connection.context.name,
                      scope.connection.context.context.user, scope.pod.kind.rawValue, scope.pod.namespace,
                      scope.pod.name, scope.pod.uid ?? ""]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
        return prefix + Data(digest).base64EncodedString()
    }
}
