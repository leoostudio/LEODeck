import Foundation

@MainActor
enum ResourceApplyRegression {
    private static let deployment = """
    apiVersion: apps/v1
    kind: Deployment
    metadata: {name: leo-apply}
    spec:
      replicas: 0
      selector: {matchLabels: {app: leo-apply}}
      template:
        metadata: {labels: {app: leo-apply}}
        spec:
          containers:
          - {name: api, image: "nginx:1.26"}
    """

    private static let secret = """
    apiVersion: v1
    kind: Secret
    metadata: {name: leo-apply}
    stringData: {token: SECRET-MARKER}
    """

    private static let application = """
    \(deployment)
    ---
    apiVersion: v1
    kind: List
    items:
    - apiVersion: v1
      kind: Service
      metadata: {name: leo-apply}
      spec:
        selector: {app: leo-apply}
        ports: [{port: 80}]
    - apiVersion: v1
      kind: ConfigMap
      metadata: {name: leo-apply}
      data: {color: blue}
    ---
    \(secret)
    ---
    apiVersion: networking.k8s.io/v1
    kind: Ingress
    metadata: {name: leo-apply}
    spec:
      defaultBackend:
        service: {name: leo-apply, port: {number: 80}}
    """

    private static func verify(_ item: ResourceApply.Item, in connection: DesktopConnection) async throws {
        let result = try await ResourceApply.execute(item, in: connection) {}
        guard case .verified(let ref) = result, ref.uid?.isEmpty == false else {
            throw DesktopReadError("Apply \(item.id) \(item.issue ?? String(describing: result))")
        }
    }

    static func kind(connection: DesktopConnection, namespace: String) async throws {
        let scope = DesktopNamespace.named(namespace)
        let batch = try await ResourceApply.prepare(application, mode: .create, connection: connection, namespace: scope) {}
        MaintenanceSmoke.check(batch.map(\.id) == [3, 4, 2, 1, 5], "List expansion and dependency order")
        for item in batch {
            if !item.ready { throw DesktopReadError("Preview \(item.id): \(item.issue ?? "unavailable")") }
            MaintenanceSmoke.check(item.reference?.namespace == namespace, "D-01 explicit resolved namespace")
            try await verify(item, in: connection)
        }
        let duplicate = try await ResourceApply.prepare(deployment, mode: .create, connection: connection, namespace: scope) {}
        MaintenanceSmoke.check(duplicate.first?.action == .blocked, "D-02 create cannot replace a live object")
        let revised = deployment.replacingOccurrences(of: "nginx:1.26", with: "nginx:1.27")
        let update = try await ResourceApply.prepare(revised, mode: .apply, connection: connection, namespace: scope) {}[0]
        if !update.ready { throw DesktopReadError("Update: \(update.issue ?? "unavailable")") }
        MaintenanceSmoke.check(update.action == .update && !update.changes.isEmpty && update.after.contains("nginx:1.27"),
                               "D-03 Deployment image preview")
        MaintenanceSmoke.check(update.warnings.contains { $0.contains("JSON Patch") }, "image patch is explicit in the preview")
        try await verify(update, in: connection)
        let unchanged = try await ResourceApply.prepare(revised, mode: .apply, connection: connection, namespace: scope) {}[0]
        MaintenanceSmoke.check(unchanged.action == .unchanged && !unchanged.ready, "D-04 skip unchanged")
        guard case .failed = try await ResourceApply.execute(update, in: connection, validate: {}) else {
            fatalError("D-08 stale resourceVersion")
        }
    }

