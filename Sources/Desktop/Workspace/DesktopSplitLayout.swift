import AppKit
import Combine
import SwiftUI

@MainActor
final class DesktopSplitLayout {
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
    private let assistantHost: NSViewController
    private var contentEdges: [NSLayoutConstraint] = []
    private let workbenchEdge: NSLayoutConstraint
    private let quickEdge: NSLayoutConstraint
    private var dockWidth: CGFloat = 0
    private var resourceWidth: CGFloat { centerWidth - dockWidth }
    private let resourceHost: NSViewController
    private weak var workspace: DesktopWorkspace?
    private var widthUpdates: AnyCancellable?
    private var sidebarWidth: NSLayoutConstraint?
    private var sessionHeight: CGFloat = 285
    private var preferredInspectorWidths: [DesktopInspectorSplitView.WidthMode: CGFloat] = [:]
    private var centerWidth: CGFloat = 0

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, projects: ProjectWindows? = nil,
         openQuickCommands: @escaping () -> Void,
         openToolsSettings: @escaping (ConnectionFocus) -> Void, openAISettings: @escaping () -> Void, refreshResources: @escaping () -> Void) {
        self.workspace = workspace
        let sidebarHost = Self.host(DesktopResourceSidebar(workspace: workspace, workbench: workbench,
                                                          openQuickCommands: openQuickCommands).environment(\.projectWindows, projects))
        resourceHost = Self.host(DesktopWorkspaceView(workspace: workspace, workbench: workbench,
                                                       openToolsSettings: openToolsSettings)
            .environment(\.projectWindows, projects), protecting: workspace.dialogs.editorSession)
        let inspectorHost = Self.host(DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench))
        let consoleHost = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                       maintenance: workspace.maintenance))
        expandedSessions = Self.host(DesktopSessionPane(workspace: workspace, workbench: workbench,
                                                        maintenance: workspace.maintenance,
                                                        expandedPane: true))

        // Keep one SwiftUI tree across both AI presentations, including in-flight interactions.
        assistantHost = Self.host(DesktopAssistantSurface(workspace: workspace, workbench: workbench,
                                                           openSettings: openAISettings))
        if #available(macOS 27, *) {
            sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        } else {
            sidebar = Self.flushSidebar(host: sidebarHost)
        }
        sidebar.minimumThickness = DesktopResourceSidebar.width
        sidebar.maximumThickness = DesktopResourceSidebar.width
        sidebar.canCollapse = true
        sidebarWidth = sidebar.viewController.view.widthAnchor.constraint(equalToConstant: DesktopResourceSidebar.expandedWidth)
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
            let edge = view.trailingAnchor.constraint(equalTo: main.view.trailingAnchor)
            contentEdges.append(edge)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: main.view.leadingAnchor),
                edge,
                view.topAnchor.constraint(equalTo: main.view.topAnchor),
                view.bottomAnchor.constraint(equalTo: main.view.bottomAnchor),
            ])
        }
        main.addChild(assistantHost)
        let assistant = assistantHost.view
        assistant.translatesAutoresizingMaskIntoConstraints = false
        assistant.isHidden = true
        main.view.addSubview(assistant)
        workbenchEdge = assistant.leadingAnchor.constraint(equalTo: main.view.leadingAnchor)
        quickEdge = assistant.leadingAnchor.constraint(equalTo: rows.view.trailingAnchor)
        NSLayoutConstraint.activate([
            workbenchEdge,
            assistant.trailingAnchor.constraint(equalTo: main.view.trailingAnchor),
            assistant.topAnchor.constraint(equalTo: main.view.topAnchor),
            assistant.bottomAnchor.constraint(equalTo: main.view.bottomAnchor),
        ])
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
        updateSidebar(visible: workspace.panes.showingSidebar)
        let changed = updateAssistantLayout()
        if resourceWidth > 0 { updateCompactMode(resourceWidth) }
        updateInspector(restoreWidth: changed)
        let showConsole = !workspace.showingCommandHistory && workspace.panes.sessionsVisible
        let openingSessions = showConsole && console.isCollapsed
        let fullPane = showConsole && workspace.panes.sessionPaneExpanded
        if !showConsole && !console.isCollapsed {
            sessionHeight = console.viewController.view.frame.height
        }
        setHidden(fullPane || workspace.assistantCoversWorkspace, on: rows.view)
        setHidden(!fullPane || workspace.assistantCoversWorkspace, on: expandedSessions.view)
        guard !fullPane else { return }
        let split = rows.splitView
        let frame = split.window?.frame
        let resourcesMinimum = rows.splitViewItems[0].minimumThickness
        let fits = split.bounds.height >= resourcesMinimum + console.minimumThickness + split.dividerThickness
        set(console, collapsed: !showConsole)
        if openingSessions {
            split.layoutSubtreeIfNeeded()
            // AppKit can grow a short window by the last console height on expansion.
            if fits, let frame, let window = split.window, window.frame.height > frame.height {
                window.setFrame(frame, display: false)
                split.layoutSubtreeIfNeeded()
            }
            let available = split.bounds.height - split.dividerThickness
            if available >= resourcesMinimum + console.minimumThickness {
                let height = min(max(sessionHeight, console.minimumThickness), available - resourcesMinimum)
                split.setPosition(available - height, ofDividerAt: 0)
            }
        }
    }

    private func setHidden(_ hidden: Bool, on view: NSView) {
        guard hidden != view.isHidden else { return }
        if hidden, let focused = view.window?.firstResponder as? NSView, focused.isDescendant(of: view) {
            view.window?.makeFirstResponder(nil)
        }
        view.isHidden = hidden
    }

    @discardableResult
    private func updateAssistantLayout() -> Bool {
        guard let workspace else { return false }
        setHidden(!workspace.isAssistantVisible, on: assistantHost.view)
        let width = workspace.showsAssistantSidebar ? workspace.panes.assistantWidth(in: centerWidth) : 0
        guard dockWidth != width else { return false }
        dockWidth = width
        contentEdges.forEach { $0.constant = -width }
        let (active, inactive) = width > 0 ? (quickEdge, workbenchEdge) : (workbenchEdge, quickEdge)
        inactive.isActive = false
        active.isActive = true
        return true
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
            if workspace.panes.sidebarHasRoom != hasRoom {
                workspace.panes.sidebarHasRoom = hasRoom
                updateSidebar(visible: workspace.panes.showingSidebar)
                if workspace.panes.prefersSidebarLabels { return }
            }
        }
        guard forceLayout || width != centerWidth else { return }
        centerWidth = width
        workspace?.updateAssistantLayout(width: width)
        updateAssistantLayout()
        updateCompactMode(resourceWidth)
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
        if catalogCompact != workspace.panes.catalogInspectorCompactLayout {
            workspace.panes.catalogInspectorCompactLayout = catalogCompact
        }
        let compact = width < compactThreshold
        guard compact != workspace.panes.compactResourceLayout else { return }
        workspace.panes.compactInspectorOpen = compact && workspace.panes.showingInspector && workspace.hasInspectorContent
        workspace.panes.compactResourceLayout = compact
    }

    private func updateInspector(restoreWidth: Bool = false) {
        guard let workspace else { return }
        let isCatalog = workspace.isShowingCustomResources
        resourceSplit.suppressesCollapsedInspectorDivider = isCatalog
        let wasCollapsed = inspector.isCollapsed
        let available = resourceWidth - resourceSplit.dividerThickness
        guard workspace.isWorkspaceInspectorVisible, resourceWidth >= activeCompactThreshold else {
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

    // macOS 26 floats native sidebars. Use the sidebar material across the entire
    // plain split pane so it meets the window edges without an inset glass panel.
    private static func flushSidebar(host: NSViewController) -> NSSplitViewItem {
        let background = NSVisualEffectView()
        background.material = .sidebar
        let container = NSViewController()
        container.view = background
        container.addChild(host)
        host.view.frame = background.bounds
        host.view.autoresizingMask = [.width, .height]
        background.addSubview(host.view)

        let item = NSSplitViewItem(viewController: container)
        item.canCollapseFromWindowResize = true
        item.isSpringLoaded = true
        return item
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

private struct DesktopAssistantSurface: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var assistantResizeOrigin: CGFloat?

    var body: some View {
        if workspace.isAssistantVisible {
            DesktopAIAssistantPane(assistant: workspace.aiAssistant, workspace: workspace, workbench: workbench,
                                   openSettings: openSettings)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if workspace.showsAssistantSidebar {
                        GeometryReader { proxy in assistantDivider(width: proxy.size.width) }
                    }
                }
                #if DESKTOP_GUI_REGRESSION
                .background {
                    if workspace.showsAssistantSidebar { DesktopGUIRegression.probe(.pulseAssistant) }
                }
                #endif
        }
    }

    private func assistantDivider(width: CGFloat) -> some View {
        let resize: (CGFloat) -> Void = { next in
            workspace.panes.preferredAssistantWidth = min(max(420, next), 640)
        }
        return Rectangle().fill(WorkbenchPalette(scheme: scheme).border)
            .frame(width: 1).frame(width: 9, alignment: .leading).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    if assistantResizeOrigin == nil { assistantResizeOrigin = width }
                    resize((assistantResizeOrigin ?? width) - value.translation.width)
                }
                .onEnded { _ in assistantResizeOrigin = nil; workspace.panes.rememberAssistantWidth() })
            .onTapGesture(count: 2) {
                workspace.panes.preferredAssistantWidth = nil
                workspace.panes.rememberAssistantWidth()
            }
            .onDisappear { assistantResizeOrigin = nil }
            .accessibilityElement()
            .accessibilityLabel(studioText("调整助手宽度"))
            .accessibilityValue("\(Int(width)) pt")
            .accessibilityAdjustableAction { direction in
                resize(width + (direction == .increment ? 24 : -24))
                workspace.panes.rememberAssistantWidth()
            }
    }
}
