import Foundation

@MainActor
enum CrashLoopEvidenceRegression {
    static func run() throws {
        typealias Object = [String: Any]
        let timestamp = "2026-12-01T00:00:00Z"
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "fixture", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: "/usr/bin/false", environment: [:])
        let target = MaintenanceTarget(connection: connection, resource: .init(kind: .deployments, name: "demo", namespace: "qa", uid: "owner"))
        func failure(_ code: Int = 1, reason: String = "Error", status: String = "CrashLoopBackOff",
                     restarts: Int = 2, uid: String = "pod") throws -> CrashExit {
            let end: Object = ["exitCode": code, "reason": reason, "finishedAt": timestamp]
            let entry: Object = ["name": "app", "state": ["waiting": ["reason": status]], "restartCount": restarts,
                                 "lastState": ["terminated": end], "ready": false]
            let object: Object = ["metadata": ["name": "api", "namespace": "qa", "uid": uid],
                                  "spec": ["containers": [["name": "app", "image": "demo:v1"]]],
                                  "status": ["phase": "Running", "containerStatuses": [entry]]]
            guard let row = DesktopResourceRow(kind: .pods, object: object), let exit = CrashExit(row)
            else { throw DesktopReadError("Invalid crash fixture") }
            return exit
        }
        let original = try failure()
        let variable = "REDIS_URL"
        func revision(_ exit: CrashExit, current: Bool = true, optional: Bool = false, imports: Bool = false,
                      container: String = "app", source: String = "secretKeyRef") throws -> CrashComparison {
            let ref: Object = ["name": "redis-object", "key": "internal-key", "optional": optional]
            let env: Object = ["name": variable, "valueFrom": [source: ref]]
            func template(_ previous: Bool) throws -> CrashTemplate {
                var item: Object = ["name": container, "image": previous ? "demo:v1" : "demo:v2"]
                if previous { item["env"] = [env] }
                if imports { item["envFrom"] = [["secretRef": ["name": "redis-object"]]] }
                return try CrashTemplate(["spec": ["containers": [item]]], container: container)
            }
            return try .init(target: target, pod: exit.pod, exit: exit, revision: 2, current: template(false),
                             previousRevision: 1, previous: template(true), previousReady: 0, previousCount: 0,
                             currentReady: 0, currentCount: 1, onCurrent: current, capturedAt: Date())
        }
        func log(_ exit: CrashExit, text: String = "Missing required environment variable REDIS_URL",
                 previous: Bool = true, container: String = "app") throws -> AILogEvidence {
            guard var value = AILogEvidence(text: text, container: container, previous: previous, range: .tail,
                                            sessionID: UUID(), selected: true, bufferTruncated: false)
            else { throw DesktopReadError("Missing log fixture") }
            value.exit = exit.previous
            return value
        }
        let comparison = try revision(original)
        let message = try log(original, text: "\(timestamp) missing REDIS_URL token=never-emit")
        let result = CrashLoopEvidence(exit: original, comparison: comparison, log: message)
        MaintenanceSmoke.check(result.correlated.map(\.variable) == [variable] &&
                               result.hypotheses.map(\.id) == ["missing-reference:REDIS_URL"] &&
                               result.hypotheses[0].support.contains("L1") && result.hypotheses[0].support.contains("R4") &&
                               !result.facts.contains { $0.hasPrefix("R2") } && !result.missing.isEmpty,
                               "same-exit startup error and removed reference form a hypothesis, never ready 0/0")
        let exported = result.report + result.hypotheses.map(\.report).joined()
        MaintenanceSmoke.check(!exported.contains(variable) && !exported.contains("redis-object") && !exported.contains("internal-key")
                               && !(result.facts + result.missing).joined().contains("never-emit"), "no identifiers or raw secrets in the report")
        for text in ["REDIS_URL is not set", "Error: Missing required environment variable: REDIS_URL",
                     "missing env 'REDIS_URL'", "缺少环境变量：REDIS_URL", "REDIS_URL is missing"] {
            MaintenanceSmoke.check(CrashLoopEvidence.missingVariables(in: text) == [variable], "affirmative diagnostic \(text)")
        }
        for text in ["REDIS_URL is not missing", "not missing REDIS_URL", "missing REDIS_URL_BACKUP", "REDIS_URL is configured",
                     "missing DB_HOST, REDIS_URL loaded", "example: missing REDIS_URL", "missing redis_url",
                     "missing REDIS_URL.extra", "missing REDIS_URL-OTHER", "missing REDIS_URL resolved"] {
            MaintenanceSmoke.check(!CrashLoopEvidence.missingVariables(in: text).contains(variable), "no match for \(text)")
        }
        MaintenanceSmoke.check(CrashLoopEvidence.missingVariables(in: "missing package\nmissing redis_url").isEmpty &&
                               CrashLoopEvidence.missingVariables(in: "  \(timestamp)  Missing required env redis_url") == ["redis_url"] &&
                               CrashLoopEvidence.missingVariables(in: "\t\(timestamp)  missing REDIS_URL") == [variable],
                               "bare diagnostics require uppercase identifiers, explicit env diagnostics preserve case and timestamps")
        let localSignals = CrashLoopEvidence.localLogFindings(in: """
        ERROR: dial failed: no such host internal-fixture.invalid
        ERROR: connect to internal-fixture.invalid: connection refused
        ERROR: permission denied token=never-emit
        ERROR: no space left on device
        """)
        MaintenanceSmoke.check(localSignals == [
            studioText("片段报告名称解析失败。请核对依赖地址和集群 DNS。"),
            studioText("片段报告连接失败或超时。请核对报错时间、依赖服务及其就绪端点。"),
            studioText("片段报告认证或访问失败。请核对应用身份、配置引用与依赖的访问权限。")
        ] && !localSignals.joined().contains("internal-fixture") && !localSignals.joined().contains("never-emit"),
        "local log checks report up to three useful clues without copying log text")
        let stale = try failure(restarts: 3)
        let replaced = try failure(uid: "new-pod")
        for wrong in try [revision(stale), revision(replaced), revision(original, current: false), revision(original, optional: true),
                          revision(original, imports: true), revision(original, container: "sidecar")] {
            let item = CrashLoopEvidence(exit: original, comparison: wrong, log: message)
            MaintenanceSmoke.check(item.hypotheses.isEmpty && item.correlated.isEmpty, "guard revision scope and env ambiguity")
        }
        let invalidLogs: [AILogEvidence?] = try [nil, log(stale), log(replaced), log(original, previous: false),
                                                log(original, container: "sidecar"), log(original, text: "missing REDIS_URL_BACKUP")]
        for wrong in invalidLogs {
            let item = CrashLoopEvidence(exit: original, comparison: comparison, log: wrong)
            MaintenanceSmoke.check(item.hypotheses.isEmpty && item.correlated.isEmpty, "revision alone cannot explain this exit")
        }
        let configMap = try CrashLoopEvidence(exit: original, comparison: revision(original, source: "configMapKeyRef"), log: message)
        MaintenanceSmoke.check(configMap.correlated.first?.source == "configMapKeyRef", "match direct ConfigMap references")
        for (exit, expected) in try [(failure(137), [String]()), (failure(137, reason: "OOMKilled"), ["memory"]),
                                     (failure(0), ["completed"]), (failure(status: "ImagePullBackOff"), [])] {
            let item = try CrashLoopEvidence(exit: exit, comparison: revision(exit), log: log(exit))
            MaintenanceSmoke.check(item.hypotheses.map(\.id) == expected && item.correlated.isEmpty,
                                   "ambiguous 137, OOM, normal completion and other failures keep distinct evidence")
        }
        func event(uid: String = "pod", container: String = "app", time: String? = nil) throws -> DesktopResourceRow {
            let ref = ["name": "api", "namespace": "qa", "kind": "Pod", "uid": uid, "fieldPath": "spec.containers{\(container)}"]
            let data: Object = ["metadata": ["name": "warning", "namespace": "qa"], "type": "Warning",
                                "reason": "Unhealthy", "message": "never-emit", "lastTimestamp": time ?? timestamp, "involvedObject": ref]
            guard let row = DesktopResourceRow(kind: .events, object: data) else { throw DesktopReadError("Missing event fixture") }
            return row.sharedSummary
        }
        let unrelated = try [event(uid: "different"), event(container: "sidecar"), event(time: "2026-11-30T23:00:00Z")]
        let ignored = CrashLoopEvidence(exit: original, comparison: nil, log: nil, events: unrelated)
        let related = try CrashLoopEvidence(exit: original, comparison: nil, log: nil, events: unrelated + [event()])
        MaintenanceSmoke.check(!ignored.facts.contains { $0.hasPrefix("E2") } && related.facts.contains { $0.hasPrefix("E2") } &&
                               related.hypotheses.isEmpty, "same UID, field and time window only, no inferred probe causality")
        print("PASS CrashLoopBackOff evidence correlation, conflicting exits, log semantics, warning scope and private reports")
    }
}
