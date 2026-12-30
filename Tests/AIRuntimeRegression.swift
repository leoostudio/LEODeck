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
        enum Mode { case diagnose, direct, missingEvents, unknownAction, wrongCitation }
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
            case .missingEvents:
                if input.ids.contains("E1") { return Self.final("E1") }
                return Self.final("S1").replacingOccurrences(of: #""missingInformation":null"#,
                    with: #""missingInformation":"Need Pod warnings""#)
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
                   goalMode: Bool = false, preauthorizeLog: Bool = false, events: Bool = true,
                   localOnly: Bool = false, duration: AIGrantDuration = .once,
                   related: Bool = false, guided: Bool = false) async throws -> AIConversationSession {
            app.close()
            let scope = try AIToolRegression.scope(in: directory, mode: scenario)
            guard app.open(scope).opened else { throw DesktopReadError("Missing fixture session") }
            let state = app.current
            await state.task?.value
            guard state.snapshot != nil else { throw DesktopReadError("No initial investigation snapshot") }
            app.question = question
            let grant = preauthorizeLog ? state.snapshot.flatMap { AIGoalLogTarget($0, question: question) } : nil
            app.startInvestigation(provider, events: events, automatic: automatic, goalMode: goalMode,
                                   goalLogGrant: grant, readDuration: duration, sendDuration: duration,
                                   localOnly: localOnly, related: related, guidedRepair: guided, client: model)
            guard state.investigation != nil else { throw DesktopReadError("Run did not start: " + (app.issue ?? "")) }
            return state
        }

        let target = try AIToolRegression.scope(in: directory)
        try recoveryTiming(target.pod)
        try await scheduler(app, target, provider)
        try limits(target)
        try await pageAndPermissions(app, directory, provider)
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
            try await completed(goal)
            let requests = await model.inputs
            let payload = await model.requests.flatMap { $0 }.map(\.content).joined(separator: "\n")
            try check(goal.investigation?.phase == .completed && goal.investigation?.reads == 2 &&
                      goal.investigation?.calls == 1 && requests.count == 1 && requests[0].finalOnly &&
                      !requests[0].ids.contains("L1") && goal.turns.first?.log == nil &&
                      goal.localAnswers.count == 1 && !payload.contains("DATABASE_HOST") &&
                      !payload.contains("Readiness handler deadline exceeded") &&
                      !payload.contains("previousLog:") && !payload.contains("currentLog:"),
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

        let previousGoal = try await start(Model(.direct), "running-restarted", question: "上次重启前为什么退出？",
                                           goalMode: true, preauthorizeLog: true)
        try await completed(previousGoal)
        try check(previousGoal.investigation?.phase == .completed &&
                  previousGoal.localAnswers.last?.summary.contains("2025-10-09T09:00:00Z") == true &&
                  previousGoal.investigation?.reads == 2, "explicit pre-restart questions use the earlier exit, not today's window")

        let imageGoal = try await start(Model(.direct), "image-pull", goalMode: true)
        try await completeGoal(imageGoal)
        try check(imageGoal.investigation?.reads == 1 && imageGoal.investigation?.phase == .completed,
                  "a pre-start failure checks events and skips application logs")

        for mode in [Model.Mode.diagnose, .missingEvents] {
            let model = Model(mode)
            let goal = try await start(model, "warning", question: "为什么启动失败？不要读取日志", goalMode: true)
            try await completed(goal)
            let inputs = await model.inputs
            try check(inputs.count == 2 && inputs[0].actions.map(\.kind) == [.podWarnings] &&
                      inputs[1].finalOnly && inputs[1].ids == ["S1", "E1"] &&
                      goal.investigation?.reads == 1 && goal.turns.count == 1 &&
                      goal.turns.first?.diagnosis.evidenceIDs == ["E1"] && !goal.excluded.contains(.log),
                      "a read proposal or an explicit final gap can obtain one missing warning, never an excluded log")
        }

        let privateModel = Model(.direct)
        let local = try await start(privateModel, "warning", goalMode: true, preauthorizeLog: true, localOnly: true)
        try await completed(local)
        let localRequests = await privateModel.requests
        try check(localRequests.isEmpty && local.turns.isEmpty && local.localAnswers.count == 1 &&
                  local.investigation?.reads == 2 && local.timeline.attempts.last?.outcome == .local &&
                  local.investigation?.calls == 0, "local-only goals never invoke a model")
        guard let localID = local.investigation?.id else { throw DesktopReadError("Missing local goal") }
        app.startGoalVerification(localID)
        try await MaintenanceSmoke.wait { local.investigation?.recovery?.observation.last != nil || local.verificationTask == nil }
        try check(local.investigation?.recovery?.observation.last?.healthy == false &&
                  local.investigation?.recovery?.busy == true, "a failing Pod cannot verify recovery")
        app.stopGoalVerification(localID)
        app.confirmGoalRecovery(localID, recovered: true)
        let verificationCalls = await privateModel.requests.count
        try check(verificationCalls == 0 && local.verificationTask == nil &&
                  local.investigation?.recovery?.businessConfirmed == false, "stop cancels sampling and invalidates recovery")

        for guided in [false, true] {
            let repair = try await start(Model(.direct), "repair", goalMode: true, preauthorizeLog: true,
                                         localOnly: true, guided: guided)
            try await completed(repair)
            guard let run = repair.investigation, let scope = repair.scope else { throw DesktopReadError("Missing goal") }
            let recorded = try String(contentsOfFile: scope.connection.executable + ".calls", encoding: .utf8)
            try check(run.phase == .completed && (run.repairSignal != nil) == guided && run.repairReceipt == nil &&
                      run.calls == 0 && run.id == repair.generation && run.recovery?.target == scope.pod &&
                      !recorded.contains("patch ") && !recorded.contains("deployments.apps"),
                      "only guided repair may offer a revision check, never execute it automatically")
            guard guided else { continue }
            let target = MaintenanceTarget(connection: scope.connection, resource:
                .init(kind: .deployments, name: "demo", namespace: "qa", uid: "deploy-id"))
            let digest = Data([1, 2, 3])
            repair.investigation?.repairReceipt = .init(id: UUID(), status: .unknown, target: target, expected: digest)
            app.registerGoalReceipt(repair, runID: run.id)
            try check(repair.investigation?.repairSignal == nil && repair.investigation?.recovery?.target == target.resource &&
                      repair.investigation?.recovery?.expected == digest && repair.verificationTask == nil,
                      "an unknown receipt only allows separately authorized verification against the exact template")
            guard var report = repair.investigation else { throw DesktopReadError("Missing repair handoff") }
            report.question = "private question"
            report.relationSummary = "private relation"
            report.record("private note")
            let text = report.goalHandoff
            try check(text.contains(AIGoalRepairReceipt.Status.unknown.title) &&
                      !["private", "demo", "deploy-id", "DATABASE_HOST"].contains(where: text.contains),
                      "handoff keeps an unknown receipt distinct and excludes identifiers, logs and raw text")
        }

        for (scenario, expected) in [
            ("goal-oom", AIGoalRepairKind.memory), ("goal-manifest", .image), ("goal-probe", .probe)
        ] {
            let state = try await start(Model(.direct), scenario, goalMode: true, preauthorizeLog: true,
                                        localOnly: true, guided: true)
            try await completed(state)
            guard let run = state.investigation, let scope = state.scope else { throw DesktopReadError("Missing guided run") }
            let operations = try String(contentsOfFile: scope.connection.executable + ".calls", encoding: .utf8)
            try check(run.phase == .completed && run.repairSignal?.kind == expected && run.repairGuidance != nil &&
                      run.calls == 0 && run.repairReceipt == nil && !operations.contains("patch ") &&
                      operations.contains("logs demo") == (expected == .probe),
                      "guided local plan for \(scenario) must match evidence and cannot write: \(run.stage)")
        }
        for scenario in ["goal-137", "goal-auth", "goal-network", "goal-readiness"] {
            let state = try await start(Model(.direct), scenario, goalMode: true, preauthorizeLog: true,
                                        localOnly: true, guided: true)
            try await completed(state)
            try check(state.investigation?.repairSignal == nil &&
                      (scenario == "goal-137" || state.investigation?.repairGuidance != nil),
                      "guidance cannot authorize a revision change for \(scenario)")
        }
        let skipped = try await start(Model(.direct), "goal-manifest", goalMode: true, events: false,
                                      localOnly: true, guided: true)
        let request = try await checkpoint(skipped)
        app.skipInvestigation(request.approvalID)
        try await completed(skipped)
        try check(skipped.investigation?.phase == .partial && skipped.investigation?.repairSignal == nil,
                  "a skipped pull event cannot unlock an image change")
        try await serviceGoals(app, directory, provider)

        let ownerModel = Model(.direct)
        let owner = try await start(ownerModel, "relation-owner", question: "为什么失败？核对所属副本，不要读取日志",
                                    goalMode: true, events: false, related: true, guided: true)
        try await completeGoal(owner)
        let sent = await ownerModel.inputs
        try check(sent.count == 1 && sent.first?.ids == ["S1"] && owner.snapshot?.relationOutcome == nil &&
                  owner.investigation?.reads == 1 && owner.investigation?.relationSummary != nil &&
                  owner.investigation?.recovery?.target.uid == "deploy-id" && owner.investigation?.repairSignal == nil,
                  "local owner evidence binds verification without sending or persisting a relation")

        let endpointQuestion = "为什么 Service 端点异常？不要读取日志"
        let declined = try await start(Model(.direct), "relation-services", question: endpointQuestion,
                                       goalMode: true, events: false, localOnly: true)
        let prompt = try await checkpoint(declined)
        try check(prompt.requested == .relatedSummary && prompt.reads == 0, "question alone never grants endpoint reads")
        app.skipInvestigation(prompt.approvalID)
        try await completed(declined)
        try check(declined.investigation?.reads == 0 && declined.investigation?.relationSummary == nil &&
                  declined.investigation?.phase == .partial, "a declined local relation is not retried")
        let endpoints = try await start(Model(.direct), "relation-services", question: endpointQuestion,
                                        goalMode: true, events: false, localOnly: true, related: true)
        try await completed(endpoints)
        try check(endpoints.investigation?.calls == 0 && endpoints.investigation?.reads == 1 &&
                  endpoints.investigation?.relationSummary?.contains("1/4") == true &&
                  endpoints.investigation?.phase == .partial, "limited endpoint coverage remains preliminary")

        let privateLog = Model(.direct)
        let branches = try await start(privateLog, "warning", question: "为什么反复退出？不要发送日志",
                                       goalMode: true, preauthorizeLog: true, events: false)
        let eventRequest = try await checkpoint(branches)
        try check(eventRequest.calls == 0 && eventRequest.reads == 1 && eventRequest.requested == .podWarnings &&
                  eventRequest.purpose?.contains("本机日志线索") == true,
                  "local evidence triggers only a missing warning grant before any model call")
        app.approveInvestigation(eventRequest.approvalID)
        let previewRequest = try await checkpoint(branches, after: eventRequest.approvalID)
        try check(previewRequest.approval?.input.evidence.map(\.id) == ["S1", "E1"],
                  "the read approval does not authorize sending the new field")
        app.approveInvestigation(previewRequest.approvalID)
        try await completed(branches)
        let outgoing = await privateLog.requests.flatMap { $0 }.map(\.content).joined()
        try check(branches.investigation?.phase == .completed && branches.localAnswers.count == 1 &&
                  !outgoing.contains("DATABASE_HOST") && !outgoing.contains("previousLog:"),
                  "no log sharing still permits local diagnosis and keeps local evidence private")

        for scenario in ["forbidden", "timeout"] {
            let goal = try await start(Model(.direct), scenario, goalMode: true, preauthorizeLog: true)
            try await completeGoal(goal)
            try check(goal.investigation?.phase == .partial && goal.investigation?.reads == 2 &&
                      goal.snapshot?.collectedEvents == false && goal.snapshot?.warningCount == nil &&
                      goal.turns.first?.diagnosis.missingInformation?.contains(
                        scenario == "forbidden" ? "无读取权限" : "连接超时") == true,
                      "unavailable event checks cannot be counted as zero warnings or a complete investigation")
        }

        let remembered = Model(.direct)
        let same = try await start(remembered, "image-pull", goalMode: true, duration: .session)
        try await completed(same)
        guard let binding = same.scope else { throw DesktopReadError("Lost goal binding") }
        for _ in 0..<2 {
            let row = try await DesktopResourceReader.row(binding.pod, in: binding.connection)
            same.snapshot = try AIPodSnapshot.pod(row: row, warnings: nil, capturedAt: Date().addingTimeInterval(-31))
            app.question = "为什么还没有启动？"
            app.startInvestigation(provider, events: false, automatic: false, goalMode: true, client: remembered)
            try await completed(same)
        }
        let rememberedInputs = await remembered.inputs
        try check(same.turns.count == 3 && rememberedInputs.count == 3 &&
                  rememberedInputs.allSatisfy { $0.ids == ["S1", "E0"] } && same.snapshot?.collectedEvents == true,
                  "three questions across expired snapshots reuse explicit status, event and send grants")

        app.question = "为什么还没有启动？"
        app.startInvestigation(provider, events: false, automatic: false, goalMode: true, reuseSend: false, client: remembered)
        let freshPermission = try await checkpoint(same)
        try check(freshPermission.approval != nil, "disabling permission reuse forces a new preview")
        app.revokeGrants(app.activeGrants(same))
        app.approveInvestigation(freshPermission.approvalID)
        let afterRevocation = await remembered.requests.count
        try check(same.phase == .idle && afterRevocation == 3 && app.activeGrants(same).isEmpty,
                  "revocation invalidates a waiting confirmation")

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
        try check(waiting.phase == .idle && revokedRequests.isEmpty && !waiting.excluded.contains(.log),
                  "revocation during review invalidates the outstanding approval without mutating the next turn")

        app.close()
        let workload = try AIToolRegression.scope(in: directory, mode: "empty", kind: .deployments)
        app.open(workload)
        await app.current.task?.value
        app.question = "Why did this Deployment fail?"
        app.startInvestigation(provider, events: true, automatic: true, client: Model())
        try check(app.current.investigation == nil, "legacy investigation stays Pod-only")
        let deploymentModel = Model(.direct)
        app.startInvestigation(provider, events: false, automatic: true, goalMode: true, related: true, client: deploymentModel)
        let summaryReview = try await checkpoint(app.current)
        try check(summaryReview.approval?.input.evidence.contains { $0.source == .related } == true &&
                  summaryReview.calls == 0, "Deployment relation reads do not grant permission to send")
        app.approveInvestigation(summaryReview.approvalID)
        try await completed(app.current)
        let deploymentInputs = await deploymentModel.inputs
        try check(deploymentInputs.count == 1 && deploymentInputs.first?.ids.contains("S2") == true &&
                  app.current.investigation?.recovery?.target == workload.pod, "approved status goes to the provider once")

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

    private static func pageAndPermissions(_ app: DesktopAIAssistant, _ directory: URL,
                                           _ provider: AIProviderConfiguration) async throws {
        try check(AITaskPlan.Intent.classify("这条告警是什么意思？") == .diagnose &&
                  AITaskPlan.Intent.classify("这些错误是什么意思？") == .diagnose &&
                  AITaskPlan.Intent.classify("什么是 CrashLoopBackOff？") == .knowledge,
                  "page references and concept definitions take distinct routes")
        let target = try AIToolRegression.scope(in: directory, mode: "warning")
        app.close()
        app.open(target)
        await app.current.task?.value
        let state = app.current
        let focus = AIPageFocus(target: target.pod, source: .warning(uid: "fixture-warning-uid", reason: "Unhealthy"))
        app.visibleFocus = { _ in focus }
        defer { app.visibleFocus = nil }
        app.question = "这条告警是什么意思？"
        let model = AIAssistantRegression.ModelFixture()
        app.submit(provider, mode: .next, client: model)
        guard let plan = state.taskPlan else { throw DesktopReadError("Expected focused warning approval") }
        try check(plan.offerEvents && plan.selection.exit == nil, "warning focus does not propose unrelated logs")
        app.visibleFocus = nil
        app.approveMaterials(plan.selection, duration: .session)
        await state.task?.value
        guard let draft = state.approval else { throw DesktopReadError("No focused warning preview") }
        let data = draft.messages.map(\.content).joined()
        try check(draft.pageFocus == focus && draft.input.evidence.map(\.id) == ["S1", "E1"] &&
                  data.contains("Liveness probe failed") && !data.contains("fixture-warning-uid"),
                  "queued context freezes the approved target and exposes a citation instead of a UID")
        app.cancelApproval()
        let id = UUID()
        try check(app.allowsRead(state, action: .podWarnings, goal: id) &&
                  !app.allowsSend(state, draft: draft, goal: id), "reading a warning does not grant delivery")
        app.rememberSend(state, draft: draft, duration: .goal, goal: id)
        try check(app.allowsSend(state, draft: draft, goal: id) &&
                  !app.allowsSend(state, draft: draft, goal: UUID()), "a goal grant is bound to the exact run")
        let row = AIGrant(id: UUID(), resource: "digest", recipient: nil, field: .status,
                          goal: nil, expires: Date().addingTimeInterval(60))
        let isolated = "test.permissions." + UUID().uuidString
        guard let store = UserDefaults(suiteName: isolated) else { throw DesktopReadError("Missing preference fixture") }
        defer { store.removePersistentDomain(forName: isolated) }
        AIGrant.save([row], in: store)
        try check(AIGrant.persisted(store).count == 1 &&
                  AIGrant.persisted(store, now: Date().addingTimeInterval(61)).isEmpty,
                  "persisted permissions expire without sliding")
        let other = AIPodScope(connection: target.connection, workspaceNamespace: target.workspaceNamespace,
                              pod: .init(kind: .pods, name: "demo", namespace: "qa", uid: "different"))
        try check(AIGrant.resource(other) != AIGrant.resource(target), "recreated Pods never share authorization")

        var verified = target.connection
        verified.preferenceScope = .init(kubeconfig: "fixture", context: "fixture", cluster: "demo", user: "test",
                                          definitionSources: nil, preferenceTarget: "fixture-server")
        let stable = AIPodScope(connection: verified, workspaceNamespace: target.workspaceNamespace, pod: target.pod)
        let probe = DesktopAIAssistant(isEnabled: true, defaults: store)
        defer { probe.close() }
        probe.providerForScope = { _ in provider }
        probe.create(stable)
        let persistent = probe.current
        persistent.snapshot = state.snapshot
        probe.question = "Why did the Pod fail?"
        guard let first = probe.preview(for: provider) else { throw DesktopReadError("Missing persistent grant preview") }
        probe.rememberRead(persistent, action: .podWarnings, duration: .sevenDays, goal: id)
        probe.rememberSend(persistent, draft: first, duration: .sevenDays, goal: id)
        probe.close()
        probe.create(stable)
        let reopened = probe.current
        reopened.snapshot = state.snapshot
        probe.question = "Check the same Pod again"
        guard let next = probe.preview(for: provider) else { throw DesktopReadError("Missing renewed grant preview") }
        try check(probe.allowsRead(reopened, action: .podWarnings, goal: UUID()) &&
                  probe.allowsSend(reopened, draft: next, goal: UUID()) &&
                  !probe.allowsSend(reopened, draft: first, goal: UUID()), "reuse permission, never an old session's preview")
        let replacement = AIProviderConfiguration.api(try .init(address: "https://other.invalid/v1",
            model: "other", credentialID: UUID()))
        probe.providerForScope = { _ in replacement }
        try check(!probe.allowsSend(reopened, draft: next, goal: UUID()) &&
                  probe.allowsRead(reopened, action: .podWarnings, goal: UUID()), "provider changes isolate delivery grants")
        let saved = String(decoding: store.data(forKey: AIGrant.storageKey) ?? Data(), as: UTF8.self)
        try check(!saved.contains("fixture-server") && !saved.contains("Liveness probe") &&
                  !saved.contains("pod-id") && !saved.contains("runtime.example"), "remembered scopes store no raw evidence")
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

    private static func serviceGoals(_ app: DesktopAIAssistant, _ directory: URL,
                                     _ provider: AIProviderConfiguration) async throws {
        app.close()
        let scope = try AIToolRegression.scope(in: directory, mode: "service-empty", kind: .services)
        app.open(scope)
        let state = app.current
        await state.task?.value
        app.rememberRead(state, action: .relatedSummary, duration: .session, goal: UUID())
        try check(app.allowsRead(state, action: .relatedSummary, goal: UUID()), "fixture did not seed a shallow grant")
        app.question = "Why is this Service failing?"
        let model = Model(.direct)
        app.startInvestigation(provider, events: false, automatic: true, goalMode: true, guidedRepair: true, client: model)
        let permission = try await checkpoint(state)
        try check(permission.requested == .relatedSummary && permission.reads == 0, "shallow grant cannot read backend Pods")
        app.approveInvestigation(permission.approvalID)
        try await MaintenanceSmoke.wait { state.investigation?.active == false || state.investigation?.approval != nil }
        if let run = state.investigation, run.approval != nil { app.approveInvestigation(run.approvalID) }
        try await completed(state)
        let requests = await model.inputs
        guard let result = state.investigation else { throw DesktopReadError("Missing Service result") }
        try check(requests.count == 1 && requests.first?.ids == ["S1"] && state.snapshot?.goalService == nil &&
                  result.repairSignal == nil && result.repairGuidance != nil && result.recovery?.target == scope.pod,
                  "endpoint diagnosis and guidance stay local and never propose a traffic change")
        app.startGoalVerification(result.id)
        try await MaintenanceSmoke.wait { state.investigation?.recovery?.service != nil || state.verificationTask == nil }
        try check(state.investigation?.recovery?.service?.healthy == false &&
                  state.investigation?.recovery?.stable == false, "empty endpoints are not recovered")
        app.stopGoalVerification(result.id)
        let ready = try AIToolRegression.scope(in: directory, mode: "service-ready", kind: .services)
        let changed = try AIToolRegression.scope(in: directory, mode: "service-port-change", kind: .services)
        let first = try await AIGoalService.recheck(ready)
        let next = try await AIGoalService.recheck(changed)
        var recovery = AIGoalRecovery(target: ready.pod)
        let start = ContinuousClock.now
        for time in stride(from: 0, through: 300, by: 30) {
            let sample = try recovery.serviceSample(first)
            recovery.sample(sample, at: start.advanced(by: .seconds(time)), elapsed: .seconds(time))
        }
        try check(recovery.stable && !recovery.businessConfirmed, "endpoint coverage requires separate business confirmation")
        do {
            _ = try recovery.serviceSample(next)
            throw DesktopReadError("Service routing changed after observation")
        } catch ResourceMutationFailure.conflict {}
        print("PASS guided OOM, image, probes and Service runtime, isolated grants, no automatic writes and recovery checks")
    }

    private static func recoveryTiming(_ pod: DesktopResourceReference) throws {
        let start = ContinuousClock.now
        var observation = AIGoalRecovery(target: pod, container: "web", token: UUID())
        func sample(_ count: Int) -> CrashSample {
            .init(generation: 1, revision: 1, desired: 1,
                  members: [.init(pod: pod, restarts: ["web": count], ready: true)], rolloutReady: true)
        }
        func tick(_ seconds: Int, restarts: Int = 0) {
            observation.sample(sample(restarts), at: start.advanced(by: .seconds(seconds)), elapsed: .seconds(seconds))
        }
        for second in stride(from: 0, through: 270, by: 30) { tick(second) }
        tick(299)
        try check(!observation.stable && observation.busy, "299 seconds is insufficient")
        tick(300)
        try check(observation.stable && !observation.businessConfirmed && !observation.busy &&
                  observation.recheck(sample(0)), "stable infrastructure awaits business verification")
        try check(!observation.recheck(sample(1)) && !observation.stable, "a restart invalidates an old confirmation")
        observation.token = UUID()
        tick(315)
        tick(345)
        tick(381)
        try check(observation.seconds == 0 && observation.reset != nil, "sampling gaps restart the observation window")
        tick(396)
        tick(411, restarts: 1)
        try check(observation.seconds == 0 && observation.busy, "restarts reset the observation window")
        tick(900)
        try check(!observation.stable && !observation.busy, "verification times out without claiming recovery")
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
