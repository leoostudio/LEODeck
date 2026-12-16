import Foundation

@MainActor
enum HealthFeedRegression {
    static func run(in root: URL) async throws {
        let directory = root.appendingPathComponent("health-feed", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("kubectl")
        let script = #"""
        #!/bin/sh
        if [ "$1 $2" = 'config view' ]; then exec /bin/cat "$KUBECONFIG"; fi
        echo "$*" >> "${0%/*}/calls"
        case "$*" in
          *"/qa/pods?watch=true"*)
            echo '{"type":"MODIFIED","object":{"metadata":{"namespace":"qa","name":"api","uid":"new","resourceVersion":"2"},"status":{"phase":"Failed"}}}'
            echo '{"type":"DELETED","object":{"metadata":{"namespace":"qa","name":"api","uid":"old","resourceVersion":"3"}}}'
            exec /bin/sleep 10 ;;
          *"nodes?watch=true"*)
            echo '{"type":"ERROR","object":{"code":403,"reason":"Forbidden"}}' ;;
          *"/nodes"|*"get nodes -o json")
            echo '{"metadata":{"resourceVersion":"1"},"items":[{"metadata":{"name":"n1","uid":"node"}}]}' ;;
          *"/qa/pods"|*"--namespace qa get pods -o json")
            if [ -e "${0%/*}/delay" ]; then /bin/sleep 0.4; fi
            echo '{"metadata":{"resourceVersion":"1"},"items":[{"metadata":{"namespace":"qa","name":"api","uid":"old"},"status":{"phase":"Pending"}}]}' ;;
          *"/ops/pods?watch=true"*) exec /bin/sleep 10 ;;
          *"/ops/pods"|*"--namespace ops get pods -o json")
            echo '{"metadata":{"resourceVersion":"4"},"items":[{"metadata":{"namespace":"ops","name":"api","uid":"ops"}}]}' ;;
          *"/restricted/pods") echo 'Error from server (Forbidden)' >&2; exit 1 ;;
          *"/mismatch/pods") echo '{"metadata":{"resourceVersion":"4"},"items":[{"metadata":{"namespace":"ops","name":"api","uid":"ops"}}]}' ;;
          *) echo 'Unexpected fixture request' >&2; exit 1 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = directory.appendingPathComponent("kubeconfig.json")
        try JSONSerialization.data(withJSONObject: [
            "current-context": "fixture",
            "contexts": [["name": "fixture", "context": ["cluster": "fixture", "namespace": "qa", "user": "user"]]],
            "users": [["name": "user", "user": ["token": "fixture-only"]]],
            "clusters": [["name": "fixture", "cluster": ["server": "https://fixture.example.invalid"]]]
        ]).write(to: config)
        let files = EnvironmentFiles(directory: directory.appendingPathComponent("settings"))
        var preferences = Preferences()
        preferences.contextName = "fixture"
        preferences.kubectlExecutable = executable.path
        preferences.kubeconfig = config.path
        try files.save(preferences)
        let model = WorkbenchModel(files: files)
        await model.refresh()
        let desktop = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: DesktopBetaPreferences())
        defer { desktop.close() }
        desktop.synchronize(with: model)
        guard let connection = desktop.connection, let request = desktop.request,
              request.namespace == .named("qa") else { throw DesktopReadError("Missing monitoring fixture") }
        let feed = HealthFeed()
        defer { feed.configure(scope: nil, mode: .stopped) }
        func select(_ name: String, mode: HealthFeed.Mode = .standard) {
            feed.configure(scope: .init(connection: connection, namespace: name), mode: mode)
        }
        func cached(_ kind: DesktopResourceKind, namespace: String = "qa", selector: String = "") -> [String]? {
            let query = DesktopListRequest(connection: connection, namespace: kind.inventoryNamespace(.named(namespace)),
                                           kind: kind, selector: selector, owner: nil)
            return feed.latest(for: query, freshFor: .seconds(15))?.value.map(\.id)
        }
        func wait(_ reason: String, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            MaintenanceSmoke.check(ready(), reason)
        }
        func audit() throws -> [String] {
            try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
        var published: [String] = []
        var denied: Set<DesktopResourceKind> = []
        feed.receive = { _, namespace, kind, result, _ in
            switch result {
            case .success(let rows):
                MaintenanceSmoke.check(kind == .nodes ? namespace == .all : rows.allSatisfy { $0.namespace == namespace.name },
                                       "health data never crosses scope boundaries")
                published.append(contentsOf: rows.map(\.id))
            case .failure: denied.insert(kind)
            }
        }
        for _ in 0..<5 { select("qa") }
        try await wait("health Watch coalesces changes and protects a replacement UID") {
            cached(.pods) == ["new"] && cached(.nodes) == ["node"]
        }
        try await wait("both watch subscriptions launched") { ((try? audit().count) ?? 0) >= 4 }
        let calls = try audit()
        MaintenanceSmoke.check(calls.count == 4 && denied.isEmpty && published.filter { $0 == "new" }.count == 1,
                               "idempotent starts, one LIST and watch per kind, list preserved when only Watch forbidden")
        MaintenanceSmoke.check(cached(.pods, selector: "team=limited") == nil, "never serve full list to a filtered query")
        select("ops")
        MaintenanceSmoke.check(cached(.pods) == nil, "scope change immediately drops previous namespace")
        try await wait("new namespace loaded") { cached(.pods, namespace: "ops") == ["ops"] }
        let nodeCalls = try audit().filter { $0.contains("/nodes") }
        MaintenanceSmoke.check(nodeCalls.count == 2, "namespace change does not restart node monitoring")
        select("restricted")
        try await wait("restricted Pods are isolated from Nodes") { denied.contains(.pods) }
        MaintenanceSmoke.check(cached(.nodes) == ["node"] && denied == [.pods], "403 does not break other reads")
        denied.removeAll()
        select("mismatch")
        try await wait("incorrect namespace response rejected") { denied.contains(.pods) }
        MaintenanceSmoke.check(cached(.pods, namespace: "mismatch") == nil, "no wrong namespace snapshot")
        desktop.healthFeed = feed
        let delay = directory.appendingPathComponent("delay")
        try Data().write(to: delay)
        select("qa", mode: .economy)
        try await wait("polling LIST started") { (try? audit().contains { $0.contains("get pods -o json") }) == true }
        let shared = try await desktop.sharedResources(.pods, in: connection, namespace: .named("qa"), revision: desktop.revision)
        try FileManager.default.removeItem(at: delay)
        let ordinary = try audit().filter { $0.contains("get pods -o json") }
        MaintenanceSmoke.check(shared.value.map(\.id) == ["old"] && ordinary.count == 1,
                               "concurrent desktop and monitor LISTs are coalesced")
        try await wait("economy polling") { cached(.nodes) != nil && cached(.pods) == ["old"] }
        feed.denied(.list(.pods, namespace: .named("qa")), in: connection, denial: .unauthorized, issue: "test")
        MaintenanceSmoke.check(cached(.pods) == nil && cached(.nodes) == nil && denied.contains(.nodes),
                               "401 clears both cached query types")
        feed.refresh(.pods)
        try await wait("Pod retry after authentication") { cached(.pods) == ["old"] }
        MaintenanceSmoke.check(cached(.nodes) == nil, "a single-card retry does not restart the other channel")
        feed.refresh()
        try await wait("explicit refresh after authentication") { cached(.nodes) != nil && cached(.pods) == ["old"] }
        feed.configure(scope: nil, mode: .stopped)
        let count = published.count
        try await Task.sleep(for: .milliseconds(100))
        MaintenanceSmoke.check(cached(.pods) == nil && cached(.nodes) == nil && published.count == count,
                               "stopped feed cannot publish")
        try Data().write(to: delay)
        let previousReads = try audit().filter { $0.contains("get pods -o json") }.count
        let first = Task {
            try await desktop.sharedResources(.pods, in: connection, namespace: .named("qa"), revision: desktop.revision,
                                               freshFor: .zero)
        }
        try await wait("desktop started the LIST") {
            (try? audit().filter { $0.contains("get pods -o json") }.count) == previousReads + 1
        }
        select("qa", mode: .visible)
        _ = try await first.value
        try await wait("monitor joined desktop request") { cached(.pods) == ["old"] }
        let after = try audit().filter { $0.contains("get pods -o json") }.count
        MaintenanceSmoke.check(after == previousReads + 1, "monitor does not duplicate an in-flight desktop LIST")
        feed.configure(scope: nil, mode: .stopped)
        try FileManager.default.removeItem(at: delay)
        guard let source = DesktopWatchSource(request) else { throw DesktopReadError("Missing desktop Watch source") }
        let watching = Task { await desktop.watch(source, revision: desktop.revision) }
        defer { watching.cancel() }
        try await wait("live desktop Watch confirmed") { desktop.watchVersion == "3" && desktop.rows.map(\.id) == ["new"] }
        let before = try audit().count
        select("qa", mode: .visible)
        try await wait("desktop share") { cached(.nodes) != nil && cached(.pods) == ["new"] }
        let reads = try audit().dropFirst(before)
        MaintenanceSmoke.check(reads.count == 1 && reads.first?.contains("get nodes") == true,
                               "ongoing desktop Watch supplies Pods without a duplicate read")
        desktop.stopWatch()
        _ = await watching.value
        try await wait("closing desktop resumes independent menu monitoring") { cached(.pods) == ["old"] }
        print("PASS monitoring scope, Watch batching, request deduplication, fallback and permission isolation")
    }
}
