import AppKit
import Combine
import SwiftUI

@MainActor
final class DesktopWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let didClose: (DesktopWindowController) -> Void
    private let openEnvironmentSettings: (DesktopContextKey?) -> Void
    private var navigationAccessory: DesktopToolbarAccessory?
    private var paneAccessory: DesktopToolbarAccessory?
    private var scopeControls: DesktopScopeControls?
    private var layout: DesktopSplitLayout?
    private var layoutUpdates: AnyCancellable?
    private var widthUpdates: AnyCancellable?
    private var titleUpdates: AnyCancellable?
    private var inputMonitor: Any?
    private var doubleShift = DesktopDoubleShift()
    private var lastResourceClick: DesktopResourceRow.ID?
    private var inspectorClick: Task<Void, Never>?

    init(workbench: WorkbenchModel, maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences,
         openQuickCommands: @escaping (DesktopWorkspace) -> Void,
         openSettings: @escaping () -> Void, configureKubectl: @escaping () -> Void,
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
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = DeckBrand.name
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.minSize = minimum
        window.collectionBehavior.insert(.fullScreenPrimary)
        let layout = DesktopSplitLayout(workspace: workspace, workbench: workbench,
                                        openQuickCommands: { [weak workspace] in
                                            if let workspace { openQuickCommands(workspace) }
                                        }, openResourceFinder: { [weak self] in self?.showResourceFinder() }, openSettings: openSettings,
                                        configureKubectl: configureKubectl,
                                        refreshResources: { [weak self] in self?.refreshResources() })
        self.layout = layout
        window.contentViewController = layout.controller
        layoutUpdates = Publishers.MergeMany(
            workspace.$showingSidebar.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sidebarMode.map { _ in () }.eraseToAnyPublisher(),
            workspace.$showingInspector.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionsVisible.map { _ in () }.eraseToAnyPublisher(),
            workspace.$sessionPaneExpanded.map { _ in () }.eraseToAnyPublisher()
        )
            .receive(on: DispatchQueue.main)
            .sink { [weak layout] _ in layout?.updateVisibility() }
        titleUpdates = workspace.$contextName.combineLatest(workspace.$namespace)
            .sink { [weak window] context, namespace in
                window?.title = context.map { "\($0) / \(namespace.title) · \(DeckBrand.name)" } ?? DeckBrand.name
            }
        window.delegate = self
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown
        ]) { [weak self] event in
            self?.handleInput(event) == true ? nil : event
        }
        installToolbar()
        widthUpdates = layout.$centerWidth.sink { [weak self] centerWidth in
            self?.updateToolbarGeometry(centerWidth: centerWidth)
        }
        window.setContentSize(size)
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
        let toolbar = NSToolbar(identifier: "LEOStudioDesktop")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar

        for accessory in [navigationAccessory, paneAccessory].compactMap({ $0 }) {
            if let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
        }
        // Side accessories keep their capsule height when AppKit compresses toolbar items.
        let navigation = DesktopToolbarAccessory(placement: .left,
            buttons: [DesktopPaneToolbarButton(controller: self, pane: .sidebar)])
        let panes = DesktopToolbarAccessory(placement: .right, buttons: [
            DesktopPaneToolbarButton(controller: self, pane: .sessions),
            DesktopPaneToolbarButton(controller: self, pane: .inspector),
        ], trailingInset: Self.toolbarItemSpacing)
        navigationAccessory = navigation
        paneAccessory = panes
        window.addTitlebarAccessoryViewController(navigation)
        window.addTitlebarAccessoryViewController(panes)
        updateToolbarGeometry()
    }

    private static func minimumWindowSize(in visibleFrame: NSSize) -> NSSize {
        NSSize(width: min(820, max(680, visibleFrame.width)),
               height: min(500, max(470, visibleFrame.height)))
    }

    private func updateToolbarGeometry(centerWidth: CGFloat? = nil) {
        guard let window, let navigationAccessory, let paneAccessory else { return }
        let available = window.screen?.visibleFrame.size ?? window.frame.size
        let compact = min(window.frame.width, available.width) < 920
            || min(window.frame.height, available.height) < 600
            || (window.screen?.backingScaleFactor ?? 2) < 2
        let style: NSWindow.ToolbarStyle = compact ? .unifiedCompact : .unified
        if window.toolbarStyle != style { window.toolbarStyle = style }
        navigationAccessory.update(compact: compact)
        paneAccessory.update(compact: compact)
        let windowWidth = window.frame.width
        let centerWidth = centerWidth ?? layout?.centerWidth ?? 0
        let sidebarWidth = centerWidth > 0 ? windowWidth - centerWidth : 0
        let navigation = navigationAccessory.view
        let navigationEnd = navigation.convert(navigation.bounds, to: nil).maxX
        // The toolbar starts after both the sidebar and the titlebar accessory.
        let leading = max(sidebarWidth, navigationEnd) + Self.toolbarItemSpacing
        let trailing = windowWidth - paneAccessory.view.bounds.width - Self.toolbarItemSpacing
        scopeControls?.updateAvailableWidth(trailing - leading)
    }

    func windowDidResize(_ notification: Notification) { updateToolbarGeometry() }

    func windowDidChangeScreen(_ notification: Notification) {
        if let window, let screen = window.screen {
            window.minSize = Self.minimumWindowSize(in: screen.visibleFrame.size)
        }
        updateToolbarGeometry()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) { updateToolbarGeometry() }

    func windowWillClose(_ notification: Notification) {
        if let inputMonitor {
            NSEvent.removeMonitor(inputMonitor)
            self.inputMonitor = nil
        }
        windowDidResignKey(notification)
        workspace.close()
        didClose(self)
    }

    func windowDidResignKey(_ notification: Notification) {
        doubleShift.reset()
        lastResourceClick = nil
        inspectorClick?.cancel()
    }

    private func handleInput(_ event: NSEvent) -> Bool {
        guard let window, window.isKeyWindow, event.window == nil || event.window === window,
              window.attachedSheet == nil else {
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
        let previousRow = lastResourceClick
        lastResourceClick = nil
        inspectorClick?.cancel()
        guard event.type == .leftMouseDown, event.clickCount <= 2,
              event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers).isEmpty,
              !workspace.showingPulse, workspace.auxiliaryPage == nil,
              workspace.xrayRequest == nil, workspace.rbacSubjectRequest == nil,
              !(workspace.compactResourceLayout && workspace.compactInspectorOpen),
              let request = workspace.request,
              let index = layout?.resourceRow(at: event.locationInWindow) else { return }
        let rows = workspace.visibleRows
        guard rows.indices.contains(index) else { return }
        workspace.dismissFoundResource()
        let row = rows[index]
        lastResourceClick = row.id

        let doubleClick = event.clickCount == 2 && previousRow == row.id
        let configuration = row.reference.kind.configurationKind != nil
        let openYAML = doubleClick && configuration
        let openLog = doubleClick && row.pod != nil
        let alwaysInspect = configuration || row.reference.kind == .cronjobs
        let autoInspect = workspace.automaticallyOpensInspector && !workspace.compactResourceLayout && !workspace.showingInspector
        guard openYAML || openLog || alwaysInspect || autoInspect else { return }
        // Let the table select the row and give a second click time to arrive before resizing it.
        let canReflowTable = !workspace.showingInspector || workspace.compactResourceLayout
        let delay = !doubleClick && canReflowTable && (row.pod != nil || configuration) ? NSEvent.doubleClickInterval : 0
        inspectorClick = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, let selected = workspace.selectedRow, selected.id == row.id else { return }
            if openYAML { workspace.inspectSelection(tab: .yaml) }
            else if openLog { workspace.openLog(selected) }
            else if alwaysInspect { workspace.inspectSelection() }
            else if workspace.automaticallyOpensInspector && !workspace.compactResourceLayout { workspace.inspectSelection() }
        }
    }

    private func handleBatchKey(_ event: NSEvent) -> Bool {
        guard let window, NSApp.keyWindow === window,
              event.window == nil || event.window === window,
              window.attachedSheet == nil, !event.isARepeat,
              workspace.batchMode, !workspace.readOnly, !workspace.resourceSearchActive,
              workspace.resourceFinder == nil, !workspace.showingPulse, !workspace.sessionPaneExpanded,
              workspace.auxiliaryPage == nil, workspace.xrayRequest == nil, workspace.rbacSubjectRequest == nil,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              !(window.firstResponder is DesktopToolbarButton) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if (event.keyCode == 49 || event.charactersIgnoringModifiers == " ") && (modifiers.isEmpty || modifiers == .shift) {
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

    @objc func toggleSidebarMode() {
        if workspace.showingSidebar {
            workspace.sidebarMode = workspace.sidebarMode == .expanded ? .icons : .expanded
        } else {
            workspace.showingSidebar = true
        }
    }

    @objc func toggleSessions() { workspace.toggleSessions() }

    @objc func toggleInspector() {
        if workspace.isInspectorVisible { workspace.hideInspector(); return }
        guard !workspace.compactResourceLayout || workspace.hasInspectorContent else { return }
        workspace.sessionPaneExpanded = false
        workspace.inspectSelection()
    }

    func showResourceFinder() {
        doubleShift.reset()
        layout?.showResourceFinder()
    }

    @objc func refreshResources() {
        if workspace.connection == nil { Task { await workbench.refresh() } }
        else { workspace.refresh() }
    }

    @objc func findInWorkspace() {
        if workspace.resourceFinder != nil { workspace.resourceFinder = nil }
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
        }
        else { workspace.findRequest += 1 }
    }

    private static let scopeTool = NSToolbarItem.Identifier("scope")
    private static let toolbarItemSpacing: CGFloat = 8

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.scopeTool, .flexibleSpace]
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
private final class DesktopSplitLayout {
    private static let inspectorMinimum: CGFloat = 272
    private static let inspectorMaximum: CGFloat = 680
    private static let tableMinimum: CGFloat = 400
    private static let compactWidth: CGFloat = 720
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
    private var expandedSidebarWidth: CGFloat = 176
    private var sidebarMode: DesktopSidebarMode?
    private var sidebarVisible = true
    private var sidebarAnimation: Task<Void, Never>?
    private var pendingResourceFinder: DesktopResourceFinderRequest?
    private var preferredInspectorWidth: CGFloat = 340
    @Published private(set) var centerWidth: CGFloat = 0

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel,
         openQuickCommands: @escaping () -> Void, openResourceFinder: @escaping () -> Void, openSettings: @escaping () -> Void,
         configureKubectl: @escaping () -> Void, refreshResources: @escaping () -> Void) {
        self.workspace = workspace
        let sidebarHost = Self.host(DesktopResourceSidebar(workspace: workspace,
                                                           openQuickCommands: openQuickCommands, openResourceFinder: openResourceFinder))
        resourceHost = Self.host(DesktopWorkspaceView(workspace: workspace, workbench: workbench,
                                                       openSettings: openSettings, configureKubectl: configureKubectl))
        let inspectorHost = Self.host(DesktopInspectorPane(workspace: workspace))
        let logHost = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench, maintenance: workspace.maintenance))
        expandedSessions = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                        maintenance: workspace.maintenance, expandedPane: true))

        sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = 165
        sidebar.maximumThickness = 255
        sidebar.canCollapse = true
        sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

        inspector = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        inspector.minimumThickness = Self.inspectorMinimum
        inspector.maximumThickness = Self.inspectorMaximum
        inspector.preferredThicknessFraction = 0.29
        inspector.holdingPriority = .defaultLow
        inspector.canCollapse = true
        inspector.canCollapseFromWindowResize = true
        inspector.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspector.isCollapsed = true

        let resourceSplit = DesktopInspectorSplitView()
        resourceSplit.isVertical = true
        resourceSplit.dividerStyle = .thin
        columns.splitView = resourceSplit
        let table = NSSplitViewItem(viewController: resourceHost)
        table.minimumThickness = Self.tableMinimum
        columns.addSplitViewItem(table)
        columns.addSplitViewItem(inspector)

        rows.splitView.isVertical = false
        rows.splitView.dividerStyle = .thin
        let resources = NSSplitViewItem(viewController: columns)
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
        // Both layouts share the workspace and sessions. Replacing the center at its existing
        // size avoids resizing the window when AppKit collapses a vertical split item.
        let center = NSViewController()
        center.view = NSView()
        let status = Self.host(DesktopWindowStatusBar(workspace: workspace, workbench: workbench, refresh: refreshResources))
        for child in [rows, expandedSessions, status] {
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
            rows.view.topAnchor.constraint(equalTo: center.view.topAnchor),
            rows.view.bottomAnchor.constraint(equalTo: status.view.topAnchor),
            expandedSessions.view.topAnchor.constraint(equalTo: center.view.topAnchor),
            expandedSessions.view.bottomAnchor.constraint(equalTo: status.view.topAnchor),
            status.view.bottomAnchor.constraint(equalTo: center.view.bottomAnchor),
            status.view.heightAnchor.constraint(equalToConstant: DesktopWindowStatusBar.height),
        ])
        expandedSessions.view.isHidden = true
        controller.addSplitViewItem(NSSplitViewItem(viewController: center))
        resourceSplit.didDragDivider = { [weak self] width in self?.preferredInspectorWidth = width }
        center.view.postsFrameChangedNotifications = true
        widthUpdates = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: center.view)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak center] _ in
                if let width = center?.view.bounds.width { self?.updateWidth(width) }
            }
    }

    func resourceRow(at location: NSPoint) -> Int? {
        let host = resourceHost.view
        guard !host.isHiddenOrHasHiddenAncestor, let parent = host.superview else { return nil }
        var view = host.hitTest(parent.convert(location, from: nil))
        while let hit = view, hit !== host {
            if let table = hit as? NSTableView {
                let point = table.convert(location, from: nil)
                let row = table.row(at: point)
                guard row >= 0, !(workspace?.batchMode == true && table.column(at: point) == 0) else { return nil }
                return row
            }
            view = hit.superview
        }
        return nil
    }

    func updateVisibility() {
        guard let workspace else { return }
        updateSidebar(visible: workspace.showingSidebar, mode: workspace.sidebarMode)
        updateInspector()
        let logs = workspace.sessionsVisible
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

    func showResourceFinder() {
        guard let workspace, let connection = workspace.connection, workspace.resourceFinder == nil else { return }
        pendingResourceFinder = DesktopResourceFinderRequest(connection: connection, namespace: workspace.namespace)
        if !workspace.showingSidebar { workspace.showingSidebar = true }
        updateSidebar(visible: true, mode: workspace.sidebarMode)
        presentPendingResourceFinder()
    }

    private func presentPendingResourceFinder() {
        guard sidebarAnimation == nil, !sidebar.isCollapsed, let workspace, workspace.showingSidebar,
              let request = pendingResourceFinder else { return }
        pendingResourceFinder = nil
        guard workspace.connection == request.connection, workspace.namespace == request.namespace else { return }
        workspace.resourceFinder = request
    }

    private func updateSidebar(visible: Bool, mode: DesktopSidebarMode) {
        if !visible {
            pendingResourceFinder = nil
            if workspace?.resourceFinder != nil { workspace?.resourceFinder = nil }
        }
        let isVisible = !sidebar.isCollapsed
        guard mode != sidebarMode || visible != sidebarVisible ||
                (sidebarAnimation == nil && isVisible != visible) else { return }
        let split = controller.splitView
        let currentWidth = isVisible ? sidebar.viewController.view.frame.width : 0
        if sidebarAnimation == nil && sidebarMode == .expanded && currentWidth >= 165 {
            expandedSidebarWidth = currentWidth
        }
        let targetWidth: CGFloat = visible ? (mode == .icons ? 52 : expandedSidebarWidth) : 0
        let remainingWidth = split.bounds.width - targetWidth - (visible ? split.dividerThickness : 0)
        if remainingWidth > 0 && remainingWidth < Self.compactWidth {
            // Release the right pane before shrinking the center, and reassess after the divider settles.
            updateCompactMode(remainingWidth)
            set(inspector, collapsed: true)
        }
        let animate = sidebarMode != nil && split.window?.isVisible == true && abs(currentWidth - targetWidth) > 1 &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        sidebarAnimation?.cancel()
        sidebarMode = mode
        sidebarVisible = visible
        guard animate else {
            finishSidebar(mode: mode, visible: visible, width: targetWidth)
            return
        }

        // AppKit's final thickness limits would clamp the first divider move to the target mode.
        sidebar.minimumThickness = 1
        sidebar.maximumThickness = 255
        sidebar.canCollapse = false
        set(sidebar, collapsed: false)
        split.layoutSubtreeIfNeeded()
        split.setPosition(max(1, currentWidth), ofDividerAt: 0)

        let start = CACurrentMediaTime()
        sidebarAnimation = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(12))
                guard let self, !Task.isCancelled else { return }
                let progress = min(1, (CACurrentMediaTime() - start) / 0.22)
                if progress == 1 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self.finishSidebar(mode: mode, visible: visible, width: targetWidth)
                    return
                }
                let eased = progress * progress * (3 - 2 * progress)
                split.setPosition(max(1, currentWidth + (targetWidth - currentWidth) * eased), ofDividerAt: 0)
            }
        }
    }

    private func finishSidebar(mode: DesktopSidebarMode, visible: Bool, width: CGFloat) {
        sidebarAnimation = nil
        sidebar.canCollapse = true
        set(sidebar, collapsed: !visible)
        let minimum: CGFloat = mode == .icons ? 52 : 165
        sidebar.minimumThickness = min(sidebar.minimumThickness, minimum)
        sidebar.maximumThickness = mode == .icons ? 52 : 255
        sidebar.minimumThickness = minimum
        let split = controller.splitView
        if visible {
            split.layoutSubtreeIfNeeded()
            split.setPosition(width, ofDividerAt: 0)
        }
        split.layoutSubtreeIfNeeded()
        updateWidth(split.arrangedSubviews[1].bounds.width, forceLayout: true)
        if visible { presentPendingResourceFinder() }
    }

    private func updateWidth(_ width: CGFloat, forceLayout: Bool = false) {
        guard sidebarAnimation == nil, width > 0, forceLayout || width != centerWidth else { return }
        if width != centerWidth { centerWidth = width }
        updateCompactMode(width)
        updateInspector(restoreWidth: true)
    }

    private func updateCompactMode(_ width: CGFloat) {
        let compact = width < Self.compactWidth
        guard let workspace, compact != workspace.compactResourceLayout else { return }
        workspace.compactInspectorOpen = compact && workspace.showingInspector && workspace.hasInspectorContent
        workspace.compactResourceLayout = compact
    }

    private func updateInspector(restoreWidth: Bool = false) {
        guard let workspace else { return }
        let shouldShow = workspace.showingInspector && !workspace.compactResourceLayout
        let wasCollapsed = inspector.isCollapsed
        let split = columns.splitView
        let available = centerWidth - split.dividerThickness
        let maximum = max(Self.inspectorMinimum, min(Self.inspectorMaximum, floor(available * 0.60), available - Self.tableMinimum))
        if !shouldShow { set(inspector, collapsed: true) }
        inspector.maximumThickness = maximum
        guard shouldShow else { return }
        set(inspector, collapsed: false)
        if restoreWidth || wasCollapsed {
            split.layoutSubtreeIfNeeded()
            let width = min(max(preferredInspectorWidth, Self.inspectorMinimum), maximum)
            if available >= Self.tableMinimum + width {
                split.setPosition(available - width, ofDividerAt: 0)
            }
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
        let inspector = arrangedSubviews.last
        let oldWidth = inspector?.frame.width
        super.mouseDown(with: event)
        if let width = inspector?.frame.width, width > 0, width != oldWidth {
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

    private var preferredContextWidth: CGFloat { min(contextButton.preferredWidth, 194) }
    private var preferredNamespaceWidth: CGFloat { min(namespaceButton.preferredWidth, 224) }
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
        let preferredWidth = preferredContextWidth + preferredNamespaceWidth + horizontalInsets
        let minimumWidth = min(minimumButtonWidth, preferredContextWidth)
            + min(minimumButtonWidth, preferredNamespaceWidth) + horizontalInsets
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
        if intrinsicContentSize != previousSize { invalidateIntrinsicContentSize() }
    }

    override func layout() {
        super.layout()
        let available = max(0, bounds.width - horizontalInsets)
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
        if intrinsicContentSize != previousSize { invalidateIntrinsicContentSize() }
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
    private let symbolView = NSImageView()
    private let valueView = NSTextField(labelWithString: "")
    private let iconSize: CGFloat = 16
    private let labelGap: CGFloat = 6
    private let horizontalPadding: CGFloat = 7

    override init(symbol: String) {
        super.init(symbol: symbol)
        image = nil
        imagePosition = .noImage
        symbolView.image = desktopToolbarSymbol(symbol, pointSize: 13)
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.setAccessibilityElement(false)
        valueView.font = Self.valueFont
        valueView.lineBreakMode = .byTruncatingMiddle
        valueView.maximumNumberOfLines = 1
        valueView.setAccessibilityElement(false)
        addSubview(symbolView)
        addSubview(valueView)
    }

    required init?(coder: NSCoder) { nil }

    var preferredWidth: CGFloat {
        let textWidth = (valueView.stringValue as NSString).size(withAttributes: [.font: Self.valueFont]).width
        // Include the text field cell's horizontal insets before allocating room for the separator.
        let labelWidth = ceil(textWidth) + 6
        return 2 * horizontalPadding + iconSize + labelGap + labelWidth
    }

    override func layout() {
        super.layout()
        let content = bounds.insetBy(dx: min(horizontalPadding, bounds.width / 2), dy: 0)
        symbolView.frame = NSRect(x: content.minX, y: bounds.midY - iconSize / 2,
                                  width: min(iconSize, content.width), height: iconSize)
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

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    func present(value: String, help: String, placeholder: Bool = false) {
        symbolView.contentTintColor = isEnabled ? .secondaryLabelColor : .tertiaryLabelColor
        valueView.textColor = !isEnabled ? .tertiaryLabelColor : placeholder ? .secondaryLabelColor : .labelColor
        if valueView.stringValue != value { valueView.stringValue = value }
        toolTip = help
        setAccessibilityHelp(help)
        setAccessibilityValue(isEnabled ? value : nil)
    }
}

private final class DesktopToolbarAccessory: NSTitlebarAccessoryViewController {
    private let group: DesktopToolbarGroup
    private let glass = NSGlassEffectView()
    private let glassHeight: NSLayoutConstraint
    private let trailingInset: CGFloat

    init(placement: NSLayoutConstraint.Attribute, buttons: [DesktopToolbarButton], trailingInset: CGFloat = 0) {
        group = DesktopToolbarGroup(buttons: buttons)
        self.trailingInset = trailingInset
        let size = group.intrinsicContentSize
        glassHeight = glass.heightAnchor.constraint(equalToConstant: size.height)
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = placement
        view = NSView(frame: NSRect(x: 0, y: 0, width: size.width + trailingInset, height: size.height))
        glass.cornerRadius = size.height / 2
        glass.contentView = group
        glass.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -trailingInset),
            glass.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            glassHeight,
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(compact: Bool) {
        guard group.compact != compact else { return }
        group.compact = compact
        let size = group.intrinsicContentSize
        glassHeight.constant = size.height
        glass.cornerRadius = size.height / 2
        // AppKit owns the height of a side accessory and reads the view's width.
        view.setFrameSize(NSSize(width: size.width + trailingInset, height: view.frame.height))
    }
}

private final class DesktopToolbarGroup: NSView {
    private let buttons: [DesktopToolbarButton]
    var compact = false {
        didSet {
            guard compact != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    private var buttonWidth: CGFloat { compact ? 32 : 36 }
    private var buttonsWidth: CGFloat { buttonWidth * CGFloat(buttons.count) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: buttonsWidth + 8, height: compact ? 32 : 36)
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
            button.frame = NSRect(x: start + CGFloat(index) * buttonWidth, y: bounds.midY - 14,
                                  width: buttonWidth, height: 28)
        }
    }
}

private final class DesktopPaneToolbarButton: DesktopToolbarButton {
    enum Pane { case sidebar, sessions, inspector }

    private var updates: AnyCancellable?

    init(controller: DesktopWindowController, pane: Pane) {
        let workspace = controller.workspace
        let symbol: String
        let action: Selector
        switch pane {
        case .sidebar: (symbol, action) = ("sidebar.left", #selector(DesktopWindowController.toggleSidebarMode))
        case .sessions: (symbol, action) = ("rectangle.bottomthird.inset.filled", #selector(DesktopWindowController.toggleSessions))
        case .inspector: (symbol, action) = ("rectangle.rightthird.inset.filled", #selector(DesktopWindowController.toggleInspector))
        }
        super.init(symbol: symbol)
        setFrameSize(NSSize(width: 34, height: 32))
        target = controller
        self.action = action
        switch pane {
        case .sidebar: setAccessibilityIdentifier("desktopSidebar")
        case .sessions: setAccessibilityIdentifier("desktopSessionsToggle")
        case .inspector: setAccessibilityIdentifier("desktopInspectorToggle")
        }
        let update = { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            switch pane {
            case .sidebar:
                let compact = workspace.showingSidebar && workspace.sidebarMode == .icons
                let label = !workspace.showingSidebar ? studioText("显示侧边栏")
                    : compact ? studioText("展开侧边栏") : studioText("切换为纯图标侧边栏")
                present(label: label, selected: compact)
            case .sessions:
                let visible = workspace.sessionsVisible
                present(label: visible ? studioText("隐藏底部面板") : studioText("显示底部面板"), selected: visible)
            case .inspector:
                isEnabled = !workspace.compactResourceLayout || workspace.hasInspectorContent
                let visible = workspace.isInspectorVisible
                present(label: visible ? studioText("隐藏检查器") : studioText("显示检查器"), selected: visible)
            }
        }
        update()
        updates = workspace.objectWillChange.receive(on: DispatchQueue.main).sink { _ in update() }
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 32) }
}

private class DesktopToolbarButton: NSButton {
    private var selected = false
    private var hoverTracking: NSTrackingArea?
    private var hovering = false
    private(set) var menuOpen = false

    init(symbol: String) {
        super.init(frame: .zero)
        setButtonType(.momentaryPushIn)
        if let cell = cell as? NSButtonCell {
            cell.highlightsBy = []
            cell.showsStateBy = []
        }
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        image = desktopToolbarSymbol(symbol)
    }

    required init?(coder: NSCoder) { nil }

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
