import Foundation

@MainActor
enum CustomResourceWorkspaceRegression {
    static func run(in root: URL) async throws {
        let directory = root.appendingPathComponent("custom-resource-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = root.appendingPathComponent("desktop-gui.py")
        let result = try await CommandRunner.runInMemory(
            Command(executable: "/usr/bin/env", arguments: ["python3", script.path, "--prepare", directory.path,
                                                              "--custom-resources"],
                    environment: ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]))
        try check(result.succeeded, result.errorText)

        let suite = "CustomResourceWorkspace." + UUID().uuidString
        let defaults = try require(UserDefaults(suiteName: suite), "UserDefaults suite")
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = DesktopBetaPreferences(defaults: defaults)
        let model = WorkbenchModel(files: .init(directory: directory))
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: preference)
        defer { workspace.close() }
        let kubectl = try require(model.tools.kubectl, "fixture kubectl")
        let config = try await CommandRunner.runInMemory(
            Command(executable: kubectl, arguments: ["config", "view", "--raw", "-o", "json"],
                    environment: model.tools.environment))
        try check(config.succeeded, "fixture kubeconfig view failed: \(config.errorText)")
        await model.refresh()
        let initial = try require(model.contexts.first { $0.name == "desktop-fixture" }, "fixture Context")
        workspace.setContext(initial, workbench: model)
        let connection = try require(workspace.connection, "fixture connection")
        try check(preference.enabled.isEmpty, "start with every Beta feature disabled")
        workspace.inspectorTab = .events
        workspace.openCustomResources()
        guard case .customResources(let request)? = workspace.auxiliaryPage else {
            throw Issue(message: "the regular entry must open Custom Resources without Beta features")
        }
        try check(request.scope == .custom && workspace.isWorkspaceInspectorVisible && workspace.catalogInspection == nil,
                  "the wide catalog opens its guide without a selected resource")
        workspace.panes.catalogInspectorCompactLayout = true
        try check(!workspace.isWorkspaceInspectorVisible, "the compact catalog initially gives its space to the list")
        workspace.panes.catalogInspectorCompactLayout = false
        workspace.openAuxiliary(.helm)
        try check(workspace.isShowingCustomResources, "Helm still requires the Tools Beta feature")

        let catalog = try await DesktopCustomResourceCatalog.load(in: connection)
        let entry = try require(catalog.entries.first { $0.id == "cert-manager.io/certificates" }, "Certificate definition")
        try check(entry.source == .customDefinition && entry.namespaced && entry.preferredVersion?.name == "v1",
                  "authoritative CRD scope and preferred storage version")
        try check(catalog.entries.filter { $0.id == entry.id }.count == 1 &&
                  catalog.entries.contains { $0.id == "/pods" && $0.source == .builtIn },
                  "versions group together and built-in APIs stay available")
        try check(entry.versions.first(where: { $0.name == "v1alpha1" })?.served == false,
                  "unserved version remains available for definition inspection")
        let definition = try require(entry.definition, "CRD definition payload")
        let definitionYAML = try await DesktopCustomResourceCatalog.definitionYAML(definition)
        try check(definitionYAML.contains("CustomResourceDefinition"), "CRD inspection includes YAML")

