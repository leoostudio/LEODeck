import Foundation

@MainActor
enum CrashLoopCrossCheckRegression {
    static func run() throws {
        typealias Finding = AIDiagnosis.Finding
        typealias Object = [String: Any]
        let timestamp = "2026-12-01T00:00:00Z"
        let end: Object = ["exitCode": 1, "reason": "Error", "finishedAt": timestamp]
        let entry: Object = ["name": "app", "state": ["waiting": ["reason": "CrashLoopBackOff"]],
                             "restartCount": 2, "lastState": ["terminated": end], "ready": false]
        let pod: Object = ["metadata": ["name": "api", "namespace": "qa", "uid": "uid1"],
                           "spec": ["containers": [["name": "app", "image": "demo:v1"]]],
                           "status": ["phase": "Running", "containerStatuses": [entry]]]
        let message = "Missing required environment variable REDIS_URL"
        guard let finished = DesktopCronJobTiming.timestamp(timestamp),
              let row = DesktopResourceRow(kind: .pods, object: pod), let exit = CrashExit(row),
              var log = AILogEvidence(text: message, container: "app", previous: true, range: .tail,
                                      sessionID: UUID(), selected: true, bufferTruncated: false) else {
            throw DesktopReadError("Invalid cross-check fixture")
        }
        log.exit = exit.previous
        let now = Date()
        let snapshot = try AIPodSnapshot.pod(row: row, warnings: [], log: log, capturedAt: now)
        let status = snapshot.evidence[0]
        let revision = AIEvidence(id: "R1", kind: .status, title: "Revision snapshot · \(now.ISO8601Format())",
                                  text: "Revision 2 · Ready 0/1\nRevision 1 · Ready 0/0")
        let event = AIEvidence(id: "E2", kind: .event, title: "BackOff", text: "\(timestamp) · × 3 · restart")
        let items = snapshot.evidence + [revision, event]
        let configuration = AIProviderConfiguration.api(try AIModelConfiguration(
            address: "https://model.example.invalid/v1/chat/completions", model: "fixture"))
        func turn(_ summary: String, _ ids: [String], sent: [AIEvidence]? = nil, strict: Bool = false,
                  observations: [Finding]? = nil, hypotheses: [Finding]? = nil) -> AIDiagnosisTurn {
            let input = AIDiagnosisInput(question: "?", namespace: strict ? "[NAMESPACE]" : "qa",
                                         pod: strict ? "[RESOURCE]" : "api", capturedAt: now,
                                         logCapturedAt: log.capturedAt, evidence: sent ?? items, notices: [])
            let result = AIDiagnosis(summary: summary, evidenceIDs: ids, nextSteps: [], missingInformation: nil,
                                     observations: observations, hypotheses: hypotheses)
            return .init(configuration: configuration, input: input, diagnosis: result, log: log,
                         privacy: .init(strict: strict))
        }
        func check(_ turn: AIDiagnosisTurn, stale: Bool = false, age: Double = 0,
                   alias: String? = nil, eventTimes: [String: Date] = [:]) -> CrashLoopCrossCheck {
            .init(turn: turn, exit: exit, stale: stale, now: now.addingTimeInterval(age),
                  containerAlias: alias, eventTimes: eventTimes)
        }
        let response = turn("Exit code 137", ["S1", "R1", "L1"], observations: [
            .init(text: "退出码为 1。", evidenceIDs: ["S1"]),
            .init(text: message, evidenceIDs: ["L1"])
        ], hypotheses: [
            .init(text: "REDIS_URL reference removed", evidenceIDs: ["R1", "L1"]),
            .init(text: "Exit code 137", evidenceIDs: ["L1", "S1"]),
            .init(text: "缺少环境变量：REDIS_URL", evidenceIDs: ["L1"])
        ])
        let result = check(response)
        MaintenanceSmoke.check(result.items.map(\.verdict) == [.conflict, .supported, .supported, .insufficient, .conflict, .supported]
                               && result.items.map(\.index) == [0, 0, 1, 0, 1, 2]
                               && result.items.last?.kind == .hypothesis && Set(result.items.map(\.id)).count == 6,
                               "summary and individual claims keep their own citations, classification and index")
        MaintenanceSmoke.check(!result.report.contains("REDIS_URL") && !result.report.contains("137") &&
                               !result.items.map(\.reason).joined().contains("REDIS_URL"), "no model text or values in report or explanations")
        MaintenanceSmoke.check(result.items[0].reason.contains("1") && !result.items[0].reason.contains("137") &&
                               check(turn("Exit code " + String(repeating: "9", count: 60), ["S1"])).items[0].verdict == .insufficient,
                               "show the cited numeric value on conflict and reject unrepresentable claims")
        for (text, expected) in [
            ("CrashLoopBackOff", CrashLoopCrossCheck.Verdict.supported), ("2 restarts", .supported),
            ("重启 3 次", .conflict), ("OOMKilled", .conflict), ("Exit code 10", .conflict),
            ("Exit code 1 proves OOMKilled", .insufficient), ("sidecar exit code 1", .insufficient),
            ("Not CrashLoopBackOff", .insufficient), ("退出码非 1", .insufficient), ("Exit code 1\nOOMKilled", .insufficient)
        ] {
            MaintenanceSmoke.check(check(turn(text, ["S1"])).items.first?.verdict == expected, "status claim \(text)")
        }
        let sidecar = AIEvidence(id: "S1", kind: .status, title: "Status",
                                 text: status.text.replacingOccurrences(of: "app · ", with: "sidecar · "))
        let masked = AIEvidence(id: "S1", kind: .status, title: "Status",
                                text: status.text.replacingOccurrences(of: "app · ", with: "[CONTAINER_2] · "))
        let strict = turn("Exit code 1", ["S1"], sent: [masked], strict: true)
        MaintenanceSmoke.check(check(turn("Exit code 1", ["S1"], sent: [sidecar])).items[0].verdict == .insufficient &&
                               check(strict, alias: "[CONTAINER_1]").items[0].verdict == .insufficient &&
                               check(strict, alias: "[CONTAINER_2]").items[0].verdict == .supported,
                               "only the target container or its bound alias can support a claim")
        let hidden = AIEvidence(id: "L1", kind: .log, title: "Log", text: "Missing required environment variable [REDACTED]")
        for unsupported in [turn(message, ["L1"], sent: [hidden]), turn(message, ["L1"], sent: [status]),
                            turn(message, ["S1"]), turn("Exit code 1", ["L1"]), turn("Exit code 1", ["S1", "E9"]),
                            turn("Exit code 1", ["S1"], sent: [status, sidecar]), turn("missing REDIS_URL_BACKUP", ["L1"]),
                            turn("REDIS_URL is not missing", ["L1"]), turn("missing REDIS_URL\nexample", ["L1"])] {
            MaintenanceSmoke.check(check(unsupported).items[0].verdict == .insufficient,
                                   "hidden, uncited, duplicated and missing evidence cannot support a claim")
        }
        let backOff = turn("BackOff event", ["E2"])
        let times = ["E2": finished]
        MaintenanceSmoke.check(check(backOff, eventTimes: times).items[0].verdict == .supported &&
                               check(backOff).items[0].verdict == .insufficient &&
                               check(backOff, eventTimes: ["E2": finished.addingTimeInterval(1)]).items[0].verdict == .insufficient &&
                               check(turn("Unhealthy event", ["E2"]), eventTimes: times).items[0].verdict == .insufficient,
                               "event timestamps require structured metadata and a matching sent event, never body text")
        MaintenanceSmoke.check(check(turn("修订 2 就绪 0/1", ["R1"])).items[0].verdict == .supported &&
                               check(turn("Revision 2 · Ready 1/1", ["R1"])).items[0].verdict == .conflict,
                               "readiness counts come from the actual request")
        var historical = response
        historical.historical = true
        for expired in [check(historical), check(response, age: 30), check(response, stale: true)] {
            MaintenanceSmoke.check(expired.items.allSatisfy { $0.verdict == .stale }, "history never supports a live claim")
        }
        log.exit = nil
        MaintenanceSmoke.check(check(turn(message, ["L1"])).items[0].verdict == .insufficient, "unbound logs cannot verify a claim")
        print("PASS CrashLoop AI cross-check for scoped citations, conflicting values, privacy, uncertainty and expiry")
    }
}
