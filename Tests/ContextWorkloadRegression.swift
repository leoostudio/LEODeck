import Foundation

@MainActor
enum ContextWorkloadRegression {
    static func run() throws {
        func row(_ kind: DesktopResourceKind, _ name: String, spec: [String: Any] = [:],
                 status: [String: Any] = [:]) throws -> DesktopResourceRow {
            let object: [String: Any] = ["metadata": ["name": name, "namespace": "qa", "uid": name],
                                         "spec": spec, "status": status]
            guard let result = DesktopResourceRow(kind: kind, object: object) else { throw DesktopReadError(name) }
            return result
        }
        let pending = try row(.pods, "api-0", status: ["phase": "Pending"])
        let pod = try row(.pods, "api-1", spec: ["containers": [["name": "app"], ["name": "proxy"]],
                                              "readinessGates": [["conditionType": "example.io/serving"]]],
                          status: ["phase": "Running", "conditions": [["type": "Ready", "status": "False"]]])
        guard pending.podStage == studioText("尚未调度"), pod.blockingCondition == "example.io/serving" else {
            throw DesktopReadError("Pod stage and missing readiness gate")
        }
        var one = pod, two = pending
        let set = try row(.statefulsets, "api", spec: ["podManagementPolicy": "Parallel"])
        one.controllerOwner = set.reference
        two.controllerOwner = set.reference
        guard set.eligibleChildren([one, two]).map(\.name) == ["api-0", "api-1"] else {
            throw DesktopReadError("StatefulSet visible order")
        }
        one.controllerOwner = .init(kind: .statefulsets, name: "api", namespace: "qa", uid: "changed")
        guard set.eligibleChildren([one, two]).count == 1 else { throw DesktopReadError("Recreated owner") }
        let cron = try row(.cronjobs, "sync", spec: ["timeZone": "UTC", "schedule": "* * * * *", "concurrencyPolicy": "Forbid"])
        let lines = cron.batchWindow(at: Date(timeIntervalSince1970: 120), runs: [])
        guard lines.contains(where: { $0.contains("Forbid") }), lines.contains(where: { $0.contains("60") }) else {
            throw DesktopReadError("Cron window with explicit time zone")
        }
        let job = try row(.jobs, "once", spec: ["activeDeadlineSeconds": 90])
        guard job.jobRun?.activeDeadlineSeconds == 90 else { throw DesktopReadError("Explicit deadline") }
        print("PASS Pod stage, readiness gate, StatefulSet ordering and owner identity, CronJob window and Job deadline")
    }
}
