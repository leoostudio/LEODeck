import AppKit
import Combine
import SwiftUI

@MainActor
final class DesktopWindowController: NSWindowController, NSWindowDelegate {
    let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let didClose: (DesktopWindowController) -> Void
    private let openEnvironmentSettings: (DesktopContextKey?) -> Void
    private let openToolsSettings: () -> Void
    private let openAWSSettings: (String) -> Void
    private let openAISettings: () -> Void
    private let openTerminalSettings: () -> Void
    private let workspaceContent = NSViewController()
    private var quickStartContent: NSViewController?
    var isShowingQuickStart: Bool { quickStartContent != nil }
    private var paneAccessory: DesktopToolbarAccessory?
    private var finderButton: DesktopToolbarButton?
    private var finderOverlay: DesktopResourceFinderOverlay?
    private var finderQuery: DesktopResourceSearchHistory.Query?
    private weak var finderPreviousResponder: NSView?
    private var finderScreenChanges: AnyCancellable?
    private var scopeControls: DesktopScopeControls?
    private var layout: DesktopSplitLayout?
    private var layoutUpdates: AnyCancellable?
    private var titleUpdates: AnyCancellable?
    private var assistantToolbarUpdates: AnyCancellable?
    private var finderColorUpdates: AnyCancellable?
    private var inputMonitor: Any?
    private var doubleShift = DesktopDoubleShift()
    private var lastResourceClick: (request: DesktopListRequest, row: DesktopResourceRow.ID)?
    private var inspectorClick: Task<Void, Never>?

