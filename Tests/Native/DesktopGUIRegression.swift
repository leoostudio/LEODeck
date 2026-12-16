#if DESKTOP_GUI_REGRESSION
import AppKit
import SwiftUI

@MainActor
enum DesktopGUIRegression {
    enum Element: Hashable {
        case finderDuplicates, compactBack
        case podMetric, nodeMetric, dashboardChart, commandSearch, monitoringSettings, monitoringPages
        case aiComposer, aiEvidence, aiOverview, aiConversation
        case inlineDisclosure, inspectorViewport, inspectorGuide, diagnosticDisclosure, retry, allAPIs
        case clusterQuotaTab, clusterQuotaEdit
        case snapshotDocument, yamlText, yamlReload, yamlLocal, yamlApply, yamlChanges, yamlGrip, yamlApprove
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
        UserDefaults.standard.set(true, forKey: DesktopBetaFeature.aiAssistant.defaultsKey)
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
            if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_ONLY"] == "1" {
                let workspace = controller.workspace
                try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
                workspace.setKind(.pods)
                try await wait("fixture Pod") { workspace.rows.first?.pod != nil }
                guard let row = workspace.rows.first, let connection = workspace.connection else {
                    throw DesktopReadError("Missing diagnostic fixture")
                }
                try await verifyDiagnosis(window: window, workspace: workspace, model: model, row: row, connection: connection)
                NSApp.terminate(nil)
                return
            }
            try await verifyEditorSafeguards()
            try await verify(window: window, workspace: controller.workspace, model: model)
            try await verifyHelmNamespaceSwitch(workspace: controller.workspace, model: model)
            try await verifySnapshotSelection(workspace: controller.workspace, model: model)
            try await verifyClusterEdits(window: window, workspace: controller.workspace, fixture: model.files.directory)
            try await verifyMenuHealth(model)
            NSApp.terminate(nil)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private static func verifyMenuHealth(_ model: WorkbenchModel) async throws {
        guard let delegate = NSApp.delegate as? LEOStudioDelegate,
              let context = model.contexts.first(where: { $0.name == "desktop-fixture" }) else {
            throw DesktopReadError("Missing fixture for the status menu.")
        }
        model.selectContext(context)
        model.selectNamespace("qa")
        let health = model.health
        try require(!health.settings.background && !health.settings.notify, "Background requests must be opt-in.")
        delegate.togglePanel()
        try await wait("health dashboard") {
            model.panelVisible && model.page == .health && health.pods.total == 4 && health.nodes.ready == 1
        }
        guard let panel = NSApp.windows.first(where: { $0 is WorkbenchPanel && $0.isVisible }) else {
            throw DesktopReadError("The status panel is missing.")
        }
        try await wait("health metric cards") { observations[.nodeMetric] != nil && observations[.podMetric] != nil }
        try checkControls([.podMetric, .nodeMetric, .monitoringSettings], in: panel)
        try clickButton(.podMetric, in: panel)
        try await wait("Pod chart") { observations[.dashboardChart] != nil }
        try checkControls([.dashboardChart], in: panel)
        let nodeReads = try auditCount("list", resource: "nodes", in: model.files.directory)
        model.navigate(to: .alerts)
        model.selectNamespace("ops")
        try await wait("alert scope") { health.scope?.namespace == "ops" && health.pods.total == 1 }
        try require(try health.nodes.ready == 1 && auditCount("list", resource: "nodes", in: model.files.directory) == nodeReads,
                    "Changing namespaces reloaded cluster nodes.")
        model.navigate(to: .commands)
        try await wait("on-demand monitor stop") { !health.pods.available && !health.nodes.available }
        try await wait("command search") { observations[.commandSearch] != nil }
        try checkControls([.commandSearch], in: panel)
        health.settings.economy = true
        health.settings.background = true
        delegate.togglePanel()
        try await wait("background health") { !model.panelVisible && health.pods.total == 1 && health.nodes.ready == 1 }
        health.settings.background = false
        try await wait("background monitor stop") { !health.pods.available && !health.nodes.available }
        delegate.togglePanel()
        try await wait("monitoring settings gear") { model.panelVisible && panel.isVisible && panel.isKeyWindow }
        try clickButton(.monitoringSettings, in: panel)
        try await wait("monitoring settings") { observations[.monitoringPages]?.message == "background" && !model.panelVisible }
        guard let settings = NSApp.keyWindow else { throw DesktopReadError("Missing settings window.") }
        try checkControls([.monitoringPages], in: settings)
        let picker = try bounds(of: .monitoringPages)
        for (offset, name) in ["history", "notifications", "rules"].enumerated() {
            let center = picker.minX + (Double(offset) + 1.5) * picker.width / 4
            try click(NSPoint(x: center, y: picker.midY), in: settings)
            try await wait("monitoring page " + name) { observations[.monitoringPages]?.message == name }
        }
        print("PASS menu dashboard, trend, alert namespace, shared nodes, commands, background monitoring and settings")
    }