        let current = try require(entry.preferredVersion, "storage version")
        try check(current.schemaDescription == "A certificate request managed by the fixture controller.",
                  "the catalog retains the API version's resource description")
        let definitionTarget = DesktopCustomResourceInspectorTarget.definition(entry, current)
        workspace.inspectCatalogResource(definitionTarget, in: connection, namespace: workspace.namespace, allowEditing: true)
        let definitionInspection = try require(workspace.catalogInspection, "definition inspection")
        try check(workspace.isWorkspaceInspectorVisible && !workspace.canShowInspector && !definitionInspection.allowEditing,
                  "a definition opens the unified pane without enabling a toolbar toggle or edits")
        workspace.inspectorTab = .schema
        workspace.updateCatalogInspection(definitionTarget, in: connection, namespace: workspace.namespace, allowEditing: false)
        try check(workspace.catalogInspection?.id == definitionInspection.id && workspace.inspectorTab == .schema,
                  "same-target refresh preserves the selected tab and inspection identity")
        workspace.closeRightPane()
        workspace.updateCatalogInspection(definitionTarget, in: connection, namespace: workspace.namespace, allowEditing: false)
        try check(!workspace.isWorkspaceInspectorVisible && workspace.catalogInspection?.id == definitionInspection.id,
                  "background refresh preserves the selected detail without reopening a dismissed inspector")
        workspace.clearCatalogInspection()
        try check(!workspace.isWorkspaceInspectorVisible, "clearing the target respects a manual close")
        workspace.showCatalogInspector()
        try check(workspace.isWorkspaceInspectorVisible && workspace.catalogInspection == nil,
                  "the guide can be reopened without selecting a resource")

        let pods = try require(catalog.entries.first { $0.id == "/pods" }, "built-in Pod API")
        let podVersion = try require(pods.preferredVersion, "core Pod v1")
        let podRows = try await DesktopCustomResourceCatalog.list(podVersion, in: connection, namespace: .named("qa"))
        let pod = try require(podRows.first { $0.row.name == "api-02" }, "fixture Pod")
        try check(pod.specializedRow?.reference.kind == .pods && pod.specializedRow?.pod != nil,
                  "the catalog supplies the existing typed Pod detail")
        workspace.panes.catalogInspectorCompactLayout = true
        workspace.closeRightPane()
        workspace.inspectCatalogResource(.instance(pods, pod.row), specializedRow: pod.specializedRow,
                                         in: connection, namespace: workspace.namespace, allowEditing: false)
        try check(workspace.catalogInspection?.specializedRow?.reference == pod.row.reference &&
                  workspace.isWorkspaceInspectorVisible,
                  "the unified inspector routes a catalog Pod with verified identity to its specialized detail")
        workspace.closeAuxiliary()
        try check(workspace.catalogInspection == nil && workspace.inspectorTab == .events,
                  "leaving the catalog restores the original inspector tab")
        workspace.panes.catalogInspectorCompactLayout = false
        workspace.openCustomResources()
        let otherPodAPI = DesktopAPIResource(name: "pods", singularName: "pod", kind: "Pod", group: "example.com",
                                             version: "v1", namespaced: true, shortNames: [])
        let otherPod = DesktopCustomResourceCatalog.merge(definitions: [], discovered: [otherPodAPI]).first
        try check(otherPod?.preferredVersion?.specializedKind == nil,
                  "an API sharing a built-in kind name stays generic")
        try check(workspace.showsResource(.discovered(current.api)), "discovered resource kinds are available without Beta")
        let snapshot = try await DesktopCustomResourceCatalog.snapshot(current, in: connection, namespace: .named("qa"))
        let defaultRows = snapshot.instances
        let selected = try require(defaultRows.first { $0.row.reference.name == "checkout-tls" }, "fixture instance")
        try check(selected.columns["Ready"] == "True" && selected.columns["Secret"] == "checkout-tls",
                  "conditional JSONPath and scalar printer columns")
        try check(current.summaryColumn?.name == "Secret", "the list prioritizes the key field over a duplicate status column")
        let healthByName = Dictionary(uniqueKeysWithValues: defaultRows.map { ($0.row.name, $0.health) })
        try check(healthByName == ["checkout-tls": .ready, "preview-tls": .progressing,
                                   "edge-tls": .failed, "sandbox-tls": .unknown],
                  "instance inventory distinguishes ready, progressing, failed and unknown conditions")
        let staleHealth = DesktopCustomResourceHealth.read([
            "metadata": ["generation": 3],
            "status": ["conditions": [["type": "Ready", "status": "True", "observedGeneration": 2]]],
        ])
        try check(staleHealth == .unknown, "conditions from a previous generation do not mark an instance ready")
        let route = try require(catalog.entries.first { $0.kind == "HTTPRoute" }?.preferredVersion, "HTTPRoute version")
        let emptyRoutes = try await DesktopCustomResourceCatalog.list(route, in: connection, namespace: .named("ops"))
        try check(emptyRoutes.isEmpty, "an authorized empty namespace returns a successful empty inventory")
        let routeRow = try await DesktopCustomResourceCatalog.list(route, in: connection, namespace: .named("qa")).first
        let routeReference = try require(routeRow?.row.reference, "Gateway route instance")
        let routeDetail = try await DesktopCustomResourceCatalog.detail(for: routeReference, in: connection, columns: route.columns)
        try check(routeRow?.health == .failed && routeDetail.health == .failed &&
                  routeDetail.conditions.contains { $0.parent == "qa/public-gateway" && $0.reason == "BackendNotFound" } &&
                  routeDetail.columnValues["Hostname"] == "checkout.example.test",
                  "Gateway parent conditions and the exact printer field agree between list and inspector")
        try check(current.schema.contains { $0.path == "spec.secretName" && $0.required },
                  "schema properties retain their required marker")
        try Data().write(to: directory.appendingPathComponent("watch-certificate-event"))
        let watch = try require(DesktopCustomResourceCatalog.watchSource(current, in: connection, namespace: .named("qa")),
                                "configured Watch source for the selected version")
        let checkpoint = try require(snapshot.resourceVersion, "instance list Watch checkpoint")
        let subscription = try watch.subscribe(version: checkpoint)
        defer { subscription.stop() }
        var watched: DesktopResourceReference?
        for try await event in subscription.events {
            if case .upsert(let row) = event.change { watched = row.reference; break }
        }
        try check(watched == selected.row.reference &&
                  DesktopCustomResourceCatalog.watchSource(current, in: connection, namespace: .configured(["qa", "ops"])) == nil,
                  "Watch observes the exact namespaced resource, with polling for configured aggregates")

