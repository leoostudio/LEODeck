import Foundation

extension MaintenanceSmoke {
    static func verifyResourceMutations(in root: URL) async throws {
        let executable = root.appendingPathComponent("kubectl-resource-mutations.py").path
        let state = root.appendingPathComponent("mutation-state.json")
        func request(_ action: ResourceMutation, _ kind: DesktopResourceKind, _ kindName: String,
                     _ contextName: String = "dev-fixture") -> ResourceMutationRequest {
            let context = KubernetesContext(name: contextName, context: .init(cluster: contextName, user: "fixture", namespace: "qa"))
            let connection = DesktopConnection(context: context, executable: executable, environment: ["PATH": fixturePath])
            let reference = DesktopResourceReference(kind: kind, name: "worker", namespace: "qa",
                                                     uid: "\(contextName)-qa-\(kindName)-worker")
            return .init(action: action, target: .init(connection: connection, resource: reference), workspaceNamespace: .named("qa"))
        }
        try Data(#"{"deployment_reply":"conflict"}"#.utf8).write(to: state)
        let edit = request(.editYAML, .deployments, "Deployment")
        let first = try await ResourceMutations.prepare(edit)
        let yaml = first.yaml!
        check(yaml.contains("containers:") && !yaml.contains("status:") && !yaml.contains("preserve-me"),
              "render real YAML arrays and omit data owned by the server")
        do {
            _ = try await ResourceMutations.review(yaml.replacingOccurrences(of: "name: worker", with: "name: other"), preview: first)
            check(false, "resource YAML preview rejects changed identity")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["metadata", "name"] && issue.position != nil, "resource YAML preview locates protected fields")
        }
        let invalid = try await ResourceMutations.review(yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: many"), preview: first)
        try await expectError("spec.replicas must be an integer") {
            _ = try await ResourceMutations.validateOnServer(invalid, request: edit, preview: first, validate: {})
        }
        let edited = yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: 3")
        let review = try await ResourceMutations.review(edited, preview: first)
        let operations = try JSONSerialization.jsonObject(with: review.patch) as! [[String: Any]]
        check(review.fields == ["spec"] && review.editedJSON != nil
              && operations.compactMap { $0["path"] as? String } == ["/metadata/uid", "/metadata/resourceVersion", "/spec/replicas"],
              "ordinary YAML uses a narrow patch guarded by UID and version tests")
        try await expectError("所选目标不一致") {
            _ = try await ResourceMutations.execute(edit, preview: first, review: review, validate: {})
        }
        let inserting = yaml.replacingOccurrences(of: "containers:\n",
            with: "containers:\n      - name: injected\n        image: fixture/server:3\n")
        let image = try await ResourceMutations.review(inserting, preview: first)
        let annotation = try await ResourceMutations.review(yaml.replacingOccurrences(of: "app.example/note: fixture", with: "app.example/replacement: changed"),
                                                            preview: first)
        let defaulted = try await ResourceMutations.validateOnServer(image, request: edit, preview: first, validate: {})
        check(defaulted.serverPreflightPassed, "a new defaulted container field is compatible with the requested image")
        for (field, proposal) in [("image", image), ("replicas", review), ("deletion", annotation)] {
            try JSONSerialization.data(withJSONObject: ["deployment_reply": "conflict", "dry_run_discard": field]).write(to: state)
            try await expectError("字段与草稿不一致") {
                _ = try await ResourceMutations.validateOnServer(proposal, request: edit, preview: first, validate: {})
            }
        }
        try Data(#"{"deployment_reply":"conflict"}"#.utf8).write(to: state)
        let checked = try await ResourceMutations.validateOnServer(review, request: edit, preview: first, validate: {})
        let afterDryRun = try await ResourceMutations.prepare(edit)
        check(checked.serverPreflightPassed && checked.patch == review.patch && afterDryRun.identity == first.identity,
              "ordinary Deployment uses the reviewed patch for dry run without modifying the object")
        do {
            _ = try await ResourceMutations.execute(edit, preview: first, review: checked, validate: {})
            check(false, "a generic 422 with a changed version must not submit a stale manifest")
        } catch ResourceMutationFailure.conflict {}
        let current = try await ResourceMutations.prepare(edit)
        check(current.identity.version == "12" && current.yaml!.contains("fixture/server:2"), "conflict carries a real remote image change")
        guard let merged = try await DesktopYAMLDraftRecovery.reconcile(previous: first, local: edited, updated: current,
                                                                         reviewedJSON: review.editedJSON) else {
            fatalError("Expected a three-way merge for concurrent replica and image changes")
        }
        check(merged.engine.conflicts.isEmpty, "independent replica and image changes merge automatically")
        let revised = try await ResourceMutations.review(merged.proposed, preview: current)
        let second = try await ResourceMutations.validateOnServer(revised, request: edit, preview: current, validate: {})
        try await expectError("只读模式") {
            _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: { throw ConfigurationFailure.readOnly })
        }
        _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: {})
        let verified = try await ResourceMutations.prepare(edit)
        check(verified.yaml!.contains("replicas: 3") && verified.yaml!.contains("fixture/server:2"),
              "a fresh review changes replicas and retains the concurrent image update")

        for mode in ["denied", "timeout", "server_timeout", "no_response", "version_only", "disconnect"] {
            var options = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
            options["deployment_reply"] = mode
            try JSONSerialization.data(withJSONObject: options).write(to: state)
            let before = try await ResourceMutations.prepare(edit)
            let text = before.yaml!.replacingOccurrences(of: "replicas: 3", with: "replicas: 4")
            let local = try await ResourceMutations.review(text, preview: before)
            let ready = try await ResourceMutations.validateOnServer(local, request: edit, preview: before, validate: {})
            do {
                _ = try await ResourceMutations.execute(edit, preview: before, review: ready, validate: {})
                check(mode == "disconnect", "only a matching read-back confirms an interrupted manifest write")
            } catch ResourceMutationFailure.manifestUnverified {
                check(["timeout", "server_timeout", "no_response", "version_only"].contains(mode)
                      && ResourceMutationFailure.manifestUnverified.maintenanceOutcome == .attention,
                      "a timeout or an unrelated resourceVersion change stays unverified")
            } catch let error as DesktopReadError {
                check(mode == "denied" && error.localizedDescription.contains("admission webhook denied"),
                      "explicit admission rejection takes precedence over quoted transport failures")
            }
        }

        let denied = request(.editYAML, .deployments, "Deployment", "prod-fixture")
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }

