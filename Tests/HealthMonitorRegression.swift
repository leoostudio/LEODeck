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

    private static func node(_ uid: String, _ ready: String, cordoned: Bool = false,
                             conditions: [String] = []) -> DesktopResourceRow {
        let reported = [["type": "Ready", "status": ready]] + conditions.map { ["type": $0, "status": "True"] }
        return DesktopResourceRow(kind: .nodes, object: [
            "metadata": ["name": "node-" + uid, "uid": uid], "spec": ["unschedulable": cordoned],
            "status": ["conditions": reported]
        ])!
    }

    private static func verifyTriage(at now: Date) {
        func failingPod(_ uid: String, container: String, restarts: Int, memory: Bool = false, failed: Bool = false) -> DesktopResourceRow {
            let terminated: [String: Any] = ["reason": memory ? "OOMKilled" : "Error", "exitCode": 137]
            let state: [String: Any] = failed ? ["terminated": terminated] : ["waiting": ["reason": "CrashLoopBackOff"]]
            var blocked: [String: Any] = ["name": container, "restartCount": restarts, "ready": false, "state": state]
            if restarts > 0 { blocked["lastState"] = ["terminated": terminated] }
            let other: [String: Any] = ["name": "proxy", "restartCount": 15, "ready": true, "state": ["running": [:]]]
            return DesktopResourceRow(kind: .pods, object: [
                "metadata": ["name": "api-" + uid, "namespace": "qa", "uid": uid,
                             "ownerReferences": [["name": "api-rs", "kind": "ReplicaSet", "controller": true, "uid": "owner"]]],
                "spec": ["containers": [["name": "proxy"], ["name": container]]],
                "status": ["phase": failed ? "Failed" : "Running", "containerStatuses": [other, blocked]]
            ])!
        }
        let first = failingPod("a", container: "backend", restarts: 2, memory: true)
        let second = failingPod("b", container: "worker", restarts: 0)
        let analysis = HealthAnalysis(rows: [first, second], kind: .pods, date: now)
        let group = analysis.findings.values.first?.alert
        let replacement = DesktopResourceReference(kind: .pods, name: first.name, namespace: "qa", uid: "replacement")
        MaintenanceSmoke.check(analysis.findings.count == 1 && group?.triage == .crash
            && group?.logContainer(for: first.reference, previous: true) == "backend"
            && group?.isMemoryFailure(for: first.reference) == true
            && group?.logContainer(for: second.reference, previous: false) == "worker"
            && group?.logContainer(for: second.reference, previous: true) == nil
            && group?.isMemoryFailure(for: second.reference) == false
            && group?.logContainer(for: replacement, previous: false) == nil,
            "grouped failures keep restart evidence and OOM hints bound to each exact Pod instance")
        if let group {
            MaintenanceSmoke.check(MenuHealthCheck.checks(for: group, member: first.reference).prefix(2) == [.resource, .previousLog]
                && MenuHealthCheck.checks(for: group, member: second.reference).prefix(2) == [.events, .currentLog]
                && MenuHealthCheck.checks(for: group, member: replacement).isEmpty,
                "memory pressure, crashes without previous logs and UID replacement offer different checks")
        }
        let failed = failingPod("c", container: "job", restarts: 0, memory: true, failed: true)
        let terminal = HealthAnalysis(rows: [failed], kind: .pods, date: now).findings.values.first?.alert
        MaintenanceSmoke.check(terminal?.isMemoryFailure(for: failed.reference) == true
            && terminal?.logContainer(for: failed.reference, previous: false) == "job"
            && terminal?.logContainer(for: failed.reference, previous: true) == nil,
            "a failed Pod can have an OOM termination with no previous instance")
        let rows = [pod("1", "ImagePullBackOff"), pod("2", "Unschedulable"), pod("3", "Pending"), pod("4", "Unknown")]
        let pods = HealthAnalysis(rows: rows, kind: .pods, date: now)
        let issues = Dictionary(uniqueKeysWithValues: pods.findings.values.map { ($0.alert.resource.name, $0.alert) })
        MaintenanceSmoke.check(pods.summary.waiting == 1 && issues.count == 3 && issues["api-1"]?.triage == .image
            && issues["api-2"]?.triage == .scheduling && issues["api-4"]?.triage == .readiness
            && issues.values.allSatisfy { $0.logTargets.isEmpty },
            "unknown, image failures and blocked scheduling do not invent a log target or flag ordinary Pending Pods")
        MaintenanceSmoke.check(["api-1","api-2"].allSatisfy { name in
            guard let item = issues[name] else { return false }
            return MenuHealthCheck.checks(for: item, member: item.resource) == [.events, .resource]
        }, "image and scheduling failures lead to scoped events, without suggesting logs")
        print("PASS per-replica triage, blocking container log targets, OOM evidence and scheduling")
    }

    private static func verifyCorrelation(in directory: URL, scope: KubernetesLookupScope) {
        let monitor = HealthMonitor(directory: directory)
        defer { monitor.shutdown() }
        monitor.configure(scope: scope, visible: true)
        let now = Date.now
        let first = pod("one", "CrashLoopBackOff", owner: "owner")
        let second = pod("two", "CrashLoopBackOff", owner: "owner")
        let healthy = pod("healthy", "Running")
        let failingNodes = [node("1", "False"), node("2", "True", conditions: ["MemoryPressure"])]
        monitor.accept(HealthAnalysis(rows: failingNodes, kind: .nodes, date: now), kind: .nodes, at: now)
        func issue(_ name: String) -> HealthAlert? {
            monitor.issues.first { $0.resource.kind == .nodes && $0.resource.name == name }
        }
        var snapshot = HealthAnalysis(rows: [first, second, healthy], kind: .pods, date: now)
        monitor.accept(snapshot, kind: .pods, at: now)
        MaintenanceSmoke.check(issue("node-1")?.affectedPods == [first.reference, second.reference]
            && issue("node-1")?.relatedPods.count == 3 && issue("node-2")?.affectedPods.isEmpty == true,
            "count unhealthy replicas individually and preserve all co-located Pods")
        guard let group = monitor.issues.first(where: { $0.resource.kind == .pods }) else {
            MaintenanceSmoke.check(false, "missing Pod issue for node correlation")
            return
        }
        monitor.mute(group, until: .distantFuture)
        let replacement = DesktopResourceReference(kind: .pods, name: first.name, namespace: "qa", uid: "replacement")
        let unknown = DesktopResourceReference(kind: .pods, name: "unknown", namespace: "qa", uid: nil)
        let other = DesktopResourceReference(kind: .pods, name: first.name, namespace: "ops", uid: "foreign")
        snapshot.findings[group.id]?.alert.members += [first.reference, unknown, other]
        snapshot.podsByNode = ["node-1": [first.reference, first.reference, unknown, other, healthy.reference],
                               "node-2": [replacement, second.reference]]
        monitor.accept(snapshot, kind: .pods, at: now)
        MaintenanceSmoke.check(monitor.muted.count == 1 && issue("node-1")?.affectedPods == [first.reference]
            && issue("node-2")?.affectedPods == [second.reference],
            "muted replicas correlate by exact identity and binding without duplicate, missing UID or foreign matches")
        monitor.feed.receive?(scope.connection, .named(scope.namespace), .pods,
                             .failure(DesktopWatchFailure.accessDenied(.forbidden, "denied")), now)
        MaintenanceSmoke.check(monitor.nodes.available && monitor.incidents(for: .nodes).count == 2
            && monitor.incidents(for: .nodes).allSatisfy { $0.affectedPods.isEmpty && $0.relatedPods.isEmpty },
            "revoked Pod access clears node correlations while retaining authorized node issues")
        monitor.accept(snapshot, kind: .pods, at: now)
        monitor.configure(scope: .init(connection: scope.connection, namespace: "ops"), visible: true)
        MaintenanceSmoke.check(monitor.nodes.available && issue("node-1")?.affectedPods.isEmpty == true,
                               "a namespace switch removes previously correlated Pods")
        monitor.configure(scope: scope, visible: true)
        func restarts(_ a: Int, _ b: Int, after seconds: TimeInterval) {
            let sample = now.addingTimeInterval(seconds)
            let rows = [first, pod("a", "Running", restarts: a, owner: "rs"), pod("b", "Running", restarts: b, owner: "rs")]
            monitor.accept(HealthAnalysis(rows: rows, kind: .pods, date: sample), kind: .pods, at: sample)
        }
        restarts(0, 0, after: 0)
        restarts(3, 0, after: 1)
        restarts(3, 3, after: 15)
        for seconds in stride(from: 75, through: 555, by: 60) { restarts(3, 3, after: Double(seconds)) }
        restarts(3, 3, after: 580)
        let refreshed = now.addingTimeInterval(580)
        monitor.accept(HealthAnalysis(rows: failingNodes, kind: .nodes, date: refreshed), kind: .nodes, at: refreshed)
        MaintenanceSmoke.check(issue("node-1")?.affectedPods.count == 3, "join both restart group members")
        monitor.evaluate(at: now.addingTimeInterval(601))
        MaintenanceSmoke.check(issue("node-1")?.affectedPods.map(\.name) == [first.name, "api-b"],
                               "a timer tick drops one expired replica from a still-active restart group")
        monitor.evaluate(at: now.addingTimeInterval(615))
        MaintenanceSmoke.check(issue("node-1")?.affectedPods == [first.reference],
                               "a timer tick drops an expired restart group without disturbing other issues")
        print("PASS exact scoped node correlation, grouped replica placement, muting and access isolation")
    }

    private static func verifyRestartWindow(in directory: URL, scope: KubernetesLookupScope) {
        let monitor = HealthMonitor(directory: directory)
        defer { monitor.shutdown() }
        let now = Date.now
        func observe(_ count: Int, secondsAgo: Double) {
            let date = now.addingTimeInterval(-secondsAgo)
            let row = pod("restarts", "Running", restarts: count)
            monitor.accept(HealthAnalysis(rows: [row], kind: .pods, date: date), kind: .pods, at: date)
        }
        monitor.configure(scope: scope, visible: true)
        observe(2, secondsAgo: 3750)
        observe(5, secondsAgo: 3720)
        monitor.configure(scope: scope, visible: false)
        monitor.configure(scope: scope, visible: true)
        observe(9, secondsAgo: 40)
        observe(11, secondsAgo: 20)
        MaintenanceSmoke.check(monitor.pods.restarts == 2, "exclude old samples and increments during a collection gap")
        monitor.configure(scope: scope, visible: false)
        monitor.configure(scope: scope, visible: true)
        observe(14, secondsAgo: 5)
        MaintenanceSmoke.check(monitor.pods.restarts == 2, "reopening a dashboard preserves observed hourly deltas")
        observe(15, secondsAgo: 0)
        MaintenanceSmoke.check(monitor.pods.restarts == 3, "new deltas add to the previous session exactly once")
        monitor.configure(scope: .init(connection: scope.connection, namespace: "ops"), visible: true)
        monitor.accept(HealthAnalysis(rows: [], kind: .pods, date: now), kind: .pods, at: now)
        MaintenanceSmoke.check(monitor.pods.restarts == 0, "a namespace cannot inherit another namespace's restart history")
    }

    private static func verifyTrendBoundaries() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var history = HealthHistory()
        func append(_ offset: TimeInterval, ready: Int, boundary: Bool) {
            let date = start.addingTimeInterval(offset)
            let summary = HealthSummary(updatedAt: date, ready: ready, total: 4)
            _ = history.append(summary, in: "qa", restarts: 0, at: date, startsSegment: boundary)
        }
        append(0, ready: 4, boundary: true)
        append(120, ready: 4, boundary: false)
        append(180, ready: 4, boundary: false)
        append(190, ready: 4, boundary: true)
        append(200, ready: 2, boundary: false)
        append(90, ready: 3, boundary: false)
        let data = try PropertyListEncoder().encode(history)
        let samples = try PropertyListDecoder().decode(HealthHistory.self, from: data).samples(for: "qa")
        MaintenanceSmoke.check(samples.count == 3 && samples[2].ready == 2
            && samples[1].joins(samples[0], fallbackGap: 100) && !samples[2].joins(samples[1], fallbackGap: 180),
            "economy intervals and mid-minute interruptions survive mode changes, older Watch baselines and persistence")
        let legacy = HealthSample(date: start.addingTimeInterval(120), ready: 1, total: 1, failures: 0, restarts: 0)
        let original = try PropertyListEncoder().encode(legacy)
        let decoded = try PropertyListDecoder().decode(HealthSample.self, from: original)
        MaintenanceSmoke.check(!decoded.joins(samples[0], fallbackGap: 100) && decoded.joins(samples[0], fallbackGap: 180),
                               "legacy history without collection boundaries retains its time gap fallback")
    }

    private static func verifyCoverage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sample(_ secondsAgo: Int, _ boundary: Bool? = nil) -> HealthSample {
            HealthSample(date: now.addingTimeInterval(-Double(secondsAgo)), ready: 1, total: 1,
                         failures: 0, restarts: 0, startsSegment: boundary)
        }
        func coverage(_ samples: [HealthSample], hours: Int = 1) -> HealthCoverage {
            HealthCoverage(samples: samples, hours: hours, now: now, fallbackGap: 100)
        }
        let empty = coverage([])
        let single = coverage([sample(120, true)])
        MaintenanceSmoke.check(empty.covered == 0 && empty.count == 0 && empty.gaps == 0
            && single.covered == 0 && single.count == 1 && single.gaps == 0,
            "one isolated observation cannot establish monitoring duration or an interruption")
        let clipped = coverage([sample(3630), sample(3570), sample(3510), sample(-60)])
        MaintenanceSmoke.check(clipped.covered == 90 && clipped.count == 2 && clipped.gaps == 0,
            "clip the crossing interval, ignore future timestamps and never extend the last observation to now")
        let broken = coverage([sample(4000), sample(3600, true), sample(3480, false),
                               sample(3420, true), sample(3300), sample(3240)])
        MaintenanceSmoke.check(broken.covered == 180 && broken.count == 5 && broken.gaps == 2,
            "ignore a boundary at the window start, honor economy and explicit interruptions, and detect legacy gaps")
        let reversed = coverage([sample(360), sample(300), sample(180), sample(240), sample(120), sample(120), sample(60)])
        MaintenanceSmoke.check(reversed.covered == 120 && reversed.gaps == 0 && reversed.count == 5,
            "do not join across out-of-order timestamps or double-count duplicate samples")
        let day = coverage((0...1440).reversed().map { sample($0 * 60) }, hours: 24)
        MaintenanceSmoke.check(day.covered == 86_400 && day.gaps == 0 && day.count == 1441,
            "full daily coverage includes both endpoints")
        print("PASS sample coverage, clipped intervals, session gaps, legacy fallback and clock changes")
    }

    static func run(in root: URL) throws {
        verifyCoverage()
        try verifyTrendBoundaries()
        let now = Date.now
        verifyTriage(at: now)
        let context = KubernetesContext(name: "sensitive-name", context: .init(cluster: "prod", user: "test", namespace: "qa"))
        let connection = KubernetesConnection(context: context, executable: "/usr/bin/false", environment: ["TOKEN": "not-recorded"])
        let qa = KubernetesLookupScope(connection: connection, namespace: "qa")
        let ops = KubernetesLookupScope(connection: connection, namespace: "ops")
        try verifyLifecycle(in: root.appendingPathComponent("lifecycle"), scope: qa)
        verifyRestartWindow(in: root.appendingPathComponent("restart-window"), scope: qa)
        verifyCorrelation(in: root.appendingPathComponent("correlation"), scope: qa)
        let conditions = HealthAnalysis(rows: [
            node("network", "True", conditions: ["NetworkUnavailable"]),
            node("pressure", "True", conditions: ["MemoryPressure", "DiskPressure"])
        ], kind: .nodes, date: now)
        MaintenanceSmoke.check(conditions.summary.pressure == 1 && conditions.summary.ready == 2
            && conditions.findings.values.contains { $0.alert.reason == "NetworkUnavailable" && $0.alert.triage == .network }
            && conditions.findings.values.contains { $0.alert.triage == .pressure },
            "pressure counts distinct affected nodes, and network outages remain visible as separate issues")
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
        MaintenanceSmoke.check(monitor.issues.count == 2 && monitor.observing == monitor.issues && monitor.alerts.isEmpty && messages.isEmpty
            && monitor.nodes.cordoned == 1 && monitor.nodes.affectedPods == 4, "grouped pending issues and node association")
        monitor.evaluate(at: now)
        monitor.evaluate(at: now)
        let podAlert = monitor.alerts.first { $0.resource.kind == .pods }!
        MaintenanceSmoke.check(monitor.incidents(for: .pods) == [podAlert] && monitor.incidents(for: .nodes).count == 1,
                               "trend markers stay within the selected resource type")
        MaintenanceSmoke.check(podAlert.members.count == 2 && podAlert.displayName == "api-rs"
            && monitor.alerts.contains { $0.triage == .node }
            && monitor.observing.isEmpty && monitor.badge.count == 2 && messages.count == 2
            && messages.allSatisfy { !$0.0.contains("sensitive-name") && !$0.0.contains("api-") && monitor.matchesNotification($0.1) },
            "thresholds, controller grouping, redaction, dedup and notification destination")
        monitor.mute(podAlert, until: .distantFuture)
        MaintenanceSmoke.check(monitor.badge.count == 1 && monitor.muted.count == 1
            && monitor.issues.map(\.stage) == [.active, .muted], "active alerts precede muted groups")
        monitor.unmute(podAlert)
        MaintenanceSmoke.check(monitor.alerts.count == 2 && messages.count == 2, "unmute does not duplicate notification")
        let healthy = [pod("1", "Running", owner: "owner"), pod("2", "Running", owner: "owner")]
        monitor.accept(HealthAnalysis(rows: healthy, kind: .pods, date: now), kind: .pods, at: now)
        MaintenanceSmoke.check(monitor.recovered.count == 1 && messages.count == 3 && monitor.podHistory.count == 2
            && monitor.incidents(for: .pods) == monitor.recovered && monitor.recovered[0].since == podAlert.since
            && MenuHealthCheck.checks(for: monitor.recovered[0], member: podAlert.resource).isEmpty
            && monitor.recovered[0].triage == nil && monitor.recovered[0].logTargets.isEmpty,
                               "confirmed recovery recorded and notified")
        let scopedID = messages.last!.1
        monitor.configure(scope: ops, visible: false)
        MaintenanceSmoke.check(monitor.podHistory.isEmpty && monitor.recovered.isEmpty && monitor.nodes.available
            && monitor.incidents(for: .pods).isEmpty && monitor.incidents(for: .nodes).count == 1
            && monitor.nodes.affectedPods == 0 && !monitor.matchesNotification(scopedID), "switch keeps node scope only")
        monitor.configure(scope: qa, visible: false)
        MaintenanceSmoke.check(monitor.recovered.isEmpty && monitor.podHistory.isEmpty,
                               "a previous namespace needs a fresh authorized snapshot before showing its history")
        monitor.accept(HealthAnalysis(rows: healthy, kind: .pods, date: now), kind: .pods, at: now)
        monitor.feed.receive?(connection, .all, .nodes, .failure(DesktopWatchFailure.accessDenied(.forbidden, "secret")), now)
        MaintenanceSmoke.check(monitor.pods.available && !monitor.nodes.available && monitor.badge.incomplete
            && monitor.recovered.map(\.stage) == [.recovered] && monitor.nodeHistory.isEmpty
            && monitor.nodes.error?.contains("secret") == false && messages.count == 3, "permission failure is not recovery")
        monitor.feed.receive?(connection, .named("qa"), .pods, .failure(DesktopWatchFailure.accessDenied(.forbidden, "secret")), now)
        MaintenanceSmoke.check(monitor.recovered.isEmpty && monitor.podHistory.isEmpty && monitor.issues.isEmpty
            && monitor.incidents(for: .pods).isEmpty && monitor.incidents(for: .nodes).isEmpty,
                               "revoked access immediately hides cached recoveries, trends and actions")
        var otherIdentity = connection
        otherIdentity.environmentOverrides.variables["AWS_PROFILE"] = "other"
        monitor.configure(scope: .init(connection: otherIdentity, namespace: "qa"), visible: false)
        monitor.accept(HealthAnalysis(rows: healthy, kind: .pods, date: now), kind: .pods, at: now)
        monitor.feed.receive?(connection, .named("qa"), .pods, .failure(DesktopWatchFailure.accessDenied(.forbidden, "late")), now)
        MaintenanceSmoke.check(monitor.pods.available && monitor.recovered.isEmpty && monitor.podHistory.count == 1
            && !monitor.matchesNotification(scopedID), "a different profile isolates history, notifications and late feed errors")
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
        func acceptPods(_ rows: [DesktopResourceRow], after seconds: TimeInterval) {
            let sample = now.addingTimeInterval(seconds)
            restored.accept(HealthAnalysis(rows: rows, kind: .pods, date: sample), kind: .pods, at: sample)
        }
        restored.accept(early, kind: .pods, at: now)
        let previousEpisode = restored.issues[0]
        restored.mute(previousEpisode, until: .distantFuture)
        MaintenanceSmoke.check(restored.muted.count == 1 && restored.observing.isEmpty && restored.alerts.isEmpty,
                               "pre-threshold silence appears only in the muted group")
        acceptPods(healthy, after: 1)
        acceptPods(failing, after: 2)
        restored.mute(previousEpisode, until: .distantFuture)
        MaintenanceSmoke.check(restored.issues.first?.mutedUntil == nil, "pre-threshold silence ends on recovery")
        let until = now.addingTimeInterval(140)
        restored.mute(restored.issues[0], until: until)
        let previousMute = restored.muted[0]
        restored.evaluate(at: now.addingTimeInterval(62))
        acceptPods(healthy, after: 63)
        acceptPods(failing, after: 64)
        restored.unmute(previousMute)
        MaintenanceSmoke.check(restored.muted.first?.mutedUntil == until, "an earlier row cannot unmute a recurrence")
        restored.evaluate(at: until)
        MaintenanceSmoke.check(restored.muted.isEmpty && restored.alerts.count == 1 && restored.badge.count == 1,
                               "a timed mute expires into the active group without a new network read")
        restored.clearHistory()
        restored.configure(scope: ops, visible: true)
        restored.configure(scope: qa, visible: true)
        let many = HealthAnalysis(rows: (1...6).map { pod("\($0)", "CrashLoopBackOff") }, kind: .pods, date: initial)
        restored.accept(many, kind: .pods, at: now)
        restored.mute(restored.issues[0], until: .distantFuture)
        restored.accept(HealthAnalysis(rows: [node("3", "Unknown")], kind: .nodes, date: now), kind: .nodes, at: now)
        MaintenanceSmoke.check(restored.issues.prefix(4).allSatisfy { $0.stage == .active }
            && restored.issues == restored.alerts + restored.observing + restored.muted
            && restored.badge.count == 5 && restored.observing.count == 1 && restored.muted.count == 1,
            "the four dashboard groups are actionable first, with no hidden or double-counted issues")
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
        let repeated = combined.issues.values.first?.alert
        let member = pod("1", "Running").reference
        MaintenanceSmoke.check(combined.fired.count == 1 && repeated?.members.count == 1 && repeated?.triage == .restarts
            && repeated?.logContainer(for: member, previous: true) == "sidecar",
            "one Pod restart threshold includes all its containers and prioritizes the largest increase")
        snapshot.counters[extra] = nil
        combined.accept(snapshot, at: now)
        _ = combined.evaluate(settings, at: now)
        MaintenanceSmoke.check(combined.issues.values.first?.alert.logContainer(for: member, previous: true) == "api",
                               "restart history never sends logs to a vanished container")
        print("PASS monitoring health, thresholds, mute, history, notification privacy, restart deltas and scope isolation")
    }

    private static func verifyLifecycle(in directory: URL, scope: KubernetesLookupScope) throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func time(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }
        let broken = pod("same-uid", "CrashLoopBackOff", owner: "private-owner-marker")
        let healthy = pod("same-uid", "Running", owner: "private-owner-marker")
        var tracker = HealthTracker()
        var settings = HealthSettings()
        settings.background = true
        settings.economy = true
        @discardableResult
        func observe(_ row: DesktopResourceRow?, _ seconds: TimeInterval, until: Date? = nil) -> [HealthAlert] {
            let date = time(seconds)
            if let row { tracker.accept(HealthAnalysis(rows: [row], kind: .pods, date: date), at: date) }
            return tracker.evaluate(settings, at: date) { _ in until }
        }
        observe(broken, 0)
        observe(nil, 20, until: time(60))
        observe(nil, 70)
        let before = tracker.issues.values.first!.alert
        MaintenanceSmoke.check(before.lifecycle.map(\.kind) == [.detected, .muted, .expired]
            && before.lifecycle.last?.date == time(60), "expiry uses the real deadline and cannot fabricate an economy trigger")
        observe(broken, 120)
        observe(nil, 125, until: .distantFuture)
        observe(nil, 129, until: .distantFuture)
        observe(nil, 133)
        observe(broken, 145)
        let recovered = observe(healthy, 150)
        let timeline = recovered.first?.lifecycle ?? []
        MaintenanceSmoke.check(timeline.map(\.kind) == [.detected, .muted, .expired, .triggered, .muted, .unmuted, .recovered]
            && timeline.map(\.date) == [0, 20, 60, 120, 125, 133, 150].map(time)
            && before.episodeID != nil && recovered.first?.episodeID == before.episodeID,
            "first confirmed trigger, manual unmute, stable identity and recovery retain the actual transition times")
        var history = HealthHistory()
        history.record(recovered, in: "qa", at: time(150))
        let data = try PropertyListEncoder().encode(history)
        let roundTrip = try PropertyListDecoder().decode(HealthHistory.self, from: data)
        let restored = roundTrip.resolutions(for: "qa", namespace: "qa").first
        MaintenanceSmoke.check(restored?.lifecycle == timeline && restored?.episodeID == before.episodeID
            && data.range(of: Data("private-owner-marker".utf8)) == nil, "only minimal episode data is archived")
        let legacy: [String: Any] = ["name": broken.name, "reason": "Error", "since": base, "date": time(150), "critical": true]
        let series: [String: Any] = ["samples": [], "resolutions": [legacy], "silences": [:], "lastSeen": time(150)]
        let bytes = try PropertyListSerialization.data(fromPropertyList: ["series": ["qa": series]], format: .binary, options: 0)
        let original = try PropertyListDecoder().decode(HealthHistory.self, from: bytes)
        let old = original.resolutions(for: "qa", namespace: "qa").first
        MaintenanceSmoke.check(old?.lifecycle.map(\.kind) == [.detected, .recovered] && old?.episodeID == nil,
                               "legacy recoveries do not invent a trigger or a mute history")
        observe(broken, 160)
        observe(broken, 280, until: time(500))
        tracker.invalidate("offline", at: time(285))
        observe(broken, 300, until: time(500))
        let new = tracker.issues.values.first!.alert
        MaintenanceSmoke.check(new.lifecycle.map(\.kind) == [.detected] && new.episodeID != before.episodeID && new.stage == .muted,
                               "a reconnect does not invent a mute time or carry a trigger from an earlier episode")
        for n in 1...20 { observe(nil, 300 + Double(n), until: n.isMultiple(of: 2) ? time(500) : nil) }
        let bounded = tracker.issues.values.first!.alert.lifecycle
        MaintenanceSmoke.check(bounded.count == 9 && bounded.first?.date == time(300) && bounded.last?.date == time(320),
                               "retain the first observation and only the last eight mute transitions")
        let monitor = HealthMonitor(directory: directory)
        defer { monitor.shutdown() }
        monitor.configure(scope: scope, visible: true)
        let now = Date.now
        func sample(_ row: DesktopResourceRow, secondsAgo: TimeInterval) {
            let date = now.addingTimeInterval(-secondsAgo)
            monitor.accept(HealthAnalysis(rows: [row], kind: .pods, date: date), kind: .pods, at: date)
        }
        sample(broken, secondsAgo: 245)
        sample(broken, secondsAgo: 180)
        MaintenanceSmoke.check(monitor.alerts.count == 1, "a continuous episode reaches the configured threshold")
        sample(healthy, secondsAgo: 200)
        MaintenanceSmoke.check(monitor.alerts.count == 1 && monitor.recovered.isEmpty
            && monitor.pods.updatedAt == now.addingTimeInterval(-180),
            "a delayed healthy Watch baseline cannot rewind the live observation or invent a recovery")
        sample(broken, secondsAgo: 90)
        MaintenanceSmoke.check(monitor.observing.first?.lifecycle.map(\.kind) == [.detected] && monitor.alerts.isEmpty,
                               "a late observation resets stale alert thresholds even if the expiry timer was delayed")
        monitor.evaluate(at: now.addingTimeInterval(-25))
        sample(healthy, secondsAgo: 0)
        MaintenanceSmoke.check(monitor.recovered.isEmpty && monitor.podHistory.last?.startsSegment == true,
                               "a healthy sample beyond the freshness boundary cannot imply confirmed recovery")
        print("PASS observed alert lifecycle, mute transitions, episode identity and backward-compatible history")
    }
}
