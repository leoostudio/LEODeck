#if DESKTOP_GUI_REGRESSION
import AppKit
import CryptoKit
import SwiftUI

/// AppKit can catch an exception and continue the event loop after unwinding a Swift task.
/// Stop the isolated runner at the first failure, before a later layout pass obscures it.
@MainActor
final class DesktopGUIRegressionApplication: NSApplication {
    override func reportException(_ exception: NSException) {
        let frames = exception.callStackSymbols.prefix(16).joined(separator: "\n")
        let message = "FAIL Desktop UI: \(exception.name.rawValue) \(exception.reason ?? "")\n\(frames)\n"
        FileHandle.standardError.write(Data(message.utf8))
        exit(EXIT_FAILURE)
    }
}

@MainActor
enum DesktopGUIRegression {
    enum Element: Hashable {
        case projectOpenRow(String), projectRootReview, projectRootConfirm, projectRootCancel
        case projectSourceMode, projectFormMode, projectResourcesMode, projectYAMLMode, projectQuickOpen, projectFindInFile
        case projectExport, projectReplicas, projectFilterBar, projectFilter, projectClearFilter
        case namespaceNew, namespaceName, namespaceQuery, namespaceManage, namespaceUse, namespaceMember(String), namespaceMemberSearch, namespaceMatches
        case groupUsage(Int?), stopGroupUsage(UUID)
        case jumpGroupUsage(UUID), manageGroupUsage(UUID), retryGroupLive(UUID)
        case groupShortfall(UUID), panelShortfall(UUID), groupElapsed(UUID)
        case creationPreview, creationLocate, secretConsent, riskName, namespaceApproval, menuApproval
        case templateName, templateGenerate, templateReturn
        case creationPartial, creationRetry, creationStop, creationSubmit, finderState, finderDuplicates, compactBack, relationBack, inspectorLoaded
        case podMetric, nodeMetric, dashboardChart, commandSearch, monitoringSettings, monitoringPages
        case dashboardRow(Int), dashboardActions, dashboardMute, dashboardEvents, dashboardLogs
        case dashboardRecovery, dashboardUnavailable, dashboardDetails
        case trendIncident, trendGroupFirst, incidentDetail
        case healthTimeline, healthCoverage, healthRelations, relatedIssue(String)
        case healthBack, healthTarget
        case ingressCheck, ingressPath, ingressCandidate, ingressTLS
        case aiPreset(AIAPIPreset?)
        case aiDiscoveredAgent, aiConnectAgent, aiOnlyTest, aiEnableDraft, aiApplyCluster, aiEffectiveProvider, aiApplyDefault, aiWorkbenchEntry, aiWorkbenchBack
        case agentStart, agentResult, agentCancel, agentHelp, agentReport, agentLocalCheck, agentFullCheck, codexService, codexCustomFields, httpWarning, draftTest, draftSave
        case aiProgressViewport, aiWave, aiWavePhase, aiProgressToggle, aiProgressDetails, aiElapsed, aiGrant, aiCancelReview, aiVerification(String, Int), aiFailure, aiSwitchSelected, aiExpandDraft, aiRefreshStale, aiInvestigation
        case aiPinResource, aiPageAction, aiComposerTarget, aiPageHandoff, aiDismissPageSuggestion
        case pulseCapacity, pulseRackSlot(String), pulseRackNext, pulseRackPrevious
        case pulseHostSource, pulseFallback, pulseHostDetails(String), pulseThroughput(String)
        case pulseViewport, pulseScroll, pulseComposer, pulseQuestion, pulsePreview
        case pulseNode(String), pulseBack, pulseInspector, pulseEvent(String), pulseIssue(String)
        case pulseHistory, pulseHistoryNew, pulseHistoryAll, pulseResume(UUID)
        case pulseAssistant, aiComposer, aiComposerRow, aiSend, aiStop, aiEvidence, aiOverview, aiConversation, aiCheck(String), aiWaitingCard
        case aiConversationLists, aiRestoreConversation, aiRestoredAnswer, aiLastSuggestion, aiMoreSuggestions
        case aiSessions, aiSessionsPanel, aiMemory, aiMemoryPanel, aiTimeline, aiShowTimeline, aiReturnToChat, aiServiceMenu, aiNextStep, aiSuggestion, aiSidebarFocus, aiWorkbenchQuick, aiPreview
        case aiTimelineOptions, aiTimelineExport, aiTimelineFilter, aiTimelineChannel, aiTimelineAttempt(UUID)
        case aiTraceMode, aiTraceGraph, aiTraceIssues, aiTracePlay, aiTraceSearch, aiTraceCount, aiTraceClock, aiTracePrevious, aiTraceNext
        case aiTraceMark(AIConversationTimeline.Execution.Event.ID), aiTraceEvent(AIConversationTimeline.Execution.Event.ID)
        case crashEntry, crashPane, crashRead, crashRollback, crashTimeline, aiCitation(UUID, String), aiCitationDetail
        case crashCause(String), crashFacts, crashMissing
        case inlineDisclosure, inspectorViewport, inspectorGuide, diagnosticDisclosure, retry, allAPIs
        case clusterQuotaTab, clusterQuotaEdit, quotaEstimate, batchHeader
        case historyImport, historyResult, historyCandidate, historyP95(String)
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
    static var historyFixture: URL?
    private static var pageGuidanceOnly: Bool {
        ProcessInfo.processInfo.environment["LEODECK_TEST_PAGE_GUIDANCE_ONLY"] == "1"
    }

