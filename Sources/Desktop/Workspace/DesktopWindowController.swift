import AppKit
import Combine
import SwiftUI

@MainActor
final class DesktopWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let didClose: (DesktopWindowController) -> Void
    private let openEnvironmentSettings: (DesktopContextKey?) -> Void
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
    private var inputMonitor: Any?
    private var doubleShift = DesktopDoubleShift()
    private var lastResourceClick: DesktopResourceRow.ID?
    private var inspectorClick: Task<Void, Never>?

    init(workbench: WorkbenchModel, maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences,
         openQuickCommands: @escaping (DesktopWorkspace) -> Void,
         openSettings: @escaping () -> Void, openToolsSettings: @escaping () -> Void,
         openAISettings: @escaping () -> Void,
         openEnvironmentSettings: @escaping (DesktopContextKey?) -> Void,
         didClose: @escaping (DesktopWindowController) -> Void) {
        self.workbench = workbench
        self.didClose = didClose
        self.openEnvironmentSettings = openEnvironmentSettings
        let workspace = DesktopWorkspace(maintenance: maintenance, betaPreferences: betaPreferences)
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
        window.minSize = minimum
        window.collectionBehavior.insert(.fullScreenPrimary)
        let layout = DesktopSplitLayout(workspace: workspace, workbench: workbench,
                                        openQuickCommands: { [weak workspace] in
                                            if let workspace { openQuickCommands(workspace) }
                                        }, openSettings: openSettings,
                                        openToolsSettings: openToolsSettings,
                                        openAISettings: openAISettings,
                                        refreshResources: { [weak self] in self?.refreshResources() })
        self.layout = layout
        let content = NSViewController()
        content.view = NSView()
        content.addChild(layout.controller)
        let splitView = layout.controller.view
        splitView.frame = content.view.bounds
        splitView.autoresizingMask = [.width, .height]
        content.view.addSubview(splitView)
        window.contentViewController = content
        layoutUpdates = Publishers.MergeMany(
            workspace.$showingSidebar.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingInspector.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingAssistant.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionsVisible.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionPaneExpanded.map { _ in () }.eraseToAnyPublisher(),
            workspace.$batchMode.map { _ in () }.eraseToAnyPublisher(),
            workspace.$kind.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingPulse.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingCommandHistory.map { _ in () }.eraseToAnyPublisher(),
            workspace.$auxiliaryPage.map { _ in () }.eraseToAnyPublisher(),
            workspace.$xrayRequest.map { _ in () }.eraseToAnyPublisher(),
            workspace.$rbacSubjectRequest.map { _ in () }.eraseToAnyPublisher(),
            workspace.$foundInspection.map { _ in () }.eraseToAnyPublisher()
        )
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
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.center()
        updateToolbarGeometry()
    }

    required init?(coder: NSCoder) { nil }

    func updateLocalizedLabels() {
        window?.title = workspace.contextName.map {
            "\($0) / \(workspace.namespace.title) · \(DeckBrand.name)"
        } ?? DeckBrand.name
        installToolbar()
    }

    private func installToolbar() {
        guard let window else { return }
        closeResourceFinder()
        let toolbar = NSToolbar(identifier: "LEOStudioDesktop")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar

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
        guard let window, let finderButton else { return }
        if let paneAccessory, let index = window.titlebarAccessoryViewControllers.firstIndex(of: paneAccessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        finderButton.removeFromSuperview()
        var lookupButtons = [finderButton]
        if assistantEnabled { lookupButtons.append(DesktopPaneToolbarButton(controller: self, pane: .assistant)) }
        let panes = DesktopToolbarAccessory(lookupButtons: lookupButtons, buttons: [
            DesktopPaneToolbarButton(controller: self, pane: .sessions),
            DesktopPaneToolbarButton(controller: self, pane: .inspector),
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
        // Allow for the native margins around the scope item.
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
        guard let window, window.isKeyWindow, event.window == nil || event.window === window,
              window.attachedSheet == nil else {
            doubleShift.reset()
            return false
        }

        // Finder and the resource table now share a window. Let Finder consume its own input.
        guard finderOverlay == nil else { return false }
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
        let previousRow = lastResourceClick
        lastResourceClick = nil
        inspectorClick?.cancel()
        guard event.type == .leftMouseDown, event.clickCount <= 2,
              event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers).isEmpty,
              workspace.hasResourceBrowser,
              !workspace.usesPodGroups,
              !(workspace.compactResourceLayout && workspace.isInspectorVisible),
              let request = workspace.request,
              let hit = layout?.resourceRow(at: event.locationInWindow) else { return }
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
        lastResourceClick = row.id
        if row.pod != nil, workspace.compactResourceLayout, !workspace.batchMode, workspace.selection == row.id {
            workspace.inspectSelection()
        }

        let doubleClick = event.clickCount == 2 && previousRow == row.id
        let configuration = row.reference.kind.configurationKind != nil
        let openYAML = doubleClick && configuration && !workspace.batchMode
        let openLog = doubleClick && row.pod != nil
        guard openYAML || openLog else { return }
        inspectorClick = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, let selected = workspace.selectedRow, selected.id == row.id else { return }
            if openYAML { workspace.inspectSelection(tab: .yaml) }
            else { workspace.openLog(selected) }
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

    @objc func toggleInspector() {
        guard workspace.canShowInspector else { return }
        if workspace.isInspectorVisible { workspace.closeRightPane() }
        else { workspace.showResourceInspector() }
    }

    @objc func toggleAssistant() {
        guard workspace.shows(.aiAssistant) else { return }
        if workspace.isAssistantVisible { workspace.closeRightPane() }
        else { workspace.showAssistant() }
    }

    @objc private func toggleResourceFinder() {
        if finderOverlay == nil { showResourceFinder() }
        else { closeResourceFinder() }
    }

    private func updateFinderButton(expanded: Bool) {
        guard let finderButton else { return }
        finderButton.present(label: studioText("查找资源"), selected: expanded)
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
        let finder = DesktopResourceFinder(workspace: workspace, scope: request, updateSearch: { [weak self] query in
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
            let defaults = UserDefaults.standard
            let key = DesktopResourceSearchHistory.storageKey
            if let updated = DesktopResourceSearchHistory.dataByRecording(query, in: DesktopContextKey(request.connection),
                                                                        from: defaults.data(forKey: key) ?? Data()) {
                defaults.set(updated, forKey: key)
            }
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
        while let candidate = view {
            if candidate.identifier?.rawValue == "desktopLogConsole" {
                workspace.logFindRequest += 1
                return
            }
            view = candidate.superview
        }
        if workspace.sessionTab == .logs && (workspace.sessionPaneExpanded || workspace.logSearchFocused) {
            workspace.logFindRequest += 1
        } else if workspace.sessionTab == .activity && (workspace.sessionPaneExpanded || workspace.activitySearchFocused) {
            workspace.activityFindRequest += 1
        } else if workspace.showingCommandHistory {
            workspace.commandHistoryFindRequest += 1
        }
        else { workspace.findRequest += 1 }
    }

    private static let scopeTool = NSToolbarItem.Identifier("scope")
    private static let toolbarItemSpacing: CGFloat = 8

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.scopeTool]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == Self.scopeTool else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = studioText("Kubernetes 环境")
        let controls = DesktopScopeControls(workspace: workspace, workbench: workbench, openEnvironmentSettings: openEnvironmentSettings)
        if flag { scopeControls = controls }
        item.view = controls
        item.visibilityPriority = .user
        return item
    }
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
    private static let inspectorMinimum: CGFloat = 380
    private static let assistantMinimum: CGFloat = 345
    private static let tableMinimum: CGFloat = 250
    private static let compactWidth: CGFloat = 670
    let controller = NSSplitViewController()
    private let rows = DesktopSessionSplitController()
    private let columns = DesktopInspectorSplitController()
    private let sidebar: NSSplitViewItem
    private let inspector: NSSplitViewItem
    private let logs: NSSplitViewItem
    private let expandedSessions: NSViewController
    private let resourceHost: NSViewController
    private weak var workspace: DesktopWorkspace?
    private var widthUpdates: AnyCancellable?
    private var sessionHeight: CGFloat = 285
    private var preferredResourceWidth: CGFloat = 280
    private var preferredBatchResourceWidth: CGFloat?
    private var preferredAssistantWidth: CGFloat = 410
    private var showingBatchLayout = false
    private var showingAssistantLayout = false
    private var centerWidth: CGFloat = 0

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel,
         openQuickCommands: @escaping () -> Void, openSettings: @escaping () -> Void,
         openToolsSettings: @escaping () -> Void, openAISettings: @escaping () -> Void, refreshResources: @escaping () -> Void) {
        self.workspace = workspace
        let sidebarHost = Self.host(DesktopResourceSidebar(workspace: workspace,
                                                           openQuickCommands: openQuickCommands))
        resourceHost = Self.host(DesktopWorkspaceView(workspace: workspace, workbench: workbench,
                                                       openSettings: openSettings, openToolsSettings: openToolsSettings,
                                                       openAISettings: openAISettings))
        let inspectorHost = Self.host(DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench,
                                                               openAISettings: openAISettings))
        let logHost = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench, maintenance: workspace.maintenance))
        expandedSessions = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                        maintenance: workspace.maintenance, expandedPane: true))

        sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = DesktopResourceSidebar.width
        sidebar.maximumThickness = DesktopResourceSidebar.width
        sidebar.canCollapse = true
        sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

        inspector = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        inspector.minimumThickness = Self.inspectorMinimum
        inspector.holdingPriority = .defaultLow
        inspector.canCollapse = true
        inspector.canCollapseFromWindowResize = true
        inspector.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspector.isCollapsed = true

        let resourceSplit = DesktopInspectorSplitView()
        resourceSplit.isVertical = true
        resourceSplit.dividerStyle = .thin
        columns.splitView = resourceSplit
        rows.splitView.isVertical = false
        rows.splitView.dividerStyle = .thin
        let resources = NSSplitViewItem(viewController: resourceHost)
        resources.minimumThickness = 185
        logs = NSSplitViewItem(viewController: logHost)
        logs.minimumThickness = 235
        logs.preferredThicknessFraction = 0.34
        // Keep the session height on window resize while letting AppKit's 490-priority drag win.
        logs.holdingPriority = .init(rawValue: 300)
        logs.isCollapsed = true
        rows.addSplitViewItem(resources)
        rows.addSplitViewItem(logs)

        controller.splitView.isVertical = true
        controller.splitView.dividerStyle = .thin
        controller.addSplitViewItem(sidebar)
        // The right column spans the resource list and the bottom console.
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
        let table = NSSplitViewItem(viewController: main)
        table.minimumThickness = Self.tableMinimum
        columns.addSplitViewItem(table)
        columns.addSplitViewItem(inspector)
        let status = Self.host(DesktopWindowStatusBar(workspace: workspace, workbench: workbench, refresh: refreshResources))
        for child in [columns, status] {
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
            columns.view.topAnchor.constraint(equalTo: center.view.topAnchor),
            columns.view.bottomAnchor.constraint(equalTo: status.view.topAnchor),
            status.view.bottomAnchor.constraint(equalTo: center.view.bottomAnchor),
            status.view.heightAnchor.constraint(equalToConstant: DesktopWindowStatusBar.height),
        ])
        expandedSessions.view.isHidden = true
        controller.addSplitViewItem(NSSplitViewItem(viewController: center))
        resourceSplit.didDragDivider = { [weak self] width in
            guard let self else { return }
            if self.workspace?.isAssistantVisible == true {
                self.preferredAssistantWidth = self.centerWidth - self.columns.splitView.dividerThickness - width
            }
            else if self.workspace?.isBatchPage == true { self.preferredBatchResourceWidth = width }
            else { self.preferredResourceWidth = width }
        }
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
        let logs = workspace.sessionsVisible && !workspace.showingCommandHistory
        let openingSessions = logs && self.logs.isCollapsed
        let fullPane = logs && workspace.sessionPaneExpanded
        if !logs && !self.logs.isCollapsed {
            sessionHeight = self.logs.viewController.view.frame.height
        }
        rows.view.isHidden = fullPane
        expandedSessions.view.isHidden = !fullPane
        if !fullPane { set(self.logs, collapsed: !logs) }
        if openingSessions && !fullPane {
            let split = rows.splitView
            split.layoutSubtreeIfNeeded()
            let available = split.bounds.height - split.dividerThickness
            let resourcesMinimum = rows.splitViewItems[0].minimumThickness
            if available >= resourcesMinimum + self.logs.minimumThickness {
                let height = min(max(sessionHeight, self.logs.minimumThickness), available - resourcesMinimum)
                split.setPosition(available - height, ofDividerAt: 0)
            }
        }
    }

    private func updateSidebar(visible: Bool) {
        guard visible == sidebar.isCollapsed else { return }
        let split = controller.splitView
        let remainingWidth = split.bounds.width - (visible ? DesktopResourceSidebar.width + split.dividerThickness : 0)
        if remainingWidth > 0 && remainingWidth < Self.compactWidth {
            updateCompactMode(remainingWidth)
            set(inspector, collapsed: true)
        }
        set(sidebar, collapsed: !visible)
        split.layoutSubtreeIfNeeded()
        updateWidth(split.arrangedSubviews[1].bounds.width, forceLayout: true)
    }

    private func updateWidth(_ width: CGFloat, forceLayout: Bool = false) {
        guard width > 0, forceLayout || width != centerWidth else { return }
        centerWidth = width
        updateCompactMode(width)
        updateInspector(restoreWidth: true)
    }

    private func updateCompactMode(_ width: CGFloat) {
        guard let workspace else { return }
        let threshold = workspace.isAssistantVisible
            ? Self.tableMinimum + Self.assistantMinimum + columns.splitView.dividerThickness : Self.compactWidth
        let compact = width < threshold
        guard compact != workspace.compactResourceLayout else { return }
        workspace.compactInspectorOpen = compact && workspace.showingInspector && workspace.hasInspectorContent
        workspace.compactResourceLayout = compact
    }

    private func updateInspector(restoreWidth: Bool = false) {
        guard let workspace else { return }
        let changedLayout = showingBatchLayout != workspace.isBatchPage || showingAssistantLayout != workspace.isAssistantVisible
        showingBatchLayout = workspace.isBatchPage
        showingAssistantLayout = workspace.isAssistantVisible
        let wasCollapsed = inspector.isCollapsed
        let split = columns.splitView
        let available = centerWidth - split.dividerThickness
        let minimum = showingAssistantLayout ? Self.assistantMinimum : Self.inspectorMinimum
        guard workspace.isInspectorVisible || workspace.isAssistantVisible, !workspace.compactResourceLayout,
              available >= Self.tableMinimum + minimum else {
            set(inspector, collapsed: true)
            return
        }
        if minimum < inspector.minimumThickness { inspector.minimumThickness = minimum }
        inspector.maximumThickness = available - Self.tableMinimum
        inspector.minimumThickness = minimum
        set(inspector, collapsed: false)
        if restoreWidth || wasCollapsed || changedLayout {
            split.layoutSubtreeIfNeeded()
            let preferredWidth = if showingAssistantLayout { available - preferredAssistantWidth }
                else if showingBatchLayout { preferredBatchResourceWidth ?? min(available * 0.52, 580) }
                else { preferredResourceWidth }
            let width = min(max(preferredWidth, Self.tableMinimum), available - minimum)
            split.setPosition(width, ofDividerAt: 0)
        }
    }

    private func set(_ item: NSSplitViewItem, collapsed: Bool) {
        if item.isCollapsed != collapsed { item.isCollapsed = collapsed }
    }

    private static func host<V: View>(_ view: V) -> NSViewController {
        let host = NSHostingController(rootView: view.studioLocalized())
        host.sizingOptions = []
        return host
    }
}

