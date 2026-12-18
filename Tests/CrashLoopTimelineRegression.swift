import Foundation

@MainActor
enum CrashLoopTimelineRegression {
    static func run() throws {
        typealias Object = [String: Any]
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "fixture", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: "/usr/bin/false", environment: [:])
        let stamp = "2026-01-01T10:02:03Z"
        let finished = try Date(stamp, strategy: .iso8601)
        let privateValue = "never-export-fixture"
        func failure(_ timestamp: String) throws -> CrashExit {
            let end: Object = ["exitCode": 0, "reason": "Completed", "finishedAt": timestamp]
            let entry: Object = ["name": privateValue, "state": ["waiting": ["reason": "CrashLoopBackOff"]],
                                 "restartCount": 2, "lastState": ["terminated": end], "ready": false]
            let object: Object = ["metadata": ["name": privateValue, "namespace": "qa", "uid": privateValue],
                                  "spec": ["containers": [["name": privateValue, "image": "demo:v1"]]],
                                  "status": ["phase": "Running", "containerStatuses": [entry]]]
            guard let row = DesktopResourceRow(kind: .pods, object: object), let exit = CrashExit(row)
            else { throw DesktopReadError("Invalid crash fixture") }
            return exit
        }
        let exit = try failure(stamp)
        let scope = AIPodScope(connection: connection, workspaceNamespace: .named("qa"), pod: exit.pod)
        let session = CrashLoopCase(scope: scope, exit: exit)
        let initial = session.timeline.entries
        MaintenanceSmoke.check(initial.count == 2 && initial.first(where: { $0.kind == .exit })?.at == finished &&
                               initial.first(where: { $0.kind == .detected })?.at == session.started,
                               "cluster termination and local detection keep independent clocks")
        var history = CrashLoopTimeline()
        history.begin(try failure("unavailable"), at: finished)
        MaintenanceSmoke.check(history.entries.map(\.kind) == [.detected], "missing cluster time cannot be synthesized")

        let ref = ["name": privateValue, "namespace": "qa", "kind": "Pod", "uid": privateValue]
        let data: Object = ["metadata": ["name": "warning", "namespace": "qa"], "type": "Warning",
                            "reason": "BackOff", "message": privateValue, "lastTimestamp": stamp, "involvedObject": ref]
        guard let event = DesktopResourceRow(kind: .events, object: data) else { throw DesktopReadError("Invalid warning fixture") }
        let target = MaintenanceTarget(connection: connection, resource: .init(kind: .deployments, name: privateValue, namespace: "qa", uid: "owner"))
        let template = try CrashTemplate(["spec": ["containers": [["name": privateValue, "image": "demo:v1"]]]], container: privateValue)
        let snapshot = CrashComparison(target: target, pod: exit.pod, exit: exit, revision: 2, current: template,
                                       previousRevision: nil, previous: nil, previousReady: 0, previousCount: 0,
                                       currentReady: 0, currentCount: 1, onCurrent: true, capturedAt: finished.addingTimeInterval(60),
                                       replicaSetCreatedAt: finished.addingTimeInterval(-60))
        history = session.timeline
        for _ in 1...3 {
            history.warnings([event.sharedSummary], exit: exit)
            history.snapshot(snapshot)
        }
        let events = history.entries.filter { $0.kind != .detected }
        MaintenanceSmoke.check(events.map(\.kind) == [.replicaSetCreated, .exit, .warning, .revision] &&
                               events.first?.at == snapshot.replicaSetCreatedAt && events.last?.at == snapshot.capturedAt &&
                               !history.roundReport.contains(privateValue),
                               "stable ordering for equal times, no duplicated refreshes, no raw warning or identity")

        let config = try AIModelConfiguration(address: "https://model.example.invalid/v1/chat/completions", model: "fixture")
        let input = AIDiagnosisInput(question: privateValue, namespace: "qa", pod: exit.pod.name,
                                     capturedAt: Date(), logCapturedAt: nil, evidence: [], notices: [])
        let diagnosis = AIDiagnosis(summary: privateValue, evidenceIDs: [], nextSteps: [], missingInformation: nil)
        let turn = AIDiagnosisTurn(configuration: .api(config), input: input, diagnosis: diagnosis, log: nil)
        let check = CrashLoopCrossCheck(turn: turn, exit: exit, stale: true)
        session.recordCrossCheck(check, turn: turn)
        session.recordCrossCheck(check, turn: turn)
        MaintenanceSmoke.check(session.timeline.entries.filter { $0.kind == .crossCheck }.count == 1 &&
                               session.report.contains(check.report) && !session.report.contains(privateValue),
                               "one aggregate per reply, never export model text")
        guard let hypothesis = session.evidence.hypotheses.first else { throw DesktopReadError("Missing completed hypothesis") }
        session.confirmCause(hypothesis)
        session.confirmCause(hypothesis)
        session.confirmCause(nil)
        MaintenanceSmoke.check(session.timeline.entries.suffix(2).map(\.kind) == [.confirmed, .withdrawn] &&
                               session.timeline.entries.filter { $0.kind == .confirmed }.count == 1, "operator decisions are reversible")

        let time = ContinuousClock.now
        let sample = CrashSample(generation: 2, revision: 2, desired: 1,
                                 members: [.init(pod: exit.pod, restarts: [privateValue: 3], ready: true)], rolloutReady: true)
        session.verify()
        session.cancel()
        MaintenanceSmoke.check(session.timeline.entries.suffix(2).map(\.kind) == [.verifying, .interrupted] &&
                               session.step == .submitted && !session.busy, "synchronous cancel cannot leave a pending verification")
        session.step = .verifying
        _ = session.observe(sample, at: time)
        _ = session.observe(sample, at: time + .seconds(36))
        session.cancel()
        session.cancel()
        MaintenanceSmoke.check(session.timeline.entries.suffix(4).map(\.kind) == [.ready, .reset, .ready, .interrupted] &&
                               session.recoveredAt == nil, "an early sampling gap resets the timer and cancellation interrupts once")
        session.step = .verifying
        for i in 0...20 { _ = session.observe(sample, at: time + .seconds(60 + i * 15)) }
        session.recordBusiness(.failed)
        session.recordBusiness(.failed)
        session.recordBusiness(.unknown)
        MaintenanceSmoke.check(session.timeline.entries.suffix(4).map(\.kind) == [.ready, .stable, .businessFailed, .businessUnknown] &&
                               session.timeline.entries.filter { $0.kind == .ready }.count == 3 && !session.report.contains(privateValue),
                               "polls stay quiet and business feedback remains distinct from readiness")
        let next = CrashLoopCase(scope: scope, exit: exit, previousRounds: [session.report], history: session.timeline)
        MaintenanceSmoke.check(next.timeline.round == 2 && next.timeline.entries.filter { $0.round == 2 }.count == 2 &&
                               next.report.components(separatedBy: check.report).count == 2 && next.recoveredAt == nil,
                               "previous findings appear once without inheriting recovery")
        for _ in 0...CrashLoopTimeline.limit { history.record(.reset, String(repeating: "x", count: 300), at: finished) }
        MaintenanceSmoke.check(history.truncated && history.entries.count == CrashLoopTimeline.limit &&
                               history.entries.allSatisfy { $0.title.count <= 240 } &&
                               Set(history.entries.map(\.id)).count == CrashLoopTimeline.limit, "bounded timeline and stable identities")
        print("PASS CrashLoop timeline clocks, privacy, sampling resets, cross-check deduplication and rounds")
    }
}
