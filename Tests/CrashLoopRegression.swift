import Foundation

@MainActor
enum CrashLoopRegression {
    static func run() async throws {
        typealias Object = [String: Any]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("kubectl")
        let script = #"""
        #!/bin/sh
        cd "${0%/*}" || exit 2
        case "$*" in
          *"get pod/api -o jsonpath="*) printf 'pod-id' ;;
          *"get pods/api "*) cat pod ;;
          *"get pods -o json --selector app=demo"*) cat pods ;;
          *"get replicasets.apps/web-2 "*) cat rs ;;
          *"get replicasets"*"--selector app=demo"*) cat replicas ;;
          *"get deployments/web "*) cat deployment ;;
          *"get services "*) cat services ;;
          *"get endpointslices.discovery.k8s.io "*) cat slices ;;
          *"get pods/new "*) cat replacement ;;
          *"auth can-i patch "*) echo yes ;;
          *"get deployments.apps/web -o jsonpath"*)
            printf 'apps/v1\nDeployment\nweb\nqa\nweb\n'
            if test -f changed; then echo 18; else echo 17; fi ;;
          *"get deployments.apps/web -o json"*) cat deployment ;;
          *"patch deployments.v1.apps/web "*"--dry-run=server"*) cat > dry-run; cat proposed ;;
          *"patch deployments.v1.apps/web "*)
            echo patch >> submissions; cat > commit; cp accepted deployment
            if test -f disconnect; then echo 'unexpected EOF' >&2; exit 1; fi ;;
          *"patch deployments/web "*) cat > rollback; echo "error: connection reset" >&2; exit 1 ;;
          *"get events "*) echo '{"items":[]}' ;;
          *"logs api -c web --previous=true --tail=100 --timestamps=true"*|*"logs pod/api "*"--previous=true"*)
            echo '2026-12-01T00:00:00Z missing REDIS_URL token=private-fixture'
            if test -f race; then cp race pod; fi ;;
          *) echo "Unexpected request $*" >&2; exit 1 ;;
        esac
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        func save(_ object: Object, _ file: String) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: dir.appendingPathComponent(file))
        }
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "fixture", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: binary.path, environment: [:])
        let podRef = DesktopResourceReference(kind: .pods, name: "api", namespace: "qa", uid: "pod-id")
        let scope = AIPodScope(connection: connection, workspaceNamespace: .named("qa"), pod: podRef)
        func owner(_ kind: String, _ name: String) -> Object {
            ["apiVersion": "apps/v1", "kind": kind, "controller": true, "uid": name, "name": name]
        }
        func metadata(_ name: String, _ revision: Int) -> Object {
            ["namespace": "qa", "name": name, "uid": name, "generation": revision, "resourceVersion": "17",
             "annotations": ["deployment.kubernetes.io/revision": String(revision)]]
        }
        func pod(_ uid: String, _ restarts: Int, ready: Bool = false, parent: String = "web-2") -> Object {
            let meta: Object = ["labels": ["app": "demo"], "namespace": "qa", "name": uid == "pod-id" ? "api" : uid, "uid": uid,
                                "ownerReferences": [owner("ReplicaSet", parent)], "resourceVersion": "20"]
            let exit: Object = ["exitCode": 1, "reason": "Error", "finishedAt": "2026-12-01T00:00:00Z"]
            let state: Object = ready ? ["running": [:]] : ["waiting": ["reason": "CrashLoopBackOff"]]
            let entry: Object = ["name": "web", "state": state, "ready": ready, "restartCount": restarts, "lastState": ["terminated": exit]]
            let status: Object = ["phase": "Running", "containerStatuses": [entry],
                                  "conditions": [["type": "Ready", "status": ready ? "True" : "False"]]]
            return ["metadata": meta, "spec": ["containers": [["name": "web", "image": "demo"]]], "status": status]
        }
        let ref: Object = ["name": "REDIS_URL", "valueFrom": ["secretKeyRef": ["name": "redis", "key": "url"]]]
        func template(_ env: [Object], imports: Bool = false) -> Object {
            var container: Object = ["image": "demo", "name": "web", "env": env]
            if imports { container["envFrom"] = [["secretRef": ["name": "redis"]]] }
            return ["metadata": ["labels": ["app": "demo"]], "spec": ["containers": [container]]]
        }
        let previous = template([ref, ["name": "OLD", "value": "never-copy"]])
        let current = template([["name": "PORT", "value": "8080"]])
        func replica(_ revision: Int) -> Object {
            var meta = metadata("web-\(revision)", revision)
            meta["ownerReferences"] = [owner("Deployment", "web")]
            return ["metadata": meta, "spec": ["template": revision == 2 ? current : previous]]
        }
        let spec: Object = ["replicas": 1, "selector": ["matchLabels": ["app": "demo"]], "template": current]
        let status: Object = ["replicas": 1, "readyReplicas": 1, "availableReplicas": 1, "updatedReplicas": 1, "observedGeneration": 2]
        let deployment: Object = ["apiVersion": "apps/v1", "kind": "Deployment", "metadata": metadata("web", 2), "spec": spec, "status": status]
        try save(deployment, "deployment")
        try save(replica(2), "rs")
        try save(["items": [replica(2), replica(1)]], "replicas")
        let broken = pod("pod-id", 4)
        try verifyFaults(broken, scope: scope)
        try save(broken, "pod")
        try save(["items": [broken, pod("other", 0, ready: true, parent: "unrelated")]], "pods")
        let row = try await DesktopResourceReader.row(podRef, in: connection)
        guard let exit = CrashExit(row) else { throw DesktopReadError("Crash exit not found") }
        MaintenanceSmoke.check(exit.code == 1 && exit.restarts == 4 && CrashExit(row, container: "proxy") == nil,
                               "crash targets the failing container and exit")
        let session = CrashLoopCase(scope: scope, exit: exit)
        defer { session.cancel() }
        session.refresh()
        try await MaintenanceSmoke.wait { !session.busy }
        guard let comparison = session.comparison, let removed = comparison.removed.first else {
            throw DesktopReadError(session.contextNotice ?? session.issue ?? "Missing reference")
        }
        MaintenanceSmoke.check(comparison.onCurrent && comparison.currentCount == 1 && comparison.currentReady == 0 &&
                               comparison.previousRevision == 1 && comparison.removed.count == 1 && removed.variable == "REDIS_URL",
                               "compare only Pods controlled by the correct ReplicaSet")
        MaintenanceSmoke.check(session.supportedReferences.isEmpty &&
                               !PodFindings.missing("REDIS_URL", in: "missing REDIS_URL_BACKUP") &&
                               !PodFindings.missing("REDIS_URL", in: "REDIS_URL initialized\nmissing PORT"),
                               "a removed reference or an unrelated error is insufficient to suggest a repair")
        let original = try JSONSerialization.data(withJSONObject: deployment)
        let draft = try comparison.current.restoring(removed, in: original, container: "web")
        let restored = try CrashTemplate(CrashTemplate.template(draft), container: "web")
        let duplicates = try CrashTemplate(template([ref, ref]), container: "web")
        let imports = try CrashTemplate(template([], imports: true), container: "web")
        let imported = try JSONSerialization.data(withJSONObject: ["spec": ["template": template([], imports: true)]])
        MaintenanceSmoke.check(restored.references["REDIS_URL"] == removed && restored.variables == ["REDIS_URL", "PORT"] &&
                               !String(decoding: draft, as: UTF8.self).contains("never-copy") && duplicates.references.isEmpty &&
                               (try? imports.restoring(removed, in: imported, container: "web")) == nil &&
                               (try? comparison.current.restoring(removed, in: draft, container: "web")) == nil,
                               "a draft restores one reference, never literals, imports or changed templates")
        let mutation = ResourceMutationRequest(fromCrashLoop: true, action: .editYAML, target: comparison.target,
                                               workspaceNamespace: scope.workspaceNamespace)
        let preview = try await ResourceMutations.prepare(mutation)
        guard let editable = preview.original else { throw DesktopReadError("No YAML original") }
        let proposed = try comparison.current.restoring(removed, in: editable, container: "web")
        let yaml = try await ConfigurationYAMLParser.renderResource(proposed)
        let review = try await ResourceMutations.review(yaml, preview: preview)
        try draft.write(to: dir.appendingPathComponent("proposed"))
        let checked = try await ResourceMutations.validateOnServer(review, request: mutation, preview: preview, validate: {})
        let patch = try String(contentsOf: dir.appendingPathComponent("dry-run"), encoding: .utf8)
        MaintenanceSmoke.check(checked.serverPreflightPassed && patch.contains("REDIS_URL") && patch.contains("resourceVersion") &&
                               patch.contains("uid") && !patch.contains("never-copy"), "native YAML review and guarded server dry-run")
        let rollback = MaintenanceRequest(fromCrashLoop: true, action: .rollback, target: comparison.target,
                                          input: .value("1"), workspaceNamespace: scope.workspaceNamespace)
        let rollbackPreview = try await WorkloadMaintenance.prepare(rollback)
        let paths = try comparison.rollbackFields(rollbackPreview)
        MaintenanceSmoke.check(!paths.isEmpty && !paths.joined().contains("never-copy"), "preview rollback paths without old values")
        do {
            try await WorkloadMaintenance.execute(rollback, preview: rollbackPreview, value: "1")
            throw DesktopReadError("Disconnect should leave rollback unverified")
        } catch is WorkloadMaintenance.WriteUnverified {}
        let rollbackData = try Data(contentsOf: dir.appendingPathComponent("rollback"))
        let operations = try JSONSerialization.jsonObject(with: rollbackData) as? [Object]
        MaintenanceSmoke.check(operations?.compactMap { $0["path"] as? String } ==
                               ["/metadata/uid", "/metadata/resourceVersion", "/spec/template"],
                               "rollback tests UID and version and changes only the Pod template")
        var accepted = try JSONSerialization.jsonObject(with: draft) as? Object ?? [:]
        var meta = metadata("web", 2)
        meta["resourceVersion"] = "18"
        accepted["metadata"] = meta
        try save(accepted, "accepted")
        do {
            _ = try await ResourceMutations.execute(mutation, preview: preview, review: checked,
                                                   validate: { throw ConfigurationFailure.readOnly })
            throw DesktopReadError("Read-only change was not blocked")
        } catch ConfigurationFailure.readOnly {}
        let commit = dir.appendingPathComponent("commit")
        MaintenanceSmoke.check(!FileManager.default.fileExists(atPath: commit.path), "permission change blocks the write")
        _ = try await ResourceMutations.execute(mutation, preview: preview, review: checked, validate: {})
        let submitted = try String(contentsOf: commit, encoding: .utf8)
        MaintenanceSmoke.check(submitted == patch, "submit exactly the reviewed patch and check the new resource version")
        try save(deployment, "deployment")
        session.collectLog(strict: false)
        try await MaintenanceSmoke.wait { !session.busy }
        guard let log = session.log else { throw DesktopReadError(session.issue ?? "Missing previous log") }
        MaintenanceSmoke.check(log.exit == exit.previous && log.exit != nil && log.evidence.text.contains("REDIS_URL") && !log.evidence.text.contains("private-fixture"),
                               "previous logs are redacted and tied to the original exit")
        let localComparison = try await CrashReader.comparisonLog(for: scope.pod, in: scope.connection,
                                                                  container: "web", strict: true)
        MaintenanceSmoke.check(localComparison.previous && localComparison.exit == log.exit && localComparison.strictAtCapture
                               && !localComparison.evidence.text.contains("private-fixture"),
                               "local comparison verifies identity and masks the previous log")
        MaintenanceSmoke.check(session.supportedReferences == [removed], "only the missing reference corroborated by this exit is offered")
        guard let signal = AIGoalRepairSignal(exit: exit, log: log), signal.reference(in: comparison) == removed,
              AIGoalRepairSignal(exit: exit, log: nil) == nil else {
            throw DesktopReadError("Goal repair must be based on a matching instance and reference")
        }
        try await verifyGoalApproval(dir, request: mutation, preview: preview, review: review, checked: checked)
        try save(deployment, "deployment")
        guard let cause = session.evidence.hypotheses.first else { throw DesktopReadError("Missing candidate") }
        session.confirmCause(cause)
        MaintenanceSmoke.check(session.confirmedHypothesis == cause && session.report.contains(cause.report) &&
                               !session.report.contains(removed.variable) && session.operation == nil,
                               "confirm only a local category without leaking the variable or authorizing an action")
        session.refresh()
        try await MaintenanceSmoke.wait { !session.busy }
        MaintenanceSmoke.check(session.confirmedHypothesis == nil && session.log?.exit == exit.previous &&
                               session.supportedReferences == [removed], "refresh keeps a matching exit but clears operator confirmation")
        session.confirmCause(cause)
        session.confirmedCause = .application
        MaintenanceSmoke.check(session.confirmedHypothesis == nil && session.report.contains(CrashLoopCase.Cause.application.label),
                               "manual operator category and evidence-based confirmation cannot contradict each other")
        session.confirmedCause = .unknown
        session.confirmCause(cause)
        let ordinary = DesktopLogSession(connection: connection, target: podRef, containers: ["web"], container: "web", previous: true)
        defer { ordinary.stop() }
        ordinary.start()
        try await MaintenanceSmoke.wait { !ordinary.running }
        guard ordinary.state == .previousFinished,
              let attached = await ordinary.prepareAIEvidence(.init(source: ordinary.aiSource, portion: .original, shown: "", matchingLines: nil))
        else { throw DesktopReadError(ordinary.diagnostics ?? "No ordinary previous log") }
        MaintenanceSmoke.check(attached.exit == log.exit && !attached.evidence.text.contains("private-fixture"),
                               "ordinary and investigation logs share the same exit and privacy checks")
        let assistant = DesktopAIAssistant(isEnabled: true)
        defer { assistant.close() }
        assistant.open(scope, log: log, comparison: comparison)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        MaintenanceSmoke.check(assistant.evidence.contains { $0.id == "R1" && !$0.text.contains("REDIS_URL") } &&
                               assistant.turns.isEmpty, "revision context is aggregate only and opening never sends")
        try save(pod("pod-id", 5), "race")
        do {
            _ = try await CrashReader.comparisonLog(for: scope.pod, in: scope.connection, container: "web", strict: true)
            throw DesktopReadError("Compared logs from a replaced instance")
        } catch ResourceMutationFailure.conflict {}
        try save(broken, "pod")
        print("PASS local previous-log comparison with redaction and restart race rejection")
        session.collectLog(strict: false)
        try await MaintenanceSmoke.wait { !session.busy }
        session.confirmCause(cause)
        MaintenanceSmoke.check(session.log == nil && session.issue != nil && session.supportedReferences.isEmpty &&
                               session.confirmedHypothesis == nil && session.evidence.hypotheses.isEmpty,
                               "discard stale evidence, repair suggestions and confirmation after another crash")
        let client = AIAssistantRegression.ModelFixture(citesLog: true)
        let model = try AIModelConfiguration(address: "https://model.example.invalid/v1/chat/completions", model: "fixture")
        assistant.excluded = [.log]
        let withoutLog = assistant.preview(for: .api(model))
        MaintenanceSmoke.check(withoutLog?.input.notices.contains { $0.contains("2026-12-01") } == false &&
                               withoutLog?.input.logCapturedAt == nil &&
                               withoutLog?.messages.allSatisfy { !$0.content.contains(removed.variable) &&
                                   !$0.content.contains(cause.title) && !$0.content.contains(cause.report) } == true,
                               "excluding logs excludes exit notices, derived local causes and variable names from AI")
        assistant.excluded = [.event]
        MaintenanceSmoke.check(assistant.preview(for: .api(model))?.input.notices.contains { $0.contains("2026-12-01") } == true,
                               "excluding events preserves the historical log warning")
        assistant.send(configuration: .api(model), client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let count = await client.requests.count
        MaintenanceSmoke.check(count == 0 && assistant.needsReview && assistant.issue != nil,
                               "reject stale previous logs before sending to AI")
        assistant.send(configuration: .api(model), client: client, historical: true)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let historical = await client.requests
        MaintenanceSmoke.check(historical.count == 1 && assistant.turns.last?.historical == true &&
                               assistant.turns.last?.log?.exit == exit.previous &&
                               historical[0].allSatisfy { !$0.content.contains("private-fixture") && !$0.content.contains("never-copy") },
                               "explicit historical analysis keeps the old instance and excludes credentials and template literals")
        try save(broken, "pod")
        ordinary.start()
        try await MaintenanceSmoke.wait { !ordinary.running }
        let unverified = ordinary.aiEvidence(text: ordinary.output, selectedLines: nil)
        MaintenanceSmoke.check(unverified != nil && unverified?.exit == nil, "log refresh cannot inherit the original exit across a restart")
        let historicalSnapshot = try AIPodSnapshot.pod(row: row, warnings: [], log: unverified)
        MaintenanceSmoke.check(historicalSnapshot.logNotices.contains(studioText("历史日志的退出实例未核实，仅供参考。")),
                               "an ordinary log captured during a restart is explicitly unverified")
        let failed = try await CrashSample.read(scope: scope, container: "web", target: comparison.target, expected: nil)
        MaintenanceSmoke.check(!failed.healthy && failed.members.first?.failure == exit, "a failing Pod blocks recovery despite a healthy controller")
        try save(["items": [pod("new", 0, ready: true)]], "pods")
        let healthy = try await CrashSample.read(scope: scope, container: "web", target: comparison.target, expected: comparison.current.digest)
        MaintenanceSmoke.check(healthy.healthy && healthy.members.first?.pod.uid == "new", "monitor the replacement Pod under the original Deployment")
        let mismatch = try? await CrashSample.read(scope: scope, container: "web", target: comparison.target, expected: restored.digest)
        MaintenanceSmoke.check(mismatch == nil, "cannot verify the wrong template")
        session.verify()
        try await MaintenanceSmoke.wait { session.observation.last != nil || !session.busy }
        session.cancel()
        MaintenanceSmoke.check(session.step == .submitted && session.observation.seconds == 0 && session.recoveredAt == nil,
                               "cancellation clears the stable window")
        let service: Object = ["metadata": metadata("web", 1), "spec": ["selector": ["app": "demo"]]]
        let sliceMeta: Object = ["namespace": "qa", "name": "web-slice", "labels": ["kubernetes.io/service-name": "web"]]
        func endpoint(_ uid: String, _ ready: Bool) -> Object {
            ["addresses": ["10.0.0.1"], "conditions": ["ready": ready], "targetRef": ["kind": "Pod", "name": "new", "uid": uid]]
        }
        try save(["items": [service]], "services")
        try save(pod("new", 0, ready: true), "replacement")
        try save(["items": [["metadata": sliceMeta, "endpoints": [endpoint("new", false), endpoint("obsolete", true)]]]], "slices")
        session.step = .verifying
        let time = ContinuousClock.now
        for i in 0...20 { _ = session.observe(healthy, at: time + .seconds(i * 15)) }
        MaintenanceSmoke.check(session.step == .recovered && session.business == .unknown, "readiness is independent of business recovery")
        session.inspectEndpoints()
        try await MaintenanceSmoke.wait { !session.busy }
        MaintenanceSmoke.check(session.endpoints.first?.contains("0/1") == true, "recycled addresses cannot inherit another Pod's readiness")
        try save(["items": [["metadata": sliceMeta, "endpoints": [endpoint("new", true)]]]], "slices")
        session.inspectEndpoints()
        try await MaintenanceSmoke.wait { !session.busy }
        MaintenanceSmoke.check(session.endpoints.first?.contains("1/1") == true, "ready endpoint by Pod UID")
        session.confirmedCause = .configuration
        session.recordBusiness(.failed)
        MaintenanceSmoke.check(session.step == .recovered && session.report.contains(studioText("业务仍异常")), "preserve negative feedback")
        session.recordBusiness(.passed)
        try await MaintenanceSmoke.wait { !session.busy }
        MaintenanceSmoke.check(session.step == .report && session.business == .passed && !session.report.contains("REDIS_URL") &&
                               !session.report.contains("private-fixture") &&
                               session.report.contains(CrashLoopCase.Cause.configuration.label) && session.report.contains("1/1"),
                               "recheck and export a minimal report")
        var window = CrashObservation()
        let start = ContinuousClock.now
        for i in 0...20 {
            let done = window.record(healthy, at: start + .seconds(i * 15))
            MaintenanceSmoke.check(done == (i == 20), "require five continuous minutes of readiness")
        }
        for (index, item) in [pod("new", 1, ready: true), pod("next", 1, ready: true)].enumerated() {
            try save(["items": [item]], "pods")
            let sample = try await CrashSample.read(scope: scope, container: "web", target: comparison.target, expected: nil)
            let time = start + .seconds(315 + index * 30)
            _ = window.record(sample, at: time)
            MaintenanceSmoke.check(window.seconds == 0, "reset on restart or replacement")
            _ = window.record(sample, at: time + .seconds(15))
            MaintenanceSmoke.check(window.seconds == 15, "restart the stable window")
        }
        if let last = window.last { _ = window.record(last, at: start + .seconds(420)) }
        MaintenanceSmoke.check(window.seconds == 0, "reset after interrupted sampling")
        session.step = .recovered
        session.recordBusiness(.passed)
        try await MaintenanceSmoke.wait { !session.busy }
        MaintenanceSmoke.check(session.step == .submitted && session.recoveredAt == nil, "reject stale recovery after Pod replacement")
        print("PASS CrashLoopBackOff, OOM and image investigations, ownership, historical log races, YAML dry-run, recovery and report")
    }

    private static func verifyGoalApproval(_ dir: URL, request: ResourceMutationRequest, preview: ResourceMutationPreview,
                                           review: ResourceYAMLReview, checked: ResourceYAMLReview) async throws {
        func writes() throws -> Int {
            try String(contentsOf: dir.appendingPathComponent("submissions"), encoding: .utf8).split(separator: "\n").count
        }
        let baseline = try writes()
        let changed = dir.appendingPathComponent("changed")
        for mode in ["rejected", "read-only", "revoked", "conflict", "disconnect", "success"] {
            var copy = request
            let approval = ResourceMutationApproval()
            copy.singleUse = approval
            let single = copy
            do {
                try approval.approve(review)
                throw DesktopReadError("Local YAML review bypassed server preflight")
            } catch ResourceMutationFailure.changedScope {}
            if mode == "rejected" { approval.cancel() }
            else { try approval.approve(checked) }
            if mode == "conflict" { try Data().write(to: changed) }
            if mode == "disconnect" { try Data().write(to: dir.appendingPathComponent("disconnect")) }
            let before = try writes()
            var checks = 0
            do {
                _ = try await ResourceMutations.execute(single, preview: preview, review: checked) {
                    checks += 1
                    if mode == "read-only" { throw ConfigurationFailure.readOnly }
                    if mode == "revoked", checks == 2 { throw ResourceMutationFailure.changedScope }
                }
                MaintenanceSmoke.check(mode == "success", "blocked and uncertain writes cannot report success")
            } catch {
                let status = AIGoalRepairPanel.failure(error)
                MaintenanceSmoke.check(mode == "disconnect" ? status == .unknown :
                    mode == "conflict" ? status == .conflict : mode != "success", "separate conflict and lost reply")
            }
            if mode == "conflict" { try FileManager.default.removeItem(at: changed) }
            if mode == "disconnect" { try FileManager.default.removeItem(at: dir.appendingPathComponent("disconnect")) }
            let replay = try? await ResourceMutations.execute(single, preview: preview, review: checked, validate: {})
            let after = try writes()
            let count = ["disconnect", "success"].contains(mode) ? 1 : 0
            MaintenanceSmoke.check(replay == nil && after - before == count && approval.attempted == (count == 1),
                                   "a rejected, consumed or stale approval cannot be replayed")
        }
        let total = try writes()
        MaintenanceSmoke.check(total == baseline + 2, "one submission per confirmation, no retry after disconnect")
        print("PASS goal repair preflight, rejection, policy revocation, version conflict, replay and unknown receipts")
    }

    private static func verifyFaults(_ base: [String: Any], scope: AIPodScope) throws {
        typealias Object = [String: Any]
        func sample(_ waiting: String, last: String? = nil, code: Int = 137, ready: Bool = false,
                    terminated: Bool = false) throws -> DesktopResourceRow {
            var object = base
            let end: Object = ["exitCode": code, "reason": last ?? "Error", "finishedAt": "2026-12-01T00:00:00Z"]
            var state: Object = ["waiting": ["reason": waiting]]
            if ready { state = ["running": [:]] }
            if terminated { state = ["terminated": end] }
            var entry: Object = ["name": "web", "state": state, "ready": ready, "restartCount": last == nil ? 0 : 3]
            if last != nil && !terminated { entry["lastState"] = ["terminated": end] }
            let container: Object = ["name": "web", "image": "demo:v2",
                                     "resources": ["requests": ["memory": "128Mi"], "limits": ["memory": "256Mi"]]]
            object["spec"] = ["containers": [container]]
            object["status"] = ["phase": terminated ? "Failed" : last == nil ? "Pending" : "Running",
                                "containerStatuses": [entry], "conditions": [["type": "Ready", "status": ready ? "True" : "False"]]]
            guard let row = DesktopResourceRow(kind: .pods, object: object) else { throw DesktopReadError("Invalid failure fixture") }
            return row
        }
        let oom = try sample("CrashLoopBackOff", last: "OOMKilled")
        let running = try sample("", last: "OOMKilled", ready: true)
        let killed = try sample("", last: "OOMKilled", terminated: true)
        let ambiguous = try sample("CrashLoopBackOff", last: "Error")
        let image = try sample("ImagePullBackOff")
        try verifyRevisionRepairs(scope: scope, oom: oom, ambiguous: ambiguous, image: image)
        guard let memoryFailure = CrashExit(oom), let imageFailure = CrashExit(image) else { throw DesktopReadError("Missing Pod failure") }
        let resources = PodFindings(row: oom, exit: memoryFailure, warnings: [], metric: nil).resources
        MaintenanceSmoke.check(memoryFailure.kind == .memory && memoryFailure.previous != nil && resources.contains("128Mi") &&
                               resources.contains("256Mi") && CrashExit(killed)?.kind == .memory && PreviousExit(killed, container: "web") == nil,
                               "current OOM and previous-instance OOM have distinct log eligibility and show memory limits")
        MaintenanceSmoke.check(CrashExit(ambiguous)?.kind == .crash && CrashExit(running) == nil &&
                               PreviousExit(running, container: "web") == memoryFailure.previous,
                               "exit 137 alone and historical OOM on a ready instance do not identify active OOM")
        for reason in ["ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError"] {
            let row = try sample(reason)
            let snapshot = try AIPodSnapshot.pod(row: row, warnings: [])
            let expected: PodFailureKind = reason == "CreateContainerConfigError" ? .configuration : .image
            MaintenanceSmoke.check(snapshot.failure?.kind == expected && snapshot.failure?.previous == nil,
                                   "investigate \(reason) without offering previous logs")
        }

        func warning(_ uid: String, _ message: String, reason: String = "Failed", container: String = "web") throws -> DesktopResourceRow {
            let target = ["kind": "Pod", "name": "api", "namespace": "qa", "uid": uid, "fieldPath": "spec.containers{\(container)}"]
            let event: Object = ["metadata": ["name": "event", "namespace": "qa"], "involvedObject": target,
                                 "type": "Warning", "reason": reason, "message": message, "lastTimestamp": Date().ISO8601Format()]
            guard let row = DesktopResourceRow(kind: .events, object: event) else { throw DesktopReadError("Invalid warning fixture") }
            return row
        }
        let warnings = try [warning("pod-id", "x509", container: "other"), warning("old", "manifest unknown"), warning("pod-id", "Back-off pulling image", reason: "BackOff"),
                            warning("pod-id", "Failed to pull image \"demo:v2\": unauthorized token=never-show")]
        MaintenanceSmoke.check(!PodFindings.missing("REDIS_URL", in: "missing DB_HOST, REDIS_URL loaded") &&
                               PodFindings.missing("REDIS_URL", in: "REDIS_URL is not set"),
                               "a different missing field on the same line cannot authorize a draft")
        let finding = PodFindings(row: image, exit: imageFailure, warnings: warnings, metric: nil)
        MaintenanceSmoke.check(finding.event?.contains("unauthorized") == true && finding.event?.contains("never-show") == false &&
                               finding.hint == PodFindings.pullHint("unauthorized"), "prefer actionable redacted pull error from this UID")

        func reading(_ row: DesktopResourceRow) throws -> CrashSample {
            try .init(generation: nil, revision: nil, desired: 1, members: [CrashSample.member(row, container: "web")], rolloutReady: true)
        }
        let time = ContinuousClock.now
        let healthy = try reading(running)
        let memory = CrashLoopCase(scope: scope, exit: memoryFailure)
        memory.step = .verifying
        _ = memory.observe(healthy, at: time)
        _ = memory.observe(healthy, at: time + .seconds(10))
        let changed = memory.observe(try reading(image), at: time + .seconds(15))
        MaintenanceSmoke.check(changed && memory.step == .submitted && memory.recoveredAt == nil && memory.failures == [imageFailure] && memory.resetReason != nil,
                               "a different failure interrupts observation and offers a fresh diagnosis")
        let pull = CrashLoopCase(scope: scope, exit: imageFailure, previousRounds: [memory.report])
        pull.step = .verifying
        let pending = pull.observe(try reading(image), at: time)
        MaintenanceSmoke.check(!pending && pull.step == .verifying && pull.log == nil && pull.operation == nil,
                               "the same fault remains under observation without inherited logs or writes")
        for index in 1...21 { _ = pull.observe(healthy, at: time + .seconds(index * 15)) }
        MaintenanceSmoke.check(pull.step == .recovered && pull.business == .unknown && pull.report.contains("OOMKilled") &&
                               pull.report.contains("ImagePullBackOff"), "the recovery report keeps both rounds and leaves business status open")
    }

    private static func verifyRevisionRepairs(scope: AIPodScope, oom: DesktopResourceRow,
                                              ambiguous: DesktopResourceRow, image: DesktopResourceRow) throws {
        typealias Object = CrashTemplate.Object
        let target = MaintenanceTarget(connection: scope.connection,
            resource: .init(kind: .deployments, name: "web", namespace: "qa", uid: "web-id"))
        func template(_ image: String, _ memory: String, extra: Bool = false) -> Object {
            let limits = ["cpu": "1", "memory": memory]
            let resources = ["limits": limits, "requests": ["memory": "128Mi"]]
            var app: Object = ["name": "web", "image": image, "resources": resources]
            if extra { app["command"] = ["private-previous-command"] }
            let sidecar: Object = ["name": "metrics", "image": "private-sidecar:v1"]
            return ["spec": ["containers": [sidecar, app]]]
        }
        func deployment(_ template: Object) throws -> Data {
            let meta: Object = ["namespace": "qa", "name": "web", "annotations": ["deployment.kubernetes.io/revision": "2"]]
            let root: Object = ["apiVersion": "apps/v1", "kind": "Deployment", "metadata": meta, "spec": ["template": template]]
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        let current = template("demo:v2", "256Mi")
        let original = try deployment(current)
        func propose(_ action: AIGoalRevisionRepair, _ row: DesktopResourceRow, previous: Object, oldReplicas: Int = 1,
                     ready: Int = 1, onCurrent: Bool = true, stale: Bool = false,
                     changedBudget: Bool = false, observedPrevious: Bool = true) throws -> (edited: Data, change: String)? {
            guard let exit = CrashExit(row) else { throw DesktopReadError("No repair fixture exit") }
            let comparison = try CrashComparison(target: target, pod: row.reference, exit: exit, revision: 2,
                current: CrashTemplate(current, container: exit.container), previousRevision: 1,
                previous: CrashTemplate(previous, container: exit.container), previousReady: ready, previousCount: oldReplicas,
                currentReady: 0, currentCount: 1, onCurrent: onCurrent, capturedAt: Date(),
                observedImage: row.pod?.containers.first?.image,
                observedMemoryLimit: changedBudget ? "192Mi" : row.containerResources[exit.container]?.limits.memory,
                previousImageVerified: observedPrevious)
            return try action.proposal(comparison, original: stale ? deployment(previous) : original)
        }
        let higher = template("demo:v2", "512Mi")
        let earlier = template("demo:v1", "256Mi")
        let pinned = template("demo@sha256:" + String(repeating: "a", count: 64), "256Mi")
        guard let memoryPatch = try propose(.memory, oom, previous: higher),
              let imagePatch = try propose(.image, image, previous: earlier),
              let digestPatch = try propose(.image, image, previous: pinned, oldReplicas: 0, ready: 0),
              memoryPatch.edited == (try deployment(higher)), imagePatch.edited == (try deployment(earlier)),
              digestPatch.edited == (try deployment(pinned)),
              memoryPatch.change.contains("256Mi → 512Mi"), imagePatch.change.contains("demo:v2 → demo:v1"),
              !(memoryPatch.change + imagePatch.change).contains("private-")
        else { throw DesktopReadError("Revision repair must change only the named container field") }
        let blocked = try [
            propose(.memory, ambiguous, previous: higher),
            propose(.memory, oom, previous: higher, changedBudget: true),
            propose(.memory, oom, previous: template("demo:v2", "128Mi")),
            propose(.memory, oom, previous: template("demo:v2", "262144Ki")),
            propose(.memory, oom, previous: template("demo:v2", "8Gi")),
            propose(.memory, oom, previous: template("demo:v2", "512m")),
            propose(.memory, oom, previous: template("demo:v1", "512Mi")),
            propose(.image, image, previous: earlier, oldReplicas: 0, ready: 0),
            propose(.image, image, previous: earlier, ready: 0),
            propose(.image, image, previous: earlier, observedPrevious: false),
            propose(.image, image, previous: earlier, onCurrent: false),
            propose(.image, image, previous: template("demo:v1", "256Mi", extra: true)),
            propose(.image, image, previous: template("other.example/demo:v1", "256Mi")),
            propose(.image, image, previous: template("demo:latest", "256Mi")),
            propose(.image, image, previous: template("demo:v1@bad", "256Mi")),
            propose(.image, image, previous: template("demo:v1\nprivate-text", "256Mi"))
        ]
        MaintenanceSmoke.check(blocked.allSatisfy { $0 == nil }, "do not guess resource limits or image identity")
        do {
            _ = try propose(.image, image, previous: earlier, stale: true)
            throw DesktopReadError("Accepted a changed Deployment template")
        } catch ResourceMutationFailure.conflict {}
        print("PASS guided OOM and image revision restores, field isolation, stale template and eligibility checks")
    }
}
