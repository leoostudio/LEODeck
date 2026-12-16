import Foundation

@MainActor
enum HealthMonitorRegression {
    private static func pod(_ uid: String, _ state: String, restarts: Int = 0, owner: String? = nil) -> DesktopResourceRow {
        var metadata: [String: Any] = ["name": "api-" + uid, "namespace": "qa", "uid": uid]
        if let owner {
            metadata["ownerReferences"] = [["name": "api-rs", "kind": "ReplicaSet", "controller": true, "uid": owner]]
        }
        var status: [String: Any] = ["phase": state]
        if state == "CrashLoopBackOff" || state == "Running" || state == "ImagePullBackOff" {
            let ready = state == "Running"
            let activity: [String: Any] = ready ? ["running": [:]] : ["waiting": ["reason": state]]
            status = ["phase": "Running", "conditions": [["type": "Ready", "status": ready ? "True" : "False"]],
                      "containerStatuses": [["name": "api", "restartCount": restarts, "ready": ready, "state": activity]]]
        }
        if state == "Unschedulable" {
            status = ["phase": "Pending", "conditions": [["type": "PodScheduled", "status": "False", "reason": state]]]
        }
        if state == "Terminating" { metadata["deletionTimestamp"] = "2026-12-01T10:00:00Z" }
        return DesktopResourceRow(kind: .pods, object: [
            "metadata": metadata, "status": status,
            "spec": ["nodeName": "node-1", "containers": [["name": "api", "image": "private-image-marker"]]]
        ])!
    }

    private static func node(_ uid: String, _ ready: String, cordoned: Bool = false) -> DesktopResourceRow {
        DesktopResourceRow(kind: .nodes, object: [
            "metadata": ["name": "node-" + uid, "uid": uid], "spec": ["unschedulable": cordoned],
            "status": ["conditions": [["type": "Ready", "status": ready]]]
        ])!
    }

