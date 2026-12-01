import AppKit
import Combine
import SwiftUI

@MainActor
final class DesktopWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let didClose: (DesktopWindowController) -> Void
    private let navigationAccessory = NSTitlebarAccessoryViewController()
    private var layout: DesktopSplitLayout?
    private var layoutUpdates: AnyCancellable?
    private var titleUpdates: AnyCancellable?
    private var inputMonitor: Any?
    private var doubleShift = DesktopDoubleShift()
    private var lastResourceClick: DesktopResourceRow.ID?
    private var inspectorClick: Task<Void, Never>?

    init(workbench: WorkbenchModel, maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences,
         openQuickCommands: @escaping (DesktopWorkspace) -> Void,
         openSettings: @escaping () -> Void, configureKubectl: @escaping () -> Void,
         didClose: @escaping (DesktopWindowController) -> Void) {
        self.workbench = workbench
        self.didClose = didClose
        let workspace = DesktopWorkspace(maintenance: maintenance, betaPreferences: betaPreferences)
        self.workspace = workspace
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 820)
        let size = NSSize(width: min(1210, visibleFrame.width - 44), height: min(785, visibleFrame.height - 46))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = DeckBrand.name
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 820, height: 500)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.toolbarStyle = .unified
        let layout = DesktopSplitLayout(workspace: workspace, workbench: workbench,
                                        openQuickCommands: { [weak workspace] in
                                            if let workspace { openQuickCommands(workspace) }
                                        }, openSettings: openSettings,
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
        window.setContentSize(size)
        window.center()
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

        let search = DesktopToolbarButton(symbol: "magnifyingglass")
        search.target = self
        search.action = #selector(showCommands)
        search.present(label: studioText("搜索"), selected: false)
        search.toolTip = studioText("搜索（⌘K）")
        search.setAccessibilityIdentifier("desktopSearch")
        let navigation = DesktopToolbarGroup(leading: DesktopPaneToolbarButton(controller: self, pane: .sidebar),
                                             trailing: search, separated: false)
        let height: CGFloat = 36
        let container = NSView(frame: NSRect(x: 0, y: 0, width: navigation.intrinsicContentSize.width, height: height))
        let glass = NSGlassEffectView(frame: container.bounds)
        glass.cornerRadius = height / 2
        glass.contentView = navigation
        glass.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            glass.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            glass.heightAnchor.constraint(equalToConstant: height),
        ])
        // An accessory stays next to the window buttons as the split view divider moves.
        if let index = window.titlebarAccessoryViewControllers.firstIndex(of: navigationAccessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        navigationAccessory.layoutAttribute = .left
        navigationAccessory.view = container
        window.addTitlebarAccessoryViewController(navigationAccessory)
    }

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

        if !workspace.showingCommands {
            switch workbench.desktopSearchShortcut {
            case .doubleShift:
                if doubleShift.handle(event) { showCommands() }
            case .key(let key):
                doubleShift.reset()
                if key.matches(event) {
                    if !event.isARepeat { showCommands() }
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
        let row = rows[index]
        lastResourceClick = row.id

        let openLog = event.clickCount == 2 && previousRow == row.id && row.pod != nil
        guard openLog || (workspace.automaticallyOpensInspector && !workspace.compactResourceLayout && !workspace.showingInspector) else { return }
        // Let the table select the row and give a second click time to arrive before resizing it.
        let delay = !openLog && row.pod != nil ? NSEvent.doubleClickInterval : 0
        inspectorClick = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, window?.isKeyWindow == true, window?.attachedSheet == nil,
                  workspace.request == request, let selected = workspace.selectedRow, selected.id == row.id else { return }
            if openLog { workspace.openLog(selected) }
            else if workspace.automaticallyOpensInspector && !workspace.compactResourceLayout { workspace.inspectSelection() }
        }
    }

    private func handleBatchKey(_ event: NSEvent) -> Bool {
        guard let window, NSApp.keyWindow === window,
              event.window == nil || event.window === window,
              window.attachedSheet == nil, !event.isARepeat,
              workspace.batchMode, !workspace.readOnly, !workspace.resourceSearchActive,
              !workspace.showingCommands, !workspace.showingPulse, !workspace.sessionPaneExpanded,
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

    @objc func toggleInspector() {
        if workspace.isInspectorVisible { workspace.hideInspector(); return }
        guard !workspace.compactResourceLayout || workspace.hasInspectorContent else { return }
        workspace.sessionPaneExpanded = false
        workspace.inspectSelection()
    }

    @objc func toggleSessions() { workspace.toggleSessions() }

    @objc func showCommands() {
        doubleShift.reset()
        workspace.showingCommands = true
    }

    @objc func refreshResources() {
        if workspace.connection == nil { Task { await workbench.refresh() } }
        else { workspace.refresh() }
    }

    @objc func findInWorkspace() {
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
    private static let panelsTool = NSToolbarItem.Identifier("workspacePanels")

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.scopeTool, .flexibleSpace, Self.panelsTool]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case Self.scopeTool:
            guard let layout else { return nil }
            item.label = studioText("Kubernetes 环境")
            item.view = DesktopScopeControls(workspace: workspace, workbench: workbench, contentWidths: layout.$centerWidth)
            item.visibilityPriority = .user
        case Self.panelsTool:
            item.label = studioText("工作区面板")
            item.paletteLabel = item.label
            item.view = DesktopToolbarGroup(leading: DesktopPaneToolbarButton(controller: self, pane: .sessions),
                                            trailing: DesktopPaneToolbarButton(controller: self, pane: .inspector))
            let menuItem = NSMenuItem(title: item.label, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: item.label)
            menu.addItem(toolbarMenuItem(studioText("日志与会话"), action: #selector(toggleSessions)))
            menu.addItem(toolbarMenuItem(studioText("切换检查器"), action: #selector(toggleInspector)))
            menuItem.submenu = menu
            item.menuFormRepresentation = menuItem
            item.visibilityPriority = .high
        default: return nil
        }
        return item
    }

    private func toolbarMenuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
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
    private var preferredInspectorWidth: CGFloat = 340
    @Published private(set) var centerWidth: CGFloat = 0

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel,
         openQuickCommands: @escaping () -> Void, openSettings: @escaping () -> Void,
         configureKubectl: @escaping () -> Void, refreshResources: @escaping () -> Void) {
        self.workspace = workspace
        let sidebarHost = Self.host(DesktopResourceSidebar(workspace: workspace, workbench: workbench,
                                                           openQuickCommands: openQuickCommands, openSettings: openSettings,
                                                           refreshResources: refreshResources))
        resourceHost = Self.host(DesktopWorkspaceView(workspace: workspace, workbench: workbench,
                                                       openQuickCommands: openQuickCommands, openSettings: openSettings,
                                                       configureKubectl: configureKubectl))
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
        for child in [rows, expandedSessions] {
            center.addChild(child)
            let view = child.view
            view.translatesAutoresizingMaskIntoConstraints = false
            center.view.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: center.view.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: center.view.trailingAnchor),
                view.topAnchor.constraint(equalTo: center.view.topAnchor),
                view.bottomAnchor.constraint(equalTo: center.view.bottomAnchor),
            ])
        }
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

    private func updateSidebar(visible: Bool, mode: DesktopSidebarMode) {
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
        case namespaceEntry
    }

    private let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let contextButton = DesktopScopeButton(symbol: "server.rack")
    private let manageContextButton = DesktopToolbarButton(symbol: "gearshape")
    private let namespaceButton = DesktopScopeButton(symbol: "folder")
    private let separator = NSImageView()
    private let contextEditor = NSPopover()
    private var editingContext: KubernetesContext?
    private var updates: AnyCancellable?
    private var widthUpdates: AnyCancellable?
    private var contentWidth: CGFloat = 0
    private let inset: CGFloat = 6
    private let separatorWidth: CGFloat = 16
    private let manageContextWidth: CGFloat = 28
    private let surroundingToolbarWidth: CGFloat = 224

    private var preferredContextWidth: CGFloat { min(contextButton.preferredWidth, 194) }
    private var preferredNamespaceWidth: CGFloat { min(namespaceButton.preferredWidth, 178) }
    private var selectedContext: KubernetesContext? {
        workbench.contexts.first { $0.name == workspace.contextName }
    }

    override var intrinsicContentSize: NSSize {
        let preferredWidth = preferredContextWidth + manageContextWidth + separatorWidth + preferredNamespaceWidth + 2 * inset
        // Leave room for the sidebar toggle, Search, and the panel group when the sidebar is wide.
        let available = contentWidth > surroundingToolbarWidth ? contentWidth - surroundingToolbarWidth : preferredWidth
        return NSSize(width: min(preferredWidth, available), height: 32)
    }

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, contentWidths: Published<CGFloat>.Publisher) {
        self.workspace = workspace
        self.workbench = workbench
        super.init(frame: .zero)
        separator.image = desktopToolbarSymbol("chevron.forward", pointSize: 9)
        separator.contentTintColor = .tertiaryLabelColor
        separator.setAccessibilityElement(false)
        addSubview(contextButton)
        addSubview(manageContextButton)
        addSubview(separator)
        addSubview(namespaceButton)
        configureMenuButton(contextButton, label: "Context", id: "desktopContext", action: #selector(showContexts))
        configureMenuButton(namespaceButton, label: "Namespace", id: "desktopNamespace", action: #selector(showNamespaces))
        manageContextButton.target = self
        manageContextButton.action = #selector(showContextEditor)
        let manageTitle = studioText("管理 Context…")
        manageContextButton.toolTip = manageTitle
        manageContextButton.setAccessibilityLabel(manageTitle)
        manageContextButton.setAccessibilityIdentifier("desktopManageContext")
        contextEditor.behavior = .transient

        updatePresentation()
        setFrameSize(intrinsicContentSize)
        updates = Publishers.Merge(workspace.objectWillChange, workbench.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updatePresentation() }
        widthUpdates = contentWidths.sink { [weak self] width in
            guard let self else { return }
            let previousSize = intrinsicContentSize
            contentWidth = width
            if intrinsicContentSize != previousSize { invalidateIntrinsicContentSize() }
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let controlWidth = max(0, bounds.width - 2 * inset - separatorWidth)
        let manageWidth = min(manageContextWidth, controlWidth)
        let available = controlWidth - manageWidth
        let namespaceWidth = min(preferredNamespaceWidth, max(0, available - min(48, preferredContextWidth)))
        let contextWidth = min(preferredContextWidth, available - namespaceWidth)
        let leading = max(inset, (bounds.width - contextWidth - manageWidth - separatorWidth - namespaceWidth) / 2)
        let y = bounds.midY - 14
        contextButton.frame = NSRect(x: leading, y: y, width: contextWidth, height: 28)
        manageContextButton.frame = NSRect(x: contextButton.frame.maxX, y: y, width: manageWidth, height: 28)
        separator.frame = NSRect(x: manageContextButton.frame.maxX + (separatorWidth - 8) / 2,
                                 y: bounds.midY - 7, width: 8, height: 14)
        namespaceButton.frame = NSRect(x: manageContextButton.frame.maxX + separatorWidth, y: y, width: namespaceWidth, height: 28)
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
        let contextLabel = contextName.map { workbench.menuBarSettings.environmentNames[$0] ?? context?.label ?? $0 }
        let contextPrompt = studioText("选择 Context")
        let contextHelp = contextName.map { "\(contextPrompt)\n\($0)" } ?? contextPrompt
        contextButton.present(value: contextLabel ?? studioText("选择 Context…"), help: contextHelp, placeholder: contextLabel == nil)
        manageContextButton.isEnabled = context != nil
        manageContextButton.contentTintColor = context == nil ? .tertiaryLabelColor : .secondaryLabelColor
        if contextEditor.isShown && editingContext != context { contextEditor.performClose(nil) }

        namespaceButton.isEnabled = workspace.connection != nil
        let namespace = workspace.namespace.title
        let namespaceHelp: String
        if namespaceButton.isEnabled {
            let prompt = "\(studioText("选择命名空间"))\n\(namespace)"
            namespaceHelp = workspace.namespaceError.map { "\(prompt)\n\($0)" } ?? prompt
        } else if context != nil && workbench.tools.kubectl == nil {
            namespaceHelp = studioText("未找到 kubectl")
        } else {
            namespaceHelp = studioText("请先选择 Context")
        }
        namespaceButton.present(value: namespaceButton.isEnabled ? namespace : "—", help: namespaceHelp)
        if intrinsicContentSize != previousSize { invalidateIntrinsicContentSize() }
        needsLayout = true
    }

    @objc private func showContexts() {
        let menu = NSMenu()
        for context in workbench.contexts {
            menu.addItem(menuItem(context.name, action: .context(context),
                                  checked: workspace.contextName == context.name))
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        if selectedContext != nil {
            menu.addItem(menuItem(studioText("管理 Context…"), action: .manageContext))
        }
        menu.addItem(menuItem(studioText("重新检测 kubeconfig"), action: .refresh))
        contextButton.show(menu)
    }

    @objc private func showContextEditor() {
        guard let context = selectedContext, manageContextButton.window != nil else { return }
        if contextEditor.isShown {
            contextEditor.performClose(nil)
            return
        }
        editingContext = context
        let editor = DesktopContextEditor(workbench: workbench, context: context) { [weak self] in
            self?.contextEditor.performClose(nil)
        }
        contextEditor.contentViewController = NSHostingController(rootView: editor.studioLocalized())
        contextEditor.show(relativeTo: manageContextButton.bounds, of: manageContextButton, preferredEdge: .minY)
    }

    @objc private func showNamespaces() {
        guard workspace.connection != nil else { return }
        let menu = NSMenu()
        let choices = [DesktopNamespace.all] + workspace.namespaceChoices.map(DesktopNamespace.named)
        for choice in choices {
            menu.addItem(menuItem(choice.title, action: .namespace(choice), checked: workspace.namespace == choice))
        }
        menu.addItem(.separator())
        menu.addItem(menuItem(studioText("输入命名空间…"), action: .namespaceEntry))
        namespaceButton.show(menu)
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
            contextEditor.performClose(nil)
            workspace.setContext(context, workbench: workbench)
        case .manageContext:
            DispatchQueue.main.async { [weak self] in self?.showContextEditor() }
        case .refresh:
            Task { await workbench.refresh() }
        case .namespace(let namespace):
            workspace.setNamespace(namespace)
        case .namespaceEntry:
            workspace.showingNamespaceEntry = true
        }
    }
}

private struct DesktopContextEditor: View {
    @ObservedObject var workbench: WorkbenchModel
    let context: KubernetesContext
    let close: () -> Void
    private let savedDisplayName: String
    private let savedReadOnly: Bool
    @State private var displayName: String
    @State private var readOnly: Bool

    init(workbench: WorkbenchModel, context: KubernetesContext, close: @escaping () -> Void) {
        self.workbench = workbench
        self.context = context
        self.close = close
        savedDisplayName = workbench.menuBarSettings.environmentNames[context.name] ?? ""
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
                    if workbench.saveContextSettings(displayName: nameChange, readOnly: readOnlyChange, for: context) { close() }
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

private final class DesktopToolbarGroup: NSView {
    private let leading: DesktopToolbarButton
    private let trailing: DesktopToolbarButton
    private let separator: NSBox?
    private let segmentWidth: CGFloat = 36
    private var gap: CGFloat { separator == nil ? 2 : 5 }

    override var intrinsicContentSize: NSSize { NSSize(width: 2 * segmentWidth + gap + 8, height: 32) }

    init(leading: DesktopToolbarButton, trailing: DesktopToolbarButton, separated: Bool = true) {
        self.leading = leading
        self.trailing = trailing
        separator = separated ? NSBox() : nil
        super.init(frame: .zero)
        addSubview(leading)
        if let separator {
            separator.boxType = .separator
            separator.setAccessibilityElement(false)
            addSubview(separator)
        }
        addSubview(trailing)
        setFrameSize(intrinsicContentSize)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let y = bounds.midY - 14
        leading.frame = NSRect(x: bounds.midX - segmentWidth - gap / 2, y: y, width: segmentWidth, height: 28)
        separator?.frame = NSRect(x: bounds.midX - 0.5, y: bounds.midY - 7, width: 1, height: 14)
        trailing.frame = NSRect(x: bounds.midX + gap / 2, y: y, width: segmentWidth, height: 28)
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
        case .inspector: (symbol, action) = ("rectangle.rightthird.inset.filled", #selector(DesktopWindowController.toggleInspector))
        case .sessions: (symbol, action) = ("rectangle.bottomthird.inset.filled", #selector(DesktopWindowController.toggleSessions))
        }
        super.init(symbol: symbol)
        setFrameSize(NSSize(width: 34, height: 32))
        target = controller
        self.action = action
        switch pane {
        case .sidebar: setAccessibilityIdentifier("desktopSidebar")
        case .inspector: setAccessibilityIdentifier("desktopInspectorToggle")
        case .sessions: setAccessibilityIdentifier("desktopSessionsToggle")
        }
        let update = { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            switch pane {
            case .sidebar:
                let compact = workspace.showingSidebar && workspace.sidebarMode == .icons
                let label = !workspace.showingSidebar ? studioText("显示侧边栏")
                    : compact ? studioText("展开侧边栏") : studioText("切换为纯图标侧边栏")
                present(label: label, selected: compact)
            case .inspector:
                isEnabled = !workspace.compactResourceLayout || workspace.hasInspectorContent
                let visible = workspace.isInspectorVisible
                present(label: visible ? studioText("隐藏检查器") : studioText("显示检查器"), selected: visible)
            case .sessions:
                let visible = workspace.sessionsVisible
                present(label: visible ? studioText("收起会话区") : studioText("显示底部会话区"), selected: visible)
            }
        }
        update()
        updates = workspace.objectWillChange.receive(on: DispatchQueue.main).sink { _ in update() }
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 32) }
}

struct DesktopSidebarRefreshButton: NSViewRepresentable {
    let status: String
    let help: String
    let busy: Bool
    let refresh: () -> Void

    func makeNSView(context: Context) -> NSButton {
        let button = DesktopRefreshToolbarButton(symbol: "arrow.clockwise")
        button.image = nil
        button.target = button
        button.action = #selector(DesktopRefreshToolbarButton.performRefresh)
        button.setAccessibilityIdentifier("desktopSidebarRefresh")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        (button as? DesktopRefreshToolbarButton)?.refresh = refresh
        button.isEnabled = !busy
        button.toolTip = help
        button.setAccessibilityLabel(studioText("刷新资源"))
        button.setAccessibilityValue(status)
        button.setAccessibilityHelp(help)
    }
}

private final class DesktopRefreshToolbarButton: DesktopToolbarButton {
    var refresh: (() -> Void)?

    override func drawHighlight(hovering: Bool) {
        guard isEnabled && (hovering || isHighlighted) else { return }
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.13 : 0.07).setFill()
        capsule(in: bounds.insetBy(dx: 1, dy: 1)).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 2, dy: 2) }

    override func drawFocusRingMask() {
        NSColor.black.setFill()
        capsule(in: focusRingMaskBounds).fill()
    }

    @objc func performRefresh() { refresh?() }
}

private class DesktopToolbarButton: NSButton {
    private var hoverTracking: NSTrackingArea?
    private var hovering = false
    private(set) var menuOpen = false

    init(symbol: String) {
        super.init(frame: .zero)
        setButtonType(.momentaryPushIn)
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
        if isEnabled && (hovering || menuOpen || isHighlighted || state == .on) {
            let color: NSColor = state == .on ? .controlAccentColor : .labelColor
            color.withAlphaComponent(isHighlighted ? 0.20 : 0.13).setFill()
            let radius = min(8, bounds.height / 2)
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
    }

    func capsule(in rect: NSRect) -> NSBezierPath {
        let radius = min(rect.width, rect.height) / 2
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    func present(label: String, selected: Bool) {
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? 1 : 0)
        state = selected ? .on : .off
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

struct DesktopCommandPalette: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openQuickCommands: () -> Void
    let openSettings: () -> Void
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var selected: String?

    private struct Entry: Identifiable {
        let id: String
        let title: String
        let category: String
        let symbol: String
        let searchTerms: [String]
        let action: () -> Void

        init(_ id: String, _ title: String, _ category: String, _ symbol: String,
             _ searchTerms: [String], action: @escaping () -> Void) {
            self.id = id
            self.title = title
            self.category = category
            self.symbol = symbol
            self.searchTerms = searchTerms
            self.action = action
        }
    }

    private var commands: [Entry] {
        var entries: [Entry] = []
        if !workspace.showingPulse, workspace.xrayRequest == nil, workspace.rbacSubjectRequest == nil, workspace.auxiliaryPage == nil,
           let row = workspace.selectedRow {
            for action in MaintenanceAction.allCases where !workspace.readOnly && action.supports(row.reference.kind) && row.reference.uid != nil {
                entries.append(Entry("maintenance-" + action.preset.rawValue, action.title, studioText("资源操作"), action.preset.icon,
                                     [action.preset.rawValue]) { workspace.presentMaintenance(action, for: row) })
            }
            for action in ResourceMutation.allCases where !workspace.readOnly && action.applies(to: row) && row.reference.uid != nil {
                entries.append(Entry("resource-" + action.rawValue, action.title, studioText("资源操作"), action.icon,
                                     [action.rawValue]) { workspace.presentResourceMutation(action, for: row) })
            }
            if row.reference.kind == .nodes, !workspace.readOnly, row.reference.uid != nil {
                for action in NodeMaintenanceAction.allCases {
                    entries.append(Entry("node-" + action.rawValue, action.title, studioText("资源操作"), action.icon,
                                         [action.rawValue]) { workspace.presentNodeMaintenance(action, for: row) })
                }
            }
            entries.append(Entry("inspect", studioText("检查选中资源"), studioText("操作"), "sidebar.right", ["describe", "inspect"]) {
                workspace.inspectSelection()
                workspace.inspectorTab = .overview
            })
            entries.append(Entry("relations", studioText("关联资源"), studioText("操作"), "link", ["relations"]) {
                workspace.inspectSelection()
                workspace.inspectorTab = .relations
            })
            entries.append(Entry("xray", studioText("展开依赖树"), studioText("操作"), "point.3.connected.trianglepath.dotted", ["xray", "usedby"]) {
                workspace.openXRay(row)
            })
            if workspace.shows(.tools), row.reference.uid != nil {
                entries.append(Entry("capture-snapshot", studioText("保存资源快照…"), studioText("操作"), "archivebox",
                                     ["save snapshot", "dump"]) { workspace.presentSnapshot(row) })
            }
            entries.append(Entry("events", studioText("查看相关事件"), studioText("操作"), "clock.arrow.circlepath", ["related events"]) {
                workspace.inspectSelection()
                workspace.inspectorTab = .events
            })
            if row.pod != nil {
                if !workspace.readOnly && row.reference.uid != nil {
                    for action in DesktopContainerOperation.allCases {
                        entries.append(Entry("container-" + action.rawValue, action.title, studioText("会话"), "terminal",
                                             [action.rawValue, action.subresource]) { workspace.presentContainer(action, for: row) })
                    }
                }
                entries.append(Entry("logs", studioText("查看当前日志"), studioText("操作"), "text.alignleft", ["log", "logs"]) {
                    workspace.openLog(row)
                })
                entries.append(Entry("previous", studioText("查看上次日志"), studioText("操作"), "clock.arrow.circlepath", ["previous", "logs"]) {
                    workspace.openLog(row, previous: true)
                })
            }
        }
        if workspace.shows(.tools) {
            entries.append(Entry("pulse", studioText("Pulse 集群概览"), studioText("工具"), "waveform.path.ecg",
                                 ["pulse", "health"], action: workspace.openPulse))
            entries.append(Entry("snapshots", studioText("资源快照"), studioText("工具"), "archivebox", ["snapshots", "screendump", "sd"]) {
                workspace.openAuxiliary(.snapshots)
            })
            entries.append(Entry("helm", "Helm", studioText("工具"), "shippingbox", ["helm", "releases"]) {
                workspace.openAuxiliary(.helm)
            })
            entries.append(Entry("quick", studioText("打开快操作"), studioText("工具"), "bolt.circle", ["tools", "commands"], action: openQuickCommands))
        }
        if workspace.shows(.rbac), workspace.connection != nil {
            entries.append(Entry("rbac-subjects", studioText("RBAC 主体"), "RBAC", "person.2", ["subjects", "can-i"]) {
                workspace.openRBACSubjects()
            })
        }
        entries.append(Entry("refresh", studioText("刷新当前视图"), studioText("操作"), "arrow.clockwise", ["refresh"], action: refresh))
        for tab in DesktopSessionTab.allCases {
            let aliases: [String]
            switch tab {
            case .logs: aliases = ["logs", "sessions"]
            case .forwards: aliases = ["pf", "port-forward"]
            case .activity: aliases = ["activity"]
            case .terminal: aliases = ["terminal", "shell sessions"]
            }
            entries.append(Entry("session-" + tab.rawValue, StudioTranslations.lookup(tab.rawValue), studioText("会话"), "rectangle.bottomthird.inset.filled",
                                 aliases) { workspace.showSessions(tab) })
        }
        entries.append(Entry("settings", studioText("打开设置"), studioText("设置"), "gearshape", ["settings"], action: openSettings))
        entries += DesktopResourceKind.allCases.filter { workspace.showsResource($0) }.map { kind in
            Entry("kind-" + kind.rawValue, kind.title, StudioTranslations.lookup(kind.group.rawValue), kind.symbol,
                  [kind.rawValue] + kind.aliases) { workspace.setKind(kind) }
        }
        if workspace.shows(.moreResources) {
            entries += workspace.discovered.map { api in
                let kind = DesktopResourceKind.discovered(api)
                return Entry("api-" + api.argument, api.kind, api.groupVersion, kind.symbol,
                             [api.name, api.singularName, api.argument, api.group] + api.shortNames) { workspace.setKind(kind) }
            }
        }
        entries += workbench.contexts.map { context in
            Entry("ctx-" + context.name, context.name, "Context", "server.rack",
                  [context.label, "ctx " + context.name]) { workspace.setContext(context, workbench: workbench) }
        }
        if workspace.connection != nil {
            entries.append(Entry("ns-all", DesktopNamespace.all.title, "Namespace", "folder", ["all", "ns all"]) {
                workspace.setNamespace(.all)
            })
            entries += workspace.namespaceChoices.map { name in
                Entry("ns-" + name, name, "Namespace", "folder", ["ns " + name]) { workspace.setNamespace(.named(name)) }
            }
        }
        let filter = query.trimmed.lowercased()
        guard !filter.isEmpty else { return entries }
        return entries.filter { entry in
            ([entry.title, entry.category] + entry.searchTerms).contains { $0.localizedStandardContains(filter) }
        }.sorted { first, second in
            let left = first.searchTerms.contains(where: { $0.lowercased() == filter })
            let right = second.searchTerms.contains(where: { $0.lowercased() == filter })
            if left != right { return left }
            return first.title.localizedStandardCompare(second.title) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(studioText("搜索资源、Context、Namespace 或操作"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { activateSelection() }
                    .onKeyPress(.downArrow) { move(by: 1); return .handled }
                    .onKeyPress(.upArrow) { move(by: -1); return .handled }
                    .accessibilityIdentifier("desktopCommandSearch")
            }
            .padding(14)
            Divider()
            if commands.isEmpty {
                ContentUnavailableView(studioText("没有匹配的命令"), systemImage: "magnifyingglass")
            } else {
                ScrollViewReader { scroll in
                    List(selection: $selected) {
                        ForEach(commands) { entry in
                            HStack {
                                Label(entry.title, systemImage: entry.symbol).lineLimit(1)
                                Spacer()
                                Text(entry.category).foregroundStyle(.secondary).font(.caption)
                            }
                            .tag(entry.id)
                            .id(entry.id)
                            .accessibilityAction { activate(entry) }
                        }
                    }
                    .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                        if let entry = commands.first(where: { ids.contains($0.id) }) { activate(entry) }
                    }
                    .onChange(of: selected) {
                        if let selected { scroll.scrollTo(selected) }
                    }
                }
            }
            Divider()
            HStack {
                Text(studioText("↑↓ 选择 · Return 执行")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(width: 510, height: 390)
        .onAppear { selected = commands.first?.id; searching = true }
        .onChange(of: query) { selected = commands.first?.id }
    }

    private func move(by offset: Int) {
        let entries = commands
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == selected } ?? 0
        selected = entries[max(0, min(current + offset, entries.count - 1))].id
    }

    private func activateSelection() {
        if let entry = commands.first(where: { $0.id == selected }) ?? commands.first { activate(entry) }
    }

    private func activate(_ entry: Entry) {
        dismiss()
        entry.action()
    }
}