    init(workbench: WorkbenchModel, maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences,
         showQuickStart: Bool = false,
         openQuickCommands: @escaping (DesktopWorkspace) -> Void,
         openToolsSettings: @escaping () -> Void,
         openAISettings: @escaping () -> Void,
         openAWSSettings: @escaping (String) -> Void,
         openTerminalSettings: @escaping () -> Void,
         openEnvironmentSettings: @escaping (DesktopContextKey?) -> Void,
         didClose: @escaping (DesktopWindowController) -> Void) {
        self.workbench = workbench
        self.didClose = didClose
        self.openEnvironmentSettings = openEnvironmentSettings
        self.openToolsSettings = openToolsSettings
        self.openAWSSettings = openAWSSettings
        self.openAISettings = openAISettings
        self.openTerminalSettings = openTerminalSettings
        let workspace = DesktopWorkspace(maintenance: maintenance, betaPreferences: betaPreferences, startsOnPulse: true)
        self.workspace = workspace
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 820)
        let minimum = Self.minimumWindowSize(in: visibleFrame)
        let size = NSSize(width: max(minimum.width, min(1210, visibleFrame.width - 44)),
                          height: max(minimum.height, min(785, visibleFrame.height - 46)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = DeckBrand.name
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.minSize = minimum
        window.collectionBehavior.insert(.fullScreenPrimary)
        let layout = DesktopSplitLayout(workspace: workspace, workbench: workbench,
                                        openQuickCommands: { [weak workspace] in
                                            if let workspace { openQuickCommands(workspace) }
                                        }, openToolsSettings: openToolsSettings,
                                        openAISettings: openAISettings,
                                        refreshResources: { [weak self] in self?.refreshResources() })
        self.layout = layout
        let content = workspaceContent
        content.view = NSView()
        content.addChild(layout.controller)
        let splitView = layout.controller.view
        splitView.frame = content.view.bounds
        splitView.autoresizingMask = [.width, .height]
        content.view.addSubview(splitView)
        if showQuickStart { self.showQuickStart() }
        else { window.contentViewController = content }
        let visibilityChanges: [AnyPublisher<Void, Never>] = [
            workspace.$showingSidebar.map { _ in () }.eraseToAnyPublisher(),
            workspace.$prefersSidebarLabels.map { _ in () }.eraseToAnyPublisher(),
            workspace.$connection.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingInspector.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingAssistant.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionsVisible.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionPaneExpanded.map { _ in () }.eraseToAnyPublisher(),
            workspace.$batchMode.map { _ in () }.eraseToAnyPublisher(),
            workspace.$batchArchiveVisible.map { _ in () }.eraseToAnyPublisher(),
            workspace.$batchArchiveSelection.map { _ in () }.eraseToAnyPublisher(),
            workspace.$kind.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingPulse.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingCommandHistory.map { _ in () }.eraseToAnyPublisher(),
            workspace.$auxiliaryPage.map { _ in () }.eraseToAnyPublisher(),
            workspace.$xrayRequest.map { _ in () }.eraseToAnyPublisher(),
            workspace.$xraySelection.map { _ in () }.eraseToAnyPublisher(),
            workspace.$rbacSubjectRequest.map { _ in () }.eraseToAnyPublisher(),
            workspace.$foundInspection.map { _ in () }.eraseToAnyPublisher(),
            workspace.$relationInspection.map { _ in () }.eraseToAnyPublisher(),
            workspace.$catalogInspectorVisibilityOverride.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        ]
        layoutUpdates = Publishers.MergeMany(visibilityChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak layout] _ in layout?.updateVisibility() }
        titleUpdates = workspace.$contextName.combineLatest(workspace.$namespace, workspace.$connection)
            .sink { [weak self, weak window] context, namespace, connection in
                window?.title = context.map { "\($0) / \(namespace.title) · \(DeckBrand.name)" } ?? DeckBrand.name
                self?.finderButton?.isEnabled = connection != nil
                if let finder = self?.workspace.resourceFinder,
                   finder.connection != connection || finder.namespace != namespace {
                    self?.closeResourceFinder()
                }
            }
        window.delegate = self
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown
        ]) { [weak self] event in
            self?.handleInput(event) == true ? nil : event
        }
        installToolbar()
        assistantToolbarUpdates = workspace.$betaFeatures.map { $0.contains(.aiAssistant) }.removeDuplicates().dropFirst()
            .sink { [weak self] enabled in self?.installPaneAccessory(assistantEnabled: enabled) }
        finderColorUpdates = toolbarButtonChanges
            .map { [weak self] in self?.toolbarEnvironmentColor }
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, finderOverlay != nil else { return }
                updateFinderButton(expanded: true)
            }
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.center()
        updateToolbarGeometry()
    }

    required init?(coder: NSCoder) { nil }

    func showQuickStart() {
        guard let window, quickStartContent == nil else { return }
        let frame = window.frame
        closeResourceFinder()
        let host = NSHostingController(rootView: DesktopQuickStartView(
            workbench: workbench, openToolsSettings: openToolsSettings, openAWSSettings: openAWSSettings,
            openAISettings: openAISettings, openTerminalSettings: openTerminalSettings,
            openPods: { [weak self] in self?.openQuickStartPods(connection: $0, namespace: $1) ?? false },
            dismiss: { [weak self] in self?.dismissQuickStart() }
        ).studioLocalized())
        host.sizingOptions = []
        quickStartContent = host
        for index in window.titlebarAccessoryViewControllers.indices.reversed() {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        scopeControls = nil
        paneAccessory = nil
        finderButton = nil
        window.contentViewController = host
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    private func dismissQuickStart() {
        guard let window, isShowingQuickStart else { return }
        let frame = window.frame
        quickStartContent = nil
        window.contentViewController = workspaceContent
        installToolbar()
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    private func openQuickStartPods(connection: DesktopConnection, namespace: String) -> Bool {
        let context = connection.context
        guard !workbench.refreshing, workbench.connection(for: context) == connection,
              workbench.selectDesktopScope(context: context, namespace: namespace) else { return false }
        workspace.setContext(context, workbench: workbench)
        workspace.synchronize(with: workbench)
        guard workspace.setNamespace(.named(namespace)) else { return false }
        workspace.setKind(.pods)
        dismissQuickStart()
        return true
    }

    func updateLocalizedLabels() {
        window?.title = workspace.contextName.map {
            "\($0) / \(workspace.namespace.title) · \(DeckBrand.name)"
        } ?? DeckBrand.name
        installToolbar()
    }

    private func installToolbar() {
        guard !isShowingQuickStart, let window else { return }
        closeResourceFinder()
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "LEOStudioDesktop")
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
        }
        if let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0.view === scopeControls }) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        let scope = DesktopScopeControls(workspace: workspace, workbench: workbench, openEnvironmentSettings: openEnvironmentSettings)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .left
        accessory.view = scope
        scopeControls = scope
        window.addTitlebarAccessoryViewController(accessory)

        let search = DesktopToolbarButton(symbol: "magnifyingglass")
        search.target = self
        search.action = #selector(toggleResourceFinder)
        search.setAccessibilityIdentifier("desktopResourceFinderButton")
        search.isEnabled = workspace.connection != nil
        finderButton = search
        updateFinderButton(expanded: false)
        installPaneAccessory(assistantEnabled: workspace.shows(.aiAssistant))
    }

    private func installPaneAccessory(assistantEnabled: Bool) {
        guard !isShowingQuickStart, let window, let finderButton else { return }
        if let paneAccessory, let index = window.titlebarAccessoryViewControllers.firstIndex(of: paneAccessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        finderButton.removeFromSuperview()
        var lookupButtons = [finderButton]
        if assistantEnabled { lookupButtons.append(DesktopPaneToolbarButton(controller: self, pane: .assistant)) }
        let panes = DesktopToolbarAccessory(lookupButtons: lookupButtons, buttons: [
            DesktopPaneToolbarButton(controller: self, pane: .sessions),
        ], spacing: Self.toolbarItemSpacing)
        paneAccessory = panes
        window.addTitlebarAccessoryViewController(panes)
        updateToolbarGeometry()
    }

    private static func minimumWindowSize(in visibleFrame: NSSize) -> NSSize {
        NSSize(width: min(690, max(620, visibleFrame.width)),
               height: min(500, max(470, visibleFrame.height)))
    }

    private func updateToolbarGeometry() {
        guard let window, let paneAccessory else { return }
        let windowButtons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let windowButtonsEnd = windowButtons.compactMap { type -> CGFloat? in
            guard let button = window.standardWindowButton(type), !button.isHiddenOrHasHiddenAncestor else { return nil }
            return button.convert(button.bounds, to: nil).maxX
        }.max() ?? 0
        // Reserve spacing on both sides of the environment capsule.
        let scopeMargin = 2 * Self.toolbarItemSpacing
        let leading = windowButtonsEnd + scopeMargin
        let trailing = window.frame.width - paneAccessory.view.bounds.width - scopeMargin
        scopeControls?.updateAvailableWidth(trailing - leading)
    }

    func windowDidResize(_ notification: Notification) {
        updateToolbarGeometry()
        updateResourceFinderGeometry()
    }

    func windowDidMove(_ notification: Notification) { updateResourceFinderGeometry() }

    func windowDidChangeScreen(_ notification: Notification) {
        if let window, let screen = window.screen {
            window.minSize = Self.minimumWindowSize(in: screen.visibleFrame.size)
        }
        updateToolbarGeometry()
        updateResourceFinderGeometry()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        StudioEditorSession.confirmDiscard(count: workspace.editorSession.hasDraft ? 1 : 0, quitting: false)
            && DesktopTerminalInteraction.confirmClose(workspace.runningTerminalTitles, quitting: false)
    }

    func windowWillClose(_ notification: Notification) {
        assistantToolbarUpdates?.cancel()
        if let inputMonitor {
            NSEvent.removeMonitor(inputMonitor)
            self.inputMonitor = nil
        }
        windowDidResignKey(notification)
        closeResourceFinder()
        workspace.close()
        didClose(self)
    }

    func windowDidResignKey(_ notification: Notification) {
        doubleShift.reset()
        lastResourceClick = nil
        inspectorClick?.cancel()
        closeResourceFinder()
    }

    private func handleInput(_ event: NSEvent) -> Bool {
        guard !isShowingQuickStart, let window, window.isKeyWindow, event.window == nil || event.window === window,
              window.attachedSheet == nil else {
            doubleShift.reset()
            return false
        }

        // Finder and the resource table now share a window. Let Finder consume its own input.
        guard finderOverlay == nil else { return false }
        if event.modifierFlags.contains(.control), DesktopTerminalInteraction.takesControlKey(window.firstResponder) {
            doubleShift.reset()
            return false
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleResourceClick(event)
        default: break
        }

        if workspace.resourceFinder == nil, workspace.connection != nil {
            switch workbench.desktopSearchShortcut {
            case .doubleShift:
                if doubleShift.handle(event) { showResourceFinder() }
            case .key(let key):
                doubleShift.reset()
                if key.matches(event), NSApp.mainMenu.map({ key.conflicts(with: $0) }) != true {
                    if !event.isARepeat { showResourceFinder() }
                    return true
                }
            case .disabled:
                doubleShift.reset()
            }
        }
        return event.type == .keyDown && handleBatchKey(event)
    }

    private func handleResourceClick(_ event: NSEvent) {
        let previousClick = lastResourceClick
        lastResourceClick = nil
        inspectorClick?.cancel()
        guard event.type == .leftMouseDown, event.clickCount <= 2,
              event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers).isEmpty,
              workspace.hasResourceBrowser,
              !(workspace.compactResourceLayout && workspace.isInspectorVisible),
              let request = workspace.request,
              let hit = layout?.resourceRow(at: event.locationInWindow) else { return }
        let previousRow = previousClick?.request == request ? previousClick?.row : nil
        if workspace.usesPodList {
            handlePodListClick(event, hit: hit, request: request, previousRow: previousRow)
            return
        }
        if workspace.kind.hasClusterWorkbench && !workspace.batchMode {
            handleClusterListClick(hit, request: request)
            return
        }
        if workspace.isBatchPage || workspace.kind.hasReplicaWorkbench {
            if workspace.batchMode { window?.makeFirstResponder(hit.table) }
            return
        }
        let rows = workspace.visibleRows
        guard rows.indices.contains(hit.index) else { return }
        workspace.dismissRelationInspection()
        workspace.dismissFoundResource()
        if workspace.batchMode {
            // SwiftUI can select the row while leaving keyboard focus on the window.
            window?.makeFirstResponder(hit.table)
        }
        let row = rows[hit.index]
        lastResourceClick = (request, row.id)
        let doubleClick = event.clickCount == 2 && previousRow == row.id
        let configuration = row.reference.kind.configurationKind != nil
        let openYAML = doubleClick && configuration && !workspace.batchMode
        let openLog = doubleClick && row.pod != nil
        guard openYAML || openLog else { return }
        inspectorClick = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, let selected = workspace.selectedRow, selected.id == row.id else { return }
            if openYAML { workspace.inspectSelection(tab: .yaml) }
            else { workspace.openPodRowLog(selected) }
        }
    }

    private func handlePodListClick(_ event: NSEvent, hit: (index: Int, table: NSTableView), request: DesktopListRequest,
                                    previousRow: DesktopResourceRow.ID?) {
        // A native List row can be a workload header. Read the identity from the
        // actual cell, so collapse, sorting and filtering cannot shift the target.
        guard let nativeRow = hit.table.rowView(atRow: hit.index, makeIfNecessary: false),
              let id = DesktopResourceRowIdentity.rowID(in: nativeRow) else { return }
        lastResourceClick = (request, id)
        let opensLog = event.clickCount == 2 && previousRow == id
        inspectorClick = Task { @MainActor [weak self] in
            // Opening the inspector can resize or replace the List. Keep the mouse
            // target in place until AppKit can deliver the second click.
            if !opensLog {
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            }
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, workspace.usesPodList, workspace.hasResourceBrowser,
                  workspace.resourceFinder == nil, let selected = workspace.selectedRow, selected.id == id,
                  workspace.visibleRows.contains(where: { $0.id == id }) else { return }
            if opensLog { workspace.openPodRowLog(selected) }
            else { workspace.inspectSelection(tab: .overview) }
        }
    }

    private func handleClusterListClick(_ hit: (index: Int, table: NSTableView), request: DesktopListRequest) {
        // Cluster filters and event ordering can differ from the workspace inventory.
        guard let nativeRow = hit.table.rowView(atRow: hit.index, makeIfNecessary: false),
              let id = DesktopResourceRowIdentity.rowID(in: nativeRow) else { return }
        inspectorClick = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, workspace.kind.hasClusterWorkbench, !workspace.batchMode,
                  workspace.hasResourceBrowser, workspace.resourceFinder == nil,
                  workspace.selectedRow?.id == id else { return }
            workspace.inspectSelection(tab: .overview)
        }
    }

    private func handleBatchKey(_ event: NSEvent) -> Bool {
        guard let window, NSApp.keyWindow === window,
              event.window == nil || event.window === window,
              window.attachedSheet == nil, !event.isARepeat,
              workspace.batchMode, !workspace.readOnly, !workspace.resourceSearchActive,
              workspace.resourceFinder == nil, workspace.hasResourceBrowser, !workspace.sessionPaneExpanded,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              !(window.firstResponder is DesktopToolbarButton) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if (event.keyCode == 49 || event.charactersIgnoringModifiers == " ") && (modifiers.isEmpty || modifiers == .shift) {
            guard layout?.resourceTableHasFocus(window.firstResponder) == true else { return false }
            return workspace.markBatchSelection(throughRange: modifiers.contains(.shift))
        }
        if event.keyCode == 53 && modifiers.isEmpty && !workspace.batchMarks.isEmpty {
            workspace.clearBatchMarks()
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "a" && modifiers == [.shift, .command] {
            workspace.markVisibleBatchRows()
            return true
        }
        return false
    }

    @objc func toggleSidebar() {
        workspace.showingSidebar.toggle()
    }

    @objc func toggleSessions() { workspace.toggleSessions() }

    @objc func toggleAssistant() {
        guard workspace.shows(.aiAssistant) else { return }
        if workspace.isAssistantVisible { workspace.hideAssistant() }
        else { workspace.showAssistant() }
    }

    @objc private func toggleResourceFinder() {
        if finderOverlay == nil { showResourceFinder() }
        else { closeResourceFinder() }
    }

    fileprivate var toolbarEnvironmentColor: DesktopScopeColor? { workspace.environmentColor(in: workbench) }
    fileprivate var assistantProvider: AIProviderConfiguration? { workbench.preferences.aiProvider(for: workspace.connection) }

    fileprivate var toolbarButtonChanges: some Publisher<Void, Never> {
        Publishers.Merge(workspace.objectWillChange, workbench.objectWillChange).receive(on: DispatchQueue.main)
    }

    private func updateFinderButton(expanded: Bool) {
        guard let finderButton else { return }
        finderButton.present(label: studioText("查找资源"), selected: expanded, environmentColor: toolbarEnvironmentColor)
        if !expanded { finderButton.contentTintColor = .labelColor }
        finderButton.toolTip = studioText("查找资源… ⌘K")
        finderButton.setAccessibilityHelp(finderButton.toolTip)
        finderButton.setAccessibilityExpanded(expanded)
    }

    @objc func showResourceFinder() {
        doubleShift.reset()
        guard finderOverlay == nil, let connection = workspace.connection, let window,
              let content = window.contentView, window.attachedSheet == nil else { return }
        let request = DesktopResourceFinderRequest(connection: connection, namespace: workspace.namespace)
        let finder = DesktopResourceFinder(workspace: workspace, workbench: workbench, scope: request, updateSearch: { [weak self] query in
            guard let self, workspace.resourceFinder?.id == request.id else { return }
            finderQuery = query
        }, close: { [weak self] in self?.closeResourceFinder() })
        let overlay = DesktopResourceFinderOverlay(content: finder.studioLocalized()) { [weak self] in
            self?.closeResourceFinder()
        }
        guard overlay.position(in: window, content: content) else { return }
        lastResourceClick = nil
        inspectorClick?.cancel()
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            finderPreviousResponder = editor.delegate as? NSView
        } else {
            finderPreviousResponder = window.firstResponder as? NSView
        }
        window.makeFirstResponder(nil)
        finderOverlay = overlay
        workspace.resourceFinder = request
        updateFinderButton(expanded: true)
        layout?.controller.view.setAccessibilityHidden(true)
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        finderScreenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.updateResourceFinderGeometry() }
    }

    private func updateResourceFinderGeometry() {
        guard let overlay = finderOverlay, let window, let content = window.contentView else { return }
        if !overlay.position(in: window, content: content) { closeResourceFinder() }
    }

    private func closeResourceFinder() {
        guard let overlay = finderOverlay else { return }
        finderOverlay = nil
        finderScreenChanges = nil
        if let request = workspace.resourceFinder, let query = finderQuery {
            workbench.recordResourceSearch(query, in: request.connection.environmentScope)
        }
        finderQuery = nil
        workspace.resourceFinder = nil
        updateFinderButton(expanded: false)
        overlay.removeFromSuperview()
        layout?.controller.view.setAccessibilityHidden(false)
        if let window, window.isKeyWindow {
            let previous = finderPreviousResponder
            if previous?.window !== window || previous?.isHiddenOrHasHiddenAncestor != false ||
                !window.makeFirstResponder(previous) {
                window.makeFirstResponder(finderButton)
            }
        }
        finderPreviousResponder = nil
    }

    @objc func refreshResources() {
        if workspace.connection == nil { Task { await workbench.refresh() } }
        else { workspace.refresh() }
    }

    @objc func findInWorkspace() {
        closeResourceFinder()
        var view = window?.firstResponder as? NSView
        while workspace.isSessionContentVisible, let candidate = view {
            if candidate.identifier?.rawValue == "desktopLogConsole" {
                workspace.logFindRequest += 1
                return
            }
            view = candidate.superview
        }
        if workspace.isSessionContentVisible && workspace.sessionTab == .logs
            && (workspace.sessionPaneExpanded || workspace.logSearchFocused) {
            workspace.logFindRequest += 1
        } else if workspace.isSessionContentVisible && workspace.sessionTab == .activity
            && (workspace.sessionPaneExpanded || workspace.activitySearchFocused) {
            workspace.activityFindRequest += 1
        } else if workspace.showingCommandHistory {
            workspace.commandHistoryFindRequest += 1
        }
        else { workspace.findRequest += 1 }
    }

    private static let toolbarItemSpacing: CGFloat = 8
}

