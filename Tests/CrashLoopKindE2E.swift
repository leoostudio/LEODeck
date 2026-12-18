import Foundation

/// Runs only in the temporary cluster provisioned for the dedicated CrashLoopBackOff scenario.
/// All diagnosis, repair and verification reads use the restricted workspace connection.
@MainActor
enum CrashLoopKindE2E {
    private static let namespace = "e2e-qa"
    private static let workload = "crashloop-api"
    private static let image = "docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"

    static func run(_ workspace: DesktopWorkspace, model: WorkbenchModel, connection: DesktopConnection,
                    admin: KindE2E.Kubectl, reader: KindE2E.Kubectl, directory: URL, image override: String?) async throws {
        guard workspace.setNamespace(.named(namespace)), connection.context.name == reader.context,
              admin.context == reader.context, admin.config != reader.config else {
            throw DesktopReadError("The temporary restricted workspace is not isolated.")
        }
        workspace.setKind(.pods)
        let assistant = workspace.aiAssistant
        assistant.setEnabled(true)
        defer {
            assistant.close()
            assistant.setEnabled(workspace.betaFeatures.contains(.aiAssistant))
            workspace.endCrashLoop()
        }
        let scope = ["-n", namespace]
        let account = "--serviceaccount=\(namespace):deck-reader"
        let patchAccess = ["patch", "deployments.apps/\(workload)"]
        phase("Creating the healthy revision and synthetic HTTP service")
        let fixture = directory.appendingPathComponent("crashloop.yaml")
        try manifest(image: override ?? image).write(to: fixture, atomically: true, encoding: .utf8)
        try await admin.call(scope + ["create", "-f", fixture.path])
        try await admin.call(scope + ["rollout", "status", "deployment/" + workload, "--timeout=120s"], timeout: 130)
        try await reader.awaitAccess(true, namespace: namespace, request: ["list", "events"])
        try await reader.awaitAccess(false, namespace: namespace, request: patchAccess)
        try await reader.awaitAccess(false, namespace: namespace, request: ["get", "secrets/crashloop-config"])

        // A new label keeps the repaired template distinct from revision 1. The test must see a new Pod.
        phase("Removing REDIS_URL and rolling out revision 2")
        let patch = #"[{"op":"remove","path":"/spec/template/spec/containers/0/env"},{"op":"add","path":"/spec/template/metadata/labels/release","value":"v2"}]"#
        try await admin.call(scope + ["patch", "deployment/" + workload, "--type=json", "-p", patch])
        let session = try await diagnose(workspace, connection: connection)
        guard let target = session.target else { throw DesktopReadError("No owner for the failing Pod.") }
        let denied = ResourceMutationRequest(fromCrashLoop: true, action: .editYAML, target: target,
                                             workspaceNamespace: .named(namespace))
        do {
            _ = try await ResourceMutations.prepare(denied)
            throw DesktopReadError("Read-only fixture unexpectedly obtained a repair preview.")
        } catch let error as DesktopReadError where error.localizedDescription.contains("patch") {}
        phase("Granting patch access only to the test Deployment")
        try await admin.call(scope + ["create", "role", "crashloop-repair", "--verb=patch",
                                      "--resource=deployments.apps", "--resource-name=" + workload])
        try await admin.call(scope + ["create", "rolebinding", "crashloop-repair", "--role=crashloop-repair", account])
        try await reader.awaitAccess(true, namespace: namespace, request: patchAccess)
        try await reader.awaitAccess(false, namespace: namespace, request: ["patch", "deployments.apps/unrelated"])
        try await repair(session, workspace: workspace, model: model)
        // Freeze the clock inside the freshness window. A write alone must invalidate the old advice.
        guard let turn = assistant.turns.last,
              let previous = session.crossCheck(turn, assistant: assistant, now: turn.input.capturedAt),
              !previous.items.isEmpty, previous.items.allSatisfy({ $0.verdict == .stale }) else {
            throw DesktopReadError("The pre-repair diagnosis was still current after submission.")
        }
        assistant.close()
        phase("Reviewed patch applied and read back, starting the production five-minute observation")
        try await verify(session, admin: admin)
        phase("PASS kind E2E: CrashLoopBackOff, scoped RBAC, evidence, offline AI cross-check, repair, stable rollout, endpoint, HTTP and timeline")
    }

