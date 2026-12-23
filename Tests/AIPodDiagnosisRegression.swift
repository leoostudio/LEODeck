import Foundation

@MainActor
enum AIPodDiagnosisRegression {
    static func run() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func pod(_ phase: String = "Running", waiting: String? = nil, ready: Bool = false, restarts: Int = 0,
                 lastExit: String? = nil, condition: String = "Ready", reason: String = "ContainersNotReady",
                 version: String = "1", padding: Int = 0) throws -> DesktopResourceRow {
            let probe: [String: Any] = ["httpGet": ["path": "/private-path", "port": 8080,
                "httpHeaders": [["name": "X-Auth", "value": "private-header"]]], "timeoutSeconds": 4]
            let definitions: [[String: Any]] = (0..<padding).map { ["name": "sidecar-\($0)"] } + [
                ["name": "web", "image": "repo.invalid/image:v1", "readinessProbe": probe,
                 "livenessProbe": ["exec": ["command": ["private-command"]]],
                 "resources": ["requests": ["cpu": "250m", "memory": "120Mi"], "limits": ["memory": "256Mi"]]]]
            let state: [String: Any] = waiting.map { ["waiting": ["reason": $0]] } ?? ["running": [:]]
            var entry: [String: Any] = ["name": "web", "state": state, "ready": ready, "restartCount": restarts]
            if let lastExit {
                entry["lastState"] = ["terminated": ["exitCode": 137, "reason": lastExit, "message": "private-exit",
                                                      "finishedAt": now.addingTimeInterval(-10).ISO8601Format()]]
            }
            let conditions = [["type": condition, "status": ready ? "True" : "False", "reason": reason, "message": "private-condition"]]
            let status: [String: Any] = ["phase": phase, "containerStatuses": [entry], "conditions": conditions]
            let metadata = ["name": "demo", "namespace": "qa", "uid": "pod-id", "resourceVersion": version,
                            "creationTimestamp": now.addingTimeInterval(-60).ISO8601Format()]
            guard let row = DesktopResourceRow(kind: .pods, object: ["metadata": metadata, "spec": ["containers": definitions], "status": status])
            else { throw DesktopReadError("Cannot create diagnostic test Pod") }
            return row
        }

        func warning(_ message: String, reason: String = "Unhealthy") throws -> DesktopResourceRow {
            guard let event = DesktopResourceRow(kind: .events, object: ["metadata": ["name": "warning", "namespace": "qa"],
                "type": "Warning", "reason": reason, "message": message, "lastTimestamp": now.ISO8601Format()])
            else { throw DesktopReadError("Cannot create diagnostic test event") }
            return event
        }

        func metric(_ age: TimeInterval, namespace: String = "qa") -> DesktopPodMetric {
            .init(metadata: .init(name: "demo", namespace: namespace), timestamp: now.addingTimeInterval(-age).ISO8601Format(),
                  containers: [.init(name: "web", usage: .init(cpu: "15m", memory: "198Mi"))])
        }
        let crash = try pod(waiting: "CrashLoopBackOff", restarts: 4, lastExit: "OOMKilled", padding: 26)
        let captured = try AIPodSnapshot.pod(row: crash, warnings: [], metric: metric(15), capturedAt: now)
        try verifyTaskPlan(pod(waiting: "CrashLoopBackOff", restarts: 4, lastExit: "Error"),
                           restarted: pod(waiting: "CrashLoopBackOff", restarts: 5, lastExit: "Error"))
        let evidence = captured.evidence[0]
        MaintenanceSmoke.check(captured.guide?.issue == .memory && captured.containerNames.count == 27,
                               "the blocked container is diagnosed even after 26 sidecars")
        MaintenanceSmoke.check(evidence.truncated && evidence.text.utf8.count <= 4096
            && ["OOMKilled", "137", "250m", "120Mi", "256Mi", "198Mi", "readinessProbe", "port=8080", "timeoutSeconds=4"]
                .allSatisfy(evidence.text.contains) && !evidence.text.contains("private-"),
            "bounded status prioritizes failures, conditions, resource usage and safe probe options")
        for sample in [metric(121), metric(90), metric(-20), metric(0, namespace: "other")] {
            let snapshot = try AIPodSnapshot.pod(row: crash, warnings: nil, metric: sample, capturedAt: now)
            MaintenanceSmoke.check(!snapshot.evidence[0].text.contains("198Mi"), "reject stale, pre-creation, future and unrelated samples")
        }

