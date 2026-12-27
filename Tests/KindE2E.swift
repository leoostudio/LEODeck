import Foundation

@MainActor
enum KindE2E {
    private static let qa = "e2e-qa"
    private static let ops = "e2e-ops"

    static func run(in root: URL) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let context = environment["LEODECK_KIND_E2E_CONTEXT"], context.hasPrefix("kind-leodeck-e2e-"),
              let executable = environment["LEODECK_KIND_E2E_KUBECTL"],
              let adminConfig = environment["LEODECK_KIND_E2E_ADMIN"],
              let readerConfig = environment["LEODECK_KIND_E2E_READER"],
              FileManager.default.isReadableFile(atPath: adminConfig),
              FileManager.default.isReadableFile(atPath: readerConfig),
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw DesktopReadError("Run scripts/test-kind-e2e.command to provision the test cluster.")
        }
        let directory = root.appendingPathComponent("kind-e2e")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let admin = Kubectl(executable: executable, context: context, config: adminConfig,
                            cache: directory.appendingPathComponent("admin-cache").path)
        let reader = Kubectl(executable: executable, context: context, config: readerConfig,
                             cache: directory.appendingPathComponent("reader-cache").path)
        let wrapper = directory.appendingPathComponent("kubectl")
        let cache = directory.appendingPathComponent("workspace-cache").path
        try Data("#!/bin/sh\nexec \(Shell.quote(executable)) --cache-dir=\(Shell.quote(cache)) \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        let files = EnvironmentFiles(directory: directory)
        var preferences = Preferences()
        preferences.kubeconfig = readerConfig
        preferences.contextName = context
        preferences.kubectlExecutable = wrapper.path
        try files.save(preferences)
        let model = WorkbenchModel(files: files)
        await model.refresh()
        guard let active = model.activeContext, active.name == context else {
            throw DesktopReadError("Could not load the restricted kind context.")
        }
        if let peer = environment["LEODECK_KIND_E2E_PEER"] {
            for target in model.contexts where target.name == context || target.name == peer {
                try check(model.saveContextSettings(displayName: nil, readOnly: false, defaultNamespace: .set("default"),
                    namespaceChanges: ["default": .init(includeInSettings: true)], for: model.contextScope(for: target)),
                    "Could not configure the default namespace for the isolation test")
            }
        } else {
            try check(model.saveContextSettings(displayName: nil, readOnly: false, defaultNamespace: .set(qa),
                namespaceChanges: [qa: .init(includeInSettings: true), ops: .init(includeInSettings: true)],
                for: model.contextScope(for: active)), "Could not configure test namespaces.")
        }

        let suite = "KindE2E." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Could not isolate test defaults.") }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: defaults))
        defer {
            workspace.close()
            defaults.removePersistentDomain(forName: suite)
        }
        workspace.synchronize(with: model)
        guard let connection = workspace.connection, connection.context.name == context else {
            throw DesktopReadError("Could not open a workspace for the kind context.")
        }
        if let peer = environment["LEODECK_KIND_E2E_PEER"] {
            guard peer == context + "-peer", let other = model.contexts.first(where: { $0.name == peer }) else {
                throw DesktopReadError("Missing isolated peer cluster")
            }
            let second = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: defaults))
            defer { second.close() }
            second.setContext(other, workbench: model)
            try await verifyWindowIsolation(workspace, second, model: model, primary: context, peer: peer)
            return
        }
        if environment["LEODECK_CRASHLOOP_KIND_ONLY"] == "1" {
            try await CrashLoopKindE2E.run(workspace, model: model, connection: connection, admin: admin,
                                          reader: reader, directory: directory, image: environment["LEODECK_CRASHLOOP_TEST_IMAGE"])
            return
        }
        try await verifyClusterWorkbenchWrites(admin: admin, restricted: connection, executable: wrapper.path, in: directory)
        try await verifyNamespaceAccess(workspace, connection: connection, admin: admin, reader: reader)
        try await verifySecretWrites(workspace, connection: connection, model: model, admin: admin, in: directory)
        try await verifyPodLogs(workspace, reader: reader)
        try await verifyCronJob(workspace, connection: connection, model: model, admin: admin, reader: reader)
        try await verifyGroupLogs(workspace, admin: admin)
        try await verifyPullFailure(workspace, connection: connection, admin: admin)
    }

    private static func verifyWindowIsolation(_ first: DesktopWorkspace, _ second: DesktopWorkspace,
                                              model: WorkbenchModel, primary: String, peer: String) async throws {
        let windows = [(first, primary), (second, peer)]
        for (window, _) in windows {
            try check(window.namespace == .named("default") || window.setNamespace(.named("default")),
                      "Could not select the test namespace")
            window.presentResourceCreation(.blank)
        }
        guard let a = first.dialogs.resourceCreation, let b = second.dialogs.resourceCreation,
              a.id != b.id, a.connection.context.name == primary, b.connection.context.name == peer,
              a.connection.context.context.cluster != b.connection.context.context.cluster else {
            throw DesktopReadError("Expected two independent drafts on different clusters")
        }
        first.dialogs.editorSession.protect(a.id, active: true)
        second.dialogs.editorSession.protect(b.id, active: true)
        try check(!second.dialogs.editorSession.protects(a.id) && !first.dialogs.editorSession.protects(b.id),
                  "Another window inherited a creation draft")
        let name = "window-isolation"
        var uids: [String] = []
        for (window, request) in [(first, a), (second, b)] {
            func validate() throws {
                guard window.creationIsCurrent(request, workbench: model) else { throw CancellationError() }
            }
            let source = """
            apiVersion: v1
            kind: ConfigMap
            metadata: {name: \(name), namespace: default}
            data: {source: \(request.connection.context.name)}
            """
            let items = try await ResourceApply.prepare(source, mode: .create, connection: request.connection,
                                                        namespace: request.namespace, validate: validate)
            guard let item = items.first, item.ready,
                  case .verified(let ref) = try await ResourceApply.execute(item, in: request.connection, validate: validate),
                  let uid = ref.uid else { throw DesktopReadError(items.first?.issue ?? "Isolated creation failed") }
            uids.append(uid)
        }
        try check(Set(uids).count == 2, "Same-name resources shared a UID")
        for (index, pair) in windows.enumerated() {
            let (window, expected) = pair
            guard let live = window.connection, live.context.name == expected else { throw CancellationError() }
            let value = try await DesktopResourceReader.text(["get", "configmap/" + name, "-n", "default",
                "-o", "jsonpath={.metadata.uid}/{.data.source}"], in: live)
            try check(value.trimmed == uids[index] + "/" + expected, "Cross-cluster read or write")
        }
        print("PASS kind E2E: independent drafts, same-name writes and UID readback across two clusters")
    }

    private static func verifySystemResources(_ connection: DesktopConnection, restricted: DesktopConnection,
                                              namespace: String, admin: Kubectl, directory: URL) async throws {
        let discovery = DesktopResourceReference(kind: .clusterroles, name: "system:discovery", namespace: "", uid: nil)
        let role = try await DesktopResourceReader.row(discovery, in: connection)
        let yaml = try await DesktopResourceReader.text(["get", discovery.qualifiedName, "-o", "yaml"], in: connection)
        let basic = try await DesktopResourceReader.row(.init(kind: .clusterroles, name: "system:basic-user",
            namespace: "", uid: nil), in: connection)
        try check(yaml.contains(discovery.name) && basic.access?.rules.isEmpty == false, "System role YAML and rules")
        let links = try await DesktopRBACDetails.relations(for: role, in: connection)
        guard let target = links.links.first(where: { $0.target.kind == .clusterrolebindings && $0.target.name == discovery.name }) else {
            throw DesktopReadError("Missing reverse role binding")
        }
        let binding = try await DesktopResourceReader.row(target.target, in: connection)
        let reverse = try await DesktopRBACDetails.relations(for: binding, in: connection)
        try check(reverse.links.contains { $0.target.name == discovery.name && $0.target.kind == .clusterroles },
                  "System binding resolves to its role")
        let api = DesktopAPIResource(name: "clusterroles", kind: "ClusterRole", group: discovery.kind.apiGroup,
                                     version: "v1", namespaced: false)
        let version = DesktopCustomResourceCatalog.Version(name: api.version, served: true, storage: true, api: api,
                                                          columns: [], schema: [], specializedKind: .clusterroles)
        let roles = try await DesktopCustomResourceCatalog.list(version, in: connection, namespace: .all)
        try check(roles.contains { $0.row.name == discovery.name }, "All APIs includes system roles")
        print("PASS kind E2E: built-in RBAC names, YAML, rules, reverse bindings and API catalog")

        let denied = try await ResourceApply.prepare("apiVersion: v1\nkind: ConfigMap\nmetadata: {name: denied}",
            mode: .create, connection: restricted, namespace: .named(qa)) {}
        try check(denied.first?.action == .blocked && denied.first?.issue != nil, "Restricted preview cannot write")
        let manifest = directory.appendingPathComponent("widgets.yaml")
        try Data("""
        apiVersion: apiextensions.k8s.io/v1
        kind: CustomResourceDefinition
        metadata: {name: widgets.testing.example.com}
        spec:
          group: testing.example.com
          names: {kind: Widget, plural: widgets, singular: widget}
          scope: Namespaced
          versions:
          - name: v1
            served: true
            storage: true
            schema:
              openAPIV3Schema:
                type: object
        """.utf8).write(to: manifest)
        try await admin.call(["create", "-f", manifest.path])
        try await admin.call(["wait", "--for=condition=Established", "crd/widgets.testing.example.com", "--timeout=15s"])
        let source = "apiVersion: testing.example.com/v1\nkind: Widget\nmetadata: {name: example}"
        let scope = DesktopNamespace.named(namespace)
        let items = try await ResourceApply.prepare(source, mode: .create, connection: connection, namespace: scope) {}
        guard let item = items.first, item.ready else { throw DesktopReadError(items.first?.issue ?? "Widget preview failed") }
        guard case .verified(let ref) = try await ResourceApply.execute(item, in: connection, validate: {}) else {
            throw DesktopReadError("Widget creation failed")
        }
        let catalog = try await DesktopAPIResource.discover(in: connection)
        guard let widget = catalog.resources.first(where: { $0.argument == "widgets.v1.testing.example.com" }) else {
            throw DesktopReadError("Widget missing from API discovery")
        }
        let rows = try await DesktopResourceReader.list(.discovered(widget), in: connection, namespace: scope)
        let matches = DesktopResourceSearchInventory(rows).matches(name: "group:testing.example.com example", labels: [])
        let detail = try await DesktopResourceReader.row(ref, in: connection)
        try check(matches.first?.reference.uid == detail.reference.uid && detail.reference.uid != nil, "Widget search and detail")
        try await admin.call(["-n", namespace, "delete", "widgets.testing.example.com", "example", "--wait=true"])
        let fresh = try await ResourceApply.prepare(source, mode: .create, connection: connection, namespace: scope) {}
        guard let newItem = fresh.first, case .verified(let replacement) = try await ResourceApply.execute(newItem, in: connection, validate: {}),
              replacement.uid != ref.uid else { throw DesktopReadError("Expected replacement with a new UID") }
        do {
            _ = try await DesktopResourceReader.row(ref, in: connection)
            throw DesktopReadError("A stale UID opened a replacement object")
        } catch ResourceMutationFailure.targetChanged {}
        print("PASS kind E2E: restricted manifest preview, CRD creation, discovery, Finder and UID replacement")
    }

    private static func verifyClusterWorkbenchWrites(admin: Kubectl, restricted: DesktopConnection, executable: String, in directory: URL) async throws {
        let connection = DesktopConnection(
            context: .init(name: admin.context, context: .init(cluster: admin.context, user: "kind-admin", namespace: qa)),
            executable: executable, environment: ["PATH": "/usr/bin:/bin", "KUBECONFIG": admin.config])
        let proposal = try ClusterNamespaceCreation(name: "e2e-cluster-ui", team: "platform")
        let preview = try await proposal.submit(in: connection, dryRun: true, validate: {})
        let created = try await proposal.submit(in: connection, dryRun: false, validate: {})
        try check(preview.labels["team"] == "platform" && created.labels["team"] == "platform"
            && created.reference.uid != nil, "Preview and create the namespace with a real API server.")
        let namespace = proposal.name
        try await verifySystemResources(connection, restricted: restricted, namespace: namespace, admin: admin, directory: directory)
        var template = KubernetesResourceTemplate()
        template.includeService = true
        let yaml = try await template.yaml(namespace: namespace)
        let previews = try await ResourceApply.prepare(yaml, mode: .create, connection: connection, namespace: .named(namespace)) {}
        try check(previews.count == 2 && previews.allSatisfy(\.ready),
                  "Template preview failed " + previews.compactMap(\.issue).joined(separator: ", "))
        try await ResourceApplyRegression.kind(connection: connection, namespace: namespace)
        print("PASS kind E2E: five manifests, image apply, duplicate protection and stale preview")
        try await OperationPolicyRegression.kind(connection: connection, namespace: namespace)
        let manifest = directory.appendingPathComponent("cluster-workbench.json")
        try Data(#"""
        {"apiVersion":"v1","kind":"List","items":[
          {"apiVersion":"v1","kind":"ResourceQuota","metadata":{"name":"budget"},"spec":{"hard":{"pods":"12"}}},
          {"apiVersion":"v1","kind":"ResourceQuota","metadata":{"name":"empty-budget"},"spec":{}},
          {"apiVersion":"autoscaling/v2","kind":"HorizontalPodAutoscaler","metadata":{"name":"api"},
           "spec":{"scaleTargetRef":{"apiVersion":"apps/v1","kind":"Deployment","name":"api"},"minReplicas":1,"maxReplicas":5,
               "metrics":[{"type":"Resource","resource":{"name":"cpu","target":{"type":"Utilization","averageUtilization":65}}}]}}
        ]}
        """#.utf8).write(to: manifest)
        try await admin.call(["-n", namespace, "create", "-f", manifest.path])
        func edit(_ reference: DesktopResourceReference, _ mode: ClusterResourceEditMode,
                  change: (inout ClusterResourceDraft) -> Void) async throws -> DesktopResourceRow {
            let request = ResourceMutationRequest(action: .editYAML, target: .init(connection: connection, resource: reference),
                                                  workspaceNamespace: .named(namespace), clusterEditMode: mode)
            let before = try await ResourceMutations.prepare(request)
            var draft = try ResourceMutations.clusterDraft(mode, preview: before)
            change(&draft)
            let review = try ResourceMutations.review(draft, preview: before)
            let server = try await ResourceMutations.validateOnServer(review, request: request, preview: before, validate: {})
            _ = try await ResourceMutations.execute(request, preview: before, review: server, validate: {})
            return try await DesktopResourceReader.row(reference, in: connection)
        }
        let labeled = try await edit(created.reference, .labels) { $0.labelText = "team=sre" }
        try check(labeled.labels["team"] == "sre" && labeled.labels["kubernetes.io/metadata.name"] == namespace,
                  "The namespace label edit preserves Kubernetes-owned metadata.")
        let quotaScope = DesktopNamespace.named(namespace)
        let initialQuotas = try await DesktopResourceQuota.list(in: connection, namespace: quotaScope)
        try check(initialQuotas.contains { $0.metadata.name == "empty-budget" && $0.hardLimits.isEmpty },
                  "An API quota without hard limits does not prevent the inventory from loading.")
        guard let quota = initialQuotas.first(where: { $0.metadata.name == "budget" }) else {
            throw DesktopReadError("Could not load the test quota.")
        }
        _ = try await edit(quota.reference, .quota) { $0.fields[0].value = "16" }
        let quotas = try await DesktopResourceQuota.list(in: connection, namespace: quotaScope)
        try check(quotas.first(where: { $0.metadata.name == "budget" })?.hardLimits["pods"] == "16",
                  "The real ResourceQuota accepts and retains its new hard limit.")
        guard let hpa = try await DesktopResourceReader.list(.horizontalpodautoscalers, in: connection, namespace: quotaScope).first else {
            throw DesktopReadError("Could not load the test HPA.")
        }
        let updated = try await edit(hpa.reference, .autoscaler) { draft in
            draft.fields[1].value = "8"
            draft.fields[3].value = "70"
        }
        try check(updated.autoscaler?.maximum == 8 && updated.autoscaler?.metrics.first?.goal == "70",
                  "The real autoscaling/v2 API accepts the typed policy change.")
        print("PASS kind E2E: server dry run and live namespace, labels, quota, and HPA writes")
    }

    private static func verifySecretWrites(_ workspace: DesktopWorkspace, connection: DesktopConnection,
                                           model: WorkbenchModel, admin: Kubectl, in directory: URL) async throws {
        try check(workspace.setNamespace(.named(qa)), "Could not select QA for Secret saves.")
        guard let scope = model.lookupScope(for: connection.context, namespace: qa), scope.connection == connection else {
            throw DesktopReadError("Could not resolve the workspace's QA write connection.")
        }
        let resource = KubernetesResource(kind: .secret, name: "configuration-write")
        let isCurrent = { workspace.namespace == .named(qa) && workspace.matches(connection, workbench: model) }
        func save(_ review: ConfigurationReview) async throws -> KubernetesConfiguration {
            try await model.saveConfiguration(review.hidingSecretValues(), resource: resource, in: scope, validate: isCurrent)
        }
        try await admin.call(["-n", ops, "create", "secret", "generic", resource.name, "--from-literal=keep=ops-value"])
        let draft = KubernetesConfiguration.newDraft(for: resource, in: scope)
        let created = try await save(draft.review([], operation: .create))
        try check(created.metadata.namespace == qa && created.data?.isEmpty != false, "Create an empty QA Secret.")
        try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)

        // A client can represent the empty map explicitly even though the server omits it when applying a patch.
        let empty = KubernetesConfiguration(kind: created.kind, metadata: created.metadata, type: created.type,
                                            data: [:], binaryData: nil, immutable: created.immutable)
        var entry = ConfigurationEntry(section: .data, format: .text, key: "first.key", value: "fixture value")
        let added = try await save(empty.reviewEntry(entry, replacing: nil))
        try check(added.data?[entry.key] == Data(entry.value.utf8).base64EncodedString(), "Save the first key.")

        let other = ConfigurationEntry(section: .data, format: .base64, key: "keep", value: "//8=")
        let withOther = try await save(added.reviewEntry(other, replacing: nil))
        try check(withOther.data?[other.key] == other.value, "Save binary data with a slash in its Base64 value.")
        entry.value = "updated fixture\n"
        let changed = try await save(withOther.reviewEntry(entry, replacing: entry.configurationKey))
        try check(changed.data?[other.key] == withOther.data?[other.key] &&
                  changed.data?[entry.key] == Data(entry.value.utf8).base64EncodedString(), "Change only the selected key.")
        do {
            _ = try await save(withOther.reviewRemoving(entry.configurationKey))
            throw DesktopReadError("A stale Secret patch should fail.")
        } catch ConfigurationFailure.conflict {}

        entry.value = "updated through the copied command"
        let review = try changed.reviewEntry(entry, replacing: entry.configurationKey)
        guard let command = review.terminalCommand(in: scope), let template = review.terminalPatchTemplate else {
            throw DesktopReadError("Could not build the copied Secret patch.")
        }
        let patch = template.replacingOccurrences(of: "<BASE64>", with: Data(entry.value.utf8).base64EncodedString())
        try Data(patch.utf8).write(to: directory.appendingPathComponent(ConfigurationReview.secretPatchFilename))
        let copy = Command(executable: "/bin/sh", arguments: ["-c", command], environment: ["PATH": "/usr/bin:/bin"],
                           workingDirectory: directory)
        let result = try await CommandRunner.runInMemory(copy)
        try check(result.succeeded, "The copied kubectl command should update the QA Secret.")
        let reloaded = try await model.loadConfiguration(resource, in: scope, validate: isCurrent)
        try check(reloaded.data?[entry.key] == Data(entry.value.utf8).base64EncodedString() &&
                  reloaded.data?[other.key] == withOther.data?[other.key], "Read back the copied command's change.")
        let opsValue = try await admin.call(["-n", ops, "get", resource.argument, "-o", "jsonpath={.data.keep}"])
        try check(opsValue == Data("ops-value".utf8).base64EncodedString(), "Leave the same-named Ops Secret unchanged.")
        try check(workspace.setNamespace(.all), "Could not restore the aggregate for Pod checks.")
        try await load(workspace)
        print("PASS kind E2E: Secret create, add, update, conflict and copied kubectl command in the selected namespace")
    }

    private static func verifyNamespaceAccess(_ workspace: DesktopWorkspace, connection: DesktopConnection,
                                              admin: Kubectl, reader: Kubectl) async throws {
        try check(workspace.setNamespace(.all), "Could not select the configured namespace aggregate.")
        let aggregate = workspace.namespace
        try await load(workspace)
        try check(Set(workspace.rows.map(\.namespace)) == [qa, ops] && Set(workspace.rows.map(\.id)).count == 2,
                  "The aggregate must contain both same-named Pods with different UIDs.")
        let qaScope = DesktopInventoryAccess.Scope.list(.pods, namespace: .named(qa))
        let opsScope = DesktopInventoryAccess.Scope.list(.pods, namespace: .named(ops))
        let aggregateScope = DesktopInventoryAccess.Scope.list(.pods, namespace: aggregate)
        _ = try await workspace.sharedResources(.pods, in: connection, namespace: .named(qa), revision: workspace.revision)
        let cachedOps = try await workspace.sharedResources(.pods, in: connection, namespace: .named(ops), revision: workspace.revision)
        let oldOpsStamp = workspace.inventoryAccess.stamp(for: opsScope)
        let oldAggregateStamp = workspace.inventoryAccess.stamp(for: aggregateScope)
        let finderPart = DesktopFinderInventoryPart(rows: cachedOps.value, ticket: oldOpsStamp.ticket)

        try await admin.call(["-n", ops, "delete", "rolebinding/read"])
        try await reader.awaitAccess(false, namespace: ops, request: ["list", "pods"])
        try await expectForbidden("The aggregate should receive a 403 for Ops.", namespace: ops) {
            _ = try await workspace.readResourceRows(.pods, in: connection, namespace: aggregate)
        }
        try check(workspace.rows.isEmpty && !oldAggregateStamp.isVisible(in: workspace.inventoryAccess)
            && !finderPart.isVisible(in: opsScope, access: workspace.inventoryAccess)
            && workspace.cachedResources(.pods, in: connection, namespace: .named(ops)) == nil
            && workspace.inventoryAccess.allows(qaScope)
            && workspace.cachedResources(.pods, in: connection, namespace: .named(qa))?.value.first?.namespace == qa,
            "An aggregate-first 403 must invalidate the denied namespace and preserve the independent QA cache.")
        try await expectForbidden("Finder must fetch and get a 403 instead of reusing its Ops cache.") {
            _ = try await workspace.sharedResources(.pods, in: connection, namespace: .named(ops),
                                                     revision: workspace.revision, freshFor: .seconds(12))
        }

        try await admin.call(["-n", ops, "create", "rolebinding", "read", "--clusterrole=e2e-read", "--serviceaccount=e2e-qa:deck-reader"])
        try await reader.awaitAccess(true, namespace: ops, request: ["list", "pods"])
        try await load(workspace)
        try check(Set(workspace.rows.map(\.namespace)) == [qa, ops] && !oldOpsStamp.isVisible(in: workspace.inventoryAccess),
                  "Restoring access must reload Ops without reviving its obsolete Finder ticket.")
        print("PASS kind E2E: aggregate-first 403, Finder cache invalidation, and namespace permission restoration")
    }

    private static func verifyPodLogs(_ workspace: DesktopWorkspace, reader: Kubectl) async throws {
        guard let row = workspace.rows.first(where: { $0.namespace == qa }) else {
            throw DesktopReadError("The QA log Pod is missing.")
        }
        workspace.openLog(row, container: "app", range: .hour)
        guard let log = workspace.logs.last else { throw DesktopReadError("The workspace did not open a log session.") }
        defer { workspace.closeLog(log) }
        try await wait("The QA container did not emit its current log.") {
            log.output.contains("qa-current") && log.output.contains("qa-tick ") && log.output.hasSuffix("\n")
        }
        log.stop()
        let original = log.output
        let originalID = log.outputID
        let retained = Set(original.split(separator: "\n"))
        guard let boundary = original.split(separator: "\n").last,
              let timestamp = boundary.split(separator: " ", maxSplits: 1).first else {
            throw DesktopReadError("The retained log does not have a timestamp boundary.")
        }
        let replay = try await reader.call(["-n", qa, "logs", "pod/audit-pod", "-c", "app",
                                            "--timestamps", "--since-time=" + timestamp])
        try check(replay.split(separator: "\n").contains(boundary), "The API server did not replay the timestamp boundary.")

        log.start(keepingOutput: true)
        try await wait("The reconnected log stream did not deliver a new record.") {
            log.output.hasPrefix(original) && log.output.hasSuffix("\n") &&
                log.output.dropFirst(original.count).split(separator: "\n").contains { !retained.contains($0) }
        }
        let appended = log.output.dropFirst(original.count).split(separator: "\n")
        try check(log.outputID == originalID && !appended.contains(where: retained.contains)
                  && !log.output.contains("ops-current"), "Reconnect duplicated a retained record or crossed namespaces.")
        log.change(container: "app", previous: true)
        try await wait("The previous container log was not returned.") { !log.running && log.output.contains("qa-previous") }
        try check(!log.output.contains("qa-current"), "Current log output leaked into the previous instance.")
        try check(log.aiSource.exit?.pod == row.reference && log.aiSource.exit?.container == "app",
                  "Previous logs were not bound to the actual terminated container.")
        print("PASS kind E2E: inclusive Pod log replay, new records after reconnect, and previous-instance logs")
    }

    // Exercise the actual ReplicaSet ownership chain, with no registry traffic outside the test node.
    private static func verifyPullFailure(_ workspace: DesktopWorkspace, connection: DesktopConnection, admin: Kubectl) async throws {
        try await admin.call(["-n", qa, "set", "image", "deployment/log-check", "*=127.0.0.1:1/test:missing"])
        let deadline = ContinuousClock.now + .seconds(60)
        var failed: DesktopResourceRow?
        repeat {
            let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named(qa), selector: "app=log-check")
            failed = pods.first { CrashExit($0)?.kind == .image }
            if failed != nil { break }
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        guard let failed else { throw DesktopReadError("No image failure in the test rollout.") }
        workspace.startCrashLoop(failed, in: connection)
        defer { workspace.endCrashLoop() }
        guard let session = workspace.crashLoop else { throw DesktopReadError("No image investigation.") }
        try await wait("Image comparison did not complete.") { !session.busy }
        guard let comparison = session.comparison, comparison.onCurrent, comparison.previousReady > 0,
              comparison.currentReady == 0, session.exit.previous == nil, session.log == nil else {
            throw DesktopReadError(session.issue ?? session.contextNotice ?? "Did not isolate the broken revision.")
        }
        try await admin.call(["-n", qa, "rollout", "undo", "deployment/log-check"])
        try await admin.call(["-n", qa, "rollout", "status", "deployment/log-check", "--timeout=60s"], timeout: 65)
        session.verify()
        try await wait("Recovery did not sample the replacement revision.") { session.observation.last != nil || !session.busy }
        try check(session.observation.last?.healthy == true && session.recoveredAt == nil && session.business == .unknown,
                  session.issue ?? "Expected a healthy first sample without premature recovery.")
        print("PASS kind E2E: image pull investigation, revision isolation and recovery after an external rollback")
    }

    private static func verifyGroupLogs(_ workspace: DesktopWorkspace, admin: Kubectl) async throws {
        let image = "docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
        try await admin.call(["-n", qa, "create", "deployment", "log-check", "--replicas=2", "--image=" + image,
                              "--", "sh", "-c", "while true; do echo group-record-$HOSTNAME; sleep 1; done"])
        try await admin.call(["-n", qa, "rollout", "status", "deployment/log-check", "--timeout=60s"], timeout: 65)
        _ = workspace.setNamespace(.named(qa))
        workspace.setKind(.deployments)
        try await load(workspace)
        guard let owner = workspace.rows.first(where: { $0.name == "log-check" })?.reference else {
            throw DesktopReadError("Missing Deployment log-check.")
        }
        workspace.openGroupLog(owner)
        guard let log = workspace.logs.first(where: { $0.groupOwners == [owner] }) else {
            throw DesktopReadError("Missing group log session.")
        }
        defer { workspace.closeLog(log) }
        try await wait("Group snapshot did not complete.") { !log.running }
        let names = log.groupSnapshot?.podNames ?? []
        try check(names.count == 2 && names.allSatisfy { log.output.contains("group-record-" + $0) }
                  && !log.output.contains("qa-current"), log.diagnostics ?? "Incomplete or unrelated Deployment logs.")
        let usage = DesktopGroupLogUsage.shared
        try check(usage.used == 0, "Snapshots should not appear in live usage.")
        log.setGroupLive(true)
        try await wait("Did not receive both streams.") { log.groupSnapshot?.succeeded == 2 }
        try check(usage.used == 2 && usage.entries.map(\.sessionID) == [log.id], "Missing live usage for the Deployment.")
        guard let beforeScale = usage.entries.first else { throw DesktopReadError("Missing two-stream reservation.") }
        try await admin.call(["-n", qa, "scale", "deployment/log-check", "--replicas=3"])
        try await wait("Group follow missed the new replica.") {
            log.groupSnapshot?.succeeded == 3 && log.groupSnapshot?.podNames.allSatisfy {
                log.output.contains("group-record-" + $0)
            } == true
        }
        try check(usage.used == 3 && usage.entries.first?.count == 3, "Usage missed scale-up.")
        guard let live = usage.entries.first else { throw DesktopReadError("Missing active group.") }
        try check(beforeScale.id == live.id && beforeScale.started == live.started
                  && live.elapsedText(at: .now) != "00:00:00", "Scale-up reset the running group's timer.")
        log.search = "group-record"
        let buffer = log.outputID
        workspace.hideSessions()
        try check(workspace.revealGroupLog(live) && workspace.isSessionContentVisible && workspace.activeLog == log.id
                  && log.search == "group-record" && log.outputID == buffer && usage.entries == [live],
                  "Jumping to a running group reset its search, buffer or connection.")
        print("PASS kind E2E: restricted Deployment snapshots, live logs and scale-up")

        // Independent windows can open the same Deployment. Nine streams leave
        // room for one more stream, but not for another three-replica group.
        let others = (0..<3).map { _ in
            DesktopLogSession(connection: log.connection, target: owner, containers: [], container: nil,
                              previous: false, groupOwners: [owner])
        }
        defer { others.forEach { $0.stop() } }
        let admitted = others.prefix(2)
        admitted.forEach { $0.setGroupLive(true) }
        try await wait("Did not receive nine live streams.") {
            admitted.allSatisfy { $0.groupSnapshot?.succeeded == 3 && $0.running }
        }
        let next = others[2]
        next.setGroupLive(true)
        try await wait("Concurrent group exceeded the shared stream limit.") { !next.running }
        try check(next.groupSnapshot?.liveCapacityExceeded == true && next.output.isEmpty
                  && log.running && admitted.allSatisfy(\.running), "Capacity denial interrupted another group.")
        let denied = next.liveCapacityHint(used: usage.used)
        try check(denied?.used == 9 && denied?.needed == 3 && denied?.shortfall == 2,
                  "A fourth three-replica group should require two more free slots.")
        next.setGroupLive(false)
        try await wait("Snapshot blocked by live streams.") { !next.running && next.groupSnapshot?.succeeded == 3 }
        guard usage.used == 9 && usage.entries.count == 3,
              let item = usage.entries.first(where: { $0.sessionID == others[0].id }) else {
            throw DesktopReadError("Incorrect live usage after requesting a fourth group.")
        }
        try check(!workspace.revealGroupLog(item) && workspace.activeLog == log.id,
                  "A matching Deployment name cannot redirect a jump to another session.")
        next.setGroupLive(true)
        try await wait("Live switch did not restore the snapshot.") { next.groupSnapshot?.liveCapacityExceeded == true }
        try check(!next.groupLive && next.liveCapacityHint(used: usage.used)?.shortfall == 2 && !next.output.isEmpty,
                  "The snapshot fallback lost the two-stream deficit.")
        usage.stop(item)
        try check(usage.used == 6 && !others[0].running && !others[0].output.isEmpty && log.running && others[1].running,
                  "Stopping one entry did not release just its three streams.")
        try check(next.liveCapacityHint(used: usage.used)?.shortfall == 0 && !next.running,
                  "Releasing a group should allow manual retry without starting new streams.")
        next.setGroupLive(true)
        try await wait("Could not reuse released streams.") { next.groupSnapshot?.succeeded == 3 && next.running }
        try check(usage.used == 9 && usage.entries.contains(where: { $0.sessionID == next.id }),
                  "Usage missed the retried live group.")
        try check(next.liveCapacityHint(used: usage.used) == nil, "Successful retry left a stale quota hint.")
        print("PASS kind E2E: uninterrupted live duration across scale-up and 9 + 3 stream deficit recovery")
        print("PASS kind E2E: live usage after scale-up and stopping one of three identical groups")
        print("PASS kind E2E: shared group limits, snapshot fallback and manual retry after stop")
    }

    private static func verifyCronJob(_ workspace: DesktopWorkspace, connection: DesktopConnection, model: WorkbenchModel,
                                      admin: Kubectl, reader: Kubectl) async throws {
        try check(workspace.setNamespace(.named(qa)), "Could not select QA for CronJob operations.")
        workspace.setKind(.cronjobs)
        try await load(workspace)
        guard let plan = workspace.rows.first(where: { $0.reference.kind == .cronjobs && $0.name == "audit-job" }) else {
            throw DesktopReadError("The QA CronJob is missing.")
        }
        let target = MaintenanceTarget(connection: connection, resource: plan.reference)
        func request(_ action: ResourceMutation) -> ResourceMutationRequest {
            .init(action: action, target: target, workspaceNamespace: .named(qa))
        }
        func execute(_ request: ResourceMutationRequest, preview: ResourceMutationPreview) async throws {
            _ = try await ResourceMutations.execute(request, preview: preview, review: nil,
                onVerifiedSchedule: { workspace.applyVerifiedCronSchedule($0, in: connection) }) {
                    try check(workspace.namespace == .named(qa) && workspace.matches(connection, workbench: model)
                              && !model.isReadOnly(connection), "The CronJob write lost its QA context.")
                }
        }
        func checkSchedule(_ suspended: Bool) async throws {
            let state = try await admin.call(["-n", qa, "get", "cronjob/audit-job", "-o", "jsonpath={.spec.suspend}"])
            try check(state == String(suspended)
                      && workspace.rows.first(where: { $0.reference == plan.reference })?.cronSuspended == suspended,
                      "The CronJob schedule state must agree in Kubernetes and the workspace.")
        }

        let suspend = request(.suspendCronJob)
        try await execute(suspend, preview: ResourceMutations.prepare(suspend))
        try await checkSchedule(true)

        let trigger = request(.triggerCronJob)
        let manual = try await ResourceMutations.prepare(trigger)
        guard let name = manual.jobName else { throw DesktopReadError("The manual Job preview did not contain a name.") }
        try await execute(trigger, preview: manual)
        let job = "job/" + name
        try await admin.call(["-n", qa, "wait", "--for=condition=Complete", job, "--timeout=45s"], timeout: 50)
        let owner = try await admin.call(["-n", qa, "get", job, "-o", "jsonpath={.metadata.ownerReferences[0].uid}"])
        let jobLogs = try await admin.call(["-n", qa, "logs", job])
        try check(owner == plan.reference.uid && jobLogs.contains("cron-job-completed"), "The manual Job did not run under its QA CronJob.")
        try await checkSchedule(true)

        let resume = request(.resumeCronJob)
        let stale = try await ResourceMutations.prepare(resume)
        try await admin.call(["-n", qa, "annotate", "cronjob/audit-job", "e2e=changed-after-confirmation", "--overwrite"])
        try await expectRejection("A stale CronJob preview must not change the schedule.") {
            try await execute(resume, preview: stale)
        }
        try await checkSchedule(true)

        let revoked = try await ResourceMutations.prepare(resume)
        try await admin.call(["-n", qa, "delete", "rolebinding/cron-write"])
        try await reader.awaitAccess(false, namespace: qa, request: ["patch", "cronjobs.batch"])
        try await expectRejection("Revoking write permission must invalidate the confirmed change.") {
            try await execute(resume, preview: revoked)
        }
        try await checkSchedule(true)
        try await admin.call(["-n", qa, "create", "rolebinding", "cron-write", "--role=cron-write", "--serviceaccount=e2e-qa:deck-reader"])
        try await reader.awaitAccess(true, namespace: qa, request: ["patch", "cronjobs.batch"])
        try await execute(resume, preview: ResourceMutations.prepare(resume))
        try await checkSchedule(false)
        let opsState = try await admin.call(["-n", ops, "get", "cronjob/audit-job", "-o", "jsonpath={.spec.suspend}"])
        try check(opsState == "false", "QA writes must leave the same-named Ops CronJob untouched.")
        print("PASS kind E2E: CronJob suspend, manual Job, stale and revoked writes, and resume")
    }

    private static func load(_ workspace: DesktopWorkspace) async throws {
        guard let request = workspace.request else { throw DesktopReadError("The workspace has no inventory request.") }
        await workspace.load(request, revision: workspace.revision)
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw DesktopReadError(message) }
    }

    private static func wait(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopReadError(message) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func expectForbidden(_ message: String, namespace: String? = nil, action: () async throws -> Void) async throws {
        do { try await action() }
        catch let error as DesktopReadError
            where error.accessDenial == .forbidden && (namespace == nil || error.forbiddenNamespace == namespace) { return }
        throw DesktopReadError(message)
    }

    private static func expectRejection(_ message: String, action: () async throws -> Void) async throws {
        do { try await action() }
        catch { return }
        throw DesktopReadError(message)
    }

    struct Kubectl {
        let executable: String
        let context: String
        let config: String
        let cache: String

        private func run(_ arguments: [String], timeout: TimeInterval = 20) async throws -> CommandResult {
            let flags = ["--context", context, "--kubeconfig", config, "--cache-dir", cache]
            return try await CommandRunner.runInMemory(.init(executable: executable, arguments: flags + arguments, environment: [:]),
                                                       timeout: timeout)
        }

        @discardableResult
        func call(_ arguments: [String], timeout: TimeInterval = 20) async throws -> String {
            let result = try await run(arguments, timeout: timeout)
            guard result.succeeded else { throw DesktopReadError(result: result) }
            return result.output.trimmed
        }

        func awaitAccess(_ allowed: Bool, namespace: String, request: [String]) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            repeat {
                let result = try await run(["-n", namespace, "auth", "can-i"] + request, timeout: 5)
                if result.output.trimmed == (allowed ? "yes" : "no") { return }
                try await Task.sleep(for: .milliseconds(150))
            } while ContinuousClock.now < deadline
            throw DesktopReadError("Permission did not converge in \(namespace) for \(request.joined(separator: " ")).")
        }
    }
}