private final class DesktopInspectorSplitController: NSSplitViewController {
    override func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
}

private final class DesktopInspectorSplitView: NSSplitView {
    var didDragDivider: ((CGFloat) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let browser = arrangedSubviews.first
        let oldWidth = browser?.frame.width
        super.mouseDown(with: event)
        if let width = browser?.frame.width, width > 0, width != oldWidth {
            didDragDivider?(width)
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

private final class DesktopScopeControls: NSView {
    private enum MenuAction {
        case context(KubernetesContext)
        case manageContext
        case refresh
        case namespace(DesktopNamespace)
        case useEnvironmentDefaultNamespace
        case namespaceEntry
        case editNamespaceName
        case manageEnvironment
    }

    private enum EditTarget: Equatable {
        case context(DesktopContextKey)
        case namespace(DesktopContextKey, String)
    }

    private let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let openEnvironmentSettings: (DesktopContextKey?) -> Void
    private let contextButton = DesktopScopeButton(symbol: "server.rack")
    private let namespaceButton = DesktopScopeButton(symbol: "square.grid.2x2")
    private let separator = NSImageView()
    private let scopeEditor = NSPopover()
    private var editingTarget: EditTarget?
    private var updates: AnyCancellable?
    private var availableWidth: CGFloat = .greatestFiniteMagnitude
    private let inset: CGFloat = 6
    private let separatorWidth: CGFloat = 16
    private let minimumButtonWidth: CGFloat = 88

    private var horizontalInsets: CGFloat { 2 * inset + separatorWidth }
    private var selectedContext: KubernetesContext? {
        workbench.contexts.first { $0.name == workspace.contextName }
    }
    private var namespaceEditTarget: EditTarget? {
        guard let connection = workspace.connection, case .named(let namespace) = workspace.namespace else { return nil }
        return .namespace(DesktopContextKey(connection), namespace)
    }

    private var currentNamespacePresentation: NamespacePresentation {
        let title = workspace.namespace.title
        let alias: String?
        if case .namespace(let scope, let name) = namespaceEditTarget {
            alias = workbench.preferences.namespaceAlias(for: name, in: scope)
        } else {
            alias = nil
        }
        return NamespacePresentation(name: title, alias: alias, source: workspace.namespaceSource)
    }

    override var intrinsicContentSize: NSSize {
        let contextWidth = contextButton.preferredWidth
        let namespaceWidth = namespaceButton.preferredWidth
        let preferredWidth = contextWidth + namespaceWidth + horizontalInsets
        let minimumWidth = min(minimumButtonWidth, contextWidth) + min(minimumButtonWidth, namespaceWidth) + horizontalInsets
        return NSSize(width: min(preferredWidth, max(minimumWidth, availableWidth)), height: 32)
    }

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, openEnvironmentSettings: @escaping (DesktopContextKey?) -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.openEnvironmentSettings = openEnvironmentSettings
        super.init(frame: .zero)
        separator.image = desktopToolbarSymbol("chevron.forward", pointSize: 9)
        separator.contentTintColor = .tertiaryLabelColor
        separator.setAccessibilityElement(false)
        addSubview(contextButton)
        addSubview(separator)
        addSubview(namespaceButton)
        configureMenuButton(contextButton, label: "Context", id: "desktopContext", action: #selector(showContexts))
        configureMenuButton(namespaceButton, label: "Namespace", id: "desktopNamespace", action: #selector(showNamespaces))
        scopeEditor.behavior = .transient

        updatePresentation()
        setFrameSize(intrinsicContentSize)
        updates = Publishers.Merge(workspace.objectWillChange, workbench.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updatePresentation() }
    }

    required init?(coder: NSCoder) { nil }

    func updateAvailableWidth(_ width: CGFloat) {
        let previousSize = intrinsicContentSize
        availableWidth = floor(width)
        updateSize(from: previousSize)
    }

    private func updateSize(from previousSize: NSSize) {
        let size = intrinsicContentSize
        guard size != previousSize else { return }
        // A custom toolbar view can be in the overflow menu when its width changes.
        setFrameSize(size)
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        let available = max(0, bounds.width - horizontalInsets)
        let preferredContextWidth = contextButton.preferredWidth
        let preferredNamespaceWidth = namespaceButton.preferredWidth
        let contextWidth = min(preferredContextWidth, max(floor(available / 2), available - preferredNamespaceWidth))
        let namespaceWidth = min(preferredNamespaceWidth, available - contextWidth)
        let leading = max(inset, (bounds.width - contextWidth - separatorWidth - namespaceWidth) / 2)
        let y = bounds.midY - 14
        contextButton.frame = NSRect(x: leading, y: y, width: contextWidth, height: 28)
        separator.frame = NSRect(x: contextButton.frame.maxX + (separatorWidth - 8) / 2,
                                 y: bounds.midY - 7, width: 8, height: 14)
        namespaceButton.frame = NSRect(x: contextButton.frame.maxX + separatorWidth, y: y, width: namespaceWidth, height: 28)
    }

    private func configureMenuButton(_ button: DesktopToolbarButton, label: String, id: String, action: Selector) {
        button.target = self
        button.action = action
        button.setAccessibilityRole(.popUpButton)
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(id)
    }

    private func updatePresentation() {
        let previousSize = intrinsicContentSize
        let contextName = workspace.contextName
        let context = selectedContext
        let contextLabel = context.map { workbench.contextAlias(for: $0) ?? $0.label } ?? contextName
        let contextPrompt = studioText("选择 Context")
        let contextHelp = contextName.map { "\(contextPrompt)\n\(scopeTitle($0, displayName: contextLabel))" } ?? contextPrompt
        contextButton.present(value: contextLabel ?? studioText("选择 Context…"), help: contextHelp, placeholder: contextLabel == nil)

        if scopeEditor.isShown, let editingTarget {
            let currentTarget: EditTarget? = switch editingTarget {
            case .context: context.map { .context(workbench.contextScope(for: $0)) }
            case .namespace: namespaceEditTarget
            }
            if editingTarget != currentTarget { scopeEditor.performClose(nil) }
        }

        namespaceButton.isEnabled = workspace.connection != nil
        let current = currentNamespacePresentation
        let namespaceHelp: String
        if namespaceButton.isEnabled {
            namespaceHelp = [current.help, workspace.namespaceError].compactMap { $0 }.joined(separator: "\n")
        } else if context != nil && workbench.tools.kubectl == nil {
            namespaceHelp = studioText("未找到 kubectl")
        } else {
            namespaceHelp = studioText("请先选择 Context")
        }
        namespaceButton.present(value: namespaceButton.isEnabled ? (current.alias ?? current.name) : studioText("命名空间"),
                                help: namespaceHelp)
        updateSize(from: previousSize)
        needsLayout = true
    }

    @objc private func showContexts() {
        let menu = NSMenu()
        for context in workbench.contexts {
            let title = scopeTitle(context.name, displayName: workbench.contextAlias(for: context) ?? context.label)
            let item = menuItem(title, action: .context(context), checked: workspace.contextName == context.name)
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

    private func showContextEditor() {
        guard let context = selectedContext else { return }
        let editor = DesktopContextEditor(workbench: workbench, context: context) { [weak self] in
            self?.scopeEditor.performClose(nil)
        }
        showEditor(editor, target: .context(workbench.contextScope(for: context)), from: contextButton)
    }

    private func showNamespaceEditor() {
        guard let target = namespaceEditTarget, case .namespace(let scope, let namespace) = target else { return }
        let editor = StudioNamespaceAliasEditor(workbench: workbench, scope: scope, namespace: namespace) { [weak self] in
            self?.scopeEditor.performClose(nil)
        }
        showEditor(editor, target: target, from: namespaceButton)
    }

    private func showEditor(_ editor: some View, target: EditTarget, from button: DesktopScopeButton) {
        guard button.window != nil else { return }
        if scopeEditor.isShown {
            scopeEditor.performClose(nil)
            if target == editingTarget { return }
        }
        editingTarget = target
        scopeEditor.contentViewController = NSHostingController(rootView: editor.studioLocalized())
        scopeEditor.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func showNamespaces() {
        guard let connection = workspace.connection else { return }
        let menu = NSMenu()
        let names = workbench.namespaceDisplayNames(in: DesktopContextKey(connection))
        let scope = workbench.contextScope(for: connection.context)
        let configured = workbench.preferences.workspaceNamespace(for: connection.context, kubeconfig: scope.kubeconfig).name
        let current = currentNamespacePresentation
        menu.addNamespaceHeader(current, hasRealName: workspace.namespace != .all)

        let target = scopeTitle(configured, displayName: names[configured])
        let reset = menuItem(NamespacePresentation.resetTitle(target: workspace.namespace == .named(configured) ? nil : target),
                             action: .useEnvironmentDefaultNamespace)
        reset.toolTip = target
        menu.addItem(reset)
        menu.addItem(.separator())
        let known = Set(workspace.namespaceChoices).union(names.keys).union([configured]).sorted()
        let choices = [DesktopNamespace.all] + known.map(DesktopNamespace.named)
        for choice in choices {
            let title: String
            switch choice {
            case .all: title = choice.title
            case .named(let name): title = scopeTitle(name, displayName: names[name])
            }
            let item = menuItem(title, action: .namespace(choice), checked: workspace.namespace == choice)
            item.toolTip = title
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(menuItem(studioText("输入命名空间…"), action: .namespaceEntry))
        if namespaceEditTarget != nil {
            menu.addItem(menuItem(studioText("编辑显示名称…"), action: .editNamespaceName))
        }
        menu.addItem(menuItem(studioText("在设置中管理环境…"), action: .manageEnvironment))
        namespaceButton.show(menu)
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
            workspace.setNamespace(namespace)
        case .useEnvironmentDefaultNamespace:
            workspace.useEnvironmentDefaultNamespace(workbench: workbench)
        case .namespaceEntry:
            workspace.showingNamespaceEntry = true
        case .editNamespaceName:
            DispatchQueue.main.async { [weak self] in self?.showNamespaceEditor() }
        case .manageEnvironment:
            let scope = selectedContext.map(workbench.contextScope(for:))
            DispatchQueue.main.async { [weak self] in self?.openEnvironmentSettings(scope) }
        }
    }
}

private struct DesktopContextEditor: View {
    @ObservedObject var workbench: WorkbenchModel
    let context: KubernetesContext
    private let scope: DesktopContextKey
    let close: () -> Void
    private let savedDisplayName: String
    private let savedReadOnly: Bool
    @State private var displayName: String
    @State private var readOnly: Bool

    init(workbench: WorkbenchModel, context: KubernetesContext, close: @escaping () -> Void) {
        self.workbench = workbench
        self.context = context
        self.close = close
        scope = workbench.contextScope(for: context)
        savedDisplayName = workbench.contextAlias(for: context) ?? ""
        savedReadOnly = workbench.isReadOnly(context.name)
        _displayName = State(initialValue: savedDisplayName)
        _readOnly = State(initialValue: savedReadOnly)
    }

    private var nameChange: String? {
        let name = displayName.trimmed
        return name == savedDisplayName ? nil : name
    }
    private var readOnlyChange: Bool? { readOnly == savedReadOnly ? nil : readOnly }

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
                    if workbench.saveContextSettings(displayName: nameChange, readOnly: readOnlyChange, for: scope) { close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(nameChange == nil && readOnlyChange == nil)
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

    init(symbol: String) {
        super.init(symbol: symbol, pointSize: 13)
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

    func present(value: String, help: String, placeholder: Bool = false) {
        valueView.textColor = !isEnabled ? .tertiaryLabelColor : placeholder ? .secondaryLabelColor : .labelColor
        if valueView.stringValue != value { valueView.stringValue = value }
        toolTip = help
        setAccessibilityHelp(help)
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
    enum Pane { case sessions, inspector, assistant }

    private var updates: AnyCancellable?

    init(controller: DesktopWindowController, pane: Pane) {
        let workspace = controller.workspace
        let symbol: String
        let action: Selector
        switch pane {
        case .sessions: (symbol, action) = ("rectangle.bottomthird.inset.filled", #selector(DesktopWindowController.toggleSessions))
        case .inspector: (symbol, action) = ("tablecells", #selector(DesktopWindowController.toggleInspector))
        case .assistant: (symbol, action) = ("sparkles", #selector(DesktopWindowController.toggleAssistant))
        }
        super.init(symbol: symbol)
        target = controller
        self.action = action
        switch pane {
        case .sessions: setAccessibilityIdentifier("desktopSessionsToggle")
        case .inspector: setAccessibilityIdentifier("desktopInspectorToggle")
        case .assistant: setAccessibilityIdentifier("desktopAssistantToggle")
        }
        let update = { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            switch pane {
            case .sessions:
                let visible = workspace.sessionsVisible
                present(label: visible ? studioText("隐藏底部面板") : studioText("显示底部面板"), selected: visible)
            case .assistant:
                let visible = workspace.isAssistantVisible
                present(label: studioText("AI 助手"), selected: visible)
                setAccessibilityHelp(toolTip)
                setAccessibilityExpanded(visible)
            case .inspector:
                isEnabled = workspace.canShowInspector
                let visible = workspace.isInspectorVisible
                if workspace.hasResourceBrowser && !workspace.compactResourceLayout && !workspace.isAssistantVisible {
                    present(label: visible ? studioText("切换到宽表格") : studioText("显示三栏布局"), selected: !visible)
                } else {
                    present(label: visible ? studioText("隐藏检查器") : studioText("显示检查器"), selected: visible)
                }
            }
        }
        update()
        updates = workspace.objectWillChange.receive(on: DispatchQueue.main).sink { _ in update() }
    }

    required init?(coder: NSCoder) { nil }
}

private class DesktopToolbarButton: NSButton {
    private let symbolView = NSImageView()
    private var selected = false
    private var hoverTracking: NSTrackingArea?
    private var hovering = false
    private(set) var menuOpen = false

    init(symbol: String, pointSize: CGFloat = 16) {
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

    override var isEnabled: Bool {
        didSet { updateSymbolTint() }
    }

    override var contentTintColor: NSColor? {
        didSet { updateSymbolTint() }
    }

    private func updateSymbolTint() {
        symbolView.contentTintColor = isEnabled ? contentTintColor ?? .labelColor : .tertiaryLabelColor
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
        guard isEnabled && (hovering || menuOpen || isHighlighted || selected) else { return }
        let color: NSColor = selected ? .controlAccentColor : .labelColor
        color.withAlphaComponent(isHighlighted ? 0.20 : 0.13).setFill()
        capsule(in: bounds.insetBy(dx: 2, dy: 2)).fill()
    }

    func capsule(in rect: NSRect) -> NSBezierPath {
        let radius = min(rect.width, rect.height) / 2
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    func present(label: String, selected: Bool) {
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? 1 : 0)
        state = .off
        self.selected = selected
        contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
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

private func desktopToolbarSymbol(_ name: String, pointSize: CGFloat = 16) -> NSImage? {
    let size = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(size)
    image?.isTemplate = true
    return image
}