@MainActor
private final class DesktopResourceFinderOverlay: NSView {
    private let panel: NSView
    private let dismiss: () -> Void

    init<Content: View>(content: Content, dismiss: @escaping () -> Void) {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        panel = host
        self.dismiss = dismiss
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("desktopResourceFinderOverlay")
        panel.identifier = NSUserInterfaceItemIdentifier("desktopResourceFinderPanel")
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        addSubview(panel)
    }

    required init?(coder: NSCoder) { nil }

    func position(in window: NSWindow, content: NSView) -> Bool {
        let workArea = window.contentLayoutRect
        let workAreaOnScreen = window.convertToScreen(workArea)
        let visible = window.screen.map { workAreaOnScreen.intersection($0.visibleFrame) } ?? workAreaOnScreen
        let available = visible.insetBy(dx: 14, dy: 14)
        guard !visible.isEmpty, available.width >= 300, available.height >= 260 else { return false }

        frame = content.convert(workArea, from: nil)
        let safeArea = content.convert(window.convertFromScreen(available), from: nil).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let width = min(570, safeArea.width)
        let height = min(453, safeArea.height)
        panel.frame = NSRect(x: safeArea.midX - width / 2, y: safeArea.maxY - height, width: width, height: height)
        return true
    }

    override func mouseDown(with event: NSEvent) { dismissIfOutsidePanel(event) }
    override func rightMouseDown(with event: NSEvent) { dismissIfOutsidePanel(event) }
    override func otherMouseDown(with event: NSEvent) { dismissIfOutsidePanel(event) }

    private func dismissIfOutsidePanel(_ event: NSEvent) {
        if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { dismiss() }
    }
}

