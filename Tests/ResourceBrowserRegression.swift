import Foundation

extension MaintenanceSmoke {
    static func verifyP3(in root: URL) async throws {
        func connection(_ name: String) -> DesktopConnection {
            .init(context: .init(name: name, context: .init(cluster: name, user: "test", namespace: "qa")),
                  executable: root.appendingPathComponent("kubectl-p3.py").path, environment: ["PATH": fixturePath])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let qa = DesktopNamespace.named("qa")
        let workloads = try await DesktopResourceReader.list(.deployments, in: dev, namespace: qa)
        let deployment = try await DesktopResourceRelations.load(for: workloads[0], in: dev, tree: true)
        check(deployment.links.map(\.target.kind) == [.replicasets], "XRay follows direct owners")
        let replicaSet = try await DesktopResourceReader.row(deployment.links[0].target, in: dev)
        let replicaLinks = try await DesktopResourceRelations.load(for: replicaSet, in: dev, tree: true)
        check(replicaLinks.links.contains { $0.target.name == "web" && $0.target.kind == .pods }, "XRay shows grandchildren")
        let services = try await DesktopResourceReader.list(.services, in: dev, namespace: qa)
        let devLinks = try await DesktopResourceRelations.load(for: services[0], in: dev, tree: true)
        let slice = try await DesktopResourceReader.row(devLinks.links[0].target, in: dev)
        let backends = try await DesktopResourceRelations.load(for: slice, in: dev, tree: true)
        check(backends.links.first?.target.uid == "dev-fixture-qa-Pod-web", "EndpointSlice resolves the dev Pod UID")
        let prodServices = try await DesktopResourceReader.list(.services, in: prod, namespace: qa)
        let prodLinks = try await DesktopResourceRelations.load(for: prodServices[0], in: prod, tree: true)
        check(prodLinks.issue?.contains("Forbidden") == true && prodLinks.links.isEmpty, "XRay reports a scoped denial")
        let endpoints = await DesktopResourceRelations.endpointReadiness(for: services[0].reference, in: dev)
        let deniedEndpoints = await DesktopResourceRelations.endpointReadiness(for: prodServices[0].reference, in: prod)
        check(endpoints == .init(ready: 2, total: 3) && deniedEndpoints == nil,
              "EndpointSlice readiness deduplicates addresses, preserves explicit Ready, and distinguishes permission errors")
        let backendRows = try await DesktopResourceRelations.readServiceEndpoints(for: services[0].reference, in: dev)
        check(backendRows.map(\.address) == ["10.1.2.3", "10.1.2.4", "10.1.2.5"]
              && backendRows[0].pod?.uid == "dev-fixture-qa-Pod-web" && !backendRows[1].ready,
              "Service details keep endpoint addresses, explicit readiness and the linked Pod across duplicate slices")
        let serviceInventory = try await DesktopResourceRelations.readServiceEndpointInventory(in: dev, namespace: .all)
        let otherNamespace = DesktopResourceReference(kind: .services, name: "web", namespace: "ops", uid: nil)
        check(serviceInventory.readiness(for: services[0].reference) == endpoints
              && serviceInventory.readiness(for: otherNamespace) == .init(ready: 0, total: 0),
              "Service list readiness matches the inspector and does not cross namespaces")
        let testServices = Data("""
        {"items": [
          {"metadata": {"name": "gateway", "namespace": "qa"},
           "spec": {"type": "LoadBalancer", "clusterIPs": ["10.96.42.18", "2001:db8::18"],
                    "externalIPs": ["192.0.2.18"], "selector": {"app": "gateway"},
                    "ports": [{"name": "https", "port": 443, "targetPort": "tls", "nodePort": 30443},
                              {"port": 80, "targetPort": 8080}, {"port": 53, "protocol": "UDP"}]},
           "status": {"loadBalancer": {"ingress": [{"hostname": "gateway.example.test"}, {"ip": "192.0.2.23"}]}}},
          {"metadata": {"name": "headless", "namespace": "qa"}, "spec": {"clusterIP": "None"}},
          {"metadata": {"name": "alias", "namespace": "qa"},
           "spec": {"type": "ExternalName", "externalName": "upstream.example.test"}},
          {"metadata": {"name": "pending", "namespace": "qa"}, "spec": {"type": "LoadBalancer"}}
        ]}
        """.utf8)
        let examples = try DesktopResourceRow.decode(testServices, kind: .services)
        let gateway = examples.first?.sharedSummary
        check(gateway?.service?.kind == .loadBalancer
              && gateway?.service?.clusterIPs == ["10.96.42.18", "2001:db8::18"]
              && gateway?.service?.searchableAddresses.contains("gateway.example.test") == true
              && gateway?.service?.loadBalancerAddresses.contains("192.0.2.23") == true
              && gateway?.service?.externalIPs == ["192.0.2.18"], "Service addresses survive summary caching")
        check(gateway?.service?.ports.map(\.target) == ["tls", "8080", "53"]
              && gateway?.service?.ports.first?.nodePort == 30443
              && gateway?.service?.ports.map(\.protocolName) == ["TCP", "TCP", "UDP"]
              && gateway?.servicePorts == ["https", "443", "80", "53"]
              && gateway?.serviceSelector == ["app": "gateway"], "Service port mappings preserve forwarding and selector inputs")
        check(examples[1].service?.kind == .headless && examples[2].service?.externalName == "upstream.example.test"
              && examples[3].service?.waitsForLoadBalancer == true, "Service types distinguish headless, aliases and pending load balancers")
        for (kind, name): (DesktopResourceKind, String) in [(.persistentvolumeclaims, "data"), (.serviceaccounts, "robot"),
                                                            (.secrets, "tls"), (.configmaps, "config")] {
            let target = DesktopResourceReference(kind: kind, name: name, namespace: "qa", uid: nil)
            let consumers = try await DesktopResourceRelations.usedBy(target, in: prod)
            check(consumers.contains { $0.uid == "prod-fixture-qa-Pod-web" }, "UsedBy stays in the requested context")
        }

        let devMetrics = try await DesktopPodMetric.list(in: dev, namespace: qa)
        let metric = devMetrics["qa/web"]!
        check(metric.total.cpu == "125m" && metric.total.memory == "48Mi", "metrics aggregate container quantities")
        check(metric.containers[0].usage.percentages(of: .init(cpu: "200m", memory: "64Mi")).contains("50%"),
              "container usage is compared with resource requests")
        try await expectError("Forbidden") { _ = try await DesktopPodMetric.list(in: prod, namespace: qa) }
        let control = root.appendingPathComponent("p3-control.json")
        try Data(#"{"missing_metrics":true,"replace_pod":true}"#.utf8).write(to: control)
        try await expectError("NotFound") { _ = try await DesktopPodMetric.list(in: prod, namespace: qa) }
        let original = DesktopResourceReference(kind: .pods, name: "web", namespace: "qa", uid: "dev-fixture-qa-Pod-web")
        try await expectError("资源身份") { _ = try await DesktopResourceReader.row(original, in: dev) }
        try FileManager.default.removeItem(at: control)
        let eventOutput = try await DesktopResourceReader.eventOutput(for: original, in: dev)
        check(eventOutput.rows.map(\.name) == ["BackOff", "Started"] && eventOutput.rows.first?.eventDetail?.target == original,
              "scoped events are sorted by last observation and can navigate to their target")
        check(eventOutput.raw.hasSuffix("\n") && eventOutput.raw.contains("web.started"), "Events retain the original command response")

        let grantSubject = DesktopRBACSubject(kind: .user, name: "analyst", namespace: "")
        let prodGrants = try await DesktopRBACDetails.grants(in: prod, namespace: qa)
        check(prodGrants.issues.count == 1
            && prodGrants.grants.contains { $0.subject == grantSubject && $0.binding.name == "prod-local-grant" },
            "RBAC preserves locally visible grants after all-namespace denial")
        let configuredScope = DesktopNamespace.configured(["ops", "qa"])
        let configuredGrants = try await DesktopRBACDetails.grants(in: prod, namespace: configuredScope)
        check(configuredGrants.issues.count == 1 && configuredGrants.permissionIssues == configuredGrants.issues
            && configuredGrants.issues[0].contains("ops")
            && Set(configuredGrants.grants.filter { $0.subject == grantSubject }.map(\.binding.name)) ==
                ["prod-local-grant", "prod-cluster-grant"],
            "RBAC retains readable grants after a configured namespace is denied")
        let account = try await DesktopResourceReader.row(
            .init(kind: .serviceaccounts, name: "robot", namespace: "qa", uid: nil), in: prod)
        let configuredRelations = try await DesktopRBACDetails.relations(
            for: account, in: prod, crossNamespaceScope: configuredScope)
        check(configuredRelations.issue?.contains("ops") == true
            && Set(configuredRelations.links.map(\.target.name)) == ["prod-local-grant", "prod-cluster-grant"],
            "RBAC relations retain readable bindings and identify the denied namespace")
        let allowed = try await DesktopRBACDetails.check(connection: dev, subject: grantSubject, namespace: "qa",
            verb: "get", group: "", resource: "pods", subresource: "logs", name: "web", extraGroups: ["team"])
        guard case .allowed = allowed else { fatalError("dev subject check was not allowed") }
        let denied = try await DesktopRBACDetails.check(connection: dev, subject: nil, namespace: "qa",
            verb: "delete", group: "", resource: "pods", subresource: "", name: "web", extraGroups: [])
        guard case .denied = denied else { fatalError("self check did not return denied") }
        let unknown = try await DesktopRBACDetails.check(connection: prod, subject: grantSubject, namespace: "qa",
            verb: "get", group: "", resource: "pods", subresource: "logs", name: "web", extraGroups: [])
        guard case .unknown = unknown else { fatalError("review API denial should remain unknown") }

        let source = DesktopWatchSource(.init(connection: dev, namespace: qa, kind: .pods,
                                              selector: "tier in (a,b)", owner: nil))!
        let initial = try await source.snapshot()
        check(initial.version == "20" && initial.rows.contains { $0.name == "dev-baseline" }, "Watch starts from a scoped LIST version")
        try Data(#"{"finish_watch":true}"#.utf8).write(to: control)
        defer { try? FileManager.default.removeItem(at: control) }
        let subscription = try source.subscribe(version: initial.version)
        defer { subscription.stop() }
        var changes: [String] = []
        for try await event in subscription.events {
            switch event.change {
            case .upsert(let row): changes.append(row.name + "=" + row.status)
            case .delete(let row): changes.append("delete:" + row.name)
            case .bookmark: break
            }
        }
        check(changes.count == 3 && changes[0].hasPrefix("dev-stream-event=")
            && changes[1] == "web=Pending" && changes[2] == "delete:dev-baseline",
              "Watch delivers all events in order before EOF")
        try await verifyEventWatch(in: root)

        var screen = DesktopTerminalScreen()
        screen.receive(Data("command\r\u{1B}[2Kresult".utf8))
        let unicode = Data("中文".utf8)
        screen.receive(unicode.prefix(2))
        screen.receive(unicode.dropFirst(2))
        check(screen.display.text == "result中文", "native terminal redraws lines and preserves split UTF-8 sequences")
        screen.receive(Data("\r\n🙂ab\u{1B}[D".utf8))
        check(screen.display.cursor == .init(utf16Offset: "result中文\n🙂a".utf16.count, virtualColumns: 0),
              "native terminal caret follows cursor movement across UTF-16 characters")
        screen.receive(Data("\u{1B}[?25l".utf8))
        check(screen.display.cursor == nil, "native terminal honors a hidden caret without changing the text")
        screen.receive(Data("\u{1B}[?25h\u{1B}[10G".utf8))
        check(screen.display.cursor == .init(utf16Offset: screen.display.text.utf16.count, virtualColumns: 6),
              "native terminal restores the caret in empty cells past the end of a line")
        var coloredScreen = DesktopTerminalScreen()
        coloredScreen.receive(Data("\u{1B}[1;32m用🙂\u{1B}[38;5".utf8))
        coloredScreen.receive(Data(";141;22m / \u{1B}[48;2;12;34;56m路径\u{1B}[0m $".utf8))
        check(coloredScreen.display.text == "用🙂 / 路径 $" && coloredScreen.display.styledRuns == [
            .init(range: NSRange(location: 0, length: 3), style: .init(foreground: .indexed(2), bold: true)),
            .init(range: NSRange(location: 3, length: 3), style: .init(foreground: .indexed(141))),
            .init(range: NSRange(location: 6, length: 2), style: .init(foreground: .indexed(141), background: .rgb(12, 34, 56)))
        ], "native terminal retains ANSI colors across chunks and keeps attributed ranges in UTF-16")
        coloredScreen.receive(Data("\r\u{1B}[2Kplain".utf8))
        check(coloredScreen.display.text == "plain" && coloredScreen.display.styledRuns.isEmpty,
              "erasing and redrawing a line removes its former colors")
        print("PASS XRay, UsedBy, Pod/Container metrics, RBAC subjects, Watch events and terminal screen")
    }

    private static func verifyEventWatch(in root: URL) async throws {
        // Force an event across multiple pipe reads, then send an empty line, a
        // second record and a final update without a trailing newline.
        let file = root.appendingPathComponent("watch-events")
        let executable = root.appendingPathComponent("watch-events.sh")
        try "#!/bin/sh\nexec /bin/cat \"${0%/*}/watch-events\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let connection = DesktopConnection(context: .init(name: "fixture", context: .init(cluster: "fixture", user: "test", namespace: "qa")),
                                           executable: executable.path, environment: ["PATH": fixturePath])
        let source = DesktopWatchSource(.init(connection: connection, namespace: .named("qa"), kind: .events,
                                              selector: "", owner: nil))!
        func event(_ name: String, version: String, message: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "type": "MODIFIED",
                "object": ["metadata": ["namespace": "qa", "name": name, "uid": name, "resourceVersion": version],
                           "reason": "BackOff", "message": message]
            ])
        }
        let large = String(repeating: "测试", count: 32_768)
        var data = try event("pod.a", version: "1", message: large)
        data.append(contentsOf: [10, 10])
        data.append(try event("pod.b", version: "2", message: "second"))
        data.append(10)
        data.append(try event("pod.b", version: "3", message: "updated"))
        try data.write(to: file)
        let subscription = try source.subscribe(version: "0")
        defer { subscription.stop() }
        var changes: [DesktopWatchSource.Event.Change] = []
        for try await event in subscription.events { changes.append(event.change) }
        let single = changes.reduce([DesktopResourceRow]()) { DesktopWorkspace.updatingInventory($0, with: [$1]) }
        let batch = DesktopWorkspace.updatingInventory([], with: changes)
        check(changes.count == 3 && single.map(\.id) == ["pod.a", "pod.b"]
              && single.map(\.resourceVersion) == ["1", "3"] && single.map(\.reference) == batch.map(\.reference)
              && single.first?.summary == large && single.last?.summary == "updated",
              "Watch preserves long records, same-reason Events and final object updates in both publication modes")
    }