    static func run(in root: URL) throws {
        let now = Date.now
        let context = KubernetesContext(name: "sensitive-name", context: .init(cluster: "prod", user: "test", namespace: "qa"))
        let connection = KubernetesConnection(context: context, executable: "/usr/bin/false", environment: ["TOKEN": "not-recorded"])
        let qa = KubernetesLookupScope(connection: connection, namespace: "qa")
        let ops = KubernetesLookupScope(connection: connection, namespace: "ops")
        let directory = root.appendingPathComponent("monitor-test")
        let monitor = HealthMonitor(directory: directory)
        var settings = HealthSettings()
        MaintenanceSmoke.check(!monitor.settings.background && !monitor.settings.notify, "monitoring opt-in")
        settings.background = true
        settings.notify = true
        settings.recovery = true
        var messages: [(String, String)] = []
        monitor.deliver = { messages.append(($0 + $1, $2)) }
        monitor.settings = settings
        monitor.configure(scope: qa, visible: false)
        defer { monitor.shutdown() }
        let initial = now.addingTimeInterval(-65)
        let failing = [pod("1", "CrashLoopBackOff", owner: "owner"), pod("2", "CrashLoopBackOff", owner: "owner")]
        let mixed = [pod("3", "Running"), pod("4", "Pending"), pod("5", "Succeeded"), pod("6", "Terminating")]
        let base = HealthAnalysis(rows: failing + mixed, kind: .pods, date: initial)
        monitor.accept(base, kind: .pods, at: initial)
        monitor.accept(HealthAnalysis(rows: [node("1", "False"), node("2", "True", cordoned: true)],
                                      kind: .nodes, date: initial), kind: .nodes, at: initial)
        MaintenanceSmoke.check(monitor.pods.total == 4 && monitor.pods.ready == 1 && monitor.pods.failures == 2
            && monitor.pods.waiting == 1 && monitor.pods.completed == 1 && monitor.pods.terminating == 1,
            "finished and terminating Pods are not active, Running unready is not ready")
        MaintenanceSmoke.check(monitor.issues.count == 2 && monitor.alerts.isEmpty && messages.isEmpty
            && monitor.nodes.cordoned == 1 && monitor.nodes.affectedPods == 4, "grouped pending issues and node association")
        monitor.evaluate(at: now)
        monitor.evaluate(at: now)
        let podAlert = monitor.alerts.first { $0.resource.kind == .pods }!
        MaintenanceSmoke.check(podAlert.members.count == 2 && monitor.badge.count == 2 && messages.count == 2
            && messages.allSatisfy { !$0.0.contains("sensitive-name") && !$0.0.contains("api-") && monitor.matchesNotification($0.1) },
            "thresholds, controller grouping, redaction, dedup and notification destination")
        monitor.mute(podAlert, until: .distantFuture)
        MaintenanceSmoke.check(monitor.badge.count == 1 && monitor.muted.count == 1, "muted problems stay visible")
        monitor.unmute(podAlert)
        MaintenanceSmoke.check(monitor.alerts.count == 2 && messages.count == 2, "unmute does not duplicate notification")
        let healthy = [pod("1", "Running", owner: "owner"), pod("2", "Running", owner: "owner")]
        monitor.accept(HealthAnalysis(rows: healthy, kind: .pods, date: now), kind: .pods, at: now)
        MaintenanceSmoke.check(monitor.recovered.count == 1 && messages.count == 3 && monitor.podHistory.count == 2,
                               "confirmed recovery recorded and notified")
        let scopedID = messages.last!.1
        monitor.configure(scope: ops, visible: false)
        MaintenanceSmoke.check(monitor.podHistory.isEmpty && monitor.recovered.isEmpty && monitor.nodes.available
            && monitor.nodes.affectedPods == 0 && !monitor.matchesNotification(scopedID), "switch keeps node scope only")
        monitor.configure(scope: qa, visible: false)
        monitor.accept(HealthAnalysis(rows: healthy, kind: .pods, date: now), kind: .pods, at: now)
        monitor.feed.receive?(connection, .all, .nodes, .failure(DesktopWatchFailure.accessDenied(.forbidden, "secret")), now)
        MaintenanceSmoke.check(monitor.pods.available && !monitor.nodes.available && monitor.badge.incomplete
            && monitor.nodes.error?.contains("secret") == false && messages.count == 3, "permission failure is not recovery")
        monitor.configure(scope: qa, visible: false, sleeping: true)
        MaintenanceSmoke.check(!monitor.pods.available && monitor.badge.count == 0, "sleep invalidates live data")
        monitor.shutdown()

        let storage = HealthStore(directory: directory)
        let key = HealthHistory.key(for: qa, nodes: false)
        let archived = storage.load(HealthHistory.self, named: "History.plist")
        MaintenanceSmoke.check(archived?.resolutions(for: key, namespace: "qa").count == 1
            && archived?.samples(for: key).count == 2, "history persisted and minute buckets coalesced")
        let raw = try Data(contentsOf: directory.appendingPathComponent("Monitoring/History.plist"))
        MaintenanceSmoke.check(["private-image-marker", "not-recorded", "sensitive-name"].allSatisfy {
            raw.range(of: Data($0.utf8)) == nil
        }, "no raw kubeconfig or Pod specs in history")
        let restored = HealthMonitor(directory: directory)
        MaintenanceSmoke.check(restored.settings == settings, "monitor settings survive launch")
        restored.configure(scope: qa, visible: true)
        restored.deliver = { _, _, _ in }
        let early = HealthAnalysis(rows: failing, kind: .pods, date: now)
        let cleared = HealthAnalysis(rows: healthy, kind: .pods, date: now)
        restored.accept(early, kind: .pods, at: now)
        restored.mute(restored.issues[0], until: .distantFuture)
        restored.accept(cleared, kind: .pods, at: now)
        restored.accept(early, kind: .pods, at: now)
        MaintenanceSmoke.check(restored.issues.first?.mutedUntil == nil, "pre-threshold silence ends on recovery")
        let until = now.addingTimeInterval(600)
        restored.mute(restored.issues[0], until: until)
        restored.evaluate(at: now.addingTimeInterval(61))
        restored.accept(cleared, kind: .pods, at: now.addingTimeInterval(62))
        restored.accept(early, kind: .pods, at: now.addingTimeInterval(63))
        MaintenanceSmoke.check(restored.issues.first?.mutedUntil == until, "timed silence survives a recurrence")
        restored.clearHistory()
        restored.shutdown()
        MaintenanceSmoke.check(storage.load(HealthHistory.self, named: "History.plist")?.samples(for: key).isEmpty == true,
                               "clear persisted history")
        var tracker = HealthTracker()
        func observe(_ rows: [DesktopResourceRow], after seconds: Double) -> [HealthAlert] {
            let date = now.addingTimeInterval(seconds)
            tracker.accept(HealthAnalysis(rows: rows, kind: .pods, date: date), at: date)
            return tracker.evaluate(settings, at: date)
        }
        _ = observe([pod("1", "Running", restarts: 14)], after: 0)
        _ = observe([pod("1", "Running", restarts: 17)], after: 30)
        MaintenanceSmoke.check(tracker.fired.count == 1 && tracker.analysis.summary.restarts == 3, "counter increments, not lifetime totals")
        _ = observe([pod("1", "Running", restarts: 17)], after: 650)
        MaintenanceSmoke.check(tracker.fired.isEmpty && tracker.analysis.summary.restarts == 3, "rolling ten minute threshold")
        _ = observe([pod("2", "Running", restarts: 101)], after: 660)
        MaintenanceSmoke.check(tracker.analysis.summary.restarts == 3, "replacement UID does not inherit restart count")
        _ = observe([pod("2", "ImagePullBackOff"), pod("4", "Unschedulable")], after: 700)
        _ = observe([pod("2", "ImagePullBackOff"), pod("4", "Unschedulable")], after: 820)
        MaintenanceSmoke.check(tracker.fired.count == 2, "image and scheduling rules")
        MaintenanceSmoke.check(observe([], after: 825).isEmpty, "disappearance cannot imply recovery")
        var slow = HealthTracker()
        var economy = settings
        economy.economy = true
        slow.accept(early, at: now)
        _ = slow.evaluate(economy, at: now.addingTimeInterval(65))
        MaintenanceSmoke.check(slow.fired.isEmpty, "economy mode never alerts on an unconfirmed duration")
        let second = now.addingTimeInterval(120)
        slow.accept(HealthAnalysis(rows: failing, kind: .pods, date: second), at: second)
        _ = slow.evaluate(economy, at: second)
        MaintenanceSmoke.check(slow.fired.count == 1, "next economy sample confirms a persistent failure")
        var combined = HealthTracker()
        var snapshot = HealthAnalysis(rows: [pod("1", "Running")], kind: .pods, date: now)
        let extra = HealthAnalysis.Counter(podUID: "1", container: "sidecar")
        snapshot.counters[extra] = 0
        combined.accept(snapshot, at: now)
        snapshot.counters[extra] = 2
        snapshot.counters[.init(podUID: "1", container: "api")] = 1
        combined.accept(snapshot, at: now)
        _ = combined.evaluate(settings, at: now)
        MaintenanceSmoke.check(combined.fired.count == 1 && combined.issues.values.first?.alert.members.count == 1,
                               "one Pod restart threshold includes all its containers")
        print("PASS monitoring health, thresholds, mute, history, notification privacy, restart deltas and scope isolation")
    }
}