@MainActor
private final class DesktopSplitLayout {
    private static let tableMinimum: CGFloat = 250
    let controller = NSSplitViewController()
    private let rows = DesktopSessionSplitController()
    private let columns = DesktopInspectorSplitController()
    private let resourceSplit = DesktopInspectorSplitView()
    private let sidebar: NSSplitViewItem
    private let table: NSSplitViewItem
    private let inspector: NSSplitViewItem
    private let console: NSSplitViewItem
    private let expandedSessions: NSViewController
    private let resourceHost: NSViewController
    private weak var workspace: DesktopWorkspace?
    private var widthUpdates: AnyCancellable?
    private var sidebarWidth: NSLayoutConstraint?
    private var sessionHeight: CGFloat = 285
    private var preferredInspectorWidths: [DesktopInspectorSplitView.WidthMode: CGFloat] = [:]
    private var centerWidth: CGFloat = 0

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel,
         openQuickCommands: @escaping () -> Void,
         openToolsSettings: @escaping () -> Void, openAISettings: @escaping () -> Void, refreshResources: @escaping () -> Void) {
        self.workspace = workspace
        let sidebarHost = Self.host(DesktopResourceSidebar(workspace: workspace, openQuickCommands: openQuickCommands))
        resourceHost = Self.host(DesktopWorkspaceView(workspace: workspace, workbench: workbench,
                                                       openToolsSettings: openToolsSettings), protecting: workspace.editorSession)
        let inspectorHost = Self.host(DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench))
        let consoleHost = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                       maintenance: workspace.maintenance, openAISettings: openAISettings))
        expandedSessions = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                        maintenance: workspace.maintenance, openAISettings: openAISettings,
                                                        expandedPane: true))

        sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = DesktopResourceSidebar.width
        sidebar.maximumThickness = DesktopResourceSidebar.width
        sidebar.canCollapse = true
        sidebarWidth = sidebarHost.view.widthAnchor.constraint(equalToConstant: DesktopResourceSidebar.expandedWidth)
        sidebarWidth?.priority = .init(rawValue: 489)
        sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

        inspector = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        inspector.minimumThickness = DesktopInspectorSplitView.minimumInspectorWidth
        inspector.holdingPriority = .defaultLow
        inspector.canCollapse = true
        inspector.canCollapseFromWindowResize = true
        inspector.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspector.isCollapsed = true

        resourceSplit.isVertical = true
        resourceSplit.dividerStyle = .thin
        columns.splitView = resourceSplit
        table = NSSplitViewItem(viewController: resourceHost)
        table.minimumThickness = Self.tableMinimum
        columns.addSplitViewItem(table)
        columns.addSplitViewItem(inspector)

        rows.splitView.isVertical = false
        rows.splitView.dividerStyle = .thin
        let resources = NSSplitViewItem(viewController: columns)
        resources.minimumThickness = 185
        console = NSSplitViewItem(viewController: consoleHost)
        console.minimumThickness = 235
        console.preferredThicknessFraction = 0.34
        // Keep the session height on window resize while letting AppKit's 490-priority drag win.
        console.holdingPriority = .init(rawValue: 300)
        console.isCollapsed = true
        rows.addSplitViewItem(resources)
        rows.addSplitViewItem(console)

        controller.splitView.isVertical = true
        controller.splitView.dividerStyle = .thin
        controller.addSplitViewItem(sidebar)
        let center = NSViewController()
        center.view = NSView()
        let main = NSViewController()
        main.view = NSView()
        for child in [rows, expandedSessions] {
            main.addChild(child)
            let view = child.view
            view.translatesAutoresizingMaskIntoConstraints = false
            main.view.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: main.view.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: main.view.trailingAnchor),
                view.topAnchor.constraint(equalTo: main.view.topAnchor),
                view.bottomAnchor.constraint(equalTo: main.view.bottomAnchor),
            ])
        }
        let status = Self.host(DesktopWindowStatusBar(workspace: workspace, workbench: workbench, refresh: refreshResources))
        for child in [main, status] {
            center.addChild(child)
            let view = child.view
            view.translatesAutoresizingMaskIntoConstraints = false
            center.view.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: center.view.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: center.view.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            main.view.topAnchor.constraint(equalTo: center.view.topAnchor),
            main.view.bottomAnchor.constraint(equalTo: status.view.topAnchor),
            status.view.bottomAnchor.constraint(equalTo: center.view.bottomAnchor),
            status.view.heightAnchor.constraint(equalToConstant: DesktopWindowStatusBar.height),
        ])
        expandedSessions.view.isHidden = true
        controller.addSplitViewItem(NSSplitViewItem(viewController: center))
        resourceSplit.didResizeInspector = { [weak self] width in
            guard let self else { return }
            preferredInspectorWidths[resourceSplit.widthMode] = width
        }
        resourceSplit.didRequestInspectorCollapse = { [weak workspace] in workspace?.closeRightPane() }
        center.view.postsFrameChangedNotifications = true
        widthUpdates = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: center.view)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak center] _ in
                if let width = center?.view.bounds.width { self?.updateWidth(width) }
            }
    }

    func resourceTableHasFocus(_ responder: NSResponder?) -> Bool {
        guard let table = responder as? NSTableView else { return false }
        return !table.isHiddenOrHasHiddenAncestor && table.isDescendant(of: resourceHost.view)
    }

    func resourceRow(at location: NSPoint) -> (index: Int, table: NSTableView)? {
        let host = resourceHost.view
        guard !host.isHiddenOrHasHiddenAncestor, let parent = host.superview else { return nil }
        var view = host.hitTest(parent.convert(location, from: nil))
        while let hit = view, hit !== host {
            if let table = hit as? NSTableView {
                let point = table.convert(location, from: nil)
                let row = table.row(at: point)
                guard row >= 0, !(workspace?.batchMode == true && table.column(at: point) == 0) else { return nil }
                return (row, table)
            }
            view = hit.superview
        }
        return nil
    }

    func updateVisibility() {
        guard let workspace else { return }
        updateSidebar(visible: workspace.showingSidebar)
        if centerWidth > 0 { updateCompactMode(centerWidth) }
        updateInspector()
        let showConsole = workspace.isConsoleVisible
        let openingSessions = showConsole && console.isCollapsed
        let fullPane = showConsole && workspace.sessionPaneExpanded
        if !showConsole && !console.isCollapsed {
            sessionHeight = console.viewController.view.frame.height
        }
        rows.view.isHidden = fullPane
        expandedSessions.view.isHidden = !fullPane
        if !fullPane { set(console, collapsed: !showConsole) }
        if openingSessions && !fullPane {
            let split = rows.splitView
            split.layoutSubtreeIfNeeded()
            let available = split.bounds.height - split.dividerThickness
            let resourcesMinimum = rows.splitViewItems[0].minimumThickness
            if available >= resourcesMinimum + console.minimumThickness {
                let height = min(max(sessionHeight, console.minimumThickness), available - resourcesMinimum)
                split.setPosition(available - height, ofDividerAt: 0)
            }
        }
    }

    private func updateSidebar(visible: Bool) {
        let split = controller.splitView
        let width = workspace?.showsSidebarLabels == true ? DesktopResourceSidebar.expandedWidth : DesktopResourceSidebar.width
        let resizing = sidebar.maximumThickness != width
        guard visible == sidebar.isCollapsed || resizing else { return }
        // Leave the icon rail as the hard minimum so a jump from a wide window
        // to the minimum size can shrink before the inspector has collapsed.
        if resizing { sidebar.maximumThickness = width }
        sidebarWidth?.isActive = visible && width == DesktopResourceSidebar.expandedWidth
        let remainingWidth = split.bounds.width - (visible ? width + split.dividerThickness : 0)
        if remainingWidth > 0 && remainingWidth < activeCompactThreshold {
            updateCompactMode(remainingWidth)
            set(inspector, collapsed: true)
        }
        set(sidebar, collapsed: !visible)
        split.layoutSubtreeIfNeeded()
        if visible, split.bounds.width >= width, abs(split.arrangedSubviews[0].bounds.width - width) > 0.5 {
            split.setPosition(width, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
        }
        updateWidth(split.arrangedSubviews[1].bounds.width, forceLayout: true)
    }

    private func updateWidth(_ width: CGFloat, forceLayout: Bool = false) {
        guard width > 0 else { return }
        if let workspace {
            let hasRoom = controller.splitView.bounds.width >= 1000
            if workspace.sidebarHasRoom != hasRoom {
                workspace.sidebarHasRoom = hasRoom
                updateSidebar(visible: workspace.showingSidebar)
                if workspace.prefersSidebarLabels { return }
            }
        }
        guard forceLayout || width != centerWidth else { return }
        centerWidth = width
        workspace?.updateSessionLayout(width: width)
        updateCompactMode(width)
        updateInspector(restoreWidth: true)
    }

    private var compactThreshold: CGFloat {
        2 * DesktopInspectorSplitView.minimumInspectorWidth + resourceSplit.dividerThickness
    }

    private var activeCompactThreshold: CGFloat {
        workspace?.isShowingCustomResources == true ? DesktopCatalogInspectorLayout.dockMinimum : compactThreshold
    }

    private func updateCompactMode(_ width: CGFloat) {
        guard let workspace else { return }
        let catalogCompact = width < DesktopCatalogInspectorLayout.dockMinimum
        if catalogCompact != workspace.catalogInspectorCompactLayout {
            workspace.catalogInspectorCompactLayout = catalogCompact
        }
        let compact = width < compactThreshold
        guard compact != workspace.compactResourceLayout else { return }
        workspace.compactInspectorOpen = compact && workspace.showingInspector && workspace.hasInspectorContent
        workspace.compactResourceLayout = compact
    }

    private func updateInspector(restoreWidth: Bool = false) {
        guard let workspace else { return }
        let isCatalog = workspace.isShowingCustomResources
        resourceSplit.suppressesCollapsedInspectorDivider = isCatalog
        let wasCollapsed = inspector.isCollapsed
        let available = centerWidth - resourceSplit.dividerThickness
        guard workspace.isWorkspaceInspectorVisible, centerWidth >= activeCompactThreshold else {
            set(inspector, collapsed: true)
            if table.minimumThickness != Self.tableMinimum { table.minimumThickness = Self.tableMinimum }
            return
        }
        let kind = workspace.relationInspection?.target.kind ?? workspace.foundInspection?.target.kind
            ?? workspace.xraySelection?.kind ?? workspace.kind
        let mode: DesktopInspectorSplitView.WidthMode
        if isCatalog { mode = .catalog }
        else { mode = kind.configurationKind == nil ? .standard : .configuration }
        let changedMode = resourceSplit.widthMode != mode
        resourceSplit.widthMode = mode
        let maximum = mode.maximumWidth(available: available)
        let tableMinimum = isCatalog ? DesktopCatalogInspectorLayout.browserMinimum : min(Self.tableMinimum, available - maximum)
        if table.minimumThickness != tableMinimum { table.minimumThickness = tableMinimum }
        if inspector.minimumThickness > maximum { inspector.minimumThickness = mode.minimumWidth }
        if inspector.maximumThickness != maximum { inspector.maximumThickness = maximum }
        if inspector.minimumThickness != mode.minimumWidth { inspector.minimumThickness = mode.minimumWidth }
        set(inspector, collapsed: false)
        if restoreWidth || wasCollapsed || changedMode {
            resourceSplit.layoutSubtreeIfNeeded()
            let rememberedWidth = preferredInspectorWidths[mode] ?? (mode == .configuration ? preferredInspectorWidths[.standard] : nil)
            let preferred = rememberedWidth ?? mode.defaultWidth(available: available)
            let width = min(preferred, maximum)
            resourceSplit.setInspectorWidth(width)
        }
    }

    private func set(_ item: NSSplitViewItem, collapsed: Bool) {
        if item.isCollapsed != collapsed { item.isCollapsed = collapsed }
    }

    private static func host<V: View>(_ view: V, protecting editor: StudioEditorSession = .init()) -> NSViewController {
        let host = NSHostingController(rootView: view.studioLocalized(protecting: editor))
        host.sizingOptions = []
        return host
    }
}