    static func verifyCronJobTiming() {
        func date(_ raw: String) -> Date {
            guard let timestamp = DesktopCronJobTiming.timestamp(raw) else {
                fatalError("Invalid CronJob fixture timestamp: " + raw)
            }
            return timestamp
        }
        func timing(_ schedule: String, zone: String? = "Etc/UTC", suspended: Bool = false) -> DesktopCronJobTiming {
            var spec: [String: Any] = ["schedule": schedule, "suspend": suspended]
            spec["timeZone"] = zone
            return .init(spec: spec, status: ["lastScheduleTime": "2025-01-06T12:03:00.125Z"],
                         created: "2025-01-01T00:00:00Z")
        }
        let monday = date("2025-01-06T12:10:00Z")
        check(timing("*/5 * * * *").nextScheduled(after: monday) == date("2025-01-06T12:15:00Z"),
              "CronJob schedules start strictly after the current minute")
        check(timing("10,20 12-14/2 13 jan Mon").nextScheduled(after: monday) == date("2025-01-06T12:20:00Z"),
              "CronJob expressions support lists, ranges, steps, names and day-of-month/weekday OR")
        check(timing("0 9 13 * ?").nextScheduled(after: monday) == date("2025-01-13T09:00:00Z"),
              "CronJob question marks act as wildcard fields")
        check(timing("@weekly").nextScheduled(after: monday) == date("2025-01-12T00:00:00Z"),
              "CronJob schedule macros expand to the expected time")
        let interval = timing("@every 15m2.5s", zone: nil)
        check(interval.lastScheduled == date("2025-01-06T12:03:00.125Z")
              && interval.nextScheduled(after: monday) == date("2025-01-06T12:18:02Z")
              && !interval.estimatesInUTC, "interval schedules are anchored to the last recorded schedule")
        let spring = timing("30 2 * * *", zone: "America/Los_Angeles")
        check(spring.nextScheduled(after: date("2025-03-09T08:00:00Z")) == date("2025-03-10T09:30:00Z"),
              "CronJob calculations skip wall-clock times missing at Spring DST")
        let fall = timing("30 1 * * *", zone: "America/Los_Angeles")
        check(fall.nextScheduled(after: date("2025-11-02T08:30:00Z")) == date("2025-11-02T09:30:00Z"),
              "CronJob calculations visit repeated wall-clock times at Fall DST")
        check(timing("0 * * * *", zone: nil).estimatesInUTC && timing("@daily", zone: "Invalid/Zone").nextScheduled(after: monday) == nil
              && timing("@daily", suspended: true).nextScheduled(after: monday) == nil
              && timing("0 0 31 2 *").nextScheduled(after: monday) == nil,
              "unknown default zones are identified, while invalid or suspended schedules have no next run")
        let changed = timing("*/5 * * * *").replacingExpression("15 9 * * 1")
        check(changed.upcoming(after: date("2026-11-30T09:15:00Z"), limit: 3) == [
            date("2026-12-07T09:15:00Z"), date("2026-12-14T09:15:00Z"), date("2026-12-21T09:15:00Z")
        ], "schedule previews calculate distinct upcoming runs in the existing schedule time zone")
        check(!DesktopCronJobTiming.isValidExpression("60 * * * *")
              && !DesktopCronJobTiming.isValidExpression("CRON_TZ=UTC 0 9 * * *")
              && DesktopCronJobTiming.isValidExpression("  @daily  "), "new expressions use Kubernetes syntax")
    }