    private static func verifyYAMLPreviewReturn() async throws {
        let session = YAMLEditorSession()
        let initial = String(repeating: "  - name: demo\n", count: 100)
        var draft = initial
        let binding = Binding(get: { draft }, set: { draft = $0 })
        func editor() -> AnyView {
            AnyView(YAMLCodeEditor(text: binding, editable: true, label: "YAML", baseline: initial, session: session))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: editor())
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let view = editableControl(in: host, at: NSPoint(x: 240, y: 160)) as? NSTextView else {
            throw DesktopReadError("Missing native YAML editor.")
        }
        view.setSelectedRange(NSRange(location: 900, length: 0))
        view.insertTab(nil)
        let caret = view.selectedRange()
        view.scrollRangeToVisible(caret)
        guard let y = view.enclosingScrollView?.contentView.bounds.minY, y > 0, caret.location == 902 else {
            throw DesktopReadError("Tab failed to insert two spaces in a scrolled editor.")
        }
        host.rootView = AnyView(Text("Preview"))
        host.layoutSubtreeIfNeeded()
        try await wait("YAML preview") { view.window == nil }
        host.rootView = editor()
        host.layoutSubtreeIfNeeded()
        try await wait("YAML scroll restoration") { view.enclosingScrollView?.contentView.bounds.minY == y }
        try require(view.selectedRange() == caret && view.undoManager?.canUndo == true, "Preview lost selection or undo.")
        view.undoManager?.undo()
        try require(draft == initial, "Undo after YAML preview did not restore the original document.")
    }

    private static func verifyEditorSafeguards() async throws {
        try await verifyYAMLPreviewReturn()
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
                    && conflict?.engine.automatic.map(\.id) == ["/spec/image"]
                    && conflict?.engine.remoteOnly.map(\.id) == ["/spec/replicas"]
                    && conflict?.proposed.contains("demo-v2") == true && conflict?.proposed.contains("replicas: 4") == true, "YAML recovery lost a version or change.")
        do {
            _ = try await DesktopYAMLDraftRecovery.reconcile(previous: preview(original), local: local, updated: preview(remote, uid: "new"))
            throw DesktopReadError("Accepted recovery against a replacement resource.")
        } catch ResourceMutationFailure.targetChanged {}