private final class DesktopInspectorSplitController: NSSplitViewController {
    override func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        _ = super.splitView(splitView, canCollapseSubview: subview)
        return false
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let area = super.splitView(splitView, effectiveRect: proposedEffectiveRect,
                                   forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        if (splitView as? DesktopInspectorSplitView)?.isCollapsedInspectorDividerSuppressed == true { return .zero }
        return area
    }
}

private final class DesktopInspectorSplitView: NSSplitView {
    enum WidthMode {
        case standard, configuration, catalog

        var minimumWidth: CGFloat {
            self == .catalog ? DesktopCatalogInspectorLayout.minimumWidth : DesktopInspectorSplitView.minimumInspectorWidth
        }

        func maximumWidth(available: CGFloat) -> CGFloat {
            switch self {
            case .standard: floor(available * 0.618034)
            case .configuration: floor(available * 0.70)
            case .catalog: min(DesktopCatalogInspectorLayout.dockMaximum, available - DesktopCatalogInspectorLayout.browserMinimum)
            }
        }

        func defaultWidth(available: CGFloat) -> CGFloat {
            switch self {
            case .standard: min(620, max(minimumWidth, floor(available * 0.51)))
            case .configuration: floor(available / 2)
            case .catalog: DesktopCatalogInspectorLayout.defaultDockWidth(in: available)
            }
        }
    }

    static let minimumInspectorWidth: CGFloat = 380
    private static let collapseDragDistance: CGFloat = 12
    var widthMode: WidthMode = .standard
    var suppressesCollapsedInspectorDivider = false
    var didResizeInspector: ((CGFloat) -> Void)?
    var didRequestInspectorCollapse: (() -> Void)?

    var isCollapsedInspectorDividerSuppressed: Bool {
        // A collapsed split item still accepts divider drags from the window edge by default.
        suppressesCollapsedInspectorDivider && arrangedSubviews.last.map(isSubviewCollapsed) == true
    }

    func setInspectorWidth(_ width: CGFloat) {
        let panes = arrangedSubviews
        guard panes.count == 2 else { return }
        let position = panes[0].frame.maxX + (panes[1].frame.width - width)
        setPosition(position, ofDividerAt: 0)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isCollapsedInspectorDividerSuppressed else { return }
        let panes = arrangedSubviews
        let pointer = convert(event.locationInWindow, from: nil)
        guard let window, panes.count == 2, !isSubviewCollapsed(panes[1]),
              abs(pointer.x - panes[0].frame.maxX) <= 5 else {
            super.mouseDown(with: event)
            return
        }

        let startingWidth = panes[1].frame.width
        var dragged = false
        // Track the pointer beyond the divider's stop so the inspector stays at its readable width during the drag.
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .greatestFiniteMagnitude, mode: .eventTracking) {
            dragEvent, stop in
            guard let dragEvent else {
                stop.pointee = true
                return
            }
            let released = dragEvent.type == .leftMouseUp
            if released { stop.pointee = true }
            else { dragged = true }
            guard dragged, !isSubviewCollapsed(panes[1]) else { return }

            let available = bounds.width - dividerThickness
            let maximum = widthMode.maximumWidth(available: available)
            let minimum = widthMode.minimumWidth
            guard maximum >= minimum else { return }
            let distance = convert(dragEvent.locationInWindow, from: nil).x - pointer.x
            let proposedWidth = startingWidth - distance
            if released, proposedWidth <= minimum - Self.collapseDragDistance {
                didRequestInspectorCollapse?()
                return
            }

            let width = min(max(proposedWidth, minimum), maximum)
            setInspectorWidth(width)
            if released, panes[1].frame.width != startingWidth {
                didResizeInspector?(panes[1].frame.width)
            }
        }
    }
}

private final class DesktopSessionSplitController: NSSplitViewController {
    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let area = super.splitView(splitView, effectiveRect: proposedEffectiveRect,
                                   forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        guard !area.isEmpty, area.height < 10 else { return area }
        return area.insetBy(dx: 0, dy: (area.height - 10) / 2)
    }
}

class DesktopScopeCapsule: NSView {
    private let glass = NSGlassEffectView()
    private let content = NSView()
    fileprivate let contextButton = DesktopScopeButton(defaultIcon: .server)
    fileprivate let namespaceButton = DesktopScopeButton(defaultIcon: .grid)
    private let separator = NSImageView()
    private var availableWidth: CGFloat = .greatestFiniteMagnitude
    private let capsuleHeight: CGFloat = 36
    private let capsulePadding: CGFloat = 3
    private let inset: CGFloat = 6
    private let separatorWidth: CGFloat = 16
    private let minimumButtonWidth: CGFloat = 88

    private var horizontalInsets: CGFloat { 2 * inset + separatorWidth }
    private var capsuleFrame: NSRect {
        NSRect(x: capsulePadding, y: bounds.midY - capsuleHeight / 2,
               width: max(0, bounds.width - 2 * capsulePadding), height: capsuleHeight)
    }
    fileprivate var interactive = true

    override var intrinsicContentSize: NSSize {
        let contextWidth = contextButton.preferredWidth
        let namespaceWidth = namespaceButton.preferredWidth
        let padding = horizontalInsets + 2 * capsulePadding
        let preferredWidth = contextWidth + namespaceWidth + padding
        let minimumWidth = min(minimumButtonWidth, contextWidth) + min(minimumButtonWidth, namespaceWidth) + padding
        return NSSize(width: min(preferredWidth, max(minimumWidth, availableWidth)), height: capsuleHeight + 2 * capsulePadding)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        glass.cornerRadius = capsuleHeight / 2
        glass.contentView = content
        addSubview(glass)
        separator.image = desktopToolbarSymbol("chevron.forward", pointSize: 9)
        separator.contentTintColor = .tertiaryLabelColor
        separator.setAccessibilityElement(false)
        content.addSubview(contextButton)
        content.addSubview(separator)
        content.addSubview(namespaceButton)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    func updateAvailableWidth(_ width: CGFloat) {
        let previousSize = intrinsicContentSize
        availableWidth = floor(width)
        updateSize(from: previousSize)
    }

    fileprivate func updateSize(from previousSize: NSSize) {
        let size = intrinsicContentSize
        guard size != previousSize else { return }
        // The titlebar sets the accessory height and observes its frame width.
        setFrameSize(NSSize(width: size.width, height: frame.height))
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        glass.frame = capsuleFrame
        let available = max(0, glass.bounds.width - horizontalInsets)
        let preferredContextWidth = contextButton.preferredWidth
        let preferredNamespaceWidth = namespaceButton.preferredWidth
        let contextWidth = min(preferredContextWidth, max(floor(available / 2), available - preferredNamespaceWidth))
        let namespaceWidth = min(preferredNamespaceWidth, available - contextWidth)
        let leading = max(inset, (glass.bounds.width - contextWidth - separatorWidth - namespaceWidth) / 2)
        let y = glass.bounds.midY - 14
        contextButton.frame = NSRect(x: leading, y: y, width: contextWidth, height: 28)
        separator.frame = NSRect(x: contextButton.frame.maxX + (separatorWidth - 8) / 2,
                                 y: glass.bounds.midY - 7, width: 8, height: 14)
        namespaceButton.frame = NSRect(x: contextButton.frame.maxX + separatorWidth, y: y, width: namespaceWidth, height: 28)
    }
}

struct StudioScopeCapsulePreview: View {
    let contextName: String
    let namespaceName: String
    let contextAppearance: DesktopScopeAppearance
    let namespaceAppearance: DesktopScopeAppearance

    var body: some View {
        let contextColor = contextAppearance.color?.title ?? studioText("无颜色")
        let namespaceColor = namespaceAppearance.color?.title ?? studioText("无颜色")
        NativeCapsule(preview: self)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(studioText("Context：\(contextName) · \(contextColor)，Namespace：\(namespaceName) · \(namespaceColor)"))
            .accessibilityIdentifier("settingsEnvironmentCapsulePreview")
    }

    private struct NativeCapsule: NSViewRepresentable {
        let preview: StudioScopeCapsulePreview

        func makeNSView(context: Context) -> DesktopScopeCapsule {
            let capsule = DesktopScopeCapsule(frame: .zero)
            capsule.interactive = false
            updateNSView(capsule, context: context)
            return capsule
        }