    static func verifyResourceSearch() {
        var scope = DesktopResourceSearchScope(.named("payments"))
        scope.set(.named("staging"), selected: true)
        check(scope.namespaces == [.named("payments"), .named("staging")], "search scope keeps both explicit namespaces")
        scope.set(.named("payments"), selected: false)
        check(scope.namespaces == [.named("staging")], "search scope removes one namespace independently")
        scope.set(.all, selected: true)
        check(scope.namespaces == [.all], "all namespaces replaces explicit selections")
        scope.set(.named("staging"), selected: true)
        check(scope.namespaces == [.named("staging")], "explicit selection replaces all namespaces")
        scope.set(.named("staging"), selected: false)
        check(scope.namespaces.isEmpty, "an empty draft scope does not become all namespaces")

        check(DesktopResourceSearchInventory.supportedKinds == [.pods, .deployments, .services],
              "resource finder supports Pods, Deployments, and Services")
        func resourcePath(_ row: DesktopResourceSearchInventory.Hit) -> String {
            row.namespace + "/" + row.reference.name
        }
        let app = DesktopResourceSearchInventory.Label(key: "app", value: "api")
        let tier = DesktopResourceSearchInventory.Label(key: "tier", value: "backend")
        let empty = DesktopResourceSearchInventory.Label(key: "empty", value: "")
        var allRows: [DesktopResourceRow] = []
        for kind in DesktopResourceSearchInventory.supportedKinds {
            func row(_ name: String, _ namespace: String, _ labels: [String: String]) -> DesktopResourceRow {
                .init(reference: .init(kind: kind, name: name, namespace: namespace, uid: nil), name: name,
                      status: "", summary: "", created: "", warning: false, labels: labels, annotations: [:])
            }
            let rows = [
                row("api", "staging", ["app": "api", "tier": "backend"]),
                row("00-api-canary", "dev", ["app": "api", "tier": "backend", "kind": kind.rawValue]),
                row("api", "dev", ["app": "api", "tier": "backend"]),
                row("api-worker", "dev", ["app": "worker", "tier": "backend", "empty": ""]),
                row("api-frontend", "dev", ["app": "api", "tier": "frontend"]),
                row("api-without-tier", "dev", ["app": "api"]),
                row("unrelated", "dev", ["app": "api", "tier": "backend"])
            ]
            allRows += rows
            let inventory = DesktopResourceSearchInventory(rows)
            check(inventory.matches(name: "", labels: []).isEmpty, "no results before a \(kind) search")
            check(inventory.matches(name: " API ", labels: [app, tier]).map(resourcePath) == ["dev/api", "staging/api", "dev/00-api-canary"],
                  "\(kind) name and every label must match, with exact names first and same-name namespaces retained")
            check(inventory.matches(name: "api", labels: [app]).count == 5 && inventory.matches(name: "api", labels: []).count == 6,
                  "removing a label broadens \(kind) results while preserving the name filter")
            check(inventory.matches(name: "", labels: [app, tier]).count == 4 && inventory.labelValues["app"] == ["api", "worker"],
                  "\(kind) label-only search and deduplicated label suggestions")
            check(inventory.matches(name: "", labels: [tier, empty]).map(resourcePath) == ["dev/api-worker"],
                  "empty \(kind) label values match only resources carrying the label")
        }
        let allTypes = DesktopResourceSearchInventory(allRows)
        for direction in [SortOrder.forward, .reverse] {
            let comparator = DesktopTableSort(order: direction)
            let expected = allRows.sorted { comparator.compare($0, $1) == .orderedAscending }
            let sorted = DesktopTableSort.sorted(allRows, by: [comparator]) { _ in
                fatalError("name sorting must not load metrics")
            }
            check(sorted.map(\.reference) == expected.map(\.reference),
                  "name sorting preserves localized ordering and input order for equal names in both directions")
        }
        let unicode = DesktopResourceSearch("🙂$", mode: .regex, inverted: false)
        let inverted = DesktopResourceSearch("🙂$", mode: .regex, inverted: true)
        check(unicode.matches("资源🙂") && !inverted.matches(["other", "资源🙂"]) && inverted.matches("other")
              && !DesktopResourceSearch("[", mode: .regex, inverted: true).matches("other")
              && DesktopResourceSearch("", mode: .regex, inverted: true).matches("other"),
              "single and multi-field filters respect UTF-16 ranges, invalid expressions and inversion")
        let groups = allTypes.groups(name: "api", labels: [app, tier])
        check(groups.map(\.kind) == [.pods, .deployments, .services] && groups.allSatisfy { group in
            group.rows.map(resourcePath) == ["dev/api", "staging/api", "dev/00-api-canary"]
                && group.rows.allSatisfy { $0.reference.kind == group.kind }
        }, "all-types search groups same-name resources and preserves exact-match ordering within each type")
        let serviceOnly = DesktopResourceSearchInventory.Label(key: "kind", value: "services")
        check(allTypes.labelValues["kind"] == ["deployments", "pods", "services"]
            && allTypes.groups(name: "api", labels: [app, tier, serviceOnly]).map(\.kind) == [.services],
              "all-types label suggestions include every type and empty groups are omitted")
    }

