import Foundation

@MainActor
enum AIAutoInspectionRegression {
    static func run() throws {
        try permissions()
        try schedule()
        print("PASS AI inspection opt-in, provider isolation, shared cadence and alert recovery")
    }

    private static func permissions() throws {
        let suite = "test.autoInspection." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = AIProviderConfiguration.cli(try .init(executablePath: "/usr/bin/true", arguments: []))
        let changed = AIProviderConfiguration.cli(try .init(executablePath: "/usr/bin/true", arguments: ["--other"]))
        let remote = AIProviderConfiguration.api(try .init(address: "https://model.example.invalid/v1/chat/completions", model: "fixture"))
        func allows(_ provider: AIProviderConfiguration) -> Bool {
            AIAutoInspection.allowsOffline(provider, defaults: defaults)
        }
        try check(!defaults.bool(forKey: AIAutoInspection.enabledKey) && !allows(local), "disabled by default")
        defaults.set(true, forKey: AIAutoInspection.enabledKey)
        try check(!allows(local), "local inspection alone must not run a model")
        defaults.set(try AIConnectionIdentity(local).digest, forKey: AIAutoInspection.offlineKey)
        try check(allows(local) && !allows(changed), "bind approval to the exact CLI configuration")
        defaults.set(false, forKey: AIAutoInspection.enabledKey)
        try check(!allows(local), "disabling inspection revokes automatic calls")
        defaults.set(true, forKey: AIAutoInspection.enabledKey)
        defaults.set(try AIConnectionIdentity(remote).digest, forKey: AIAutoInspection.offlineKey)
        try check(!allows(remote), "never use an API even with a matching stored identity")
    }

    private static func schedule() throws {
        let env = DesktopContextKey(kubeconfig: "fixture", context: "one", cluster: "test",
                                    user: "reader", definitionSources: nil, preferenceTarget: nil)
        let scope = AIInspectionSchedule.Scope(environment: env, namespace: .named("default"))
        let other = AIInspectionSchedule.Scope(environment: env, namespace: .named("other"))
        let start = ContinuousClock.now
        var history = AIInspectionSchedule()
        try check(history.reserve(scope, now: start) == .zero, "first inspection")
        try check(history.reserve(scope, now: start.advanced(by: .seconds(1))) == .seconds(299),
                  "second window shares the read budget")
        try check(history.reserve(other, now: start) == .zero, "namespace isolation")
        try check(history.reserve(scope, now: start.advanced(by: .seconds(300))) == .zero,
                  "resume at the next interval")

        let now = Date()
        var summary = AIClusterSummary()
        summary.capturedAt = now
        summary.evidence = [.init(id: "S1", kind: .status, title: "Status", text: "fixture")]
        summary.alerts = ["pods=1", "jobs=1"]
        summary.categories = [.pods, .jobs]
        var posted = [String]()
        func publish(_ value: String) -> Bool { posted.append(value); return true }
        history.accept(summary, in: scope, now: now.addingTimeInterval(30), publish: publish)
        try check(posted.isEmpty, "ignore stale summaries")
        history.accept(summary, in: scope, now: now) { _ in false }
        history.accept(summary, in: scope, now: now, publish: publish)
        try check(posted.count == 1 && posted[0].contains("Pod") && posted[0].contains("Job"),
                  "retry when capacity returns and explain affected resource types")
        summary.alerts.reverse()
        history.accept(summary, in: scope, now: now, publish: publish)
        history.accept(summary, in: other, now: now, publish: publish)
        try check(posted.count == 2, "suppress repeated alerts only in the same scope")
        var clear = summary
        clear.alerts = []
        clear.notices = ["missing inventory"]
        history.accept(clear, in: scope, now: now, publish: publish)
        history.accept(summary, in: scope, now: now, publish: publish)
        try check(posted.count == 2, "partial inventory cannot confirm recovery")
        clear.notices = []
        history.accept(clear, in: scope, now: now, publish: publish)
        history.accept(summary, in: scope, now: now, publish: publish)
        summary.alerts = ["pods=2"]
        summary.categories = [.pods]
        summary.stamps = [DesktopInventoryAccess().stamp(for: .list(.pods, namespace: scope.namespace))]
        history.accept(summary, in: scope, now: now, publish: publish)
        try check(posted.count == 4, "report recurrence after recovery and a changed alert")
        summary.targets = [.init(kind: .pods, name: "new", namespace: "default", uid: "replacement")]
        history.accept(summary, in: scope, now: now, publish: publish)
        try check(posted.count == 5, "same count with a new affected resource")
        clear.stamps = summary.stamps
        clear.notices = ["metrics unavailable"]
        history.accept(clear, in: scope, now: now, publish: publish)
        history.accept(summary, in: scope, now: now, publish: publish)
        try check(posted.count == 6, "missing unrelated metrics do not suppress a later recurrence")
    }

    private static func check(_ condition: Bool, _ label: String) throws {
        if !condition { throw DesktopReadError("AI inspection regression: " + label) }
    }
}