        func updateNSView(_ capsule: DesktopScopeCapsule, context: Context) {
            capsule.contextButton.present(value: preview.contextName, help: preview.contextName,
                                          appearance: preview.contextAppearance)
            capsule.namespaceButton.present(value: preview.namespaceName, help: preview.namespaceName,
                                            appearance: preview.namespaceAppearance)
            capsule.invalidateIntrinsicContentSize()
            capsule.needsLayout = true
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: DesktopScopeCapsule, context: Context) -> CGSize? {
            let size = nsView.intrinsicContentSize
            return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
        }
    }
}

private final class DesktopScopeControls: DesktopScopeCapsule {
    private enum MenuAction {
        case context(KubernetesContext)
        case manageContext
        case refresh
        case namespace(DesktopNamespace)
        case temporaryNamespace
        case useEnvironmentDefaultNamespace
        case manageEnvironment
    }

    private let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let openEnvironmentSettings: (DesktopContextKey?) -> Void
    private let scopeEditor = NSPopover()
    private let namespaceEditor = NSPopover()
    private var editingContext: DesktopContextKey?
    private var updates: AnyCancellable?

    private var selectedContext: KubernetesContext? {
        workspace.selectedContext(in: workbench)
    }
    private var currentNamespacePresentation: NamespacePresentation {
        if let connection = workspace.connection, let name = workspace.namespace.name {
            let alias = workbench.preferences.namespaceAlias(for: name, in: connection.environmentScope)
            return NamespacePresentation(name: name, alias: alias, source: workspace.namespaceSource)
        }
        return NamespacePresentation(name: workspace.namespace.title, alias: nil, source: workspace.namespaceSource)
    }

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, openEnvironmentSettings: @escaping (DesktopContextKey?) -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.openEnvironmentSettings = openEnvironmentSettings
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("desktopScopeControls")
        configureMenuButton(contextButton, label: "Context", id: "desktopContext", action: #selector(showContexts))
        configureMenuButton(namespaceButton, label: "Namespace", id: "desktopNamespace", action: #selector(showNamespaces))
        scopeEditor.behavior = .transient
        namespaceEditor.behavior = .transient

        updatePresentation()
        setFrameSize(intrinsicContentSize)
        updates = Publishers.Merge(workspace.objectWillChange, workbench.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updatePresentation() }
    }

    required init?(coder: NSCoder) { nil }

    private func configureMenuButton(_ button: DesktopToolbarButton, label: String, id: String, action: Selector) {
        button.target = self
        button.action = action
        button.setAccessibilityRole(.popUpButton)
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(id)
    }

    private func updatePresentation() {
        let previousSize = intrinsicContentSize
        let context = selectedContext
        let contextAppearance = context.map { workbench.preferences.contextAppearance(in: workbench.contextScope(for: $0)) }
            ?? DesktopScopeAppearance()
        let hasNamespaces = !workspace.configuredNamespaces.isEmpty
        let namespaceAppearance = workspace.connection.map {
            workbench.preferences.namespaceAppearance(for: workspace.namespace.name, in: $0.environmentScope)
        } ?? contextAppearance
        let contextLabel = context.map { workbench.contextAlias(for: $0) ?? $0.label }
        let contextPrompt = studioText("选择 Context")
        let contextHelp = context.map { "\(contextPrompt)\n\(scopeTitle($0.name, displayName: contextLabel))" } ?? contextPrompt
        contextButton.present(value: contextLabel ?? studioText("选择 Context…"), help: contextHelp,
                              appearance: contextAppearance, placeholder: contextLabel == nil)

        if scopeEditor.isShown, editingContext != context.map(workbench.contextScope(for:)) {
            scopeEditor.performClose(nil)
        }

        if namespaceEditor.isShown, hasNamespaces || workspace.connection == nil { namespaceEditor.performClose(nil) }
        namespaceButton.isEnabled = context != nil
        let current = currentNamespacePresentation
        let namespaceHelp: String
        let namespaceValue: String
        if context == nil {
            namespaceValue = studioText("命名空间")
            namespaceHelp = studioText("请先选择 Context")
        } else if workspace.isShowingPulse, workspace.namespace.isAggregate {
            namespaceValue = studioText("选择一个命名空间")
            namespaceHelp = namespaceValue
        } else if !hasNamespaces, let name = workspace.namespace.name {
            namespaceValue = studioText("\(name) · 临时")
            namespaceHelp = current.help + "\n" + studioText("此命名空间尚未添加到环境设置。")
        } else {
            namespaceValue = current.title
            namespaceHelp = current.help
        }
        namespaceButton.present(value: namespaceValue, help: namespaceHelp, appearance: namespaceAppearance, placeholder: context == nil)
        updateSize(from: previousSize)
        needsLayout = true
    }

    @objc private func showContexts() {
        let menu = NSMenu()
        let selection = selectedContext
        for context in workbench.contexts {
            let title = scopeTitle(context.name, displayName: workbench.contextAlias(for: context) ?? context.label)
            let item = menuItem(title, action: .context(context), checked: selection == context)
            item.setScopeAppearance(workbench.preferences.contextAppearance(in: workbench.contextScope(for: context)), defaultIcon: .server)
            item.toolTip = title
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        if selectedContext != nil {
            menu.addItem(menuItem(studioText("管理 Context…"), action: .manageContext))
        }
        menu.addItem(menuItem(studioText("在设置中管理环境…"), action: .manageEnvironment))
        menu.addItem(menuItem(studioText("重新检测 kubeconfig"), action: .refresh))
        contextButton.show(menu)
    }

    private func showNamespaceEditor() {
        guard namespaceButton.window != nil, let connection = workspace.connection,
              workspace.configuredNamespaces.isEmpty else { return }
        let editor = DesktopTemporaryNamespaceEditor(workspace: workspace, workbench: workbench,
            connection: connection, name: workspace.namespace.name ?? "") { [weak self] in
                self?.namespaceEditor.performClose(nil)
            }
        namespaceEditor.contentViewController = NSHostingController(rootView: editor.studioLocalized())
        namespaceEditor.show(relativeTo: namespaceButton.bounds, of: namespaceButton, preferredEdge: .minY)
    }

    private func showContextEditor() {
        guard let context = selectedContext else { return }
        let editor = DesktopContextEditor(workbench: workbench, context: context) { [weak self] in
            self?.scopeEditor.performClose(nil)
        }
        let target = workbench.contextScope(for: context)
        guard contextButton.window != nil else { return }
        if scopeEditor.isShown {
            scopeEditor.performClose(nil)
            if target == editingContext { return }
        }
        editingContext = target
        scopeEditor.contentViewController = NSHostingController(rootView: editor.studioLocalized())
        scopeEditor.show(relativeTo: contextButton.bounds, of: contextButton, preferredEdge: .minY)
    }

    @objc private func showNamespaces() {
        guard let context = selectedContext else { return }
        workspace.synchronize(with: workbench)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let scope = workbench.contextScope(for: context)
        let preferences = workbench.preferences
        let aliases = workbench.namespaceDisplayNames(in: scope)
        let configured = workspace.configuredNamespaces
        let canSwitch = workspace.connection != nil && !configured.isEmpty
        if configured.isEmpty {
            menu.addNamespaceHeader(currentNamespacePresentation, hasRealName: !workspace.namespace.isAggregate)
            let temporary = menuItem(studioText("切换临时命名空间…"), action: .temporaryNamespace)
            temporary.isEnabled = workspace.connection != nil
            temporary.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)
            menu.addItem(temporary)
        } else {
            menu.addNamespaceHeader(currentNamespacePresentation, hasRealName: !workspace.namespace.isAggregate)
            let preferred = preferences.workspaceNamespace(for: context, scope: scope, configuredNamespaces: configured).name
            let title = scopeTitle(preferred, displayName: aliases[preferred])
            let reset = menuItem(NamespacePresentation.resetTitle(target: workspace.namespace == .named(preferred) ? nil : title),
                                 action: .useEnvironmentDefaultNamespace)
            reset.isEnabled = canSwitch
            applyNamespaceAppearance(to: reset, name: preferred, in: scope, detail: title)
            menu.addItem(reset)
            menu.addItem(.separator())
        }
        if !workspace.isShowingPulse, !configured.isEmpty {
            let all = menuItem(DesktopNamespace.configured(configured).title, action: .namespace(.all), checked: workspace.namespace.isAggregate)
            all.isEnabled = canSwitch
            applyNamespaceAppearance(to: all, name: nil, in: scope,
                                     detail: studioText("仅查询在设置中保存的命名空间。"))
            menu.addItem(all)
        }
        for name in configured {
            let choice = DesktopNamespace.named(name)
            let title = scopeTitle(name, displayName: aliases[name])
            let item = menuItem(title, action: .namespace(choice), checked: workspace.namespace == choice)
            item.isEnabled = canSwitch
            applyNamespaceAppearance(to: item, name: name, in: scope, detail: title)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let manage = menuItem(studioText("在设置中管理命名空间…"), action: .manageEnvironment)
        manage.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(manage)
        namespaceButton.show(menu)
    }

    private func applyNamespaceAppearance(to item: NSMenuItem, name: String?, in scope: DesktopContextKey, detail: String) {
        let appearance = workbench.preferences.namespaceAppearance(for: name, in: scope)
        item.setScopeAppearance(appearance, defaultIcon: .grid)
        let color = appearance.color?.title ?? studioText("无颜色")
        let icon = (appearance.icon ?? .grid).title
        item.toolTip = detail + "\n" + studioText("颜色：\(color) · 图标：\(icon)")
    }

    private func scopeTitle(_ name: String, displayName: String?) -> String {
        guard let displayName, displayName != name else { return name }
        return "\(displayName) (\(name))"
    }

    private func menuItem(_ title: String, action: MenuAction, checked: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = action
        item.state = checked ? .on : .off
        return item
    }

    @objc private func performMenuAction(_ item: NSMenuItem) {
        guard let action = item.representedObject as? MenuAction else { return }
        switch action {
        case .context(let context):
            scopeEditor.performClose(nil)
            workspace.setContext(context, workbench: workbench)
        case .manageContext:
            DispatchQueue.main.async { [weak self] in self?.showContextEditor() }
        case .refresh:
            Task { await workbench.refresh() }
        case .namespace(let namespace):
            workspace.synchronize(with: workbench)
            guard !workspace.isShowingPulse || namespace.name != nil else { return }
            workspace.setNamespace(namespace)
        case .temporaryNamespace:
            DispatchQueue.main.async { [weak self] in self?.showNamespaceEditor() }
        case .useEnvironmentDefaultNamespace:
            workspace.synchronize(with: workbench)
            workspace.useEnvironmentDefaultNamespace(workbench: workbench)
        case .manageEnvironment:
            let scope = selectedContext.map(workbench.contextScope(for:))
            DispatchQueue.main.async { [weak self] in self?.openEnvironmentSettings(scope) }
        }
    }
}

private struct DesktopTemporaryNamespaceEditor: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let connection: DesktopConnection
    @State var name: String
    let close: () -> Void
    @State private var options: [String] = []
    @State private var reading = false
    @State private var save = false
    @State private var issue: String?
    @FocusState private var focused: Bool

    private var current: Bool {
        workspace.connection == connection && workspace.configuredNamespaces.isEmpty
            && workbench.connection(for: connection.context) == connection
            && workbench.preferences.configuredNamespaces(in: connection.environmentScope).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(connection.context.name).font(.headline).lineLimit(2).truncationMode(.middle)
            HStack {
                TextField(studioText("命名空间名称"), text: $name)
                    .focused($focused).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("desktopTemporaryNamespace")
                    .onSubmit(apply)
                if reading {
                    ProgressView().controlSize(.small)
                } else if options.isEmpty {
                    Button(studioText("读取 Namespace…")) { reading = true }
                } else {
                    Menu(studioText("选择 Namespace…")) {
                        ForEach(options, id: \.self) { value in Button(value) { name = value } }
                    }.fixedSize()
                }
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.secondary) }
            if !name.isEmpty, !DesktopWorkspace.validNamespace(name.trimmed) {
                Text(studioText("请输入有效的 Namespace。")).font(.callout).foregroundStyle(.orange)
            }
            Toggle(studioText("添加到环境设置"), isOn: $save)
            Text(studioText(save ? "保存后，工作台将仅在已配置的命名空间之间切换。"
                                  : "只切换当前窗口，不修改环境设置。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(studioText("取消"), action: close).keyboardShortcut(.cancelAction)
                Button(studioText(save ? "保存并切换" : "切换"), action: apply)
                    .keyboardShortcut(.defaultAction).disabled(!current || !DesktopWorkspace.validNamespace(name.trimmed))
            }
        }
        .padding().frame(width: 365)
        .onAppear { focused = true }
        .onChange(of: current) { if !current { close() } }
        .task(id: reading) {
            guard reading, current else { return }
            issue = nil
            do {
                let result = try await DesktopResourceReader.namespaces(in: connection)
                guard !Task.isCancelled, current else { return }
                options = Set(result).sorted()
                if options.isEmpty { issue = studioText("没有列出 Namespace，可手动填写名称。") }
            } catch {
                guard !Task.isCancelled, current else { return }
                issue = studioText("无法列出 Namespace，可手动填写已知名称。")
            }
            reading = false
        }
    }