        let api = DesktopAPIResource(name: "widgets", kind: "Widget", group: "example.test", version: "v1", namespaced: true)
        let custom = request(.editYAML, .discovered(api), "Widget")
        let crd = try await ResourceMutations.prepare(custom)
        let crdEdit = try await ResourceMutations.review(crd.yaml!.replacingOccurrences(of: "safe: true", with: "safe: false"), preview: crd)
        let crdOperations = try JSONSerialization.jsonObject(with: crdEdit.patch) as! [[String: Any]]
        check(crdOperations.last?["path"] as? String == "/spec/payload", "array edits remain atomic under the version test")
        let crdReady = try await ResourceMutations.validateOnServer(crdEdit, request: custom, preview: crd, validate: {})
        _ = try await ResourceMutations.execute(custom, preview: crd, review: crdReady, validate: {})

        let ingress = request(.editIngress, .ingresses, "Ingress")
        let loadedIngress = try await ResourceMutations.prepare(ingress)
        var draft = try IngressDraft(original: loadedIngress.original!)
        let initial = draft.configuration
        check(IngressConfiguration.grouped(initial.rules).map(\.id) == ["shop.example.com", ""] &&
              initial.rules.last?.path == "" && initial.bindings(for: "").isEmpty &&
              initial.bindings(for: "shop.example.com").map(\.secretName) == ["shop-tls"],
              "Ingress groups Host routes and keeps controller TLS distinct from explicit bindings")
        let wildcard = IngressConfiguration(spec: ["tls": [["hosts": ["*.example.com"], "secretName": "wildcard-tls"]]])
        check(wildcard.bindings(for: "shop.example.com").count == 1 &&
              wildcard.bindings(for: "admin.shop.example.com").isEmpty, "Ingress wildcard TLS covers a single host label")
        let apiRoute = initial.rules[0]
        try await expectError("路径必须以") {
            try draft.setRule(apiRoute, host: apiRoute.host, path: "bad", type: .prefix, backend: apiRoute.backend!)
        }
        let namedPort = try IngressConfiguration.Backend.service(name: "shop-api", port: "web")
        try draft.setRule(apiRoute, host: "api.example.com", path: "/v2", type: .exact, backend: namedPort)
        let newService = try IngressConfiguration.Backend.service(name: "shop-web", port: "80")
        try draft.setRule(nil, host: "shop.example.com", path: "/", type: .prefix, backend: newService)
        try draft.setTLS(initial.tls[0], hosts: ["api.example.com"], secret: "rotated-tls")
        try draft.setController(className: "internal", defaultBackend: newService)
        let localIngress = try await ResourceMutations.review(draft, preview: loadedIngress)
        let reviewedIngress = try await ResourceMutations.validateOnServer(localIngress, request: ingress,
                                                                           preview: loadedIngress, validate: {})
        let routeChanges = reviewedIngress.ingressChanges.first { $0.id == "rules" }
        check(reviewedIngress.fields == ["spec.ingressClassName", "spec.rules", "spec.tls", "spec.defaultBackend"] &&
              reviewedIngress.before.contains("/api") && reviewedIngress.after.contains("/v2") &&
              reviewedIngress.after.contains("rotated-tls") && !reviewedIngress.after.contains("fixtureUnrelated") &&
              routeChanges?.removed.count == 1 && routeChanges?.removed.first?.contains("/api") == true &&
              routeChanges?.added.count == 2 && routeChanges?.added.contains(where: { $0.contains("shop-api:web") }) == true,
              "Ingress previews the changed spec fields before submission")
        let beforeApply = try await ResourceMutations.prepare(ingress)
        check(beforeApply.original == loadedIngress.original, "Ingress staging and review do not write to the cluster")
        try await expectError("资源身份") {
            _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: nil, validate: {})
        }
        _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: reviewedIngress, validate: {})
        let afterApply = try await ResourceMutations.prepare(ingress)
        let saved = try IngressDraft(original: afterApply.original!).configuration
        check(saved.defaultBackend == newService && saved.rules.count == 4 &&
              saved.rules.contains { $0.path == "/v2" && $0.host == "api.example.com" && $0.backend == namedPort } &&
              saved.rules.contains { $0.path == "/assets" && $0.backend == initial.rules[1].backend } &&
              saved.tls.last == initial.tls.last && afterApply.yaml?.contains("fixtureUnrelated") == true,
              "Ingress save preserves untouched resource backends, TLS bindings and other spec fields")
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: reviewedIngress, validate: {})
        }
        print("PASS Ingress Host grouping, staged rule and TLS edits, default backend, diff preview and stale-write protection")

        let delete = request(.delete, .pods, "Pod")
        let deletion = try await ResourceMutations.prepare(delete)
        check(deletion.podController == "ReplicaSet/worker-75f", "Pod deletion shows the controller from the identity-checked preview")
        _ = try await ResourceMutations.execute(delete, preview: deletion, review: nil, validate: {})
        let trigger = request(.triggerCronJob, .cronjobs, "CronJob")
        let cron = try await ResourceMutations.prepare(trigger)
        let jobName = cron.jobName!
        let persisted = try String(contentsOf: state, encoding: .utf8)
        let beforeCreation = try JSONSerialization.jsonObject(with: Data(persisted.utf8)) as! [String: Any]
        var change = beforeCreation
        change["dev-fixture/qa/CronJob/version"] = 12
        try JSONSerialization.data(withJSONObject: change).write(to: state)
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(trigger, preview: cron, review: nil, validate: {})
        }
        let updated = try await ResourceMutations.prepare(trigger)
        check(updated.jobName == jobName, "reload keeps the same explicit Job identity")
        let creation = try await ResourceMutations.execute(trigger, preview: updated, review: nil, validate: {})
        check(creation.contains(jobName), "confirm created Job response")
        let lines = try String(contentsOf: root.appendingPathComponent("mutation-calls.jsonl"), encoding: .utf8)
        let calls = try lines.split(whereSeparator: \.isNewline).map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        let writes = calls.filter { ["patch", "delete", "create"].contains($0["command"] as? String ?? "")
            && !($0["args"] as! [String]).contains("--dry-run=server") }
        check(writes.count == 13 && writes.allSatisfy { $0["context"] as? String == "dev-fixture" && $0["namespace"] as? String == "qa" },
              "no duplicate writes on disconnect, rejected dry runs, read-only targets or stale CronJobs")
        try await verifyBatchJobReplies(trigger.target, in: root)
    }

    static func verifyP2(in root: URL) async throws {
        let fixture = root.appendingPathComponent("kubectl-p2.py").path
        let state = root.appendingPathComponent("p2-state.json")
        try Data(#"{"pdb_once":true}"#.utf8).write(to: state)
        func connection(_ name: String) -> DesktopConnection {
            let context = KubernetesContext(name: name, context: .init(cluster: name, user: "test", namespace: "qa"))
            return .init(context: context, executable: fixture, environment: ["PATH": fixturePath])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let pods = try await DesktopResourceReader.list(.pods, in: dev, namespace: .named("qa"))
        let batch = BatchResourceRequest(action: .delete, connection: dev, namespace: .named("qa"), resources: pods.map(\.reference))
        var successes: [String] = []
        var failures: [String] = []
        var skipped: [String] = []
        for pod in pods {
            do {
                let item = try await BatchResourceOperations.prepare(pod.reference, request: batch)
                do {
                    _ = try await BatchResourceOperations.execute(item, validate: {})
                    successes.append(pod.name)
                } catch {
                    check(error.localizedDescription.contains("确认后已变更"), "batch runtime conflict is explicit")
                    failures.append(pod.name)
                }
            } catch {
                check(error.localizedDescription.contains("权限不足"), "unauthorized item is blocked by preflight")
                skipped.append(pod.name)
            }
        }
        check(successes == ["alpha", "charlie"] && failures == ["bravo"] && skipped == ["delta"],
              "batch continues after an item fails")
        let sameNames = try await DesktopResourceReader.list(.pods, in: prod, namespace: .named("qa"))
        check(sameNames.map(\.name) == ["alpha", "bravo"], "other Context retains same-name resources")

        let accounts = try await DesktopResourceReader.list(.serviceaccounts, in: dev, namespace: .named("qa"))
        let grants = try await DesktopResourceRelations.load(for: accounts[0], in: dev)
        check(grants.links.contains { $0.target.namespace == "ops" && $0.target.name == "cross-binding" },
              "ServiceAccount reverse lookup across namespaces")
        let limited = try await DesktopResourceReader.list(.serviceaccounts, in: prod, namespace: .named("qa"))
        let partial = try await DesktopResourceRelations.load(for: limited[0], in: prod)
        check(partial.issue?.contains("权限不足") == true && partial.links.contains { $0.target.name == "shared-binding" },
              "partial RBAC inventory distinguishes forbidden from empty")

        let production = try await DesktopResourceReader.list(.nodes, in: prod, namespace: .all)
        let denied = NodeMaintenanceRequest(action: .cordon, target: .init(connection: prod, resource: production[0].reference))
        try await expectError("权限不足") { _ = try await NodeMaintenance.prepare(denied) }
        let nodes = try await DesktopResourceReader.list(.nodes, in: dev, namespace: .all)
        let target = MaintenanceTarget(connection: dev, resource: nodes[0].reference)
        let drain = NodeMaintenanceRequest(action: .drain, target: target)
        let review = try await NodeMaintenance.prepare(drain)
        check(review.pods.contains { $0.disposition == .evict && $0.reference.namespace == "ops" }
              && review.pods.contains { $0.reference.name == "agent" && !$0.disposition.isCandidate },
              "drain resolves actual Pod namespace and excludes DaemonSets")
        try await expectError("只读模式") {
            _ = try await NodeMaintenance.execute(drain, preview: review, validate: { throw ConfigurationFailure.readOnly })
        }
        try await expectError("PodDisruptionBudget") {
            _ = try await NodeMaintenance.execute(drain, preview: review, validate: {})
        }
        let retry = try await NodeMaintenance.prepare(drain)
        check(retry.isCordoned, "PDB rejection retains cordon")
        _ = try await NodeMaintenance.execute(drain, preview: retry, drainWait: .seconds(1), validate: {})
        let resume = NodeMaintenanceRequest(action: .uncordon, target: target)
        let scheduling = try await NodeMaintenance.prepare(resume)
        _ = try await NodeMaintenance.execute(resume, preview: scheduling, validate: {})
        let resumed = try await NodeMaintenance.prepare(resume)
        check(!resumed.isCordoned, "uncordon confirmed")
    }
}