        let older = try require(entry.versions.first { $0.name == "v1beta1" }, "older served version")
        let olderRows = try await DesktopCustomResourceCatalog.list(older, in: connection, namespace: .configured(["qa", "ops"]))
        try check(Set(olderRows.map(\.row.namespace)) == Set(["qa", "ops"]) &&
                  olderRows.allSatisfy { $0.columns["Legacy Secret"] != nil && $0.columns["Ready"] == nil },
                  "configured namespace lists use the selected API version and printer columns")
        let olderCheckout = try require(olderRows.first {
            $0.row.namespace == "ops" && $0.row.reference.name == "checkout-tls"
        }, "same-name instance in ops")
        let detail = try await DesktopCustomResourceCatalog.detail(for: olderCheckout.row.reference, in: connection, columns: older.columns)
        try check(detail.yaml.contains("cert-manager.io/v1beta1") && detail.conditions.first?.reason == "Issued" &&
                  detail.row.reference.uid == olderCheckout.row.reference.uid && detail.columnValues["Legacy Secret"] == "checkout-tls" &&
                  detail.columnValues["Secret"] == nil,
                  "detail uses the exact selected version, namespace, and UID")
        let events = try await DesktopResourceReader.events(for: selected.row.reference, in: connection)
        try check(events.count == 1 && events.first?.eventDetail?.reason == "Issued", "events use the instance UID")