    private func apply() {
        let value = name.trimmed
        guard current, DesktopWorkspace.validNamespace(value) else { return }
        if save {
            guard workbench.saveContextSettings(displayName: nil, readOnly: nil,
                namespaceChanges: [value: .init(includeInSettings: true)], for: connection.environmentScope) else {
                issue = workbench.storageIssue ?? studioText("保存失败")
                return
            }
            workspace.synchronize(with: workbench)
        }
        if workspace.setNamespace(.named(value)) { close() }
    }
}

private struct DesktopContextEditor: View {
    @ObservedObject var workbench: WorkbenchModel
    let context: KubernetesContext
    private let scope: DesktopContextKey
    let close: () -> Void
    private let savedDisplayName: String
    private let savedReadOnly: Bool
    private let savedAppearance: DesktopScopeAppearance
    @State private var displayName: String
    @State private var readOnly: Bool
    @State private var appearance: DesktopScopeAppearance

    init(workbench: WorkbenchModel, context: KubernetesContext, close: @escaping () -> Void) {
        self.workbench = workbench
        self.context = context
        self.close = close
        scope = workbench.contextScope(for: context)
        savedDisplayName = workbench.contextAlias(for: context) ?? ""
        savedReadOnly = workbench.isReadOnly(context.name)
        savedAppearance = workbench.preferences.contextAppearance(in: scope)
        _displayName = State(initialValue: savedDisplayName)
        _readOnly = State(initialValue: savedReadOnly)
        _appearance = State(initialValue: savedAppearance)
    }

    private var nameChange: String? {
        let name = displayName.trimmed
        return name == savedDisplayName ? nil : name
    }
    private var readOnlyChange: Bool? { readOnly == savedReadOnly ? nil : readOnly }
    private var appearanceChange: DesktopScopeAppearance? { appearance == savedAppearance ? nil : appearance }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("管理 Context")).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("正在编辑的 Context"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(verbatim: context.name)
                    .font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("contextEditorTarget")
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("显示名称")).font(.callout.weight(.medium))
                TextField(studioText("显示名称"), text: $displayName, prompt: Text(verbatim: context.label))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("contextEditorDisplayName")
                Text(studioText("留空时显示 context 的简称。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            StudioScopeAppearancePicker(appearance: $appearance, defaultIcon: .server)
            Toggle(studioText("此 Context 只读"), isOn: $readOnly)
                .toggleStyle(.switch)
                .accessibilityIdentifier("contextEditorReadOnly")
            if let issue = workbench.storageIssue {
                StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
            }
            HStack {
                Spacer()
                Button(studioText("取消"), action: close)
                    .keyboardShortcut(.cancelAction)
                Button(studioText("保存")) {
                    if workbench.saveContextSettings(displayName: nameChange, readOnly: readOnlyChange,
                                                     appearance: appearanceChange, for: scope) { close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(nameChange == nil && readOnlyChange == nil && appearanceChange == nil)
                .accessibilityIdentifier("contextEditorSave")
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}

private final class DesktopScopeButton: DesktopToolbarButton {
    private static let valueFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private let valueView = NSTextField(labelWithString: "")
    private let iconSize: CGFloat = 16
    private let labelGap: CGFloat = 6
    private let horizontalPadding: CGFloat = 7
    private let defaultIcon: DesktopScopeIcon

    init(defaultIcon: DesktopScopeIcon) {
        self.defaultIcon = defaultIcon
        super.init(symbol: defaultIcon.rawValue, pointSize: 13)
        contentTintColor = .secondaryLabelColor
        valueView.font = Self.valueFont
        valueView.lineBreakMode = .byTruncatingMiddle
        valueView.maximumNumberOfLines = 1
        valueView.setAccessibilityElement(false)
        addSubview(valueView)
    }

    required init?(coder: NSCoder) { nil }

    var preferredWidth: CGFloat {
        let textWidth = (valueView.stringValue as NSString).size(withAttributes: [.font: Self.valueFont]).width
        // Include the text field cell's horizontal insets before allocating room for the separator.
        let labelWidth = ceil(textWidth) + 6
        return 2 * horizontalPadding + iconSize + labelGap + labelWidth
    }

    override var symbolFrame: NSRect {
        let content = bounds.insetBy(dx: min(horizontalPadding, bounds.width / 2), dy: 0)
        return NSRect(x: content.minX, y: bounds.midY - iconSize / 2,
                      width: min(iconSize, content.width), height: iconSize)
    }

    override func layout() {
        super.layout()
        let content = bounds.insetBy(dx: min(horizontalPadding, bounds.width / 2), dy: 0)
        let labelX = min(content.minX + iconSize + labelGap, content.maxX)
        let height = valueView.intrinsicContentSize.height
        valueView.frame = NSRect(x: labelX, y: floor(bounds.midY - height / 2),
                                 width: content.maxX - labelX, height: height)
    }

    override func drawHighlight(hovering: Bool) {
        let active = isHighlighted || menuOpen
        guard isEnabled && (hovering || active) else { return }
        let highlightBounds = bounds.insetBy(dx: 1, dy: 2)
        guard !highlightBounds.isEmpty else { return }
        NSColor.labelColor.withAlphaComponent(active ? 0.13 : 0.07).setFill()
        capsule(in: highlightBounds).fill()
    }

    func present(value: String, help: String, appearance: DesktopScopeAppearance, placeholder: Bool = false) {
        valueView.textColor = !isEnabled ? .tertiaryLabelColor : placeholder ? .secondaryLabelColor : .labelColor
        if valueView.stringValue != value { valueView.stringValue = value }
        setSymbol((appearance.icon ?? defaultIcon).rawValue, color: appearance.color)
        contentTintColor = appearance.color?.tint ?? .secondaryLabelColor
        let detail = appearance.color.map { help + "\n" + studioText("环境颜色：\($0.title)") } ?? help
        toolTip = detail
        setAccessibilityHelp(detail)
        setAccessibilityValue(isEnabled ? value : nil)
    }
}

private final class DesktopToolbarAccessory: NSTitlebarAccessoryViewController {
    init(lookupButtons: [DesktopToolbarButton], buttons: [DesktopToolbarButton], spacing: CGFloat) {
        let searchGroup = DesktopToolbarGroup(buttons: lookupButtons)
        let paneGroup = DesktopToolbarGroup(buttons: buttons)
        let searchSize = searchGroup.intrinsicContentSize
        let paneSize = paneGroup.intrinsicContentSize
        let width = searchSize.width + paneSize.width + 2 * spacing
        let searchGlass = NSGlassEffectView()
        let paneGlass = NSGlassEffectView()
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: paneSize.height))
        for (glass, group) in [(searchGlass, searchGroup), (paneGlass, paneGroup)] {
            glass.cornerRadius = group.intrinsicContentSize.height / 2
            glass.contentView = group
            glass.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(glass)
        }
        NSLayoutConstraint.activate([
            searchGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            searchGlass.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            searchGlass.heightAnchor.constraint(equalTo: paneGlass.heightAnchor),
            searchGlass.widthAnchor.constraint(equalToConstant: searchSize.width),
            paneGlass.leadingAnchor.constraint(equalTo: searchGlass.trailingAnchor, constant: spacing),
            paneGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -spacing),
            paneGlass.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            paneGlass.heightAnchor.constraint(equalToConstant: paneSize.height),
        ])
    }

    required init?(coder: NSCoder) { nil }
}

private final class DesktopToolbarGroup: NSView {
    private let buttons: [DesktopToolbarButton]
    private let buttonSize = NSSize(width: 36, height: 32)
    private var buttonsWidth: CGFloat { buttonSize.width * CGFloat(buttons.count) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: buttonsWidth + 8, height: buttonSize.height + 4)
    }

    init(buttons: [DesktopToolbarButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        for button in buttons { addSubview(button) }
        setFrameSize(intrinsicContentSize)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let start = bounds.midX - buttonsWidth / 2
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: start + CGFloat(index) * buttonSize.width, y: bounds.midY - buttonSize.height / 2,
                                  width: buttonSize.width, height: buttonSize.height)
        }
    }
}