        let normal = try pod()
        let original = try AIPodSnapshot.pod(row: normal, warnings: [])
        let metadataOnly = try pod(version: "2")
        let identical = try AIPodSnapshot.pod(row: metadataOnly, warnings: [])
        MaintenanceSmoke.check(identical.changes(since: original, differencesOnly: true).isEmpty,
                               "unchanged evidence does not show misleading changes")
        let increment = try AIPodSnapshot.pod(row: pod(restarts: 2), warnings: [])
        let delta = increment.changes(since: original, differencesOnly: true)
        MaintenanceSmoke.check(delta.contains { $0.contains("0 → 2") } && !delta.contains { $0.contains("0/1 → 0/1") },
                               "show changed restart count and omit unchanged readiness")
        MaintenanceSmoke.check(!original.differs(from: metadataOnly), "a version-only change does not invalidate Pod evidence")
        for changed in try [pod("Pending"), pod(ready: true), pod(restarts: 1), pod(lastExit: "Error"),
                            pod(reason: "DifferentReason"), pod(waiting: "ImagePullBackOff")] {
            MaintenanceSmoke.check(original.differs(from: changed), "same UID state changes invalidate the preview")
        }
        let recovered = try AIPodSnapshot.pod(row: pod(ready: true, restarts: 4, lastExit: "OOMKilled"), warnings: nil)
        MaintenanceSmoke.check(recovered.guide == nil && recovered.changes(since: original, includingEvents: false).contains {
            $0.contains("0/1 → 1/1")
        }, "show readiness changes without treating a past OOM as a current fault")