    private static func diagnose(_ workspace: DesktopWorkspace, connection: DesktopConnection) async throws -> CrashLoopCase {
        let deadline = ContinuousClock.now + .seconds(150)
        repeat {
            let rows = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named(namespace),
                                                            selector: "app=" + workload)
            // Allow time for both the AI identity check and the repair preflight before the next exit.
            if let row = rows.first(where: { row in
                guard let exit = CrashExit(row) else { return false }
                return exit.kind == .crash && exit.status == "CrashLoopBackOff" && exit.restarts >= 3 && exit.code == 1
            }) {
                workspace.startCrashLoop(row, in: connection)
                guard let session = workspace.crashLoop else { throw DesktopReadError("No investigation for the failing Pod.") }
                try await idle(session)
                if let comparison = session.comparison, comparison.onCurrent, comparison.currentReady == 0,
                   comparison.previousReady == 1, comparison.previousRevision == 1, comparison.revision == 2 {
                    guard let created = comparison.replicaSetCreatedAt,
                          session.timeline.entries.contains(where: { $0.kind == .replicaSetCreated && $0.at == created }),
                          session.timeline.entries.contains(where: { $0.kind == .revision && $0.at == comparison.capturedAt })
                    else { throw DesktopReadError("ReplicaSet creation and local comparison times were not preserved.") }
                    guard session.supportedReferences.isEmpty, session.confirmedHypothesis == nil else {
                        throw DesktopReadError("Revision difference alone authorized restoration or confirmed a cause.")
                    }
                    session.collectLog(strict: false)
                    try await idle(session)
                    if let log = session.log, log.exit == session.exit.previous {
                        guard log.evidence.text.contains("Missing required environment variable REDIS_URL"),
                              session.supportedReferences.map(\.variable) == ["REDIS_URL"],
                              !session.evidence.facts.isEmpty, !session.evidence.missing.isEmpty,
                              session.evidence.hypotheses.contains(where: { $0.id == "missing-reference:REDIS_URL" }),
                              session.confirmedHypothesis == nil else {
                            throw DesktopReadError("Missing or unconfirmed evidence was not separated from the reference hypothesis.")
                        }
                        phase("Bound the previous exit to revision 2 and correlated one missing reference")
                        if try await checkAssistant(session, workspace: workspace, comparison: comparison, log: log) {
                            return session
                        }
                    }
                }
                phase("Retrying a fresh exit snapshot: " + (session.issue ?? session.contextNotice ?? "rollout in progress"))
                workspace.aiAssistant.close()
                workspace.endCrashLoop()
            }
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        throw DesktopReadError("No consistent CrashLoopBackOff exit, previous log, revisions and AI snapshot within 150 seconds.")
    }