    static func run(in root: URL) async throws {
        let state = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let context = KubernetesContext(name: "apply-fixture", context: .init(cluster: "fixture", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: root.appendingPathComponent("kubectl-apply.py").path,
            environment: ["PATH": MaintenanceSmoke.fixturePath, "APPLY_STATE": state.path])
        let writes = state.appendingPathComponent("writes")
        func count() -> Int { (try? String(contentsOf: writes, encoding: .utf8).split(separator: "\n").count) ?? 0 }
        func config(_ name: String) -> String { "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: \(name)}" }
        func preview(_ source: String, _ scope: DesktopNamespace = .named("qa"), _ mode: ResourceApply.Mode = .create,
                     only ids: Set<Int>? = nil) async throws -> [ResourceApply.Item] {
            try await ResourceApply.prepare(source, mode: mode, connection: connection, namespace: scope, retryIDs: ids) {}
        }
        let sample = (1...50).map { config("fixture-\($0)") }.joined(separator: "\n---\n")
        let documents = try await ConfigurationYAMLParser.manifests(sample)
        MaintenanceSmoke.check(documents.count == 50 && documents.last?.fields[[]]?.line == 197, "50 document source locations")
        let fifty = try await preview(sample)
        MaintenanceSmoke.check(fifty.count == 50 && fifty.allSatisfy(\.ready) && count() == 0, "50 resource batch preview without writes")
        try await ResourceApply.validateSyntax(#"{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"job"}}"#)
        for source in ["", "---", "apiVersion: v1", config("one") + "\nkind: Secret",
                       config("one") + "\nstatus: {}", config("one") + "\ndata: &secret {}",
                       "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: foo, uid: bad}"] {
            do {
                try await ResourceApply.validateSyntax(source)
                fatalError("Invalid manifest accepted")
            } catch {}
        }
        let widget = "apiVersion: fixture.test/v1\nkind: Widget\nmetadata: {name: example}\nspec: {size: 2}"
        do {
            _ = try await preview(widget + "\n---\n" + widget.replacingOccurrences(of: "/v1", with: "/v2"))
            fatalError("Duplicate versions of the same target accepted")
        } catch let error as YAMLDiagnostic {
            MaintenanceSmoke.check(error.position?.line == 8, "duplicate version points at second document name")
        }
        let unknown = try await preview(widget.replacingOccurrences(of: "/v1", with: "/v3"))
        let pruned = try await preview(widget.replacingOccurrences(of: "example", with: "pruned"))
        let unscoped = try await preview(config("one"), .all)
        let different = try await preview(config("one, namespace: ops"))
        let restricted = try await preview(config("one, namespace: qa"), .configured(["ops"]))
        let cluster = try await preview("apiVersion: v1\nkind: Namespace\nmetadata: {name: sandbox, namespace: qa}")
        let reserved = try await preview("apiVersion: v1\nkind: Namespace\nmetadata: {name: sandbox, labels: {test.k8s.io/role: user}}")
        let system = try await preview("apiVersion: v1\nkind: Namespace\nmetadata: {name: kube-example}")
        MaintenanceSmoke.check([unknown, pruned, unscoped, different, restricted, cluster, reserved, system].allSatisfy { $0.first?.action == .blocked },
                               "unknown API, schema pruning and invalid scopes block")
        let sameName = try await preview(config("one, namespace: qa") + "\n---\n" + config("one, namespace: ops"), .configured(["qa", "ops"]))
        MaintenanceSmoke.check(sameName.compactMap { $0.reference?.namespace } == ["qa", "ops"], "independent namespaces")
        let partial = try await preview(widget + "\n---\n" + config("bad"))
        MaintenanceSmoke.check(partial.filter(\.ready).count == 1 && partial.contains { $0.action == .blocked && $0.issue?.contains("SECRET-MARKER") == false },
                               "partial failure and sanitized webhook output")
        MaintenanceSmoke.check(count() == 0, "dry runs never persist")
        let history = CommandHistoryStore(directory: state)
        try await CommandHistory.$testStore.withValue(history) {
            try await kind(connection: connection, namespace: "qa")
        }
        let entries = try await history.entries()
        let database = state.appendingPathComponent("Command History/history.sqlite")
        let bytes = try Data(contentsOf: database)
        let marker = "SECRET-MARKER"
        let recorded = String(decoding: bytes, as: UTF8.self) + String(describing: entries)
        MaintenanceSmoke.check(!entries.isEmpty && !recorded.contains(marker)
            && !recorded.contains(Data(marker.utf8).base64EncodedString()), "D-11 command history never records Secret values")
        let mixed = deployment.replacingOccurrences(of: "replicas: 0", with: "replicas: 2")
        let mixedResult = try await preview(mixed, .named("qa"), .apply)
        MaintenanceSmoke.check(mixedResult.first?.action == .blocked, "mixed changes must use SSA and respect conflicts")
        let shared = state.appendingPathComponent("shared")
        try Data().write(to: shared)
        let conflict = try await preview(deployment, .named("qa"), .apply)
        MaintenanceSmoke.check(conflict.first?.action == .blocked && conflict.first?.issue?.contains(#".containers[name="api"].image"#) == true,
                               "D-06 shared ownership must not patch and the SSA field path is visible")
        try FileManager.default.removeItem(at: shared)
        let updated = try await preview(secret.replacingOccurrences(of: "SECRET-MARKER", with: "fixture-change"), .named("qa"), .apply)[0]
        let display = updated.before + updated.after + String(describing: updated.changes)
        for text in ["SECRET-MARKER", "fixture-change"] {
            MaintenanceSmoke.check(!display.contains(text) && !display.contains(Data(text.utf8).base64EncodedString()), "D-11 masked Secret")
        }
        try await verify(updated, in: connection)
        guard case .failed = try await ResourceApply.execute(updated, in: connection, validate: {}) else {
            fatalError("D-08 stale Secret patch must not be reused")
        }
        let namespace = "apiVersion: v1\nkind: Namespace\nmetadata: {name: sandbox}"
        let namespaceItem = try await preview(namespace)[0]
        try await verify(namespaceItem, in: connection)
        let unchangedNamespace = try await preview(namespace, .all, .apply)
        MaintenanceSmoke.check(unchangedNamespace.first?.action == .unchanged, "cluster-scoped Apply resolves without a namespace")
        let labelChange = namespace.replacingOccurrences(of: "sandbox}", with: "sandbox, labels: {test.k8s.io/role: user}}")
        let blocked = try await preview(labelChange, .all, .apply)
        MaintenanceSmoke.check(blocked.first?.action == .blocked, "Namespace reserved label changes are protected")
        let staleCreate = try await preview(config("raced"), .named("qa"), .apply)[0]
        try await verify(staleCreate, in: connection)
        guard case .failed = try await ResourceApply.execute(staleCreate, in: connection, validate: {}) else {
            fatalError("D-07 create must not upsert")
        }
        let plan = ["first", "second", "newer", "pending"].map(config).joined(separator: "\n---\n")
        let batch = try await preview(plan)
        let before = count()
        for item in batch.prefix(2) { try await verify(item, in: connection) }
        guard case .failed = try await ResourceApply.execute(batch[2], in: connection, validate: {}) else { fatalError("D-06 conflict") }
        let retry = try await preview(plan, only: [3])
        MaintenanceSmoke.check(retry.map(\.id) == [3], "retry only failed item")
        do {
            _ = try await ResourceApply.execute(batch[3], in: connection) { throw ResourceMutationFailure.changedScope }
            fatalError("changed scope must stop")
        } catch {}
        let deny = state.appendingPathComponent("deny")
        try Data().write(to: deny)
        let denied = try await preview(config("denied"))
        MaintenanceSmoke.check(denied.first?.action == .blocked && count() == before + 2, "D-05 permission and stop preserve first two writes")
        try FileManager.default.removeItem(at: deny)
        for name in ["unreadable", "lost-reply"] {
            let item = try await preview(config(name))[0]
            guard case .unverified = try await ResourceApply.execute(item, in: connection, validate: {}) else {
                fatalError("D-12 read failure and ambiguous write do not retry")
            }
        }
        print("PASS manifest validation, discovery, create, Apply, masked Secrets, ordered batch and retry")
    }
}