        let entry = ConfigurationEntry(section: .data, format: .text, key: "sample", value: "demo")
        var overwrite = ConfigurationKeyOverwrite()
        overwrite.observe("name: café")
        overwrite.observe("name: café")
        try require(!overwrite.blocked, "An unrelated key change blocked a quick edit.")
        overwrite.observe("name: cafe\u{301}")
        try require(overwrite.blocked, "A byte-level key change bypassed review.")
        overwrite.approved = true
        try require(!overwrite.blocked, "Approval did not unblock the current review.")
        overwrite.observe("name: newer")
        try require(overwrite.blocked, "Quick edit reused approval across a second conflict.")
        overwrite.approved = true
        overwrite.observe("name: newer")
        try require(overwrite.blocked, "Reload forgot the earlier overwrite risk.")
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
        navigation.request(.section(.tools, focus: .addFile))
        try require(navigation.connectionFocus == .addFile, "Missing kubeconfig did not target Add Files")
        navigation.updateDraftStatus(true, in: .tools)
        try require(!navigation.canClose() && navigation.pendingDeparture == .close, "An unsaved connection allowed closing")
        navigation.pendingDeparture = nil
        navigation.request(.section(.aws))
        try require(navigation.section == .tools && navigation.pendingDeparture == .section(.aws), "Unsaved connection was bypassed")
        navigation.confirmDeparture(to: .section(.aws))
        try require(navigation.canClose(), "Approved departure did not clear the connection draft")
        print("PASS cluster connection focus and draft navigation protection")
        navigation.updateDraftStatus(true, in: .aws)
        navigation.request(.menuBarFields)
        try require(navigation.pendingDeparture == .menuBarFields && navigation.section == .aws,
                    "Status fields bypassed the current draft.")
        navigation.confirmDeparture(to: .menuBarFields)
        try require(navigation.section == .workbench && navigation.menuBarFocusRequest != nil,
                    "Status fields did not open the Workbench section.")
        navigation.updateDraftStatus(true, in: .workbench)
        navigation.request(.section(.monitoring))
        try require(navigation.pendingDeparture == .section(.monitoring) && navigation.section == .workbench,
                    "Monitoring settings bypassed the current draft.")
        navigation.confirmDeparture(to: .section(.monitoring))
        try require(navigation.section == .monitoring && navigation.canClose(), "Cannot open monitoring settings.")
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

    private static func verifyDiagnosis(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel,
                                        row: DesktopResourceRow, connection: DesktopConnection) async throws {
        let assistant = workspace.aiAssistant
        let api = try AIModelConfiguration(address: "https://example.invalid/v1/chat/completions",
                                           model: "fixture", credentialID: UUID())
        try require(model.saveAIProvider(.api(api)), "Cannot prepare fixture diagnosis provider")
        let alternate = try AIModelConfiguration(address: "https://other.invalid/v1/chat/completions",
                                                 model: "other-fixture", credentialID: UUID())
        try require(model.saveAIProvider(.api(alternate), retainAPI: true)
            && model.preferences.aiAlternateModels == [api], "The second saved profile lost the original key reference")
        try require(model.selectAIProvider(AIProviderConfiguration.api(api).selectionID, for: connection)
            && model.preferences.aiProvider(for: connection) == .api(api), "Cluster-specific provider was not selected")
        defer {
            _ = model.selectAIProvider("", for: connection)
            assistant.close()
            workspace.hideAssistant()
            workspace.hideSessions()
        }
        workspace.diagnose(row, in: connection)
        try await wait("AI overview with fixture status") {
            assistant.snapshot != nil && observations[.aiOverview] != nil && observations[.aiComposer] != nil
        }
        try require(assistant.scope?.pod == row.reference && assistant.turns.isEmpty && assistant.phase == .idle,
                    "Opening the diagnosis collected the wrong resource or sent a request")
        let composer = try bounds(of: .aiComposer)
        try require(composer.minX >= 0 && composer.maxX <= window.frame.width + 1 && composer.height > 15,
                    "The AI composer is clipped in the narrow window.")
        assistant.page = .evidence
        try await wait("AI evidence options") { observations[.aiEvidence] != nil }
        assistant.question = "fixture api_key=hidden-value"
        let preview = assistant.preview(for: .api(api))
        try require(preview?.canSend == true && preview?.messages.last?.content.contains("hidden-value") == false,
                    "The AI request preview is not redacted")
        assistant.page = .conversation
        try await wait("AI conversation") { observations[.aiConversation] != nil }
        try require(assistant.turns.isEmpty && assistant.question.contains("fixture"), "Tab switch lost the draft")
        print("PASS native AI overview, masked preview, evidence, conversation, retained profiles and cluster selection")
    }