private final class DesktopPaneToolbarButton: DesktopToolbarButton {
    enum Pane { case sessions, assistant }

    private var updates: AnyCancellable?

    init(controller: DesktopWindowController, pane: Pane) {
        let symbol: String
        let action: Selector
        switch pane {
        case .sessions: (symbol, action) = ("rectangle.bottomthird.inset.filled", #selector(DesktopWindowController.toggleSessions))
        case .assistant: (symbol, action) = ("sparkles", #selector(DesktopWindowController.toggleAssistant))
        }
        super.init(symbol: symbol)
        target = controller
        self.action = action
        switch pane {
        case .sessions: setAccessibilityIdentifier("desktopSessionsToggle")
        case .assistant: setAccessibilityIdentifier("desktopAssistantToggle")
        }
        let update = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let workspace = controller.workspace
            let tint = controller.toolbarEnvironmentColor
            switch pane {
            case .sessions:
                let visible = workspace.isConsoleVisible
                present(label: visible ? studioText("隐藏底部面板") : studioText("显示底部面板"),
                        selected: visible, environmentColor: tint)
            case .assistant:
                let visible = workspace.isAssistantVisible
                let provider = controller.assistantProvider
                setProviderBrand(provider?.brand)
                present(label: provider?.providerName ?? studioText("AI 助手"), selected: visible, environmentColor: tint)
                setAccessibilityHelp(toolTip)
                setAccessibilityExpanded(visible)
            }
        }
        update()
        updates = controller.toolbarButtonChanges.sink { _ in update() }
    }

    required init?(coder: NSCoder) { nil }
}

private class DesktopToolbarButton: NSButton {
    private let symbolView = NSImageView()
    private var symbol: String
    private var symbolColor: DesktopScopeColor?
    private var providerBrand: AIProviderBrand?
    private let pointSize: CGFloat
    private var selected = false
    private var hoverTracking: NSTrackingArea?
    private var hovering = false
    private(set) var menuOpen = false

    init(symbol: String, pointSize: CGFloat = 16) {
        self.symbol = symbol
        self.pointSize = pointSize
        super.init(frame: .zero)
        setButtonType(.momentaryPushIn)
        if let cell = cell as? NSButtonCell {
            cell.highlightsBy = []
            cell.showsStateBy = []
        }
        isBordered = false
        title = ""
        imagePosition = .noImage
        // Center the symbol independently of the button cell's image and baseline insets.
        symbolView.image = desktopToolbarSymbol(symbol, pointSize: pointSize)
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.setAccessibilityElement(false)
        addSubview(symbolView)
        updateSymbolTint()
    }

    required init?(coder: NSCoder) { nil }

    func setSymbol(_ name: String, color: DesktopScopeColor?) {
        guard symbol != name || symbolColor != color else { return }
        symbol = name
        symbolColor = color
        updateSymbolImage()
    }

    func setProviderBrand(_ brand: AIProviderBrand?) {
        guard providerBrand != brand else { return }
        providerBrand = brand
        updateSymbolImage()
        updateSymbolTint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if symbolColor != nil {
            updateSymbolImage()
            needsDisplay = true
        }
    }

    private func updateSymbolImage() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let providerBrand, let mark = NSImage(named: providerBrand.assetName)?.copy() as? NSImage {
                mark.size = NSSize(width: pointSize, height: pointSize)
                mark.isTemplate = providerBrand.usesTemplate
                symbolView.image = mark
            } else {
                symbolView.image = desktopToolbarSymbol(symbol, pointSize: pointSize, tint: isEnabled ? symbolColor?.tint : nil)
            }
        }
    }

    override var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled, symbolColor != nil { updateSymbolImage() }
            updateSymbolTint()
        }
    }

    override var contentTintColor: NSColor? {
        didSet { updateSymbolTint() }
    }

    private func updateSymbolTint() {
        symbolView.contentTintColor = isEnabled ? providerBrand?.nativeTint ?? contentTintColor ?? .labelColor : .tertiaryLabelColor
    }

    var symbolFrame: NSRect {
        let size = min(24, bounds.width, bounds.height)
        return NSRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
    }

    override func layout() {
        super.layout()
        symbolView.frame = symbolFrame
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawHighlight(hovering: hovering)
        super.draw(dirtyRect)
    }

    func drawHighlight(hovering: Bool) {
        guard isEnabled else { return }
        let highlightBounds = bounds.insetBy(dx: 2, dy: 2)
        if selected {
            guard hovering else { return }
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            (symbolColor?.tint ?? NSColor.controlAccentColor).withAlphaComponent(dark ? 0.08 : 0.05).setFill()
            capsule(in: highlightBounds).fill()
        } else if hovering || menuOpen || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.20 : 0.13).setFill()
            capsule(in: highlightBounds).fill()
        }
    }

    func capsule(in rect: NSRect) -> NSBezierPath {
        let radius = min(rect.width, rect.height) / 2
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    func present(label: String, selected: Bool, environmentColor: DesktopScopeColor?) {
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? 1 : 0)
        state = .off
        self.selected = selected
        let tint = selected ? environmentColor : nil
        setSymbol(symbol, color: tint)
        contentTintColor = selected ? tint?.tint ?? .controlAccentColor : .secondaryLabelColor
        needsDisplay = true
    }

    func show(_ menu: NSMenu) {
        menuOpen = true
        setAccessibilityExpanded(true)
        needsDisplay = true
        displayIfNeeded()
        defer {
            state = .off
            menuOpen = false
            hovering = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
            setAccessibilityExpanded(false)
            needsDisplay = true
        }
        let y = isFlipped ? bounds.maxY + 4 : bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: y), in: self)
    }
}

private func desktopToolbarSymbol(_ name: String, pointSize: CGFloat = 16, tint: NSColor? = nil) -> NSImage? {
    let size = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
    let configuration = tint.map { size.applying(.init(paletteColors: [$0])) } ?? size
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    image?.isTemplate = tint == nil
    return image
}