        // Each case exercises the real Kubernetes row decoder and the evidence shown to the operator.
        // A specific warning can be preserved even when the built-in rules deliberately leave cause open.
        typealias Scenario = (phase: String, waiting: String?, event: String?, message: String, issue: DesktopPodTroubleshooting.Issue)
        let scenarios: [Scenario] = [
            ("Pending", "ErrImagePull", "Failed", "registry access denied", .imagePull),
            ("Pending", "ImagePullBackOff", "BackOff", "manifest unknown", .imagePull),
            ("Pending", "InvalidImageName", nil, "", .imagePull),
            ("Pending", "CreateContainerConfigError", "Failed", "missing config map", .containerConfiguration),
            ("Pending", "CreateContainerConfigError", "Failed", "missing secret key", .containerConfiguration),
            ("Running", "CrashLoopBackOff", "BackOff", "restarting failed container", .restartLoop),
            ("Pending", "CrashLoopBackOff", nil, "", .restartLoop),
            ("Running", "OOMKilled", nil, "", .memory),
            ("Pending", "ContainerCreating", "FailedScheduling", "insufficient cpu", .scheduling),
            ("Pending", "ContainerCreating", "FailedScheduling", "insufficient memory", .scheduling),
            ("Pending", "ContainerCreating", "FailedScheduling", "untolerated taint", .scheduling),
            ("Pending", "ContainerCreating", "FailedScheduling", "node affinity conflict", .scheduling),
            ("Pending", "ContainerCreating", "FailedScheduling", "unbound PVC", .scheduling),
            ("Pending", "ContainerCreating", "FailedMount", "volume mount timeout", .pending),
            ("Pending", "ContainerCreating", "FailedAttachVolume", "multi-attach conflict", .pending),
            ("Pending", "ContainerCreating", "FailedCreatePodSandBox", "CNI setup failed", .pending),
            ("Pending", "PodInitializing", "Failed", "init container not yet started", .pending),
            ("Pending", "CreateContainerError", nil, "", .pending),
            ("Pending", "RunContainerError", nil, "", .pending),
            ("Pending", "ContainerCannotRun", nil, "", .pending),
            ("Pending", "ContainerCreating", nil, "", .pending),
            ("Running", nil, "Unhealthy", "Readiness probe failed: connection refused", .readinessProbe),
            ("Running", nil, "Unhealthy", "Liveness probe failed: HTTP 503", .livenessProbe),
            ("Running", nil, "Unhealthy", "Startup probe failed: deadline exceeded", .startupProbe),
            ("Running", nil, "Unhealthy", "unrecognized health condition", .notReady),
            ("Running", nil, "Failed", "Readiness probe failed: unrelated event type", .notReady),
            ("Running", nil, nil, "", .notReady),
            ("Terminating", nil, "FailedKillPod", "runtime unavailable", .terminating),
            ("Failed", nil, "Evicted", "node storage pressure", .failed),
            ("Failed", nil, "DeadlineExceeded", "execution deadline reached", .failed),
            ("Failed", nil, nil, "", .failed)
        ]
        for scenario in scenarios {
            let row = try pod(scenario.phase, waiting: scenario.waiting)
            let events = try scenario.event.map { [try warning(scenario.message, reason: $0)] }
            let snapshot = try AIPodSnapshot.pod(row: row, warnings: events)
            let label = [scenario.phase, scenario.waiting, scenario.event, scenario.message].compactMap { $0 }.joined(separator: " ")
            MaintenanceSmoke.check(snapshot.guide?.issue == scenario.issue && Set(snapshot.suggestedQuestions).count == 3,
                                   "local guidance for \(label)")
            if let event = scenario.event {
                MaintenanceSmoke.check(snapshot.evidence.contains { $0.title == event && $0.text.contains(scenario.message) },
                                       "preserve relevant warning for \(label)")
            } else {
                MaintenanceSmoke.check(snapshot.warningCount == nil && snapshot.evidence.count == 1,
                                       "unavailable events do not create false observations for \(label)")
            }
        }
        let pending = try AIPodSnapshot.pod(row: pod("Pending", condition: "PodScheduled", reason: "Unschedulable"), warnings: nil)
        MaintenanceSmoke.check(pending.guide?.issue == .scheduling && pending.evidence[0].text.contains("Unschedulable"),
                               "scheduling conditions are useful when event access is denied")
        for (kind, issue) in [("Readiness", DesktopPodTroubleshooting.Issue.readinessProbe), ("Liveness", .livenessProbe), ("Startup", .startupProbe)] {
            let events = Array(repeating: try warning("\(kind) probe failed: event-only-marker"), count: 17)
            let snapshot = try AIPodSnapshot.pod(row: normal, warnings: events)
            MaintenanceSmoke.check(snapshot.guide?.issue == issue && snapshot.warningCount == 17 && snapshot.eventTimes.count == 15,
                                   "identify \(kind) failures and cap warning entries")
            MaintenanceSmoke.check(snapshot.evidence[0] == original.evidence[0],
                                   "omitting events must not reveal their content via the status or local guide")
        }