    private static func prepareNarrowFixture(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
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
        workspace.panes.sessionsVisible = false
        try await wait("fixture connection") { workspace.connection?.context.name == context.name }

        var frame = window.frame
        frame.size = NSSize(width: 690, height: 520)
        window.setFrame(frame, display: true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await wait("690-point window") { window.frame.size == frame.size && workspace.panes.compactResourceLayout }
    }

    private static func verifyKeyboard(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        guard let controller = window.windowController as? DesktopWindowController, let context = model.activeContext else {
            throw DesktopReadError("Missing window or keyboard fixture")
        }
        func keyEvent(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
                throw DesktopReadError("Could not synthesize a key press")
            }
            return event
        }
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws {
            NSApp.sendEvent(try keyEvent(code, characters, flags))
        }
        func table(in view: NSView?) -> NSTableView? {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let list = view as? NSTableView, list.numberOfRows == 4 && list.numberOfColumns > 1 { return list }
            for child in view.subviews {
                if let list = table(in: child) { return list }
            }
            return nil
        }
        workspace.setBatchMode(true)
        let rows = workspace.visibleRows
        try require(rows.count == 4 && workspace.batchMode, "Expected four Pods in batch mode")
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await wait("batch table focus") {
            guard let list = table(in: window.contentView) else { return false }
            return window.makeFirstResponder(list) && window.isKeyWindow && !workspace.resourceSearchActive
        }
        workspace.selection = rows[0].id
        try key(49, " ")
        try await wait("Space marks selected Pod") { workspace.batchMarks == [rows[0].id] }
        workspace.selection = rows[1].id
        try key(49, " ", .shift)
        try await wait("Shift Space marks a range") { workspace.batchMarks == Set(rows.prefix(2).map(\.id)) }
        try key(0, "a", [.command, .shift])
        try await wait("mark all visible Pods") { workspace.batchMarks == Set(rows.map(\.id)) }
        try key(53, "\u{1b}")
        try await wait("Escape clears batch marks") { workspace.batchMarks.isEmpty }
        controller.findInWorkspace()
        try await wait("filter field focus") { workspace.resourceSearchActive && window.firstResponder is NSTextView }
        try key(49, " ")
        try await wait("Space typed into filter") { workspace.search == " " }
        try require(workspace.batchMarks.isEmpty, "Typing in the filter marked a Pod")
        workspace.search = ""
        workspace.setBatchMode(false)
        print("PASS native batch marking, range, mark all, Escape and filter focus")

        let scope = model.contextScope(for: context)
        try require(model.saveContextSettings(displayName: nil, readOnly: nil, namespaceChanges: [
            "ops": .init(includeInSettings: true), "qa": .init(includeInSettings: true)
        ], for: scope), "Could not configure Finder namespaces")
        workspace.synchronize(with: model)
        try require(workspace.setNamespace(.all), "Cannot open all configured namespaces")
        try await wait("five Pods across two namespaces") { workspace.rows.count == 5 && !workspace.loading }
        observations[.compactBack] = nil
        observations[.finderDuplicates] = nil
        try await wait("filter focus before Finder") { workspace.resourceSearchActive && window.firstResponder is NSTextView }
        let shortcut = try keyEvent(40, "k", .control)
        let previousShortcut = model.desktopSearchShortcut
        guard let binding = DesktopSearchShortcut.Key(event: shortcut), model.setDesktopSearchShortcut(.key(binding)) else {
            throw DesktopReadError("Could not register Control-K")
        }
        defer { model.setDesktopSearchShortcut(previousShortcut) }
        func openFinder() async throws {
            try key(40, "k", .control)
            try await wait("Control-K opens Finder and focuses name field") {
                workspace.resourceFinder != nil && !workspace.resourceSearchActive && window.firstResponder is NSTextView
            }
        }
        try await openFinder()
        try key(53, "\u{1b}")
        try await wait("Escape restores filter focus") {
            workspace.resourceFinder == nil && workspace.resourceSearchActive && window.firstResponder is NSTextView
        }
        try await openFinder()
        guard let editor = window.firstResponder as? NSTextView else { throw DesktopReadError("No Finder field editor") }
        editor.insertText("api-02", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("identical Pod names across verified namespaces") {
            observations[.finderDuplicates]?.message == "2"
        }
        try key(36, "\r")
        try await wait("confirmation for duplicate names") {
            observations[.finderDuplicates]?.message == "confirm"
        }
        try require(workspace.resourceFinder != nil && workspace.foundResource == nil, "Return opened an ambiguous Pod")
        try key(125, "\u{f701}", [.function, .numericPad])
        try key(36, "\r")
        try await wait("explicit Finder target") { workspace.resourceFinder == nil && workspace.foundResource != nil }
        try require(workspace.foundResource?.reference.uid == "desktop-qa-Pod-api-02" && workspace.namespace.isAggregate,
                    "Finder opened the wrong same-name Pod or changed the workspace scope")
        try await wait("focused back action") {
            observations[.compactBack]?.message == "focused" && !(window.firstResponder is NSTextView)
        }
        try key(53, "\u{1b}")
        try await wait("Escape returns to the resource list") { !workspace.isInspectorVisible }
        workspace.dismissFoundResource()
        try require(workspace.setNamespace(.named("qa")), "Failed to return to QA")
        try await wait("QA Pod inventory") { workspace.rows.count == 4 && !workspace.loading }
        print("PASS Control-K, Finder keyboard disambiguation, scoped Pod identity and compact inspector return")
    }

    private static func verify(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
        let frame = window.frame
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
            workspace.panes.showingInspector = true
            window.setFrame(wide, display: true)
            try await wait("wide sidebar label width") {
                workspace.showsSidebarLabels && railWidth(in: window.contentView) == DesktopResourceSidebar.expandedWidth
            }
            window.setFrame(frame, display: true)
            try await wait("return to 690 points with inspector") {
                window.frame.width == 690 && workspace.panes.compactResourceLayout && !workspace.showsSidebarLabels
                    && railWidth(in: window.contentView) == DesktopResourceSidebar.width
            }
            print("PASS measured the expanded sidebar and returned to the 690-point icon rail")
        }
        guard let first = workspace.rows.first, let connection = workspace.connection else {
            throw DesktopReadError("Missing Pod or connection")
        }
        try await verifyDiagnosis(window: window, workspace: workspace, model: model, row: first, connection: connection)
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

        workspace.resetListFilters()
        try await verifyKeyboard(window: window, workspace: workspace, model: model)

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
        try await wait("cancel node label editor") { window.attachedSheet == nil && workspace.dialogs.resourceMutation == nil }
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
        try await wait("cancel quota editor") { window.attachedSheet == nil && workspace.dialogs.resourceMutation == nil }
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
        try await wait("HPA confirmation closes the sheet") { window.attachedSheet == nil && workspace.dialogs.resourceMutation == nil }
        guard let connection = workspace.connection else { throw DesktopReadError("Lost the fixture connection.") }
        let updated = try await DesktopResourceReader.row(hpa.reference, in: connection)
        try require(updated.autoscaler?.maximum == 12 && updated.autoscaler?.stabilization == 90
                    && updated.autoscaler?.metrics.first?.goal == "75",
                    "The confirmed HPA policy could not be read back from the fixture.")
        try require(try auditCount("cluster-dry-run", resource: "horizontalpodautoscalers", in: fixture) == 2
                    && auditCount("cluster-patch", resource: "horizontalpodautoscalers", in: fixture) == 1,
                    "HPA editing should preview twice and submit one confirmed update.")
        print("PASS 690-point HPA policy editor, validation, diff and Confirm Save with read-back")
        try await verifyYAMLConflict(window: window, workspace: workspace, row: updated, fixture: fixture)
    }