    /// Only the model response is synthetic. The assistant must collect, preview and revalidate the real Pod.
    private actor OfflineModel: AIModelClient {
        private(set) var requests: [[AIModelMessage]] = []

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            requests.append(messages)
            return """
            {
              "summary": "Check the previous exit and the rollout.", "evidenceIDs": ["S1","L1","R1"],
              "observations": [
                {"text":"Exit code 1","evidenceIDs":["S1"]},
                {"text":"Missing required environment variable REDIS_URL","evidenceIDs":["L1"]}
              ],
              "hypotheses": [
                {"text":"Exit code 137","evidenceIDs":["S1"]},
                {"text":"REDIS_URL reference removed","evidenceIDs":["R1"]}
              ],
              "nextSteps": [], "checks": [], "recoveryChecks": [], "missingInformation": null
            }
            """
        }
    }

    private static func checkAssistant(_ session: CrashLoopCase, workspace: DesktopWorkspace,
                                       comparison: CrashComparison, log: AILogEvidence) async throws -> Bool {
        let assistant = workspace.aiAssistant
        func awaitIdle() async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while assistant.phase != .idle {
                guard ContinuousClock.now < deadline else { throw DesktopReadError("AI diagnosis timed out.") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        assistant.open(session.scope, log: log, comparison: comparison)
        try await awaitIdle()
        guard let snapshot = assistant.snapshot else { throw DesktopReadError("No AI snapshot for the failing Pod.") }
        guard snapshot.failure == session.exit else { return false }

        let configuration = AIProviderConfiguration.api(try AIModelConfiguration(
            address: "https://model.example.invalid/v1/chat/completions", model: "fixture"))
        assistant.excluded = [.event, .log]
        guard let withoutLog = assistant.preview(for: configuration), withoutLog.input.logCapturedAt == nil,
              withoutLog.messages.allSatisfy({ !$0.content.contains("REDIS_URL") }) else {
            throw DesktopReadError("An excluded log or a derived detail leaked into the AI preview.")
        }
        assistant.excluded = [.event]
        guard let preview = assistant.preview(for: configuration), preview.canSend, !preview.requiresConfirmation,
              preview.input.logCapturedAt == log.capturedAt,
              preview.input.evidence.contains(where: { $0.id == "L1" && $0.text.contains("REDIS_URL") }),
              preview.input.evidence.contains(where: { $0.id == "R1" && !$0.text.contains("REDIS_URL") }),
              preview.messages.allSatisfy({ !$0.content.contains("synthetic-value") && !$0.content.contains("crashloop-config") }),
              assistant.turns.isEmpty else { throw DesktopReadError("Unsafe or incomplete AI evidence preview.") }

        let client = OfflineModel()
        assistant.send(configuration: configuration, client: client)
        try await awaitIdle()
        let requests = await client.requests
        if assistant.needsReview && requests.isEmpty { return false }  // Kubernetes advanced to a different snapshot.
        guard requests.count == 1, requests[0].elementsEqual(preview.messages, by: { $0.role == $1.role && $0.content == $1.content }),
              let turn = assistant.turns.last, !turn.historical, turn.log?.exit == session.exit.previous,
              let check = session.crossCheck(turn, assistant: assistant) else {
            throw DesktopReadError("The offline AI turn did not match the reviewed evidence and exit.")
        }
        let later = turn.input.capturedAt.addingTimeInterval(40)
        guard check.items.contains(where: { $0.kind == .summary && $0.verdict == .insufficient }),
              check.items.contains(where: { $0.kind == .observation && $0.evidenceIDs == ["S1"] && $0.verdict == .supported }),
              check.items.contains(where: { $0.kind == .observation && $0.evidenceIDs == ["L1"] && $0.verdict == .supported }),
              check.items.contains(where: { $0.kind == .hypothesis && $0.evidenceIDs == ["S1"] && $0.verdict == .conflict }),
              check.items.contains(where: { $0.kind == .hypothesis && $0.evidenceIDs == ["R1"] && $0.verdict == .insufficient }),
              let expired = session.crossCheck(turn, assistant: assistant, now: later),
              expired.items.count == check.items.count, expired.items.allSatisfy({ $0.verdict == .stale }),
              assistant.report()?.contains(check.report) == true,
              session.timeline.entries.filter({ $0.kind == .crossCheck }).count == 1,
              session.confirmedHypothesis == nil, session.confirmedCause == .unknown, session.operation == nil,
              workspace.dialogs.resourceMutation == nil else {
            throw DesktopReadError("Unexpected AI cross-check, timeline or operator state: " + check.report)
        }
        phase("Offline AI matched the preview, supported S1/L1, rejected exit 137, withheld R1 inference and expired stale claims")
        return true
    }

    private static func repair(_ session: CrashLoopCase, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        guard let reference = session.supportedReferences.first else { throw DesktopReadError("No supported repair.") }
        session.step = .plan
        session.present(workspace, workbench: model, reference: reference)
        try await idle(session)
        guard let request = workspace.dialogs.resourceMutation, request.fromCrashLoop else {
            throw DesktopReadError(session.issue ?? "No linked YAML request.")
        }
        defer { workspace.dialogs.resourceMutation = nil }
        func validate() throws {
            guard workspace.canSubmitCrashLoop(request.id), workspace.isCurrent(request),
                  workspace.matches(request.target.connection, workbench: model), !model.isReadOnly(request.target.connection)
            else { throw ResourceMutationFailure.changedScope }
        }
        try validate()
        let preview = try await ResourceMutations.prepare(request)
        guard let draft = try await session.draft(preview), draft.contains("REDIS_URL"), draft.contains("secretKeyRef"),
              !draft.contains("synthetic-value") else { throw DesktopReadError("Expected a reference-only repair draft.") }
        let review = try await ResourceMutations.review(draft, preview: preview)
        phase("Validating the native YAML repair against the API server")
        let validated = try await ResourceMutations.validateOnServer(review, request: request, preview: preview, validate: validate)
        try await session.revalidate(request.id)
        _ = try await ResourceMutations.execute(request, preview: preview, review: validated, validate: validate)
        session.submitted(id: request.id, action: request.title, manifest: validated.editedJSON, uncertain: false)
        guard session.step == .submitted, !session.unverified, session.recoveredAt == nil, !session.matches(request.id)
        else { throw DesktopReadError("Submission was not verified or was mistaken for recovery.") }
    }

    private static func verify(_ session: CrashLoopCase, admin: KindE2E.Kubectl) async throws {
        let start = ContinuousClock.now
        session.verify()
        var nextUpdate = start
        while session.busy {
            if ContinuousClock.now >= nextUpdate {
                phase("Stable for \(session.observation.seconds)/300 seconds")
                nextUpdate = .now + .seconds(30)
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard session.step == .recovered, session.business == .unknown, session.observation.seconds >= 300,
              ContinuousClock.now - start >= .seconds(300), let last = session.observation.last, last.healthy,
              last.revision == 3, last.members.count == 1, let repaired = last.members.first,
              repaired.pod.uid != session.exit.pod.uid, repaired.restarts["web"] == 0 else {
            throw DesktopReadError(session.issue ?? "Did not verify a new stable replica on the repaired revision.")
        }
        session.inspectEndpoints()
        try await idle(session)
        guard session.endpoints.contains(where: { $0.contains(workload) && $0.contains("1/1") }),
              session.business == .unknown else { throw DesktopReadError(session.issue ?? "Endpoint did not cover the new Pod.") }
        // Exercise only the disposable Service. The response identifies the Pod that actually served the request.
        let proxy = "/api/v1/namespaces/\(namespace)/services/http:\(workload):http/proxy/"
        let response = try await admin.call(["get", "--raw", proxy])
        guard response == "ready-" + repaired.pod.name,
              let cause = session.evidence.hypotheses.first(where: { $0.id == "missing-reference:REDIS_URL" })
        else { throw DesktopReadError("The synthetic HTTP request did not reach the repaired Pod.") }
        session.confirmCause(cause)
        session.recordBusiness(.passed)
        try await idle(session)
        guard session.confirmedHypothesis?.id == cause.id, session.business == .passed, session.step == .report,
              session.report.contains(session.timeline.roundReport)
        else { throw DesktopReadError(session.issue ?? "The final review was incomplete or exposed raw evidence.") }
        try checkTimeline(session)
    }

    private static func checkTimeline(_ session: CrashLoopCase) throws {
        let entries = session.timeline.entries
        let text = session.report + "\n" + entries.map { $0.title + " " + $0.source }.joined(separator: "\n")
        guard let exited = DesktopCronJobTiming.timestamp(session.exit.finished),
              entries.contains(where: { $0.kind == .exit && $0.at == exited }),
              Set(entries.map(\.id)).count == entries.count,
              zip(entries, entries.dropFirst()).allSatisfy({ pair in pair.0.at <= pair.1.at }),
              ["synthetic-value", "crashloop-config", "REDIS_URL", "Missing required environment variable",
               "Exit code 137", "Check the previous exit and the rollout."]
                .allSatisfy({ !text.contains($0) }) else {
            throw DesktopReadError("Timeline lost exit time, order, unique identity or evidence privacy.")
        }
        let milestones: [CrashLoopTimeline.Kind] = [.detected, .revision, .log, .crossCheck, .submitted,
                                                   .verifying, .ready, .stable, .endpoints, .confirmed, .businessPassed]
        var remaining = entries[...]
        for milestone in milestones {
            guard let index = remaining.firstIndex(where: { $0.kind == milestone }) else {
                throw DesktopReadError("Timeline milestone missing or out of order: \(milestone).")
            }
            remaining = remaining[remaining.index(after: index)...]
        }
        phase("Verified chronological milestones from Kubernetes exit to HTTP recovery without raw evidence")
    }

    private static func idle(_ session: CrashLoopCase) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while session.busy {
            guard ContinuousClock.now < deadline else { throw DesktopReadError("Investigation phase timed out.") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func phase(_ message: String) {
        FileHandle.standardError.write(Data("[CrashLoop Kind] \(message)\n".utf8))
    }

    private static func manifest(image: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let quotedImage = String(decoding: try encoder.encode(image), as: UTF8.self)
        return """
        apiVersion: rbac.authorization.k8s.io/v1
        kind: Role
        metadata: {name: crashloop-observe}
        rules:
          - apiGroups: [""]
            resources: [events, services]
            verbs: [get, list]
          - apiGroups: [discovery.k8s.io]
            resources: [endpointslices]
            verbs: [get, list]
        ---
        apiVersion: rbac.authorization.k8s.io/v1
        kind: RoleBinding
        metadata: {name: crashloop-observe}
        roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: crashloop-observe}
        subjects:
          - {kind: ServiceAccount, name: deck-reader, namespace: \(namespace)}
        ---
        apiVersion: v1
        kind: Secret
        metadata: {name: crashloop-config}
        stringData: {url: synthetic-value}
        ---
        apiVersion: v1
        kind: Service
        metadata: {name: \(workload)}
        spec:
          selector: {app: \(workload)}
          ports:
            - {name: http, port: 80, targetPort: 8080}
        ---
        apiVersion: apps/v1
        kind: Deployment
        metadata: {name: \(workload)}
        spec:
          replicas: 1
          selector:
            matchLabels: {app: \(workload)}
          template:
            metadata:
              labels: {app: \(workload)}
            spec:
              automountServiceAccountToken: false
              terminationGracePeriodSeconds: 1
              containers:
                - name: web
                  image: \(quotedImage)
                  imagePullPolicy: IfNotPresent
                  env:
                    - name: REDIS_URL
                      valueFrom:
                        secretKeyRef: {name: crashloop-config, key: url}
                  command:
                    - sh
                    - -ec
                    - |
                      if [ -z "$REDIS_URL" ]; then
                        echo "Missing required environment variable REDIS_URL"
                        exit 1
                      fi
                      echo "ready-$(hostname)" >/tmp/index.html
                      exec httpd -f -p 8080 -h /tmp
                  readinessProbe:
                    httpGet: {port: 8080, path: /}
                    periodSeconds: 1
        """
    }
}