        try verifyFindings(evidence)
        print("PASS AI Pod evidence, material changes, privacy, built-in guidance and grounded findings")
    }

    private static func verifyTaskPlan(_ row: DesktopResourceRow, restarted: DesktopResourceRow) throws {
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: "/usr/bin/false", environment: [:])
        let scope = AIPodScope(connection: connection, workspaceNamespace: .named("qa"), pod: row.reference)
        let status = try AIPodSnapshot.pod(row: row, warnings: nil)
        let after = try AIPodSnapshot.pod(row: restarted, warnings: [])
        func plan(_ question: String) -> AITaskPlan {
            AITaskPlan(question: question, scope: scope, snapshot: status, excluded: [])
        }
        let queries: [(String, AITaskPlan.Intent)] = [
            ("CrashLoopBackOff 是什么意思？", .knowledge), ("What is a Pod?", .knowledge),
            ("现在恢复了吗？", .live), ("Ready now?", .live), ("总结刚才的排障过程", .history),
            ("Compare versions", .compare), ("复盘一下，现在可以切流了吗？", .live)
        ]
        for (question, intent) in queries {
            let task = plan(question)
            MaintenanceSmoke.check(task.intent == intent && !task.needsApproval && !task.selection.events
                && !task.selection.relations && task.selection.exit == nil, "minimal material routing for \(question)")
        }
        let initial = plan("这个 Pod 当前是什么状态？下一步先检查什么？")
        MaintenanceSmoke.check(initial.intent == .diagnose && initial.needsApproval && initial.offerEvents &&
            initial.selection.exit?.previous?.restarts == 4 && !initial.selection.previousLog &&
            initial.selection.exit != after.failure, "log consent is opt-in and bound to one exit")
        let restricted = plan("不要读取日志，只查事件")
        MaintenanceSmoke.check(restricted.offerEvents && restricted.selection.exit == nil &&
            AITaskPlan.exclusions(in: "don't send logs") == [.log] &&
            AITaskPlan.exclusions(in: "为什么不就绪？日志里有错误") == [] &&
            !plan("仅看状态").needsApproval, "narrowing a grant never selects new sources")
        let denied = AITaskPlan(question: "Why did it restart?", scope: scope, snapshot: after, excluded: [.log])
        MaintenanceSmoke.check(!status.collectedEvents && after.collectedEvents && !denied.needsApproval &&
            denied.selection.exit == nil, "distinguish no events from not collected, honor excluded logs")
        print("PASS AI local intent, minimal material selection and previous exit authorization")
    }

    private static func verifyFindings(_ status: AIEvidence) throws {
        let event = AIEvidence(id: "E1", kind: .event, title: "BackOff", text: "Restarting")
        let answer = AIDiagnosis(summary: "OOMKilled", evidenceIDs: ["S1", "E1"], nextSteps: ["Check memory"], missingInformation: nil,
            observations: [.init(text: "OOMKilled", evidenceIDs: ["S1"])],
            hypotheses: [.init(text: "Possible memory pressure", evidenceIDs: ["E1"])], recoveryChecks: ["api_key=private-value"])
        func decode(_ answer: AIDiagnosis) throws -> AIDiagnosis {
            let reply = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
            return try AIDiagnosis.decode(reply, allowedIDs: ["S1", "E1"], evidence: [status, event])
        }
        var suggested = answer
        suggested.checks = ["events", "kubectl delete", "resources", "other"]
        let checked = try decode(suggested)
        MaintenanceSmoke.check(checked.checks == ["events", "resources"], "only native, read-only checks are accepted")
        let result = try decode(answer)
        MaintenanceSmoke.check(result.observations?.first?.evidenceIDs == ["S1"] && result.hypotheses?.count == 1
            && result.recoveryChecks?.first?.contains("private-value") == false, "structured claims retain references and mask secrets")
        for ids in [["E1"], ["S1", "S1"], [], ["L1"]] {
            var invalid = answer
            invalid.observations = [.init(text: "OOMKilled", evidenceIDs: ids)]
            MaintenanceSmoke.check((try? decode(invalid)) == nil, "reject missing, unrelated, duplicate or unsent citations")
        }
        var invalid = answer
        invalid.hypotheses = [.init(text: "Guess", evidenceIDs: ["L1"])]
        MaintenanceSmoke.check((try? decode(invalid)) == nil, "hypotheses must cite supplied evidence")
        invalid = answer
        invalid.recoveryChecks = Array(repeating: "Check readiness", count: 5)
        MaintenanceSmoke.check((try? decode(invalid)) == nil, "recovery checks are bounded")
        let legacy = AIDiagnosis(summary: "Check evidence", evidenceIDs: ["S1"], nextSteps: [], missingInformation: nil)
        let decoded = try decode(legacy)
        MaintenanceSmoke.check(decoded.observations == nil && decoded.summary == legacy.summary, "legacy answers still work")
        let unsupported = AIDiagnosis(summary: "ImagePullBackOff", evidenceIDs: ["S1"], nextSteps: [], missingInformation: nil)
        MaintenanceSmoke.check((try? decode(unsupported)) == nil, "a real evidence ID cannot justify an absent failure code")
    }
}
