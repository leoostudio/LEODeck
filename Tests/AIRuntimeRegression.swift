import Foundation
import Synchronization

/// End-to-end runs with synthetic Kubernetes resources and a scripted provider.
/// The script resolves action handles from each request. Different observations
/// for the same initial Pod must change the next action, not just the final text.
@MainActor
enum AIRuntimeRegression {
    private struct Input: Decodable, Sendable {
        let actions: [AIDecisionOption]
        let evidence: [AIEvidence]
        let finalOnly: Bool
        let callsRemainingIncludingThis: Int
        var ids: Set<String> { Set(evidence.map(\.id)) }
    }

    private actor Model: AIModelClient {
        enum Mode { case diagnose, direct, unknownAction, wrongCitation }
        let mode: Mode
        private(set) var requests = [[AIModelMessage]]()
        private(set) var inputs = [Input]()

        init(_ mode: Mode = .diagnose) { self.mode = mode }

        nonisolated static func final(_ id: String) -> String {
            #"{"version":1,"kind":"final","actionID":null,"purpose":null,"diagnosis":{"summary":"Fixture finding","evidenceIDs":["\#(id)"],"observations":[],"hypotheses":[],"nextSteps":[],"checks":[],"missingInformation":null,"recoveryChecks":[]}}"#
        }

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            requests.append(messages)
            guard let body = messages.last?.content else { throw DesktopReadError("Missing investigation input") }
            let input = try JSONDecoder().decode(Input.self, from: Data(body.utf8))
            inputs.append(input)
            func read(_ kind: AIDecisionAction) throws -> String {
                guard let action = input.actions.first(where: { $0.kind == kind }) else {
                    throw DesktopReadError("Missing action " + kind.rawValue)
                }
                return #"{"version":1,"kind":"read","actionID":"\#(action.id)","purpose":"Check the supplied resource","diagnosis":null}"#
            }
            switch mode {
            case .direct: return Self.final("S1")
            case .wrongCitation: return Self.final("E404")
            case .unknownAction:
                return #"{"version":1,"kind":"read","actionID":"not-issued","purpose":"Unregistered operation","diagnosis":null}"#
            case .diagnose:
                if input.ids.contains("L1") { return Self.final("L1") }
                if input.ids.contains("E1") { return Self.final("E1") }
                if input.ids.contains("E0") {
                    if input.finalOnly { return Self.final("E0") }
                    return try read(.previousLog)
                }
                return try read(.podWarnings)
            }
        }
    }

    private struct General: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            #"{"summary":"Scheduled answer","evidenceIDs":[],"nextSteps":[]}"#
        }
    }

    /// Simulates a provider that ignores cancellation after accepting the request.
    private final class Paused: AIModelClient {
        private let pending = Mutex<CheckedContinuation<Void, Never>?>(nil)
        var waiting: Bool { pending.withLock { $0 != nil } }
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            await withCheckedContinuation { continuation in pending.withLock { $0 = continuation } }
            if AIModelMessage.contract(for: messages) == .diagnosisV1 { return try await General().complete(messages) }
            return Model.final("S1")
        }
        func release() {
            let continuation = pending.withLock { value in
                defer { value = nil }
                return value
            }
            continuation?.resume()
        }
    }

    static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "test.investigation." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = DesktopAIAssistant(isEnabled: true, defaults: defaults)
        defer { app.close() }
        let provider = AIProviderConfiguration.api(try .init(address: "https://runtime.example.invalid/v1",
            model: "runtime-fixture", credentialID: UUID()))
        app.providerForScope = { _ in provider }

        func start(_ model: any AIModelClient, _ scenario: String = "empty",
                   automatic: Bool = true, question: String = "Why does this workload keep failing?",
                   goalMode: Bool = false, preauthorizeLog: Bool = false) async throws -> AIConversationSession {
            app.close()
            let scope = try AIToolRegression.scope(in: directory, mode: scenario)
            guard app.open(scope).opened else { throw DesktopReadError("Missing fixture session") }
            let state = app.current
            await state.task?.value
            guard state.snapshot != nil else { throw DesktopReadError("No initial investigation snapshot") }
            app.question = question
            let grant = preauthorizeLog ? state.snapshot.flatMap(AIGoalLogTarget.init) : nil
            app.startInvestigation(provider, events: true, automatic: automatic, goalMode: goalMode,
                                   goalLogGrant: grant, client: model)
            guard state.investigation != nil else { throw DesktopReadError("Run did not start: " + (app.issue ?? "")) }
            return state
        }

        let target = try AIToolRegression.scope(in: directory)
        try await scheduler(app, target, provider)
        try limits(target)
        app.close()
        app.open(target)
        await app.current.task?.value
        guard let first = app.snapshot else { throw DesktopReadError("Missing initial snapshot") }
        app.question = "Why does this Pod fail?"
        app.startInvestigation(provider, events: true, automatic: true)
        try check(app.current.investigation == nil && app.current.timeline.attempts.isEmpty && !app.question.isEmpty,
                  "an unverified provider cannot start a live investigation")
        app.current.snapshot = try await AIToolRegistry.execute(.podWarnings, scope: target, snapshot: first, strict: false).snapshot
        app.open(target)
        await app.current.task?.value
        try check(app.snapshot?.collectedEvents == false, "reopening must not repeat an earlier grant")
        app.close()
        var aggregate = AIClusterSummary()
        aggregate.include(.nodes, rows: [], at: .now)
        aggregate.include(.pods, rows: [], at: .now)
        aggregate.include(.events, rows: [], at: .now)
        app.create(.chat(.cluster, connection: target.connection, namespace: target.workspaceNamespace))
        app.current.installChatSnapshot(aggregate)
        app.validSummary = { _ in true }
        app.question = "只看状态，Pod 有几个？"
        let preview = app.preview(for: provider)
        let recorder = AIAssistantRegression.ModelFixture()
        app.submit(provider, mode: .next, client: recorder)
        await app.current.task?.value
        let submitted = await recorder.requests.first
        try check(preview?.input.evidence.map(\.id) == ["S1", "S2"] &&
                  preview?.messages.map(\.content) == submitted?.map(\.content),
                  "status-only must keep the S2 aggregate and send exactly the preview")

        let direct = Model(.direct)
        let simple = try await start(direct)
        try await completed(simple)
        try check(simple.turns.count == 1 && simple.investigation?.calls == 1 && simple.investigation?.reads == 0,
                  "a final decision completes with no optional tool")

        func completeGoal(_ state: AIConversationSession) async throws {
            var reviewed = Set<UUID>()
            while state.investigation?.active == true {
                try await MaintenanceSmoke.wait {
                    guard let run = state.investigation, run.active else { return true }
                    return run.requested != nil || run.approval != nil && !reviewed.contains(run.approvalID)
                }
                guard let run = state.investigation, run.active else { break }
                guard let draft = run.approval, reviewed.insert(run.approvalID).inserted,
                      !draft.input.evidence.contains(where: { $0.kind == .log }) else {
                    throw DesktopReadError("Unexpected goal approval: \(String(describing: run.requested)) · \(run.stage)")
                }
                app.approveInvestigation(run.approvalID)
            }
            try await completed(state)
        }

        for scenario in ["warning", "running"] {
            let model = Model(.direct)
            let goal = try await start(model, scenario, goalMode: true, preauthorizeLog: true)
            try await completeGoal(goal)
            let requests = await model.inputs
            let payload = await model.requests.flatMap { $0 }.map(\.content).joined(separator: "\n")
            try check(goal.investigation?.phase == .completed && goal.investigation?.reads == 2 &&
                      goal.investigation?.calls == 1 && requests.count == 1 && requests[0].finalOnly &&
                      !requests[0].ids.contains("L1") && goal.turns.first?.log == nil &&
                      goal.localAnswers.count == 1 && !payload.contains("DATABASE_HOST") &&
                      !payload.contains("Readiness handler deadline exceeded"),
                      "goal mode reads the relevant log before the model can finish and keeps it local")
        }

        for scenario in ["previous-empty", "current-forbidden"] {
            let model = Model(.direct)
            let goal = try await start(model, scenario, goalMode: true, preauthorizeLog: true)
            try await completeGoal(goal)
            try check(goal.investigation?.phase == .partial && goal.investigation?.calls == 1 &&
                      goal.turns.first?.diagnosis.missingInformation?.contains("日志证据缺失") == true &&
                      goal.turns.first?.diagnosis.missingInformation?.contains(
                        scenario == "previous-empty" ? "没有可用日志输出" : "无读取权限") == true,
                      "an empty or forbidden log read can only produce a partial result")
        }

        let imageGoal = try await start(Model(.direct), "image-pull", goalMode: true)
        try await completeGoal(imageGoal)
        try check(imageGoal.investigation?.reads == 1 && imageGoal.investigation?.phase == .completed,
                  "a pre-start failure checks events and skips application logs")

        let goalDenied = try await start(Model(.direct), "warning", goalMode: true)
        let goalLogApproval = try await checkpoint(goalDenied)
        try check(goalLogApproval.requested == .previousLog && goalLogApproval.calls == 0,
                  "goal mode asks for ungranted previous logs before invoking the model")
        app.skipInvestigation(goalLogApproval.approvalID)
        try await completeGoal(goalDenied)
        try check(goalDenied.investigation?.phase == .partial && goalDenied.investigation?.reads == 1 &&
                  goalDenied.turns.first?.diagnosis.missingInformation?.contains("用户跳过") == true,
                  "a declined goal log stays declined while the run considers other authorized evidence")

        let goalExisting = try await start(Model(.direct), question: "为什么失败？仅分析已有信息",
                                           goalMode: true, preauthorizeLog: true)
        try await completeGoal(goalExisting)
        try check(goalExisting.investigation?.reads == 0 && goalExisting.investigation?.phase == .partial &&
                  goalExisting.turns.first?.diagnosis.missingInformation?.contains("本轮仅分析已有证据") == true,
                  "only using existing evidence overrides even an explicit goal log grant")

        let early = Model()
        let warning = try await start(early, "warning")
        try await completed(warning)
        let earlyInputs = await early.inputs
        try check(earlyInputs.count == 2 && earlyInputs[0].ids == ["S1"] && earlyInputs[1].ids == ["S1", "E1"]
                  && warning.investigation?.reads == 1 && warning.turns.count == 1
                  && warning.turns.first?.diagnosis.evidenceIDs == ["E1"] && warning.log == nil,
                  "warning evidence ends the investigation without requesting logs")

        for sendLog in [true, false] {
            let model = Model()
            let state = try await start(model)
            let read = try await checkpoint(state)
            try check(read.requested == .previousLog && read.approval == nil && read.calls == 2 && read.reads == 1,
                      "zero warnings prompt a separate previous-log approval")
            app.question = "independent draft"
            app.approveInvestigation(read.approvalID)
            let delivery = try await checkpoint(state, after: read.approvalID)
            guard let draft = delivery.approval, draft.input.evidence.contains(where: { $0.kind == .log }) else {
                throw DesktopReadError("Missing exact log preview")
            }
            app.approveInvestigation(read.approvalID)
            try check(state.investigation?.approvalID == delivery.approvalID && state.investigation?.approval != nil,
                      "a stale read grant cannot approve sending the log")
            if sendLog { app.approveInvestigation(delivery.approvalID) }
            else { app.skipInvestigation(delivery.approvalID) }
            try await completed(state)
            let inputs = await model.inputs
            let requests = await model.requests
            try check(inputs.count == (sendLog ? 3 : 2) && requests.count == inputs.count &&
                      inputs[1].ids == ["S1", "E0"] && inputs[1].actions.allSatisfy { $0.kind == .previousLog } &&
                      !requests.prefix(2).flatMap({ $0 }).contains { $0.content.contains("DATABASE_HOST") } &&
                      state.question == "independent draft" && state.investigation?.reads == 2,
                      "log permission does not imply sending and the next draft stays independent")
            if sendLog {
                let trace = state.timeline.attempts.last?.investigation
                let export = try state.timeline.redactedJSON()
                try check(trace?.calls == 3 && trace?.reads == 2 && trace?.steps.isEmpty == false
                          && !export.contains("DATABASE_HOST") && !export.contains("Why does") && !export.contains("Fixture finding"),
                          "trace retains all decisions without exporting question, log or reply")
                try check(inputs[2].finalOnly && inputs[2].actions.isEmpty && inputs[2].callsRemainingIncludingThis == 1
                          && inputs[2].ids == ["S1", "E0", "L1"] && state.turns.count == 1
                          && state.turns[0].diagnosis.evidenceIDs == ["L1"]
                          && requests[2].elementsEqual(draft.messages, by: { $0.role == $1.role && $0.content == $1.content }),
                          "one approved final-only request commits one answer from three decisions")
            } else {
                try check(state.turns.isEmpty && state.localAnswers.count == 1,
                          "refusing delivery ends locally without another model call")
            }
        }

        let decline = Model()
        let refused = try await start(decline)
        let access = try await checkpoint(refused)
        app.skipInvestigation(access.approvalID)
        try await completed(refused)
        let refusedInputs = await decline.inputs
        try check(refused.investigation?.reads == 1 && refusedInputs.count <= 3 &&
                  refusedInputs.allSatisfy { !$0.ids.contains("L1") } &&
                  (refusedInputs.count < 3 || refusedInputs[2].finalOnly),
                  "a refused read cannot be offered again")

        let limited = Model(.direct)
        let existing = try await start(limited, question: "为什么失败？仅分析已有信息")
        try await completed(existing)
        let restricted = await limited.inputs
        try check(restricted.count == 1 && restricted[0].actions.isEmpty && restricted[0].finalOnly,
                  "an existing-evidence-only question cannot request a new tool")

        let revised = Model(.direct)
        let amending = try await start(revised, automatic: false)
        let superseded = try await checkpoint(amending)
        app.question = "Check startup timing"
        app.submit(provider, mode: .supplement, client: revised)
        let replacement = try await checkpoint(amending, after: superseded.approvalID)
        app.approveInvestigation(superseded.approvalID)
        let stillWaiting = await revised.requests.isEmpty
        try check(stillWaiting && amending.queue.isEmpty && replacement.approval?.input.question.contains("startup timing") == true,
                  "a supplement before the first invocation replaces the preview and invalidates its approval")
        app.approveInvestigation(replacement.approvalID)
        try await completed(amending)
        try check(amending.turns.count == 1 && amending.turns.first?.input.question.contains("startup timing") == true,
                  "the reviewed amended question commits once")

        let revoked = Model(.direct)
        let waiting = try await start(revoked, automatic: false)
        let originalApproval = try await checkpoint(waiting)
        app.question = "不要读取日志"
        app.submit(provider, mode: .supplement, client: revoked)
        app.approveInvestigation(originalApproval.approvalID)
        let revokedRequests = await revoked.requests
        try check(waiting.phase == .idle && revokedRequests.isEmpty && waiting.excluded.contains(.log),
                  "revocation during review invalidates the outstanding approval")

        app.close()
        let workload = try AIToolRegression.scope(in: directory, mode: "empty", kind: .deployments)
        app.open(workload)
        await app.current.task?.value
        app.question = "Why did this Deployment fail?"
        app.startInvestigation(provider, events: true, automatic: true, client: Model())
        try check(app.current.investigation == nil, "only a single Pod is eligible for a live investigation")

        for mode in [Model.Mode.wrongCitation, .unknownAction] {
            let invalid = Model(mode)
            let rejected = try await start(invalid)
            try await completed(rejected)
            let count = await invalid.requests.count
            try check(count == 1 && rejected.turns.isEmpty && rejected.localAnswers.count == 1 &&
                      rejected.investigation?.reads == 0, "an invalid decision cannot cause another action or a model answer")
        }

        let manual = Model(.direct)
        let held = try await start(manual, automatic: false)
        let sending = try await checkpoint(held)
        try check(sending.approval != nil && sending.calls == 0, "manual mode waits before its first model call")
        app.cancel()
        app.approveInvestigation(sending.approvalID)
        let unsent = await manual.requests.isEmpty
        try check(unsent && held.phase == .idle && held.turns.isEmpty && !held.question.isEmpty, "cancel invalidates an outstanding approval")

        let delayed = Paused()
        defer { delayed.release() }
        let original = try await start(delayed)
        let task = original.task
        try await MaintenanceSmoke.wait { delayed.waiting }
        app.cancel()
        app.question = "new draft"
        delayed.release()
        await task?.value
        try check(original.phase == .idle && original.investigation?.active != true && original.turns.isEmpty &&
                  original.localAnswers.isEmpty && original.question == "new draft",
                  "a late answer cannot commit or overwrite a draft after cancellation")
        print("PASS AI investigation adaptive branching, bounded calls, log approval, scope restrictions, refusal, invalid responses and cancellation")
    }

    private static func limits(_ target: AIPodScope) throws {
        var policy = AIInvestigationPolicy(grants: [], automatic: true, primaryOnly: false)
        try policy.call()
        try policy.consume(.podWarnings, allowed: true, scope: target)
        try policy.call()
        try policy.consume(.previousLog, allowed: true, scope: target)
        try check(policy.reads == 2 && policy.clusterReads == 6, "compound reads reserve both identity checks")
        try policy.call()
        for _ in 0..<6 { try policy.check() }
        try policy.refreshed()
        try policy.refreshed()
        do { try policy.call(); throw DesktopReadError("fourth call allowed") }
        catch AIInvestigationPolicy.Stop.budget {}
        do { try policy.check(); throw DesktopReadError("thirteenth read allowed") }
        catch AIInvestigationPolicy.Stop.budget {}
        do { try policy.refreshed(); throw DesktopReadError("third refresh allowed") }
        catch AIInvestigationPolicy.Stop.changed {}
        try check(policy.calls == 3 && policy.clusterReads == 12 && policy.refreshes == 2,
                  "a rejected operation cannot reset the run budget")
    }

    private static func scheduler(_ app: DesktopAIAssistant, _ target: AIPodScope,
                                  _ provider: AIProviderConfiguration) async throws {
        let scope = AIPodScope.chat(.general, connection: target.connection, namespace: target.workspaceNamespace)
        let a = Paused(), b = Paused()
        defer { a.release(); b.release() }
        func submit(_ model: any AIModelClient) -> AIConversationSession {
            app.create(scope)
            app.refresh()
            app.question = "Check scheduling"
            app.submit(provider, mode: .next, client: model)
            return app.current
        }
        let first = submit(a)
        _ = submit(b)
        try await MaintenanceSmoke.wait { a.waiting && b.waiting }
        let queued = submit(General())
        app.select(first)
        try await MaintenanceSmoke.wait { queued.progressText.contains("排队") }
        a.release()
        try await MaintenanceSmoke.wait { queued.phase == .idle }
        try check(app.current === first && queued.timeline.attempts.last?.wasCalled == true && queued.turns.count == 1 && b.waiting,
                  "freeing a lease wakes background requests without changing focus")
        b.release()
    }

    private static func checkpoint(_ state: AIConversationSession, after previous: UUID? = nil) async throws -> AIInvestigation {
        try await MaintenanceSmoke.wait {
            guard let run = state.investigation, run.active else { return true }
            return run.approvalID != previous && (run.requested != nil || run.approval != nil)
        }
        guard let run = state.investigation, run.active else {
            throw DesktopReadError("Unexpected end before approval: " + (state.issue ?? state.investigation?.stage ?? ""))
        }
        return run
    }

    private static func completed(_ state: AIConversationSession, file: StaticString = #fileID, line: UInt = #line) async throws {
        try await MaintenanceSmoke.wait(file: file, line: line) { state.investigation?.active != true && state.phase == .idle }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DesktopReadError("Investigation regression: " + message) }
    }
}