    private static func captureFixture(_ window: NSWindow, _ name: String, toolbar: Bool = false,
                                       topHeight: CGFloat? = nil, region: Element? = nil) throws {
        guard let directory = ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"], !directory.isEmpty,
              let view = toolbar ? window.contentView?.superview : window.contentView else { return }
        var rect = view.bounds
        if let region {
            var area = try bounds(of: region).insetBy(dx: -10, dy: -10)
            area.origin.y -= window.frame.height - window.contentLayoutRect.height
            if !view.isFlipped { area.origin.y = rect.maxY - area.maxY }
            rect = rect.intersection(area.integral)
        }
        if toolbar || topHeight != nil {
            let height = topHeight ?? (window.frame.height - window.contentLayoutRect.height)
            if !view.isFlipped { rect.origin.y = rect.maxY - height }
            rect.size.height = height
        }
        guard let image = view.bitmapImageRepForCachingDisplay(in: rect) else { return }
        view.cacheDisplay(in: rect, to: image)
        // The content view can be transparent over the window, especially in XRay.
        // Include its backing color so exported text remains legible in any viewer.
        if let context = NSGraphicsContext(bitmapImageRep: image)?.cgContext {
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                context.setBlendMode(.destinationOver)
                context.setFillColor(window.backgroundColor.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: image.pixelsWide, height: image.pixelsHigh))
                // The system material behind native popovers is outside their cached content view.
                if !window.isOpaque {
                    context.setFillColor(NSColor.windowBackgroundColor.cgColor)
                    context.fill(CGRect(x: 0, y: 0, width: image.pixelsWide, height: image.pixelsHigh))
                }
            }
        }
        let file = StudioLanguage.preference.rawValue + "-" + name + ".png"
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(file))
    }

    nonisolated static func testArchive() -> AIConversationArchive {
        let env = ProcessInfo.processInfo.environment
        let key = env["LEODECK_TEST_ARCHIVE_KEY"].map { SymmetricKey(data: Data($0.utf8)) } ?? SymmetricKey(size: .bits256)
        guard let path = env["LEODECK_DESKTOP_GUI_FIXTURE"], let physical = AILocalCLIConfiguration.physicalPath(path)
        else { preconditionFailure("Missing desktop fixture directory") }
        let folder = URL(fileURLWithPath: physical, isDirectory: true).appendingPathComponent("test-archive")
        return AIConversationArchive(folder: folder, suite: nil,
            keys: .init(read: { key }, create: { _ in }, remove: {}))
    }

    static func makeDelegate() -> LEOStudioDelegate {
        guard NSApp is DesktopGUIRegressionApplication else { fail("Missing AppKit exception reporter") }
        guard let path = ProcessInfo.processInfo.environment["LEODECK_DESKTOP_GUI_FIXTURE"] else {
            fail("Run scripts/test-desktop-ui.command to prepare an isolated fixture.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("custom-resources").path) else {
            fail("The isolated fixture must include custom resources.")
        }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_ARCHIVE_PHASE"] != "resume" {
            UserDefaults.standard.removeObject(forKey: AIConversationArchive.daysKey)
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
            .onDisappear {
                // These assertions must follow mounted controls, not cached frames from a previous page.
                switch element {
                case .pulseRackSlot, .pulseRackNext, .pulseRackPrevious,
                     .pulseHistory, .pulsePreview,
                     .aiDismissPageSuggestion, .aiComposerTarget, .aiPageHandoff, .aiSwitchSelected,
                     .ingressCheck, .ingressPath, .ingressCandidate, .ingressTLS:
                    observations[element] = nil
                    actions[element] = nil
                default: break
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // Report content changes independently of the collapsed form's layout.
    static func recordReport(_ text: String, dismiss: @escaping () -> Void) {
        // Check every transition, including the interval before the new environment read completes.
        if text.contains("Route: direct") && text.contains("Proxy configured: true") {
            fail("A direct route showed a proxy from an earlier settings draft.")
        }
        observations[.agentReport] = Observation(state: nil, differences: nil, message: text, frame: .zero)
        actions[.agentReport] = dismiss
    }

    private static func complete() {
        print("COMPLETE Desktop UI \(StudioLanguage.preference.rawValue)")
        NSApp.terminate(nil)
    }

    private static func focus(_ window: NSWindow, before step: String) async throws {
        func requestKeyWindow() {
            guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
            if !NSApp.isActive { NSApp.activate() }
            window.makeKeyAndOrderFront(nil)
        }
        requestKeyWindow()
        var recheck = ContinuousClock.now + .seconds(1)
        var reopened = false
        var wasReady = false
        do {
            try await wait("active window before " + step) {
                let visible = window.isVisible && window.occlusionState.contains(.visible)
                let ready = visible && NSApp.isActive && window.isKeyWindow && window.attachedSheet == nil
                defer { wasReady = ready }
                if ready { return wasReady }
                guard ContinuousClock.now >= recheck, window.attachedSheet == nil,
                      NSApp.modalWindow == nil else { return false }
                // A second launch or a closing panel can consume the first activation.
                // Keep retries bounded by wait() and never start a second test process.
                recheck = ContinuousClock.now + .seconds(2)
                // Activation is cooperative. A covered test app may never receive a key window
                // from activate() alone. Reopen this exact test bundle once via LaunchServices.
                if !NSApp.isActive && !reopened, let id = Bundle.main.bundleIdentifier,
                   NSRunningApplication.runningApplications(withBundleIdentifier: id).count == 1 {
                    reopened = true
                    let options = NSWorkspace.OpenConfiguration()
                    options.createsNewApplicationInstance = false
                    options.allowsRunningApplicationSubstitution = false
                    options.activates = true
                    options.addsToRecentItems = false
                    options.promptsUserIfNeeded = false
                    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options,
                                                       completionHandler: nil)
                } else {
                    requestKeyWindow()
                }
                return false
            }
        } catch {
            throw DesktopReadError("Focus timeout before \(step) (active=\(NSApp.isActive), key=\(window.isKeyWindow), visible=\(window.isVisible), sheet=\(window.attachedSheet != nil), occluded=\(!window.occlusionState.contains(.visible)), hidden=\(NSApp.isHidden), reopened=\(reopened)).")
        }
    }

    static func run(_ controller: DesktopWindowController?, model: WorkbenchModel) async {
        do {
            guard let controller, let window = controller.window else {
                throw DesktopReadError("The app did not open a workbench window.")
            }
            if let path = ProcessInfo.processInfo.environment["LEODECK_TEST_TRACE_CODEX"], !path.isEmpty {
                try await verifyLiveTrace(window, controller.workspace, model, codex: path)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_TRACE_ONLY"] == "1" {
                try await verifyExecutionTrace()
                complete()
                return
            }
            if pageGuidanceOnly || ProcessInfo.processInfo.environment["LEODECK_TEST_AI_LAYOUT_ONLY"] == "1" {
                if !pageGuidanceOnly { try await focus(window, before: "assistant layout startup") }
                try await verifyAILayout(window, controller.workspace, model)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_PROTECTION_ONLY"] == "1" {
                try await prepareConnection(workspace: controller.workspace, model: model)
                try await verifyCreationProtection(window: window, workspace: controller.workspace, model: model)
                complete()
                return
            }
            // Let the launch window finish becoming key before opening a second settings window.
            try await focus(window, before: "workbench startup")
            if ProcessInfo.processInfo.environment["LEODECK_TEST_PROJECTS_ONLY"] == "1" {
                await model.refresh()
                try await verifyProjectWindows(model)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_PULSE_ONLY"] == "1" {
                try await verifyPulse(window, workspace: controller.workspace, model: model)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_NAMESPACE_GROUPS_ONLY"] == "1" {
                try await verifyNamespaceGroups(window: window, workspace: controller.workspace, model: model)
                complete()
                return
            }
            if let phase = ProcessInfo.processInfo.environment["LEODECK_TEST_ARCHIVE_PHASE"], phase != "normal" {
                try await prepareNarrowFixture(window: window, workspace: controller.workspace, model: model)
                try await verifyArchiveRelaunch(window: window, workspace: controller.workspace, phase: phase)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_GROUP_LOGS_ONLY"] == "1" {
                try await prepareNarrowFixture(window: window, workspace: controller.workspace, model: model)
                try await verifyGroupLogs(window: window, workspace: controller.workspace, fixture: model.files.directory)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_FINDER_ONLY"] == "1" {
                let workspace = controller.workspace
                try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
                workspace.setKind(.pods)
                try await wait("fixture Pods") { workspace.rows.count == 4 && !workspace.loading }
                try await verifyKeyboard(window: window, workspace: workspace, model: model)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_CREATION_ONLY"] == "1" {
                try await prepareNarrowFixture(window: window, workspace: controller.workspace, model: model)
                try await verifyResourceCreation(window: window, workspace: controller.workspace, model: model)
                complete()
                return
            }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_HEALTH_ONLY"] == "1" {
                try await prepareNarrowFixture(window: window, workspace: controller.workspace, model: model)
                try await verifyMenuHealth(model)
                complete()
                return
            }
            for tool in [AIAgentCLI.codex, .claude] {
                try await verifyAgentSettings(in: model.files.directory, tool: tool)
            }
            try await verifyDraftSettings(in: model.files.directory, mode: .api)
            try await verifyDraftSettings(in: model.files.directory, mode: .cli)
            if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_ONLY"] == "1" {
                let workspace = controller.workspace
                try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
                workspace.setKind(.pods)
                try await wait("fixture Pod") { workspace.rows.first?.pod != nil }
                guard let row = workspace.rows.first, let connection = workspace.connection else {
                    throw DesktopReadError("Missing diagnostic fixture")
                }
                try await verifyDiagnosis(window: window, workspace: workspace, model: model, row: row, connection: connection)
                try await verifyCrashLoop(window: window, workspace: workspace, connection: connection, model: model)
                complete()
                return
            }
            try await verifyEditorSafeguards()
            try await verify(window: window, workspace: controller.workspace, model: model)
            try await verifyHelmNamespaceSwitch(workspace: controller.workspace, model: model)
            try await verifySnapshotSelection(workspace: controller.workspace, model: model)
            try await verifyClusterEdits(window: window, workspace: controller.workspace, fixture: model.files.directory)
            try await verifyMenuHealth(model)
            try await verifyProjectWindows(model)
            complete()
        } catch {
            fail(error.localizedDescription)
        }
    }

    private static func verifyProjectQuickOpen(_ project: ProjectWorkspace, in window: NSWindow) async throws {
        func press(_ code: UInt16, _ key: String, in target: NSWindow, flags: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: code) else { throw DesktopReadError("Cannot construct Quick Open event") }
            NSApp.sendEvent(event)
        }

        try await focus(window, before: "Quick Open")
        let paths = project.files.paths
        try require(paths.count == 2, "Quick Open fixture should contain two files")
        try press(35, "p", in: window, flags: .command)
        try await wait("Quick Open sheet") {
            window.attachedSheet?.isKeyWindow == true && observations[.projectQuickOpen]?.message == paths.first
        }
        guard let sheet = window.attachedSheet else { throw DesktopReadError("Missing Quick Open sheet") }
        try press(125, "\u{f701}", in: sheet, flags: [.function, .numericPad])
        try await wait("Quick Open next row") { observations[.projectQuickOpen]?.message == paths.last }
        try await waitForStableFrame(.projectQuickOpen, in: sheet)
        let frame = try bounds(of: .projectQuickOpen)
        try require(frame.minX >= 16 && frame.maxX <= sheet.frame.width - 16, "Clipped Quick Open results: \(frame)")
        try captureFixture(sheet, "project-quick-open")
        try press(126, "\u{f700}", in: sheet, flags: [.function, .numericPad])
        try await wait("Quick Open previous row") { observations[.projectQuickOpen]?.message == paths.first }
        try press(36, "\r", in: sheet)
        try await wait("Quick Open selection") { window.attachedSheet == nil && project.files.selected == paths.first }
    }

    private static func switchProject(from window: NSWindow, to target: NSWindow, root: URL,
                                      clickFolder: Bool) async throws {
        guard let capsule = window.titlebarAccessoryViewControllers.flatMap({ $0.view.subviews })
            .first(where: { $0.identifier?.rawValue == "project.title" }) as? NSGlassEffectView else {
            throw DesktopReadError("Missing glass project switcher")
        }
        let rect = capsule.convert(capsule.bounds, to: nil)
        try captureFixture(window, "project-switch-control", toolbar: true, topHeight: 122)
        try click(NSPoint(x: clickFolder ? rect.minX + 20 : rect.maxX - 16,
                          y: window.frame.height - rect.midY), in: window)
        let row = Element.projectOpenRow(root.path)
        var panel: NSWindow?
        do {
            try await wait("project switcher popover") {
                panel = NSApp.windows.first { $0.isVisible && historyMarker(row, in: $0) != nil }
                return panel?.alphaValue == 1
            }
        } catch {
            let visible = NSApp.windows.filter(\.isVisible).map { "\(type(of: $0)) \($0.frame.size)" }
            throw DesktopReadError("Missing project chooser (folder: \(clickFolder), frame: \(rect), active: \(NSApp.isActive), windows: \(visible))")
        }
        guard let panel, let marker = historyMarker(row, in: panel) else {
            throw DesktopReadError("Missing project row in switcher")
        }
        if clickFolder { try captureFixture(panel, "project-switcher") }
        let frame = marker.convert(marker.bounds, to: nil)
        try click(NSPoint(x: frame.midX, y: panel.frame.height - frame.midY), in: panel)
        try await wait("activate selected project window") { target.isKeyWindow && !panel.isVisible }
    }

    private static func verifyProjectWindows(_ model: WorkbenchModel) async throws {
        let suite = "LEODeck.ProjectUI." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite),
              let first = model.contexts.first(where: { $0.name == "desktop-fixture" }),
              let second = model.contexts.first(where: { $0.name == "desktop-restricted" }) else {
            throw DesktopReadError("Missing isolated project UI fixture.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = model.activeContext
        let beta = DesktopBetaPreferences(defaults: defaults)
        let projects = ProjectWindows(model: model, beta: beta, preferences: .init(defaults: defaults)) {}
        defer { projects.shutdown() }
        func menuLayout() -> [String] {
            // AppKit maintains a dynamic list of windows and updates command titles with focus.
            // Verify app navigation and file commands independently of these system items.
            guard let menu = NSApp.mainMenu else { return [] }
            let commands = menu.items.first { $0.submenu?.title == studioText("文件") }?.submenu?.items ?? []
            return menu.items.map(\.title) + commands.map { $0.title + "|" + $0.keyEquivalent }
        }
        let before = menuLayout()
        let store = model.files.directory.appendingPathComponent("store-api", isDirectory: true)
        let billing = model.files.directory.appendingPathComponent("billing", isDirectory: true)
        let source = """
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: store-api
        spec:
          replicas: 2 # shared setting
          selector:
            matchLabels:
              app: store-api
          template:
            metadata:
              labels:
                app: store-api
            spec:
              containers:
                - name: api
                  image: store/api:v1.8.0
                  ports:
                    - containerPort: 8080
        ---
        apiVersion: v1
        kind: Service
        metadata:
          name: store-api
        spec:
          ports:
            - port: 80
              targetPort: 8080
        """
        let path = "deployment.yaml"
        let storeFile = store.appendingPathComponent(path)
        for dir in [store, billing] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try source.write(to: dir.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try "resources:\n  - deployment.yaml\n".write(to: billing.appendingPathComponent("kustomization.yaml"),
                                                       atomically: true, encoding: .utf8)
        projects.open(store)
        try require(projects.windows.isEmpty && projects.recent.isEmpty, "Project access should be gated by Beta.")
        beta.setEnabled(true, for: .projects)
        projects.installShortcuts()
        projects.open(store)
        guard let controller = projects.windows.first, let window = controller.window else {
            throw DesktopReadError("Project window did not open.")
        }
        let project = controller.workspace
        let preferredWidth = project.treeWidth
        project.treeWidth = 190
        try await waitForStableFrame(.projectFilterBar, in: window)
        try captureFixture(window, "project-filter-narrow", region: .projectFilterBar)
        try await focus(window, before: "project source")
        try await wait("initial local project preview") {
            project.output?.resources.map(\.kind) == ["Deployment", "Service"] && project.exportable &&
                creationEditor(window.contentView)?.string == source
        }
        try clickButton(.projectFilter, in: window)
        try await wait("project filter focus") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        guard let filterEditor = window.firstResponder as? NSTextView else { throw DesktopReadError("Missing file filter editor") }
        filterEditor.insertText("deploy", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForStableFrame(.projectClearFilter, in: window)
        try require(observations[.projectFilter]?.message == "deploy", "Filter did not receive input")
        try captureFixture(window, "project-filter-active", region: .projectFilterBar)
        try clickButton(.projectClearFilter, in: window)
        try await wait("clear project filter") { observations[.projectFilter]?.message == "" }
        window.makeFirstResponder(nil)
        project.treeWidth = preferredWidth
        let storeScope = model.contextScope(for: first)
        let billingScope = model.contextScope(for: second)
        project.associate(storeScope)
        projects.open(billing)
        guard projects.windows.count == 2, let other = projects.windows.last?.workspace else {
            throw DesktopReadError("Missing second project window.")
        }
        try await wait("local Kustomize entry detection") { other.entry == "." && !other.files.scanning }
        try require(other.context == nil && !other.authorized && other.output == nil && !other.rendering,
                    "Opening a project inherited an association or ran an unapproved build.")
        guard let billingWindow = projects.windows.last?.window else { throw DesktopReadError("Missing billing window") }
        try await verifyProjectQuickOpen(other, in: billingWindow)
        other.associate(billingScope)
        other.select(nil)
        other.files.open(path)
        try await wait("second project's single-file preview") { other.exportable && other.resource?.kind == "Deployment" }
        other.select(".")
        try require(other.output == nil && !other.exportable, "Changing entry retained the previous preview.")
        projects.open(store.appendingPathComponent("."))
        try await focus(window, before: "reactivated project")
        try require(projects.windows.count == 2 && projects.recent.count == 2,
                    "Duplicate project generated \(projects.windows.count) windows and \(projects.recent.count) recent entries.")
        try require(project.context == storeScope && other.context == billingScope && model.activeContext == previous,
                    "Opening a project changed the other project's context or the menu bar context.")
        try require(!before.isEmpty && menuLayout() == before, "Menu changed from \(before) to \(menuLayout()).")
        try await wait("project document outline and startup cursor") {
            project.analysis.symbols[path]?.filter { $0.depth == 0 }.count == 2 && project.cursor.line == 1
        }
        let accessories = window.titlebarAccessoryViewControllers
        let glass = accessories.flatMap { $0.view.subviews }.compactMap { $0 as? NSGlassEffectView }
        try require(window.toolbarStyle == .unified && window.toolbar != nil && glass.count == 8,
                    "Project toolbar must use workbench glass groups")
        guard let destination = glass.first(where: { $0.identifier?.rawValue == "project.destination" }),
              let issuesGroup = glass.first(where: { $0.identifier?.rawValue == "project.issueGroup" }),
              let saveGroup = glass.first(where: { $0.identifier?.rawValue == "project.saveGroup" }) else {
            throw DesktopReadError("Missing adaptive project toolbar controls")
        }
        func verifyToolbar() throws {
            // SwiftUI can publish compact mode before the next AppKit layout pass.
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            for accessory in accessories { accessory.view.layoutSubtreeIfNeeded() }
            guard let title = glass.first(where: { $0.identifier?.rawValue == "project.title" }) else {
                throw DesktopReadError("Missing project capsule")
            }
            try require(!title.isHidden && !destination.isHidden && glass.filter(\.isHidden).allSatisfy { $0.frame.isEmpty },
                        "Hidden toolbar surfaces should release their frames")
            let controls = glass.filter { !$0.isHidden }
            let frames = controls.map { $0.convert($0.bounds, to: nil) }.sorted { $0.minX < $1.minX }
            try require(frames.allSatisfy { abs($0.midY - frames[0].midY) < 1 && $0.height == 36 && $0.minX > 0 && $0.maxX <= window.frame.width }
                && zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX },
                        "Overlapping or clipped project controls \(frames)")
            guard let split = accessories.flatMap({ $0.view.subviews }).first(where: { $0.identifier?.rawValue == "project.split" }) else {
                throw DesktopReadError("Missing project column separator")
            }
            let layout = ProjectColumns(width: window.frame.width, workspace: project)
            if layout.preview > 0 {
                let end = destination.convert(destination.bounds, to: nil).maxX
                try require(abs(end - (window.frame.width - layout.preview - 8)) < 1,
                            "Render destination should stay aligned with editor trailing edge")
            }
            let splitX = split.convert(split.bounds, to: nil).minX
            try require(split.isHidden == (layout.tree == 0) && (split.isHidden || abs(splitX - layout.tree) < 1),
                        "Toolbar split at \(splitX) does not align with file tree at \(layout.tree)")
        }
        try verifyToolbar()
        let normal = destination.frame
        try require(normal.width < 320, "A short destination should not fill the entire toolbar allowance")
        func checkDestination(_ scope: DesktopContextKey?, _ name: String) async throws {
            project.associate(scope)
            let expected = ProjectDestinationLayout(project).preferredWidth
            try await wait("adaptive destination " + name) { destination.frame.width == expected }
            try verifyToolbar()
            try require(abs(destination.frame.maxX - normal.maxX) < 1, "Destination trailing edge moved")
            try captureFixture(window, "project-destination-" + name, toolbar: true, topHeight: 92)
        }
        try await checkDestination(nil, "unlinked")
        try require(destination.frame.width < normal.width, "Unlinking context left extra padding")
        let longScope = DesktopContextKey(kubeconfig: storeScope.kubeconfig,
            context: "desktop-fixture-production-europe-west-operations", cluster: nil, user: nil,
            definitionSources: nil, preferenceTarget: nil)
        try await checkDestination(longScope, "long")
        try require(destination.frame.width == 320, "Long context should respect the glass width cap")
        try await checkDestination(storeScope, "normal")
        try require(destination.frame == normal, "Restoring context did not restore the capsule")
        try await switchProject(from: window, to: billingWindow, root: other.root, clickFolder: true)
        try await switchProject(from: billingWindow, to: window, root: project.root, clickFolder: false)
        try require(projects.windows.count == 2 && other.context == billingScope && project.context == storeScope &&
                    model.activeContext == previous && menuLayout() == before, "Project switching changed the global scope or menu")
        let treeWidth = project.treeWidth
        for width in [190.0, 224.0, 320.0, treeWidth] {
            project.treeWidth = width
            try await Task.sleep(for: .milliseconds(100))
            try verifyToolbar()
            try await waitForStableFrame(.projectFilterBar, in: window)
            let bar = try bounds(of: .projectFilterBar)
            try require(abs(bar.minX - 8) < 1 && abs(bar.maxX - width + 8) < 1 && bar.height == 28,
                        "File filter does not align with navigator at \(width): \(bar)")
        }
        try toolbarButton("project.sidebar", in: window).performClick(nil)
        try require(!project.showSidebar, "Glass navigation button did not collapse sidebar")
        try await Task.sleep(for: .milliseconds(100))
        try verifyToolbar()
        try toolbarButton("project.sidebar", in: window).performClick(nil)
        try require(project.showSidebar, "Glass navigation button did not restore sidebar")
        try await Task.sleep(for: .milliseconds(100))
        try verifyToolbar()
        let play = try toolbarButton("project.render", in: window)
        let stop = try toolbarButton("project.stop", in: window)
        try require(play.isEnabled && !play.isHidden && stop.isHidden && saveGroup.isHidden && issuesGroup.isHidden,
                    "Only the primary action should be visible on a clean, valid project")
        let renderFrame = play.convert(play.bounds, to: nil)
        play.performClick(nil)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        try require(project.rendering && play.isHidden && !stop.isHidden && stop.isEnabled &&
                    stop.convert(stop.bounds, to: nil) == renderFrame, "Stop must replace Play in the same location")
        stop.performClick(nil)
        try require(project.renderCancelled && !project.exportable && !play.isHidden && stop.isHidden,
                    "Stop did not restore Play and block export of the previous preview")
        play.performClick(nil)
        try require(project.rendering, "Play did not restart the active project's render")
        try await wait("project title bar render") { project.exportable && !stop.isEnabled && play.isEnabled }
        try await waitForStableFrame(.projectExport, in: window)
        try clickButton(.projectExport, in: window)
        try await wait("export from inspector") { project.showingExport && window.attachedSheet != nil }
        project.showingExport = false
        try await wait("dismiss export") { window.attachedSheet == nil }
        try await focus(window, before: "project after export")
        try await waitForStableFrame(.projectFormMode, in: window)
        try await waitForStableFrame(.projectYAMLMode, in: window)
        let editorMode = try bounds(of: .projectFormMode)
        let inspectorMode = try bounds(of: .projectYAMLMode)
        try require(abs(editorMode.midY - inspectorMode.midY) < 1 && editorMode.height == inspectorMode.height,
                    "Editor mode and inspector mode should align: \(editorMode), \(inspectorMode)")
        try captureFixture(window, "project-source", toolbar: true, topHeight: window.frame.height)
        if ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"] != nil {
            let savedAppearance = window.appearance
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(280))
                try captureFixture(window, dark ? "project-glass-dark" : "project-glass-light", toolbar: true, topHeight: 360)
                try captureFixture(window, dark ? "project-filter-dark" : "project-filter-light", region: .projectFilterBar)
            }
            window.appearance = savedAppearance
        }
        project.navigate(to: .outline)
        let replicaRange = (source as NSString).range(of: "replicas")
        project.reveal(path, position: .init(line: 6, column: 3), range: replicaRange)
        try await wait("outline navigation") { creationEditor(window.contentView)?.selectedRange() == replicaRange }
        project.navigate(to: .files)
        observations[.projectReplicas] = nil
        try clickButton(.projectFormMode, in: window)
        try await waitForStableFrame(.projectReplicas, in: window)
        try captureFixture(window, "project-form", toolbar: true, topHeight: window.frame.height)
        try await enter("7", in: .projectReplicas, sheet: window)
        window.makeFirstResponder(nil)
        let edited = source.replacingOccurrences(of: "replicas: 2", with: "replicas: 7")
        try await wait("form draft and stale preview") {
            project.files.active?.text == edited && project.stale && !project.exportable && window.isDocumentEdited
        }
        try await wait("form draft Save button") { !saveGroup.isHidden }
        try verifyToolbar()
        try require(project.output?.rawYAML == source && other.files.active?.text == source,
                    "Form edit escaped its document or rendered the draft before saving.")
        try require(project.files.active?.session.canReplay(source: edited, redo: false) == true,
                    "The form failed to register the replica change on the source undo stack.")
        try clickButton(.projectSourceMode, in: window)
        try await wait("return to project source") { creationEditor(window.contentView)?.string == edited }
        guard let editor = creationEditor(window.contentView), window.makeFirstResponder(editor) else {
            throw DesktopReadError("Missing editable project YAML.")
        }
        editor.insertText("v2.4.0", replacementRange: (edited as NSString).range(of: "v1.8.0"))
        let final = edited.replacingOccurrences(of: "v1.8.0", with: "v2.4.0")
        try await wait("source draft") { project.files.active?.text == final }
        try require(try String(contentsOf: storeFile, encoding: .utf8) == source, "Editing wrote to disk before Save.")
        try await focus(window, before: "project Command-S")
        guard let save = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1) else {
            throw DesktopReadError("Cannot construct project Save shortcut.")
        }
        NSApp.sendEvent(save)
        try await wait("Command-S clears project dirty state") { !window.isDocumentEdited }
        try await wait("saved project preview") { project.exportable && project.output?.rawYAML == final }
        try await wait("hide Save after Command-S") { saveGroup.isHidden }
        try require(try String(contentsOf: storeFile, encoding: .utf8) == final, "Command-S saved unexpected bytes.")
        try clickButton(.projectYAMLMode, in: window)
        func renderedYAML(in view: NSView?) -> Bool {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return false }
            if let text = view as? NSTextView, !text.isEditable, text.string.contains("replicas: 7") { return true }
            return view.subviews.contains { renderedYAML(in: $0) }
        }
        if window.frame.width >= 790 {
            try await wait("readonly rendered YAML") { renderedYAML(in: window.contentView) }
        }
        try captureFixture(window, "project-preview", toolbar: true, topHeight: window.frame.height)
        let partial = final.replacingOccurrences(of: "replicas: 7 # shared setting", with: "re")
        let token = (partial as NSString).range(of: "  re\n")
        try require(token.location != NSNotFound, "Completion fixture lacks a partial key")
        project.files.update(path, text: partial)
        try await wait("completion fixture") { editor.string == partial }
        editor.setSelectedRange(NSRange(location: token.location + 4, length: 0))
        project.files.active?.session.projectComplete()
        try await wait("native completion palette") {
            project.cursor.line == 6 && editor.enclosingScrollView?.subviews.contains { $0.accessibilityIdentifier() == "projectEditorPalette" } == true
        }
        try captureFixture(window, "project-completion", toolbar: true, topHeight: window.frame.height)
        try require(project.files.active?.session.projectCancel() == true, "Escape should close completion")
        let typo = final.replacingOccurrences(of: "image: store", with: "imagePullPolcy: Always\n          image: store")
        project.files.update(path, text: typo)
        try await wait("draft diagnostics") { project.issues.contains { $0.fix?.replacement == "imagePullPolicy" } }
        guard let issue = project.issues.first(where: { $0.fix != nil }) else { throw DesktopReadError("No fix.") }
        project.navigate(to: .issues)
        project.reveal(path, position: issue.position, range: issue.range)
        try await wait("issue range") { creationEditor(window.contentView)?.selectedRange() == issue.range && project.cursor == issue.position }
        try await wait("project toolbar issue indicator") { !issuesGroup.isHidden && !saveGroup.isHidden }
        try verifyToolbar()
        try captureFixture(window, "project-issues", toolbar: true, topHeight: window.frame.height)
        let fullSize = window.contentLayoutRect.size
        window.setContentSize(.init(width: 660, height: 550))
        try await wait("narrow toolbar with diagnostics and save") { project.usesCompactTree }
        try verifyToolbar()
        try captureFixture(window, "project-issues-compact", toolbar: true, topHeight: 165)
        let regularWidth = destination.frame.width
        project.associate(DesktopContextKey(kubeconfig: storeScope.kubeconfig, context: "dev", cluster: nil,
                                            user: nil, definitionSources: nil, preferenceTarget: nil))
        let short = ProjectDestinationLayout(project)
        let compactWidth = short.fittedWidth(in: 150)
        try require(compactWidth < 112 && short.showsContext(in: compactWidth), "Short context should remain visible")
        try await wait("short context in compact toolbar") { destination.frame.width == short.fittedWidth(in: regularWidth) }
        try verifyToolbar()
        try require(ProjectDestinationLayout(project).showsContext(in: destination.frame.width),
                    "Short context was reduced to an icon despite room for its full name")
        try captureFixture(window, "project-short-context", toolbar: true, topHeight: 92)
        project.associate(storeScope)
        try await wait("restore compact destination") { destination.frame.width == regularWidth }
        window.setContentSize(fullSize)
        try await wait("restore editor after compact diagnostics") { !project.usesCompactTree }
        guard let editing = (editor as? CodeTextView)?.project else { throw DesktopReadError("Missing code services") }
        editing.show(issue)
        try await wait("native quick fix") {
            editor.enclosingScrollView?.subviews.contains { $0.accessibilityIdentifier() == "projectEditorPalette" } == true
        }
        try captureFixture(window, "project-fix", toolbar: true, topHeight: window.frame.height)
        editing.fix()
        try await wait("fixed draft") { project.files.active?.text.contains("imagePullPolicy: Always") == true }
        editor.undoManager?.undo()
        try await wait("undo fix") { project.files.active?.text == typo }
        try require(project.output?.rawYAML == final && !project.exportable, "Draft issues affected saved render.")
        project.files.update(path, text: final)
        try require(project.issues.isEmpty, "Stale fix survived source change.")
        project.navigate(to: .files)
        project.files.update(path, text: "invalid: [\n")
        try require(project.files.save(path), "Could not save invalid fixture.")
        try await wait("invalid project YAML diagnosis") { project.error != nil && project.panel == .issues }
        try require(!project.exportable && project.output?.rawYAML == final && project.location?.path == path,
                    "Invalid input should preserve the previous result, identify the file and block export.")
        try captureFixture(window, "project-failure", toolbar: true, topHeight: window.frame.height)
        project.revealError()
        project.files.update(path, text: final)
        try await wait("Save reappears for corrected fixture") { !saveGroup.isHidden }
        try toolbarButton("project.save", in: window).performClick(nil)
        try await wait("project render recovery") { project.error == nil && project.exportable && issuesGroup.isHidden }
        project.panel = nil
        for width in [960, 750, 660] {
            window.setContentSize(.init(width: width, height: 550))
            try await Task.sleep(for: .milliseconds(175))
            try verifyToolbar()
            try captureFixture(window, "project-width-\(width)", toolbar: true, topHeight: 165)
        }
        window.setContentSize(.init(width: 690, height: 550))
        try await wait("compact toolbar geometry") { project.usesDrawer }
        try toolbarButton("project.inspectorToggle", in: window).performClick(nil)
        try await wait("compact project preview") {
            creationEditor(window.contentView) == nil && renderedYAML(in: window.contentView)
        }
        try verifyToolbar()
        try captureFixture(window, "project-narrow", toolbar: true, topHeight: window.frame.height)
        guard let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3) else {
            throw DesktopReadError("Cannot construct project Find shortcut.")
        }
        NSApp.sendEvent(find)
        try await wait("return to narrow source") { creationEditor(window.contentView)?.string == final }
        try await waitForStableFrame(.projectFindInFile, in: window)
        try await wait("focused find field after compact preview") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        try captureFixture(window, "project-find", toolbar: true, topHeight: 225)
        try require(project.files.active?.session.projectCancel() == true, "Failed to close file search")
        project.associate(nil)
        try require(projects.preferences.association(store) == nil && projects.preferences.association(billing) == billingScope &&
                    model.activeContext == previous, "Unlinking a project changed another association or the active context.")
        try require(projects.closeAll(), "Project windows still have unexpected drafts.")
        try await wait("closed project windows") { projects.windows.isEmpty }
        try await verifyRootExpansion(projects, scope: storeScope, other: billingScope)
        try require(model.activeContext == previous && menuLayout() == before, "Root change touched global scope or menu")
        print("PASS native project Beta, menu layout, isolated windows and contexts, form/source round trip, Command-S, render failure and recovery")
    }

    private static func verifyRootExpansion(_ projects: ProjectWindows, scope: DesktopContextKey,
                                            other: DesktopContextKey) async throws {
        let repo = projects.model.files.directory.appendingPathComponent("store-platform", isDirectory: true)
        let prod = repo.appendingPathComponent("apps/overlays/prod", isDirectory: true)
        let base = repo.appendingPathComponent("base", isDirectory: true)
        for folder in [prod, base] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let config = "kustomization.yaml"
        let yaml = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: settings}\n"
        try "resources: [service.yaml]".write(to: base.appendingPathComponent(config), atomically: true, encoding: .utf8)
        try yaml.write(to: base.appendingPathComponent("service.yaml"), atomically: true, encoding: .utf8)
        try "resources:\n- ../../../base\n- local.yaml\n".write(to: prod.appendingPathComponent(config), atomically: true, encoding: .utf8)
        try yaml.write(to: prod.appendingPathComponent("local.yaml"), atomically: true, encoding: .utf8)
        projects.open(prod)
        guard let controller = projects.windows.last, let window = controller.window else {
            throw DesktopReadError("Missing child project")
        }
        let workspace = controller.workspace, files = workspace.files
        workspace.associate(scope)
        try await wait("three-level automatic root suggestion") { workspace.entry == "." && workspace.suggestedRoot != nil }
        guard let plan = workspace.suggestedRoot else { throw DesktopReadError("Missing root suggestion") }
        try require(plan.proposed.path == ProjectDisk.canonical(repo).path, "Wrong common parent")
        files.pin(config)
        files.open("local.yaml")
        let draft = yaml + "# unsaved\n"
        files.update("local.yaml", text: draft)
        let session = files.active?.session
        projects.open(repo)
        guard let parent = projects.windows.last, parent !== controller else { throw DesktopReadError("Missing parent") }
        parent.workspace.associate(other)
        try await wait("indices before root collision") { !workspace.indexing && !parent.workspace.files.scanning }
        do {
            try await projects.expandRoot(plan, in: workspace)
            throw DesktopReadError("Adopted a root already open in another window")
        } catch is ProjectRenderFailure {}
        try require(workspace.context == scope && parent.workspace.context == other && files.active?.text == draft,
                    "Existing parent window was modified")
        parent.close()
        try await wait("release parent window") { projects.windows.count == 1 }
        try await focus(window, before: "root review")
        window.setContentSize(.init(width: 690, height: 550))
        func review() async throws -> NSWindow {
            try await waitForStableFrame(.projectRootReview, in: window)
            try clickButton(.projectRootReview, in: window)
            try await wait("root review sheet") { window.attachedSheet?.isKeyWindow == true }
            guard let sheet = window.attachedSheet else { throw DesktopReadError("Missing root sheet") }
            try await waitForStableFrame(.projectRootConfirm, in: sheet)
            try require(sheet.frame.width < window.frame.width && sheet.frame.height < window.frame.height,
                        "Clipped root review")
            return sheet
        }
        try await waitForStableFrame(.projectRootReview, in: window)
        try captureFixture(window, "root-banner", toolbar: true, topHeight: window.frame.height)
        let first = try await review()
        if ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"] != nil {
            try await Task.sleep(for: .milliseconds(350))
            try captureFixture(first, "root-confirm", toolbar: true, topHeight: first.frame.height)
        }
        try clickButton(.projectRootCancel, in: first)
        try await wait("cancel root review") { window.attachedSheet == nil }
        try require(workspace.root == plan.original && workspace.context == scope && files.active?.session === session &&
                    files.active?.text == draft && projects.preferences.association(repo) == other, "Cancel modified the project")
        let second = try await review()
        try clickButton(.projectRootConfirm, in: second)
        try await wait("adopt root and refresh paths") {
            workspace.root.path == plan.proposed.path && window.attachedSheet == nil && !files.scanning && !workspace.indexing
        }
        let path = "apps/overlays/prod/local.yaml"
        try require(workspace.entry == "apps/overlays/prod" && files.selected == path && files.dirtyPaths == [path] &&
                    files.active?.session === session && files.active?.text == draft && workspace.context == scope &&
                    !workspace.authorized && workspace.suggestedRoot == nil && workspace.issues.isEmpty &&
                    projects.preferences.association(repo) == scope && projects.preferences.entry(repo) == workspace.entry &&
                    projects.recent.first?.path == workspace.root.path && window.title.hasPrefix("store-platform"),
                    "Root transition lost editor, target or association")
        files.navigate(-1)
        try require(files.selected == "apps/overlays/prod/" + config, "Lost previous document")
        files.navigate(1)
        try require(files.selected == path && files.save(path), "Unable to save the rebased document")
        let saved = try ProjectDisk.read(ProjectDisk.canonical(prod), "local.yaml")
        try require(saved == draft && projects.closeAll(), "Rebased save missed the original file")
        print("PASS native root suggestion, cancel, collision, draft, history, context, target and save")
    }

    private static func verifyMenuHealth(_ model: WorkbenchModel) async throws {
        guard let delegate = NSApp.delegate as? LEOStudioDelegate,
              let context = model.contexts.first(where: { $0.name == "desktop-fixture" }) else {
            throw DesktopReadError("Missing fixture for the status menu.")
        }
        model.selectContext(context)
        model.selectNamespace("qa")
        // Exercise both menu appearances during the existing two language runs.
        model.setTheme(StudioLanguage.preference.resolved() == .english ? .light : .dark)
        let health = model.health
        try require(!health.settings.background && !health.settings.notify, "Background requests must be opt-in.")
        delegate.togglePanel()
        try await wait("health dashboard") {
            model.panelVisible && model.page == .health && health.pods.total == 4 && health.nodes.ready == 1
        }
        guard let panel = NSApp.windows.first(where: { $0 is WorkbenchPanel && $0.isVisible }) else {
            throw DesktopReadError("The status panel is missing.")
        }
        try await verifyHealthDashboard(model, in: panel)
        let nodeReads = try auditCount("list", resource: "nodes", in: model.files.directory)
        let podReads = try auditCount("list", resource: "pods", in: model.files.directory)
        let eventReads = try auditCount("list", resource: "events", in: model.files.directory)
        try clickButton(.podMetric, in: panel)
        try await wait("Pod chart with a recovered incident") {
            observations[.dashboardChart] != nil && observations[.trendIncident]?.message != nil
        }
        try checkControls([.dashboardChart, .trendIncident, .healthCoverage], in: panel)
        try require(health.recovered.contains { $0.id == observations[.trendIncident]?.message }, "Missing recovery behind the trend marker.")
        try clickButton(.trendIncident, in: panel)
        try await wait("open all incidents behind a merged marker") { observations[.trendGroupFirst]?.message != nil }
        let selected = observations[.trendGroupFirst]?.message
        try clickButton(.trendGroupFirst, in: panel)
        try await wait("open the exact recovery selected from the chart") { observations[.incidentDetail]?.message == selected }
        try require(try auditCount("list", resource: "pods", in: model.files.directory) == podReads
                    && auditCount("list", resource: "events", in: model.files.directory) == eventReads,
                    "Opening a trend or marker issued a Pod or event LIST.")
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
        try await wait("monitoring settings") {
            observations[.monitoringPages]?.message == "background" && !model.panelVisible
                && NSApp.keyWindow?.windowController is StudioSettingsWindowController
        }
        guard let settings = NSApp.keyWindow else { throw DesktopReadError("Missing settings window.") }
        try checkControls([.monitoringPages], in: settings)
        let picker = try bounds(of: .monitoringPages)
        for (offset, name) in ["history", "notifications", "rules"].enumerated() {
            let center = picker.minX + (Double(offset) + 1.5) * picker.width / 4
            try click(NSPoint(x: center, y: picker.midY), in: settings)
            try await wait("monitoring page " + name) { observations[.monitoringPages]?.message == name }
        }
        print("PASS menu dashboard, trend, alert namespace, shared nodes, commands, background monitoring and settings")
        settings.close()
        model.selectNamespace("qa")
        try await verifyHealthHandoff(model, delegate: delegate, panel: panel)
    }

    private static func verifyHealthHandoff(_ model: WorkbenchModel, delegate: LEOStudioDelegate, panel: NSWindow) async throws {
        let health = model.health
        let directory = model.files.directory
        for previous in [true, false] {
            let name = previous ? "api-03" : "api-02-worker"
            let uid = "desktop-qa-Pod-" + name
            let target = DesktopResourceReference(kind: .pods, name: name, namespace: "qa", uid: uid)
            let operation = previous ? "previous-log" : "pod-events"
            let auditKey = previous ? "qa/pod/" + name + "/app" : uid
            let reads = try auditCount(operation, resource: auditKey, in: directory)
            delegate.togglePanel()
            try await wait("fresh QA scope for triage") {
                panel.isKeyWindow && model.panelVisible && health.pods.total == 4 && health.scope?.namespace == "qa"
            }
            let now = Date.now
            var analysis = HealthAnalysis()
            analysis.summary = .init(updatedAt: now, ready: 3, total: 4, failures: 1)
            var alert = HealthAlert(id: uid, resource: target, reason: previous ? "CrashLoopBackOff" : "ImagePullBackOff",
                                    severity: .failure, since: now.addingTimeInterval(-200), members: [target])
            if previous { alert.logTargets[target] = .init(name: "app", hasPrevious: true) }
            analysis.findings[uid] = .init(alert: alert, rule: previous ? .crash : .image)
            health.accept(analysis, kind: .pods, at: now)
            try await wait("triage target") { observations[.dashboardRow(0)]?.message == name }
            let button: Element = previous ? .dashboardLogs : .dashboardEvents
            observations[button] = nil
            try clickButton(.dashboardRow(0), in: panel)
            try await wait("suggested check") {
                observations[button]?.message == (previous ? "previousLog" : "events")
            }
            try require(try auditCount(operation, resource: auditKey, in: directory) == reads,
                        "The menu started a diagnosis before an explicit click.")
            try clickButton(button, in: panel)
            try await wait("explicit diagnostic request for " + auditKey) {
                !model.panelVisible && (try? auditCount(operation, resource: auditKey, in: directory)) == reads + 1
            }
            try await wait("monitor suspended after handoff") { !health.pods.available }
        }
        print("PASS dashboard to previous logs for the chosen container and events for the exact Pod UID")
    }

    private static func verifyHealthDashboard(_ model: WorkbenchModel, in panel: NSWindow) async throws {
        let health = model.health
        try await wait("health metric cards") {
            observations[.nodeMetric]?.message == "ready" && observations[.podMetric]?.message == "ready"
        }
        try checkControls([.podMetric, .nodeMetric, .monitoringSettings], in: panel)
        let pods = try bounds(of: .podMetric)
        let nodes = try bounds(of: .nodeMetric)
        try require(abs(pods.minY - nodes.minY) < 2 && pods.maxX <= nodes.minX + 1 && abs(pods.width - nodes.width) < 2,
                    "Pod and node metrics must occupy equal columns. Pods \(pods), nodes \(nodes).")

        guard let scope = health.scope else { throw DesktopReadError("Missing dashboard scope.") }
        func snapshot(_ kind: DesktopResourceKind) throws -> [DesktopResourceRow] {
            let query = DesktopListRequest(connection: scope.connection, namespace: kind.inventoryNamespace(.named(scope.namespace)),
                                           kind: kind, selector: "", owner: nil)
            guard let rows = health.feed.latest(for: query, freshFor: .seconds(15))?.value else {
                throw DesktopReadError("Missing fixture snapshot for \(kind).")
            }
            return rows
        }
        let qa = try snapshot(.pods)
        let cluster = try snapshot(.nodes)
        let fixture = model.files.directory
        let podReads = try auditCount("list", resource: "pods", in: fixture)
        let nodeReads = try auditCount("list", resource: "nodes", in: fixture)

        // Age the observations, not the process. Use the real fixture identities so a
        // later healthy snapshot can confirm recovery without a network request.
        let now = Date.now
        var failures = HealthAnalysis()
        failures.summary = .init(updatedAt: now, total: qa.count, failures: qa.count)
        for (index, row) in qa.enumerated() {
            var alert = HealthAlert(id: row.id, resource: row.reference, reason: "CrashLoopBackOff", severity: .failure,
                                    since: now.addingTimeInterval(-Double(90 - index)), members: [row.reference])
            alert.logTargets[row.reference] = .init(name: "api", hasPrevious: true)
            failures.findings[alert.id] = .init(alert: alert, rule: .crash)
        }
        health.accept(failures, kind: .pods, at: now)
        let rows = (0..<4).map(Element.dashboardRow)
        try await wait("four ordered dashboard issues") {
            rows.compactMap { observations[$0]?.message } == health.alerts.map(\.displayName) && health.alerts.count == 4
        }
        try checkControls(rows, in: panel)
        try verifyIncidentPositions(health.alerts, at: now)
        let last = try bounds(of: .dashboardRow(3))
        try require(last.maxY <= panel.frame.height - 32, "Fourth dashboard issue overlaps the footer: \(last).")

        let first = qa[0].name
        func openRow(_ index: Int, named name: String) async throws {
            // The panel reflows after mute, recovery and regrouping. A new label can
            // already be mounted while its row still reports the previous position.
            let row = Element.dashboardRow(index)
            try await waitForStableFrame(row, in: panel)
            try require(observations[row]?.message == name, "Dashboard row changed before opening \(name).")
            let controls: [Element] = [.dashboardActions, .dashboardEvents, .dashboardLogs, .dashboardMute, .dashboardDetails]
            for element in controls { observations[element] = nil }
            try clickButton(.dashboardRow(index), in: panel)
            var previous: CGRect?
            try await wait("inline controls for \(name) at row \(index)") {
                guard let actions = observations[.dashboardActions], actions.message == first,
                      controls.allSatisfy({ observations[$0] != nil }) else { return false }
                defer { previous = actions.frame }
                return actions.frame.maxY <= panel.frame.height - 32 && actions.frame == previous
            }
            try checkControls(controls, in: panel)
        }
        try await openRow(0, named: first)
        try require(observations[.dashboardLogs]?.message == "previousLog" && observations[.dashboardEvents]?.message == "events"
                    && (try bounds(of: .dashboardLogs)).minX < (try bounds(of: .dashboardEvents)).minX,
                    "A confirmed restart must prioritize previous logs before resource events.")
        try clickButton(.dashboardMute, in: panel)
        try await wait("muted issue moves below live alerts") {
            health.muted.first?.resource.name == first && health.alerts.count == 3 && observations[.dashboardRow(3)]?.message == first
        }
        try await openRow(3, named: first)
        try clickButton(.dashboardMute, in: panel)
        try await wait("inline unmute") { health.muted.isEmpty && health.alerts.count == 4 }

        func restore(_ kind: DesktopResourceKind, _ rows: [DesktopResourceRow]) {
            let date = Date.now
            health.accept(HealthAnalysis(rows: rows, kind: kind, date: date), kind: kind, at: date)
        }
        restore(.pods, qa)
        try await wait("dashboard recovery") {
            health.issues.isEmpty && health.recovered.count == 4 && observations[.dashboardRecovery] != nil
        }
        try checkControls([.dashboardRecovery], in: panel)
        health.feed.receive?(scope.connection, .all, .nodes,
                             .failure(DesktopWatchFailure.accessDenied(.forbidden, "fixture-only")), .now)
        try await wait("node access failure with live Pod data") {
            health.nodes.error != nil && observations[.nodeMetric]?.message == health.nodes.error
                && observations[.podMetric]?.message == "ready"
        }
        try require(health.nodes.lastSuccessAt == nil, "Revoked access retained a node timestamp.")
        let lastPodSample = health.pods.updatedAt
        let offline = DesktopWatchFailure.disconnected("offline")
        health.feed.receive?(scope.connection, .all, .nodes, .failure(offline), .now)
        health.feed.receive?(scope.connection, .named(scope.namespace), .pods, .failure(offline), .now)
        try await wait("unavailable dashboard") { observations[.dashboardUnavailable] != nil }
        try checkControls([.dashboardUnavailable], in: panel)
        try require(health.recovered.isEmpty, "Unavailable data exposed a recovery list.")
        try require(health.pods.lastSuccessAt == lastPodSample && lastPodSample != nil && !health.pods.available,
                    "Offline Pods must retain only their last confirmed timestamp.")
        observations[.podMetric] = nil
        restore(.pods, qa)
        restore(.nodes, cluster)
        try await wait("dashboard reconnected") {
            observations[.podMetric]?.message == "ready" && observations[.nodeMetric]?.message == "ready"
        }

        // A rolling update can replace a Pod with an identically named instance.
        // Never silently move the expanded actions to the replacement or a sibling.
        var group = HealthAnalysis()
        let members = qa.prefix(2).map(\.reference)
        let alert = HealthAlert(id: "controller", resource: members[0], reason: "CrashLoopBackOff", severity: .failure,
                                since: now.addingTimeInterval(-90), members: members, controllerName: "api-rs")
        group.summary = .init(updatedAt: .now, total: 2, failures: 2)
        group.findings[alert.id] = .init(alert: alert, rule: .crash)
        health.accept(group, kind: .pods, at: .now)
        try await wait("controller name") { observations[.dashboardRow(0)]?.message == "api-rs" }
        try await openRow(0, named: "api-rs")
        try require(observations[.dashboardLogs]?.message == "currentLog" && observations[.dashboardEvents]?.message == "events",
                    "Do not offer previous logs without restart evidence.")
        let replacement = DesktopResourceReference(kind: .pods, name: first, namespace: scope.namespace, uid: "new-uid")
        let changed = HealthAlert(id: alert.id, resource: members[1], reason: alert.reason, severity: .failure,
                                  since: .now, members: [members[1], replacement], controllerName: "api-rs")
        group.findings[alert.id] = .init(alert: changed, rule: .crash)
        group.summary.updatedAt = .now
        health.accept(group, kind: .pods, at: .now)
        try await wait("expanded actions require an explicit new selection") {
            guard let actions = observations[.dashboardActions] else { return false }
            return actions.message == nil
        }
        restore(.pods, qa)
        try await wait("replaced group removed") {
            observations[.dashboardRow(0)]?.message == health.recovered.first?.displayName && health.issues.isEmpty
        }
        try await verifyRelatedIssues(health, panel: panel, qa: qa, cluster: cluster)
        try require(try auditCount("list", resource: "pods", in: fixture) == podReads
                    && auditCount("list", resource: "nodes", in: fixture) == nodeReads,
                    "Local dashboard interactions triggered a redundant LIST.")
        print("PASS two health columns, four visible issues, first and last row actions, mute, recovery, partial access and Pod replacement without new LISTs")
    }

    private static func verifyRelatedIssues(_ health: HealthMonitor, panel: NSWindow, qa: [DesktopResourceRow],
                                            cluster: [DesktopResourceRow]) async throws {
        let now = Date.now
        let node = cluster[0].reference
        let replicas = qa.prefix(2).map(\.reference)
        let group = HealthAlert(id: "api-controller", resource: replicas[0], reason: "CrashLoopBackOff", severity: .failure,
                                since: now.addingTimeInterval(-680), members: replicas, controllerName: "api-rs")
        let outage = HealthAlert(id: "node-offline", resource: node, reason: "NotReady", severity: .failure,
                                 since: now.addingTimeInterval(-720), members: [node])
        var pods = HealthAnalysis()
        pods.summary = .init(updatedAt: now, ready: 2, total: 4, failures: 2)
        pods.podsByNode[node.name] = qa.map(\.reference)
        pods.findings[group.id] = .init(alert: group, rule: .crash)
        var nodes = HealthAnalysis()
        nodes.summary = .init(updatedAt: now, total: 1, failures: 1)
        nodes.findings[outage.id] = .init(alert: outage, rule: .node)
        health.accept(pods, kind: .pods, at: now)
        health.accept(nodes, kind: .nodes, at: now)
        try await wait("node correlation link") { observations[.healthRelations] != nil }
        try clickButton(.healthRelations, in: panel)
        let target = Element.relatedIssue(replicas[1].name)
        try await wait("correlated replicas") { observations[target]?.message == group.id }
        try require(observations[.relatedIssue(qa[2].name)] == nil, "Healthy Pod surfaced as a correlated failure.")
        try clickButton(target, in: panel)
        try await wait("inspect the second replica") {
            observations[.healthTarget]?.message == replicas[1].uid && observations[.healthTimeline]?.message == "detected,triggered"
        }
        health.mute(group, until: now.addingTimeInterval(1800))
        health.unmute(group)
        try await wait("live silence history") { observations[.healthTimeline]?.message == "detected,triggered,muted,unmuted" }
        let date = Date.now
        health.accept(HealthAnalysis(rows: qa, kind: .pods, date: date), kind: .pods, at: date)
        health.accept(HealthAnalysis(rows: cluster, kind: .nodes, date: date), kind: .nodes, at: date)
        try await wait("follow the selected episode through recovery") {
            observations[.healthTimeline]?.message == "detected,triggered,muted,unmuted,recovered"
                && observations[.healthTarget]?.message == replicas[1].uid
        }
        try checkControls([.healthTimeline], in: panel)
        try clickButton(.healthBack, in: panel)
        try await wait("back to relations") { observations[.healthBack]?.message == studioText("节点关联分析") }
        observations[.podMetric] = nil
        try clickButton(.healthBack, in: panel)
        try await wait("dashboard after recovery") { observations[.podMetric]?.message == "ready" }
        print("PASS scope-safe correlated replicas, live mute timeline and recovery handoff")
    }

    private static func verifyIncidentPositions(_ alerts: [HealthAlert], at now: Date) throws {
        let start = now.addingTimeInterval(-3600)
        var early = alerts[0], middle = alerts[1], late = alerts[2], outside = alerts[3]
        early.since = start
        middle.since = start.addingTimeInterval(1800)
        late.since = now
        outside.since = start.addingTimeInterval(-1)
        var recovered = alerts[3]
        recovered.since = middle.since
        recovered.recoveredAt = now
        let events = TrendIncidentMarkers([late, recovered, outside, middle, early], start: start, end: now, width: 408)
        try require(events.total == 4 && events.markers.map(\.x) == [4, 204, 404]
                    && events.nearest(to: 207)?.alert.id == middle.id && events.nearest(to: 204)?.count == 2
                    && events.nearest(to: 260) == nil, "Unexpected trend bounds, severity order or grouping.")
        middle.since = now
        try require(events.matching(middle) == nil, "Do not reuse selection for another occurrence.")
        print("PASS trend boundaries, simultaneous incidents, nearest marker and recurrence isolation")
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

    private struct CrashDiagnosisFixture: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            """
            {"summary":"Exit code 137","evidenceIDs":["S1","R1"],
             "observations":[{"text":"Exit code 1","evidenceIDs":["S1"]}],
             "hypotheses":[{"text":"Configuration changed","evidenceIDs":["R1"]}],"nextSteps":[]}
            """
        }
    }

    private static func verifyCrashCheck(_ session: CrashLoopCase, workspace: DesktopWorkspace) async throws {
        let assistant = workspace.aiAssistant
        defer {
            assistant.close()
            workspace.hideAssistant()
        }
        try await wait("collapsed timeline") { observations[.crashTimeline]?.message == "collapsed" }
        actions[.crashTimeline]?()
        try await wait("expanded timeline") { observations[.crashTimeline]?.message == "expanded" }
        actions[.crashTimeline]?()
        let api = try AIModelConfiguration(address: "https://example.invalid/v1/chat/completions",
                                           model: "fixture", credentialID: UUID())
        assistant.open(session.scope, log: session.log, comparison: session.comparison)
        workspace.showAssistant()
        assistant.page = .conversation
        try await wait("crash assistant ready") { assistant.snapshot != nil && assistant.phase == .idle }
        assistant.send(configuration: .api(api), client: CrashDiagnosisFixture())
        try await wait("conflicting summary, supported observation and unsupported inference") {
            observations[.aiCheck("summary-0")]?.message == "conflict" &&
                observations[.aiCheck("observation-0")]?.message == "supported" &&
                observations[.aiCheck("hypothesis-0")]?.message == "insufficient"
        }
        guard let turn = assistant.turns.last else { throw DesktopReadError("Missing AI response") }
        let status = Element.aiCitation(turn.id, "S1")
        try await wait("status citation") { actions[status] != nil }
        actions[status]?()
        try await wait("status snapshot in popover") { observations[.aiCitationDetail]?.message == "S1" }
        actions[.aiCitationDetail]?()
        assistant.excluded.insert(.status)
        try await wait("stale after deselecting status") { observations[.aiCheck("summary-0")]?.message == "stale" }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_EXPIRY"] == "1" {
            assistant.excluded.remove(.status)
            try await wait("still-current status citation") { observations[.aiCheck("summary-0")]?.message == "conflict" }
            let remaining = max(0, turn.input.capturedAt.addingTimeInterval(30).timeIntervalSinceNow)
            try await Task.sleep(for: .seconds(remaining))
            try await wait("automatic expiry of all findings") {
                ["summary-0", "observation-0", "hypothesis-0"].allSatisfy {
                    observations[.aiCheck($0)]?.message == "stale"
                }
            }
            print("PASS live snapshot expiry at 30 seconds without user input")
        }
        try require(session.timeline.entries.filter { $0.kind == .crossCheck }.count == 1 &&
                    session.confirmedHypothesis == nil && session.operation == nil &&
                    workspace.dialogs.resourceMutation == nil, "AI changed the case or duplicated the check")
        print("PASS incident timeline, AI conflict, citation popover and stale evidence")
    }

    private static func verifyGuidedGoal(window: NSWindow, workspace: DesktopWorkspace, row: DesktopResourceRow,
                                         connection: DesktopConnection, model: WorkbenchModel,
                                         kind: AIGoalRepairKind, expected: String) async throws {
        let assistant = workspace.aiAssistant
        defer {
            workspace.dialogs.goalRepair = nil
            assistant.close()
        }
        guard let scope = workspace.aiScope(for: row.reference, connection: connection),
              assistant.open(scope).opened, let provider = assistant.provider(for: assistant.current) else {
            throw DesktopReadError("Unavailable guided goal fixture")
        }
        await assistant.current.task?.value
        assistant.question = "Why does this Pod keep crashing?"
        guard let snapshot = assistant.snapshot else {
            throw DesktopReadError("Missing guided goal exit")
        }
        let log = AIGoalLogTarget(snapshot, question: assistant.question)
        assistant.startInvestigation(provider, events: true, automatic: false, goalMode: true, goalLogGrant: log,
                                     localOnly: true, guidedRepair: true)
        try await wait("guided goal analysis") { assistant.current.investigation?.active == false }
        guard let run = assistant.current.investigation, run.repairSignal?.kind == kind, run.calls == 0 else {
            let run = assistant.current.investigation
            let detail = [run?.stage, run?.repairGuidance, run?.steps.last?.detail, assistant.issue]
                .compactMap { $0 }.joined(separator: " · ")
            throw DesktopReadError("Missing repair suggestion after local evidence checks for \(kind) · \(detail)")
        }
        if let restriction = workspace.goalRepairRestriction(run, workbench: model) {
            throw DesktopReadError("Unexpected goal restriction \(restriction)")
        }
        let before = try auditCount("goal-dry-run", in: model.files.directory)
        workspace.previewGoalRepair(run, workbench: model)
        guard let panel = workspace.dialogs.goalRepair else { throw DesktopReadError("No native repair preview") }
        try await wait("native single-use repair preflight") {
            window.attachedSheet != nil && (panel.plan != nil || panel.issue != nil)
        }
        guard let plan = panel.plan, plan.review.serverPreflightPassed, panel.signal.kind == kind,
              plan.change.contains(expected) else {
            throw DesktopReadError(panel.issue ?? "Wrong guided plan")
        }
        try require(try auditCount("goal-dry-run", in: model.files.directory) == before + 1, "Expected one dry-run")
        await panel.submit(in: workspace, workbench: model, acknowledged: false, name: plan.request.target.resource.name)
        await panel.submit(in: workspace, workbench: model, acknowledged: true, name: "wrong-name")
        try require(assistant.current.investigation?.repairReceipt == nil, "Incomplete approval submitted a change")
        let replaced = kind == .image || kind == .probe
        if replaced {
            // Same container, timestamp and message, but a different event instance.
            let flag = model.files.directory.appendingPathComponent("goal-event-replaced")
            try Data().write(to: flag)
            defer { try? FileManager.default.removeItem(at: flag) }
            await panel.submit(in: workspace, workbench: model, acknowledged: true, name: plan.request.target.resource.name)
        } else {
            panel.reject(in: workspace)
        }
        workspace.dialogs.goalRepair = nil
        try await wait("dismiss guided repair") { window.attachedSheet == nil }
        let result = assistant.current.investigation
        try require(result?.repairReceipt?.status == (replaced ? .conflict : .rejected) && result?.repairReceipt?.attempted == false &&
                    result?.repairSignal == nil && result?.recovery?.target == plan.request.target.resource,
                    "Rejected or stale evidence must leave only the external verification path")
        try require(try auditCount("goal-write-blocked", in: model.files.directory) == 0, "Unexpected write attempt")
        print("PASS native guided \(kind) goal, fixed preview, risk checks and \(replaced ? "stale event" : "rejection")")
    }

    private static func verifyCrashLoop(window: NSWindow, workspace: DesktopWorkspace, connection: DesktopConnection,
                                        model: WorkbenchModel) async throws {
        let flag = model.files.directory.appendingPathComponent("crash-loop")
        try Data().write(to: flag)
        defer {
            try? FileManager.default.removeItem(at: flag)
            workspace.endCrashLoop()
            workspace.dismissFoundResource()
        }
        guard let target = workspace.rows.first(where: { $0.name == "api-01" })?.reference else {
            throw DesktopReadError("Missing crash fixture")
        }
        let row = try await DesktopResourceReader.row(target, in: connection)
        try require(CrashExit(row) != nil && workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspace.namespace),
                    "Cannot inspect the crash fixture")
        try await wait("CrashLoopBackOff entry") { observations[.crashEntry] != nil }
        for (scenario, kind, expected) in [
            ("goal-oom", AIGoalRepairKind.memory, "512Mi"), ("goal-image", .image, "sha256:"),
            ("goal-probe", .probe, "timeoutSeconds"), ("crash", .reference, "REDIS_URL")
        ] {
            try Data(scenario.utf8).write(to: flag, options: .atomic)
            try await verifyGuidedGoal(window: window, workspace: workspace, row: row, connection: connection, model: model,
                                       kind: kind, expected: expected)
        }
        try invokeInspectorAction(.crashEntry, in: window)
        try await wait("CrashLoopBackOff panel") {
            observations[.crashPane] != nil && observations[.crashRead] != nil && workspace.crashLoop?.busy == false
        }
        try checkControls([.crashPane], in: window)
        try require(workspace.crashLoop?.supportedReferences.isEmpty == true,
                    "A template difference alone unlocked a repair.")
        try await wait("local evidence and missing checks without a log") {
            observations[.crashFacts]?.message?.contains("R4") == true &&
                observations[.crashMissing]?.message?.isEmpty == false
        }
        try require(workspace.crashLoop?.confirmedHypothesis == nil && workspace.crashLoop?.evidence.hypotheses.isEmpty == true,
                    "One template difference was presented as a cause.")
        try invokeInspectorAction(.crashRead, in: window)
        try await wait("redacted previous logs") { workspace.crashLoop?.log?.exit?.restarts == 4 }
        guard let session = workspace.crashLoop else { throw DesktopReadError("Missing crash investigation") }
        guard let candidate = session.evidence.hypotheses.first, candidate.title.contains("REDIS_URL"),
              candidate.support.contains("L1"), candidate.support.contains("R4") else {
            throw DesktopReadError("No linked missing-variable hypothesis")
        }
        let confirm = Element.crashCause(candidate.id)
        try await wait("local cause awaiting confirmation") {
            observations[confirm]?.message == "pending" && observations[.crashFacts]?.message?.contains("L1") == true
        }
        try require(session.confirmedHypothesis == nil, "Evidence automatically confirmed a cause")
        actions[confirm]?()
        try await wait("operator-confirmed cause") {
            observations[confirm]?.message == "confirmed" && session.confirmedHypothesis == candidate
        }
        try require(!session.report.contains("REDIS_URL") && !session.report.contains("private-fixture") &&
                    session.operation == nil && workspace.dialogs.resourceMutation == nil &&
                    workspace.dialogs.maintenanceRequest == nil, "Cause confirmation exposed evidence or initiated a change")
        workspace.showingCrashLoop = false
        try await wait("resume investigation") { !workspace.showingCrashLoop }
        workspace.startCrashLoop(row, in: connection)
        try require(workspace.crashLoop === session && workspace.showingCrashLoop && session.log != nil &&
                    session.confirmedHypothesis == candidate &&
                    workspace.aiAssistant.scope == nil, "Investigation lost state or auto-opened AI")
        actions[confirm]?()
        try await wait("withdrawn cause confirmation") {
            observations[confirm]?.message == "pending" && session.confirmedHypothesis == nil
        }
        guard let reference = session.supportedReferences.first, reference.variable == "REDIS_URL",
              session.log?.evidence.text.contains("private-fixture") == false else {
            throw DesktopReadError(session.contextNotice ?? "Missing historical reference")
        }
        try await verifyCrashCheck(session, workspace: workspace)
        session.step = .plan
        session.present(workspace, workbench: model, rollback: true)
        try await wait("rollback review with template field changes") { observations[.crashRollback] != nil }
        try require(workspace.dialogs.maintenanceRequest?.fromCrashLoop == true, "Unlinked rollback")
        workspace.dialogs.maintenanceRequest = nil
        try await wait("dismiss rollback") { window.attachedSheet == nil }
        session.present(workspace, workbench: model, reference: reference)
        try await wait("restored reference in native YAML editor") {
            observations[.yamlText]?.message?.contains("REDIS_URL") == true
        }
        guard let request = workspace.dialogs.resourceMutation else { throw DesktopReadError("Missing YAML sheet") }
        try require(workspace.canSubmitCrashLoop(request.id) && request.fromCrashLoop, "Unlinked YAML request")
        try await session.revalidate(request.id)
        workspace.dialogs.resourceMutation = nil
        try await wait("dismiss YAML fixture") { window.attachedSheet == nil }
        session.verify()
        try await wait("failed Pod observed") { session.observation.last?.healthy == false }
        session.cancel()
        try require(!session.busy && session.recoveredAt == nil, "Closing did not cancel monitoring")
        print("PASS native CrashLoopBackOff inspector, previous logs, resume, rollback review, YAML restoration and verification cancellation")

        // An external repair may reveal another failure. Preserve the summary, never the log or write request.
        let scope = model.contextScope(for: connection.context)
        try require(model.saveContextSettings(displayName: nil, readOnly: true, for: scope), "Cannot set fixture read-only")
        workspace.synchronize(with: model)
        defer {
            _ = model.saveContextSettings(displayName: nil, readOnly: false, for: scope)
            workspace.synchronize(with: model)
        }
        try require(workspace.readOnly && !workspace.canSubmitCrashLoop(request.id), "Pending repair survived read-only mode.")
        let reads = try auditCount("previous-log", in: model.files.directory)
        var current = session
        for (mode, kind) in [("memory", PodFailureKind.memory), ("image", PodFailureKind.image)] {
            try Data(mode.utf8).write(to: flag, options: .atomic)
            current.verify()
            try await wait("pause verification on \(kind.rawValue)") {
                !current.busy && current.step == .submitted && current.failures.first?.kind == kind
            }
            guard let failure = current.failures.first else { throw DesktopReadError("No failing replica") }
            observations[.crashPane] = nil
            observations[.crashRead] = nil
            current.investigate(failure, in: workspace)
            try await wait("read-only \(kind.rawValue) investigation") {
                observations[.crashPane] != nil && workspace.crashLoop?.exit.kind == kind && workspace.crashLoop?.busy == false
            }
            try checkControls([.crashPane], in: window)
            guard let next = workspace.crashLoop else { throw DesktopReadError("Investigation was lost") }
            try require(next.previousRounds.count == current.previousRounds.count + 1 &&
                        next.report.contains("CrashLoopBackOff") && !next.report.contains("private-fixture") &&
                        !next.matches(request.id) && next.log == nil && next.supportedReferences.isEmpty &&
                        next.comparison?.onCurrent == true, "Investigation history or isolation failed.")
            if kind == .memory {
                try require(next.exit.code == 137 && next.findings?.resources.contains("256Mi") == true,
                            "Missing OOM exit details or memory limit")
            } else {
                try require(next.exit.previous == nil && observations[.crashRead] == nil &&
                            next.findings?.event?.contains("unauthorized") == true &&
                            next.findings?.hint == PodFindings.pullHint("unauthorized"),
                            "Image pull investigation offered previous logs or lost the registry event")
                next.collectLog(strict: false)
                try require(!next.busy, "Image pull investigation initiated a log read")
            }
            next.step = .plan
            next.present(workspace, workbench: model)
            try await wait("block read-only change") { !next.busy }
            try require(workspace.dialogs.resourceMutation == nil && workspace.dialogs.maintenanceRequest == nil &&
                        next.operation == nil && workspace.aiAssistant.scope == nil, "Read-only diagnosis opened a write or AI request")
            current = next
        }
        try require(try auditCount("previous-log", in: model.files.directory) == reads, "Unexpected previous-log collection")
        current.verify()
        try await wait("image pull verification") { current.step == .verifying && current.observation.last?.healthy == false }
        workspace.endCrashLoop()
        try require(!current.busy && current.recoveredAt == nil, "Closing did not cancel monitoring")
        print("PASS native OOM and image pull handoff, redacted history, read-only investigation and verification")
    }

    static var agentFixture: AIAgentCLIClient?
    static var followDraft: AICodexEnvironment?
    static var apiFixture: (any AIModelClient)?

    static func agentStatusProbe(_ state: AIConnectionTest.State) -> some View {
        let message: String = switch state {
        case .idle: "idle"
        case .running(let stage): "running-\(stage)"
        case .failed(let stage, _): "failed-\(stage)"
        case .cancelled: "cancelled"
        case .verified: "verified"
        case .enabled: "enabled"
        }
        return probe(.agentResult, message: message)
    }

    private static func verifyAgentSettings(in directory: URL, tool: AIAgentCLI) async throws {
        let home = directory.appendingPathComponent("cli-home-" + tool.rawValue)
        let auth = home.appendingPathComponent(tool == .codex ? ".codex/auth.json" : ".claude/.credentials.json")
        try FileManager.default.createDirectory(at: auth.deletingLastPathComponent(), withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(tool.rawValue).path
        guard let installation = AIAgentCLIInstallation(tool: tool, path: path) else { throw DesktopReadError("Missing CLI fixture") }
        let config = try AIAgentCLIConfiguration(installation: installation)
        agentFixture = AIAgentCLIClient(configuration: config, home: home, isTrusted: { $0 == config })
        let model = WorkbenchModel(files: EnvironmentFiles(directory: directory.appendingPathComponent("cli-preferences-" + tool.rawValue)))
        let beta = DesktopBetaPreferences()
        let host = NSHostingView(rootView: StudioAISettingsView(workbench: model, betaPreferences: beta).studioLocalized())
        host.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 465, height: 375),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        defer {
            panel.close()
            agentFixture = nil
            followDraft = nil
            for key in [Element.aiOnlyTest, .aiApplyDefault, .aiEffectiveProvider, .agentStart, .agentResult, .agentCancel, .agentHelp, .agentReport, .agentLocalCheck, .agentFullCheck, .codexService, .codexCustomFields, .httpWarning] {
                observations[key] = nil
                actions[key] = nil
            }
        }
        try await focus(panel, before: "CLI settings")
        func begin(_ mode: String) async throws {
            try await wait("selected native CLI") { observations[.agentStart]?.message == path }
            guard let start = actions[.agentStart] else { throw DesktopReadError("Missing CLI test action") }
            try Data(mode.utf8).write(to: auth)
            // A valid retest can finish with the same status as the previous activation.
            observations[.agentResult] = nil
            start()
        }
        try await begin("slow")
        try await wait("waiting on the model") {
            observations[.agentResult]?.message == "running-response" && actions[.agentCancel] != nil
        }
        try checkControls([.agentCancel, .agentResult], in: panel)
        actions[.agentCancel]?()
        try await wait("cancel test") { observations[.agentResult]?.message == "cancelled" }
        try await begin("invalid")
        try await wait("invalid citation") { observations[.agentResult]?.message == "failed-diagnosis" }
        try checkControls([.agentStart, .agentResult], in: panel)
        try require(model.preferences.aiProvider == nil, "A failed test changed the provider")
        try Data("valid".utf8).write(to: auth)
        try await wait("CLI test only available") { actions[.aiOnlyTest] != nil }
        try checkControls([.aiOnlyTest, .agentStart], in: panel)
        actions[.aiOnlyTest]?()
        try await wait("CLI test without enabling") {
            observations[.agentResult]?.message == "verified" && actions[.aiApplyDefault] != nil
        }
        try require(model.preferences.aiProvider == nil, "Test only must keep the effective service unchanged")
        try checkControls([.aiApplyDefault, .aiOnlyTest, .agentResult], in: panel)
        actions[.aiApplyDefault]?()
        try await wait("apply verified CLI") { model.preferences.aiProvider == .agentCLI(config) && observations[.agentResult]?.message == "enabled" }
        print("PASS native CLI test-only followed by explicit activation")
        try await begin("valid")
        try await wait("test and enable") { observations[.agentResult]?.message == "enabled" }
        try require(model.preferences.aiProvider == .agentCLI(config), "A successful test did not select the fixture")
        try await begin("expired")
        try await wait("login feedback") { observations[.agentResult]?.message == "failed-login" }
        try checkControls([.agentStart, .agentResult], in: panel)
        try require(model.preferences.aiProvider == .agentCLI(config), "A failed retest replaced the last saved provider")
        if tool == .codex {
            try await wait("Codex troubleshooting action") { actions[.agentHelp] != nil }
            actions[.agentHelp]?()
            try await wait("Codex report sheet") { observations[.agentReport]?.message?.contains("CDX-301") == true }
            let report = observations[.agentReport]?.message ?? ""
            try require(!report.contains(home.path) && !report.contains(path) && !report.contains("expired"),
                        "Report leaked a path or raw credential")
            actions[.agentReport]?()
            try await wait("dismiss troubleshooting") { panel.attachedSheet == nil }
            try await focus(panel, before: "return from troubleshooting")
            for key in [Element.agentReport, .agentLocalCheck, .agentFullCheck, .codexService] {
                observations[key] = nil
                actions[key] = nil
            }
            try require(model.preferences.aiProvider == .agentCLI(config), "Viewing a failure modified the active CLI")
            try await begin("rejected")
            try await wait("model authentication feedback") { observations[.agentResult]?.message == "failed-response" }
            try checkControls([.agentStart, .agentHelp, .agentResult], in: panel)
            actions[.agentHelp]?()
            try await wait("model rejection in troubleshooting") {
                observations[.agentReport]?.message?.contains("Full: failed response CDX-302") == true && actions[.agentLocalCheck] != nil
            }
            try Data("valid".utf8).write(to: auth)
            actions[.agentLocalCheck]?()
            try await wait("local check preserves model rejection") {
                let text = observations[.agentReport]?.message ?? ""
                return text.contains("Local: passed") && text.contains("Full: failed response CDX-302") &&
                    !text.contains("private-marker") && observations[.agentResult]?.message == "failed-response"
            }
            guard let sheet = panel.attachedSheet else { throw DesktopReadError("Missing Codex sheet") }
            try checkControls([.agentFullCheck, .agentLocalCheck], in: sheet)
            let localButton = try bounds(of: .agentLocalCheck)
            let retryButton = try bounds(of: .agentFullCheck)
            try require(localButton.maxY + 28 < retryButton.minY, "Check buttons overlap the pinned actions")
            actions[.agentFullCheck]?()
            try await wait("retry full check in sheet") { observations[.agentReport]?.message?.contains("Full: enabled") == true }
            try await wait("official Codex selected") {
                observations[.codexService]?.message == "official" && actions[.codexService] != nil
                    && observations[.agentReport]?.message?.contains("Full: enabled") == true
            }
            try checkControls([.codexService], in: sheet)
            for index in 1...3 {
                observations[.codexCustomFields] = nil
                observations[.agentReport] = nil
                actions[.codexService]?()
                do {
                    try await wait("custom provider draft without an inherited credential") {
                        let report = observations[.agentReport]?.message ?? ""
                        return observations[.codexCustomFields]?.message == "empty" && observations[.codexService]?.message == "custom" &&
                            ["Service: custom", "Store: service key", "Full: not run", "Local: not run",
                             "Network: not run"].allSatisfy { report.contains($0) }
                    }
                } catch {
                    let report = observations[.agentReport]?.message ?? ""
                    let empty = observations[.codexCustomFields]?.message == "empty"
                    let custom = observations[.codexService]?.message == "custom"
                    let reset = report.contains("Full: not run")
                    let updated = report.contains("Service: custom")
                    throw DesktopReadError("Service switch \(index) failed. Custom menu \(custom), address mounted \(observations[.codexCustomFields] != nil), empty key \(empty), report updated \(updated), previous test reset \(reset)")
                }
                try checkControls([.codexService, .codexCustomFields], in: sheet)
                if index < 3 {
                    actions[.codexService]?()
                    try await wait("return to official before repeating service switch") {
                        observations[.codexService]?.message == "official" &&
                            observations[.agentReport]?.message?.contains("Service: OpenAI") == true
                    }
                }
            }
            let folder = auth.deletingLastPathComponent()
            try Data("""
            model = "ui-model"
            model_provider = "test"
            [model_providers.test]
            base_url = "http://127.0.0.1:19898/v1"
            experimental_bearer_token = "ui-secret-marker"
            """.utf8).write(to: folder.appendingPathComponent("config.toml"))
            guard let canonical = AILocalCLIConfiguration.physicalPath(folder.path) else { throw CocoaError(.fileNoSuchFile) }
            var followed = try AICodexEnvironment(home: canonical).following(home)
            followed.route = .custom
            followed.proxy = "http://proxy.invalid:18765"
            followDraft = followed
            actions[.codexCustomFields]?()
            try await wait("custom route with redacted proxy") {
                let report = observations[.agentReport]?.message ?? ""
                return report.contains("Route: custom") && report.contains("Proxy configured: true") &&
                    !report.contains("proxy.invalid") && !report.contains("18765")
            }
            followed.route = .direct
            followed.proxy = ""
            followDraft = followed
            actions[.codexCustomFields]?()
            try await wait("HTTP follow warning and live source") {
                let report = observations[.agentReport]?.message ?? ""
                return report.contains("Source: providerToken") && report.contains("HTTP: true") &&
                    report.contains("Route: direct") && report.contains("Proxy configured: false") &&
                    !report.contains("ui-secret-marker") && !report.contains("19898") &&
                    observations[.httpWarning]?.message == "CDX-323"
            }
            try checkControls([.httpWarning], in: sheet)
            print("PASS HTTP follow warning, credential source and sanitized report")
            print("PASS custom proxy to direct route without stale configuration during refresh")
            try require(model.preferences.aiProvider == .agentCLI(config), "Draft changed the active provider")
            actions[.codexService]?()
            try await wait("return to official Codex") {
                observations[.codexService]?.message == "official" &&
                    observations[.agentReport]?.message?.contains("Service: OpenAI") == true
            }
            print("PASS official/custom service selection, empty secret and active configuration retention")
            actions[.agentReport]?()
            try await wait("return from full test") { panel.attachedSheet == nil }
            panel.close()

            let settings = StudioSettingsWindowController(model: model, updates: StudioUpdateController(), betaPreferences: beta,
                                                          chooseFile: { _ in }, chooseKubeconfigFiles: { _ in }, editQuickActions: {})
            guard let window = settings.window else { throw DesktopReadError("Missing settings window") }
            defer { window.close() }
            observations[.agentStart] = nil
            observations[.agentHelp] = nil
            settings.navigation.request(.section(.aiAssistant))
            window.setContentSize(NSSize(width: 640, height: 470))
            try await focus(window, before: "minimum settings window")
            try await begin("rejected")
            // Restoring an autosaved window frame can animate across the first test result.
            // Measure once all three controls have settled, without relaxing the bounds check.
            var previous: [CGRect] = []
            var stable = 0
            try await wait("settled minimum settings window") {
                let frames = [Element.agentStart, .agentHelp, .agentResult].compactMap { observations[$0]?.frame }
                guard frames.count == 3, observations[.agentResult]?.message == "failed-response" else { return false }
                stable = frames == previous ? stable + 1 : 0
                previous = frames
                return stable >= 4
            }
            try checkControls([.agentStart, .agentHelp, .agentResult], in: window)
            try captureFixture(window, "settings")
            // SwiftUI global frames start at the top of the full-size content view (including
            // title bar). AppKit's contentLayoutRect starts at the bottom of the window.
            for key in [Element.aiOnlyTest, .aiApplyDefault, .aiEffectiveProvider, .agentStart, .agentHelp, .agentResult] {
                var control = try bounds(of: key)
                control.origin.y = window.frame.height - control.maxY
                try require(window.contentLayoutRect.contains(control), "Clipped settings control \(key): \(control)")
            }
            print("PASS Codex full/local state separation, safe report, in-sheet retry and minimum settings window")
        }
        print("PASS narrow \(tool.title) settings, pinned progress, cancellation, citation error, retry and retained configuration")
    }

    private struct RejectedAPI: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String { throw AIModelError.forbidden }
    }

    private static func verifyDraftSettings(in directory: URL, mode: AIConnectionMode) async throws {
        let workbench = WorkbenchModel(files: EnvironmentFiles(directory: directory.appendingPathComponent("draft-" + mode.rawValue)))
        let configuration: AIProviderConfiguration
        if mode == .api {
            configuration = .api(try .init(address: "https://test.invalid/v1/chat/completions", model: "sample", credentialID: UUID()))
            apiFixture = RejectedAPI()
        } else {
            let file = directory.appendingPathComponent("test model.gguf")
            let denied = directory.appendingPathComponent("private-test-data")
            try Data("GGUF sample".utf8).write(to: file)
            try Data("fixture".utf8).write(to: denied)
            configuration = .cli(try .init(executablePath: directory.appendingPathComponent("ai-local-cli").path,
                arguments: ["one argument; $literal", "--model={model}", denied.path], modelPath: file.path))
        }
        try require(workbench.saveAIProvider(configuration), "Cannot set up isolated draft")
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let beta = DesktopBetaPreferences(defaults: defaults)
        let host = NSHostingView(rootView: StudioAISettingsView(workbench: workbench, betaPreferences: beta).studioLocalized())
        host.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 465, height: 375),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.orderFront(nil)
        defer {
            panel.close()
            defaults.removePersistentDomain(forName: domain)
            apiFixture = nil
            for key in [Element.aiEnableDraft, .draftTest, .draftSave, .agentResult, .agentCancel] {
                observations[key] = nil
                actions[key] = nil
            }
        }
        try await wait("draft buttons") { observations[.draftTest]?.message == mode.rawValue && actions[.draftTest] != nil }
        try await wait("test and enable option") { observations[.aiEnableDraft] != nil }
        try checkControls([.draftTest, .aiEnableDraft], in: panel)
        try require(actions[.draftSave] == nil, "An unverified draft can be applied")
        if mode == .api {
            actions[.draftTest]?()
            try await wait("API denied") { observations[.agentResult]?.message == "failed-response" }
            try checkControls([.draftTest, .aiEnableDraft, .agentResult], in: panel)
            try require(actions[.draftSave] == nil, "A failed draft can be applied")
            apiFixture = SuggestedCheck()
        }
        actions[.draftTest]?()
        try await wait("valid draft diagnosis") {
            observations[.agentResult]?.message == "verified" && observations[.draftSave]?.message == mode.rawValue
        }
        try require(!beta.enabled.contains(.aiAssistant), "Testing activated a draft before saving")
        try checkControls([.draftTest, .draftSave, .agentResult], in: panel)
        if mode == .api {
            panel.setContentSize(NSSize(width: 720, height: 760))
            try await focus(panel, before: "custom API selection")
            try await wait("selected custom API tile") {
                observations[.aiPreset(nil)]?.message == "selected" && actions[.aiPreset(nil)] != nil
            }
            try invokeInspectorAction(.aiPreset(nil), in: panel)
            // Saving below must still apply the verified endpoint without a second test.
            try require(observations[.agentResult]?.message == "verified", "Reselecting Custom invalidated the draft")
        }
        actions[.draftSave]?()
        try await wait("explicit save") { beta.enabled.contains(.aiAssistant) && workbench.preferences.aiProvider == configuration }
        if mode == .api {
            try await verifyProviderPicker(panel, workbench: workbench, saved: configuration)
        }
        print("PASS \(mode.rawValue) draft test before enable, pinned result and explicit activation")
    }

    private static func verifyProviderPicker(_ panel: NSWindow, workbench: WorkbenchModel,
                                             saved: AIProviderConfiguration) async throws {
        let presets = AIAPIPreset.allCases.map { Element.aiPreset($0) } + [.aiPreset(nil)]
        defer {
            for item in presets {
                observations[item] = nil
                actions[item] = nil
            }
        }
        let brands = Set(AIAPIPreset.allCases.map(\.brand) + AIAgentCLI.allCases.map(\.brand))
        for brand in brands {
            try require(NSImage(named: brand.assetName) != nil, "Missing provider logo: " + brand.assetName)
        }
        try await wait("custom API and provider tiles") {
            observations[.aiPreset(nil)]?.message == "selected" && presets.allSatisfy { actions[$0] != nil }
        }
        for dark in [false, true] {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let choice = Element.aiPreset(dark ? .openAI : .deepSeek)
            try await focus(panel, before: "provider draft selection")
            // This fixture uses a standard title bar. GeometryReader's origin is
            // the top of the content view, below the window frame's top edge.
            let frame = try bounds(of: choice)
            try click(NSPoint(x: frame.midX, y: frame.midY + panel.frame.height - panel.contentLayoutRect.maxY), in: panel)
            try await wait("provider draft selection") {
                observations[choice]?.message == "selected" && observations[.agentResult]?.message == "idle"
            }
            try checkControls(presets, in: panel)
            try require(workbench.preferences.aiProvider == saved, "Preset selection replaced the active API")
            if ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"]?.isEmpty == false {
                // Allow AppKit to finish the switch and appearance transitions before capture.
                try await Task.sleep(for: .milliseconds(350))
                try captureFixture(panel, dark ? "ai-api-dark" : "ai-api-light")
            }
        }
        print("PASS bundled AI logos, provider selection and unchanged active API in both appearances")
    }

    private static var focusedResources: DesktopResourceReference?

    static func didFocusPodResources(_ resource: DesktopResourceReference) {
        focusedResources = resource
    }

    private static func verifyAIProgress(_ window: NSWindow, _ assistant: DesktopAIAssistant) async throws {
        try await wait("native wave and stage") {
            observations[.aiWave] != nil && observations[.aiProgressToggle] != nil
        }
        let icon = try bounds(of: .aiWave)
        try require(icon.size == CGSize(width: 20, height: 20), "Unexpected wave frame \(icon)")
        try require(observations[.aiElapsed] == nil, "Short requests should not show a timer")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast, !ProcessInfo.processInfo.isLowPowerModeEnabled {
            try await wait("wave animation") { observations[.aiWavePhase]?.message != nil }
            let first = observations[.aiWavePhase]?.message
            try await wait("wave changes phase") { observations[.aiWavePhase]?.message != first }
            try require(assistant.pending.map { $0.started.duration(to: .now) >= .milliseconds(300) } == true,
                        "Wave animation started before the debounce interval")
            print("PASS native AI animated activity wave")
        } else {
            try require(observations[.aiWavePhase] == nil, "Accessibility or low power mode must use a static wave")
        }
        try await wait("delayed elapsed time") { observations[.aiElapsed] != nil }
        try require(Int(observations[.aiElapsed]?.message ?? "") ?? 0 >= 2, "Elapsed seconds appeared too early")
        let timedIcon = try bounds(of: .aiWave)
        try require(timedIcon == icon, "Elapsed time moved the wave")
        try checkControls([.aiWave, .aiProgressToggle, .aiElapsed, .aiStop, .aiSend], in: window)
        try captureFixture(window, "ai-waiting")
        try clickButton(.aiProgressToggle, in: window)
        try await wait("expanded AI progress with recorded steps inside the visible conversation") {
            guard let viewport = observations[.aiProgressViewport]?.frame,
                  let details = observations[.aiProgressDetails]?.frame,
                  let toggle = observations[.aiProgressToggle]?.frame else { return false }
            guard let composer = observations[.aiComposer]?.frame else { return false }
            let area = CGRect(x: viewport.minX, y: viewport.minY, width: viewport.width, height: composer.minY - viewport.minY)
            return area.insetBy(dx: -1, dy: -1).contains(details.union(toggle))
        }
        try captureFixture(window, "ai-progress-details")
        try clickButton(.aiProgressToggle, in: window)
        try require(AIResponseProgress.hint(seconds: 9, local: false, composerVisible: false) == nil &&
                    AIResponseProgress.hint(seconds: 10, local: false, composerVisible: false) != nil &&
                    AIResponseProgress.hint(seconds: 10, local: false, composerVisible: true) == nil &&
                    AIResponseProgress.hint(seconds: 30, local: false, composerVisible: true) != nil &&
                    AIResponseProgress.hint(seconds: 30, local: true, composerVisible: true) !=
                    AIResponseProgress.hint(seconds: 30, local: false, composerVisible: true),
                    "Long requests need nonduplicated, channel-specific guidance")
        print("PASS native AI progress layout, delayed timer, disclosure and long wait guidance")
    }

    private struct SlowCheck: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            try await Task.sleep(for: .seconds(5))
            return try await SuggestedCheck().complete(messages)
        }
    }

    private struct SuggestedCheck: AIModelClient {
        var release: AsyncStream<Void>?

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            if let release {
                for await _ in release { break }
                try Task.checkCancellation()
            }
            return #"{"summary":"Inspect container limits","evidenceIDs":["S1"],"nextSteps":["Check resources"],"checks":["resources","delete"]}"#
        }
    }

    private static func verifyAgentDiscovery(_ window: NSWindow, _ assistant: DesktopAIAssistant, _ model: WorkbenchModel) async throws {
        let draft = assistant.question
        let baseline = assistant.defaultProvider
        let global = model.preferences.aiProvider
        try await wait("installed Codex and Claude without configuration") {
            observations[.aiDiscoveredAgent]?.message == "codex,claude"
        }
        guard let installation = assistant.newAgents.first(where: { $0.tool == .claude }) else {
            throw DesktopReadError("Missing discovered Claude fixture")
        }
        let home = model.files.directory.appendingPathComponent("quick-connect")
        let auth = home.appendingPathComponent(".claude/.credentials.json")
        try FileManager.default.createDirectory(at: auth.deletingLastPathComponent(), withIntermediateDirectories: true)
        let config = try AIAgentCLIConfiguration(installation: installation)
        agentFixture = AIAgentCLIClient(configuration: config, home: home, isTrusted: { $0 == config })
        defer { agentFixture = nil }
        actions[.aiDiscoveredAgent]?()
        try await wait("explicit consent before first connection") {
            window.attachedSheet != nil && observations[.agentResult]?.message == "idle" && actions[.aiConnectAgent] != nil
        }
        if let sheet = window.attachedSheet { try captureFixture(sheet, "first-connection") }
        try Data("expired".utf8).write(to: auth)
        actions[.aiConnectAgent]?()
        try await wait("first connection needs login") { observations[.agentResult]?.message == "failed-login" }
        try require(assistant.provider(for: assistant.current) == baseline && !model.preferences.aiChoices.contains(.agentCLI(config)),
                    "Failed verification replaced a provider")
        try Data("valid".utf8).write(to: auth)
        actions[.aiConnectAgent]?()
        try await wait("verified service in composer") {
            window.attachedSheet == nil && observations[.aiServiceMenu]?.message == "Claude Code"
        }
        try require(assistant.question == draft && assistant.timeline.attempts.isEmpty && assistant.defaultProvider == baseline &&
                    model.preferences.aiProvider == global && model.preferences.aiChoices.contains(.agentCLI(config)) &&
                    assistant.newAgents.map(\.tool) == [.codex], "First connection changed defaults, sent the draft or duplicated Claude")
        assistant.switchProvider(to: nil)
        try await wait("return from discovered service") { assistant.provider(for: assistant.current) == baseline }
        print("PASS local CLI discovery, login failure, retry, remembered service and unchanged defaults")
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
        for (width, expected) in [(719, 1), (720, 2), (1079, 2), (1080, 3)] {
            try require(DesktopAIAssistantPane.columnCount(width: CGFloat(width)) == expected,
                        "Unexpected column layout at \(width) pt")
        }
        let composer = try bounds(of: .aiComposer)
        try require(composer.minX >= 0 && composer.maxX <= window.frame.width + 1 && composer.height > 15,
                    "The AI composer is clipped in the narrow window.")
        try require(assistant.page == .conversation, "Resource diagnosis must open on the chat with a summary")
        assistant.question = ""
        try await focus(window, before: "AI suggestion selection")
        try await waitForStableFrame(.aiSuggestion, in: window)
        try captureFixture(window, "resource-summary")
        try clickButton(.aiSuggestion, in: window)
        try await wait("fill without sending") { assistant.question == assistant.current.suggestedQuestions.first }
        try require(assistant.phase == .idle && assistant.timeline.attempts.isEmpty, "Selecting a suggestion submitted a request")
        try await focus(window, before: "AI evidence navigation")
        try await wait("service menu") { observations[.aiServiceMenu]?.message == "example.invalid" }
        let investigationDraft = assistant.question
        try await waitForStableFrame(.aiInvestigation, in: window)
        try clickButton(.aiInvestigation, in: window)
        try await wait("read-only investigation setup") { window.attachedSheet?.isKeyWindow == true }
        guard let setup = window.attachedSheet,
              let cancel = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: setup.windowNumber,
                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                  isARepeat: false, keyCode: 53) else {
            throw DesktopReadError("Cannot dismiss the investigation setup.")
        }
        NSApp.sendEvent(cancel)
        try await wait("dismiss read-only investigation setup") { window.attachedSheet == nil }
        try await focus(window, before: "return from read-only investigation setup")
        try require(assistant.question == investigationDraft && assistant.phase == .idle &&
                    assistant.current.investigation == nil && assistant.timeline.attempts.isEmpty,
                    "Opening investigation setup submitted or changed the question")
        print("PASS native Pod investigation setup and Escape preserve the draft without submitting")
        try await verifyAgentDiscovery(window, assistant, model)
        let unchangedDraft = assistant.question
        assistant.switchProvider(to: .api(alternate))
        try await wait("session service label") { observations[.aiServiceMenu]?.message == "other.invalid" }
        try require(model.preferences.aiProvider(for: connection) == .api(api) && model.preferences.aiProvider == .api(alternate)
                    && assistant.question == unchangedDraft && assistant.timeline.attempts.isEmpty
                    && assistant.preview(for: .api(alternate))?.requiresConfirmation == true,
                    "Switch must preserve defaults and draft, and require review before sharing evidence")
        assistant.switchProvider(to: nil)
        try await wait("restore cluster service") { observations[.aiServiceMenu]?.message == "example.invalid" }
        workspace.assistantKeys.send(.init(.evidence))
        try await wait("AI evidence options") { assistant.page == .evidence && observations[.aiEvidence] != nil }
        try captureFixture(window, "evidence")
        assistant.question = "fixture api_key=hidden-value"
        let preview = assistant.preview(for: .api(api))
        try require(preview?.canSend == true && preview?.messages.last?.content.contains("hidden-value") == false,
                    "The AI request preview is not redacted")
        observations[.aiConversation] = nil
        try clickButton(.aiReturnToChat, in: window)
        try await wait("AI conversation") { assistant.page == .conversation && observations[.aiConversation] != nil }
        try require(assistant.turns.isEmpty && assistant.question.contains("fixture"), "Tab switch lost the draft")
        // The activity wave intentionally pauses in inactive applications.
        try await focus(window, before: "delayed model reply")
        focusedResources = nil
        observations[.aiWaitingCard] = nil
        observations[.aiWave] = nil
        observations[.aiWavePhase] = nil
        observations[.aiProgressToggle] = nil
        observations[.aiProgressDetails] = nil
        observations[.aiElapsed] = nil
        guard let preview else { throw DesktopReadError("Missing reviewed request") }
        assistant.sendConfirmed(configuration: .api(api), historical: false, preview: preview, client: SlowCheck())
        assistant.switchProvider(to: .api(alternate))
        try require(assistant.provider(for: assistant.current) == .api(api), "Cannot switch during a request")
        try require(assistant.question.isEmpty && assistant.pending?.preview.input.question.contains("hidden-value") == false,
                    "Pending request must be masked and release the editor immediately")
        assistant.question = "next draft during preflight"
        try await wait("visible waiting animation") {
            assistant.pending?.stage == .waiting && observations[.aiWaitingCard]?.frame.isEmpty == false
        }
        try await verifyAIProgress(window, assistant)
        let activeSession = assistant.current
        let pendingID = assistant.pending?.id
        try clickButton(.aiSidebarFocus, in: window)
        try await wait("workbench retains live progress") {
            workspace.showsAIWorkbench && observations[.aiWorkbenchQuick] != nil && assistant.pending != nil
        }
        try clickButton(.aiWorkbenchQuick, in: window)
        try await wait("quick assistant retains live progress") {
            workspace.isAssistantVisible && !workspace.showsAIWorkbench && assistant.pending != nil
        }
        try require(assistant.current === activeSession && assistant.pending?.id == pendingID
                    && assistant.question == "next draft during preflight", "Switching AI views restarted the task")
        try await wait("collapsed next steps") { observations[.aiNextStep]?.message == "closed" && !assistant.turns.isEmpty }
        try require(actions[.aiCheck("resources")] == nil, "A suggested action appeared before expanding next steps")
        try require(assistant.question == "next draft during preflight", "Reply erased an in-progress draft")
        print("PASS native AI waiting card, frozen input and drafting during a delayed request")
        try await verifyConversationControls(window: window, assistant: assistant)
        try require(actions[.aiCheck("delete")] == nil && workspace.dialogs.resourceMutation == nil, "Unrecognized AI action")
        actions[.aiCheck("resources")]?()
        try await wait("targeted Pod resource disclosure") { focusedResources == row.reference }
        try require(workspace.foundInspection?.focusPodResources == false, "Resource focus was not consumed")
        workspace.dismissFoundResource()
        if !workspace.isAssistantVisible {
            observations[.aiNextStep] = nil
            workspace.showQuickAssistant()
            try await wait("return from resource check") { observations[.aiNextStep] != nil }
            if observations[.aiNextStep]?.message == "closed" { try clickButton(.aiNextStep, in: window) }
        }
        print("PASS native AI check opens the intended Pod resources and ignores unknown actions")
        guard let turn = assistant.turns.last else { throw DesktopReadError("Missing fixture answer") }
        let key = AIVerificationLedger.Key(turnID: turn.id, kind: .nextStep, index: 0)
        let control = Element.aiVerification(key.kind.rawValue, key.index)
        try await wait("typed verification action") { observations[control]?.message == turn.id.uuidString }
        focusedResources = nil
        actions[control]?()
        try await wait("read-only verification visit") {
            focusedResources == row.reference && assistant.current.verification.records[key]?.check == .resources
        }
        try require(assistant.current.verification.records[key]?.summary.contains(studioText("重启次数")) == true,
                    "Read-only verification did not return an inline resource summary")
        try require(assistant.current.verification.records[key]?.verdict == nil && assistant.timeline.attempts.count == 1,
                    "Opening a Pod inferred a verdict or sent a new question")
        workspace.dismissFoundResource()
        workspace.showQuickAssistant()
        assistant.question = "interrupted request"
        assistant.send(configuration: .api(api), client: SlowCheck())
        guard let interrupted = assistant.pending else { throw DesktopReadError("Missing second pending request") }
        assistant.question = "preserve this draft"
        assistant.cancel()
        try await wait("failed preflight card") { observations[.aiFailure]?.message == interrupted.id.uuidString }
        try require(assistant.question == "preserve this draft" && assistant.failures.last?.preview.input.question == "interrupted request"
                    && assistant.timeline.attempts.last?.wasCalled == false, "Cancellation lost a draft or invoked the model")
        print("PASS native read-only verification, unconfirmed visit and separate cancelled question with next draft")
        print("PASS native AI overview, masked preview, evidence, conversation, retained profiles and cluster selection")
        try await verifyGlobalAI(window: window, workspace: workspace, provider: .api(api))
    }

    private struct GeneralReply: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            #"{"summary":"A Pod runs one or more containers.","evidenceIDs":[],"nextSteps":[]}"#
        }
    }

    private static func verifyAIFocus(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                      _ cluster: AIConversationSession) async throws {
        let original = window.appearance
        defer { window.appearance = original }
        try await wait("sidebar toolbar at top of wide window") {
            guard let frame = observations[.aiSidebarFocus]?.frame, let pane = observations[.pulseAssistant]?.frame else { return false }
            return frame.width >= 24 && frame.height >= 24 && pane.contains(frame) && frame.maxY < pane.minY + 60
        }
        // The sidebar moves to its final position on the next layout pass after resizing.
        try await waitForStableFrame(.aiSidebarFocus, in: window)
        observations[.aiWorkbenchQuick] = nil
        observations[.aiSessionsPanel] = nil
        observations[.aiSessions] = nil
        observations[.aiMemory] = nil
        try clickButton(.aiSidebarFocus, in: window)
        try await wait("expanded AI assistant") {
            workspace.showsAIWorkbench &&
            observations[.aiWorkbenchQuick] != nil && observations[.aiSessions]?.message == "3" &&
            observations[.aiMemory]?.message == "3"
        }
        window.appearance = NSAppearance(named: .aqua)
        try await wait("sessions docked by default") { observations[.aiSessionsPanel]?.frame.width == 240 && observations[.aiMemory] != nil }
        try await waitForStableFrame(.aiSessions, in: window)
        let dockedWidth = try bounds(of: .aiComposerRow).width
        try clickButton(.aiSessions, in: window)
        try await wait("collapse conversations") { (observations[.aiComposerRow]?.frame.width ?? 0) > dockedWidth + 230 }
        observations[.aiSessionsPanel] = nil
        try clickButton(.aiSessions, in: window)
        try await wait("reopen conversations") {
            observations[.aiSessionsPanel]?.frame.width == 240 && observations[.aiComposerRow]?.frame.width == dockedWidth
        }
        try checkComposerRow(in: window, longDraft: true)
        observations[.aiMemoryPanel] = nil
        try clickButton(.aiMemory, in: window)
        try await wait("docked context") { observations[.aiMemoryPanel] != nil }
        try require(window.attachedSheet == nil, "Wide assistant unexpectedly opened a modal panel")
        try captureFixture(window, "focus-light")
        func shortcut(_ character: String, code: UInt16, flags: NSEvent.ModifierFlags) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                  context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                  keyCode: code) else { throw DesktopReadError("Cannot send assistant shortcut") }
            NSApp.postEvent(event, atStart: false)
        }
        try await focus(window, before: "keyboard evidence")
        try shortcut("E", code: 14, flags: [.command, .shift])
        try await wait("keyboard evidence") { workspace.aiAssistant.page == .evidence }
        try shortcut("\u{1b}", code: 53, flags: [])
        try await wait("keyboard evidence return") { workspace.aiAssistant.page == .conversation }
        try require(cluster.question == "Review cluster health", "Keyboard navigation lost the draft")
        let sessions = try bounds(of: .aiSessionsPanel)
        let memory = try bounds(of: .aiMemoryPanel)
        let composer = try bounds(of: .aiComposer)
        try require(sessions.maxX <= composer.minX && composer.maxX <= memory.minX,
                    "An assistant panel overlapped the composer")
        observations[.pulseAssistant] = nil
        try clickButton(.aiWorkbenchQuick, in: window)
        try await wait("return to AI sidebar") { workspace.showsAssistantSidebar && observations[.pulseAssistant] != nil }
        try require(workspace.aiAssistant.current === cluster && cluster.question == "Review cluster health",
                    "Focus mode replaced the draft or changed the conversation")
        print("PASS native AI focus, three columns, light appearance and sidebar restoration")
    }

    private static func verifyGlobalAI(window: NSWindow, workspace: DesktopWorkspace,
                                       provider: AIProviderConfiguration) async throws {
        guard let controller = window.windowController as? DesktopWindowController else {
            throw DesktopReadError("Missing AI toolbar controller")
        }
        let assistant = workspace.aiAssistant
        let resource = assistant.current
        let capture = resource.snapshot?.capturedAt
        let previousKind = workspace.kind
        defer { workspace.setKind(previousKind) }
        workspace.hideAssistant()
        workspace.openPulse()
        observations[.aiConversation] = nil
        try require(workspace.startAIChat(.cluster, question: "Review cluster health"), "Pulse could not prepare the draft")
        let cluster = assistant.current
        try await wait("cluster chat on Pulse") {
            workspace.isShowingPulse && workspace.isAssistantVisible && cluster.phase == .idle &&
                observations[.aiConversation]?.frame.isEmpty == false
        }
        try require(cluster.mode == .cluster && cluster.clusterSummary?.evidence.isEmpty == false &&
                    !cluster.suggestedQuestions.isEmpty && cluster.timeline.attempts.isEmpty &&
                    cluster.question == "Review cluster health", "Pulse collected no evidence or auto-sent a draft")
        try captureFixture(window, "cluster-chat")
        if let screen = window.screen?.visibleFrame, screen.width >= 1160 {
            let frame = window.frame
            let sessions = workspace.panes.sessionsVisible
            workspace.panes.sessionsVisible = false
            var wide = screen.insetBy(dx: 8, dy: 8)
            wide.size.width = min(1440, wide.width)
            wide.size.height = min(760, wide.height)
            wide.origin.y = screen.maxY - wide.height - 8
            observations[.pulseAssistant] = nil
            window.setFrame(wide, display: true)
            try await wait("overview assistant dock") {
                workspace.showsPulseAssistant && !workspace.isConsoleVisible &&
                    (observations[.pulseAssistant]?.frame.height ?? 0) > 320 &&
                    (observations[.pulseAssistant]?.frame.width ?? 0) >= 420
            }
            try require((observations[.pulseAssistant]?.frame.width ?? 0) <= 480, "Default sidebar width exceeds 480 pt")
            try captureFixture(window, "overview-assistant")
            if wide.width >= 1300 && wide.height >= 570 {
                try await verifyAIFocus(window, workspace, cluster)
            }
            workspace.hideAssistant()
            let picker = try await openPulseHistory(window)
            try captureFixture(picker, "overview-sessions")
            try clickHistory(.pulseResume(cluster.id), in: picker)
            try await wait("resume in the overview sidebar") { workspace.showsPulseAssistant && assistant.current === cluster }
            window.setFrame(frame, display: true)
            workspace.panes.sessionsVisible = sessions
            try await wait("overview assistant compact page") {
                !workspace.showsPulseAssistant && workspace.assistantCoversWorkspace && !workspace.isConsoleVisible
            }
            try require(cluster.question == "Review cluster health", "Changing layout lost the draft")
        }
        workspace.switchAIChat(.general)
        let general = assistant.current
        assistant.question = "What is a Pod?"
        guard let preview = assistant.preview(for: provider) else { throw DesktopReadError("Missing general preview") }
        try require(general.mode == .general && preview.canSend && preview.input.evidence.isEmpty &&
                    preview.input.namespace.isEmpty && preview.input.pod.isEmpty && preview.historyCount == 0,
                    "General conversation unexpectedly included cluster or resource data")
        workspace.switchAIChat(.cluster)
        try require(assistant.current === cluster && assistant.question == "Review cluster health",
                    "Scope switch lost the cluster draft")
        workspace.switchAIChat(.general)
        try require(assistant.current === general && assistant.question == "What is a Pod?",
                    "Scope switch lost the general draft")
        try await AIConversationArchive.shared.setRetention(1)
        assistant.send(configuration: provider, client: GeneralReply())
        controller.toggleAssistant()
        try await wait("background general reply") { general.phase == .idle }
        try require(!workspace.isAssistantVisible && general.turns.count == 1 && general.unread &&
                    AIConversationSession.visibleByActivity(assistant.sessions).first === general,
                    "Closing the toolbar panel lost the reply or marked it read")
        cluster.archived = true
        workspace.resumeAIConversation(cluster)
        try require(!workspace.isAssistantVisible && AIConversationSession.visibleByActivity(assistant.sessions).count == 2,
                    "A hidden conversation was exposed on Pulse")
        cluster.archived = false
        workspace.resumeAIConversation(resource)
        try require(assistant.current === resource && assistant.page == .conversation && workspace.isShowingPulse &&
                    workspace.isAssistantVisible && resource.snapshot?.capturedAt == capture &&
                    resource.question == "preserve this draft" && resource.turns.count == 1 && general.unread,
                    "Pulse failed to resume the exact resource conversation or refreshed its evidence")
        workspace.showAIConversationCenter()
        try await wait("native conversation center") {
            window.attachedSheet?.identifier?.rawValue == "desktopAIConversationCenter" && window.attachedSheet?.isKeyWindow == true
        }
        guard let sheet = window.attachedSheet else { throw DesktopReadError("Missing conversation center") }
        try captureFixture(sheet, "ai-conversation-center")
        let opened = DesktopWindowController.revealAIConversation(in: workspace, id: general.id, from: workspace) {
            window.endSheet(sheet)
        }
        try require(opened && assistant.current === general && !general.unread && assistant.sessions.count == 3,
                    "Conversation center failed to open the requested reply")
        try await wait("conversation center dismissal") { window.attachedSheet == nil && window.isKeyWindow }
        try await verifyAIWindowHandoff(window: window, origin: workspace)
        try await verifyArchiveResume(window: window, workspace: workspace, id: general.id)
        workspace.hideAssistant()
        assistant.close()
        controller.toggleAssistant()
        try require(workspace.isAssistantVisible && assistant.current.mode == .cluster && assistant.turns.isEmpty,
                    "Toolbar failed to start a fresh cluster chat from Pulse")
        print("PASS native Pulse resume, draft isolation, background reply, conversation center and global AI toolbar")
    }

    private struct ClusterReply: AIModelClient {
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            #"{"summary":"The fixture has one node.","evidenceIDs":["S1"],"nextSteps":[]}"#
        }
    }

    private static func verifyArchiveRelaunch(window: NSWindow, workspace: DesktopWorkspace, phase: String) async throws {
        let assistant = workspace.aiAssistant
        let provider = AIProviderConfiguration.api(try .init(address: "https://example.invalid", model: "fixture"))
        assistant.providerForScope = { _ in provider }
        if phase == "save" {
            try await AIConversationArchive.shared.setRetention(1)
            try require(workspace.startAIChat(.general, question: "What is a Pod?"), "Missing general chat")
            assistant.send(configuration: provider, client: GeneralReply())
            await assistant.current.task?.value
            try require(assistant.turns.count == 1, "No general answer before restart")
            try require(workspace.startAIChat(.cluster, question: "How many nodes?"), "Missing cluster chat")
            await assistant.current.task?.value
            assistant.send(configuration: provider, client: ClusterReply())
            await assistant.current.task?.value
            try require(assistant.turns.count == 1, "No cluster answer before restart")
            // Quit immediately. The application delegate must drain the last encrypted write.
            print("PASS answered both chats before quit")
            return
        }
        try require(assistant.archiveEnabled && workspace.startAIChat(.general), "Retention lost after restart")
        guard let general = try await assistant.archivedSessions(for: .general).first,
              let cluster = try await assistant.archivedSessions(for: .cluster).first,
              try await assistant.restoreArchive(cluster.id, for: .cluster) else {
            throw DesktopReadError("Missing chat after relaunch")
        }
        await assistant.current.task?.value
        try require(assistant.current.restoredEntries.first?.question == "How many nodes?" &&
                    assistant.current.clusterSummary != nil && assistant.turns.isEmpty, "Cluster restoration after restart")
        try await verifyArchiveResume(window: window, workspace: workspace, id: general.id)
        print("PASS restored general and cluster chats in a second app process")
    }

    private static func verifyArchiveResume(window: NSWindow, workspace: DesktopWorkspace, id: UUID) async throws {
        let assistant = workspace.aiAssistant
        workspace.hideAssistant()
        assistant.close()
        try await focus(window, before: "archive recovery")
        // The archive is in the conversation manager sheet on a one-column layout.
        // A previous sheet or a second window may have changed the main window size.
        var frame = window.frame
        frame.size = NSSize(width: 690, height: 520)
        window.setFrame(frame, display: true)
        observations[.aiSessions] = nil
        try require(workspace.startAIChat(.general, question: "unsent draft"), "No fresh conversation")
        let untouched = assistant.current
        observations[.aiRestoreConversation] = nil
        observations[.aiRestoredAnswer] = nil
        observations[.aiConversationLists] = nil
        do {
            try await wait("manage conversations control") {
                guard let button = observations[.aiSessions] else { return false }
                return button.message == "1" && !button.frame.isEmpty && button.frame.maxX < window.frame.width
            }
            try await waitForStableFrame(.aiSessions, in: window)
            try clickButton(.aiSessions, in: window)
            try await wait("conversation lists") {
                window.attachedSheet?.isKeyWindow == true && observations[.aiConversationLists]?.frame.isEmpty == false
            }
        } catch {
            try captureFixture(window, "archive-manager-failure")
            throw DesktopReadError("\(error) at \(window.frame), control \(String(describing: observations[.aiSessions]))")
        }
        guard let sheet = window.attachedSheet else { throw DesktopReadError("No conversation manager") }
        let tabs = try bounds(of: .aiConversationLists)
        try click(NSPoint(x: tabs.maxX - tabs.width / 6, y: tabs.midY), in: sheet)
        do {
            try await wait("archived general chat") { observations[.aiRestoreConversation]?.frame.isEmpty == false }
        } catch {
            try captureFixture(sheet, "archive-failure")
            let records = try await assistant.archivedSessions(for: .general)
            throw DesktopReadError("Missing restore button. Tab \(tabs), records \(records.count), archive \(assistant.archiveEnabled)")
        }
        try captureFixture(sheet, "conversation-archive")
        try clickButton(.aiRestoreConversation, in: sheet)
        try await wait("restored chat summary") {
            guard let row = observations[.aiRestoredAnswer]?.frame, let composer = observations[.aiComposer]?.frame else { return false }
            return window.attachedSheet == nil && assistant.current.id == id && !row.isEmpty &&
                row.maxY <= composer.minY && row.minY > (observations[.aiSessions]?.frame.maxY ?? 0)
        }
        try require(assistant.current.restoredEntries.first?.question == "What is a Pod?" &&
                    assistant.turns.isEmpty && assistant.question.isEmpty && untouched.question == "unsent draft",
                    "Restore overwrote a draft or promoted history to model input")
        try captureFixture(window, "restored-chat")
        try await AIConversationArchive.shared.erase()
        try await wait("clear restored archive") { assistant.current.restoredEntries.isEmpty }
        print("PASS native encrypted history, resume, draft isolation and clearing restored summaries")
    }

    private static func verifyAIWindowHandoff(window: NSWindow, origin: DesktopWorkspace) async throws {
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: {
            $0.indexOfItem(withTitle: studioText("新建工作台窗口")) >= 0
        }) else { throw DesktopReadError("Missing new workbench command") }
        let local = origin.aiAssistant.current
        local.question = "origin draft"
        menu.performActionForItem(at: menu.indexOfItem(withTitle: studioText("新建工作台窗口")))
        try await wait("second AI workbench") { NSApp.keyWindow !== window && NSApp.keyWindow?.windowController is DesktopWindowController }
        guard let second = NSApp.keyWindow, let peer = (second.windowController as? DesktopWindowController)?.workspace else {
            throw DesktopReadError("Missing second AI workbench")
        }
        defer { second.close(); window.makeKeyAndOrderFront(nil) }
        try await wait("second AI connection") { peer.connection != nil }
        try require(peer.startAIChat(.general, question: "peer draft"), "Could not start peer chat")
        let remote = peer.aiAssistant.current
        peer.hideAssistant()
        second.miniaturize(nil)
        try await wait("minimized AI workbench") { second.isMiniaturized }
        try await focus(window, before: "opening the AI center with a minimized peer")
        origin.showAIConversationCenter()
        try await wait("AI center with minimized workspace") { window.attachedSheet?.isKeyWindow == true }
        guard let sheet = window.attachedSheet else { throw DesktopReadError("Missing multi-window center") }
        let wrong = DesktopWindowController.revealAIConversation(in: peer, id: local.id, from: origin) { window.endSheet(sheet) }
        try require(!wrong && window.attachedSheet === sheet, "A session from the wrong window was accepted")
        let ok = DesktopWindowController.revealAIConversation(in: peer, id: remote.id, from: origin) { window.endSheet(sheet) }
        try require(ok, "Cannot resume minimized workspace")
        try await wait("AI handoff to original window") { !second.isMiniaturized && second.isKeyWindow && peer.isAssistantVisible }
        try require(peer.aiAssistant.current === remote && origin.aiAssistant.current === local &&
                    peer.aiAssistant.question == "peer draft" && origin.aiAssistant.question == "origin draft",
                    "AI handoff mixed drafts or switched the source conversation")
        print("PASS native AI center restores a minimized peer without transferring drafts")
    }

    private static func verifyConversationControls(window: NSWindow, assistant: DesktopAIAssistant) async throws {
        guard let turn = assistant.turns.last, let attempt = assistant.timeline.attempts.last,
              attempt.turnID == turn.id, attempt.outcome == .success else {
            throw DesktopReadError("Missing completed Timeline entry for the fixture reply.")
        }
        let session = assistant.current.id
        let previous = assistant.question
        defer { assistant.question = previous }
        let draft = "Fixture follow-up"
        assistant.question = draft
        try await focus(window, before: "AI conversation controls")
        try captureFixture(window, "conversation")
        let stepFrame = try bounds(of: .aiNextStep)
        let composerFrame = try bounds(of: .aiComposer)
        try require(stepFrame.maxY <= composerFrame.minY && stepFrame.minY > (observations[.aiSessions]?.frame.maxY ?? 0),
                    "Next step not visible above the composer: \(stepFrame) vs \(composerFrame)")
        for (button, panel) in [(Element.aiSessions, Element.aiSessionsPanel), (.aiMemory, .aiMemoryPanel)] {
            observations[panel] = nil
            try await wait("AI control \(button)") { observations[button]?.frame.isEmpty == false }
            try require(window.isKeyWindow, "The workbench lost keyboard focus before opening \(panel).")
            try checkControls([button, .aiComposer], in: window)
            try clickButton(button, in: window)
            try await wait("open \(panel)") {
                window.attachedSheet?.isKeyWindow == true && observations[panel]?.frame.isEmpty == false
            }
            guard let sheet = window.attachedSheet,
                  let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                    isARepeat: false, keyCode: 53) else {
                throw DesktopReadError("Cannot send Escape to \(panel).")
            }
            try captureFixture(sheet, String(describing: panel))
            NSApp.sendEvent(escape)
            try await wait("Escape dismisses \(panel)") { window.attachedSheet == nil && window.isKeyWindow }
            try require(assistant.current.id == session && assistant.question == draft && assistant.page == .conversation,
                        "Dismissing \(panel) changed the session, page or draft.")
        }

        // Probes retain their last values after removal. Require fresh content on both page changes.
        observations[.aiTimeline] = nil
        try clickButton(.aiShowTimeline, in: window)
        try await wait("AI Timeline") { observations[.aiTimeline]?.frame.isEmpty == false }
        try captureFixture(window, "timeline")
        observations[.aiConversation] = nil
        observations[.aiNextStep] = nil
        actions[.aiCheck("resources")] = nil
        try clickButton(.aiReturnToChat, in: window)
        try await wait("return to AI conversation") {
            observations[.aiConversation]?.frame.isEmpty == false && observations[.aiNextStep]?.message == "closed"
        }
        try clickButton(.aiNextStep, in: window)
        try await wait("expand read-only checks on demand") {
            observations[.aiNextStep]?.message == "open" && actions[.aiCheck("resources")] != nil
        }
        try captureFixture(window, "next-steps-expanded")
        try require(assistant.current.id == session && assistant.turns.map(\.id) == [turn.id]
                    && assistant.timeline.attempts.map(\.id) == [attempt.id]
                    && assistant.question == draft && assistant.phase == .idle,
                    "Timeline navigation changed the conversation or sent another request.")
        print("PASS native AI sessions, memory, Escape and Timeline round trip with draft and reply retained")
    }

    // Component checks use a detached text view. Only the foreground suite drives keyboard and mouse input.
    private static func verifyLogSelectionMenu() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 120))
        let coordinator = ConsoleTextView.Coordinator()
        textView.delegate = coordinator
        let sample = "api-01 🧪 容器超时"
        let range = (sample as NSString).range(of: "容器超时")
        textView.string = sample
        textView.setSelectedRange(range)
        var selections: [ConsoleTextView.Selection] = []
        coordinator.selectionCommands = [.init(title: LogAction.explain.title, perform: { selections.append($0) })]
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let menu = coordinator.textView(textView, menu: NSMenu(), for: event, at: range.location),
              menu.items.first?.title == LogAction.explain.title else {
            throw DesktopReadError("Missing native log selection menu")
        }
        menu.performActionForItem(at: 0)
        try require(selections.count == 1 && selections.first?.text == "容器超时" && selections.first?.range == range,
                    "Selection command lost Unicode text or its UTF-16 position")
        textView.string = "api-01 🧪 已经更新"
        textView.setSelectedRange(range)
        menu.performActionForItem(at: 0)
        try require(selections.count == 1, "Stale menu submitted a different log selection")
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        let empty = coordinator.textView(textView, menu: NSMenu(), for: event, at: 0)
        try require(empty?.items.isEmpty == true, "Empty log selection exposed a selection command")
        print("PASS AppKit log menu preserves Unicode selection and rejects stale and empty selections")
    }

    // The interactive suite separately exercises native focus, mouse and keyboard input.
    private static func toolbarButton(_ id: String, in window: NSWindow) throws -> NSButton {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == id { return button }
            for child in view.subviews {
                if let match = find(in: child) { return match }
            }
            return nil
        }
        for accessory in window.titlebarAccessoryViewControllers {
            if let button = find(in: accessory.view) { return button }
        }
        throw DesktopReadError("Missing toolbar button \(id)")
    }

    // A closed SwiftUI popover can keep its hosting view alive. Look up controls in the
    // actual window under test, rather than sharing geometry across successive popovers.
    static func historyProbe(_ element: Element, message: String? = nil) -> some View {
        GeometryReader { geometry in
            HistoryMarker(element: element, message: message, area: geometry.frame(in: .global))
        }
    }

    private struct HistoryMarker: NSViewRepresentable {
        final class Marker: NSView {
            var element: Element?
            var message: String?
            var area: CGRect = .zero
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
        let element: Element
        let message: String?
        let area: CGRect
        func makeNSView(context: Context) -> Marker { Marker() }
        func updateNSView(_ view: Marker, context: Context) {
            view.element = element
            view.message = message
            view.area = area
        }
    }

    private static func historyMarker(_ element: Element, in window: NSWindow) -> HistoryMarker.Marker? {
        func find(_ view: NSView?) -> HistoryMarker.Marker? {
            if let marker = view as? HistoryMarker.Marker, marker.element == element { return marker }
            for child in view?.subviews ?? [] {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(window.contentView)
    }

    private static func historyFrame(_ element: Element, in window: NSWindow) throws -> CGRect {
        guard let marker = historyMarker(element, in: window), !marker.area.isEmpty,
              marker.area.minY >= 0, marker.area.maxY <= window.frame.height else {
            throw DesktopReadError("Missing visible history control \(element)")
        }
        return marker.area
    }

    private static func clickHistory(_ element: Element, in window: NSWindow) throws {
        let area = try historyFrame(element, in: window)
        try click(NSPoint(x: area.midX, y: area.midY), in: window)
    }

    private static func openPulseHistory(_ window: NSWindow) async throws -> NSWindow {
        if !NSApp.isActive || !window.isKeyWindow {
            try await focus(window, before: "opening Pulse history")
        }
        try await waitForStableFrame(.pulseHistory, in: window)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        try clickButton(.pulseHistory, in: window)
        var previous: CGRect?
        var panel: NSWindow?
        try await wait("active history window with stable controls") {
            guard let current = NSApp.windows.first(where: {
                $0.isVisible && !before.contains(ObjectIdentifier($0)) && historyMarker(.pulseHistoryAll, in: $0) != nil
            }),
                  let area = try? historyFrame(.pulseHistoryAll, in: current),
                  area.height >= 30, area.width >= 320 else {
                previous = nil
                return false
            }
            let frame = area.offsetBy(dx: current.frame.minX, dy: current.frame.minY)
            defer {
                previous = frame
                panel = current
            }
            return current === panel && frame == previous
        }
        guard let panel else { throw DesktopReadError("Missing active history window") }
        try require(panel.isVisible, "History closed before interaction")
        return panel
    }

    private static func verifyPulseHistory(_ window: NSWindow, workspace: DesktopWorkspace) async throws {
        let assistant = workspace.aiAssistant
        let empty = try await openPulseHistory(window)
        try require(historyMarker(.pulseHistoryAll, in: empty)?.message == "0", "Unexpected conversation in fresh overview")
        try captureFixture(empty, "pulse-empty-history")
        try clickHistory(.pulseHistoryAll, in: empty)
        try await wait("history closes before using the conversation center") { !empty.isVisible }
        try await wait("history opens the conversation center") {
            window.attachedSheet?.identifier?.rawValue == "desktopAIConversationCenter"
        }
        try await wait("conversation center receives keyboard input") { window.attachedSheet?.isKeyWindow == true }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        try await wait("conversation center closed") { window.attachedSheet == nil }
        try await focus(window, before: "return from the conversation center")
        let picker = try await openPulseHistory(window)
        try clickHistory(.pulseHistoryNew, in: picker)
        try await wait("history opens a blank conversation") {
            !picker.isVisible && workspace.isAssistantVisible && assistant.current.phase == .idle && assistant.scope != nil
        }
        let draft = assistant.current
        guard let scope = draft.scope else { throw DesktopReadError("Missing history scope") }
        try require(draft.question.isEmpty && draft.timeline.attempts.isEmpty, "New chat sent or copied the floating draft")
        draft.title = "worker-03 · CPU"
        draft.question = "Check worker-03"
        workspace.hideAssistant()
        try await wait("return to floating draft") { observations[.pulsePreview]?.message == "ready" }

        try require(assistant.create(scope), "Cannot create approval fixture")
        let approval = assistant.current
        approval.title = "api-gateway · CrashLoopBackOff"
        approval.taskPlan = AITaskPlan(question: "Check logs", scope: scope, snapshot: nil, excluded: [])
        try require(assistant.create(scope), "Cannot create reply fixture")
        let reply = assistant.current
        reply.title = "worker-05 · Memory"
        reply.unread = true
        try require(assistant.create(scope), "Cannot create activity fixture")
        let active = assistant.current
        active.title = "control-01 · I/O"
        active.phase = .sending
        try require(assistant.create(scope), "Cannot create hidden fixture")
        assistant.current.archived = true
        assistant.current.unread = true
        try await wait("simultaneous approval, unread and active reminders") {
            guard let help = observations[.pulseHistory]?.message else { return false }
            return help.contains(studioText("待确认会话 \(1)")) && help.contains(studioText("未读会话 \(1)"))
                && help.contains(studioText("分析中 \(1)"))
        }
        try captureFixture(window, "pulse-approval", region: .pulseComposer)
        let history = try await openPulseHistory(window)
        try require(historyMarker(.pulseHistoryAll, in: history)?.message == "4", "Hidden session included in Pulse history")
        for item in [approval, active, reply, draft] {
            try require(try historyFrame(.pulseResume(item.id), in: history).height >= 40, "Clipped history row")
        }
        try require(try historyFrame(.pulseResume(approval.id), in: history).minY < historyFrame(.pulseResume(active.id), in: history).minY,
                    "Approval should be above running work")
        try captureFixture(history, "pulse-history")
        try clickHistory(.pulseResume(draft.id), in: history)
        try await wait("resume the exact draft") {
            !history.isVisible && workspace.isAssistantVisible && assistant.current === draft && assistant.question == "Check worker-03"
        }
        active.phase = .idle
        approval.taskPlan = nil
        workspace.hideAssistant()
        try await wait("unread badge without approval") {
            observations[.pulseHistory]?.message == studioText("会话历史") + " · " + studioText("未读会话 \(1)")
        }
        try captureFixture(window, "pulse-unread", region: .pulseComposer)
        let unread = try await openPulseHistory(window)
        try clickHistory(.pulseResume(reply.id), in: unread)
        try await wait("only the selected unread session clears") {
            !unread.isVisible && workspace.isAssistantVisible && assistant.current === reply && !reply.unread
        }
        workspace.hideAssistant()
        try await wait("history dismissal retains the original question") {
            observations[.pulseHistory]?.message == studioText("会话历史") && observations[.pulsePreview]?.message == "ready"
        }
        try require(assistant.create(scope), "Cannot create review fixture")
        let review = assistant.current
        review.verification.opened(.init(turnID: UUID(), kind: .nextStep, index: 0), check: .events,
                                   revision: 1, capturedAt: Date())
        try await wait("open check reminder") {
            observations[.pulseHistory]?.message?.contains(studioText("待核验会话 \(1)")) == true
        }
        try await exerciseHistoryScrolling(window, assistant: assistant, review: review, reply: reply)
        try await waitForStableFrame(.pulsePreview, in: window)
    }

    private static func exerciseHistoryScrolling(_ window: NSWindow, assistant: DesktopAIAssistant,
                                                 review: AIConversationSession, reply: AIConversationSession) async throws {
        func list(in view: NSView?) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view?.subviews ?? [] {
                if let found = list(in: child) { return found }
            }
            return nil
        }

        // SwiftUI's documentView need not implement optional NSStandardKeyBindingResponding
        // commands. Route keys through AppKit and send wheel input only to this fixture's scroll view.
        func key(_ code: UInt16, text: String, in panel: NSWindow) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero,
                    modifierFlags: code == 53 ? [] : [.function], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code) else { throw DesktopReadError("Missing history key event") }
                NSApp.sendEvent(event)
            }
        }

        func wheel(_ pixels: Int32, in scroll: NSScrollView) throws {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: pixels, wheel2: 0, wheel3: 0),
                  let event = NSEvent(cgEvent: cg) else { throw DesktopReadError("Missing history wheel event") }
            scroll.scrollWheel(with: event)
        }

        let stress = ProcessInfo.processInfo.environment["LEODECK_TEST_PULSE_STRESS"] == "1"
        let rounds = stress ? 10 : 2
        var round = 0
        var interruptions = 0
        while round < rounds {
            let panel = try await openPulseHistory(window)
            try require(historyMarker(.pulseHistoryAll, in: panel)?.message == "5", "Fifth conversation was dropped")
            guard let scroll = list(in: panel.contentView), let document = scroll.documentView else {
                throw DesktopReadError("Missing history scroll view")
            }
            try require(document.bounds.height > scroll.contentSize.height, "Long history must scroll")
            try wheel(-96, in: scroll)
            try await wait("wheel to last conversation") {
                abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) < 1
            }
            if stress && round == rounds - 1 {
                // Stay open beyond two 15-second relative-time refreshes and the original fault interval.
                let deadline = ContinuousClock.now + .seconds(32)
                while .now < deadline && NSApp.isActive && panel.isKeyWindow && panel.isVisible {
                    try await Task.sleep(for: .milliseconds(200))
                }
                if !NSApp.isActive && interruptions < 2 {
                    // A transient popover closes on deactivation. Do not send keys to a stale
                    // window or count the interrupted cycle towards the dwell-time check.
                    interruptions += 1
                    print("History interrupted by app deactivation, repeating cycle \(round + 1)")
                    try await wait("dismiss history on deactivation") { !panel.isVisible }
                    try require(assistant.current === review && observations[.pulsePreview]?.message == "ready",
                                "App deactivation changed the draft")
                    continue
                }
                try require(panel.isKeyWindow && panel.isVisible && NSApp.isActive && .now >= deadline,
                            "History lost focus before End (active=\(NSApp.isActive), key=\(panel.isKeyWindow), visible=\(panel.isVisible), remaining=\(ContinuousClock.now.duration(to: deadline)))")
            }
            try wheel(96, in: scroll)
            try await wait("wheel back to first conversation") {
                abs(scroll.documentVisibleRect.minY - document.bounds.minY) < 1
            }
            try key(119, text: "\u{f72b}", in: panel) // End
            try require(panel.isKeyWindow && panel.isVisible,
                        "History lost focus after End on round \(round) (active=\(NSApp.isActive), visible=\(panel.isVisible))")
            if round % 2 == 0 {
                reply.archived = true
                try await wait("shrink history while open, round \(round)") {
                    historyMarker(.pulseHistoryAll, in: panel)?.message == "4" && historyMarker(.pulseResume(reply.id), in: panel) == nil &&
                        document.bounds.height <= scroll.contentSize.height
                }
                reply.archived = false
                try await wait("restore scrollable history, round \(round)") {
                    historyMarker(.pulseHistoryAll, in: panel)?.message == "5" && historyMarker(.pulseResume(reply.id), in: panel) != nil &&
                        document.bounds.height > scroll.contentSize.height
                }
            }
            try require(panel.isKeyWindow, "History lost keyboard focus on round \(round)")
            try key(53, text: "\u{1b}", in: panel)
            try await wait("Escape dismisses history on round \(round)") {
                !panel.isVisible && window.isKeyWindow && observations[.pulseHistory] != nil
            }
            try require(assistant.current === review && observations[.pulsePreview]?.message == "ready",
                        "Escape changed the selected conversation or the overview draft")
            round += 1
        }
        print("PASS Pulse history: \(rounds) wheel, End, live list and Escape cycles")
    }

    private static func verifyPulse(_ window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        model.setTheme(StudioLanguage.preference.resolved() == .english ? .light : .dark)
        let fixture = model.files.directory.appendingPathComponent("pulse-fixture")
        try Data().write(to: fixture)
        try await prepareConnection(workspace: workspace, model: model)
        window.setContentSize(NSSize(width: 1280, height: 910))
        window.center()
        workspace.openPulse()
        try await wait("Pulse cards and metrics") { observations[.pulseNode("worker-02")]?.message == "sample" }
        try await wait("grouped node and Pod") { observations[.pulseIssue("worker-03")]?.message == "1" }
        func verifyComposer() throws {
            let viewport = try bounds(of: .pulseViewport)
            let scroll = try bounds(of: .pulseScroll)
            let bar = try bounds(of: .pulseComposer)
            try require(abs(scroll.maxY - viewport.maxY) < 1 && bar.width <= 440,
                        "Pulse composer should float over a full-height scroll view")
            try require(viewport.insetBy(dx: -1, dy: -1).contains(bar) && abs(viewport.midX - bar.midX) < 2 &&
                        viewport.maxY - bar.maxY < 12, "Pulse composer not anchored at bottom center: \(bar) in \(viewport)")
        }
        try await waitForStableFrame(.pulseComposer, in: window)
        try verifyComposer()
        let cards = try ["worker-03", "worker-05", "worker-02", "control-01"].map { try bounds(of: .pulseNode($0)) }
        try require(cards.prefix(3).allSatisfy { abs($0.minY - cards[0].minY) < 1 } &&
                    cards[1].minX > cards[0].maxX && cards[2].minX > cards[1].maxX && cards[3].minY > cards[0].maxY,
                    "Expected three separate node cards per row in a wide overview")
        try captureFixture(window, "pulse-nodes")
        try captureFixture(window, "pulse-capacity", region: .pulseCapacity)
        let control = Element.pulseHostDetails("control-01")
        let controlImage = studioText("控制平面") + "|Ubuntu 24.04.2 LTS|"
        try require(observations[control]?.message == controlImage + "—", "Boot time must be absent without host metrics")
        try invokeInspectorAction(.pulseHostSource, in: window)
        let boot = Date(timeIntervalSince1970: 1735732800).ISO8601Format()
        try await wait("node role, OS image and measured boot time") { observations[control]?.message == controlImage + boot }
        try await wait("kubelet counter delta excludes Pods", timeout: .seconds(20)) {
            observations[.pulseThroughput("control-01")]?.message == "2.0"
        }
        try require(observations[.pulseThroughput("worker-04")]?.message == "—" &&
                    observations[.pulseHostDetails("worker-04")]?.message?.hasSuffix("|—") == false,
                    "No counters should still allow host boot time")
        try require(observations[.pulseHostDetails("worker-03")]?.message == studioText("工作节点") + "|Rocky Linux 9.5|—",
                    "Missing boot sample must not use the creation time")
        try await waitForStableFrame(.pulseNode("control-01"), in: window)
        let first = try bounds(of: .pulseNode("worker-03"))
        let third = try bounds(of: .pulseNode("worker-02"))
        let last = try bounds(of: .pulseNode("worker-04"))
        try require(abs(first.minY - third.minY) < 1 && third.minX > first.maxX && abs(last.height - first.height) < 1,
                    "Host metadata should keep three columns with uniform card height")
        try captureFixture(window, "pulse-hosts")
        try captureFixture(window, "pulse-card", region: .pulseNode("control-01"))
        try invokeInspectorAction(.pulseFallback, in: window)
        try await wait("manual switch to Prometheus") { observations[.pulseThroughput("control-01")]?.message == "1.5" }
        try clickButton(.pulseNode("worker-03"), in: window)
        try await wait("Pulse compare node") { observations[.pulseInspector]?.message == "worker-03" }
        try await wait("event for the selected node's Pod") { observations[.pulseEvent("api-03.unhealthy")] != nil }
        try captureFixture(window, "pulse-compare")
        try clickButton(.pulseNode("worker-02"), in: window)
        try await wait("change selected node") { observations[.pulseInspector]?.message == "worker-02" }
        try clickButton(.pulseBack, in: window)
        try await wait("return to overview") { observations[.pulseRackSlot("worker-05")] != nil }
        try clickButton(.pulseRackSlot("worker-05"), in: window)
        try await wait("open node from resource panel") { observations[.pulseInspector]?.message == "worker-05" }
        try clickButton(.pulseBack, in: window)
        try await wait("return from resource panel") { observations[.pulseNode("worker-02")]?.message == "sample" }
        try Data("extended".utf8).write(to: fixture, options: .atomic)
        workspace.refresh()
        try await waitForStableFrame(.pulseRackNext, in: window)
        try clickButton(.pulseRackNext, in: window)
        let longName = "worker-production-eu-central-1-pool-007"
        try await wait("second rack page with long name") {
            observations[.pulseRackSlot(longName)]?.message?.hasPrefix(longName) == true
        }
        try captureFixture(window, "pulse-rack-page", region: .pulseCapacity)
        try clickButton(.pulseRackSlot(longName), in: window)
        try await wait("long rack name opens correct node") {
            observations[.pulseInspector]?.message == longName && observations[.pulseRackSlot(longName)] == nil
        }
        try clickButton(.pulseBack, in: window)
        try await wait("rack page retained after comparison") { observations[.pulseRackSlot(longName)] != nil }
        try clickButton(.pulseRackPrevious, in: window)
        try await wait("previous rack page") {
            observations[.pulseRackSlot("control-01")] != nil && observations[.pulseRackSlot(longName)] == nil
        }
        try clickButton(.pulseRackNext, in: window)
        try await wait("second rack page before shrink") { observations[.pulseRackSlot(longName)] != nil }
        try Data().write(to: fixture, options: .atomic)
        workspace.refresh()
        try await wait("rack clamps to the remaining page") {
            observations[.pulseRackNext] == nil && observations[.pulseRackSlot("worker-05")] != nil
        }
        print("PASS Rack pagination, long name selection, return and inventory shrink")
        // Exercise the tightest side-by-side layout before the two panels stack.
        // The stacked panel fills the grid. Its width excludes both the collapsed sidebar
        // and the space reserved by non-overlay scroll bars on some Macs.
        window.setContentSize(NSSize(width: 690, height: 780))
        try await wait("stacked overview") { (observations[.pulseViewport]?.frame.width ?? 1000) < 694 }
        try await waitForStableFrame(.pulseViewport, in: window)
        try await waitForStableFrame(.pulseCapacity, in: window)
        let chrome = window.contentLayoutRect.width - (try bounds(of: .pulseCapacity)).width
        window.setContentSize(NSSize(width: chrome + 698, height: 780))
        try await wait("two overview panels") {
            guard let width = observations[.pulseCapacity]?.frame.width else { return false }
            return (341..<370).contains(width)
        }
        try await waitForStableFrame(.pulseCapacity, in: window)
        let capacity = try bounds(of: .pulseCapacity)
        let rack = try bounds(of: .pulseRackSlot("control-01"))
        try captureFixture(window, "pulse-split", region: .pulseCapacity)
        try require(capacity.width < 370 && capacity.contains(rack) && capacity.maxX - rack.maxX >= 145,
                    "Rack crowds node meters at the split breakpoint: \(rack) in \(capacity)")
        window.setContentSize(NSSize(width: 690, height: 570))
        try await Task.sleep(for: .milliseconds(350))
        try verifyComposer()
        try captureFixture(window, "pulse-narrow")
        try clickButton(.pulseIssue("worker-03"), in: window)
        try await wait("narrow comparison") { observations[.pulseInspector]?.message == "worker-03" }
        observations[.pulseQuestion] = nil
        try clickButton(.pulseBack, in: window)
        try await waitForStableFrame(.pulseQuestion, in: window)
        try clickButton(.pulseQuestion, in: window)
        try await wait("Pulse question field focus") { window.firstResponder is NSTextView }
        guard let editor = window.firstResponder as? NSTextView else { throw DesktopReadError("Missing question editor") }
        editor.insertText("Review cluster health", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("Pulse question ready to preview") { observations[.pulsePreview]?.message == "ready" }
        try captureFixture(window, "pulse-question", region: .pulseComposer)
        try await verifyPulseHistory(window, workspace: workspace)
        try verifyComposer()
        try clickButton(.pulsePreview, in: window)
        try await wait("overview question opens as a draft") {
            workspace.isAssistantVisible && workspace.aiAssistant.question == "Review cluster health"
        }
        try require(workspace.aiAssistant.current.timeline.attempts.isEmpty, "Pulse auto-sent an AI draft")
        print("PASS Pulse rack, cards, issues, floating composer, history, reminders, resume and unsent AI draft")
    }

    private static func verifyNamespaceGroups(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
        guard let scope = workspace.connection?.environmentScope else { throw DesktopReadError("Missing context") }
        let group = DesktopNamespaceGroup(name: "Checkout", color: .blue, members: ["qa", "ops"])
        let other = DesktopNamespaceGroup(name: "Platform", color: .purple, members: ["ops", "monitoring"])
        try require(model.saveContextSettings(displayName: nil, readOnly: nil,
            namespaceGrouping: .init(groups: [group, other], defaultScope: .group(group.id)),
            namespaceChanges: ["qa": .init(displayName: "QA", includeInSettings: true),
                               "ops": .init(includeInSettings: true), "monitoring": .init(includeInSettings: true)],
            for: scope), "Could not configure namespace groups")
        workspace.synchronize(with: model)
        try require(workspace.selectNamespaceGroup(group.id, member: "qa"), "Cannot focus group member")
        let back = try toolbarButton("desktopNamespaceReturnToGroup", in: window)
        try await wait("return to namespace group button") { !back.isHidden && back.frame.width > 0 }
        back.performClick(nil)
        try await wait("whole namespace group") {
            workspace.namespace == .configured(["ops", "qa"]) && workspace.rows.count == 5 && back.isHidden
        }
        let button = try toolbarButton("desktopNamespace", in: window)
        try require(button.accessibilityValue() as? String == group.title, "Missing group label")
        func openPicker() async throws -> NSWindow {
            // A different foreground app dismisses transient popovers. Only retry that
            // interruption, never a missing first responder in an active app.
            for attempt in 0..<3 {
                try await focus(window, before: "open namespace picker")
                observations[.namespaceQuery] = nil
                actions[.namespaceManage] = nil
                try toolbarButton("desktopNamespace", in: window).performClick(nil)
                try await wait("namespace picker search field") { observations[.namespaceQuery] != nil }
                try await wait("namespace picker settings link") { actions[.namespaceManage] != nil }
                guard let popover = NSApp.windows.first(where: {
                    $0.isVisible && $0 !== window && $0.frame.width >= 350 && $0.frame.width < 400 && $0.frame.height > 160
                }) else {
                    if !NSApp.isActive && attempt < 2 { continue }
                    throw DesktopReadError("Missing namespace picker")
                }
                try await waitForStableFrame(.namespaceManage, in: popover)
                try await wait("keyboard focus on namespace picker") {
                    !NSApp.isActive || (popover.isKeyWindow && popover.firstResponder is NSTextView)
                }
                if NSApp.isActive { return popover }
                try await wait("dismiss transient namespace picker after deactivation") { !popover.isVisible }
            }
            throw DesktopReadError("Test app repeatedly lost foreground while opening the namespace picker")
        }
        func press(_ code: UInt16, _ text: String, in popover: NSWindow) throws {
            let flags: NSEvent.ModifierFlags = code == 36 ? [] : [.function, .numericPad]
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popover.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            else { throw DesktopReadError("Could not send namespace picker key") }
            NSApp.sendEvent(event)
        }
        workspace.selection = workspace.rows.first(where: { $0.namespace == "qa" })?.id
        try require(workspace.selection != nil && window.title.contains(group.title), "Missing group title or test selection")
        let picker = try await openPicker()
        try captureFixture(picker, "namespace-picker")
        (picker.firstResponder as? NSTextView)?.insertText("ops", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("highlight the matching member") { observations[.namespaceQuery]?.message == "ops" }
        try press(125, "\u{f701}", in: picker)
        try await wait("down key selects related group") { observations[.namespaceQuery]?.message == group.name }
        try press(126, "\u{f700}", in: picker)
        try await wait("up key selects shared member") { observations[.namespaceQuery]?.message == "ops" }
        try captureFixture(picker, "namespace-search")
        try press(36, "\r", in: picker)
        try await wait("search preserves group") {
            !picker.isVisible && workspace.namespace == .named("ops") && workspace.activeNamespaceGroup == group && !back.isHidden
        }
        try require(workspace.selectedRow?.namespace != "qa" && window.title.contains("Checkout › ops"),
                    "Switching to a member left the old selection or window title visible")
        try await focus(window, before: "return from namespace search")
        back.performClick(nil)
        try await wait("return from search") { workspace.namespace.isAggregate && back.isHidden }
        _ = try await openPicker()
        actions[.namespaceManage]?()
        try await wait("group settings") { observations[.namespaceUse]?.message == group.name }
        guard let settings = NSApp.windows.first(where: { $0.windowController is StudioSettingsWindowController }) else {
            throw DesktopReadError("Expected environment settings window")
        }
        try await focus(settings, before: "use namespace group")
        let original = settings.frame
        defer { settings.setFrame(original, display: true) }
        settings.setContentSize(NSSize(width: 660, height: 690))
        try await waitForStableFrame(.namespaceUse, in: settings)
        try captureFixture(settings, "namespace-settings-compact")
        settings.setContentSize(NSSize(width: 944, height: 790))
        try await waitForStableFrame(.namespaceMember("ops"), in: settings)
        try captureFixture(settings, "namespace-settings")
        try await enter("mon", in: .namespaceMemberSearch, sheet: settings)
        try await waitForStableFrame(.namespaceMatches, in: settings)
        try captureFixture(settings, "namespace-settings-search")
        try clickButton(.namespaceMatches, in: settings)
        try await wait("select matching members") { observations[.namespaceMember("monitoring")]?.message == "in" }
        try await waitForStableFrame(.namespaceMatches, in: settings)
        try clickButton(.namespaceMatches, in: settings)
        try await wait("deselect only matched members") { observations[.namespaceMember("monitoring")]?.message == "out" }
        // Filtered-out rows can leave a previous frame in the probe cache.
        observations[.namespaceMember("qa")] = nil
        observations[.namespaceMember("ops")] = nil
        try await enter("", in: .namespaceMemberSearch, sheet: settings)
        try await waitForStableFrame(.namespaceMember("ops"), in: settings)
        try require(observations[.namespaceMember("qa")]?.message == "in", "Bulk selection lost hidden members")
        let member = try bounds(of: .namespaceMember("ops"))
        try click(NSPoint(x: member.minX + 15, y: member.midY), in: settings)
        try await wait("remove a member in the settings draft") { observations[.namespaceMember("ops")]?.message == "out" }
        try require(workspace.activeNamespaceGroup == group, "Draft unexpectedly changed live selection")
        try require(workspace.setNamespace(.named("ops")), "Cannot switch to a single namespace")
        try await focus(settings, before: "save group membership")
        try await waitForStableFrame(.namespaceUse, in: settings)
        try clickButton(.namespaceUse, in: settings)
        try await wait("settings persists group membership") {
            model.preferences.contextSettings?[scope]?.namespaceGrouping?.group(group.id)?.members == ["qa"]
        }
        try await wait("selection applied to originating workspace") {
            workspace.activeNamespaceGroup?.id == group.id && workspace.namespace == .configured(["qa"])
        }
        try await wait("original window key after Save and Use") { window.isKeyWindow }
        try require(workspace.selectNamespaceGroup(group.id, member: "qa"), "Cannot start with a selected member")
        _ = try await openPicker()
        actions[.namespaceNew]?()
        try await wait("new group editor") { settings.isKeyWindow && observations[.namespaceName]?.message == "" }
        try await waitForStableFrame(.namespaceName, in: settings)
        try require(observations[.namespaceMember("qa")]?.message == "in", "New group should include the focused namespace")
        try await enter("Release", in: .namespaceName, sheet: settings)
        try await wait("new group name") { observations[.namespaceUse]?.message == "Release" }
        try await waitForStableFrame(.namespaceMember("ops"), in: settings)
        let ops = try bounds(of: .namespaceMember("ops"))
        try click(NSPoint(x: ops.minX + 15, y: ops.midY), in: settings)
        try await wait("new group second member") { observations[.namespaceMember("ops")]?.message == "in" }
        try await focus(settings, before: "save and use new group")
        try await waitForStableFrame(.namespaceUse, in: settings)
        try clickButton(.namespaceUse, in: settings)
        try await wait("new group is applied without replacing the default") {
            window.isKeyWindow && workspace.activeNamespaceGroup?.name == "Release"
                && workspace.namespace == .configured(["ops", "qa"]) && workspace.namespaceGrouping.defaultScope == .group(group.id)
        }
        try await verifyNamespacePodSelection(window, workspace: workspace, fixture: model.files.directory)
        print("PASS create a group from the current member without replacing the default")
        print("PASS namespace keyboard search, shared member return, Settings deep link, filtered selection and workspace handoff")
    }

    private static func verifyNamespacePodSelection(_ window: NSWindow, workspace: DesktopWorkspace, fixture: URL) async throws {
        guard let group = workspace.activeNamespaceGroup else { throw DesktopReadError("No active namespace group") }
        let aggregate = DesktopNamespace.configured(["ops", "qa"])
        let qa = "desktop-qa-Pod-api-02"
        let ops = "desktop-ops-Pod-api-02"
        let qaIDs = Set(["api-01", "api-02", "api-03", "api-02-worker"].map { "desktop-qa-Pod-" + $0 })
        let replacement = ops + "-replacement"
        let flag = fixture.appendingPathComponent("recreate-ops-pod")
        defer { try? FileManager.default.removeItem(at: flag) }
        window.setContentSize(NSSize(width: 1140, height: 730))
        try await focus(window, before: "namespace Pod selection")
        workspace.panes.showingInspector = true

        // Read actual native rows, excluding SwiftUI section headers and other tables.
        func podTable(_ view: NSView?) -> (NSTableView, [Int: String])? {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let table = view as? NSTableView {
                var ids: [Int: String] = [:]
                for index in 0..<table.numberOfRows {
                    if let row = table.rowView(atRow: index, makeIfNecessary: false) {
                        ids[index] = DesktopResourceRowIdentity.rowID(in: row)
                    }
                }
                if !ids.isEmpty { return (table, ids) }
            }
            for child in view.subviews {
                if let result = podTable(child) { return result }
            }
            return nil
        }
        func verify(_ scope: DesktopNamespace, _ ids: Set<String>, selected: String?, line: Int = #line) async throws {
            do {
                try await wait("Pod rows and inspector for \(scope), selection \(selected ?? "none") at \(line)") {
                    guard workspace.namespace == scope, workspace.request?.namespace == scope,
                          workspace.filledRequest == workspace.request, !workspace.loading, workspace.listError == nil,
                          Set(workspace.rows.map(\.id)) == ids, workspace.selection == selected,
                          workspace.inspectedRow?.id == selected,
                          let (table, visible) = podTable(window.contentView) else { return false }
                    return visible.count == ids.count && Set(visible.values) == ids &&
                        table.numberOfSelectedRows == (selected == nil ? 0 : 1) && visible[table.selectedRow] == selected
                }
            } catch {
                try? captureFixture(window, "namespace-pod-failure", toolbar: true, topHeight: 680)
                let native = podTable(window.contentView)
                let current = native.flatMap { $0.1[$0.0.selectedRow] } ?? "none"
                throw DesktopReadError("\(error.localizedDescription) key=\(window.isKeyWindow), scope=\(workspace.namespace), rows=\(workspace.rows.map(\.id)), selected=\(workspace.selection ?? "none"), inspector=\(workspace.inspectedRow?.id ?? "none"), native=\(current)")
            }
        }
        func clickPod(_ id: String) async throws {
            try await focus(window, before: "click Pod \(id)")
            var previous: NSRect?
            try await wait("stable, visible Pod row \(id)") {
                guard let (table, ids) = podTable(window.contentView), let index = ids.first(where: { $0.value == id })?.key
                else { return false }
                let rect = table.convert(table.rect(ofRow: index), to: nil)
                let hit = window.contentView?.superview?.hitTest(NSPoint(x: rect.midX, y: rect.midY))
                defer { previous = rect }
                return rect == previous && (hit === table || hit?.isDescendant(of: table) == true)
            }
            guard let rect = previous else { throw DesktopReadError("Missing Pod row \(id)") }
            try click(NSPoint(x: rect.midX, y: window.frame.height - rect.midY), in: window)
        }
        try await wait("group list ready") { workspace.filledRequest == workspace.request && workspace.rows.count == 5 }
        try await verify(aggregate, qaIDs.union([ops]), selected: workspace.selection)
        try await clickPod(qa)
        try await verify(aggregate, qaIDs.union([ops]), selected: qa)
        try require(workspace.setNamespace(.named("ops")) && workspace.activeNamespaceGroup == nil, "Standalone ops")
        try await verify(.named("ops"), [ops], selected: nil)
        try await clickPod(ops)
        try await verify(.named("ops"), [ops], selected: ops)
        try require(workspace.selectNamespaceGroup(group.id), "Return to selected group")
        try await verify(aggregate, qaIDs.union([ops]), selected: qa)
        try captureFixture(window, "namespace-pods-group", toolbar: true, topHeight: 680)
        try require(workspace.selectNamespaceGroup(group.id, member: "ops"), "Focus ops")
        try await verify(.named("ops"), [ops], selected: ops)
        try captureFixture(window, "namespace-pods-member", toolbar: true, topHeight: 680)
        let before = workspace.updatedAt
        workspace.refresh()
        try await wait("forced Pod refresh") { workspace.updatedAt != before && !workspace.loading }
        try await verify(.named("ops"), [ops], selected: ops)
        try Data().write(to: flag)
        workspace.refresh()
        try await verify(.named("ops"), [replacement], selected: nil)
        try toolbarButton("desktopNamespaceReturnToGroup", in: window).performClick(nil)
        try await verify(aggregate, qaIDs.union([replacement]), selected: qa)
        // Let an actual group read complete after we have changed to a single namespace.
        guard let request = workspace.request else { throw DesktopReadError("Missing group request") }
        let gate = fixture.appendingPathComponent("hold-qa-pods")
        let started = fixture.appendingPathComponent("qa-pods-started")
        try Data().write(to: gate)
        let pending = Task { await workspace.load(request, revision: workspace.revision) }
        defer {
            pending.cancel()
            try? FileManager.default.removeItem(at: gate)
            try? FileManager.default.removeItem(at: started)
        }
        try await wait("group read in progress") { FileManager.default.fileExists(atPath: started.path) }
        try require(workspace.setNamespace(.named("ops")), "Return to standalone ops")
        try await verify(.named("ops"), [replacement], selected: nil)
        try await clickPod(replacement)
        try await verify(.named("ops"), [replacement], selected: replacement)
        try require(!pending.isCancelled && workspace.namespace == .named("ops"), "Lost single scope")
        let refreshed = workspace.updatedAt
        try FileManager.default.removeItem(at: gate)
        await pending.value
        try require(workspace.updatedAt == refreshed, "Late group read overwrote the single namespace list")
        try await verify(.named("ops"), [replacement], selected: replacement)
        try require(workspace.selectNamespaceGroup(group.id), "Return to group after a delayed read")
        try await verify(aggregate, qaIDs.union([replacement]), selected: qa)
        print("PASS late group refresh preserves the current namespace, selection and inspector")
        print("PASS native Pod rows, independent selections, inspector, refresh and same-name UID replacement")
    }

    private static func verifyResourceSidebar(_ workspace: DesktopWorkspace, _ model: WorkbenchModel) throws {
        let suite = "sidebar-review-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Missing sidebar fixture defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let features = DesktopBetaPreferences(defaults: defaults)
        for feature in [DesktopBetaFeature.cluster, .rbac, .tools] { features.setEnabled(true, for: feature) }
        let preview = DesktopWorkspace(maintenance: workspace.maintenance, betaPreferences: features)
        let sidebar = DesktopResourceSidebar(workspace: preview, workbench: model, openQuickCommands: {})
        let english = StudioLanguage.preference.resolved() == .english
        let cases: [(String, String, [String])] = [
            ("desktopOpenPulse", english ? "Overview" : "概览", ["Home", "集群概览", "Cluster Overview"]),
            ("desktopResourceBatch", "Jobs & CronJobs", ["批处理", "Batch Workloads", "jobs", "cronjobs", "cj"]),
            ("desktopResource-nodes", english ? "Nodes" : "节点", ["节点", "Node", "no"]),
            ("desktopResource-namespaces", english ? "Namespaces" : "命名空间", ["命名空间", "Namespace", "ns"]),
            ("desktopResource-horizontalpodautoscalers", "HPA", ["自动伸缩", "Autoscaling", "hpa", "horizontalpodautoscaler"]),
            ("desktopCommandHistory", english ? "Command History" : "命令历史", ["命令记录", "命令执行记录", "Command History"]),
            ("desktopOpenQuickCommands", english ? "Quick Actions" : "快捷操作", ["快操作", "Quick Commands", "Quick Actions"]),
            ("desktopOpenSnapshots", english ? "Snapshots" : "快照", ["资源快照", "Resource Snapshots"]),
            ("desktopResourceCatalog", english ? "Custom Resources" : "自定义资源", ["CRD", "浏览 API 资源", "Browse API Resources"])
        ]
        for (id, title, aliases) in cases {
            for query in aliases + [title] {
                try require(sidebar.catalogTitles(matching: query)[id] == title, "Missing sidebar match for \(query) → \(title)")
            }
        }
        let projectID = DesktopBetaPreferences.projectID
        try require(sidebar.catalogTitles(matching: "YAML")[projectID] == nil, "Project leaked through Beta gate")
        features.setEnabled(false, for: .tools)
        features.setEnabled(true, for: .projects)
        let offline = DesktopWorkspace(maintenance: workspace.maintenance, betaPreferences: features)
        let projectSidebar = DesktopResourceSidebar(workspace: offline, workbench: model, openQuickCommands: {})
        for term in ["YAML", "YML", "Kustomize", "项目", "IDE"] {
            try require(projectSidebar.catalogTitles(matching: term)[projectID] == studioText("YAML 项目"),
                        "Missing offline project alias \(term)")
        }
        features.setEnabled(false, for: .projects)
        features.setEnabled(true, for: .tools)
        print("PASS localized sidebar names, offline project Beta and legacy search aliases")
        guard ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"]?.isEmpty == false else { return }
        preview.panes.sidebarHasRoom = true
        for dark in [false, true] {
            preview.setKind(dark ? .services : .clusterrolebindings)
            let frame = NSRect(x: 0, y: 0, width: DesktopResourceSidebar.expandedWidth, height: 1050)
            let panel = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.contentView = NSHostingView(rootView: sidebar.defaultAppStorage(defaults))
            panel.contentView?.layoutSubtreeIfNeeded()
            try captureFixture(panel, dark ? "sidebar-dark" : "sidebar-light")
        }
        preview.showSessions(.activity)
        for width: CGFloat in [780, 490, 320] {
            let frame = NSRect(x: 0, y: 0, width: width, height: 260)
            let panel = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: width == 320 ? .accessibilityHighContrastAqua : width == 490 ? .darkAqua : .aqua)
            let pane = DesktopSessionPane(workspace: preview, workbench: model, maintenance: preview.maintenance)
            panel.contentView = NSHostingView(rootView: pane)
            panel.contentView?.layoutSubtreeIfNeeded()
            try captureFixture(panel, "console-\(Int(width))", topHeight: 38)
        }
    }

    private static func verifyToolbar(_ window: NSWindow, _ workspace: DesktopWorkspace, _ model: WorkbenchModel) async throws {
        guard let split = window.contentViewController?.children.compactMap({ $0 as? NSSplitViewController }).first,
              let item = split.splitViewItems.first else { throw DesktopReadError("Missing workspace sidebar") }
        func verifySidebar(width: CGFloat) async throws {
            try await wait("sidebar width \(width)") { split.splitView.arrangedSubviews.first?.frame.width == width }
            if #available(macOS 27, *) {
                try require(item.behavior == .sidebar, "The workspace must retain the native sidebar on macOS 27+")
            } else {
                guard item.behavior == .default, let background = item.viewController.view as? NSVisualEffectView,
                      background.material == .sidebar else { throw DesktopReadError("Missing flush sidebar material") }
                let frame = background.convert(background.bounds, to: split.splitView)
                try require(frame.minX == 0 && frame.minY == 0 && frame.width == width && frame.height == split.splitView.bounds.height
                            && item.viewController.children.first?.view.frame == background.bounds,
                            "The sidebar and its content must fill the leading pane: \(frame)")
            }
        }
        let sidebar = try toolbarButton("desktopToggleSidebarLabels", in: window)
        let console = try toolbarButton("desktopSessionsToggle", in: window)
        let context = try toolbarButton("desktopContext", in: window)
        let finder = try toolbarButton("desktopResourceFinderButton", in: window)
        let assistant = try toolbarButton("desktopAssistantToggle", in: window)
        try await wait("wide toolbar") { sidebar.isEnabled && workspace.showsSidebarLabels && finder.frame.width > 0 }
        try await verifySidebar(width: DesktopResourceSidebar.expandedWidth)
        let original = sidebar.convert(sidebar.bounds, to: nil)
        let scope = context.convert(context.bounds, to: nil)
        try require(original.width > 0 && original.maxX <= scope.minX && abs(original.midY - scope.midY) <= 1,
                    "Sidebar toggle must precede the environment controls: \(original), \(scope)")
        try require(assistant.frame.width == finder.frame.width && assistant.accessibilityLabel() == studioText("AI 助手"),
                    "AI toolbar icon lost its compact width or accessibility label")
        sidebar.performClick(nil)
        try await wait("collapse sidebar labels") { !workspace.showsSidebarLabels && workspace.panes.showingSidebar }
        try await verifySidebar(width: DesktopResourceSidebar.width)
        try require(sidebar.convert(sidebar.bounds, to: nil) == original, "Sidebar toggle moved when collapsed")
        sidebar.performClick(nil)
        try await wait("restore sidebar labels") { workspace.showsSidebarLabels }
        try await verifySidebar(width: DesktopResourceSidebar.expandedWidth)
        let initiallyVisible = workspace.isConsoleVisible
        for visible in [!initiallyVisible, initiallyVisible] {
            console.performClick(nil)
            try await wait("console toggle and localized toolbar help") {
                workspace.isConsoleVisible == visible &&
                    console.toolTip == (visible ? studioText("隐藏控制台") : studioText("显示控制台"))
            }
        }
        try require(finder.toolTip == studioText("查找资源… ⌘K"), "Resource search shortcut hint changed")
        let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        let assistantKey = DesktopWindowController.assistantShortcut(for: model.desktopSearchShortcut).lowercased()
        for (title, key) in [(studioText("查找资源…"), "k"), (studioText("刷新资源"), "r"),
                             (studioText("打开本地终端"), "t"), (studioText("切换 AI 助手"), assistantKey)] {
            let modifiers: NSEvent.ModifierFlags = key == "k" || key == "r" ? .command : [.command, .shift]
            try require(items.contains { $0.title == title && $0.keyEquivalent.lowercased() == key && $0.keyEquivalentModifierMask == modifiers },
                        "Unexpected shortcut for \(title)")
        }
        try require(NSImage(systemSymbolName: QuickAction.sessions.decoration.icon, accessibilityDescription: nil) != nil,
                    "Missing Console quick action icon")
        print("PASS console visibility, localized titles and menu shortcuts")
        print("PASS titlebar sidebar toggle and icon-only assistant")
    }

    private static func verifyQuotaGuidance(_ window: NSWindow, _ workspace: DesktopWorkspace) async throws {
        workspace.setKind(.namespaces)
        try await wait("namespace with quota in current scope") {
            workspace.rows.contains { $0.reference.kind == .namespaces && $0.name == "qa" } &&
                workspace.clusterData?.quotasByNamespace?["qa"]?.first?.podHeadroom(adding: 10)?.deficit == 1
        }
        guard let row = workspace.rows.first(where: { $0.name == "qa" }) else { throw DesktopReadError("Missing quota fixture") }
        workspace.selection = row.id
        workspace.inspectSelection(tab: .overview)
        workspace.openGlobalAI()
        try await wait("local quota hint on current namespace") {
            workspace.pageSuggestion?.item.action == .page(.clusterTab(.quota)) &&
                observations[.aiPageAction]?.message == studioText("配额")
        }
        actions[.aiPageAction]?()
        try await wait("jump to quota without opening edit sheet") {
            workspace.aiFocus.clusterTab?.tab == .quota && workspace.inspectedResource == row.reference &&
                observations[.clusterQuotaTab]?.message == "selected" && window.attachedSheet == nil &&
                observations[.aiPageAction]?.message == studioText("预演新增副本")
        }
        actions[.aiPageAction]?()
        try await wait("quota preview opens with one additional pod") { observations[.quotaEstimate]?.message == "0" }
        actions[.quotaEstimate]?()
        try await wait("quota preview detects one pod over budget") {
            observations[.quotaEstimate]?.message == "1" && workspace.inspectedResource == row.reference &&
                workspace.pageSuggestion?.item.message == studioText("按 \("team-budget") 估算，新增 \(10) 个 Pod 还缺 \(1) 个名额。") &&
                window.attachedSheet == nil
        }
        try require(workspace.aiAssistant.sessions.isEmpty, "Quota preview started a model session")
        try captureFixture(window, "namespace-quota")
        workspace.performPageAction(.clusterTab(.labels), source: row.reference)
        try await wait("namespace label guidance replaces quota preview") {
            workspace.aiFocus.clusterTab?.tab == .labels && workspace.aiFocus.quotaPreview == nil &&
                observations[.aiPageAction]?.message == studioText("概览")
        }
        try captureFixture(window, "namespace-labels")
        print("PASS scoped namespace label guidance")
        workspace.panes.showingInspector = false
        workspace.setKind(.pods)
        try await wait("restore Pod list after quota") { workspace.rows.contains { $0.name == "api-01" } }
        workspace.openGlobalAI()
        print("PASS quota warning, scoped namespace jump and read-only capacity preview")
    }

    private static func verifyScheduleGuidance(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                               _ connection: DesktopConnection) async throws {
        let object: [String: Any] = [
            "metadata": ["name": "archive", "namespace": "qa", "uid": "ui-plan", "resourceVersion": "1"],
            "spec": ["schedule": "*/5 * * * *", "suspend": true, "concurrencyPolicy": "Forbid"]
        ]
        guard let row = DesktopResourceRow(kind: .cronjobs, object: object),
              workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspace.namespace) else {
            throw DesktopReadError("Missing CronJob inspector fixture")
        }
        defer { workspace.dismissFoundResource(); workspace.panes.showingInspector = false }
        try await wait("suspended CronJob local preview") {
            observations[.aiPageAction]?.message == studioText("查看调度设置") &&
                workspace.pageSuggestion?.item.details.first == "*/5 * * * *"
        }
        let state = workspace.workloadInspector(for: row.reference)
        state.openSections.remove(.parameters)
        try checkControls([.aiPageAction], in: window)
        actions[.aiPageAction]?()
        try await wait("open current schedule without invoking a model") {
            workspace.inspectedResource == row.reference && state.openSections.contains(.parameters) &&
                observations[.aiPageAction]?.message == studioText("展开执行记录") &&
                workspace.aiAssistant.sessions.isEmpty
        }
        if ProcessInfo.processInfo.environment["LEODECK_REVIEW_FIXTURES"] != nil {
            let original = window.appearance
            defer { window.appearance = original }
            for (mode, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(300))
                try checkControls([.batchHeader], in: window)
                try captureFixture(window, "cron-header-" + mode, region: .batchHeader)
                try captureFixture(window, "cron-" + mode)
            }
        }
        try captureFixture(window, "cron-guidance")
        actions[.aiPageAction]?()
        try await wait("follow schedule to run history") {
            state.openSections.contains(.history) && workspace.inspectorTab == .overview &&
                workspace.aiFocus.section?.source == row.reference && workspace.aiFocus.section?.value == .references &&
                observations[.aiPageAction]?.message == studioText("查看调度事件")
        }
        try await waitForStableFrame(.aiPageAction, in: window)
        actions[.aiPageAction]?()
        try await wait("follow run history to events") {
            state.openSections.contains(.events) && workspace.inspectedResource == row.reference &&
                observations[.aiPageAction]?.message == studioText("展开执行记录") && workspace.aiAssistant.sessions.isEmpty
        }
        print("PASS CronJob scope, suspended schedule and inline navigation without a model session")
    }

    private static func verifyRouteGuidance(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                            _ connection: DesktopConnection) async throws {
        let object: [String: Any] = [
            "metadata": ["name": "public-api", "namespace": "qa", "uid": "ui-gateway", "resourceVersion": "1"],
            "spec": ["ingressClassName": "nginx", "rules": [
                ["host": "api.example.org", "http": ["paths": [
                    ["path": "/v1", "pathType": "Prefix", "backend": ["service": ["name": "api", "port": ["number": 80]]]]
                ]]]
            ]]
        ]
        guard let row = DesktopResourceRow(kind: .ingresses, object: object),
              workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspace.namespace) else {
            throw DesktopReadError("Missing Ingress inspector fixture")
        }
        defer { workspace.dismissFoundResource(); workspace.panes.showingInspector = false }
        try await wait("TLS suggestion for uncovered host") {
            observations[.aiPageAction]?.message == studioText("核对 TLS 绑定") &&
                workspace.pageSuggestion?.item.details == ["api.example.org"]
        }
        try checkControls([.aiPageAction], in: window)
        try captureFixture(window, "ingress-guidance")
        actions[.aiPageAction]?()
        try await wait("open TLS settings in the original inspector") {
            workspace.inspectorTab == .ingressSettings &&
                observations[.aiPageAction]?.message == studioText("查看路由规则")
        }
        actions[.aiPageAction]?()
        try await wait("return to the same Ingress rules") {
            workspace.inspectorTab == .overview && workspace.inspectedResource == row.reference
        }
        try await waitForStableFrame(.ingressCheck, in: window)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        try clickButton(.ingressCheck, in: window)
        func panel() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0.frame.width >= 320 }
        }
        try await wait("local Ingress route preview") { panel() != nil && observations[.ingressPath] != nil }
        guard let popover = panel() else { throw DesktopReadError("Missing route preview") }
        try await waitForStableFrame(.ingressPath, in: popover)
        try await enter("/v1/orders", in: .ingressPath, sheet: popover)
        try await wait("Ingress prefix points to api and reports missing explicit TLS") {
            observations[.ingressCandidate]?.message == "api" &&
                observations[.ingressTLS]?.message == studioText("此 Host 未显式绑定 TLS")
        }
        try await waitForStableFrame(.ingressCandidate, in: popover)
        try await waitForStableFrame(.ingressTLS, in: popover)
        try checkControls([.ingressCandidate, .ingressTLS], in: popover)
        let route = try bounds(of: .ingressCandidate)
        let tls = try bounds(of: .ingressTLS)
        try require(tls.minY >= route.maxY && tls.maxY <= popover.frame.height - 35,
                    "TLS summary overlaps the matched route or the privacy footer.")
        try captureFixture(popover, "ingress-route-match")
        try await enter("/v11", in: .ingressPath, sheet: popover)
        try await wait("Ingress prefix rejects a partial segment") {
            observations[.ingressPath]?.message == "/v11" && observations[.ingressCandidate] == nil
        }
        try clickButton(.ingressCheck, in: window)
        try await wait("dismiss local Ingress preview") { !popover.isVisible }
        try require(workspace.aiAssistant.sessions.isEmpty, "TLS navigation created a model session")
        print("PASS native Ingress route candidate, path segment boundary and local preview dismissal")
        print("PASS Ingress coverage, TLS settings and return to routes without a model session")
    }

    private static func verifyPodHistory(_ window: NSWindow, _ workspace: DesktopWorkspace, _ model: WorkbenchModel) async throws {
        guard let row = workspace.rows.first(where: { $0.name == "api-01" }), let connection = workspace.connection,
              let scope = DesktopUsageHistory.Scope(row: row, context: connection.context.name, container: "app") else {
            throw DesktopReadError("Missing application container for history")
        }
        let file = model.files.directory.appendingPathComponent("local-history.json")
        defer {
            try? FileManager.default.removeItem(at: file)
            historyFixture = nil
            workspace.selection = nil
            workspace.panes.showingInspector = false
        }
        let start = Date.now.addingTimeInterval(-21 * 60)
        let times = (0..<21).map { start.addingTimeInterval(Double($0 * 60)).formatted(.iso8601) }
        let samples = times.enumerated().map { i, time -> [String: Any] in
            ["time": time, "cpuMilli": i == 10 ? 180 : (i == 11 ? 140 : 100), "memoryMiB": 128,
             "latencyMs": 16, "restarts": 0]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "scope": JSONSerialization.jsonObject(with: JSONEncoder().encode(scope)),
            "peakStart": times[5], "peakEnd": times[15], "intervalSeconds": 60, "samples": samples
        ])
        try data.write(to: file)
        historyFixture = file
        workspace.selection = row.id
        workspace.showResourceInspector()
        workspace.aiFocus.jump = .init(source: row.reference, section: .resources)
        try await wait("active container history") { observations[.historyImport]?.message == scope.uid }
        actions[.historyImport]?()
        try await wait("history percentile and local context without a send action") {
            observations[.historyResult]?.message == "140.0" && workspace.pageSuggestion?.item.question == nil &&
                observations[.aiPageAction]?.message == studioText("查看 Pod 条件")
        }
        actions[.historyResult]?()
        try await wait("preview CPU and memory requests") {
            observations[.historyCandidate] != nil && actions[.historyP95("cpu")] != nil && actions[.historyP95("memory")] != nil
        }
        actions[.historyP95("cpu")]?()
        actions[.historyP95("memory")]?()
        try await wait("use observed P95 for candidate input") {
            observations[.historyP95("cpu")]?.message == "140.0" && observations[.historyP95("memory")]?.message == "128.0"
        }
        workspace.aiFocus.jump = .init(source: row.reference, section: .resources)
        try await waitForStableFrame(.historyCandidate, in: window)
        try captureFixture(window, "pod-local-history")
        try require(workspace.aiAssistant.sessions.isEmpty && workspace.dialogs.resourceMutation == nil,
                    "Local history started a model session or mutation")
        print("PASS local Pod history import, percentile and request preview without a model session")
    }

    private static func verifyQuietPage(_ window: NSWindow, _ workspace: DesktopWorkspace) async throws {
        guard let row = workspace.rows.first(where: { $0.name == "api-01" && DesktopPodState($0) == .ready })
        else { throw DesktopReadError("C22 needs a healthy Pod") }
        workspace.hideAssistant()
        workspace.selection = row.id
        workspace.showResourceInspector()
        try await wait("C22 healthy Pod in the inspector") {
            workspace.inspectedResource == row.reference && workspace.pageSuggestion == nil
        }
        try require(!workspace.isAssistantVisible && workspace.aiAssistant.sessions.isEmpty, "C22 unsolicited assistant")
        // Move the real inspector viewport without changing the user's active section.
        workspace.aiFocus.jump = .init(source: row.reference, section: .conditions)
        try await wait("C22 inspector scroll completed") { workspace.aiFocus.jump == nil }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_FOCUS_LOSS"] == "1" {
            window.orderOut(nil)
            try await wait("C22 window is no longer key") { !window.isKeyWindow }
            try await focus(window, before: "C22 return to healthy inspector")
        }
        try require(workspace.pageSuggestion == nil && !workspace.isAssistantVisible && workspace.aiAssistant.sessions.isEmpty,
                    "C22 scrolling or switching windows opened a suggestion or a conversation")
        workspace.openGlobalAI()
        try await wait("C22 explicit local assistant") { workspace.isAssistantVisible }
        try require(workspace.aiAssistant.sessions.isEmpty, "C22 preview created a conversation")
        workspace.aiFocus.focus(.conditions, in: row.reference)
        try await wait("C22 explicit section suggestion") {
            guard let item = workspace.pageSuggestion?.item else { return false }
            return observations[.aiDismissPageSuggestion]?.message == item.title + " · " + item.message &&
                actions[.aiDismissPageSuggestion] != nil
        }
        try await waitForStableFrame(.aiDismissPageSuggestion, in: window)
        try clickButton(.aiDismissPageSuggestion, in: window)
        try await wait("C22 same item dismissed") { workspace.aiFocus.dismissed == workspace.pageSuggestion?.item }
        let dismissed = workspace.aiFocus.dismissed
        try await wait("C22 dismissal removes the control") {
            workspace.visiblePageSuggestion == nil && observations[.aiDismissPageSuggestion] == nil
        }
        try require(dismissed != nil && dismissed?.source == row.reference, "C22 wrong dismissal")
        let lastRead = workspace.updatedAt
        workspace.refresh()
        try await wait("C22 refreshed the same healthy Pod") {
            workspace.updatedAt != lastRead && !workspace.loading && workspace.inspectedResource == row.reference &&
                workspace.pageSuggestion?.item == dismissed
        }
        try require(workspace.visiblePageSuggestion == nil, "C22 refresh resurfaced the same suggestion")
        workspace.aiFocus.jump = .init(source: row.reference, section: .resources)
        try await wait("C22 scroll after dismissal") { workspace.aiFocus.jump == nil }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_FOCUS_LOSS"] == "1" {
            window.orderOut(nil)
            try await wait("C22 relinquish key window after dismissal") { !window.isKeyWindow }
            try await focus(window, before: "C22 refocus after dismissal")
        }
        try require(workspace.visiblePageSuggestion == nil && workspace.aiFocus.dismissed == dismissed,
                    "C22 scroll or window focus restored a dismissed suggestion")
        workspace.aiFocus.focus(.conditions, in: row.reference, expanded: false)
        try await wait("C22 return to quiet overview") { workspace.pageSuggestion == nil }
        workspace.hideAssistant()
        workspace.selection = workspace.rows.first(where: { $0.reference != row.reference })?.id
        try await wait("C22 navigate away") { workspace.inspectedResource != row.reference }
        workspace.selection = row.id
        try await wait("C22 return to healthy overview") {
            workspace.inspectedResource == row.reference && workspace.pageSuggestion == nil
        }
        workspace.openGlobalAI()
        workspace.aiFocus.focus(.conditions, in: row.reference)
        try await wait("C22 same evidence after reopening") { workspace.pageSuggestion?.item == dismissed }
        try await Task.sleep(for: .milliseconds(250))
        try require(workspace.visiblePageSuggestion == nil && observations[.aiDismissPageSuggestion] == nil,
                    "C22 same suggestion was shown twice")
        try require(workspace.aiFocus.dismissed == dismissed && workspace.aiAssistant.sessions.isEmpty,
                    "C22 repeated the same notification or created a model session")
        workspace.selection = nil
        workspace.panes.showingInspector = false
        print("PASS C22 quiet healthy page, explicit help and stable dismissal without a chat")
    }

    private static func verifyLogFocus(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                       target: DesktopResourceReference) async throws {
        func console(_ view: NSView?) -> NSTextView? {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let scroll = view as? NSScrollView, scroll.identifier?.rawValue == "desktopLogConsole" {
                return scroll.documentView as? NSTextView
            }
            for child in view.subviews { if let text = console(child) { return text } }
            return nil
        }
        guard let other = workspace.rows.first(where: { $0.reference != target && workspace.canDiagnose($0) })
        else { throw DesktopReadError("C04 needs a second resource") }
        workspace.selection = other.id
        try await wait("C04 B inspector and previous log A") {
            workspace.aiPageTarget == other.reference && console(window.contentView)?.string.isEmpty == false
        }
        guard let view = console(window.contentView) else { throw DesktopReadError("C04 missing log console") }
        let range = (view.string as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: 1))
        window.makeFirstResponder(view)
        view.setSelectedRange(range)
        try await wait("C04 selected previous instance, not the visible inspector") {
            guard let item = workspace.pageSuggestion?.item, case .explain(let log) = item.action else { return false }
            return item.source == target && log.previous && log.container == "app" && log.selection == range &&
                item.title.contains(target.name) && item.title.contains(studioText("上次")) &&
                observations[.aiPageAction]?.message == studioText("解释所选日志")
        }
        try require(workspace.inspectedResource == other.reference && workspace.aiPageTarget == target,
                    "C04 selection changed the inspector")
        try captureFixture(window, "context-log-selection")
        let stale = workspace.pageSuggestion
        workspace.inspectorTab = .events
        // Assigning the tab clears log focus synchronously. Wait until the
        // inspector has actually consumed the request before clicking the log.
        try await wait("C04 the active inspector wins over the visible console") {
            workspace.aiPageTarget == other.reference && workspace.aiFocus.log == nil &&
                workspace.inspectorTab == .overview && workspace.aiFocus.section?.source == other.reference &&
                workspace.aiFocus.section?.value == .events
        }
        if let stale { workspace.performSuggestion(stale) }
        try require(workspace.aiAssistant.sessions.isEmpty && view.selectedRange() == range,
                    "C04 stale log action attached evidence or lost the selection")
        // Clicking inside an already active console must not require switching tabs.
        try await focus(window, before: "C04 refocus previous log")
        let point = view.convert(NSPoint(x: view.visibleRect.midX, y: view.visibleRect.midY), to: nil)
        try click(NSPoint(x: point.x, y: window.frame.height - point.y), in: window)
        do {
            try await wait("C04 refocus unchanged console") {
                workspace.aiPageTarget == target && workspace.inspectedResource == other.reference
            }
        } catch {
            let hit = window.contentView?.hitTest(point)
            let receiver = hit.map { String(describing: type(of: $0)) } ?? "none"
            throw DesktopReadError("C04 log click at \(point) hit \(receiver), visible \(view.visibleRect), key \(window.isKeyWindow), active log focused \(workspace.aiFocus.log == workspace.activeLog), inspector retained \(workspace.inspectedResource == other.reference)")
        }
        print("PASS C04 previous log selection belongs to A, B inspector retains focus after navigation")
    }

    private static func verifyPageLogAction(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                            _ model: WorkbenchModel) async throws {
        let flag = model.files.directory.appendingPathComponent("crash-loop")
        try Data().write(to: flag)
        defer {
            try? FileManager.default.removeItem(at: flag)
            workspace.selection = nil
            workspace.panes.showingInspector = false
            workspace.hideSessions()
        }
        workspace.refresh()
        try await wait("updated Pod list for local guidance") {
            workspace.rows.contains { $0.name == "api-01" && CrashExit($0) != nil }
        }
        guard let row = workspace.rows.first(where: { $0.name == "api-01" }) else {
            throw DesktopReadError("Missing diagnostic target")
        }
        let target = row.reference
        workspace.selection = row.id
        workspace.showResourceInspector()
        try await wait("previous instance suggestion in the inspector") {
            observations[.aiPageAction]?.message == studioText("查看上次日志") && observations[.crashEntry] != nil
        }
        try checkControls([.aiPageAction], in: window)
        try captureFixture(window, "pod-page-suggestion")
        actions[.aiPageAction]?()
        try await wait("the suggested container and instance are active") {
            workspace.logs.contains { $0.id == workspace.activeLog && $0.target == target && $0.previous && $0.container == "app" &&
                !$0.output.isEmpty && $0.aiSource.exit == CrashExit(row)?.previous }
                && observations[.aiPageAction]?.message == studioText("查看当前日志")
        }
        try require(workspace.aiAssistant.sessions.isEmpty, "Local log navigation created a model session")
        try await verifyLogFocus(window, workspace, target: target)
        if let log = workspace.logs.first(where: { $0.id == workspace.activeLog }) { workspace.closeLog(log) }
        print("PASS current Pod suggestion opens the matched previous container log without creating a chat")
    }

    private static func verifyAnswerHandoff(_ window: NSWindow, _ workspace: DesktopWorkspace, _ model: WorkbenchModel,
                                            row: DesktopResourceRow, api: AIModelConfiguration) async throws {
        let assistant = workspace.aiAssistant
        let original = assistant.current
        guard let other = workspace.rows.first(where: { $0.reference != row.reference && workspace.canDiagnose($0) }),
              let scope = original.scope else { throw DesktopReadError("C07 needs two Pods") }
        workspace.selection = row.id
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        assistant.question = "Check the last restart"
        assistant.send(configuration: .api(api), client: SuggestedCheck(release: gate.stream))
        try await wait("C07 controlled model request") { assistant.phase == .sending && assistant.turns.isEmpty }
        workspace.selection = other.id
        workspace.showResourceInspector()
        workspace.aiFocus.focus(.conditions, in: other.reference)
        try await wait("C07 local B suggestion while A is pending") {
            workspace.pageSuggestion?.item.source == other.reference &&
                observations[.aiComposerTarget]?.message == row.reference.aiDisplayTarget &&
                observations[.aiPageHandoff]?.message?.contains(other.reference.aiDisplayTarget) == true
        }
        let title = workspace.pageSuggestion?.item.title
        workspace.toggleAIPin()
        workspace.toggleAIPin()
        try require(workspace.currentAIHandoff?.previewsPage == false && assistant.current === original,
                    "C06 unpin during an active request detached it")
        gate.continuation.yield(())
        try await wait("C07 late reply stays in A while B is previewed") {
            original.turns.count == 1 && original.unread && workspace.currentAIHandoff?.previewsPage == true &&
                observations[.aiPageHandoff]?.message?.contains(studioText("\(row.name) 有新回复")) == true &&
                observations[.aiComposerTarget] == nil
        }
        try require(assistant.current === original && original.scope?.pod == row.reference && title != nil &&
                    workspace.pageSuggestion?.item.title == title && workspace.inspectedResource == other.reference,
                    "C07 late answer changed the page or its evidence")
        try captureFixture(window, "context-late-reply")
        print("PASS C07 gated reply retained in A, completion notice and local B suggestion preserved")

        assistant.locked = true
        actions[.aiPinResource]?()
        try await wait("C06 pin opens the original conversation") {
            original.targetPinned && observations[.aiComposerTarget]?.message == row.reference.aiDisplayTarget
        }
        actions[.aiPinResource]?()
        try await wait("C06 unpin follows B without unlocking snapshot") {
            !original.targetPinned && workspace.currentAIHandoff?.previewsPage == true && observations[.aiComposerTarget] == nil
        }
        try require(assistant.locked && workspace.pageSuggestion?.item.source == other.reference, "C06 lock and pin conflated")
        assistant.locked = false
        actions[.aiPinResource]?()
        assistant.question = "Keep my draft"
        try await wait("C06 draft pinned") { original.targetPinned && observations[.aiPinResource]?.message == "on" }
        actions[.aiPinResource]?()
        try await wait("C06 draft survives unpin") {
            !original.targetPinned && observations[.aiComposerTarget]?.message == row.reference.aiDisplayTarget
        }
        try require(!assistant.question.isEmpty && workspace.currentAIHandoff?.previewsPage == false,
                    "C06 draft was detached")
        assistant.question = ""
        print("PASS C06 unpin follows while idle, retains drafts and leaves snapshot locking independent")

        var fillers = [AIConversationSession]()
        for _ in assistant.sessions.count..<8 {
            try require(assistant.create(.chat(.general, connection: scope.connection, namespace: scope.workspaceNamespace)),
                        "C08 could not prepare session capacity")
            fillers.append(assistant.current)
        }
        assistant.select(original)
        let ids = Set(assistant.sessions.map(\.id))
        let attempts = original.timeline.attempts.count
        let flag = model.files.directory.appendingPathComponent("context-browsing")
        try Data().write(to: flag)
        defer {
            try? FileManager.default.removeItem(at: flag)
            workspace.refresh()
        }
        workspace.refresh()
        try await wait("C08 ten distinct fixture Pods") {
            workspace.rows.filter { $0.name.hasPrefix("browse-") }.count == 10
        }
        let candidates = workspace.rows.filter { $0.name.hasPrefix("browse-") && workspace.canDiagnose($0) }
        try require(Set(candidates.map(\.reference)).count == 10, "C08 needs ten distinct destinations")
        for target in candidates {
            workspace.selection = target.id
            try await wait("C08 local preview at capacity") {
                workspace.currentAIHandoff?.previewsPage == true &&
                    observations[.aiSwitchSelected]?.message == target.name
            }
            try require(Set(assistant.sessions.map(\.id)) == ids && assistant.failedTarget == nil &&
                        original.timeline.attempts.count == attempts && assistant.current === original && original.turns.count == 1,
                        "C08 navigation created work or replaced history")
        }
        for item in fillers { assistant.deleteSession(item) }
        workspace.selection = row.id
        workspace.panes.showingInspector = false
        try await wait("C08 original answer restored") {
            workspace.currentAIHandoff == nil && observations[.aiNextStep] != nil && assistant.turns.count == 1
        }
        print("PASS C08 ten local previews at eight-session capacity, no new sessions or requests, history restored")
    }

    private static func verifyAILayout(_ window: NSWindow, _ workspace: DesktopWorkspace, _ model: WorkbenchModel) async throws {
        try verifyLogSelectionMenu()
        try await prepareConnection(workspace: workspace, model: model)
        workspace.setKind(.pods)
        try await wait("layout fixture Pod") { workspace.rows.first?.pod != nil }
        guard let row = workspace.rows.first, let connection = workspace.connection else {
            throw DesktopReadError("Missing layout fixture")
        }
        let api = try AIModelConfiguration(address: "https://long-diagnostic-endpoint.example.invalid/v1",
                                          model: "layout-fixture", credentialID: UUID())
        try require(model.saveAIProvider(.api(api)), "Missing fixture provider")
        workspace.panes.showingInspector = false
        window.setFrame(NSRect(x: 0, y: 0, width: 1440, height: 760), display: true)
        try verifyResourceSidebar(workspace, model)
        try await verifyToolbar(window, workspace, model)
        workspace.search = "unmatched-page-suggestion-fixture"
        workspace.openGlobalAI()
        try await wait("local filter suggestion") { observations[.aiPageAction]?.message == studioText("清除筛选") }
        try require(workspace.aiAssistant.sessions.isEmpty, "Local page preview created an AI session")
        try captureFixture(window, "page-suggestion")
        actions[.aiPageAction]?()
        try await wait("return to visible Pods without creating a chat") {
            workspace.search.isEmpty && !workspace.visibleRows.isEmpty && workspace.aiAssistant.sessions.isEmpty
        }
        print("PASS local page suggestion and filter action without a new chat")
        try await verifyRouteGuidance(window, workspace, connection)
        try await verifyScheduleGuidance(window, workspace, connection)
        try await verifyQuotaGuidance(window, workspace)
        try await verifyPodHistory(window, workspace, model)
        try await verifyQuietPage(window, workspace)
        try await verifyPageLogAction(window, workspace, model)
        if pageGuidanceOnly { return }
        workspace.refresh()
        try await wait("restore layout fixture") {
            workspace.rows.contains { $0.name == "api-01" && CrashExit($0) == nil }
        }
        workspace.hideAssistant()
        workspace.diagnose(row, in: connection)
        let assistant = workspace.aiAssistant
        try await wait("layout sidebar") {
            assistant.snapshot != nil && workspace.showsAssistantSidebar &&
            observations[.aiOverview] != nil && observations[.aiPreview] != nil && observations[.aiSend] != nil
        }
        let button = try toolbarButton("desktopAssistantToggle", in: window)
        let badgeViews = button.subviews.flatMap(\.subviews)
        guard let count = badgeViews.compactMap({ $0 as? NSTextField }).first,
              let progress = badgeViews.compactMap({ $0 as? NSProgressIndicator }).first,
              let icon = button.subviews.compactMap({ $0 as? NSImageView }).first else {
            throw DesktopReadError("Missing AI toolbar icon or activity indicators")
        }
        let sendFrame = try bounds(of: .aiSend)
        assistant.current.phase = .sending
        assistant.current.unread = true
        try await wait("AI toolbar activity and unread count") {
            icon.isHidden && !progress.isHidden && !count.isHidden && count.stringValue == "1" && observations[.aiStop] != nil
        }
        let stopFrame = try bounds(of: .aiStop)
        let runningSend = try bounds(of: .aiSend)
        try require(!runningSend.intersects(stopFrame) && runningSend.width >= sendFrame.width,
                    "Submission and Stop must coexist without overlapping: \(runningSend) vs \(stopFrame)")
        // Compare in window coordinates because NSButton's local y-axis is flipped.
        let frame = button.convert(button.bounds, to: nil)
        let badge = count.convert(count.bounds, to: nil)
        let spinner = progress.convert(progress.bounds, to: nil)
        try require(frame.contains(badge) && badge.midX > spinner.midX && badge.midY > spinner.midY
                    && abs(spinner.midX - frame.midX) <= 1 && abs(spinner.midY - frame.midY) <= 1,
                    "Misplaced AI toolbar indicators: \(badge), \(spinner)")
        assistant.current.phase = .idle
        assistant.current.unread = false
        try await wait("idle AI toolbar icon") { !icon.isHidden && count.isHidden && !progress.isDisplayedWhenStopped }
        print("PASS centered AI activity and upper-right unread count")
        try await verifyAnswerHandoff(window, workspace, model, row: row, api: api)
        let draft = String(repeating: "Inspect the previous restart and verify the container limit. ", count: 5)
        assistant.question = draft
        workspace.panes.preferredAssistantWidth = 420
        try await wait("minimum sidebar width") { observations[.pulseAssistant]?.frame.width == 420 }
        try checkControls([.aiPreview, .aiMemory, .aiServiceMenu, .aiSidebarFocus, .aiComposer], in: window)
        let focusButton = try bounds(of: .aiSidebarFocus)
        try require(focusButton.width >= 24 && focusButton.height >= 24,
                    "The focus button has a small hit area: \(focusButton)")
        try await wait("expandable draft") { observations[.aiExpandDraft]?.frame.width ?? 0 >= 22 }
        try checkControls([.aiExpandDraft], in: window)
        try checkComposerRow(in: window, longDraft: true)
        try captureFixture(window, "sidebar-long-draft")
        assistant.locked = true
        try await wait("original snapshot action in the narrow composer") {
            observations[.aiSend]?.message == studioText("分析原快照")
        }
        try checkComposerRow(in: window, longDraft: true)
        try captureFixture(window, "sidebar-original-snapshot")
        assistant.locked = false
        try await wait("restore normal send action") { observations[.aiSend]?.message == studioText("发送") }
        let original = assistant.current
        guard let other = workspace.rows.first(where: { $0.reference != row.reference && workspace.canDiagnose($0) }) else {
            throw DesktopReadError("Missing second Pod for resource handoff")
        }
        actions[.aiPinResource]?()
        try await wait("pin the current diagnostic target") { observations[.aiPinResource]?.message == "on" }
        let countBeforeBrowsing = assistant.sessions.count
        workspace.selection = other.id
        try await wait("different selected resource") { observations[.aiSwitchSelected]?.message == other.name }
        try require(assistant.current === original && original.question == draft, "Selection silently changed diagnosis")
        try require(original.targetPinned && assistant.sessions.count == countBeforeBrowsing, "Browsing changed pinned chat")
        try await wait("C05 visible sending target separate from page") {
            observations[.aiComposerTarget]?.message == row.reference.aiDisplayTarget &&
                observations[.aiPageHandoff]?.message?.contains(other.reference.aiDisplayTarget) == true
        }
        let sameName = model.files.directory.appendingPathComponent("context-same-name")
        try Data().write(to: sameName)
        defer { try? FileManager.default.removeItem(at: sameName) }
        for kind in [DesktopResourceKind.services, .configmaps, .secrets] {
            guard let local = DesktopResourceRow(kind: kind, object: [
                "metadata": ["name": row.name, "namespace": row.namespace, "uid": "same-name-\(kind.rawValue)"]
            ]), workspace.inspectFoundResource(local, in: connection, workspaceNamespace: workspace.namespace)
            else { throw DesktopReadError("C05 same-name fixture unavailable for \(kind)") }
            let destination = kind == .services ? local.reference : nil
            try await wait("C05 same-name \(kind) handoff") {
                workspace.currentAIHandoff?.viewed == local.reference && workspace.currentAIHandoff?.destination == destination &&
                    observations[.aiPageHandoff]?.message?.contains(local.reference.aiDisplayTarget) == true &&
                    observations[.aiComposerTarget]?.message == row.reference.aiDisplayTarget &&
                    observations[.aiSwitchSelected]?.message == destination?.name
            }
            try require(assistant.current === original && assistant.question == draft && assistant.sessions.count == countBeforeBrowsing &&
                        original.timeline.attempts.count == 1, "C05 browsing \(kind) affected the Pod draft or sent a request")
            if kind == .secrets {
                try await wait("C05 Secret inspector read key names") {
                    ((try? auditCount("context-secret-keys", in: model.files.directory)) ?? 0) > 0
                }
                try await waitForStableFrame(.aiComposerTarget, in: window)
                try captureFixture(window, "context-local-only")
            }
        }
        let valueReads = try auditCount("context-secret-value", in: model.files.directory)
        try require(valueReads == 0, "C05 Secret preview attempted to read a value")
        workspace.dismissFoundResource()
        workspace.panes.showingInspector = false
        try await wait("C05 back to B with A's untouched draft") {
            observations[.aiSwitchSelected]?.message == other.name && assistant.question == draft
        }
        try await waitForStableFrame(.aiSend, in: window)
        try clickButton(.aiSend, in: window)
        try await wait("C05 material gate or review") { original.taskPlan != nil || original.approval != nil }
        if original.taskPlan != nil { assistant.useExistingMaterials() }
        try await wait("C05 approval for original draft") {
            original.approval != nil &&
                observations[.aiPageHandoff]?.message?.contains(studioText("等待确认发送")) == true
        }
        workspace.toggleAIPin()
        try require(!original.targetPinned && original.approval != nil && workspace.currentAIHandoff?.previewsPage == false,
                    "C06 unpin bypassed approval or detached the pending question")
        workspace.toggleAIPin()
        let expectedPod = assistant.strictPrivacy ? "[RESOURCE]" : row.name
        let encoded = String(decoding: try JSONEncoder().encode(original.approval?.input), as: UTF8.self)
        try require(!encoded.contains("fixture-key") && !encoded.contains("local-only") && !encoded.contains("same-name-"),
                    "C05 request contains local configuration material")
        try require(original.scope?.pod == row.reference && original.approval?.input.question == draft.trimmed &&
                    original.approval?.input.pod == expectedPod && original.approval?.input.resourceKind == "Pod" &&
                    original.approval?.plan.related.isEmpty == true && original.timeline.attempts.count == 1 &&
                    workspace.inspectedResource == other.reference, "C05 wrong question, mixed evidence or unsolicited send")
        assistant.cancelApproval()
        try await wait("C05 cancel returns the draft") { assistant.question == draft && !assistant.current.hasTask }
        try await waitForStableFrame(.aiComposerTarget, in: window)
        try captureFixture(window, "resource-handoff")
        actions[.aiSwitchSelected]?()
        try await wait("switch resource without sending") { assistant.scope?.pod == other.reference && assistant.phase == .idle }
        try require(assistant.turns.isEmpty && assistant.timeline.attempts.isEmpty, "Resource switch sent a model request")
        assistant.question = "Independent B draft"
        workspace.selection = row.id
        try await wait("previous Pod available") { observations[.aiSwitchSelected]?.message == row.name }
        actions[.aiSwitchSelected]?()
        try await wait("return with draft") { assistant.current === original && assistant.question == draft }
        try await wait("return with pinned target") { observations[.aiPinResource]?.message == "on" }
        actions[.aiPinResource]?()
        try await wait("follow page again") { !assistant.current.targetPinned }
        try require(assistant.sessions.contains { $0.scope?.pod == other.reference && $0.question == "Independent B draft" },
                    "C05 the second draft was merged or lost")
        print("PASS C05 review stays scoped to A and both drafts survive the round trip")
        print("PASS explicit resource handoff and return with draft, answer and scope intact")
        func command(_ command: DesktopWorkspace.AssistantKey.Command) throws {
            let input = DesktopWorkspace.AssistantKey(command)
            workspace.assistantKeys.send(input)
            try require(input.handled, "No active assistant command handler")
        }
        observations[.aiPreview] = nil
        try command(.evidence)
        try await wait("evidence in the active session") {
            assistant.page == .evidence && observations[.aiReturnToChat] != nil &&
            (observations[.aiPreview]?.frame.height ?? 0) >= 26
        }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_FOCUS_LOSS"] == "1" {
            NSApp.hide(nil)
            try await wait("test app relinquishes focus") { NSApp.isHidden && !NSApp.isActive && !window.isKeyWindow }
        }
        try await focus(window, before: "full request preview")
        try await waitForStableFrame(.aiPreview, in: window)
        try checkControls([.aiReturnToChat, .aiPreview], in: window)
        try captureFixture(window, "evidence-sidebar")
        let attemptsBeforePreview = assistant.timeline.attempts.count
        try clickButton(.aiPreview, in: window)
        try await wait("full request preview") { window.attachedSheet?.isKeyWindow == true }
        guard let sheet = window.attachedSheet,
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                  isARepeat: false, keyCode: 53) else {
            throw DesktopReadError("Cannot dismiss the full request preview.")
        }
        NSApp.sendEvent(escape)
        try await wait("dismiss full request preview") { window.attachedSheet == nil && window.isKeyWindow }
        try require(assistant.page == .evidence && assistant.question == draft && assistant.timeline.attempts.count == attemptsBeforePreview,
                    "Preview changed the draft, left the evidence page or submitted a request")
        try command(.back)
        try await wait("draft restored after evidence") { assistant.page == .conversation && assistant.question == draft }
        print("PASS evidence and return commands preserve the active draft")
        try await verifyTimelineSidebar(window, workspace: workspace, assistant: assistant)
        window.appearance = NSAppearance(named: .aqua)
        try command(.focus)
        try await wait("three-column capacity") { observations[.aiSessions]?.message == "3" && observations[.aiMemory]?.message == "3" }
        try command(.search)
        try await wait("session panel") { observations[.aiSessionsPanel] != nil }
        actions[.aiMemory]?()
        try await wait("memory panel") { observations[.aiMemoryPanel] != nil }
        try checkControls([.aiSessions, .aiMemory, .aiWorkbenchQuick], in: window)
        let left = try bounds(of: .aiSessionsPanel), right = try bounds(of: .aiMemoryPanel)
        let editor = try bounds(of: .aiComposer)
        try require(left.maxX <= editor.minX && editor.maxX <= right.minX, "Overlapping AI panels")
        try captureFixture(window, "layout-three-columns")
        try captureFixture(window, "toolbar-light", toolbar: true)
        window.appearance = NSAppearance(named: .darkAqua)
        try command(.focus)
        workspace.panes.preferredAssistantWidth = nil
        window.setFrame(NSRect(x: 0, y: 0, width: 690, height: 520), display: true)
        try await wait("compact AI layout") {
            !workspace.isConsoleVisible && workspace.assistantCoversWorkspace && observations[.aiSessions]?.message == "1" &&
                (observations[.aiPreview]?.frame.maxX ?? .infinity) <= window.frame.width
        }
        try checkControls([.aiComposer, .aiServiceMenu, .aiMemory, .aiPreview], in: window)
        try captureFixture(window, "layout-compact")
        try captureFixture(window, "toolbar-dark", toolbar: true)
        let sidebar = try toolbarButton("desktopToggleSidebarLabels", in: window)
        try require(!sidebar.isEnabled && !workspace.showsSidebarLabels && workspace.panes.prefersSidebarLabels,
                    "The compact toolbar should preserve the wide sidebar preference")
        try require(assistant.question == draft && assistant.turns.count == 1, "Layout change lost the draft or reply")
        print("PASS native AI sidebar, long draft, light three-column focus and compact dark layout")
        if ProcessInfo.processInfo.environment["LEODECK_TEST_AI_EXPIRY"] == "1" {
            guard let capture = assistant.snapshot?.capturedAt else { throw DesktopReadError("No active snapshot") }
            try await Task.sleep(for: .seconds(max(0, capture.addingTimeInterval(30).timeIntervalSinceNow)))
            // During a resize, probes may still hold the previous sidebar's coordinates.
            try await wait("stale evidence refresh action in compact layout") {
                guard let frame = observations[.aiRefreshStale]?.frame else { return false }
                return assistant.isStale && actions[.aiRefreshStale] != nil &&
                    frame.maxX <= window.frame.width && frame.maxY <= window.frame.height
            }
            try checkControls([.aiRefreshStale, .aiComposer, .aiPreview, .aiServiceMenu], in: window)
            try captureFixture(window, "expired-snapshot")
            actions[.aiRefreshStale]?()
            try await wait("refreshed snapshot without an extra model request") {
                assistant.phase == .idle && assistant.snapshot != nil && assistant.snapshot?.capturedAt != capture
            }
            try require(assistant.current.refreshSummary != nil && assistant.question == draft &&
                        assistant.timeline.attempts.count == 1 && assistant.turns.count == 1, "Refresh lost the draft or resubmitted it")
            try captureFixture(window, "refreshed-snapshot")
            // Exercise the production button and the inline review in the smallest console.
            assistant.question = "Why did this Pod restart?"
            try await focus(window, before: "material access after snapshot expiry")
            try await waitForStableFrame(.aiSend, in: window)
            try clickButton(.aiSend, in: window)
            try await wait("material access before optional event read") {
                assistant.current.taskPlan?.offerEvents == true && observations[.aiGrant] != nil
            }
            try require(assistant.snapshot?.collectedEvents == false && assistant.question.isEmpty &&
                        window.attachedSheet == nil, "Submitting should clear the editor and wait for optional access inline")
            assistant.question = "after the rollout"
            try await waitForStableFrame(.aiSend, in: window)
            try clickButton(.aiSend, in: window)
            try await wait("supplement added to the submitted question") {
                assistant.current.submittedQuestion?.contains("after the rollout") == true && assistant.question.isEmpty
            }
            try await waitForStableFrame(.aiGrant, in: window)
            try captureFixture(window, "ai-material-access")
            try clickButton(.aiGrant, in: window)
            try await wait("inline confirmation after collection") {
                assistant.current.approval != nil && observations[.aiCancelReview] != nil
            }
            try await waitForStableFrame(.aiCancelReview, in: window)
            try captureFixture(window, "ai-submit-review")
            try clickButton(.aiCancelReview, in: window)
            try await wait("cancel review restores the combined question") {
                !assistant.current.hasTask && assistant.question.contains("after the rollout")
            }
            try require(assistant.timeline.attempts.count == 1 && assistant.turns.count == 1,
                        "Granting read access also sent an unapproved model request")
            assistant.question = draft
            print("PASS native inline material grant, supplement, review and cancellation")
            print("PASS native 30-second expiry and refresh preserving the draft without calling the model")
        }
        workspace.hideSessions()
        workspace.hideAssistant()
        window.setFrame(NSRect(x: 0, y: 0, width: 1330, height: 520), display: true)
        try await waitForStableFrame(.aiWorkbenchEntry, in: window)
        try clickButton(.aiWorkbenchEntry, in: window)
        try await wait("workbench from sidebar") { workspace.showsAIWorkbench && observations[.aiSessions]?.message == "3" }
        try await waitForStableFrame(.aiSessions, in: window)
        try clickButton(.aiSessions, in: window)
        observations[.aiSuggestion] = nil
        observations[.aiLastSuggestion] = nil
        observations[.aiMoreSuggestions] = nil
        try require(workspace.startAIChat(.general), "Could not open a general conversation")
        try await wait("full-width conversation without logs") {
            !workspace.isSessionContentVisible && workspace.showsAIWorkbench
                && (observations[.aiConversation]?.frame.width ?? 0) > 1100
                && (observations[.aiComposerRow]?.frame.width ?? 0) > 1100
                && observations[.aiComposer]?.frame.isEmpty == false
                && observations[.aiSuggestion]?.message == "3" && observations[.aiLastSuggestion] != nil
        }
        try checkControls([.aiSuggestion, .aiLastSuggestion, .aiComposer, .aiMemory, .aiPreview], in: window)
        let suggestion = try bounds(of: .aiSuggestion)
        let last = try bounds(of: .aiLastSuggestion)
        let conversation = try bounds(of: .aiConversation)
        try require(abs(suggestion.minY - conversation.minY) <= 1,
                    "General chat should start with the question buttons without reserving a heading row")
        try require(suggestion.height >= 24 && last.height >= 24 && suggestion.maxX < last.minX
                    && abs(suggestion.midY - last.midY) <= 1 && observations[.aiMoreSuggestions] == nil,
                    "All three questions should fit on one row without an overflow menu")
        try checkComposerRow(in: window)
        try captureFixture(window, "general-full-width")
        let service = try bounds(of: .aiServiceMenu)
        let history = try bounds(of: .aiMemory)
        let preview = try bounds(of: .aiPreview)
        try require(service.width > 44 && history.width <= 26 && preview.width <= 26,
                    "Expected service name, icon-only empty history and preview: \(service), \(history), \(preview)")
        let conversationWidth = conversation.width
        let inputWidth = try bounds(of: .aiComposer).width
        try require(inputWidth >= conversationWidth * 0.6, "Inline actions left too little space to type: \(inputWidth) of \(conversationWidth)")
        let wideFrame = window.frame
        var resized = wideFrame
        resized.size.width -= 140
        window.setFrame(resized, display: true)
        try await wait("conversation and input follow wide window resizing") {
            guard let chat = observations[.aiConversation]?.frame, let input = observations[.aiComposer]?.frame else { return false }
            return abs(conversationWidth - chat.width - 140) <= 1 && abs(inputWidth - input.width - 140) <= 1
        }
        window.setFrame(wideFrame, display: true)
        try await wait("conversation and input grow back") {
            observations[.aiConversation]?.frame.width == conversationWidth && observations[.aiComposer]?.frame.width == inputWidth
        }
        print("PASS conversation and composer track the full width beyond 920 pt")
        func checkDraft(_ text: String, stacked: Bool) async throws {
            assistant.question = text
            try await wait("draft (\(text.utf8.count) bytes) with tools \(stacked ? "below" : "inline")") {
                guard let editor = observations[.aiComposer], editor.message == String(text.utf8.count),
                      let send = observations[.aiSend]?.frame else { return false }
                return stacked ? editor.frame.maxY <= send.minY : abs(editor.frame.midY - send.midY) <= 1
            }
            try checkComposerRow(in: window, longDraft: stacked)
        }
        try await checkDraft(String(repeating: "inline ", count: 12), stacked: false)
        try await checkDraft("Pod\n日志", stacked: true)
        let chinese = String(repeating: "检查容器日志", count: 8)
        try await checkDraft(chinese, stacked: false)
        window.setFrame(resized, display: true)
        try await wait("hide the service name before moving actions below the draft") {
            guard let button = observations[.aiServiceMenu]?.frame, let editor = observations[.aiComposer]?.frame else { return false }
            return button.width <= 44 && abs(button.midY - editor.midY) <= 1
        }
        try checkComposerRow(in: window)
        try captureFixture(window, "inline-service-icon")
        resized.size.width -= 260
        window.setFrame(resized, display: true)
        try await wait("narrower editor moves tools below the same Chinese draft") {
            guard let editor = observations[.aiComposer]?.frame, let send = observations[.aiSend]?.frame else { return false }
            return editor.maxY <= send.minY
        }
        try checkComposerRow(in: window, longDraft: true)
        try captureFixture(window, "wrapped-draft")
        window.setFrame(wideFrame, display: true)
        try await wait("wider editor restores inline controls without editing") {
            observations[.aiComposer]?.frame.width == inputWidth && observations[.aiServiceMenu]?.frame.width == service.width
        }
        try checkComposerRow(in: window)
        try require(assistant.question == chinese, "Resizing changed the draft")
        try captureFixture(window, "inline-draft")
        try await checkDraft("", stacked: false)
        print("PASS service name collapses before wrapping and returns when the draft fits")
        try clickButton(.aiLastSuggestion, in: window)
        let selectedQuestion = assistant.current.suggestedQuestions.last
        try await wait("last inline question fills the draft") { assistant.question == selectedQuestion }
        let preferred = workspace.panes.preferredAssistantWidth
        workspace.panes.preferredAssistantWidth = 460
        workspace.showQuickAssistant()
        workspace.openLog(row)
        guard let log = workspace.logs.first else { throw DesktopReadError("Missing split console log") }
        try await wait("log beside AI") {
            guard let editor = observations[.aiComposer]?.frame, let send = observations[.aiSend]?.frame else { return false }
            return workspace.isSessionContentVisible && workspace.showsAssistantSidebar
                && (observations[.aiConversation]?.frame.width ?? .infinity) < 460
                && abs(editor.midY - send.midY) <= 1
                && observations[.aiMoreSuggestions] != nil && observations[.aiSuggestion]?.message != "3"
        }
        let more = try bounds(of: .aiMoreSuggestions)
        let first = try bounds(of: .aiSuggestion)
        let chat = try bounds(of: .aiConversation)
        try require(first.maxX < more.minX && more.maxX <= chat.maxX + 1 && more.height >= 24,
                    "The overflow menu should fit next to the visible questions")
        try checkComposerRow(in: window)
        try require(window.frame.size == wideFrame.size, "Opening the console resized the window to \(window.frame.size)")
        try captureFixture(window, "general-split")
        try await checkDraft(String(repeating: "日志", count: 12), stacked: true)
        try await checkDraft(selectedQuestion ?? "", stacked: false)
        workspace.closeLog(log)
        try require(workspace.showsAssistantSidebar && workspace.visibleSessionTab == .logs,
                    "Closing a log unexpectedly changed AI presentation")
        workspace.panes.preferredAssistantWidth = preferred
        workspace.openAIWorkbench()
        try await wait("restore full-width AI after closing the last log") {
            workspace.showsAIWorkbench && !workspace.isSessionContentVisible
                && observations[.aiConversation]?.frame.width == conversationWidth
                && observations[.aiComposer]?.frame.width == inputWidth
                && observations[.aiSuggestion]?.message == "3"
        }
        try require(assistant.question == selectedQuestion && assistant.timeline.attempts.isEmpty,
                    "Choosing or resizing suggestions lost or sent the draft")
        try await waitForStableFrame(.aiWorkbenchBack, in: window)
        try clickButton(.aiWorkbenchBack, in: window)
        try await wait("workbench returns to the original console") {
            !workspace.isAssistantVisible && workspace.visibleSessionTab == .logs
        }
        print("PASS adaptive suggestions, overflow menu and draft preservation across log layouts")
    }

    private static func prepareConnection(workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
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
    }

    private static func prepareNarrowFixture(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        try await prepareConnection(workspace: workspace, model: model)
        var frame = window.frame
        frame.size = NSSize(width: 690, height: 520)
        // Leave room below the sheet for the YAML resize gesture, regardless of saved window position.
        if let visible = window.screen?.visibleFrame {
            frame.origin.y = visible.maxY - frame.height - 8
        }
        window.setFrame(frame, display: true)
        try await focus(window, before: "narrow workbench layout")
        try await wait("690-point window") { window.frame.size == frame.size && workspace.panes.compactResourceLayout }
    }

    private static func creationEditor(_ view: NSView?) -> NSTextView? {
        guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let text = view as? NSTextView, !text.isFieldEditor && text.isEditable { return text }
        for child in view.subviews {
            if let found = creationEditor(child) { return found }
        }
        return nil
    }

    private static func verifyResourceCreation(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags, in target: NSWindow) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else {
                throw DesktopReadError("Cannot construct creation shortcut")
            }
            NSApp.sendEvent(event)
        }
        observations[.creationSubmit] = nil
        try require(workspace.canPresentResourceCreation, "Expected writable fixture")
        try key(45, "N", [.command, .shift], in: window)
        try await wait("resource creation shortcut") { window.attachedSheet?.isKeyWindow == true }
        guard let sheet = window.attachedSheet, let request = workspace.dialogs.resourceCreation else {
            throw DesktopReadError("Missing creation request")
        }
        try await wait("editable manifest") { creationEditor(sheet.contentView) != nil }
        guard let view = creationEditor(sheet.contentView), sheet.makeFirstResponder(view) else { throw DesktopReadError("No creation editor") }
        let manifest = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: ui-probe}\ndata: {probe: ok}"
        view.insertText(manifest, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("protected creation draft") { workspace.dialogs.editorSession.protects(request.id) }
        let initial = try auditCount("manifest-write", in: model.files.directory)
        try key(36, "\r", .command, in: sheet)
        try await wait("preview without submission") { observations[.creationSubmit]?.message == "ready" }
        try checkControls([.creationSubmit], in: sheet)
        try captureFixture(sheet, "creation-preview")
        try key(36, "\r", .command, in: sheet)
        try await Task.sleep(for: .milliseconds(180))
        try require(try auditCount("manifest-write", in: model.files.directory) == initial &&
                    auditCount("manifest-dry-run", in: model.files.directory) == 1, "Command-Return must only preview once")
        try key(53, "\u{1b}", [], in: sheet)
        try await wait("return to creation draft") { creationEditor(sheet.contentView)?.string == manifest }
        try key(53, "\u{1b}", [], in: sheet)
        try await wait("confirm discarding creation draft") { sheet.attachedSheet != nil }
        if let alert = sheet.attachedSheet { try key(53, "\u{1b}", [], in: alert) }
        try await wait("draft preserved after cancelling discard") {
            sheet.attachedSheet == nil && creationEditor(sheet.contentView)?.string == manifest
        }
        guard let batchEditor = creationEditor(sheet.contentView), sheet.makeFirstResponder(batchEditor) else {
            throw DesktopReadError("Creation editor did not return")
        }
        try await verifyBatch(window: window, sheet: sheet, workspace: workspace, model: model,
                              batchEditor: batchEditor, initial: initial, locate: false)
        print("PASS native creation shortcut, draft protection, preview-only Command-Return, Escape and discard confirmation")
        // The sheet may detach before the workbench becomes key again.
        try await focus(window, before: "template creation")
        try require(workspace.canPresentResourceCreation, "Creation still blocked after dismissing the batch")
        workspace.presentResourceCreation(.template(.deployments))
        try await wait("template editor") { window.attachedSheet?.isKeyWindow == true && observations[.templateName] != nil }
        guard let form = window.attachedSheet else { throw DesktopReadError("Missing template sheet") }
        func choose(_ element: Element) async throws {
            try await waitForStableFrame(element, in: form)
            try clickButton(element, in: form)
        }
        try await choose(.templateName)
        try await wait("template field editor") { (form.firstResponder as? NSTextView)?.isFieldEditor == true }
        guard let name = form.firstResponder as? NSTextView else { throw DesktopReadError("No template name field") }
        name.insertText("created-from-form", replacementRange: NSRange(location: 0, length: name.string.utf16.count))
        try await wait("updated form field") { observations[.templateGenerate]?.message == "created-from-form" }
        try await choose(.templateGenerate)
        try await wait("editable template") { creationEditor(form.contentView)?.string.contains("created-from-form") == true }
        let original = creationEditor(form.contentView)?.string
        observations[.templateGenerate] = nil
        try await choose(.templateReturn)
        try await wait("retained form field") { observations[.templateGenerate]?.message == "created-from-form" }
        try await choose(.templateGenerate)
        try await wait("unchanged YAML") { creationEditor(form.contentView)?.string == original }
        guard let manual = creationEditor(form.contentView) else { throw DesktopReadError("Missing generated YAML") }
        manual.insertText("\ncustomField: keep-me\n", replacementRange: NSRange(location: manual.string.utf16.count, length: 0))
        try await wait("manual changes block lossy conversion") { observations[.templateReturn]?.message == "manual" }
        try await choose(.templateReturn)
        try await Task.sleep(for: .milliseconds(180))
        try require(creationEditor(form.contentView)?.string.contains("keep-me") == true, "Manual YAML edit lost during conversion")
        workspace.dialogs.resourceCreation = nil
        try await wait("template dismissal") { window.attachedSheet == nil && !workspace.dialogs.editorSession.hasDraft }
        print("PASS Deployment form and YAML round trip, manual field preservation")
    }

    private static func verifyBatch(window: NSWindow, sheet: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel,
                                    batchEditor: NSTextView, initial: Int, locate: Bool) async throws {
        let batch = (1...5).map { "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: ui-batch-\($0)}" }
            .joined(separator: "\n---\n")
        var refreshes = 0
        let changes = workspace.maintenance.workloadChanged.sink { _ in refreshes += 1 }
        defer { changes.cancel() }
        observations[.creationSubmit] = nil
        batchEditor.insertText(batch, replacementRange: NSRange(location: 0, length: batchEditor.string.utf16.count))
        func press(_ element: Element) async throws {
            try await waitForStableFrame(element, in: sheet)
            try clickButton(element, in: sheet)
        }
        func selectPassingItems() async throws {
            try await wait("block submission with a rejected document") { observations[.creationSubmit]?.message == "blocked" }
            try await press(.creationPartial)
            try await wait("explicit partial approval") { observations[.creationSubmit]?.message == "ready" }
        }
        try await press(.creationPreview)
        try await selectPassingItems()
        try require(try auditCount("manifest-write", in: model.files.directory) == initial, "Batch preview wrote live data")
        try await press(.creationSubmit)
        try await wait("one refresh and individual results") { refreshes == 1 && observations[.creationRetry] != nil }
        let outcomes = workspace.maintenance.records.prefix(5).map(\.outcome)
        try require(outcomes == [.failed, .skipped, .failed, .succeeded, .succeeded],
                    "Expected two successful writes followed by conflict, stop and rejected item")
        observations[.creationSubmit] = nil
        try await press(.creationRetry)
        try await selectPassingItems()
        try await press(.creationSubmit)
        try await wait("retry third item") { (try? auditCount("manifest-write", resource: "ui-batch-3", in: model.files.directory)) == 2 }
        try await press(.creationStop)
        try await wait("stop after in-flight write") { refreshes == 2 }
        for index in 1...2 {
            try require(try auditCount("manifest-write", resource: "ui-batch-\(index)", in: model.files.directory) == 1,
                        "Retry repeated successful writes")
        }
        try require(try auditCount("manifest-write", resource: "ui-batch-4", in: model.files.directory) == 0,
                    "Stop failed to prevent a queued write")
        try require(workspace.maintenance.records.prefix(3).map(\.outcome) == [.failed, .skipped, .succeeded],
                    "An in-flight write should finish verification after stop")
        print("PASS native five-item batch, explicit partial approval, stop, per-item results, retry and one refresh per batch")
        if locate {
            try await press(.creationLocate)
            try await wait("locate verified batch result") { workspace.selectedRow?.reference.uid == "desktop-ui-batch-3" }
            print("PASS locate a verified batch result by UID")
        } else {
            workspace.dialogs.resourceCreation = nil
        }
        try await wait("close creation fixture") { window.attachedSheet == nil && !workspace.dialogs.editorSession.hasDraft }
    }

    private static func verifyCreationProtection(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        guard let connection = workspace.connection else { throw DesktopReadError("No fixture connection") }
        workspace.presentResourceCreation(.blank)
        try await wait("new batch editor") { creationEditor(window.attachedSheet?.contentView) != nil }
        guard let sheet = window.attachedSheet, let view = creationEditor(sheet.contentView), sheet.makeFirstResponder(view) else {
            throw DesktopReadError("No batch editor")
        }
        try await verifyBatch(window: window, sheet: sheet, workspace: workspace, model: model,
                              batchEditor: view, initial: 0, locate: true)
        workspace.dialogs.resourceCreation = .init(connection: connection, generation: workspace.connectionGeneration,
            namespace: workspace.namespace, configured: workspace.configuredNamespaces, accessIdentity: workspace.inventoryAccess.identity,
            source: .duplicate(.init(kind: .secrets, name: "sample", namespace: "qa", uid: "sample-secret")))
        try await wait("copy requires explicit Secret consent") { observations[.secretConsent]?.message == "protected" }
        guard let consent = window.attachedSheet else { throw DesktopReadError("Missing Secret consent") }
        try require(creationEditor(consent.contentView) == nil, "Secret leaked to an editor")
        workspace.dialogs.resourceCreation = nil
        try await wait("dismiss Secret consent") { window.attachedSheet == nil }
        workspace.setKind(.namespaces)
        try await wait("namespace deletion fixture") { workspace.hasVisibleInventory && workspace.rows.contains { $0.name == "qa" } }
        guard let row = workspace.rows.first(where: { $0.name == "qa" }) else { throw DesktopReadError("Missing namespace") }
        workspace.presentResourceMutation(.delete, for: row)
        try await wait("namespace confirmation field") { observations[.riskName]?.message == "qa" }
        guard let deletion = window.attachedSheet else { throw DesktopReadError("Missing namespace deletion review") }
        try await enter("other", in: .riskName, sheet: deletion)
        try require(observations[.namespaceApproval]?.message == "blocked", "Wrong namespace enabled deletion")
        try await enter("qa", in: .riskName, sheet: deletion)
        try await wait("correct namespace approval") { observations[.namespaceApproval]?.message == "ready" }
        workspace.dialogs.resourceMutation = nil
        try await wait("dismiss namespace confirmation") { window.attachedSheet == nil }
        print("PASS protected Secret duplication and exact namespace deletion confirmation")
        var policy = model.operationPolicy(for: connection)
        policy.confirmDeletion = true
        try require(model.saveContextSettings(displayName: nil, readOnly: nil, operationPolicy: policy,
                                              for: model.contextScope(for: connection.context)), "Enable protected deletion")
        guard let menuScope = model.kubernetesLookupScope else { throw DesktopReadError("Missing configuration scope") }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 610),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let menu = KubernetesConfigurationEditor(model: model, resource: .init(kind: .configMap, name: "menu-probe"),
                                                  scope: menuScope, operation: .delete, back: {}, onCompleted: {})
        panel.contentView = NSHostingView(rootView: menu)
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        try await wait("menu configuration protection") { observations[.riskName]?.message == "menu-probe" }
        try require(observations[.menuApproval]?.message == "blocked", "Menu deletion must require the resource name")
        try await enter("menu-probe", in: .riskName, sheet: panel)
        try await wait("menu approval") { observations[.menuApproval]?.message == "ready" }
        print("PASS menu configuration deletion uses the context confirmation policy")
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
        do {
            try await wait("batch table focus") {
                guard let list = table(in: window.contentView) else { return false }
                return window.makeFirstResponder(list) && window.isKeyWindow && !workspace.resourceSearchActive
            }
        } catch {
            let list = table(in: window.contentView)
            throw DesktopReadError("Batch focus timeout (active=\(NSApp.isActive), key=\(window.isKeyWindow), table=\(list != nil), responder=\(window.firstResponder === list), filter=\(workspace.resourceSearchActive)).")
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
        if ProcessInfo.processInfo.environment["LEODECK_TEST_FINDER_ONLY"] == "1" {
            // Time just the synchronous event and overlay installation, before the focus polling interval.
            let start = ContinuousClock.now
            try key(40, "k", .command)
            let elapsed = start.duration(to: .now)
            try require(workspace.resourceFinder != nil, "Command-K did not install the Finder overlay")
            print("Finder Command-K event to overlay installation: \(elapsed)")
            try await wait("default Finder focus") { !workspace.resourceSearchActive && window.firstResponder is NSTextView }
            try key(53, "\u{1b}")
            try await wait("return from default Finder") {
                workspace.resourceFinder == nil && workspace.resourceSearchActive && window.firstResponder is NSTextView
            }
        }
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
        for attempt in 1...3 {
            try await openFinder()
            try key(53, "\u{1b}")
            try await wait("Escape closes Finder (\(attempt))") { workspace.resourceFinder == nil }
            try await wait("Escape restores filter focus (\(attempt))") {
                workspace.resourceSearchActive && window.firstResponder is NSTextView
            }
        }
        workspace.setBatchMode(true)
        guard let marked = workspace.visibleRows.first else { throw DesktopReadError("Missing background Pod") }
        workspace.mark(marked, enabled: true)
        try require(workspace.batchMarks == [marked.id], "Could not seed batch selection behind Finder")
        try await openFinder()
        guard let editor = window.firstResponder as? NSTextView else { throw DesktopReadError("No Finder field editor") }
        editor.insertText("api-02", replacementRange: NSRange(location: NSNotFound, length: 0))
        do {
            try await wait("identical Pod names across verified namespaces") {
                observations[.finderDuplicates]?.message == "2"
            }
        } catch {
            throw DesktopReadError("Finder duplicate search timed out. " + (observations[.finderState]?.message ?? "No Finder state"))
        }
        try key(36, "\r")
        try await wait("confirmation for duplicate names") {
            observations[.finderDuplicates]?.message == "confirm"
        }
        try require(workspace.resourceFinder != nil && workspace.foundResource == nil, "Return opened an ambiguous Pod")
        try captureFixture(window, "finder-confirmation")
        try key(125, "\u{f701}", [.function, .numericPad])
        try key(36, "\r")
        try await wait("explicit Finder target") { workspace.resourceFinder == nil && workspace.foundResource != nil }
        try require(workspace.foundResource?.reference.uid == "desktop-qa-Pod-api-02" && workspace.namespace.isAggregate,
                    "Finder opened the wrong same-name Pod or changed the workspace scope")
        try await wait("focused back action") {
            observations[.compactBack]?.message == "focused" && !(window.firstResponder is NSTextView)
        }
        try checkControls([.compactBack], in: window)
        try captureFixture(window, "compact-pod")
        try key(0, "a", [.command, .shift])
        try require(workspace.batchMarks == [marked.id], "Select all reached a hidden batch list")
        guard let found = workspace.foundResource, let connection = workspace.connection else {
            throw DesktopReadError("Missing compact Pod inspection")
        }
        let service = DesktopResourceReference(kind: .services, name: "api", namespace: "qa", uid: "desktop-qa-Service-api")
        let endpointReads = try auditCount("list", resource: "endpointslices", in: model.files.directory)
        observations[.relationBack] = nil
        observations[.inspectorLoaded] = nil
        workspace.inspectRelation(service, from: found.reference, in: connection)
        try await wait("focused Service relation back action") {
            workspace.inspectedResource == service && observations[.relationBack]?.message == "focused"
        }
        try checkControls([.relationBack], in: window)
        try await wait("rendered Service backends") {
            observations[.inspectorLoaded]?.message == service.uid
        }
        try require(try auditCount("list", resource: "endpointslices", in: model.files.directory) == endpointReads + 1,
                    "Expected one EndpointSlice lookup for the Service")
        try captureFixture(window, "compact-service")
        observations[.compactBack] = nil
        try key(53, "\u{1b}")
        try await wait("Escape returns to the original Pod") {
            workspace.relationInspection == nil && workspace.inspectedResource == found.reference && workspace.isInspectorVisible
        }
        try await wait("back button refocused on original Pod") { observations[.compactBack]?.message == "focused" }
        try key(53, "\u{1b}")
        try await wait("Escape returns to the resource list") { !workspace.isInspectorVisible }
        try require(workspace.batchMarks == [marked.id], "Inspector navigation cleared hidden batch marks")
        workspace.setBatchMode(false)
        workspace.showResourceInspector()
        try await wait("reopened compact inspector") { workspace.isInspectorVisible && !workspace.resourceSearchActive }
        controller.findInWorkspace()
        try await wait("Find focuses the visible filter") {
            !workspace.isInspectorVisible && workspace.resourceSearchActive && window.firstResponder is NSTextView
        }
        print("PASS compact Pod to Service and back, visible filter focus and hidden batch shortcut isolation")
        workspace.dismissFoundResource()
        try require(workspace.setNamespace(.named("qa")), "Failed to return to QA")
        try await wait("QA Pod inventory") { workspace.rows.count == 4 && !workspace.loading }
        print("PASS Control-K, Finder keyboard disambiguation, scoped Pod identity and compact inspector return")

        guard let root = workspace.rows.first(where: { $0.reference == found.reference }) else {
            throw DesktopReadError("Missing QA Pod for XRay")
        }
        workspace.openXRay(root)
        guard let tree = workspace.xrayRequest else { throw DesktopReadError("Could not open XRay") }
        try await wait("dependency tree detail") {
            workspace.xrayRowRevision == workspace.revision && workspace.xrayRow?.reference == root.reference
        }
        let initialRevision = workspace.revision
        workspace.refresh()
        try await wait("refreshed dependency tree detail") {
            workspace.revision != initialRevision && workspace.xrayRowRevision == workspace.revision
                && workspace.xrayRow?.reference == root.reference
        }
        try captureFixture(window, "dependency-tree")
        observations[.compactBack] = nil
        workspace.inspectXRay(root.reference, request: tree)
        try await wait("dependency tree compact inspector") {
            workspace.isInspectorVisible && observations[.compactBack]?.message == "focused"
        }
        try key(53, "\u{1b}")
        try await wait("Escape returns to dependency tree") {
            !workspace.isInspectorVisible && workspace.xrayRequest == tree
        }
        workspace.closeXRay()
        try await wait("back to QA Pod inventory") { workspace.hasVisibleInventory && !workspace.loading }
        print("PASS XRay refresh preserves UID and Escape returns from compact detail to the same tree")
    }

    private static func verifyGroupLogs(window: NSWindow, workspace: DesktopWorkspace, fixture: URL) async throws {
        let flag = fixture.appendingPathComponent("group-logs")
        try Data().write(to: flag)
        defer {
            try? FileManager.default.removeItem(at: flag)
            for session in workspace.logs { workspace.closeLog(session) }
            workspace.hideSessions()
            workspace.closeRightPane()
            workspace.setKind(.pods)
            workspace.refresh()
        }
        workspace.hideSessions()
        workspace.closeRightPane()
        workspace.setKind(.pods)
        workspace.resetListFilters()
        workspace.groupPodsByWorkload = true
        workspace.refresh()
        window.makeFirstResponder(nil)
        window.makeKeyAndOrderFront(nil)
        let deployment = "desktop-qa-Deployment-api"
        let revision = "desktop-qa-ReplicaSet-api-green"
        let pod = "desktop-qa-Pod-api-01"

        func cell(_ id: String, in view: NSView?) -> CGRect? {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
            if (view as? DesktopGroupLogTarget.Marker)?.target?.owner.uid == id
                || (view as? DesktopResourceRowIdentity.Marker)?.rowID == id {
                let frame = view.convert(view.bounds.intersection(view.visibleRect), to: nil)
                return frame.isEmpty ? nil : frame
            }
            for child in view.subviews {
                if let frame = cell(id, in: child) { return frame }
            }
            return nil
        }
        func visible(_ id: String) -> Bool { cell(id, in: window.contentView) != nil }
        func press(_ id: String, double: Bool = false, arrow: Bool = false) async throws {
            if !window.isKeyWindow || !NSApp.isActive {
                try await focus(window, before: "group log row " + id)
            }
            var previous: CGRect?
            try await wait("stable log target \(id) in \(workspace.kind)") {
                let current = cell(id, in: window.contentView)
                defer { previous = current }
                return current != nil && current == previous && window.isKeyWindow
            }
            guard let bounds = previous else { throw DesktopReadError("Missing target " + id) }
            // The Deployment cell also has an icon between disclosure and title.
            let disclosureX = bounds.minX - (workspace.kind == .deployments ? 47 : 13)
            let point = NSPoint(x: arrow ? disclosureX : bounds.midX, y: window.frame.height - bounds.midY)
            try click(point, in: window)
            if double { try click(point, in: window, count: 2) }
        }
        func active(_ id: String) -> Bool {
            workspace.logs.contains { $0.id == workspace.activeLog && $0.target.uid == id } &&
                workspace.sessionTab == .logs && workspace.panes.sessionsVisible
        }
        func pressShortcut(_ id: String) async throws {
            if !window.isKeyWindow { try await focus(window, before: "group log shortcut " + id) }
            let selection = workspace.selection
            let existing = workspace.logs.contains { $0.target.uid == id }
            let count = workspace.logs.count + (existing ? 0 : 1)
            var previous: CGRect?
            try await wait("stable shortcut target " + id) {
                let current = cell(id, in: window.contentView)
                defer { previous = current }
                return current != nil && current == previous && window.isKeyWindow
            }
            guard let bounds = previous, let content = window.contentView
            else { throw DesktopReadError("No shortcut marker for " + id) }
            // Dispatch each move before AppKit can coalesce it with the next one.
            // Resolve the live row each time since SwiftUI can replace its marker.
            @discardableResult
            func hover(_ entering: Bool) throws -> DesktopGroupLogTarget.Marker {
                let center = NSPoint(x: bounds.midX, y: bounds.midY)
                guard let marker = DesktopGroupLogTarget.marker(in: content, at: center),
                      marker.target?.owner.uid == id else { throw DesktopReadError("Missing live marker for " + id) }
                guard let event = NSEvent.mouseEvent(with: .mouseMoved,
                    location: NSPoint(x: entering ? bounds.midX : bounds.minX - 4, y: bounds.midY), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
                else { throw DesktopReadError("No hover event") }
                NSApp.sendEvent(event)
                try require(marker.shortcut.isHidden != entering, "Unexpected native mouse hover \(entering) on " + id)
                return marker
            }
            try hover(false)
            try hover(true)
            try hover(false)
            let marker = try hover(true)
            let icon = marker.shortcut.convert(marker.shortcut.bounds, to: nil)
            try require(!marker.shortcut.isHidden && marker.shortcut.image != nil && !icon.isEmpty &&
                        bounds.contains(icon) && cell(id, in: content) == bounds,
                        "Hover moved the group label or clipped its shortcut.")
            // The window monitor consumes this shortcut on mouse-down. Keep it
            // adjacent to the hover so unrelated pointer moves cannot hide it.
            try click(NSPoint(x: icon.midX, y: window.frame.height - icon.midY), in: window, synchronous: true)
            try await wait("single-click group shortcut " + id) {
                active(id) && workspace.logs.contains { $0.target.uid == id && $0.output.contains("desktop fixture ready") }
            }
            try require(workspace.selection == selection && workspace.logs.count == count && !workspace.isInspectorVisible,
                        "A shortcut changed selection, opened the inspector or duplicated logs.")
            workspace.hideSessions()
        }

        try await wait("Pod deployment ownership") { workspace.podReplicaSets.count == 2 && visible(deployment) }
        workspace.selection = nil
        try await press(deployment, double: true)
        try await wait("collapsed group logs") {
            active(deployment) && workspace.logs.first?.output.contains("desktop fixture ready") == true
        }
        if workspace.shows(.aiAssistant) {
            try await wait("group log summary follows the active buffer") {
                guard let group = workspace.focusedGroup, group.visible > 0 else { return false }
                return group.id == workspace.activeLog && group.errors.isEmpty &&
                    workspace.pageSuggestion?.item == workspace.groupSuggestion(group) && workspace.aiPageTarget == nil
            }
            print("PASS group guidance follows the visible buffer without targeting the background inspector")
        }
        try require(workspace.logs.count == 1 && !visible(revision) && workspace.selection == nil,
                    "Opening the collapsed group changed the disclosure or selection.")
        workspace.hideSessions()
        try await pressShortcut(deployment)
        try require(!visible(revision), "A shortcut expanded the collapsed group.")
        try await press(deployment, arrow: true)
        try await wait("arrow expands group") { visible(revision) }
        try await press(deployment)
        try await wait("single-click collapses group") { !visible(revision) }
        try await press(deployment)
        try await wait("single-click expands group") { visible(revision) }
        try require(!workspace.panes.sessionsVisible, "A single click unexpectedly opened logs.")
        try await press(revision, double: true)
        try await wait("revision logs") { active(revision) && workspace.logs.count == 2 }
        workspace.hideSessions()
        try await pressShortcut(revision)
        try require(!visible(pod), "A shortcut expanded the revision.")
        try await press(revision)
        try await wait("revision expands") { visible(pod) }
        try await press(pod)
        try await wait("single Pod opens inspector") { workspace.isInspectorVisible && workspace.selection == pod }
        try require(!workspace.panes.sessionsVisible, "Single-clicking a Pod also opened logs.")
        workspace.closeRightPane()
        try await press(pod, double: true)
        try await wait("existing single Pod double click") { active(pod) && workspace.logs.count == 3 }
        workspace.hideSessions()
        try await press(deployment, double: true)
        try await wait("reuse expanded group") { active(deployment) }
        func sourceLink(in view: NSView?) -> (NSTextView, Any, Int)? {
            guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let scroll = view as? NSScrollView, scroll.identifier?.rawValue == "desktopLogConsole",
               let text = scroll.documentView as? NSTextView, let storage = text.textStorage {
                let index = (text.string as NSString).range(of: "api-01").location
                if index != NSNotFound, let link = storage.attribute(.link, at: index, effectiveRange: nil) {
                    return (text, link, index)
                }
            }
            for child in view.subviews {
                if let link = sourceLink(in: child) { return link }
            }
            return nil
        }
        try await wait("clickable group log source") { sourceLink(in: window.contentView) != nil }
        guard let (text, link, index) = sourceLink(in: window.contentView) else {
            throw DesktopReadError("Missing Pod link")
        }
        text.clicked(onLink: link, at: index)
        try await wait("source link reuses Pod tab") { active(pod) && workspace.logs.count == 3 }
        workspace.hideSessions()
        try await wait("preserved disclosure and selection") { visible(pod) && workspace.selection == pod }

        workspace.setKind(.deployments)
        try await wait("Deployment with revisions") { workspace.replicasByDeployment.values.first?.count == 2 }
        try await press(deployment, double: true)
        try await wait("reuse group from Deployments") { active(deployment) }
        try require(workspace.expandedDeployments.isEmpty && !workspace.isInspectorVisible,
                    "Double-click opened an inspector or expanded the Deployment.")
        workspace.hideSessions()
        try await pressShortcut(deployment)
        try require(workspace.expandedDeployments.isEmpty, "A shortcut expanded the Deployment.")
        guard let parent = workspace.rows.first?.reference else { throw DesktopReadError("Missing Deployment") }
        try await press(deployment, arrow: true)
        try await wait("Deployment disclosure opens revisions") { workspace.expandedDeployments.contains(parent) }
        try await press(revision, double: true)
        try await wait("reuse revision from Deployments") { active(revision) }
        try require(workspace.logs.count == 3 && workspace.expandedDeployments.contains(parent),
                    "Opening a ReplicaSet duplicated sessions or collapsed the parent.")
        workspace.hideSessions()
        if let tab = workspace.logs.first(where: { $0.target.uid == revision }) { workspace.closeLog(tab) }
        try await pressShortcut(revision)
        try require(workspace.expandedDeployments.contains(parent), "A shortcut collapsed the Deployment.")
        workspace.setBatchMode(true)
        try await wait("batch mode disables shortcuts") { workspace.batchMode && !visible(deployment) }
        workspace.setBatchMode(false)
        print("PASS group hover shortcuts preserve disclosure, selection and log tabs on both pages")
        let eventReads = try auditCount("list", resource: "events", in: fixture)
        observations[.compactBack] = nil
        observations[.inspectorLoaded] = nil
        try await press(deployment)
        try await wait("Deployment single click") {
            workspace.isInspectorVisible && workspace.selection == deployment && observations[.compactBack]?.message == "focused"
        }
        try checkControls([.compactBack], in: window)
        try await wait("rendered Deployment events") {
            observations[.inspectorLoaded]?.message == deployment
        }
        try require(try auditCount("list", resource: "events", in: fixture) > eventReads,
                    "Deployment events did not perform a new lookup")
        try captureFixture(window, "compact-deployment")
        print("PASS native disclosures, Pod and group double clicks, compact inspector and cross-page log reuse")
        workspace.closeRightPane()
        workspace.openGroupLog(parent)
        try await verifyLiveLogUsage(window: window, workspace: workspace, owner: parent, fixture: fixture)
    }

    private static func verifyLiveLogUsage(window: NSWindow, workspace: DesktopWorkspace,
                                           owner: DesktopResourceReference, fixture: URL) async throws {
        let badge = Element.groupUsage(workspace.groupWindowNumber)
        guard let local = workspace.logs.first(where: { $0.groupOwners == [owner] }),
              let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: {
                  $0.indexOfItem(withTitle: studioText("新建工作台窗口")) >= 0
              }) else { throw DesktopReadError("Missing group or new workbench command.") }
        try await wait("zero usage with snapshots") { observations[badge]?.message == "0" }
        try checkControls([badge], in: window)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: studioText("新建工作台窗口")))
        try await wait("second desktop") { NSApp.keyWindow !== window && NSApp.keyWindow?.windowController is DesktopWindowController }
        guard let second = NSApp.keyWindow, let peer = (second.windowController as? DesktopWindowController)?.workspace else {
            throw DesktopReadError("Missing peer workbench.")
        }
        defer { second.close(); window.makeKeyAndOrderFront(nil) }
        try await wait("second workspace connection") { peer.connection != nil }
        peer.setKind(.deployments)
        peer.setNamespace(.named("qa"))
        try await wait("second Deployment inventory") { peer.rows.contains { $0.reference == owner } }
        peer.openGroupLog(owner)
        guard let remote = peer.logs.first(where: { $0.groupOwners == [owner] }) else {
            throw DesktopReadError("Missing same-name group.")
        }
        remote.setGroupLive(true)
        try await wait("three streams in another window") {
            remote.groupSnapshot?.succeeded == 3 && observations[badge]?.message == "3"
        }
        peer.hideSessions()
        local.setGroupLive(true)
        window.makeKeyAndOrderFront(nil)
        try await wait("same-name groups use six streams") {
            window.isKeyWindow && local.groupSnapshot?.succeeded == 3 && observations[badge]?.message == "6"
        }
        try require(local.groupWindowNumber != nil && local.groupWindowNumber != remote.groupWindowNumber,
                    "Workbenches sharing a context have identical log window labels.")
        let oldOutput = remote.output
        let oldSelection = workspace.selection
        let stop = Element.stopGroupUsage(remote.id)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        try clickButton(badge, in: window)
        func popover() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0.frame.width >= 350 }
        }
        try await wait("global usage list in the narrow workbench") {
            popover() != nil && observations[stop] != nil && observations[.stopGroupUsage(local.id)] != nil
        }
        guard let panel = popover() else { throw DesktopReadError("Missing live usage popover.") }
        let timer = Element.groupElapsed(remote.id)
        // The first tick can arrive during the popover's opening animation.
        // Measure a full tick with both controls in their final positions.
        let openingTime = observations[timer]?.message
        try await wait("live usage popover settles") {
            panel.isVisible && panel.alphaValue == 1 && observations[timer]?.message != openingTime
        }
        try checkControls([stop, .stopGroupUsage(local.id), timer, .groupElapsed(local.id)], in: panel)
        guard let firstTime = observations[timer]?.message, firstTime.range(of: #"^\d{2,}:\d{2}:\d{2}$"#,
                                                                         options: .regularExpression) != nil else {
            throw DesktopReadError("A live session has no elapsed time.")
        }
        let firstStop = try bounds(of: stop)
        try await wait("elapsed time advances while the usage panel is open") {
            (observations[timer]?.message ?? "") > firstTime
        }
        try require(observations[stop]?.frame == firstStop && observations[badge]?.message == "6",
                    "A clock tick moved the stop button or changed live usage.")
        print("PASS native elapsed timers advance independently of log output without moving controls")
        try clickButton(stop, in: panel)
        try click(NSPoint(x: firstStop.midX, y: firstStop.midY), in: panel, count: 2)
        try await wait("stop only the background group") {
            remote.state == .stopped && observations[badge]?.message == "3"
        }
        try require(local.running && workspace.activeLog == local.id && workspace.selection == oldSelection
                    && !oldOutput.isEmpty && remote.output == oldOutput && peer.activeLog == remote.id
                    && !peer.panes.sessionsVisible && peer.logs.count == 1,
                    "Stopping a hidden session changed the active tab, selection, visibility or retained logs.")
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.2))
        try require(local.running, "Double-clicking a stop button also stopped the row that moved into its place.")
        try clickButton(.stopGroupUsage(local.id), in: panel)
        try await wait("stop last group and update badge") { local.state == .stopped && observations[badge]?.message == "0" }
        try require(!local.output.isEmpty && workspace.logs.count == 3, "Stopping removed the tab or log output.")
        try clickButton(badge, in: window)
        try await wait("dismiss usage popover") { !panel.isVisible }
        print("PASS native cross-window live usage and targeted stop for identical hidden and active groups")

        // Six local container streams and three remote ones leave no room for
        // the two sources of the revision, even though one slot is still free.
        guard let revision = workspace.logs.first(where: { $0.target.kind == .replicasets }) else {
            throw DesktopReadError("Missing revision for the capacity warning.")
        }
        let sidecars = fixture.appendingPathComponent("log-sidecars")
        try Data().write(to: sidecars)
        defer { try? FileManager.default.removeItem(at: sidecars) }
        local.setGroupAllContainers(true)
        remote.start()
        try await wait("nine live container streams") {
            local.groupSnapshot?.succeeded == 6 && remote.groupSnapshot?.succeeded == 3
                && observations[badge]?.message == "9"
        }
        remote.selectGroupPod("api-01")
        remote.search = "fixture ready"
        let remoteBuffer = remote.outputID
        local.search = "desktop"
        let localBuffer = local.outputID
        let usage = DesktopGroupLogUsage.shared
        let reservations = usage.entries
        workspace.activeLog = revision.id
        let previous = revision.output
        revision.setGroupLive(true)
        let manage = Element.manageGroupUsage(revision.id)
        let retry = Element.retryGroupLive(revision.id)
        let footerHint = Element.groupShortfall(revision.id)
        let panelHint = Element.panelShortfall(revision.id)
        func reflectsCapacity(_ used: Int, _ needed: Int, _ missing: Int, inPanel: Bool = false) -> Bool {
            guard let hint = revision.liveCapacityHint(used: usage.used),
                  hint.used == used, hint.needed == needed, hint.shortfall == missing,
                  observations[footerHint]?.message == hint.text else { return false }
            if !inPanel { return true }
            let expected = missing == 0
                ? studioText("本次需 \(needed) 路，额度已足够。关闭列表后可手动重试。")
                : studioText("本次需 \(needed) 路，还需从其他会话释放 \(missing) 路。")
            return observations[panelHint]?.message == expected
        }
        try await wait("capacity warning with manage and retry controls") {
            revision.groupSnapshot?.liveCapacityExceeded == true && observations[manage] != nil && observations[retry] != nil
                && reflectsCapacity(9, 2, 1)
        }
        try checkControls([manage, retry, footerHint], in: window)
        try require(!previous.isEmpty && revision.output == previous && !revision.groupLive, "Lost the fallback snapshot.")
        func openUsage(from button: Element, lookingFor target: Element) async throws -> NSWindow {
            if !window.isKeyWindow { try await focus(window, before: "open live usage") }
            observations[target] = nil
            var last: CGRect?
            try await wait("stable layout for \(button)") {
                let frame = observations[button]?.frame
                defer { last = frame }
                return window.isKeyWindow && frame != nil && frame == last
            }
            let visible = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            try clickButton(button, in: window)
            func openedPanel() -> NSWindow? {
                NSApp.windows.first { $0.isVisible && !visible.contains(ObjectIdentifier($0)) && $0.frame.width >= 350 }
            }
            do {
                try await wait("usage panel from \(button)") { openedPanel() != nil && observations[target] != nil }
            } catch {
                throw DesktopReadError("Missing \(target) after \(button), frame \(String(describing: last)) → \(String(describing: observations[button]?.frame)), panel \(String(describing: openedPanel()?.frame)), item \(String(describing: observations[target]?.frame)), active \(workspace.activeLog == revision.id), used \(usage.used)")
            }
            guard let list = openedPanel() else { throw DesktopReadError("Usage panel dismissed early.") }
            return list
        }
        let jumpLocal = Element.jumpGroupUsage(local.id)
        let list = try await openUsage(from: manage, lookingFor: jumpLocal)
        try clickButton(jumpLocal, in: list)
        try await wait("same-window live jump") {
            !list.isVisible && workspace.activeLog == local.id && workspace.isSessionContentVisible && window.isKeyWindow
        }
        try require(local.outputID == localBuffer && local.search == "desktop" && workspace.selection == oldSelection
                    && usage.entries == reservations, "Jumping to a local group reconnected or reset it.")

        peer.openCommandHistory()
        second.miniaturize(nil)
        try await wait("minimized target window") { second.isMiniaturized && window.isKeyWindow }
        let jumpPeer = Element.jumpGroupUsage(remote.id)
        let otherList = try await openUsage(from: badge, lookingFor: jumpPeer)
        try clickButton(jumpPeer, in: otherList)
        try await wait("jump restores minimized workbench and hidden log pane") {
            !otherList.isVisible && second.isKeyWindow && !second.isMiniaturized && peer.isSessionContentVisible
                && peer.sessionTab == .logs && peer.activeLog == remote.id
        }
        try await Task.sleep(for: .milliseconds(350))
        try require(second.isKeyWindow && remote.outputID == remoteBuffer && remote.groupPod == "api-01"
                    && remote.search == "fixture ready" && local.running && workspace.activeLog == local.id
                    && usage.entries == reservations, "Remote jump lost focus or changed a running log.")
        print("PASS native same-window and minimized cross-window jumps preserve live streams, filters and focus")

        observations[manage] = nil
        observations[retry] = nil
        window.makeKeyAndOrderFront(nil)
        workspace.activeLog = revision.id
        try await wait("return to the blocked revision") {
            window.isKeyWindow && workspace.isSessionContentVisible && observations[manage] != nil && observations[retry] != nil
        }
        let manageList = try await openUsage(from: manage, lookingFor: stop)
        try await wait("manager shows one slot missing for two new streams") { reflectsCapacity(9, 2, 1, inPanel: true) }
        try checkControls([panelHint, stop, .groupElapsed(local.id)], in: manageList)
        try clickButton(stop, in: manageList)
        try await wait("release streams from warning") {
            remote.state == .stopped && reflectsCapacity(6, 2, 0, inPanel: true)
        }
        try require(!revision.running && revision.output == previous, "Capacity recovery should wait for manual retry.")
        try clickButton(badge, in: window)
        try await wait("dismiss manager for retry") { !manageList.isVisible }
        try clickButton(retry, in: window)
        try await wait("retry the revision after freeing capacity") {
            revision.groupLive && revision.groupSnapshot?.succeeded == 2 && revision.connectionIssue == nil && usage.used == 8
        }
        try require(workspace.activeLog == revision.id && local.running && local.outputID == localBuffer
                    && workspace.logs.count == 3, "Managing quota moved the selection or restarted another group.")
        print("PASS native capacity shortcut, targeted release and retry without leaving the blocked revision")

        // A live group can keep one healthy stream while another group claims
        // the slot released by a failed source. Only the failed source may retry.
        let deny = fixture.appendingPathComponent("deny-log-api-01")
        try Data().write(to: deny)
        defer { try? FileManager.default.removeItem(at: deny) }
        observations[manage] = nil
        revision.start()
        try await wait("partial live denial") {
            revision.groupSnapshot?.succeeded == 1 && revision.groupSnapshot?.failures.count == 1 && usage.used == 7
        }
        try require(observations[manage] == nil, "A permission error should not offer quota management.")
        try FileManager.default.removeItem(at: deny)
        remote.start()
        try await wait("another group uses the released slot") { remote.groupSnapshot?.succeeded == 3 && usage.used == 10 }
        let partialBuffer = revision.outputID
        revision.retryFailed()
        try await wait("capacity shortcut on failed-source retry") {
            revision.groupSnapshot?.retryCapacityExceeded == true && observations[manage] != nil
        }
        try require(revision.running && revision.diagnostics?.contains("Forbidden") == true,
                    "Retry discarded the original source failure.")
        let retryPanel = try await openUsage(from: manage, lookingFor: stop)
        try await wait("manager counts only the failed stream") { reflectsCapacity(10, 1, 1, inPanel: true) }
        try clickButton(stop, in: retryPanel)
        try await wait("release capacity for one source") { reflectsCapacity(7, 1, 0, inPanel: true) }
        try require(revision.diagnostics?.contains("Forbidden") == true && revision.groupSnapshot?.succeeded == 1,
                    "Releasing streams lost the underlying error or retried a source automatically.")
        print("PASS native live shortfall and manual retry hints in both the log footer and usage popover")
        try clickButton(badge, in: window)
        try await wait("close partial retry manager") { !retryPanel.isVisible }
        revision.retryFailed()
        try await wait("recover only the failed stream") {
            revision.groupSnapshot?.succeeded == 2 && revision.connectionIssue == nil && usage.used == 8
        }
        try require(revision.outputID == partialBuffer && local.outputID == localBuffer,
                    "Retrying one source reconnected an unaffected log.")
        print("PASS native quota management on partial retry retains other streams and original errors")

        guard let localEntry = usage.entries.first(where: { $0.sessionID == local.id }) else {
            throw DesktopReadError("Missing live group for sheet protection.")
        }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(sheet, completionHandler: nil)
        try await wait("modal workbench sheet") { window.attachedSheet === sheet }
        let blocked = !DesktopWindowController.revealGroupLog(localEntry)
        window.endSheet(sheet)
        try await wait("dismiss workbench sheet") { window.attachedSheet == nil }
        try require(blocked && workspace.activeLog == revision.id && local.running && usage.used == 8,
                    "A jump interrupted an open dialog or changed its selected log.")
        print("PASS native log jumps respect an open workbench sheet")
    }

    private static func verify(window: NSWindow, workspace: DesktopWorkspace, model: WorkbenchModel) async throws {
        try await prepareNarrowFixture(window: window, workspace: workspace, model: model)
        let frame = window.frame
        try await verifyResourceCreation(window: window, workspace: workspace, model: model)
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
        try await verifyCrashLoop(window: window, workspace: workspace, connection: connection, model: model)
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
        try await verifyGroupLogs(window: window, workspace: workspace, fixture: model.files.directory)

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
        try captureFixture(window, "catalog-recovery")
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

    private static func waitForStableFrame(_ element: Element, in window: NSWindow) async throws {
        var previous: CGRect?
        try await wait("stable frame for \(element)") {
            window.contentView?.layoutSubtreeIfNeeded()
            let frame = observations[element]?.frame
            defer { previous = frame }
            return frame?.isEmpty == false && frame == previous
        }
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

    /// Explicit opt-in only. The longer mode uses a synthetic Pod, never a user cluster.
    private static func verifyLiveTrace(_ window: NSWindow, _ workspace: DesktopWorkspace,
                                        _ model: WorkbenchModel, codex: String) async throws {
        guard let cli = AIAgentCLIInstallation(tool: .codex, path: codex) else { throw AIModelError.agentCLIUnsupported }
        let provider = try AIProviderConfiguration.agentCLI(.init(installation: cli))
        try await prepareConnection(workspace: workspace, model: model)
        try require(model.saveAIProvider(provider), "Could not select the test provider")
        workspace.setKind(.pods)
        workspace.panes.showingInspector = false
        workspace.panes.preferredAssistantWidth = 420
        window.setFrame(NSRect(x: 0, y: 0, width: 1370, height: 860), display: true)
        window.appearance = NSAppearance(named: .darkAqua)
        guard let path = ProcessInfo.processInfo.environment["LEODECK_DESKTOP_GUI_FIXTURE"] else {
            throw DesktopReadError("Missing test fixture")
        }
        let root = URL(fileURLWithPath: path)
        let long = FileManager.default.fileExists(atPath: root.appendingPathComponent("trace-kubectl.json").path)
        func reads() -> Int {
            (try? String(contentsOf: root.appendingPathComponent("trace-reads"), encoding: .utf8).split(separator: "\n").count) ?? 0
        }
        if long {
            try await wait("synthetic Pod") { workspace.rows.contains { $0.reference.name == "api-01" } }
            guard let row = workspace.rows.first(where: { $0.reference.name == "api-01" }),
                  row.reference.uid == "desktop-qa-Pod-api-01", let connection = workspace.connection,
                  connection.context.name == "desktop-fixture" else { throw DesktopReadError("Unexpected test target") }
            workspace.diagnose(row, in: connection)
        } else {
            try require(workspace.startAIChat(.general), "Missing general chat")
        }
        let assistant = workspace.aiAssistant
        let session = assistant.current
        try await wait("empty Codex conversation") {
            workspace.showsAssistantSidebar && assistant.snapshot != nil && observations[.aiShowTimeline] != nil
        }
        try clickButton(.aiShowTimeline, in: window)
        try await waitForStableFrame(.aiTraceMode, in: window)
        try clickButton(.aiTraceMode, in: window)
        try await Task.sleep(for: .milliseconds(200))

        func seconds() -> Double {
            // AppKit can defer layout for an occluded test window. Sample the
            // rendered timer after layout, never substitute the model clock.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return observations[.aiTraceClock]?.message.flatMap(Double.init) ?? -1
        }
        func resize(_ wide: Bool, _ name: String) async throws {
            window.setFrame(NSRect(x: 0, y: 0, width: wide ? 1370 : 1130, height: long ? 970 : 860), display: true)
            if wide { workspace.openAIWorkbench() } else { workspace.showQuickAssistant() }
            try await wait("trace width: " + name) {
                guard let frame = observations[.aiTraceGraph]?.frame else { return false }
                guard let viewport = observations[.aiProgressViewport]?.frame else { return false }
                return abs(viewport.width - frame.width - 24) < 2 &&
                    (wide ? frame.width > 1100 : (350...420).contains(frame.width))
            }
            try await waitForStableFrame(.aiTraceGraph, in: window)
            try require(assistant.page == .timeline && session === assistant.current, "Lost conversation while resizing")
            try checkControls([.aiTraceGraph, .aiTraceSearch, .aiTraceMode], in: window)
            let frame = try bounds(of: .aiTraceGraph)
            print("Observed \(name) graph \(frame.width) pt in \(try bounds(of: .aiProgressViewport).width) pt")
            try captureFixture(window, "live-" + name)
        }

        let prompts = long ? [
            "这个 Pod 当前运行状态如何？请依据证据简短回答。",
            "接着刚才的状态，当前容器就绪情况如何？",
            "这个 Pod 的重启次数说明什么？",
            "根据目前证据，能确定没有历史故障吗？",
            "结合之前的判断，当前就绪是否能证明流量可达？",
            "这个 Pod 的状态能否说明探针配置正确？",
            "现在这些证据能排除 CPU 限流吗？",
            "如果用户反馈超时，这个 Pod 还缺哪项证据？",
            "请归纳这个 Pod 已确认的事实和一个未知项。",
            "结合本次对话，给出这个 Pod 的简短交接结论和首要检查项。"
        ] : ["请用两句话解释 Kubernetes 就绪探针失败后，Pod 接收新流量会有什么变化。",
                       "接着上一个问题，如果换成存活探针失败，处理方式有什么不同？请用两句话比较。"]
        for (i, prompt) in prompts.enumerated() {
            if long && (i == 0 || assistant.isStale || i.isMultiple(of: 2)) {
                assistant.refresh()
                await session.task?.value
                try require(assistant.snapshot != nil && assistant.phase == .idle, "Failed to refresh synthetic Pod")
            }
            assistant.question = prompt
            let priorReads = reads()
            guard let draft = assistant.preview(for: provider), draft.canSend,
                  long ? (draft.input.chatMode == nil && !draft.input.evidence.isEmpty && priorReads > 0 &&
                          (i == 0 || !draft.plan.included.isEmpty)) :
                         (draft.input.chatMode == AIChatMode.general.rawValue && draft.input.evidence.isEmpty && draft.historyCount == i),
                  draft.messages.allSatisfy({ !$0.content.contains("desktop-fixture") && !$0.content.contains("127.0.0.1") }) else {
                throw DesktopReadError("Unexpected live test input at round \(i+1), audit count \(priorReads)")
            }
            assistant.sendConfirmed(configuration: provider, historical: false, preview: draft)
            guard let task = session.task else { throw DesktopReadError("Test request did not start") }
            try await wait("real model invocation") { assistant.timeline.attempts.last?.wasCalled == true || assistant.phase == .idle }
            let baseline = max(seconds(), assistant.timeline.attempts.dropLast().reduce(0) { $0 + $1.duration })
            try await wait("live duration changes") {
                seconds() > baseline + 0.4 || assistant.phase == .idle
            }
            let before = seconds()
            if assistant.phase == .sending, i < 2 || i == prompts.count - 1 {
                try await resize(i != 1, i == 0 ? "waiting-wide" : i == 1 ? "waiting-sidebar" : "waiting-last")
            }
            try await wait("clock continues across layout change") { seconds() > before + 0.3 || assistant.phase == .idle }
            let advanced = assistant.phase == .sending && before > baseline + 0.4 && seconds() > before + 0.3
            print("Observed round \(i+1) total \(before) → \(seconds()) s")
            await task.value
            guard let attempt = assistant.timeline.attempts.last, attempt.outcome == .success,
                  attempt.channel == .codex, assistant.turns.count == i+1 else {
                throw DesktopReadError("Codex test did not complete: " + (assistant.issue ?? "unknown"))
            }
            try require(advanced, "Stalled trace at round \(i+1), baseline \(baseline), displayed \(before), visible \(window.occlusionState.contains(.visible)), timeline \(assistant.page == .timeline)")
            if long {
                try require(attempt.reads.count == 1 && attempt.reads.first?.result == .verified && reads() == priorReads + 1,
                            "Pod read audit mismatch")
            }
            print("PASS live Codex round \(i+1) · \(attempt.duration)s · history \(draft.historyCount) · \(attempt.steps.map(\.phase))")
        }
        let beforePlayback = reads()
        assistant.question = "草稿保留检查"
        try await resize(true, "complete")
        if let last = AIConversationTimeline.Execution(assistant.timeline).events.last {
            try await waitForStableFrame(.aiTraceEvent(last.id), in: window)
            try checkControls([.aiTraceEvent(last.id)], in: window)
        }
        if long {
            let trace = AIConversationTimeline.Execution(assistant.timeline)
            let tools = trace.events.filter { $0.read != nil }
            try checkControls([.aiTracePrevious, .aiTraceNext], in: window)
            try clickButton(.aiTracePrevious, in: window)
            try await wait("previous trace page") { session.tracePresentation.anchorIndex < trace.events.count - 1 }
            try await waitForStableFrame(.aiTraceNext, in: window)
            try clickButton(.aiTraceNext, in: window)
            try await wait("latest trace page") { session.tracePresentation.anchorIndex >= trace.events.count - 10 }
            try require(tools.count == prompts.count && tools.allSatisfy { $0.duration > 0 }, "Missing tool timings")
            try await enter("kubectl", in: .aiTraceSearch, sheet: window)
            try await wait("tools only") { observations[.aiTraceCount]?.message == String(tools.count) }
            let target = tools[0].id
            try await waitForStableFrame(.aiTraceEvent(target), in: window)
            try clickButton(.aiTraceEvent(target), in: window)
            try await wait("tool details") { observations[.aiTraceEvent(target)]?.message == "expanded" }
            try await Task.sleep(for: .milliseconds(250))
            try captureFixture(window, "live-tool")
            try await resize(false, "tool-sidebar")
            try require(session.tracePresentation.selected == target && session.tracePresentation.search == "kubectl",
                        "Tool selection lost when resizing")
            try await resize(true, "tool-wide")
            session.tracePresentation.speed = 4
            print("PASS \(tools.count) verified kubectl reads, \(trace.events.count) events, \(trace.duration) s total")
        }
        try await waitForStableFrame(.aiTracePlay, in: window)
        try clickButton(.aiTracePlay, in: window)
        let firstRound = assistant.timeline.attempts[0].duration
        try await wait("replay time") { seconds() > min(3, firstRound * 0.4) && observations[.aiTracePlay]?.message == "playing" }
        let played = seconds()
        try await resize(false, "replay-sidebar")
        try await waitForStableFrame(.aiTracePlay, in: window)
        let play = try bounds(of: .aiTracePlay)
        let graph = try bounds(of: .aiTraceGraph)
        try require(play.width > 50 && play.maxX <= graph.maxX + 1, "Clipped sidebar replay button")
        try await wait("continuous replay") { seconds() > played + 0.3 && observations[.aiTracePlay]?.message == "playing" }
        try clickButton(.aiTracePlay, in: window)
        try await wait("paused replay") { observations[.aiTracePlay]?.message == "ready" }
        let paused = seconds()
        try await resize(true, "paused-wide")
        try await Task.sleep(for: .milliseconds(350))
        try require(paused > played && seconds() == paused, "Pause lost across resize")
        try clickButton(.aiTracePlay, in: window)
        try await wait("resume from cursor") { seconds() > paused + 0.3 && observations[.aiTracePlay]?.message == "playing" }
        print("PASS replay across window changes \(played) → \(paused) (paused) → \(seconds()) s")
        let timeout = ContinuousClock.now + .seconds(180)
        let checkpoint = long ? AIConversationTimeline.Execution(assistant.timeline).duration * 0.84 :
            firstRound + assistant.timeline.attempts[1].duration * 0.4
        var secondRoundShown = false
        while observations[.aiTracePlay]?.message == "playing" {
            if !secondRoundShown, seconds() > checkpoint {
                try captureFixture(window, "live-replay-wide")
                secondRoundShown = true
            }
            guard .now < timeout else { throw DesktopReadError("Playback timed out") }
            try await Task.sleep(for: .milliseconds(150))
        }
        try require(secondRoundShown && session.tracePresentation.cursor == nil && !session.tracePresentation.playing &&
                    reads() == beforePlayback && assistant.timeline.attempts.count == prompts.count && assistant.turns.count == prompts.count && assistant.question == "草稿保留检查" &&
                    observations[.aiTraceCount]?.message == String(AIConversationTimeline.Execution(assistant.timeline).events.count),
                    "Playback changed the request history or the draft")
        assistant.page = .conversation
        try await waitForStableFrame(.aiComposer, in: window)
        try await Task.sleep(for: .milliseconds(350))
        try captureFixture(window, "live-chat")
        print("PASS real conversation retained all replies and draft, no new attempts or reads")
    }

    private static func verifyExecutionTrace() async throws {
        let provider = try AIProviderConfiguration.api(.init(address: "https://fixture.invalid/v1",
                                                               model: "fixture", credentialID: UUID()))
        var timeline = AIConversationTimeline()
        let base = ContinuousClock.now
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let questions = [UUID(), UUID(), UUID()]
        let ids = [UUID(), UUID(), UUID(), UUID()]
        for (index, q) in [0, 1, 1, 2].enumerated() {
            let now = base + .seconds(index * 60)
            let id = ids[index]
            let stamp = date.addingTimeInterval(Double(index * 60))
            timeline.begin(id: id, turnID: questions[q], provider: provider, historical: false,
                           snapshot: index < 2 ? date : date.addingTimeInterval(120),
                           bytes: 3784 + q * 768, evidence: index < 2 ? 8 : 12, full: Array(questions.prefix(q)),
                           at: now, date: stamp)
            if index == 1 {
                timeline.finish(id: id, outcome: .blocked, reviewReason: .stale, at: now + .milliseconds(720))
                continue
            }
            timeline.advance(id: id, to: .preparing, at: now + .milliseconds(620))
            timeline.advance(id: id, to: .waiting, at: now + .milliseconds(1080))
            timeline.advance(id: id, to: .receiving, at: now + .milliseconds(2450 + index * 200))
            timeline.advance(id: id, to: .validating, at: now + .milliseconds(4980 + index * 260))
            timeline.finish(id: id, outcome: .success, at: now + .milliseconds(5480 + index * 260))
        }
        let event = AIConversationTimeline.Execution.Event.ID(attempt: ids[2], phase: .receiving)
        let blocked = AIConversationTimeline.Execution.Event.ID(attempt: ids[1], phase: .checking)
        for width in [920, 340] {
            let compact = width == 340
            let name = compact ? "trace-sidebar" : "trace-wide"
            observations.removeAll()
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: compact ? 860 : 780),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: compact ? .aqua : .darkAqua)
            let view = ScrollView {
                DesktopAITimelineView(timeline: timeline, canRetry: nil, locate: { _ in fail("Unexpected navigation") },
                                      retry: { _ in fail("Replay tried to invoke a model") }, presentation: AITracePresentation())
                    .padding(12)
            }
            panel.contentView = NSHostingView(rootView: view)
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            defer { panel.orderOut(nil) }
            // This isolated host receives in-process events and can render offscreen.
            // It does not need to take focus from the user's foreground application.
            panel.contentView?.layoutSubtreeIfNeeded()
            try await waitForStableFrame(.aiTraceMode, in: panel)
            try clickButton(.aiTraceMode, in: panel)
            try await waitForStableFrame(.aiTraceGraph, in: panel)
            try checkControls([.aiTraceGraph, .aiTraceIssues, .aiTracePlay, .aiTimelineExport, .aiTraceMark(event)], in: panel)
            try captureFixture(panel, name)
            try await waitForStableFrame(.aiTraceNext, in: panel)
            try clickButton(.aiTraceNext, in: panel)
            try await waitForStableFrame(.aiTracePrevious, in: panel)
            try clickButton(.aiTracePrevious, in: panel)
            try await enter("V1", in: .aiTraceSearch, sheet: panel)
            try await wait("six events from V1") { observations[.aiTraceCount]?.message == "6" }
            try clickButton(.aiTraceMark(event), in: panel)
            try await wait("event on another page") { observations[.aiTraceEvent(event)]?.message == "expanded" }
            try clickButton(.aiTraceIssues, in: panel)
            try await wait("filtered blocked request") { observations[.aiTraceEvent(blocked)]?.message == "expanded" }
            try await waitForStableFrame(.aiTraceEvent(blocked), in: panel)
            try captureFixture(panel, name + "-blocked")
            try clickButton(.aiTracePlay, in: panel)
            try await wait("play") { observations[.aiTracePlay]?.message == "playing" }
            try await wait("replay progress") { observations[.aiTraceCount]?.message == "3" }
            try captureFixture(panel, name + "-playing")
            try await waitForStableFrame(.aiTracePlay, in: panel)
            try clickButton(.aiTracePlay, in: panel)
            try await wait("pause") { observations[.aiTracePlay]?.message == "ready" }
            print("PASS native \(name) search, cross-page event selection, filter, replay and pause")
        }
    }

    private static func verifyTimelineSidebar(_ window: NSWindow, workspace: DesktopWorkspace, assistant: DesktopAIAssistant) async throws {
        guard let attempt = assistant.timeline.questions.first?.latest else {
            throw DesktopReadError("Missing timeline fixture")
        }
        let draft = assistant.question
        let card = Element.aiTimelineAttempt(attempt.id)
        try clickButton(.aiShowTimeline, in: window)
        try await wait("sidebar timeline") {
            observations[.aiTimelineOptions] != nil && observations[card]?.message == "collapsed"
        }
        let options = try bounds(of: .aiTimelineOptions)
        try click(NSPoint(x: options.minX + 6, y: options.midY), in: window)
        try await wait("expanded timeline filters") {
            guard let channel = observations[.aiTimelineChannel]?.frame,
                  let group = observations[.aiTimelineOptions]?.frame,
                  let row = observations[card]?.frame else { return false }
            return group.contains(channel) && group.maxY <= row.minY
        }
        // SwiftUI reports final layout frames before the disclosure animation finishes drawing.
        try await Task.sleep(for: .milliseconds(450))
        let controls: [Element] = [.aiTimelineExport, .aiTimelineFilter, .aiTimelineChannel]
        try checkControls(controls, in: window)
        let pane = try bounds(of: .pulseAssistant)
        for control in controls {
            let frame = try bounds(of: control)
            try require(frame.height >= 24 && pane.contains(frame), "Timeline control too small or clipped: \(control) \(frame)")
        }
        try captureFixture(window, "timeline-filters")
        try click(NSPoint(x: options.minX + 6, y: options.midY), in: window)
        try await wait("collapse timeline filters") { observations[.aiTimelineOptions]?.frame == options }
        try await Task.sleep(for: .milliseconds(450))
        try clickButton(card, in: window)
        try await wait("expanded timeline card") { observations[card]?.message == "expanded" }
        try captureFixture(window, "timeline-details")
        try clickButton(.aiTraceMode, in: window)
        try await waitForStableFrame(.aiTraceGraph, in: window)
        try checkControls([.aiTraceGraph, .aiTracePlay, .aiTimelineExport], in: window)
        let trace = try bounds(of: .aiTraceGraph)
        try require(pane.insetBy(dx: -1, dy: -1).contains(trace), "Trace escaped the assistant sidebar: \(trace)")
        try captureFixture(window, "timeline-execution")
        let session = assistant.current
        let selection = AIConversationTimeline.Execution.Event.ID(attempt: attempt.id, phase: .checking)
        try await enter("V\(attempt.version)", in: .aiTraceSearch, sheet: window)
        try await wait("trace search") { observations[.aiTraceCount]?.message == String(attempt.steps.count + attempt.reads.count) }
        try await waitForStableFrame(.aiTraceEvent(selection), in: window)
        try clickButton(.aiTraceEvent(selection), in: window)
        try await wait("selected timeline stage") { observations[.aiTraceEvent(selection)]?.message == "expanded" }
        for expanded in [true, false] {
            observations[.aiTraceGraph] = nil
            observations[.aiTraceEvent(selection)] = nil
            if expanded { workspace.openAIWorkbench() } else { workspace.showQuickAssistant() }
            try await wait("trace retained when switching focus") {
                observations[.aiTraceGraph] != nil && observations[.aiTraceEvent(selection)]?.message == "expanded"
            }
            try require(assistant.current === session, "Timeline switched conversation")
        }
        // The trace can be restored before the docked sidebar finishes moving.
        try await wait("timeline header back inside the original sidebar") {
            guard let frame = observations[.aiReturnToChat]?.frame else { return false }
            return workspace.showsAssistantSidebar && pane.contains(frame)
        }
        try await waitForStableFrame(.aiReturnToChat, in: window)
        try clickButton(.aiReturnToChat, in: window)
        try await wait("return from sidebar timeline") { assistant.page == .conversation }
        try require(assistant.question == draft, "Timeline changed the draft")
        print("PASS native sidebar timeline controls, filters, expanded details and draft preservation")
    }

    private static func checkComposerRow(in window: NSWindow, longDraft: Bool = false) throws {
        let row = try bounds(of: .aiComposerRow)
        let editor = try bounds(of: .aiComposer)
        try require(editor.width >= 120 && row.insetBy(dx: -1, dy: -1).contains(editor),
                    "Composer text field is too narrow or clipped: \(editor) in \(row)")
        let controls: [Element] = [.aiServiceMenu, .aiMemory, .aiPreview, .aiSend]
        try checkControls(controls, in: window)
        let send = try bounds(of: .aiSend)
        try require(send.width == send.height && (26...32).contains(send.width) && row.maxX - send.maxX <= 8,
                    "Expected a round icon button at the trailing edge of the composer: \(send) in \(row)")
        var previous = editor
        if longDraft {
            previous = try bounds(of: .aiExpandDraft)
            try require(editor.width >= row.width - 26 && editor.maxY <= previous.minY && row.contains(previous),
                        "The long draft should use the entire width above its controls: \(editor) in \(row)")
        }
        for control in controls {
            let frame = try bounds(of: control)
            try require(previous.maxX <= frame.minX && row.contains(frame) && abs(previous.midY - frame.midY) <= 1,
                        "Expected \(control) inside the input row: \(frame) after \(previous) in \(row)")
            previous = frame
        }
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

    private static func click(_ point: NSPoint, in window: NSWindow, count: Int = 1, synchronous: Bool = false) throws {
        // SwiftUI supplies a top-origin window position. AppKit mouse events use a bottom origin.
        let location = NSPoint(x: point.x, y: window.frame.height - point.y)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0) else {
                throw DesktopReadError("Could not send a native mouse event.")
            }
            if window.sheetParent != nil {
                window.sendEvent(event)
            } else if synchronous {
                NSApp.sendEvent(event)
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

    private static func wait(_ label: String, timeout: Duration = .seconds(10), until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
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