        workspace.presentCustomResourceMutation(for: selected.row, mode: .metadata)
        try check(workspace.dialogs.resourceMutation == nil, "editing requires a current inspected row")
        workspace.inspectCatalogResource(.instance(entry, selected.row), in: connection,
                                         namespace: workspace.namespace, allowEditing: true)
        workspace.presentCustomResourceMutation(for: selected.row, mode: .metadata)
        let editing = try require(workspace.dialogs.resourceMutation, "edit request")
        try check(workspace.isCurrent(editing), "edit is scoped to the inspected instance")
        try check(workspace.setNamespace(.named("ops")), "fixture allows the ops namespace")
        try check(!workspace.isCurrent(editing) && workspace.dialogs.resourceMutation == nil && workspace.isShowingCustomResources
                  && workspace.catalogInspection == nil && workspace.isWorkspaceInspectorVisible,
                  "namespace changes invalidate the edit and return the open pane to its guide")

        let restricted = try require(model.contexts.first { $0.name == "desktop-restricted" }, "restricted Context")
        workspace.inspectCatalogResource(.instance(entry, olderCheckout.row), in: connection,
                                         namespace: workspace.namespace, allowEditing: true)
        workspace.presentCustomResourceMutation(for: olderCheckout.row, mode: .yaml)
        let draft = try require(workspace.dialogs.resourceMutation, "YAML draft request")
        try check(workspace.isCurrent(draft), "the original catalog scope permits editing")
        workspace.dialogs.editorSession.protect(draft.id, active: true)
        workspace.setContext(restricted, workbench: model)
        try check(workspace.dialogs.resourceMutation?.id == draft.id && !workspace.isCurrent(draft),
                  "connection replacement keeps a modified YAML sheet and locks writes against the old target")
        workspace.dialogs.resourceMutation = nil
        try check(!workspace.dialogs.editorSession.hasDraft, "dismissing the sheet releases the window's draft guard")
        let restrictedConnection = try require(workspace.connection, "restricted connection")
        let available = try await DesktopCustomResourceCatalog.load(in: restrictedConnection)
        let unknown = try require(available.entries.first { $0.id == entry.id }, "API Discovery fallback")
        try check(available.crdIssue != nil && unknown.source == .discovered && unknown.definition == nil,
                  "CRD 403 does not mislabel a discovered API or remove it")
        let restrictedAPI = try require(unknown.preferredVersion, "discovered API version")
        let accessible = try await DesktopCustomResourceCatalog.list(restrictedAPI,
            in: restrictedConnection, namespace: .named("qa"))
        try check(!accessible.isEmpty, "instance permissions are independent from definition permissions")
        do {
            _ = try await DesktopCustomResourceCatalog.list(restrictedAPI, in: restrictedConnection, namespace: .named("ops"))
            throw Issue(message: "out-of-scope instance list should fail")
        } catch let error as DesktopReadError {
            try check(error.isAccessDenied, "instance list 403 is distinct from an empty list")
        }

        workspace.setKind(.configmaps)
        let creation = DesktopConfigurationEdit(connection: restrictedConnection, reference: nil,
                                                workspaceNamespace: workspace.namespace, action: .create(.configmaps))
        workspace.dialogs.configurationEdit = creation
        try check(workspace.configurationIsCurrent(creation), "the configuration starts in its original scope")
        workspace.dialogs.editorSession.protect(creation.id, active: true)
        workspace.setContext(initial, workbench: model)
        try check(workspace.dialogs.configurationEdit?.id == creation.id && !workspace.configurationIsCurrent(creation),
                  "switching Context keeps a configuration draft attached to its original connection")
        workspace.dialogs.configurationEdit = nil
        try check(!workspace.dialogs.editorSession.hasDraft, "confirming configuration dismissal releases its draft guard")
        workspace.openCustomResources()
        preference.setEnabled(true, for: .tools)
        preference.setEnabled(false, for: .tools)
        try check(workspace.isShowingCustomResources, "the Tools Beta switch does not affect Custom Resources")
        print("PASS Custom Resources workspace, health, unified inspector, versions, schema, printer columns, events, RBAC, and scoped edits")
    }

    private struct Issue: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func require<Value>(_ value: Value?, _ description: String) throws -> Value {
        guard let value else { throw Issue(message: "Missing \(description)") }
        return value
    }

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw Issue(message: description) }
    }
}
