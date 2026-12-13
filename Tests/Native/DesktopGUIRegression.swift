#if DESKTOP_GUI_REGRESSION
import AppKit
import SwiftUI

@MainActor
enum DesktopGUIRegression {
    enum Element: Hashable {
        case inlineDisclosure, inspectorViewport, inspectorGuide, diagnosticDisclosure, retry, allAPIs
        case clusterQuotaTab, clusterQuotaEdit
        case snapshotDocument
        case mutationField(String), mutationReview, mutationBack, mutationCancel, mutationConfirm
        case mutationDifferences, mutationError, quotaWarning
    }

    private struct Observation: Equatable {
        let state: DesktopInspectorGuidanceState?
        let differences: [ClusterEditDifference]?
        let message: String?
        let frame: CGRect
    }

    private struct AuditEntry: Decodable {
        let operation: String
        let resource: String?
    }

    private static var observations: [Element: Observation] = [:]
    private static var actions: [Element: () -> Void] = [:]

    static func makeDelegate() -> LEOStudioDelegate {
        guard let path = ProcessInfo.processInfo.environment["LEODECK_DESKTOP_GUI_FIXTURE"] else {
            fail("Run scripts/test-desktop-ui.command to prepare an isolated fixture.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("custom-resources").path) else {
            fail("The isolated fixture must include custom resources.")
        }
        UserDefaults.standard.set(false, forKey: "automaticallyCheckForUpdates")
        UserDefaults.standard.set(true, forKey: "desktop.sidebarLabels")
        UserDefaults.standard.set(true, forKey: DesktopBetaFeature.cluster.defaultsKey)
        UserDefaults.standard.set(true, forKey: DesktopBetaFeature.tools.defaultsKey)
        return LEOStudioDelegate(model: WorkbenchModel(files: EnvironmentFiles(directory: directory)))
    }

    static func probe(_ element: Element, state: DesktopInspectorGuidanceState? = nil,
                      differences: [ClusterEditDifference]? = nil, message: String? = nil,
                      action: (() -> Void)? = nil) -> some View {
        GeometryReader { geometry in
            let observation = Observation(state: state, differences: differences, message: message,
                                          frame: geometry.frame(in: .global))
            Color.clear.onChange(of: observation, initial: true) {
                observations[element] = observation
                actions[element] = action
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func run(_ controller: DesktopWindowController?, model: WorkbenchModel) async {
        do {
            guard let controller, let window = controller.window else {
                throw DesktopReadError("The app did not open a workbench window.")
            }
            try await verifyEditorSafeguards()
            try await verify(window: window, workspace: controller.workspace, model: model)
            try await verifyHelmNamespaceSwitch(workspace: controller.workspace, model: model)
            try await verifySnapshotSelection(workspace: controller.workspace, model: model)
            try await verifyClusterEdits(window: window, workspace: controller.workspace, fixture: model.files.directory)
            NSApp.terminate(nil)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private static func verifyEditorSafeguards() async throws {
        let session = StudioEditorSession()
        let draftID = UUID()
        session.protect(draftID, active: true)
        session.protect(UUID(), active: false)
        try require(session.protects(draftID) && session.pinnedLanguage == StudioLanguage.preference.resolved(),
                    "An unrelated dismissal released the protected editor or its view identity.")
        session.protect(draftID, active: false)
        try require(!session.hasDraft && session.pinnedLanguage == nil
                    && StudioEditorSession.confirmDiscard(count: 0, quitting: true),
                    "A closed editor should follow language changes and allow quitting without a prompt.")

        let original = "spec:\n  replicas: 2\n  image: demo-v1\n"
        let local = original.replacingOccurrences(of: "demo-v1", with: "demo-v2")
        let remote = original.replacingOccurrences(of: "replicas: 2", with: "replicas: 4")
        let requestID = UUID()
        func preview(_ text: String, uid: String = "sample") -> ResourceMutationPreview {
            .init(requestID: requestID,
                  identity: .init(apiVersion: "apps/v1", kind: "Deployment", uid: uid, version: text == original ? "1" : "2"),
                  yaml: text, original: nil, job: nil, jobName: nil)
        }
        let conflict = try await DesktopYAMLDraftRecovery.reconcile(previous: preview(original), local: local, updated: preview(remote))
        try require(conflict?.local == local && conflict?.original == original && conflict?.latest == remote
                    && conflict?.localChanges?.map(\.pointer) == ["/spec/image"]
                    && conflict?.remoteChanges?.map(\.pointer) == ["/spec/replicas"], "YAML recovery lost a version or change.")
        do {
            _ = try await DesktopYAMLDraftRecovery.reconcile(previous: preview(original), local: local, updated: preview(remote, uid: "new"))
            throw DesktopReadError("Accepted recovery against a replacement resource.")
        } catch ResourceMutationFailure.targetChanged {}

        let entry = ConfigurationEntry(section: .data, format: .text, key: "sample", value: "demo")
        var edit = entry
        edit.value = "demo2"
        try require(!ConfigurationEditorActivity.edited([entry], original: [entry], yaml: original, rendered: original)
                    && ConfigurationEditorActivity.edited([edit], original: [entry], yaml: "", rendered: nil)
                    && ConfigurationEditorActivity.edited([entry], original: [entry], yaml: local, rendered: original),
                    "Configuration drafts must detect both key-value and raw YAML changes.")

        let api = try AIModelConfiguration(address: "https://one.example.invalid/api", model: "example", credentialID: UUID())
        let address = api.endpoint.absoluteString
        let other = "https://two.example.invalid/api"
        guard let target = SavedAPIKeyRemoval(saved: api, address: address) else { throw DesktopReadError("Missing key target.") }
        var saved = api
        var removals = 0
        func persist(_ value: AIModelConfiguration) -> Bool { saved = value; return true }
        try require(SavedAPIKeyRemoval(saved: api, address: other) == nil, "A different endpoint exposed the removal action.")
        do {
            try target.confirm(saved: saved, address: other, persist: persist) { _ in removals += 1 }
            throw DesktopReadError("A changed endpoint was accepted during removal.")
        } catch AIModelError.saveFailed {}
        do {
            try target.confirm(saved: saved, address: address, persist: persist) { _ in throw AIModelError.keychain }
            throw DesktopReadError("Simulated Keychain removal error was ignored.")
        } catch AIModelError.keychain {}
        try require(saved == api && removals == 0, "A rejected removal lost the saved key association.")
        try target.confirm(saved: saved, address: address, persist: persist) { if $0 == api { removals += 1 } }
        try require(saved.credentialID == nil && removals == 1, "The confirmed local key was not removed exactly once.")
        try verifyKeyReplacement()

        let navigation = StudioSettingsNavigation()
        navigation.request(.section(.aws))
        navigation.updateDraftStatus(true, in: .aws)
        navigation.request(.menuBarFields)
        try require(navigation.pendingDeparture == .menuBarFields && navigation.section == .aws,
                    "Status fields bypassed the current draft.")
        navigation.confirmDeparture(to: .menuBarFields)
        try require(navigation.section == .workbench && navigation.menuBarFocusRequest != nil,
                    "Status fields did not open the Workbench section.")
        print("PASS YAML recovery, replacement UID, configuration drafts, simulated API key removal and status field navigation")
    }

    private static func verifyKeyReplacement() throws {
        let first = try AIModelConfiguration(address: "https://one.example.invalid/api", model: "one")
        let second = try AIModelConfiguration(address: "https://two.example.invalid/api", model: "two")
        var saved: AIModelConfiguration?
        var stored = [UUID: URL]()
        func store(_ key: String, _ endpoint: URL) -> UUID {
            let id = UUID()
            stored[id] = endpoint
            return id
        }
        func persist(_ config: AIModelConfiguration) -> Bool { saved = config; return true }
        func remove(_ config: AIModelConfiguration) throws {
            guard let id = config.credentialID, stored[id] == config.endpoint else { throw AIModelError.keychain }
            stored[id] = nil
        }
        _ = try APIKeyReplacement.save(first, key: "test-only", saved: nil, approved: nil,
                                       store: store, persist: persist, remove: remove)
        guard let originalID = saved?.credentialID else { throw DesktopReadError("No key after first save.") }
        let modelOnly = try AIModelConfiguration(address: first.endpoint.absoluteString, model: "new", credentialID: originalID)
        _ = try APIKeyReplacement.save(modelOnly, key: nil, saved: saved, approved: nil,
                                       store: store, persist: persist, remove: remove)
        try require(stored == [originalID: first.endpoint] && saved == modelOnly, "Changing models replaced the key.")
        guard let approval = APIKeyReplacement(saved: saved, destination: second) else {
            throw DesktopReadError("A provider switch with a new key must request approval.")
        }
        for (draft, approval) in [(second, nil), (first, Optional(approval))] {
            do {
                _ = try APIKeyReplacement.save(draft, key: "test-only", saved: saved, approved: approval,
                                               store: store, persist: persist, remove: remove)
                throw DesktopReadError("Missing or stale key replacement approval was accepted.")
            } catch AIModelError.saveFailed {}
        }
        let rollback = try APIKeyReplacement.save(second, key: "test-only", saved: saved, approved: approval,
                                                  store: store, persist: { _ in false }, remove: { _ in throw AIModelError.keychain })
        guard let rollback, let unusedID = rollback.unused.credentialID else { throw DesktopReadError("Missing cleanup retry.") }
        try require(!rollback.savedNewConfiguration && saved == modelOnly && unusedID != originalID,
                    "A failed save lost the previous configuration or targeted its key for cleanup.")
        _ = try APIKeyReplacement.Cleanup.retry(rollback.unused, in: [rollback.unused], saved: saved, remove: remove)
        try require(stored == [originalID: first.endpoint], "Retrying temporary key cleanup removed a live key.")

        let cleanup = try APIKeyReplacement.save(second, key: "test-only", saved: saved, approved: approval,
                                                 store: store, persist: persist, remove: { _ in throw AIModelError.keychain })
        guard let cleanup, let active = saved, let activeID = active.credentialID else {
            throw DesktopReadError("Missing cleanup information after a committed provider switch.")
        }
        try require(cleanup.savedNewConfiguration && cleanup.unused == modelOnly && active.endpoint == second.endpoint,
                    "A committed provider switch was reported as a failed save.")
        do {
            _ = try APIKeyReplacement.Cleanup.retry(active, in: [active], saved: saved, remove: remove)
            throw DesktopReadError("Cleanup accepted an active key.")
        } catch AIModelError.saveFailed {}
        let remaining = try APIKeyReplacement.Cleanup.retry(cleanup.unused, in: [cleanup.unused], saved: saved, remove: remove)
        try require(remaining.isEmpty && stored == [activeID: second.endpoint], "Cleanup did not preserve the new key.")
        print("PASS simulated key replacement approval, same-key reuse, failed save, delayed cleanup and active key protection")
    }

    private static func verify(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        await model.refresh()
        guard let context = model.contexts.first(where: { $0.name == "desktop-fixture" }) else {
            throw DesktopReadError("The fixture Context was not loaded.")
        }
        model.selectContext(context)
        model.selectNamespace("qa")
        workspace.setContext(context, workbench: model)
        workspace.synchronize(with: model)
        workspace.setNamespace(.named("qa"), source: .fromMenuBar)
        workspace.autoRefresh = false
        workspace.sessionsVisible = false
        try await wait("fixture connection") { workspace.connection?.context.name == context.name }

        var frame = window.frame
        frame.size = NSSize(width: 690, height: 520)
        window.setFrame(frame, display: true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await wait("690-point window") { window.frame.size == frame.size && workspace.compactResourceLayout }

        workspace.setKind(.daemonsets)
        let expandedEmpty = try await verifyInlineGuide(.empty, in: window)
        try require(expandedEmpty.maxY < 385, "The empty guide covers the list area.")
        print("PASS 690-point empty inventory guide expands below the toolbar")

        workspace.setKind(.pods)
        try await wait("unfiltered Pods") { workspace.rows.contains { $0.reference.kind == .pods } }
        try require(workspace.selectedRow == nil, "The Pod inventory should start without a selected row.")
        try require(!workspace.showsSidebarLabels, "The sidebar should yield space to the list at 690 points.")
        if (window.screen?.visibleFrame.width ?? 0) >= 1024 {
            func railWidth(in view: NSView?) -> CGFloat? {
                if let split = view as? NSSplitView, split.isVertical { return split.arrangedSubviews.first?.bounds.width }
                for child in view?.subviews ?? [] {
                    if let width = railWidth(in: child) { return width }
                }
                return nil
            }
            var wide = frame
            wide.size.width = 1024
            workspace.showingInspector = true
            window.setFrame(wide, display: true)
            try await wait("wide sidebar label width") {
                workspace.showsSidebarLabels && railWidth(in: window.contentView) == DesktopResourceSidebar.expandedWidth
            }
            window.setFrame(frame, display: true)
            try await wait("return to 690 points with inspector") {
                window.frame.width == 690 && workspace.compactResourceLayout && !workspace.showsSidebarLabels
                    && railWidth(in: window.contentView) == DesktopResourceSidebar.width
            }
            print("PASS measured the expanded sidebar and returned to the 690-point icon rail")
        }
        guard let first = workspace.rows.first, let connection = workspace.connection else {
            throw DesktopReadError("Missing Pod or connection")
        }
        workspace.navigate(to: .init(kind: .pods, name: first.name, namespace: first.namespace, uid: "replaced"))
        try require(workspace.navigationIssue != nil, "A replaced Pod must not be targeted by name.")
        workspace.selection = first.id
        try require(workspace.selectedRow != nil, "Selecting a fixture Pod failed.")
        let log = DesktopSessionLaunch.logs(container: nil, previous: false)
        try require(workspace.selectedSessionTarget(for: log)?.id == first.id, "A visible Pod should offer logs.")
        try require(workspace.inspectFoundResource(first, in: connection, workspaceNamespace: workspace.namespace)
                    && workspace.selectedSessionTarget(for: log) == nil,
                    "A detached Finder preview must not use the list selection for a new session.")
        workspace.dismissFoundResource()
        workspace.closeRightPane()
        workspace.search = "no-such-fixture-pod"
        try require(workspace.selectedRow == nil && workspace.visibleRows.isEmpty,
                    "A filtered-out Pod must not remain an inspector or action target.")
        workspace.searchMode = .regex
        workspace.invertSearch = true
        workspace.warningsOnly = true
        workspace.resetListFilters()
        try require(!workspace.hasActiveListFilters && workspace.visibleRows.count == workspace.rows.count,
                    "Reset filters must restore all Pod rows and the default search mode.")
        print("PASS compact sidebar, filtered selection and one-step filter reset")
        workspace.search = "no-such-fixture-pod"
        let expandedFilter = try await verifyInlineGuide(.filtered, in: window)
        try require(expandedFilter.maxY < 385 && !workspace.rows.isEmpty && workspace.visibleRows.isEmpty,
                    "The filtered guide should leave space for the list and distinguish it from an empty inventory.")
        print("PASS 690-point filtered inventory guide starts collapsed on the next page")

        let fixture = model.files.directory
        let failureMarker = fixture.appendingPathComponent("crd-list-unavailable")
        try Data().write(to: failureMarker)
        defer { try? FileManager.default.removeItem(at: failureMarker) }
        workspace.openCustomResources()
        workspace.showCatalogInspector()
        try await wait("HTTP 503 inspector and recovery buttons") {
            guard case .unavailable(let issue)? = observations[.inspectorGuide]?.state else { return false }
            return issue.contains("HTTP 503") && observations[.diagnosticDisclosure] != nil
                && observations[.inspectorViewport] != nil && observations[.retry] != nil && observations[.allAPIs] != nil
        }
        let inspector = try bounds(of: .inspectorViewport)
        let collapsedError = try bounds(of: .inspectorGuide)
        let diagnostic = try bounds(of: .diagnosticDisclosure)
        let retry = try bounds(of: .retry)
        let allAPIs = try bounds(of: .allAPIs)
        try require((14...18).contains(collapsedError.minY - inspector.minY),
                    "A read failure should stay near the top of the inspector.")
        try clickDisclosure(diagnostic, in: window)
        try await wait("diagnostic disclosure expands") {
            (observations[.diagnosticDisclosure]?.frame.height ?? 0) > diagnostic.height + 30
        }
        let expandedError = try bounds(of: .inspectorGuide)
        try require(abs(expandedError.minY - collapsedError.minY) < 2,
                    "Expanding the diagnostic moved the read failure away from the top of the inspector.")
        let retryAfterExpansion = try bounds(of: .retry)
        let allAPIsAfterExpansion = try bounds(of: .allAPIs)
        try require(retryAfterExpansion == retry && allAPIsAfterExpansion == allAPIs,
                    "The recovery buttons moved when the diagnostic expanded.")
        for button in [retry, allAPIs] {
            try require(button.minX >= 0 && button.maxX <= inspector.minX && button.minY >= 0
                        && button.maxY < window.frame.height - 34 && button.height >= 16,
                        "A recovery button is clipped or covered by the narrow inspector.")
        }
        print("PASS 690-point read failure remains at the top with both recovery buttons visible")

        try require(try auditCount("crd-list-unavailable", in: fixture) > 0, "The fixture did not record the HTTP 503 read.")
        let successfulReads = try auditCount("crd-list", in: fixture)
        try FileManager.default.removeItem(at: failureMarker)
        try click(NSPoint(x: retry.midX, y: retry.midY), in: window)
        try await wait("native Retry loads the resource catalog") {
            if case .catalog(.custom, .ready) = workspace.catalogGuide {
                return observations[.inspectorGuide]?.state == .ready
            }
            return false
        }
        try require(try auditCount("crd-list", in: fixture) > successfulReads,
                    "Retry did not make a fresh successful request to the fixture.")
        print("PASS 690-point native Retry click recovers the list and records a new CRD read")
    }

    private static func verifyHelmNamespaceSwitch(workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        let helm = model.files.directory.appendingPathComponent("helm").resolvingSymlinksInPath()
        let detected = model.tools.helm.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        try require(detected == helm, "The desktop tests must use the fixture Helm executable.")
        let originalNamespace = workspace.namespace
        defer {
            workspace.closeAuxiliary()
            workspace.setNamespace(originalNamespace)
        }
        workspace.closeAuxiliary()
        observations.removeAll()
        workspace.openAuxiliary(.helm)
        try await wait("Helm releases in qa") { observations[.inspectorGuide]?.state == .ready }
        try require(workspace.setNamespace(.named("ops")), "The fixture must permit switching to ops.")
        try await wait("empty Helm release list in ops") { observations[.inspectorGuide]?.state == .empty }
        print("PASS Helm replaces the release list when the namespace changes")
    }

    private static func verifySnapshotSelection(workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        guard let connection = workspace.connection else { throw DesktopReadError("Lost the fixture connection.") }
        let resource = DesktopResourceReference(kind: .configmaps, name: "settings", namespace: "qa", uid: "fixture-settings")
        let requestedYAML = "kind: ConfigMap\nmetadata:\n  name: settings\ndata:\n  value: requested"
        let snapshot = try await model.snapshotStore.save(requestedYAML, connection: connection, resource: resource)
        _ = try await model.snapshotStore.save("kind: ConfigMap\nmetadata:\n  name: settings", connection: connection, resource: resource)

        observations.removeAll()
        defer { workspace.closeAuxiliary() }
        workspace.openAuxiliary(.snapshots())
        try await wait("unselected snapshot history") { observations[.inspectorGuide]?.state == .ready }
        workspace.openAuxiliary(.snapshots(selecting: snapshot.id))
        try await wait("the requested snapshot YAML") { observations[.snapshotDocument]?.message == requestedYAML }
        print("PASS Snapshot History opens a requested snapshot and leaves ordinary entry unselected")
    }

    private static func verifyClusterEdits(window: NSWindow, workspace: DesktopWorkspace, fixture: URL) async throws {
        workspace.closeAuxiliary()
        let longValue = "shared-compute-balanced-for-latency-sensitive-batch-workloads"
        let (labelsSheet, _) = try await openClusterEditor(.labels, kind: .nodes, name: "worker-ui-01",
                                                           window: window, workspace: workspace)
        try await enter("nodepool=general\nteam=runtime\nplatform.example.net/workload-placement-and-isolation-profile=\(longValue)",
                        in: .mutationField("labels"), sheet: labelsSheet)
        let labelDiffs = [
            ClusterEditDifference(id: "team", before: "platform", after: "runtime"),
            .init(id: "platform.example.net/workload-placement-and-isolation-profile", before: nil, after: longValue)
        ]
        try await previewAndContinue(labelDiffs, field: .mutationField("labels"), in: labelsSheet)
        try clickButton(.mutationCancel, in: labelsSheet)
        try await wait("cancel node label editor") { window.attachedSheet == nil && workspace.resourceMutation == nil }
        try require(try auditCount("cluster-dry-run", resource: "nodes", in: fixture) == 2
                    && auditCount("cluster-patch", resource: "nodes", in: fixture) == 0,
                    "Node label preview should run twice and cancel without saving.")
        print("PASS 690-point node label editor, long label diff, Continue Editing and Cancel")

        let (quotaSheet, _) = try await openClusterEditor(.quota, kind: .namespaces, name: "qa", window: window,
                                                          workspace: workspace)
        let pods = Element.mutationField("pods")
        try await enter("24", in: pods, sheet: quotaSheet)
        let quotaDiffs = [ClusterEditDifference(id: "pods", before: "40", after: "24")]
        try await previewAndContinue(quotaDiffs, field: pods, in: quotaSheet, checkQuotaWarning: true)
        try clickButton(.mutationCancel, in: quotaSheet)
        try await wait("cancel quota editor") { window.attachedSheet == nil && workspace.resourceMutation == nil }
        try require(try auditCount("cluster-dry-run", resource: "resourcequotas", in: fixture) == 2
                    && auditCount("cluster-patch", resource: "resourcequotas", in: fixture) == 0,
                    "Quota preview should run twice and cancel without saving.")
        print("PASS 690-point namespace quota editor, diff, current-usage warning and Cancel")

        let (hpaSheet, hpa) = try await openClusterEditor(.autoscaler, kind: .horizontalpodautoscalers, name: "checkout-api",
                                                         window: window, workspace: workspace)
        let minimum = Element.mutationField("minReplicas")
        try await enter("10", in: minimum, sheet: hpaSheet)
        try clickButton(.mutationReview, in: hpaSheet)
        try await wait("HPA replica range validation") {
            observations[.mutationError]?.message == studioText("最少副本不能超过最多副本。")
        }
        try require(try auditCount("cluster-dry-run", resource: "horizontalpodautoscalers", in: fixture) == 0,
                    "The invalid replica range passed to server preview.")
        try await enter("2", in: minimum, sheet: hpaSheet)
        try await enter("12", in: .mutationField("maxReplicas"), sheet: hpaSheet)
        try await enter("90", in: .mutationField("stabilizationWindowSeconds"), sheet: hpaSheet)
        try await enter("75", in: .mutationField("metric.0"), sheet: hpaSheet)
        let policyDiffs = [
            ClusterEditDifference(id: "maxReplicas", before: "8", after: "12"),
            .init(id: "stabilizationWindowSeconds", before: nil, after: "90"),
            .init(id: "metric.0", before: "65", after: "75", unit: "%")
        ]
        try await previewAndContinue(policyDiffs, field: minimum, in: hpaSheet)
        try clickButton(.mutationConfirm, in: hpaSheet)
        try await wait("HPA confirmation closes the sheet") { window.attachedSheet == nil && workspace.resourceMutation == nil }
        guard let connection = workspace.connection else { throw DesktopReadError("Lost the fixture connection.") }
        let updated = try await DesktopResourceReader.row(hpa.reference, in: connection)
        try require(updated.autoscaler?.maximum == 12 && updated.autoscaler?.stabilization == 90
                    && updated.autoscaler?.metrics.first?.goal == "75",
                    "The confirmed HPA policy could not be read back from the fixture.")
        try require(try auditCount("cluster-dry-run", resource: "horizontalpodautoscalers", in: fixture) == 2
                    && auditCount("cluster-patch", resource: "horizontalpodautoscalers", in: fixture) == 1,
                    "HPA editing should preview twice and submit one confirmed update.")
        print("PASS 690-point HPA policy editor, validation, diff and Confirm Save with read-back")
    }

    private static func openClusterEditor(_ mode: ClusterResourceEditMode, kind: DesktopResourceKind, name: String,
                                          window: NSWindow, workspace: DesktopWorkspace) async throws -> (NSWindow, DesktopResourceRow) {
        observations.removeAll()
        actions.removeAll()
        try await wait("previous sheet dismisses") { window.attachedSheet == nil }
        workspace.setKind(kind)
        try await wait("inventory for " + name) {
            workspace.rows.contains { $0.reference.kind == kind && $0.reference.name == name }
        }
        guard let row = workspace.rows.first(where: { $0.reference.kind == kind && $0.reference.name == name }) else {
            throw DesktopReadError("No fixture resource named " + name)
        }
        workspace.selection = row.id
        workspace.inspectSelection(tab: .overview)
        if mode == .quota {
            try await wait("namespace quota tab") { observations[.clusterQuotaTab] != nil }
            try invokeInspectorAction(.clusterQuotaTab, in: window)
            try await wait("namespace quota tab selection") { observations[.clusterQuotaTab]?.message == "selected" }
            try await wait("quota edit button") { observations[.clusterQuotaEdit] != nil }
            try invokeInspectorAction(.clusterQuotaEdit, in: window)
        } else {
            try require(workspace.canEditClusterResource(mode, row: row), "The inspector cannot edit " + name)
            workspace.presentClusterEdit(mode, row: row)
        }
        try await wait("native editing sheet for " + name) {
            window.attachedSheet != nil && observations[.mutationReview] != nil
        }
        guard let sheet = window.attachedSheet else { throw DesktopReadError("No attached editing sheet.") }
        try require(window.frame.width == 690 && sheet.frame.width < window.frame.width && sheet.frame.height < window.frame.height,
                    "The editing sheet does not fit in the 690-point window.")
        try checkControls([.mutationReview, .mutationCancel], in: sheet, footer: true)
        return (sheet, row)
    }

    private static func previewAndContinue(_ expected: [ClusterEditDifference], field: Element, in sheet: NSWindow,
                                           checkQuotaWarning: Bool = false) async throws {
        func preview() async throws {
            try clickButton(.mutationReview, in: sheet)
            try await wait("verified differences and preview footer") {
                observations[.mutationDifferences]?.differences != nil && observations[.mutationBack] != nil
                    && observations[.mutationConfirm] != nil && (!checkQuotaWarning || observations[.quotaWarning] != nil)
            }
            let shown = observations[.mutationDifferences]?.differences ?? []
            try require(shown.count == expected.count && expected.allSatisfy { change in
                shown.contains { $0.id == change.id && $0.before == change.before && $0.after == change.after && $0.unit == change.unit }
            }, "Unexpected preview differences: \(shown)")
            try checkControls([.mutationDifferences], in: sheet)
            try checkControls([.mutationBack, .mutationCancel, .mutationConfirm], in: sheet, footer: true)
            let previewHeader = try bounds(of: .mutationDifferences)
            let footer = try bounds(of: .mutationConfirm)
            try require(previewHeader.maxY < footer.minY, "Preview content overlaps the bottom buttons.")
        }

        try await preview()
        observations[field] = nil
        observations[.mutationReview] = nil
        observations[.mutationDifferences] = nil
        observations[.quotaWarning] = nil
        try clickButton(.mutationBack, in: sheet)
        try await wait("Continue Editing restores the form") { observations[field] != nil && observations[.mutationReview] != nil }
        try checkControls([.mutationReview, .mutationCancel], in: sheet, footer: true)
        try await preview()
    }

    private static func enter(_ value: String, in field: Element, sheet: NSWindow) async throws {
        try await wait("visible editable field \(field)") { observations[field] != nil }
        try checkControls([field], in: sheet)
        let frame = try bounds(of: field)
        let point = NSPoint(x: frame.midX, y: sheet.frame.height - frame.midY)
        guard let content = sheet.contentView, let control = editableControl(in: content, at: point),
              sheet.makeFirstResponder(control), let editor = sheet.firstResponder as? NSTextView else {
            throw DesktopReadError("No usable native text editor for \(field) at \(frame).")
        }
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private static func editableControl(in view: NSView, at point: NSPoint) -> NSView? {
        guard !view.isHiddenOrHasHiddenAncestor, view.convert(view.bounds, to: nil).contains(point) else { return nil }
        if let textView = view as? NSTextView, textView.isEditable { return textView }
        if let textField = view as? NSTextField, textField.isEditable { return textField }
        for child in view.subviews.reversed() {
            if let control = editableControl(in: child, at: point) { return control }
        }
        return nil
    }

    private static func clickButton(_ element: Element, in window: NSWindow) throws {
        try checkControls([element], in: window)
        let frame = try bounds(of: element)
        try click(NSPoint(x: frame.midX, y: frame.midY), in: window)
    }

    private static func invokeInspectorAction(_ element: Element, in window: NSWindow) throws {
        try checkControls([element], in: window)
        guard let action = actions[element] else { throw DesktopReadError("No inspector action for \(element).") }
        action()
    }

    private static func checkControls(_ elements: [Element], in window: NSWindow, footer: Bool = false) throws {
        for element in elements {
            let frame = try bounds(of: element)
            let inFooter = !footer || frame.minY >= window.frame.height - 60
            try require(frame.width >= (footer ? 24 : 16) && frame.height >= (footer ? 16 : 12) && frame.minX >= 0 && frame.minY >= 0
                        && frame.maxX <= window.frame.width && frame.maxY <= window.frame.height && inFooter,
                        "Control \(element) is clipped or outside the expected layout: \(frame).")
        }
    }

    private static func verifyInlineGuide(_ state: DesktopInspectorGuidanceState, in window: NSWindow) async throws -> CGRect {
        try await wait("collapsed inline guide for \(state)") {
            guard let guide = observations[.inlineDisclosure] else { return false }
            return guide.state == state && guide.frame.height < 45
        }
        let collapsed = try bounds(of: .inlineDisclosure)
        try require(collapsed.minY < 230 && collapsed.maxX <= window.frame.width,
                    "The folded guide is outside the list header.")
        try clickDisclosure(collapsed, in: window)
        try await wait("expanded inline guide for \(state)") {
            guard let guide = observations[.inlineDisclosure] else { return false }
            return guide.state == state && guide.frame.height > collapsed.height + 50
        }
        let expanded = try bounds(of: .inlineDisclosure)
        try require(abs(collapsed.minY - expanded.minY) < 2, "Expanding the guide moved it away from the toolbar.")
        return expanded
    }

    private static func clickDisclosure(_ frame: CGRect, in window: NSWindow) throws {
        try click(NSPoint(x: frame.minX + 6, y: frame.midY), in: window)
    }

    private static func click(_ point: NSPoint, in window: NSWindow) throws {
        // SwiftUI supplies a top-origin window position. AppKit mouse events use a bottom origin.
        let location = NSPoint(x: point.x, y: window.frame.height - point.y)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                throw DesktopReadError("Could not send a native mouse event.")
            }
            if window.sheetParent != nil {
                window.sendEvent(event)
            } else {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    private static func bounds(of element: Element) throws -> CGRect {
        guard let observation = observations[element], !observation.frame.isEmpty else {
            throw DesktopReadError("No visible layout for \(element).")
        }
        return observation.frame
    }

    private static func auditCount(_ operation: String, resource: String? = nil, in directory: URL) throws -> Int {
        let audit = try String(contentsOf: directory.appendingPathComponent("gui-audit.jsonl"), encoding: .utf8)
        let decoder = JSONDecoder()
        return try audit.split(separator: "\n").map { try decoder.decode(AuditEntry.self, from: Data($0.utf8)) }
            .count { $0.operation == operation && (resource == nil || $0.resource == resource) }
    }

    private static func wait(_ label: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard .now < deadline else { throw DesktopReadError("Timed out waiting for \(label).") }
            try await Task.sleep(for: .milliseconds(70))
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw DesktopReadError(message) }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("FAIL Desktop UI: \(message)\n".utf8))
        exit(1)
    }
}
#endif
