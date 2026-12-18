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
    let configuration: AIProviderConfiguration
    let policy: AIPrivacyPolicy
    let input: AIDiagnosisInput
    let messages: [AIModelMessage]
    let byteCount: Int
    let historyCount: Int
    let reduced: Bool
    let notices: [String]
    var issue: String?

    var fits: Bool { byteCount <= AIModelLimits.request }
    var requiresConfirmation: Bool { reduced || (policy.confirmExternal && configuration.mode != .cli) }
    var canSend: Bool { fits && issue == nil && !input.evidence.isEmpty && !input.question.trimmed.isEmpty }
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
            .init(id: $0.id, kind: $0.kind, title: mask($0.title), text: mask($0.text), truncated: $0.truncated)
        }
    }

    func build(configuration: AIProviderConfiguration, question: String, evidence: [AIEvidence],
               notices: [String], logTime: Date?, history: [AIDiagnosisTurn], changes: [String],
               language: StudioLanguage) throws -> AIRequestPreview {
        var items = sanitized(evidence)
        var context = history
        var notes = [String]()
        if !changes.isEmpty { notes.append(studioText("包含上次快照与本次状态的对比。")) }
        if let logTime, snapshot.capturedAt.timeIntervalSince(logTime) > 30 {
            notes.append(studioText("日志早于当前快照，刷新资源不会更新已附加的日志。"))
        }
        let adjusted = mask(question).trimmed
        let previous = changes.map(mask)
        let safeNotices = notices.map(mask)
        let namespace = policy.strict && !scope.pod.namespace.isEmpty ? "[NAMESPACE]" : mask(scope.pod.namespace)
        let name = policy.strict ? "[RESOURCE]" : mask(scope.pod.name)
        while true {
            var input = AIDiagnosisInput(question: adjusted, namespace: namespace, pod: name, capturedAt: snapshot.capturedAt,
                                         logCapturedAt: logTime, evidence: items, notices: safeNotices)
            input.previousObservations = previous
            input.resourceKind = scope.resourceTitle
            let messages = try input.messages(history: context, language: language)
            let count: Int
            switch configuration {
            case .api(let api):
                count = try AIChatCompletionsClient.requestData(model: api.model, messages: messages, configuration: api).count
            case .agentCLI, .cli:
                count = Self.cliData(messages).count
            }
            if count > AIModelLimits.request {
                if !context.isEmpty {
                    context.removeFirst()
                    continue
                }
                // Preserve the user's log selection and at least one item of each selected kind.
                if let last = items.lastIndex(where: { $0.kind == .event }),
                   items[..<last].contains(where: { $0.kind == .event }) {
                    items.remove(at: last)
                    continue
                }
            }
            if context.count < history.count {
                notes.append(studioText("受容量限制，已省略较早的 \(history.count - context.count) 轮问答。"))
            }
            if items.count < evidence.count {
                notes.append(studioText("受容量限制，已省略 \(evidence.count - items.count) 条事件，请核对预览。"))
            }
            var issue: String?
            if policy.offlineOnly && configuration.mode != .cli {
                issue = studioText("此集群只允许离线诊断，请在 AI 设置中选择离线 CLI。")
            } else if count > AIModelLimits.request {
                issue = AIModelError.requestTooLarge.localizedDescription
            } else { issue = nil }
            return .init(configuration: configuration, policy: policy, input: input, messages: messages, byteCount: count, historyCount: context.count,
                         reduced: context.count < history.count || items.count < evidence.count, notices: notes, issue: issue)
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