    private static func dragYAMLGrip(_ sheet: NSWindow, by offset: NSPoint) async throws {
        try await wait("resize grip") { observations[.yamlGrip] != nil }
        let grip = try bounds(of: .yamlGrip)
        let origin = NSPoint(x: grip.midX, y: sheet.frame.height - grip.midY)
        let point = sheet.convertPoint(toScreen: origin)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let destination = type == .leftMouseDown ? point : NSPoint(x: point.x + offset.x, y: point.y + offset.y)
            guard let event = NSEvent.mouseEvent(with: type, location: sheet.convertPoint(fromScreen: destination),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw DesktopReadError("Could not synthesize a resize gesture.") }
            sheet.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(350))
    }

    private static func resizeYAMLSheet(_ sheet: NSWindow, parent: NSWindow, draft: String) async throws {
        try require(sheet.frame.width < parent.frame.width && sheet.frame.height < parent.frame.height,
                    "YAML sheet did not adapt to the narrow workbench.")
        let original = try bounds(of: .yamlText)
        // The first drag must work even when another workbench window has focus.
        let other = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 180, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.makeKeyAndOrderFront(nil)
        defer { other.orderOut(nil) }
        try require(!sheet.isKeyWindow, "The YAML sheet did not lose focus before the resize test.")
        try await dragYAMLGrip(sheet, by: NSPoint(x: 115, y: -120))
        let larger = try bounds(of: .yamlText)
        try require(sheet.styleMask.contains(.resizable) && larger.width > original.width + 60 &&
                    larger.height > original.height + 30 && observations[.yamlText]?.message == draft,
                    "Dragging the YAML grip failed or changed the draft. Before \(original) after \(larger) window \(sheet.frame)")
        try checkControls([.mutationCancel, .mutationReview], in: sheet, footer: true)
    }

    private static func verifyYAMLConflict(window: NSWindow, workspace: DesktopWorkspace,
                                           row: DesktopResourceRow, fixture: URL) async throws {
        observations.removeAll()
        workspace.presentResourceMutation(.editYAML, for: row)
        try await wait("ordinary HPA YAML editor") {
            observations[.yamlText]?.message?.contains("maxReplicas: 12") == true && observations[.mutationReview] != nil
        }
        guard let sheet = window.attachedSheet, let original = observations[.yamlText]?.message else {
            throw DesktopReadError("Missing YAML editor")
        }
        let edited = original.replacingOccurrences(of: "maxReplicas: 12", with: "maxReplicas: 14")
        try await enter(edited, in: .yamlText, sheet: sheet)
        try await wait("local YAML edit") { observations[.yamlText]?.message == edited }

        try await resizeYAMLSheet(sheet, parent: window, draft: edited)

        // The competing operator updates a different field and the same field.
        let file = fixture.appendingPathComponent("checkout-hpa.json")
        var resized = sheet.frame.size
        func updateCluster(minimum: Int, maximum: Int) throws {
            var resource = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            var metadata = resource["metadata"] as! [String: Any]
            metadata["resourceVersion"] = String(100 + minimum)
            resource["metadata"] = metadata
            var spec = resource["spec"] as! [String: Any]
            spec["minReplicas"] = minimum
            spec["maxReplicas"] = maximum
            resource["spec"] = spec
            try JSONSerialization.data(withJSONObject: resource).write(to: file, options: .atomic)
        }
        try updateCluster(minimum: 3, maximum: 13)
        try clickButton(.mutationReview, in: sheet)
        for minimum in [3, 4] {
            try await wait("conflict before reload") { observations[.yamlReload] != nil }
            for element: Element in [.yamlApply, .yamlLocal, .mutationConfirm, .yamlApprove, .yamlChanges] {
                observations[element] = nil
            }
            try clickButton(.yamlReload, in: sheet)
            try await wait("visible conflict choices") {
                // HSplitView can report an offscreen button before the divider settles.
                guard let local = observations[.yamlLocal]?.frame, !local.isEmpty,
                      CGRect(origin: .zero, size: sheet.frame.size).contains(local) else { return false }
                return observations[.yamlApply]?.message == "1" &&
                    observations[.yamlText]?.message?.contains("minReplicas: \(minimum)") == true
            }
            try require(sheet.frame.size == resized, "Conflict reset the YAML window size.")
            try clickButton(.mutationReview, in: sheet)
            try require(observations[.mutationConfirm] == nil, "Unresolved YAML conflict reached confirmation.")
            try clickButton(.yamlLocal, in: sheet)
            try await wait("select local conflict value") { observations[.yamlApply]?.message == "0" }
            if minimum == 4 {
                try await dragYAMLGrip(sheet, by: NSPoint(x: -115, y: 120))
                try require(sheet.frame.width < resized.width && sheet.frame.height < resized.height &&
                            observations[.yamlApply]?.message == "0", "Shrinking the sheet lost the conflict choice.")
                resized = sheet.frame.size
                try checkControls([.mutationCancel, .mutationReview], in: sheet, footer: true)
            }
            try clickButton(.yamlApply, in: sheet)
            try await wait("merge keeps both edits") {
                let text = observations[.yamlText]?.message
                return text?.contains("minReplicas: \(minimum)") == true && text?.contains("maxReplicas: 14") == true
            }
            try clickButton(.mutationReview, in: sheet)
            try await wait("field-level preview after rebase") {
                observations[.yamlChanges]?.message == "/spec/maxReplicas" && observations[.mutationConfirm] != nil
            }
            try require(sheet.frame.size == resized, "Preview reset the YAML window size.")
            try await wait("new approval for remote overwrite") { observations[.yamlApprove]?.message == "false" }
            try clickButton(.mutationConfirm, in: sheet)
            try await Task.sleep(for: .milliseconds(200))
            try require(try auditCount("cluster-patch", resource: "horizontalpodautoscalers", in: fixture) == 1,
                        "The YAML patch was submitted without fresh approval.")
            try clickButton(.yamlApprove, in: sheet)
            try await wait("remote overwrite acknowledged") { observations[.yamlApprove]?.message == "true" }
            observations[.yamlReload] = nil
            // Change the object again between dry run and the first submission.
            if minimum == 3 { try updateCluster(minimum: 4, maximum: 15) }
            try clickButton(.mutationConfirm, in: sheet)
        }
        try await wait("merged manifest saved") { window.attachedSheet == nil && workspace.dialogs.resourceMutation == nil }
        let result = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let saved = result["spec"] as! [String: Any]
        try require(saved["minReplicas"] as? Int == 4 && saved["maxReplicas"] as? Int == 14 &&
                    (try auditCount("cluster-patch", resource: "horizontalpodautoscalers", in: fixture)) == 2,
                    "YAML merge lost a field or submitted a duplicate patch.")
        print("PASS native YAML resize, consecutive conflicts, renewed approval and verified save")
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
        // Wait for two consecutive layouts at the same position before clicking the disclosure arrow.
        var previousFrame: CGRect?
        try await wait("collapsed inline guide for \(state)") {
            guard let guide = observations[.inlineDisclosure], guide.state == state,
                  !guide.frame.isEmpty, guide.frame.height < 45 else {
                previousFrame = nil
                return false
            }
            defer { previousFrame = guide.frame }
            return previousFrame == guide.frame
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
