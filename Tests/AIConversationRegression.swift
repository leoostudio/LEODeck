import Foundation
import Synchronization

/// Runs inside the workspace's synthetic Pod fixture. Every model call uses a local test double.
@MainActor
enum AIConversationRegression {
    private typealias Model = AIAssistantRegression.ModelFixture

    /// Simulate a transport that has already submitted its request and ignores local cancellation.
    private final class PausedModel: AIModelClient {
        private let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        private let model = Model()
        var waiting: Bool { gate.withLock { $0 != nil } }

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            let response = try await model.complete(messages)
            await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
            return response
        }

        func release() {
            let continuation = gate.withLock { value in
                defer { value = nil }
                return value
            }
            continuation?.resume()
        }
    }

    private struct Timeout: AIModelClient {
        let recorder: Model
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            _ = try await recorder.complete(messages)
            throw AIModelError.timedOut
        }
    }

    static func run(scope: AIPodScope, peer: DesktopResourceReference, defaults: UserDefaults, configuration: AIProviderConfiguration) async throws {
        let assistant = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { assistant.close() }
        assistant.open(scope)
        await assistant.current.task?.value
        try check(assistant.snapshot != nil, "collect a fixture snapshot")
        assistant.excluded = [.event]
        try await memoryAndBranches(assistant, configuration)
        try await boundedContext(scope, configuration, defaults)
        try await interruptedQuestion(scope, configuration, defaults)
        try await boundedFailures(scope, configuration, defaults)
        try await concurrentSessions(assistant, configuration)
        try await retry(assistant, configuration)
        try await relatedResource(assistant, configuration, scope: scope, peer: peer)
        try await taskSubmissions(scope)
        try await expiredSubmission(scope)
        print("PASS AI conversation memory, private turns, branch isolation, cancellation and frozen retry")
    }

    private actor DefinitionModel: AIModelClient {
        private(set) var requests = [[AIModelMessage]]()

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            requests.append(messages)
            return #"{"summary":"A Pod contains one or more containers.","evidenceIDs":[],"nextSteps":[]}"#
        }
    }

    private static func taskSubmissions(_ scope: AIPodScope) async throws {
        let suite = "test.aiSubmissions." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing task defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        let provider = AIProviderConfiguration.api(try .init(address: "https://model.example.invalid/v1",
                                                            model: "task-fixture", credentialID: UUID()))
        app.providerForScope = { _ in provider }
        app.open(scope)
        let state = app.current
        await state.task?.value
        app.confirmExternal = true
        try check(state.snapshot?.collectedEvents == false, "opening a Pod only seeds its status")

        let model = Model()
        app.question = "inspect the container api_key=synthetic-secret"
        app.submit(provider, mode: .next, client: model)
        guard let plan = state.taskPlan else { throw DesktopReadError("Missing read authorization") }
        try check(plan.offerEvents && state.phase == .idle && state.approval == nil && app.question.isEmpty,
                  "an optional source requires an explicit grant before collection")
        app.approveMaterials(plan.selection)
        try check(state.phase == .collecting, "read grant starts collection")
        // Same MainActor turn. The reader cannot finish before the supplement arrives.
        app.question = "prioritize the rollout"
        app.submit(provider, mode: .supplement, client: model)
        app.question = "independent draft"
        try await MaintenanceSmoke.wait { state.approval != nil }
        guard let review = state.approval else { throw DesktopReadError("Missing inline confirmation") }
        try check(await model.requests.isEmpty, "read permission does not authorize external delivery")
        try check(review.input.question.contains("prioritize the rollout") &&
                  review.input.evidence.contains { $0.kind == .event } &&
                  !review.messages.contains { $0.content.contains("synthetic-secret") || $0.content.contains("independent draft") },
                  "collecting incorporates submitted details only and masks sensitive text")
        app.confirmApproval(review)
        try await MaintenanceSmoke.wait { state.phase == .idle && !state.hasTask }
        let requests = await model.requests
        try check(requests.count == 1 && requests[0].elementsEqual(review.messages, by: {
            $0.role == $1.role && $0.content == $1.content
        }) && app.question == "independent draft" && state.turns.count == 1,
                  "send exactly the reviewed request without consuming the next draft")

        let paused = PausedModel()
        defer { paused.release() }
        app.question = "review the last restart"
        app.submit(provider, mode: .next, client: paused)
        guard let running = state.approval else { throw DesktopReadError("Missing next approval") }
        app.confirmApproval(running)
        try await MaintenanceSmoke.wait { paused.waiting }
        let late = state.task
        app.question = "queued question"
        app.submit(provider, mode: .next, client: model)
        guard let queued = state.queue.first else { throw DesktopReadError("Missing queued question") }
        try check(queued.mode == .next && app.question.isEmpty && state.pending?.preview.input.question == running.input.question,
                  "queueing a question preserves the frozen request")
        app.withdraw(queued.id)
        try check(state.queue.isEmpty && app.question == "queued question", "withdraw restores a queued question for editing")
        app.question = "late supplement"
        app.submit(provider, mode: .supplement, client: model)
        guard let supplement = state.queue.first else { throw DesktopReadError("Missing queued supplement") }
        app.question = "preserve the editor"
        app.withdraw(supplement.id)
        try check(state.queue.isEmpty && app.question == "preserve the editor" && state.pending?.stage == .waiting,
                  "withdrawing a supplement cannot replace a nonempty editor")

        let definition = DefinitionModel()
        app.question = "What is a Pod?"
        app.submit(provider, mode: .redirect, client: definition)
        paused.release()
        await late?.value
        guard let concept = state.approval else { throw DesktopReadError("Missing redirected approval") }
        try check(state.turns.count == 1 && state.timeline.attempts.last?.discarded == true,
                  "a redirected request cannot append a late answer")
        try check(concept.input.chatMode == AIChatMode.general.rawValue && concept.input.evidence.isEmpty &&
                  concept.input.pod.isEmpty && concept.input.namespace.isEmpty && concept.historyCount == 0 &&
                  !concept.messages.contains { $0.content.contains("prioritize the rollout") || $0.content.contains("fixture-warning-message") },
                  "a concept question inside resource diagnosis leaves out the resource and its history")
        app.confirmApproval(concept)
        try await MaintenanceSmoke.wait { state.phase == .idle && !state.hasTask }
        try check(await definition.requests.count == 1 && state.turns.count == 2,
                  "confirmed definition uses the new client without a cluster citation")
        let delayed = PausedModel()
        defer { delayed.release() }
        app.question = "inspect the last exit"
        app.submit(provider, mode: .next, client: delayed)
        guard let proposal = state.approval else { throw DesktopReadError("Missing delayed approval") }
        app.confirmApproval(proposal)
        try await MaintenanceSmoke.wait { delayed.waiting }
        app.question = "started after deployment"
        app.submit(provider, mode: .supplement, client: model)
        app.question = "check resources first"
        app.submit(provider, mode: .supplement, client: model)
        app.question = "next draft"
        delayed.release()
        try await MaintenanceSmoke.wait { state.approval != nil }
        try check(await model.requests.count == 1 && state.queue.isEmpty && state.turns.count == 3 &&
                  state.approval?.input.question == "started after deployment\ncheck resources first" &&
                  app.question == "next draft", "late supplements combine for review without a second unapproved call")
        app.cancelApproval()
        let alternate = AIProviderConfiguration.api(try .init(address: "https://alternate.example.invalid/v1",
                                                             model: "branch-fixture", credentialID: UUID()))
        app.confirmExternal = false
        app.providerForScope = { _ in alternate }
        app.fork(at: state.turns[1], editing: true)
        app.submit(alternate, mode: .next, client: definition)
        guard let redirected = app.current.approval else { throw DesktopReadError("Missing definition branch review") }
        try check(await definition.requests.count == 1 && redirected.input.evidence.isEmpty && redirected.requiresConfirmation,
                  "editing a definition for another provider still requires confirmation")
        app.confirmApproval(redirected)
        await app.current.task?.value
        app.question = "inspect status only"
        try check(await definition.requests.count == 2 && app.preview(for: alternate)?.requiresConfirmation == true,
                  "a definition cannot authorize a subsequent upload of cluster evidence")
        print("PASS AI task authorization, collection, queue, withdrawal, redirect and concept isolation")
    }

    private static func expiredSubmission(_ scope: AIPodScope) async throws {
        let suite = "test.aiExpired." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing expiry defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        let provider = AIProviderConfiguration.api(try .init(address: "https://model.example.invalid/v1",
                                                            model: "task-fixture", credentialID: UUID()))
        app.providerForScope = { _ in provider }
        let model = Model()
        app.open(scope)
        let state = app.current
        await state.task?.value
        app.confirmExternal = true
        let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
        let old = try AIPodSnapshot.pod(row: row, warnings: nil, capturedAt: Date().addingTimeInterval(-31))
        state.snapshot = try AIPodSnapshot.pod(row: row, warnings: [], capturedAt: old.capturedAt)
        app.question = "inspect the deployment"
        app.submit(provider, mode: .next, client: model)
        try check(state.taskPlan?.offerEvents == true && state.phase == .idle, "expired optional reads require new consent")
        app.useExistingMaterials()
        try await MaintenanceSmoke.wait { state.approval != nil }
        try check(state.snapshot?.collectedEvents == false && state.approval?.input.evidence.allSatisfy { $0.kind == .status } == true,
                  "an expired snapshot cannot grant new event reads on behalf of the next task")
        app.cancelApproval()
        state.snapshot = old
        app.excluded = [.event, .log]
        app.question = "现在恢复了吗？"
        app.submit(nil, mode: .next, client: model)
        app.question = "still editing"
        try await MaintenanceSmoke.wait { !state.hasTask && state.phase == .idle }
        try check(await model.requests.isEmpty && state.localAnswers.count == 1 && !app.isStale &&
                  app.question == "still editing" && state.timeline.attempts.isEmpty,
                  "local status refresh needs no configured model and preserves a new draft")

        state.snapshot = old
        app.question = "inspect pod status only"
        app.submit(provider, mode: .next, client: model)
        try check(app.question.isEmpty && state.hasTask && state.phase == .collecting,
                  "an expired snapshot accepts the message and starts a refresh")
        try await MaintenanceSmoke.wait { state.approval != nil }
        guard let refreshed = state.approval else { throw DesktopReadError("Missing refreshed approval") }
        try check(!app.isStale && refreshed.input.capturedAt == state.snapshot?.capturedAt &&
                  refreshed.input.evidence.allSatisfy { $0.kind == .status }, "refresh respects excluded materials")
        app.offlineOnly = true
        app.confirmApproval(refreshed)
        await state.task?.value
        try check(await model.requests.isEmpty && state.approval == nil,
                  "changing privacy invalidates a previously captured confirmation")
        app.offlineOnly = false
        state.snapshot = nil
        app.question = "What is a Pod?"
        app.submit(provider, mode: .next, client: model)
        try check(state.snapshot == nil && state.approval?.canSend == true && state.approval?.input.evidence.isEmpty == true,
                  "definition questions work even when the inventory is unavailable without creating a resource snapshot")
        print("PASS AI expired evidence, local status, independent draft and approval revocation")
    }

    private static func memoryAndBranches(_ assistant: DesktopAIAssistant, _ configuration: AIProviderConfiguration) async throws {
        let model = Model()
        let original = assistant.current
        func preview() throws -> AIRequestPreview {
            guard let result = assistant.preview(for: configuration) else { throw DesktopReadError("Missing AI preview") }
            return result
        }
        for number in 1...12 {
            assistant.question = number == 1 ? "origin marker api_key=synthetic-secret" : "follow-up \(number)"
            assistant.send(configuration: configuration, client: model)
            await original.task?.value
            try check(original.turns.count == number, "complete follow-up \(number)")
        }
        let turns = original.turns
        let first = turns[0], second = turns[1]
        assistant.question = "continue diagnosis"
        let long = try preview()
        try check(long.plan.full == turns.suffix(10).map(\.id) && long.plan.summarized == [first.id, second.id]
                  && long.input.priorTurns?.map(\.turn) == [1, 2], "keep recent pairs and summarize older turns")
        try check(long.messages.last?.content.contains("origin marker") == true
                  && !long.messages.contains { $0.content.contains("synthetic-secret") }
                  && turns.allSatisfy { $0.input.priorTurns == nil }, "summaries are sanitized and never recursively stored")
        assistant.pinnedTurns = [second.id]
        assistant.question = "请回顾第一轮"
        let focused = try preview()
        try check(focused.input.focusTurn == 1 && focused.plan.full.contains(first.id)
                  && focused.plan.full.contains(second.id), "numbered reference and pin retain complete older pairs")
        assistant.reference = second.id
        let explicit = try preview()
        try check(explicit.input.focusTurn == 2, "explicit reference takes priority")
        assistant.reference = nil
        assistant.question = "Turn #999"
        let missing = try preview()
        try check(!missing.canSend && missing.plan.invalidReference, "unavailable reference blocks submission")
        assistant.question = "private marker"
        assistant.includeHistory = false
        assistant.remember = false
        assistant.send(configuration: configuration, client: model)
        await original.task?.value
        guard let hidden = original.turns.last else { throw DesktopReadError("Missing private turn") }
        let requests = await model.requests
        try check(requests.count == 13 && requests.last?.contains { $0.role == "assistant" } == false
                  && !hidden.allowedForMemory && hidden.sources.isEmpty, "private question sends no prior turns")
        assistant.question = "next draft"
        let after = try preview()
        try check(after.plan.reasons[hidden.id] == .privateTurn && after.plan.included.count == 12
                  && !after.messages.contains { $0.content.contains("private marker") }, "private content stays out of future prompts")
        let other = try AIProviderConfiguration.api(.init(address: "https://other.example.invalid/v1", model: "other"))
        try check(assistant.preview(for: other)?.plan.included.isEmpty == true, "switching services isolates prior context")

        assistant.fork(at: second)
        let branch = assistant.current
        try check(branch.parent == original.id && branch.parentTurn == 2 && branch.turns.map(\.id) == [first.id, second.id]
                  && branch.timeline.attempts.map(\.turn) == [1, 2], "fork copies only its ancestry")
        assistant.fork(at: second, editing: true)
        let edit = assistant.current
        try check(edit.turns.map(\.id) == [first.id] && edit.question == second.input.question
                  && edit.timeline.attempts.map(\.turn) == [1], "editing branches before the chosen turn")
        assistant.question = "edited branch"
        assistant.send(configuration: configuration, client: model)
        await edit.task?.value
        try check(edit.turns.count == 2 && edit.turns.last?.id != second.id && original.question == "next draft"
                  && branch.turns.last?.id == second.id, "branch answers and drafts do not overwrite their source")
        assistant.select(original)
        try check(assistant.receipt(for: second)?.historyCount == 1, "original input available in active memory")
        assistant.excludeTurn(first.id)
        try check(assistant.receipt(for: second) == nil, "dependent receipt removed on omission")
        let excluded = try preview()
        try check(excluded.plan.reasons[first.id] == .omitted && excluded.plan.reasons[second.id] == .dependency
                  && excluded.plan.included.isEmpty && !excluded.messages.contains { $0.content.contains("origin marker") },
                  "omission excludes all derived context, including pinned turns")
        assistant.select(branch)
        try check(assistant.history(for: configuration).isEmpty, "dependent memories are excluded in branches")
        assistant.excludeTurn(first.id, remove: true)
        try check(original.turns.map(\.id) == [hidden.id] && branch.turns.isEmpty && edit.turns.isEmpty
                  && edit.timeline.attempts.isEmpty, "delete derived turns across branches and preserve independent turns")
    }

    private static func boundedContext(_ scope: AIPodScope, _ configuration: AIProviderConfiguration, _ defaults: UserDefaults) async throws {
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        app.open(scope)
        let first = app.current
        await first.task?.value
        app.excluded = [.event]
        app.question = "pinned origin"
        let client = Model()
        app.send(configuration: configuration, client: client)
        await first.task?.value
        guard let seed = first.turns.first else { throw DesktopReadError("Missing seed for stress case") }
        first.pinnedTurns = [seed.id]
        for index in 2...100 {
            var pair = seed
            pair.number = index
            pair.id = UUID()
            pair.sources = [seed.id]
            first.turns.append(pair)
            let attempt = UUID()
            first.timeline.begin(id: attempt, turnID: pair.id, provider: configuration, historical: false,
                                 snapshot: pair.input.capturedAt, bytes: 256, evidence: 1, full: [seed.id])
            first.timeline.finish(id: attempt, outcome: .success)
        }
        first.number = 100
        try check(first.folded(seed.id) && !first.folded(first.turns[99].id) && first.conversationEntries.count == 100,
                  "long conversations collapse older answers without dropping entries")
        first.expandedTurns.insert(seed.id)
        try check(!first.folded(seed.id), "explicitly expanded history stays readable")
        let victim = first.turns[1].id
        app.fork(at: first.turns[1])
        let shared = app.current
        app.select(first)
        first.turns[99].sources.insert(victim)
        app.question = "Turn #1 " + String(repeating: "请详细解释建议", count: 60)
        let start = ContinuousClock.now
        guard let plan = app.preview(for: configuration) else { throw DesktopReadError("Missing stress preview") }
        let elapsed = start.duration(to: .now)
        try check(plan.requiresConfirmation && plan.fits && plan.plan.full.contains(seed.id)
                  && plan.plan.summarized.count <= 24 && plan.plan.excluded.count >= 65,
                  "bounded serialized input prioritizes the referenced origin over low-priority turns")
        app.sendConfirmed(configuration: configuration, historical: false, preview: plan, client: client)
        await first.task?.value
        try check(first.turns.count == 100 && first.turns.last?.number == 101 && first.turns.first?.id == seed.id
            && first.turns.allSatisfy { $0.id != victim } && first.turns.last?.sources.contains(victim) == true,
                  "evicting text preserves authorization ancestry in a sibling branch")
        app.select(shared)
        app.excludeTurn(victim, remove: true)
        try check(first.turns.last?.number == 99 && first.receipts.keys.allSatisfy { id in first.turns.contains { $0.id == id } },
                  "revocation in a sibling removes dependent turns and receipts after eviction")
        app.deleteSession(shared)
        app.select(first)
        while first.turns.count < 100 {
            var copy = seed
            copy.id = UUID()
            first.number += 1
            copy.number = first.number
            first.turns.append(copy)
        }
        first.pinnedTurns = Set(first.turns.map(\.id))
        app.includeHistory = false
        app.question = "new answer after pinning every older answer"
        app.send(configuration: configuration, client: client)
        await first.task?.value
        try check(first.turns.count == 100 && first.turns.last?.input.question == "new answer after pinning every older answer"
                  && first.pinnedTurns.count == 99 && !first.pinnedTurns.contains(seed.id) && first.receipts[seed.id] == nil,
                  "a full pinned session must retain its newest answer and release the oldest pin and receipt")
        for i in 2...8 {
            app.newConversation()
            app.question = "draft \(i)"
            await app.current.task?.value
        }
        let active = app.current
        app.newConversation()
        try check(app.sessions.count == 8 && app.current === active && app.question == "draft 8" && app.issue != nil,
                  "session limit does not silently discard drafts")
        let replacement = AIPodScope(connection: scope.connection, workspaceNamespace: scope.workspaceNamespace,
            pod: .init(kind: .pods, name: scope.pod.name, namespace: scope.pod.namespace, uid: "replacement"))
        try check(app.open(replacement) == .capacity && app.current === active && app.scope == scope
                  && app.failedTarget == scope.pod.name, "full window cannot masquerade as a different UID")
        app.dismissOpenFailure()
        app.select(first)
        app.deleteSession(active)
        app.fork(at: first.turns[0])
        let branch = app.current
        app.deleteSession(first)
        try check(!app.sessions.contains { $0 === first || $0 === branch }, "deleting parent revokes derived sessions")
        print("PASS 100-turn context, 8 sessions, explicit pin, pruning and cascade deletion (one preview \(elapsed))")
    }

    private static func interruptedQuestion(_ scope: AIPodScope, _ configuration: AIProviderConfiguration,
                                            _ defaults: UserDefaults) async throws {
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        app.open(scope)
        let source = app.current
        await source.task?.value
        let client = Model()
        app.question = "original interrupted"
        app.send(configuration: configuration, client: client)
        app.question = "follow-up draft"
        app.cancel()
        guard let failure = app.failures.first else { throw DesktopReadError("Missing preflight cancellation") }
        try check(failure.preview.input.question == "original interrupted" && app.question == "follow-up draft"
                  && app.retry == nil && app.timeline.attempts.last?.wasCalled == false, "preserve both unsent drafts")
        app.send(configuration: configuration, client: client)
        await source.task?.value
        try check(source.turns.first?.number == 1 && app.failures.first?.id == failure.id, "only completed pairs count")
        try check(source.conversationEntries.map(\.id) == [failure.id, source.turns[0].id],
                  "an earlier cancellation stays above a later successful answer")
        try check(app.report(for: source.turns[0], summaryOnly: true) != nil &&
                  source.suggestedQuestions.first != source.snapshot?.suggestedQuestions.first,
                  "a completed diagnosis supports conclusion copy and new follow-up suggestions")
        source.toggleRecovery()
        try check(source.recoveryConfirmed, "manual confirmation applies to this resource revision")
        app.refresh()
        await source.task?.value
        try check(!source.recoveryConfirmed && source.refreshSummary != nil,
                  "new evidence invalidates the previous recovery confirmation")
        app.question = "third draft"
        app.recoverFailure(failure.id, refresh: true)
        await app.current.task?.value
        let requests = await client.requests
        try check(source.question == "third draft" && app.question == "original interrupted" && requests.count == 1
                  && app.preview(for: configuration)?.requiresConfirmation == true, "recovery never submits or replaces another draft")
        app.oneShot = true
        for question in ["如何验证恢复？", "先核对什么？如何验证恢复？", "How can I verify recovery?"] {
            app.question = question
            try check(app.preview(for: configuration)?.canSend == true, "explaining how to verify recovery is a historical question")
        }
        for question in ["恢复了吗？", "如何验证恢复？现在可以发布吗？", "可以恢复流量了吗", "故障是否已经解除", "Can we resume traffic?", "Ready now?", "Current status?", "健康吗？"] {
            app.question = question
            try check(app.preview(for: configuration)?.canSend == false, "historical mode cannot authorize live decisions")
        }
        app.question = "explain this snapshot"
        guard let draft = app.preview(for: configuration) else { throw DesktopReadError("Missing one-shot preview") }
        app.sendConfirmed(configuration: configuration, historical: true, preview: draft, client: client)
        await app.current.task?.value
        try check(app.turns.last?.historical == true && !app.historicalMode, "one-shot history never locks the next question")
    }

    private static func boundedFailures(_ scope: AIPodScope, _ configuration: AIProviderConfiguration,
                                        _ defaults: UserDefaults) async throws {
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        app.open(scope)
        let state = app.current
        await state.task?.value
        app.question = "question before the limit"
        guard let seed = app.preview(for: configuration) else { throw DesktopReadError("Missing failure preview") }
        state.failures = (1...99).map { ordinal in
            AIConversationAttempt(id: UUID(), turnID: UUID(), configuration: configuration, preview: seed,
                                  historical: false, keys: app.customKeys, excluded: app.excluded, ordinal: ordinal)
        }
        state.firstQuestion = state.failures.first?.turnID
        state.questionCount = state.failures.count
        let model = Model()
        app.send(configuration: configuration, client: Timeout(recorder: model))
        await state.task?.value
        guard let failed = app.retry, let oldest = app.failures.first else {
            throw DesktopReadError("Missing retry at the unfinished question limit")
        }
        app.question = "keep the new draft"
        let full = app.preview(for: configuration)
        app.sendConfirmed(configuration: configuration, historical: false, preview: seed, client: model)
        await state.task?.value
        let requests = await model.requests
        try check(full?.canSend == false && full?.issue?.contains("100") == true && requests.count == 1
                  && state.questionCount == 100 && app.failures.count == 100 && app.failures.first?.id == oldest.id
                  && app.question == "keep the new draft", "full session preserves unfinished questions and the next draft")
        app.question = "What is a Pod?"
        app.submit(configuration, mode: .next, client: model)
        await state.task?.value
        try check(await model.requests.count == 1 && state.failures.count == 100 && !state.hasTask &&
                  app.question == "What is a Pod?" && app.preview(for: configuration)?.canSend == false,
                  "a concept question cannot bypass the unfinished question limit")
        app.question = "keep the new draft"
        app.retryFailed(failed.id, configuration: configuration, client: model)
        await state.task?.value
        try check(app.turns.last?.id == failed.turnID && app.failures.count == 99 && state.questionCount == 100
                  && app.question == "keep the new draft" && app.preview(for: configuration)?.canSend == true,
                  "a frozen retry can finish at capacity without consuming another question")
        app.send(configuration: configuration, client: model)
        app.cancel()
        try check(app.failures.count == 100 && app.preview(for: configuration)?.canSend == true,
                  "a restored preflight question can continue at capacity")
        app.question = "a different draft"
        try check(app.preview(for: configuration)?.canSend == false, "edited draft needs a free slot")
        app.discardFailure(oldest.id)
        try check(app.preview(for: configuration)?.canSend == true && app.question == "a different draft",
                  "discarding one unfinished question releases capacity without editing the draft")
        print("PASS unfinished question limit, draft retention, retry, restoration and discard")
    }

    private static func concurrentSessions(_ assistant: DesktopAIAssistant, _ configuration: AIProviderConfiguration) async throws {
        assistant.newConversation()
        let a = assistant.current
        await a.task?.value
        assistant.newConversation()
        let b = assistant.current
        await b.task?.value
        let first = PausedModel(), second = PausedModel()
        defer { first.release(); second.release() }
        assistant.select(a)
        assistant.question = "alpha"
        assistant.send(configuration: configuration, client: first)
        assistant.select(b)
        assistant.question = "beta"
        assistant.send(configuration: configuration, client: second)
        try await MaintenanceSmoke.wait { first.waiting && second.waiting }
        let optedInWhileWaiting = Date()
        try check(a.pending?.stage == .waiting && b.pending?.stage == .waiting, "both requests independently reach model wait")
        assistant.question = "keep beta draft"
        let late = b.task
        assistant.cancel()
        try check(b.phase == .idle && b.retry?.stopped == true && a.phase == .sending, "cancel affects one session")
        first.release()
        await a.task?.value
        try check((a.turns.first?.createdAt ?? .distantFuture) <= optedInWhileWaiting,
                  "archive consent is checked against submission time, before the model returned")
        try check(a.unread && a.turns.map(\.input.question) == ["alpha"] && b.turns.isEmpty
                  && assistant.current === b && assistant.question == "keep beta draft", "background completion cannot switch sessions")
        second.release()
        await late?.value
        try check(b.turns.isEmpty && b.timeline.attempts.last?.outcome == .stopped
                  && b.timeline.attempts.last?.discarded == true && b.question == "keep beta draft",
                  "late success after cancellation cannot append a turn or overwrite the draft")
        assistant.select(a)
        try check(!a.unread && a.timeline.attempts.last?.outcome == .success, "opening background result acknowledges it")
    }

    private static func retry(_ assistant: DesktopAIAssistant, _ configuration: AIProviderConfiguration) async throws {
        let recorder = Model()
        assistant.question = "frozen request"
        assistant.send(configuration: configuration, client: Timeout(recorder: recorder))
        await assistant.current.task?.value
        guard let failed = assistant.retry else { throw DesktopReadError("Missing retry for model timeout") }
        try check(assistant.timeline.attempts.last?.issue == .timeout && failed.preview.historyCount == 1,
                  "timeout preserves the original memory selection")
        assistant.question = "unsubmitted draft"
        assistant.excluded.insert(.event)
        assistant.retryFailed(failed.id, configuration: configuration, client: recorder)
        await assistant.current.task?.value
        let rejected = await recorder.requests
        try check(rejected.count == 1 && assistant.issue != nil && assistant.question == "unsubmitted draft",
                  "retry refuses changed evidence authorization")
        assistant.excluded.remove(.event)
        assistant.retryFailed(failed.id, configuration: configuration, client: recorder)
        await assistant.current.task?.value
        let requests = await recorder.requests
        try check(requests.count == 2 && requests[0].elementsEqual(requests[1], by: { $0.role == $1.role && $0.content == $1.content }),
                  "retry sends the exact frozen request")
        try check(assistant.turns.last?.id == failed.turnID && assistant.turns.last?.input.question == "frozen request"
                  && assistant.question == "unsubmitted draft" && assistant.retry == nil
                  && assistant.timeline.attempts.last?.number == 2 && assistant.timeline.attempts.last?.outcome == .success,
                  "retry shares the original turn and preserves the next draft")
    }

    private static func relatedResource(_ assistant: DesktopAIAssistant, _ configuration: AIProviderConfiguration,
                                        scope: AIPodScope, peer: DesktopResourceReference) async throws {
        let original = assistant.current
        let other = AIPodScope(connection: scope.connection, workspaceNamespace: scope.workspaceNamespace, pod: peer)
        assistant.open(other)
        let linked = assistant.current
        await linked.task?.value
        guard let snapshot = linked.snapshot else { throw DesktopReadError("Missing related fixture") }
        assistant.question = "isolated peer draft"
        assistant.open(scope, resume: true)
        try check(assistant.current === original && original.question == "unsubmitted draft", "restore the correct resource session")
        let link = AIRelatedSnapshot(id: linked.id, scope: other, snapshot: snapshot)
        assistant.related = [link]
        guard let draft = assistant.preview(for: configuration) else { throw DesktopReadError("Missing related request") }
        try check(draft.requiresConfirmation && draft.input.evidence.contains { $0.id == "A1" }
            && !draft.messages.contains { $0.content.contains("isolated peer draft") }, "link sends only status with confirmation")
        let recorder = Model()
        let updated = try await AIPodSnapshot.read(other, log: nil)
        assistant.related = [AIRelatedSnapshot(id: linked.id, scope: other, snapshot: updated)]
        try check(assistant.preview(for: configuration)?.plan.relationVersion == [updated.capturedAt],
                  "a new source snapshot invalidates the preview even when its session ID is unchanged")
        let attempts = original.timeline.attempts.count
        assistant.sendConfirmed(configuration: configuration, historical: false, preview: draft, client: recorder)
        try check(original.phase == .idle && original.timeline.attempts.count == attempts,
                  "approval of a previous source snapshot cannot authorize its replacement")
        assistant.related = [link]
        assistant.send(configuration: configuration, client: recorder)
        try check(assistant.phase == .idle && assistant.issue != nil, "related status cannot bypass explicit review")
        linked.excluded.insert(.status)
        assistant.sendConfirmed(configuration: configuration, historical: false, preview: draft, client: recorder)
        await original.task?.value
        let blocked = await recorder.requests
        try check(blocked.isEmpty && original.timeline.attempts.last?.outcome == .blocked, "source revocation blocks linked sends")
        linked.excluded.remove(.status)
        assistant.sendConfirmed(configuration: configuration, historical: false, preview: draft, client: recorder)
        await original.task?.value
        guard let turn = original.turns.last, turn.relatedEvidence else { throw DesktopReadError("Missing linked reply") }
        try check(assistant.related.isEmpty && assistant.preview(for: configuration)?.plan.included.contains(turn.id) == false,
                  "related selection is consumed once and the answer is excluded from later prompts")
        assistant.related = [link]
        assistant.question = "review the linked pod"
        assistant.excluded.insert(.event)
        assistant.submit(configuration, mode: .next, client: recorder)
        guard let linkedReview = original.approval else { throw DesktopReadError("Missing linked approval") }
        assistant.deleteSession(linked)
        assistant.confirmApproval(linkedReview)
        try check(original.approval == nil && !original.hasTask && original.phase == .idle &&
                  assistant.question == "review the linked pod", "deleting a source invalidates its pending preview and preserves the question")
        try check(assistant.related.isEmpty && assistant.current === original, "deleting the source revokes the link")
        assistant.refresh()
        await original.task?.value
        assistant.refresh()
        await original.task?.value
        assistant.compare = true
        assistant.comparisonVersion = 1
        assistant.question = "compare the snapshots"
        let comparison = assistant.preview(for: configuration)
        try check(comparison?.input.previousObservations.count == 2 && comparison?.input.previousObservations.first?.contains("V1") == true
            && comparison?.input.previousObservations.last?.contains("V3") == true, "preserve intermediate revisions despite equal status")
        assistant.locked = true
        assistant.question = "现在恢复了吗？"
        try check(assistant.preview(for: configuration)?.canSend == false, "cannot assess live recovery on a locked snapshot")
        assistant.expire()
        try check(assistant.expired && assistant.sessions.isEmpty && assistant.preview(for: configuration) == nil
                  && assistant.turns.last?.id == turn.id, "expired resource retains only a read-only diagnosis")
    }

    private static func check(_ passed: Bool, _ message: String) throws {
        if !passed { throw DesktopReadError("AI conversation regression: " + message) }
    }
}
