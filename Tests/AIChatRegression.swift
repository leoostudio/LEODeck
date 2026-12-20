import Foundation

@MainActor
enum AIChatRegression {
    private struct General: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            #"{"summary":"OOMKilled indicates a memory-related termination.","evidenceIDs":[],"nextSteps":[]}"#
        }
    }

    static func run() async throws {
        let suite = "test.globalAI." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let connection = DesktopConnection(context: .init(name: "private-cluster", context: .init(cluster: "internal", user: "private-user")),
            executable: "/nonexistent", environment: [:])
        let general = AIPodScope.chat(.general, connection: connection, namespace: .named("private-ns"))
        let cluster = AIPodScope.chat(.cluster, connection: connection, namespace: .named("private-ns"))
        let assistant = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        let provider = AIProviderConfiguration.api(try .init(address: "https://model.example.invalid/v1/chat/completions", model: "fixture", credentialID: UUID()))
        assistant.providerForScope = { _ in provider }
        assistant.conversationVisible = { false }
        try check(assistant.create(general), "create general chat")
        assistant.refresh()
        assistant.question = "What is OOMKilled? api_key=synthetic-secret"
        guard let draft = assistant.preview(for: provider) else { throw DesktopReadError("No general draft") }
        let payload = draft.messages.map(\.content).joined()
        try check(draft.canSend && draft.input.evidence.isEmpty && !payload.contains("private-") && !payload.contains("synthetic-secret"),
                  "general request does not include environment, secrets or resource evidence")
        assistant.send(configuration: provider, client: General())
        await assistant.current.task?.value
        try check(assistant.turns.count == 1 && assistant.current.unread && assistant.turns[0].diagnosis.evidenceIDs.isEmpty,
                  "hidden general reply and no Kubernetes preflight")
        assistant.question = "Explain further"
        try check(assistant.preview(for: provider)?.historyCount == 1, "general chat history")
        let alternate = AIProviderConfiguration.api(try .init(address: "https://second.example.invalid/v1",
                                                              model: "second", credentialID: UUID()))
        assistant.savedProviders = { [alternate] }
        let first = assistant.current
        assistant.switchProvider(to: alternate)
        try check(assistant.provider(for: first) == alternate && assistant.question == "Explain further"
                  && first.turns.count == 1 && assistant.preview(for: alternate)?.historyCount == 0,
                  "service switch preserves the draft and visible answers without exporting history")
        assistant.fork(at: first.turns[0], editing: true)
        let branch = assistant.current
        try check(branch !== first && assistant.provider(for: branch) == provider
                  && assistant.preview(for: provider)?.requiresConfirmation == true,
                  "editing a question in a branch reviews the return to the default service")
        assistant.send(configuration: provider, client: General())
        await branch.task?.value
        try check(branch.timeline.attempts.isEmpty && branch.question == first.turns[0].input.question,
                  "an unconfirmed edit cannot send the original question to another service")
        try check(assistant.provider(for: first) == alternate, "the parent retains its session-only service")
        assistant.select(first)
        assistant.deleteSession(branch)
        assistant.newConversation()
        let second = assistant.current
        try check(first !== second && assistant.provider(for: second) == provider && assistant.provider(for: first) == alternate,
                  "same-scope chats have independent services")
        assistant.offlineOnly = true
        assistant.switchProvider(to: alternate)
        try check(second.providerOverride == nil, "offline policy blocks network selections")
        assistant.offlineOnly = false
        assistant.select(first)
        assistant.savedProviders = { [] }
        assistant.providersChanged()
        try check(assistant.provider(for: first) == nil && assistant.question == "Explain further",
                  "removed service cannot silently redirect the draft")
        assistant.savedProviders = { [alternate] }
        assistant.deleteSession(second)
        assistant.switchProvider(to: nil)
        try check(first.providerOverride == nil && assistant.provider(for: first) == provider,
                  "return to default service")
        let citation = #"{"summary":"invented","evidenceIDs":["S1"],"nextSteps":[]}"#
        try check((try? AIDiagnosis.decode(citation, allowedIDs: [], evidence: [], general: true)) == nil,
                  "general chat cannot invent citations")
        let noCitation = #"{"summary":"unverified","evidenceIDs":[],"nextSteps":[]}"#
        try check((try? AIDiagnosis.decode(noCitation, allowedIDs: ["S1"])) == nil, "resource answers still require evidence")
        let summary = AIClusterSummary(evidence: [.init(id: "S1", kind: .status, title: "Pods", text: "failure=1")],
            alerts: ["Pods × 1"], questions: ["Why?"], categories: [.pods],
            targets: [.init(kind: .pods, name: "private-pod", namespace: "private-ns", uid: "private-uid")])
        assistant.validSummary = { _ in true }
        assistant.readSummary = { summary }
        let selected = assistant.current
        defaults.set(true, forKey: AIAutoInspection.enabledKey)
        try check(assistant.postInspection(cluster, summary: summary, analysis: "Inspect failed Pods"), "proactive session")
        guard let inspection = assistant.sessions.first else { throw DesktopReadError("No inspection") }
        try check(assistant.current === selected && assistant.question == "Explain further" && inspection.isInspection &&
                  inspection.unread && inspection.pending == nil && inspection.timeline.attempts.isEmpty, "inspection does not steal focus or call remote provider")
        assistant.select(inspection)
        assistant.question = "What failed?"
        guard let preview = assistant.preview(for: provider) else { throw DesktopReadError("No cluster preview") }
        try check(preview.historyCount == 0 && preview.input.evidence == summary.evidence &&
                  !preview.messages.map(\.content).joined().contains("private-"), "aggregate-only and isolated histories")
        assistant.excluded = [.status]
        try check(assistant.preview(for: provider)?.canSend == false, "cannot send empty cluster evidence")
        assistant.excluded = []
        let client = AIAssistantRegression.ModelFixture()
        assistant.send(configuration: provider, client: client)
        await assistant.current.task?.value
        try check(assistant.turns.count == 1 && assistant.turns.first?.diagnosis.evidenceIDs == ["S1"], "cluster evidence grounding")
        assistant.validSummary = { _ in false }
        assistant.question = "Review again"
        assistant.send(configuration: provider, client: client)
        await assistant.current.task?.value
        try check(await client.requests.count == 1 && assistant.turns.count == 1, "revocation prevents invocation")
        assistant.validSummary = { _ in true }
        assistant.question = "Check the alerts"
        assistant.send(configuration: provider, client: General())
        await assistant.current.task?.value
        let unfinished = assistant.failures.map(\.id)
        try check(unfinished.count == 2 && assistant.retry != nil, "uncited cluster response leaves a retryable question")
        assistant.question = "Show the aggregate"
        assistant.providerForScope = { _ in alternate }
        assistant.providersChanged()
        try check(assistant.failures.map(\.id) == unfinished && assistant.retry == nil,
                  "changing defaults keeps unfinished questions but invalidates frozen retries")
        guard let redirected = assistant.preview(for: alternate) else { throw DesktopReadError("No redirected draft") }
        try check(redirected.canSend && redirected.requiresConfirmation && redirected.historyCount == 0,
                  "a new cluster default requires review before sending evidence from an open chat")
        assistant.send(configuration: alternate, client: client)
        await assistant.current.task?.value
        try check(await client.requests.count == 1, "unconfirmed default change cannot send evidence")
        assistant.sendConfirmed(configuration: alternate, historical: false, preview: redirected, client: client)
        await assistant.current.task?.value
        try check(await client.requests.count == 2 && !inspection.reviewProviderChange,
                  "explicit confirmation permits sending to the new default")
        assistant.expire()
        try check(assistant.sessions.isEmpty && assistant.expired && assistant.preview(for: provider) == nil, "environment change")
        print("PASS general chat, aggregate requests, evidence validation, proactive isolation and revocation")
    }

    static func automaticCLI(_ configuration: AILocalCLIConfiguration) async throws {
        let suite = "test.automaticCLI." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = AIProviderConfiguration.cli(configuration)
        let assistant = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        assistant.providerForScope = { _ in provider }
        assistant.validSummary = { _ in true }
        let cluster = AIPodScope.chat(.cluster, connection: DesktopWorkspace.standaloneAI, namespace: .named("default"))
        let summary = AIClusterSummary(evidence: [.init(id: "S1", kind: .status, title: "Pods", text: "synthetic-status-marker")],
                                       alerts: ["Pods × 1"], categories: [.pods])
        defaults.set(true, forKey: AIAutoInspection.enabledKey)
        defaults.set(try AIConnectionIdentity(provider).digest, forKey: AIAutoInspection.offlineKey)
        try check(assistant.postInspection(cluster, summary: summary, analysis: "Check Pods"), "post offline inspection")
        guard let automatic = assistant.sessions.first else { throw DesktopReadError("No proactive session") }
        await automatic.task?.value
        try check(automatic.turns.first?.diagnosis.evidenceIDs == ["S1"] && automatic.unread && assistant.scope == nil &&
                  automatic.phase == .idle && !automatic.automaticAnalysis, "approved offline CLI analysis without focus change")
        try check(assistant.postInspection(cluster, summary: summary, analysis: "Check Pods"), "second automatic check")
        guard let stopped = assistant.sessions.first else { throw DesktopReadError("No second inspection") }
        let task = stopped.task
        assistant.stopAutomaticAnalysis()
        await task?.value
        try check(stopped.phase == .idle && stopped.turns.isEmpty && !stopped.automaticAnalysis, "cancel automatic work")
        defaults.removeObject(forKey: AIAutoInspection.offlineKey)
        try check(assistant.postInspection(cluster, summary: summary, analysis: "Check Pods") &&
                  assistant.sessions.first?.pending == nil, "no model after revocation")
        assistant.expire()
        try check(assistant.sessions.isEmpty, "expire background-only inspections")
        print("PASS automatic analysis through the approved sandboxed CLI, cancellation and revocation")
    }

    private static func check(_ value: Bool, _ message: String) throws {
        if !value { throw DesktopReadError("AI chat regression: " + message) }
    }
}