    static func verifyResourceSearchHistory() throws {
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "reader", namespace: "payments"))
        let currentContext = DesktopContextKey(context, kubeconfig: "/fixture/config")
        let otherContext = DesktopContextKey(context, kubeconfig: "/fixture/other")
        var scope = DesktopResourceSearchScope(.named("billing"))
        scope.set(.named("staging"), selected: true)
        let labels: [DesktopResourceSearchInventory.Label] = [.init(key: "app", value: "api"), .init(key: "tier", value: "backend")]
        let recent = DesktopResourceSearchHistory.Query(kind: nil, scope: scope, name: " api ", labels: labels)
        let labelsOnly = DesktopResourceSearchHistory.Query(kind: .services, scope: .init(.all), name: "", labels: labels)
        var history = DesktopResourceSearchHistory()
        history.record(.init(kind: .pods, scope: scope, name: " ", labels: []), in: currentContext)
        check(history.entries(in: currentContext).isEmpty, "blank finder visits do not create history")
        history.record(recent, in: currentContext)
        history.record(labelsOnly, in: currentContext)
        history.record(labelsOnly, in: otherContext)
        history.record(.init(kind: nil, scope: scope, name: "API", labels: Array(labels.reversed())), in: currentContext)
        let data = try JSONEncoder().encode(history)
        let restored = try JSONDecoder().decode(DesktopResourceSearchHistory.self, from: data)
        check(restored.entries(in: currentContext).map(\.query) == [recent, labelsOnly],
              "history restores name, all types, multiple namespaces and labels and promotes equivalent queries")
        check(restored.entries(in: otherContext).map(\.query) == [labelsOnly], "same-named contexts keep separate history across kubeconfigs")
        for index in 0..<25 {
            history.record(.init(kind: .deployments, scope: scope, name: "app-\(index)", labels: []), in: currentContext)
        }
        check(history.entries(in: currentContext).count == 20
            && history.entries(in: currentContext).last?.query.name == "app-5", "history evicts the oldest searches")
    }

    static func verifyP4(in root: URL) async throws {
        verifyCronJobTiming()
        let event = DesktopEventDetail(["reason": "FailedCreate", "note": "CreateCluster failed (cluster_already_exists)."], lastObserved: nil)
        check(DesktopBatchTroubleshooting.event(reason: event.reason, message: event.message, for: .cronjobs) == .clusterAlreadyExists
              && DesktopBatchTroubleshooting.event(reason: "CLUSTER_ALREADY_EXISTS", message: nil, for: .jobs) == .clusterAlreadyExists,
              "batch events recognize the cluster conflict in the reason or message")
        check(DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("stderr: {\"code\":\"CLUSTER_ALREADY_EXISTS\"}")
              && !DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("NOT_CLUSTER_ALREADY_EXISTS")
              && !DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("CLUSTER_ALREADY_EXISTS_CHECK")
              && DesktopBatchTroubleshooting.event(reason: "FailedCreate", message: "quota exceeded", for: .jobs) == .podCreation,
              "exact cluster conflict codes trigger guidance and other create failures keep their own advice")
        let fixture = root.appendingPathComponent("kubectl-p4.py").path
        func connection(_ name: String) -> DesktopConnection {
            .init(context: .init(name: name, context: .init(cluster: name, user: "test", namespace: "qa")),
                  executable: fixture, environment: ["PATH": fixturePath, "KUBECONFIG": root.path + "/fixture-config"])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let qa = DesktopNamespace.named("qa")
        func cron(_ connection: DesktopConnection) -> MaintenanceTarget {
            .init(connection: connection, resource: .init(kind: .cronjobs, name: "nightly", namespace: "qa",
                  uid: connection.context.name + "-qa-CronJob-nightly"))
        }
        let suspend = ResourceMutationRequest(action: .suspendCronJob, target: cron(dev), workspaceNamespace: qa)
        let paused = try await ResourceMutations.prepare(suspend)
        check(paused.schedule == "*/5 * * * *" && paused.identity.version == "17", "confirmation captures the dev CronJob schedule")
        var verifiedSchedule: DesktopResourceRow?
        _ = try await ResourceMutations.execute(suspend, preview: paused, review: nil,
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == suspend.target.resource && verifiedSchedule?.cronSuspended == true,
              "the switch receives the verified suspended CronJob and its UID")
        let resume = ResourceMutationRequest(action: .resumeCronJob, target: cron(dev), workspaceNamespace: qa)
        let resumed = try await ResourceMutations.prepare(resume)
        check(resumed.identity.uid == suspend.target.resource.uid && resumed.identity.version == "18",
              "resume preflight rechecks the same CronJob at its new resource version")
        _ = try await ResourceMutations.execute(resume, preview: resumed, review: nil,
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == resume.target.resource && verifiedSchedule?.cronSuspended == false,
              "the switch receives the verified enabled CronJob")
        let timeoutTarget = MaintenanceTarget(connection: dev, resource: .init(kind: .cronjobs, name: "report-a",
            namespace: "qa", uid: "dev-fixture-qa-CronJob-report-a"))
        let timeoutRequest = ResourceMutationRequest(action: .suspendCronJob, target: timeoutTarget, workspaceNamespace: qa)
        let timeoutPreview = try await ResourceMutations.prepare(timeoutRequest)
        do {
            _ = try await ResourceMutations.execute(timeoutRequest, preview: timeoutPreview, review: nil,
                onVerifiedSchedule: { _ in check(false, "an unverified write must not update the switch") }, validate: {})
            check(false, "a write timeout followed by an unreadable CronJob must stay unverified")
        } catch let failure as ResourceMutationFailure where failure == .scheduleUnverified {
            let record = MaintenanceRecord(action: timeoutRequest.action.title, target: timeoutTarget,
                                           detail: failure.localizedDescription, outcome: failure.maintenanceOutcome)
            check(record.outcome == .attention && !record.failed && ResourceMutationFailure.conflict.maintenanceOutcome == .failed,
                  "unverified submissions stay visible as attention without counting as failed writes")
            let data = try Data(contentsOf: root.appendingPathComponent("p4-state.json"))
            let writes = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
            check(writes?["report-a"]?["suspend"] as? Bool == true,
                  "the server can apply a patch even when the write and its verification time out")
        }
        let denied = ResourceMutationRequest(action: .suspendCronJob, target: cron(prod), workspaceNamespace: qa)
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }
        let cadenceTarget = MaintenanceTarget(connection: dev, resource: .init(kind: .cronjobs, name: "report-z",
            namespace: "qa", uid: "dev-fixture-qa-CronJob-report-z"))
        let cadenceRequest = ResourceMutationRequest(action: .configureCronSchedule, target: cadenceTarget, workspaceNamespace: qa)
        let cadence = try await ResourceMutations.prepare(cadenceRequest)
        try await expectError("有效的五段 Cron") {
            _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil, scheduleExpression: "60 * * * *", validate: {})
        }
        _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil, scheduleExpression: " 15  9 * * 1 ",
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == cadenceTarget.resource && verifiedSchedule?.cronTiming?.expression == "15 9 * * 1"
              && verifiedSchedule?.cronTiming?.timeZoneName == "Etc/UTC" && verifiedSchedule?.cronSuspended == true,
              "cadence edits verify the new schedule and preserve time zone and pause status")
        if case .cronJob(let limits) = verifiedSchedule?.workloadDetails {
            check(limits.successfulHistoryLimit == 0 && limits.failedHistoryLimit == 2 && limits.historyTTL == 480
                  && limits.startingDeadline == 120, "cadence edits preserve history and deadline settings")
        } else { check(false, "the verified CronJob retains its history configuration") }
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil,
                                                    scheduleExpression: "0 * * * *", validate: {})
        }
        let deniedCadence = ResourceMutationRequest(action: .configureCronSchedule, target: cron(prod), workspaceNamespace: qa)
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(deniedCadence) }
        let prodRow = try await DesktopResourceReader.row(cron(prod).resource, in: prod)
        check(!prodRow.cronSuspended && prodRow.tableField("spec.schedule") == "20 * * * *"
              && prodRow.tableField("metadata.labels.tier.level") == "batch"
              && prodRow.cronTiming?.lastScheduled == DesktopCronJobTiming.timestamp("2026-11-26T00:20:00Z")
              && prodRow.cronTiming?.timeZoneName == "Etc/UTC",
              "same-name prod CronJob is unchanged and nested columns resolve")
        let prodHistory = try await DesktopResourceRelations.cronJobRunHistory(for: prodRow.reference, in: prod)
        check(prodHistory.lastManuallyTriggered == DesktopCronJobTiming.timestamp("2026-11-26T02:00:00Z")
              && prodHistory.lastStarted == DesktopCronJobTiming.timestamp("2026-11-26T03:15:00Z"),
              "CronJob history distinguishes the most recent actual Job start from manual creation and verifies the owner UID")
        let devHistory = try await DesktopResourceRelations.cronJobRunHistory(for: cron(dev).resource, in: dev)
        check(devHistory.lastStarted == DesktopCronJobTiming.timestamp("2026-11-26T01:05:00Z"),
              "CronJob start history includes manual Jobs and skips Jobs with no recorded start")
        let regex = DesktopResourceSearch("^night", mode: .regex, inverted: false)
        let inverse = DesktopResourceSearch("^night", mode: .regex, inverted: true)
        check(regex.matches(["nightly"]) && !inverse.matches(["nightly"]) && inverse.matches(["report-a"]),
              "regex and inverse view filters")
        check(DesktopResourceSearch("rpa", mode: .fuzzy, inverted: false).matches(["report-a"])
              && DesktopResourceSearch("[", mode: .regex, inverted: true).isInvalid
              && !DesktopResourceSearch("[", mode: .regex, inverted: true).matches(["nightly"]),
              "fuzzy match and invalid inverse regex")
        let podColumns = DesktopColumnLayout.defaults(.pods).filter { $0.kind != .namespace }
        let wide = DesktopColumnLayout.fitting(podColumns, width: 760, batchMode: false)
        let narrow = DesktopColumnLayout.fitting(podColumns, width: 310, batchMode: false)
        check(wide.columns.first(where: { $0.kind == .status })?.preferredWidth == 168
            && !narrow.columns.contains(where: { $0.kind == .status }), "Pod status has room or falls back to the name cell")
        let devPod = MaintenanceTarget(connection: dev, resource: .init(kind: .pods, name: "web", namespace: "qa",
            uid: "dev-fixture-qa-Pod-web"))
        let prodPod = MaintenanceTarget(connection: prod, resource: .init(kind: .pods, name: "web", namespace: "qa",
            uid: "prod-fixture-qa-Pod-web"))
        let webPorts = ForwardPorts(local: "", remote: "8080", namedPorts: [], browserScheme: .http)!
        let preset = DesktopForwardPreset(target: devPod, title: "Web Fixture", ports: webPorts)
        check(preset.matches(devPod) && !preset.matches(prodPod) && preset.local.isEmpty && preset.remote == "8080", "preset targets are scoped")
        var legacyPreset = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset)) as! [String: Any]
        legacyPreset.removeValue(forKey: "browserScheme")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyPreset)
        let decodedLegacyPreset = try JSONDecoder().decode(DesktopForwardPreset.self, from: legacyData)
        check(decodedLegacyPreset.browserScheme == nil, "older presets can still use automatic browser protocol detection")
        try await expectError("权限不足") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: prodPod)) }
        let settings = EnvironmentFiles(directory: root.appendingPathComponent("p4-config"))
        let model = WorkbenchModel(files: settings)
        check(model.saveForwardPreset(preset) && model.saveDesktopColumns(.init(scope: dev.environmentScope,
            resource: DesktopColumnLayout.resourceKey(.cronjobs), columns: [.init(kind: .field, name: "Schedule", path: "spec.schedule")])),
            "preset and column layout persist")
        let reloaded = WorkbenchModel(files: settings)
        check(reloaded.preferences.forwardPresets == [preset]
              && reloaded.preferences.resourceColumns?.first?.columns.first?.path == "spec.schedule", "P4 settings round trip")

        let store = DesktopSnapshotStore(directory: root)
        let yaml = try await DesktopSnapshotCapture.yaml(cron(dev).resource, in: dev)
        let record = try await store.save(yaml, connection: dev, resource: cron(dev).resource)
        let contents = try await store.yaml(for: record, scope: dev.environmentScope)
        check(contents.contains("*/5 * * * *") && !contents.contains("20 * * * *"), "snapshot retains dev YAML")
        let previous = DesktopResourceSnapshot(id: UUID(), scope: record.scope, kind: record.kind, name: record.name,
            namespace: record.namespace, uid: record.uid, date: record.date.addingTimeInterval(-10))
        let replaced = DesktopResourceSnapshot(id: UUID(), scope: record.scope, kind: record.kind, name: record.name,
            namespace: record.namespace, uid: "replacement", date: record.date.addingTimeInterval(-1))
        check(record.previous(in: [replaced, previous])?.id == previous.id, "snapshot comparison requires the same UID")
        let changes = try await DesktopSnapshotChange.compare(
            previous: "spec:\n  enabled: true\n  same: 1\n  old~key: null\n",
            current: "spec:\n  same: 1\n  enabled: \"true\"\n  new/key: 0\n")
        check(changes.map(\.pointer) == ["/spec/enabled", "/spec/new~1key", "/spec/old~0key"]
              && changes.first?.before == "true" && changes.first?.after == "\"true\""
              && changes.last?.before == "null" && changes.last?.after == nil,
              "snapshot comparison preserves scalar types, structural paths and removals")
        let other = try await store.list(scope: prod.environmentScope, namespace: qa)
        check(other.isEmpty, "snapshot history is context isolated")
        let secret = DesktopResourceReference(kind: .secrets, name: "tls", namespace: "qa", uid: "dev-fixture-qa-Secret-tls")
        let redacted = try await DesktopSnapshotCapture.yaml(secret, in: dev)
        check(redacted.contains("tls") && !redacted.contains("\ndata:"), "Secret snapshot contains metadata only")
        let keys = try await DesktopResourceReader.secretKeys(for: secret, in: dev)
        check(keys == ["binary", "empty", "token"], "Secret detail discovery returns key names only")
        let token = try await DesktopResourceReader.secretValue(for: "token", resource: secret, in: dev)
        let binary = try await DesktopResourceReader.secretValue(for: "binary", resource: secret, in: dev)
        let empty = try await DesktopResourceReader.secretValue(for: "empty", resource: secret, in: dev)
        check(token.value == "fixture-token" && token.format == .text && binary.value == "/wA="
            && binary.format == .base64 && empty.value.isEmpty, "Explicit Secret reveal reads one key and preserves empty and binary entries")
        try await expectError("读取资源失败") {
            _ = try await DesktopResourceReader.secretValue(for: "missing", resource: secret, in: dev)
        }
        let replacedSecret = DesktopResourceReference(kind: .secrets, name: "tls", namespace: "qa", uid: "replacement")
        try await expectError("环境已切换") {
            _ = try await DesktopResourceReader.secretValue(for: "token", resource: replacedSecret, in: dev)
        }
        try await expectError("Kubernetes 权限") {
            _ = try await DesktopResourceReader.secretKeys(for: secret, in: prod)
        }

        func helm(_ connection: DesktopConnection) -> DesktopHelmReader {
            .init(executable: root.appendingPathComponent("helm-p4.py").path, connection: connection, namespace: qa)
        }
        let pinnedConfig = root.appendingPathComponent("bound-helm-config.json")
        let helmEnvironment = dev.environment.merging([
            "KUBECONFIG": root.appendingPathComponent("original-helm-config.json").path,
            "HELM_KUBEAPISERVER": "https://ignored.example.invalid",
            "LEODECK_EXPECTED_HELM_KUBECONFIG": pinnedConfig.path,
        ]) { _, override in override }
        let boundHelm = helm(.init(context: dev.context, executable: dev.executable,
                                   environment: helmEnvironment, kubeconfigSnapshot: pinnedConfig))
        let devReleases = try await boundHelm.releases()
        let prodReleases = try await helm(prod).releases()
        check(devReleases.first?.chart == "dev-service-2.0" && prodReleases.first?.chart == "prod-service-9.0",
              "same-name Helm releases resolve to their own contexts")
        let history = try await boundHelm.history(devReleases[0])
        check(history.map(\.revision) == [2, 1], "Helm history keeps revisions")
        let detailedStatus = try await boundHelm.detail(devReleases[0], tab: .status, revision: 2)
        let parsedStatus = DesktopHelmStatusOutput(detailedStatus + "\nNOTES:\nSTATUS: example output", release: devReleases[0])
        check(parsedStatus?.status == "deployed" && parsedStatus?.description == "dev fixture release"
              && parsedStatus?.notes == "STATUS: example output", "Helm status keeps status and freeform notes separate")
        let values = try await boundHelm.detail(devReleases[0], tab: .values, revision: 1)
        check(values.contains("fixtureValues: dev"), "read-only Helm revision and values")
        try await expectError("Forbidden") { _ = try await helm(prod).detail(prodReleases[0], tab: .manifest, revision: nil) }
        print("PASS CronJob timing and suspension, scoped presets, filters, columns, snapshots and read-only Helm")
    }
}
