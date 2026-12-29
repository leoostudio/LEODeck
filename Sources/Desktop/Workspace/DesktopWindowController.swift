import AppKit
import Combine
import SwiftUI

private extension Publisher where Failure == Never {
    // @Published immediately supplies its current value on subscription.
    func changed() -> AnyPublisher<Void, Never> {
        dropFirst().map { _ in () }.eraseToAnyPublisher()
    }
}

private extension DesktopWorkspace {
    var scopeChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            $connection.changed(), $contextName.changed(), $namespace.changed(), $namespaceSource.changed(),
            $configuredNamespaces.changed(), $activeNamespaceGroup.changed(), $namespaceGrouping.changed(),
            $showingPulse.changed(), $showingCommandHistory.changed()
        ]).eraseToAnyPublisher()
    }
}

@MainActor
final class DesktopWindowController: NSWindowController, NSWindowDelegate {
    // Display only. Window ordering changes with focus, and identical contexts can be open twice.
    private static var nextLogWindowNumber = 1
    let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let didClose: (DesktopWindowController) -> Void
    private let openEnvironmentSettings: (DesktopContextKey?, StudioSettingsNavigation.GroupRoute?) -> Void
    private let openToolsSettings: (ConnectionFocus) -> Void
    private let openAWSSettings: (String) -> Void
    private let openAISettings: () -> Void
    private let openTerminalSettings: () -> Void
    private let workspaceContent = NSViewController()
    private var quickStartContent: NSViewController?
    private let projects: ProjectWindows?
    var isShowingQuickStart: Bool { quickStartContent != nil }
    private var sidebarAccessory: DesktopToolbarAccessory?
    private var paneAccessory: DesktopToolbarAccessory?
    private var finderButton: DesktopToolbarButton?
    private var finderOverlay: DesktopResourceFinderOverlay?
    private var finderQuery: DesktopResourceSearchHistory.Query?
    private weak var finderPreviousResponder: NSView?
    private var finderOpenedFromFilter = false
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
    private var lastGroupClick: (request: DesktopListRequest, owner: DesktopResourceReference)?
    private weak var hoveredGroup: DesktopGroupLogTarget.Marker?
    private var inspectorClick: Task<Void, Never>?

    init(workbench: WorkbenchModel, maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences,
         projects: ProjectWindows? = nil,
         showQuickStart: Bool = false,
         openQuickCommands: @escaping (DesktopWorkspace) -> Void,
         openToolsSettings: @escaping (ConnectionFocus) -> Void,
         openAISettings: @escaping () -> Void,
         openAWSSettings: @escaping (String) -> Void,
         openTerminalSettings: @escaping () -> Void,
         openEnvironmentSettings: @escaping (DesktopContextKey?, StudioSettingsNavigation.GroupRoute?) -> Void,
         didClose: @escaping (DesktopWindowController) -> Void) {
        self.workbench = workbench
        self.projects = projects
        self.didClose = didClose
        self.openEnvironmentSettings = openEnvironmentSettings
        self.openToolsSettings = openToolsSettings
        self.openAWSSettings = openAWSSettings
        self.openAISettings = openAISettings
        self.openTerminalSettings = openTerminalSettings
        let workspace = DesktopWorkspace(maintenance: maintenance, betaPreferences: betaPreferences, startsOnPulse: true,
                                         groupWindowNumber: Self.nextLogWindowNumber)
        Self.nextLogWindowNumber += 1
        self.workspace = workspace
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 820)
        let minimum = Self.minimumWindowSize(in: visibleFrame)
        let size = NSSize(width: max(minimum.width, min(1210, visibleFrame.width - 44)),
                          height: max(minimum.height, min(785, visibleFrame.height - 46)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        let paneVisible = workspace.aiAssistant.conversationVisible
        workspace.aiAssistant.conversationVisible = { [weak self] in
            guard let self, let window = self.window, window.isKeyWindow, window.attachedSheet == nil,
                  !self.isShowingQuickStart, self.finderOverlay == nil else { return false }
            return paneVisible?() == true
        }
        window.title = DeckBrand.name
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.minSize = minimum
        window.collectionBehavior.insert(.fullScreenPrimary)
        let layout = DesktopSplitLayout(workspace: workspace, workbench: workbench, projects: projects,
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
        layoutUpdates = Publishers.MergeMany([
            workspace.$panes.removeDuplicates().changed(),
            workspace.$betaFeatures.changed(),
            workspace.$connection.changed(),
            workspace.$batchMode.changed(),
            workspace.$batchArchiveVisible.changed(),
            workspace.$batchArchiveSelection.changed(),
            workspace.$kind.changed(),
            workspace.$showingPulse.changed(),
            workspace.$showingCommandHistory.changed(),
            workspace.$auxiliaryPage.changed(),
            workspace.$xrayRequest.changed(),
            workspace.$xraySelection.changed(),
            workspace.$rbacSubjectRequest.changed(),
            workspace.$foundInspection.changed(),
            workspace.$relationInspection.changed(),
            workspace.$catalogInspectorVisibilityOverride.removeDuplicates().changed()
        ])
        .prepend(())
        .receive(on: DispatchQueue.main)
        .sink { [weak layout] _ in layout?.updateVisibility() }
        titleUpdates = workspace.$contextName.combineLatest(workspace.$namespace, workspace.$connection, workspace.$activeNamespaceGroup)
            .sink { [weak self, weak window] context, namespace, connection, group in
                window?.title = Self.windowTitle(context, namespace, group)
                self?.finderButton?.isEnabled = connection != nil
                if let finder = self?.workspace.resourceFinder,
                   finder.connection != connection || finder.namespace != namespace {
                    self?.closeResourceFinder()
                }
            }
        window.delegate = self
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .mouseMoved, .mouseExited, .scrollWheel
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

    static func revealGroupLog(_ entry: DesktopGroupLogUsage.Entry) -> Bool {
        // A workbench number locates the candidate window. The workspace then checks
        // the live reservation and exact session before changing any visible state.
        guard let number = entry.windowNumber, NSApp.modalWindow == nil,
              let controller = NSApp.windows.lazy.compactMap({ $0.windowController as? DesktopWindowController })
                .first(where: { $0.workspace.groupWindowNumber == number }),
              let window = controller.window, window.attachedSheet == nil, !controller.isShowingQuickStart,
              controller.workspace.revealGroupLog(entry) else { return false }
        controller.closeResourceFinder()
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func showQuickStart() {
        guard let window, quickStartContent == nil else { return }
        let frame = window.frame
        closeResourceFinder()
        let host = NSHostingController(rootView: DesktopQuickStartView(
            workbench: workbench, workspace: workspace, openToolsSettings: openToolsSettings, openAWSSettings: openAWSSettings,
            openAISettings: openAISettings, openTerminalSettings: openTerminalSettings,
            openPods: { [weak self] in self?.openQuickStartPods(connection: $0, namespace: $1) ?? false },
            dismiss: { [weak self] in self?.dismissQuickStart() }
        ).environment(\.projectWindows, projects).studioLocalized())
        host.sizingOptions = []
        quickStartContent = host
        for index in window.titlebarAccessoryViewControllers.indices.reversed() {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        scopeControls = nil
        sidebarAccessory = nil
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
        markVisibleConversationRead()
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

    private static func windowTitle(_ context: String?, _ namespace: DesktopNamespace, _ group: DesktopNamespaceGroup?) -> String {
        guard let context else { return DeckBrand.name }
        let scope = group.map { $0.label(member: namespace.name) } ?? namespace.title
        return "\(context) / \(scope) · \(DeckBrand.name)"
    }

    func updateLocalizedLabels() {
        window?.title = Self.windowTitle(workspace.contextName, workspace.namespace, workspace.activeNamespaceGroup)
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
        for index in window.titlebarAccessoryViewControllers.indices.reversed() {
            let accessory = window.titlebarAccessoryViewControllers[index]
            if accessory === sidebarAccessory || accessory.view === scopeControls {
                window.removeTitlebarAccessoryViewController(at: index)
            }
        }
        let sidebar = DesktopToolbarAccessory(groups: [[DesktopPaneToolbarButton(controller: self, pane: .sidebar)]],
                                              edge: .left, spacing: Self.toolbarItemSpacing)
        sidebarAccessory = sidebar
        window.addTitlebarAccessoryViewController(sidebar)

        let scope = DesktopScopeControls(workspace: workspace, workbench: workbench, openEnvironmentSettings: openEnvironmentSettings)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .left
        accessory.view = scope
        scopeControls = scope
        window.addTitlebarAccessoryViewController(accessory)

        let search = DesktopToolbarButton(symbol: .system("magnifyingglass"))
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
        let panes = DesktopToolbarAccessory(groups: [
            lookupButtons, [DesktopPaneToolbarButton(controller: self, pane: .sessions)]
        ], edge: .right, spacing: Self.toolbarItemSpacing)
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
        let leading = windowButtonsEnd + (sidebarAccessory?.view.bounds.width ?? 0) + scopeMargin
        let trailing = window.frame.width - paneAccessory.view.bounds.width - scopeMargin
        scopeControls?.updateAvailableWidth(trailing - leading)
    }

    func windowDidMiniaturize(_ notification: Notification) { workspace.windowMinimized = true }

    func windowDidDeminiaturize(_ notification: Notification) {
        workspace.windowMinimized = false
        markVisibleConversationRead()
    }

    func windowDidBecomeKey(_ notification: Notification) { markVisibleConversationRead() }

    private func markVisibleConversationRead() {
        let assistant = workspace.aiAssistant
        guard assistant.current.unread, assistant.page == .conversation, assistant.current.reading == nil,
              assistant.conversationVisible?() == true else { return }
        assistant.current.unread = false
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
        StudioEditorSession.confirmDiscard(count: workspace.dialogs.editorSession.hasDraft ? 1 : 0, quitting: false)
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
        clearGroupHover()
        doubleShift.reset()
        lastResourceClick = nil
        lastGroupClick = nil
        inspectorClick?.cancel()
        closeResourceFinder()
    }

    private func handleInput(_ event: NSEvent) -> Bool {
        if event.type == .mouseMoved || event.type == .mouseExited || event.type == .scrollWheel {
            trackGroupHover(event)
            return false
        }
        guard !isShowingQuickStart, let window, window.isKeyWindow, event.window == nil || event.window === window,
              window.attachedSheet == nil else {
            doubleShift.reset()
            return false
        }

        if finderOverlay != nil {
            // AppKit's field editor can consume Escape before SwiftUI's exit command.
            // Let the input method finish composing and let Finder unwind its own subpanels.
            guard event.type == .keyDown, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                  (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                  let finder = workspace.resourceFinder else { return false }
            if !event.isARepeat { finder.escape.send() }
            return true
        }
        if event.modifierFlags.contains(.control), DesktopTerminalInteraction.takesControlKey(window.firstResponder) {
            doubleShift.reset()
            return false
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if handleResourceClick(event) {
                doubleShift.reset()
                return true
            }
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
        // Route the command to the key workbench even when an AppKit field
        // editor owns the responder chain. Custom search shortcuts take precedence.
        if event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "n",
           event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers) == [.command, .shift] {
            guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            if !event.isARepeat { workspace.presentResourceCreation(.blank) }
            return true
        }
        if event.type == .keyDown, workspace.isAssistantVisible, !event.isARepeat,
           (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
           !DesktopTerminalInteraction.takesControlKey(window.firstResponder) {
            let flags = event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers)
            let key = event.charactersIgnoringModifiers?.lowercased()
            let command: DesktopWorkspace.AssistantKey.Command?
            if flags.isEmpty && event.keyCode == 126 { command = .recall }
            else if flags.isEmpty && event.keyCode == 53 { command = .back }
            else if flags == .command && key == "k" { command = .search }
            else if flags == [.shift, .command] && key == "e" { command = .evidence }
            else if flags == [.shift, .command] && key == "f" { command = .focus }
            else { command = nil }
            if let command {
                if !flags.isEmpty, let shortcut = DesktopSearchShortcut.Key(event: event),
                   let menu = NSApp.mainMenu, shortcut.conflicts(with: menu) { return false }
                let request = DesktopWorkspace.AssistantKey(command)
                workspace.assistantKeys.send(request)
                if request.handled { return true }
            }
        }
        return event.type == .keyDown && !workspace.assistantCoversWorkspace && handleBatchKey(event)
    }

    private func clearGroupHover() {
        hoveredGroup?.shortcut.isHidden = true
        hoveredGroup = nil
    }

    private func trackGroupHover(_ event: NSEvent) {
        let point = event.locationInWindow
        // AppKit sends exits for individual tracking areas when rows relayout.
        // Only an exit from the content view ends hover without a new mouse move.
        if event.type == .mouseExited {
            guard let window, event.window === window, let content = window.contentView else { return }
            if !content.bounds.contains(content.convert(point, from: nil)) { clearGroupHover() }
            return
        }
        guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil,
              event.type != .scrollWheel, !isShowingQuickStart, finderOverlay == nil,
              !workspace.batchMode, workspace.usesPodList && workspace.groupPodsByWorkload || workspace.kind.hasReplicaWorkbench,
              workspace.hasResourceBrowser else { clearGroupHover(); return }
        // Avoid re-traversing the native row while moving from the label to its shortcut.
        if let hoveredGroup, hoveredGroup.window === window, !hoveredGroup.shortcut.isHidden,
           hoveredGroup.containsName(at: point) { return }
        clearGroupHover()
        guard event.type == .mouseMoved, let hit = layout?.resourceRow(at: point),
              let row = hit.table.rowView(atRow: hit.index, makeIfNecessary: false),
              let marker = DesktopGroupLogTarget.marker(in: row, at: point) else { return }
        hoveredGroup = marker
        marker.shortcut.isHidden = false
    }

    private func handleResourceClick(_ event: NSEvent) -> Bool {
        let previousClick = lastResourceClick
        let previousGroup = lastGroupClick
        lastResourceClick = nil
        lastGroupClick = nil
        inspectorClick?.cancel()
        guard event.type == .leftMouseDown, event.clickCount <= 2,
              event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers).isEmpty,
              workspace.hasResourceBrowser,
              !(workspace.panes.compactResourceLayout && workspace.isInspectorVisible),
              let request = workspace.request,
              let hit = layout?.resourceRow(at: event.locationInWindow) else { return false }
        if !workspace.batchMode, workspace.usesPodList || workspace.kind.hasReplicaWorkbench,
           let row = hit.table.rowView(atRow: hit.index, makeIfNecessary: false),
           let marker = DesktopGroupLogTarget.marker(in: row, at: event.locationInWindow),
           let owner = marker.target?.owner {
            // Consume only the name hit. Otherwise the first click would toggle the
            // group or replace a compact table with its inspector before click two.
            let opensLog = marker.hitsShortcut(at: event.locationInWindow)
                || (event.clickCount == 2 && previousGroup?.request == request && previousGroup?.owner == owner)
            lastGroupClick = (request, owner)
            inspectorClick = Task { @MainActor [weak self, weak marker, weak table = hit.table] in
                if !opensLog {
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                }
                guard !Task.isCancelled, let self, let marker, marker.window === window, !marker.isHiddenOrHasHiddenAncestor,
                      let target = marker.target, target.owner == owner, window?.isKeyWindow == true,
                      window?.attachedSheet == nil, workspace.request == request, workspace.hasResourceBrowser,
                      workspace.resourceFinder == nil, !workspace.batchMode else { return }
                if opensLog {
                    workspace.openGroupLog(owner)
                } else {
                    // A name click bypassed native table selection. Restore keyboard
                    // navigation on workload pages before presenting the inspector.
                    if workspace.kind.hasReplicaWorkbench, let table { window?.makeFirstResponder(table) }
                    target.singleClick()
                }
            }
            return true
        }
        let previousRow = previousClick?.request == request ? previousClick?.row : nil
        handleRowClick(event, hit: hit, request: request, previousRow: previousRow)
        return false
    }

    private func handleRowClick(_ event: NSEvent, hit: (index: Int, table: NSTableView), request: DesktopListRequest,
                                previousRow: DesktopResourceRow.ID?) {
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
              !(workspace.panes.compactResourceLayout && workspace.isInspectorVisible),
              workspace.resourceFinder == nil, workspace.hasResourceBrowser, !workspace.panes.sessionPaneExpanded,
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
        workspace.panes.showingSidebar.toggle()
    }

    @objc fileprivate func toggleSidebarLabels() {
        if !workspace.panes.showingSidebar {
            workspace.panes.showingSidebar = true
        } else if workspace.panes.sidebarHasRoom {
            workspace.panes.prefersSidebarLabels.toggle()
        }
    }

    @objc func toggleSessions() { workspace.toggleSessions() }

    // ⇧⌘A marks visible batch rows. Preserve any existing custom finder shortcut.
    static func assistantShortcut(for search: DesktopSearchShortcut) -> String {
        if case .key(let key) = search, key.character.lowercased() == "i",
           NSEvent.ModifierFlags(rawValue: key.modifierMask) == [.command, .shift] { return "J" }
        return "I"
    }

    @objc func toggleAssistant() {
        guard workspace.shows(.aiAssistant), !isShowingQuickStart, window?.attachedSheet == nil else { return }
        closeResourceFinder()
        if workspace.showsAIWorkbench { workspace.showQuickAssistant() }
        else if workspace.isAssistantVisible { workspace.hideAssistant() }
        else { workspace.openGlobalAI() }
    }

    @objc private func toggleResourceFinder() {
        if finderOverlay == nil { showResourceFinder() }
        else { closeResourceFinder() }
    }

    fileprivate var toolbarEnvironmentColor: DesktopScopeColor? { workspace.environmentColor(in: workbench) }
    fileprivate var assistantKey: String { Self.assistantShortcut(for: workbench.desktopSearchShortcut) }

    fileprivate var toolbarButtonChanges: some Publisher<Void, Never> {
        Publishers.MergeMany([
            workspace.scopeChanges, workspace.$panes.removeDuplicates().changed(),
            workspace.$betaFeatures.changed(), workbench.objectWillChange.eraseToAnyPublisher()
        ]).receive(on: DispatchQueue.main)
    }

    private func updateFinderButton(expanded: Bool) {
        guard let finderButton else { return }
        finderButton.present(label: studioText("查找资源"), selected: expanded, environmentColor: toolbarEnvironmentColor)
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
        }, close: { [weak self] openedResult in self?.closeResourceFinder(openedResult: openedResult) })
        let overlay = DesktopResourceFinderOverlay(content: finder.studioLocalized()) { [weak self] in
            self?.closeResourceFinder()
        }
        guard overlay.position(in: window, content: content) else { return }
        lastResourceClick = nil
        lastGroupClick = nil
        inspectorClick?.cancel()
        finderOpenedFromFilter = workspace.resourceSearchActive && window.firstResponder is NSTextView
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

    func closeResourceFinder(openedResult: Bool = false) {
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
            // In a compact layout the opened inspector replaces the list and its filter.
            if openedResult && workspace.panes.compactResourceLayout {
                window.makeFirstResponder(nil)
            } else if !openedResult && finderOpenedFromFilter && workspace.hasResourceBrowser && window.attachedSheet == nil {
                // SwiftUI may replace the field while Finder is open. Ask its current
                // owner for focus after removing the overlay and its shared field editor.
                workspace.findRequest += 1
            } else if previous?.window !== window || previous?.isHiddenOrHasHiddenAncestor != false ||
                !window.makeFirstResponder(previous) {
                window.makeFirstResponder(finderButton)
            }
        }
        finderPreviousResponder = nil
        finderOpenedFromFilter = false
        markVisibleConversationRead()
    }

    @objc func refreshResources() {
        if workspace.connection == nil { Task { await workbench.refresh() } }
        else { workspace.refresh() }
    }

    @objc func findInWorkspace() {
        closeResourceFinder()
        if workspace.assistantCoversWorkspace {
            workspace.assistantKeys.send(.init(.search))
            return
        }
        var view = window?.firstResponder as? NSView
        while workspace.isSessionContentVisible, let candidate = view {
            if candidate.identifier?.rawValue == "desktopLogConsole" {
                workspace.logFindRequest += 1
                return
            }
            view = candidate.superview
        }
        if workspace.isSessionContentVisible && workspace.sessionTab == .logs
            && (workspace.panes.sessionPaneExpanded || workspace.logSearchFocused) {
            workspace.logFindRequest += 1
        } else if workspace.isSessionContentVisible && workspace.sessionTab == .activity
            && (workspace.panes.sessionPaneExpanded || workspace.activitySearchFocused) {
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

// Draw inside the glass so the native material remains visible beneath the tint.
private final class DesktopScopeContent: NSView {
    var scopeColor: DesktopScopeColor? {
        didSet {
            if oldValue != scopeColor { needsDisplay = true }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let tint = scopeColor?.tint, bounds.width > 2, bounds.height > 2 else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = min(bounds.width, bounds.height) / 2
        let inner = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1)
        let border = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        border.append(inner)
        border.windingRule = .evenOdd
        tint.withAlphaComponent(dark ? 0.10 : 0.07).setFill()
        inner.fill()
        tint.withAlphaComponent(dark ? 0.28 : 0.24).setFill()
        border.fill()
    }
}

class DesktopScopeCapsule: NSView {
    private let glass = NSGlassEffectView()
    private let content = DesktopScopeContent()
    fileprivate let contextButton = DesktopScopeButton(defaultIcon: .server)
    fileprivate let namespaceButton = DesktopScopeButton(defaultIcon: .folder)
    fileprivate let returnToGroup = DesktopToolbarButton(symbol: .system("arrow.uturn.backward.circle"), pointSize: 15)
    private let separator = NSImageView()
    private var availableWidth: CGFloat = .greatestFiniteMagnitude
    private let capsuleHeight: CGFloat = 36
    private let capsulePadding: CGFloat = 3
    private let inset: CGFloat = 6
    private let separatorWidth: CGFloat = 16
    private let minimumButtonWidth: CGFloat = 88

    private var returnWidth: CGFloat { returnToGroup.isHidden ? 0 : 26 }
    private var horizontalInsets: CGFloat { 2 * inset + separatorWidth + returnWidth }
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
        returnToGroup.isHidden = true
        content.addSubview(returnToGroup)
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
        let leading = max(inset, (glass.bounds.width - contextWidth - separatorWidth - namespaceWidth - returnWidth) / 2)
        let y = glass.bounds.midY - 14
        contextButton.frame = NSRect(x: leading, y: y, width: contextWidth, height: 28)
        separator.frame = NSRect(x: contextButton.frame.maxX + (separatorWidth - 8) / 2,
                                 y: glass.bounds.midY - 7, width: 8, height: 14)
        namespaceButton.frame = NSRect(x: contextButton.frame.maxX + separatorWidth, y: y, width: namespaceWidth, height: 28)
        returnToGroup.frame = NSRect(x: namespaceButton.frame.maxX, y: y, width: returnWidth, height: 28)
        content.scopeColor = namespaceButton.symbolColor ?? contextButton.symbolColor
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

private extension DesktopNamespaceGroup {
    func label(member: String?) -> String {
        member.map { "\(name) › \($0)" } ?? title
    }
}

private final class DesktopScopeControls: DesktopScopeCapsule {
    private enum MenuAction {
        case context(KubernetesContext)
        case manageContext
        case refresh
        case temporaryNamespace
        case manageGroups
        case manageEnvironment
    }

    private let workspace: DesktopWorkspace
    private let workbench: WorkbenchModel
    private let openEnvironmentSettings: (DesktopContextKey?, StudioSettingsNavigation.GroupRoute?) -> Void
    private let scopeEditor = NSPopover()
    private let namespaceEditor = NSPopover()
    private let namespacePicker = NSPopover()
    private var pickerScope: DesktopContextKey?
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

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, openEnvironmentSettings: @escaping (DesktopContextKey?, StudioSettingsNavigation.GroupRoute?) -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.openEnvironmentSettings = openEnvironmentSettings
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("desktopScopeControls")
        configureMenuButton(contextButton, label: "Context", id: "desktopContext", action: #selector(showContexts))
        configureMenuButton(namespaceButton, label: "Namespace", id: "desktopNamespace", action: #selector(showNamespaces))
        returnToGroup.target = self
        returnToGroup.action = #selector(showWholeGroup)
        returnToGroup.setAccessibilityIdentifier("desktopNamespaceReturnToGroup")
        scopeEditor.behavior = .transient
        namespaceEditor.behavior = .transient
        namespacePicker.behavior = .transient
        namespacePicker.animates = false

        updatePresentation()
        setFrameSize(intrinsicContentSize)
        updates = Publishers.Merge(workspace.scopeChanges, workbench.objectWillChange)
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
        let namespaceAppearance = workspace.activeNamespaceGroup?.appearance ?? workspace.connection.map {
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
        if namespacePicker.isShown, !hasNamespaces || workspace.connection?.environmentScope != pickerScope {
            namespacePicker.performClose(nil)
        }
        namespaceButton.isEnabled = context != nil
        returnToGroup.isHidden = workspace.activeNamespaceGroup == nil || workspace.namespace.isAggregate
        returnToGroup.toolTip = studioText("返回全组")
        returnToGroup.setAccessibilityLabel(studioText("返回全组"))
        let current = currentNamespacePresentation
        let namespaceHelp: String
        let namespaceValue: String
        if context == nil {
            namespaceValue = studioText("命名空间")
            namespaceHelp = studioText("请先选择 Context")
        } else if let group = workspace.activeNamespaceGroup {
            namespaceValue = group.label(member: workspace.namespace.name == nil ? nil : current.title)
            namespaceHelp = namespaceValue + "\n" + group.members.sorted().joined(separator: " · ")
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

    @objc private func showWholeGroup() {
        workspace.synchronize(with: workbench)
        if let group = workspace.activeNamespaceGroup { workspace.selectNamespaceGroup(group.id) }
    }

    @objc private func showNamespaces() {
        guard let context = selectedContext else { return }
        workspace.synchronize(with: workbench)
        let scope = workbench.contextScope(for: context)
        if !workspace.configuredNamespaces.isEmpty, workspace.connection != nil {
            guard !namespacePicker.isShown else { namespacePicker.performClose(nil); return }
            pickerScope = scope
            let picker = DesktopNamespacePicker(workspace: workspace, workbench: workbench, scope: scope,
                context: context, close: { [weak self] in self?.namespacePicker.performClose(nil) },
                manage: { [weak self] create in
                    guard let self else { return }
                    self.namespacePicker.performClose(nil)
                    self.openEnvironmentSettings(scope, .init(workspace: self.workspace, create: create))
                })
            let host = NSHostingController(rootView: picker.studioLocalized())
            namespacePicker.contentViewController = host
            namespacePicker.show(relativeTo: namespaceButton.bounds, of: namespaceButton, preferredEdge: .minY)
            if NSApp.isActive, namespacePicker.isShown { host.view.window?.makeKey() }
            return
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addNamespaceHeader(currentNamespacePresentation, hasRealName: !workspace.namespace.isAggregate)
        if workspace.configuredNamespaces.isEmpty {
            let temporary = menuItem(studioText("切换临时命名空间…"), action: .temporaryNamespace)
            temporary.isEnabled = workspace.connection != nil
            temporary.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)
            menu.addItem(temporary)
        }
        menu.addItem(.separator())
        let manage = menuItem(studioText("在设置中管理命名空间…"), action: .manageEnvironment)
        manage.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(manage)
        let groups = menuItem(studioText("在设置中管理分组…"), action: .manageGroups)
        groups.image = NSImage(systemSymbolName: DesktopScopeIcon.folders.rawValue, accessibilityDescription: nil)
        menu.addItem(groups)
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
        case .temporaryNamespace:
            showNamespaceEditor()
        case .manageGroups:
            guard let context = selectedContext else { return }
            let scope = workbench.contextScope(for: context)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.openEnvironmentSettings(scope, .init(workspace: self.workspace, create: false))
            }
        case .manageEnvironment:
            let scope = selectedContext.map(workbench.contextScope(for:))
            DispatchQueue.main.async { [weak self] in self?.openEnvironmentSettings(scope, nil) }
        }
    }
}

private struct DesktopNamespacePicker: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let scope: DesktopContextKey
    let context: KubernetesContext
    let close: () -> Void
    let manage: (Bool) -> Void
    @State private var query = ""
    @State private var expanded: UUID?
    @State private var showSingles = false
    @FocusState private var searching: Bool

    private var grouping: DesktopNamespaceGrouping { workspace.namespaceGrouping }
    private var filter: String { query.trimmed }
    private var preferred: String {
        workbench.preferences.workspaceNamespace(for: context, scope: scope,
            configuredNamespaces: workspace.configuredNamespaces).name
    }
    private var defaultTitle: String {
        switch grouping.defaultScope {
        case .group(let id): grouping.group(id)?.title ?? preferred
        case .configured: DesktopNamespace.configured(workspace.configuredNamespaces).title
        case nil: preferred
        }
    }
    private func matches(_ name: String) -> Bool {
        filter.isEmpty || name.localizedStandardContains(filter)
            || workbench.preferences.namespaceAlias(for: name, in: scope)?.localizedStandardContains(filter) == true
    }
    @Environment(\.colorScheme) private var scheme
    @State private var highlighted: Choice?
    private enum Choice: Hashable {
        case group(UUID), namespace(String, UUID?), all, singles
    }

    private var atDefault: Bool {
        switch grouping.defaultScope {
        case .group(let id): workspace.activeNamespaceGroup?.id == id && workspace.namespace.isAggregate
        case .configured: workspace.activeNamespaceGroup == nil && workspace.namespace.isAggregate
        case nil: workspace.activeNamespaceGroup == nil && workspace.namespace.name == preferred
        }
    }

    private var choices: [Choice] {
        let names = workspace.configuredNamespaces
        var rows: [Choice] = []
        func appendGroup(_ group: DesktopNamespaceGroup) {
            rows.append(.group(group.id))
            if expanded == group.id {
                rows += group.members.sorted().map { .namespace($0, group.id) }
            }
        }
        if filter.isEmpty {
            grouping.groups.forEach(appendGroup)
            rows.append(.all)
            if !grouping.groups.isEmpty { rows.append(.singles) }
            if showSingles || grouping.groups.isEmpty { rows += names.map { .namespace($0, nil) } }
        } else {
            let found = names.filter(matches)
            let matchingNames = Set(found)
            let active = workspace.activeNamespaceGroup
            let exact = grouping.groups.first { $0.name.caseInsensitiveCompare(filter) == .orderedSame }
            if let exact { appendGroup(exact) }
            let exactName = found.first { $0.caseInsensitiveCompare(filter) == .orderedSame }
            for name in [exactName].compactMap({ $0 }) + found.filter({ $0 != exactName }) {
                if let active, active.id == expanded && active.members.contains(name) { continue }
                rows.append(.namespace(name, active?.members.contains(name) == true ? active?.id : nil))
            }
            for group in grouping.groups where group.id != exact?.id {
                if group.name.localizedStandardContains(filter) || !group.members.isDisjoint(with: matchingNames) {
                    appendGroup(group)
                }
            }
        }
        return rows
    }

    private func activate(_ choice: Choice) {
        switch choice {
        case .all: choose { workspace.setNamespace(.all) }
        case .group(let id): choose { workspace.selectNamespaceGroup(id) }
        case .namespace(let name, let id):
            choose {
                if let id { workspace.selectNamespaceGroup(id, member: name) }
                else { workspace.setNamespace(.named(name)) }
            }
        case .singles:
            showSingles.toggle()
            if showSingles { expanded = nil }
        }
    }

    private func move(_ offset: Int, rows: [Choice]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let index = highlighted.flatMap { rows.firstIndex(of: $0) } ?? (offset > 0 ? -1 : rows.count)
        highlighted = rows[min(max(index + offset, 0), rows.count - 1)]
        return .handled
    }

    #if DESKTOP_GUI_REGRESSION
    private var highlightedTitle: String? {
        switch highlighted {
        case .group(let id): grouping.group(id)?.name
        case .namespace(let name, _): name
        default: nil
        }
    }
    #endif

    private func searchField(_ rows: [Choice]) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        return HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(studioText("搜索分组、Namespace 或别名"), text: $query)
                .textFieldStyle(.plain).focused($searching)
                .accessibilityIdentifier("desktopNamespaceSearch")
                .onSubmit {
                    if let highlighted, rows.contains(highlighted) { activate(highlighted) }
                }
                .onKeyPress(.downArrow) { move(1, rows: rows) }
                .onKeyPress(.upArrow) { move(-1, rows: rows) }
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.namespaceQuery, message: highlightedTitle) }
                #endif
            if !query.isEmpty {
                Button { query = ""; searching = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel(studioText("清除搜索"))
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? palette.reference : palette.border) }
    }

    var body: some View {
        let rows = choices
        VStack(alignment: .leading, spacing: 7) {
            searchField(rows)
            HStack {
                Text(filter.isEmpty ? studioText("Namespace 分组") : studioText("搜索结果"))
                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { manage(true) } label: { Label(studioText("新建分组"), systemImage: "plus") }
                    .buttonStyle(.borderless).controlSize(.small)
                    .accessibilityIdentifier("desktopNamespaceNewGroup")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.namespaceNew, action: { manage(true) }) }
                    #endif
            }.padding(.horizontal, 5)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if rows.isEmpty {
                            Text(studioText("没有匹配的分组或命名空间")).foregroundStyle(.secondary).padding(8)
                        } else if filter.isEmpty && grouping.groups.isEmpty {
                            Text(studioText("还没有 Namespace 分组")).foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(rows, id: \.self) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                if row == .all { Divider().padding(.vertical, 3) }
                                choiceRow(row)
                                    .overlay {
                                        if highlighted == row {
                                            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 1.5)
                                                .allowsHitTesting(false)
                                        }
                                    }
                            }
                        }
                    }.buttonStyle(PanelPressStyle()).padding(.trailing, 3)
                }
                .onChange(of: highlighted) { _, row in
                    if let row { scroll.scrollTo(row) }
                }
                .onChange(of: filter) { _, term in
                    expanded = term.isEmpty ? workspace.activeNamespaceGroup?.id : nil
                    highlighted = term.isEmpty ? nil : choices.first
                    if let first = choices.first { scroll.scrollTo(first, anchor: .top) }
                }
            }
            .frame(height: min(335, CGFloat(max(3, workspace.configuredNamespaces.count)) * 32
                + CGFloat(grouping.groups.count) * 49 + 48))
            Divider()
            if let group = workspace.activeNamespaceGroup, workspace.namespace.name != nil {
                Button { choose { workspace.selectNamespaceGroup(group.id) } } label: {
                    Label(studioText("返回全组") + " · " + group.name, systemImage: "arrow.uturn.backward")
                }
            } else if !atDefault {
                Button { choose { workspace.useEnvironmentDefaultNamespace(workbench: workbench) } } label: {
                    Label(NamespacePresentation.resetTitle(target: defaultTitle), systemImage: "arrow.counterclockwise")
                }
            }
            Button { manage(false) } label: {
                Label(studioText("在设置中管理分组…"), systemImage: "gearshape")
            }.accessibilityIdentifier("desktopNamespaceManageGroups")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.namespaceManage, action: { manage(false) }) }
            #endif
        }
        .font(.callout).lineLimit(1).buttonStyle(.borderless).padding(12).frame(width: 352)
        .background(WorkbenchPalette(scheme: scheme).surface)
        .defaultFocus($searching, true)
        .onAppear {
            expanded = workspace.activeNamespaceGroup?.id
            showSingles = expanded == nil && workspace.namespace.name != nil
        }
        .onExitCommand(perform: close)
    }

    private var check: some View { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }

    @ViewBuilder private func choiceRow(_ choice: Choice) -> some View {
        switch choice {
        case .all:
            Button { activate(choice) } label: {
                HStack {
                    Label(DesktopNamespace.configured(workspace.configuredNamespaces).title, systemImage: "square.grid.2x2")
                    Spacer()
                    if grouping.defaultScope == .configured { Text(studioText("默认")).font(.caption) }
                    if workspace.namespace.isAggregate && workspace.activeNamespaceGroup == nil { check }
                }.padding(7).contentShape(Rectangle())
            }.accessibilityIdentifier("desktopNamespaceAll")
        case .singles:
            Button { activate(choice) } label: {
                HStack {
                    Label(studioText("单个 Namespace"), systemImage: "folder")
                    Spacer()
                    Image(systemName: showSingles ? "chevron.down" : "chevron.right").font(.caption)
                }.padding(7).contentShape(Rectangle())
            }
        case .group(let id):
            if let group = grouping.group(id) { groupRow(group) }
        case .namespace(let name, let id):
            namespaceRow(name, group: id.flatMap(grouping.group))
                .padding(.leading, id != nil && id == expanded ? 28 : 0)
        }
    }

    private func namespaceRow(_ name: String, group: DesktopNamespaceGroup?) -> some View {
        let appearance = workbench.preferences.namespaceAppearance(for: name, in: scope)
        let selected = workspace.namespace.name == name && group?.id == workspace.activeNamespaceGroup?.id
        return Button { activate(.namespace(name, group?.id)) } label: {
            HStack(spacing: 7) {
                DesktopScopeLabel(title: name, appearance: appearance, defaultIcon: .folder)
                if let alias = workbench.preferences.namespaceAlias(for: name, in: scope), alias != name {
                    Text(verbatim: alias).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if let group, !filter.isEmpty && expanded != group.id {
                    Text(verbatim: group.name).font(.caption).foregroundStyle(group.color.foreground)
                }
                if grouping.defaultScope == nil && name == preferred { Text(studioText("默认")).font(.caption) }
                if selected { check }
            }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        }
        .background(Color.accentColor.opacity(selected ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(name).accessibilityIdentifier("desktopNamespaceMember." + name)
    }

    @ViewBuilder private func groupRow(_ group: DesktopNamespaceGroup) -> some View {
        let selected = workspace.activeNamespaceGroup?.id == group.id && workspace.namespace.isAggregate
        let open = expanded == group.id
        let members = group.members.sorted()
        HStack(spacing: 3) {
            Button { choose { workspace.selectNamespaceGroup(group.id) } } label: {
                HStack(spacing: 8) {
                    Image(systemName: DesktopScopeIcon.folders.rawValue).foregroundStyle(group.color.foreground)
                        .frame(width: 28, height: 28)
                        .background(group.color.foreground.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: group.name).fontWeight(.medium)
                            Text(members.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if grouping.defaultScope == .group(group.id) {
                                Text(studioText("默认")).font(.caption).foregroundStyle(Color.accentColor)
                            }
                        }
                        if !open {
                            Text(verbatim: members.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if selected { check }
                }.padding(6).contentShape(Rectangle())
            }.accessibilityAddTraits(selected ? .isSelected : [])
            .help(group.title).accessibilityIdentifier("desktopNamespaceGroup." + group.id.uuidString)
            Button {
                expanded = open ? nil : group.id
                if !open { showSingles = false }
                highlighted = nil
            } label: {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }.accessibilityLabel(studioText("组内成员") + " · " + group.name)
        }.background(Color.accentColor.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 8))
    }

    private func choose(_ action: () -> Void) {
        workspace.synchronize(with: workbench)
        if workspace.connection?.environmentScope == scope { action() }
        close()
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
        super.init(symbol: .system(defaultIcon.rawValue), pointSize: 13)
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
        // Keep hover local without introducing a second environment color.
        NSColor.labelColor.withAlphaComponent(active ? 0.11 : 0.06).setFill()
        capsule(in: highlightBounds).fill()
    }

    func present(value: String, help: String, appearance: DesktopScopeAppearance, placeholder: Bool = false) {
        valueView.textColor = !isEnabled ? .tertiaryLabelColor : placeholder ? .secondaryLabelColor : .labelColor
        if valueView.stringValue != value { valueView.stringValue = value }
        setSymbol(.system((appearance.icon ?? defaultIcon).rawValue), color: appearance.color)
        contentTintColor = appearance.color?.tint ?? .secondaryLabelColor
        let detail = appearance.color.map { help + "\n" + studioText("环境颜色：\($0.title)") } ?? help
        toolTip = detail
        setAccessibilityHelp(detail)
        setAccessibilityValue(isEnabled ? value : nil)
    }
}

final class DesktopToolbarAccessory: NSTitlebarAccessoryViewController {
    init(groups: [[DesktopToolbarButton]], edge: NSLayoutConstraint.Attribute, spacing: CGFloat) {
        let groups = groups.map { DesktopToolbarGroup(buttons: $0) }
        let width = groups.reduce(CGFloat.zero) { $0 + $1.intrinsicContentSize.width + spacing }
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = edge
        view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 36))
        var x: CGFloat = 0
        for group in groups {
            let size = group.intrinsicContentSize
            let glass = NSGlassEffectView(frame: NSRect(x: x, y: 0, width: size.width, height: size.height))
            glass.cornerRadius = size.height / 2
            glass.contentView = group
            glass.autoresizingMask = [.minYMargin, .maxYMargin]
            view.addSubview(glass)
            x += size.width + spacing
        }
    }

    required init?(coder: NSCoder) { nil }
}

private final class DesktopToolbarGroup: NSView {
    private let buttons: [DesktopToolbarButton]
    private var buttonsWidth: CGFloat { buttons.reduce(0) { $0 + $1.toolbarWidth } }

    override var intrinsicContentSize: NSSize {
        NSSize(width: buttonsWidth + 8, height: 36)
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
        var x = bounds.midX - buttonsWidth / 2
        for button in buttons {
            button.frame = NSRect(x: x, y: bounds.midY - 16, width: button.toolbarWidth, height: 32)
            x += button.toolbarWidth
        }
    }
}

final class DesktopAIActivityBadge: NSView {
    struct Status: Equatable {
        let running: Int
        let unread: Int

        @MainActor init(_ assistant: DesktopAIAssistant) {
            let visible = assistant.sessions.filter { !$0.archived && !$0.expired }
            running = visible.count { $0.phase != .idle }
            unread = visible.count { $0.unread }
        }

        var details: [String] {
            var labels = [String]()
            if running > 0 { labels.append(studioText("分析中 \(running)")) }
            if unread > 0 { labels.append(studioText("未读会话 \(unread)")) }
            return labels
        }
    }

    private let count = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        count.setAccessibilityElement(false)
        count.alignment = .center
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        count.textColor = .white
        count.wantsLayer = true
        count.layer?.cornerRadius = 7
        count.layer?.backgroundColor = NSColor.systemBlue.cgColor
        progress.setAccessibilityElement(false)
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        addSubview(count)
        addSubview(progress)
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ status: Status) {
        count.stringValue = String(status.unread)
        count.isHidden = status.unread == 0
        if status.running > 0 { progress.startAnimation(nil) }
        else { progress.stopAnimation(nil) }
    }

    override func layout() {
        super.layout()
        count.frame = NSRect(x: bounds.maxX - 14, y: bounds.maxY - 14, width: 14, height: 14)
        progress.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
    }
}

private final class DesktopPaneToolbarButton: DesktopToolbarButton {
    enum Pane { case sidebar, sessions, assistant }

    private var updates: AnyCancellable?
    private var activityUpdates: AnyCancellable?
    private var activity: DesktopAIActivityBadge?

    init(controller: DesktopWindowController, pane: Pane) {
        let symbol: Symbol
        let action: Selector
        switch pane {
        case .sidebar: (symbol, action) = (.asset(.toolbarSidebar), #selector(DesktopWindowController.toggleSidebarLabels))
        case .sessions: (symbol, action) = (.asset(.toolbarConsole), #selector(DesktopWindowController.toggleSessions))
        case .assistant: (symbol, action) = (.system("sparkles"), #selector(DesktopWindowController.toggleAssistant))
        }
        super.init(symbol: symbol)
        target = controller
        self.action = action
        switch pane {
        case .sidebar: setAccessibilityIdentifier("desktopToggleSidebarLabels")
        case .sessions: setAccessibilityIdentifier("desktopSessionsToggle")
        case .assistant:
            setAccessibilityIdentifier("desktopAssistantToggle")
            let badge = DesktopAIActivityBadge(frame: bounds)
            badge.autoresizingMask = [.width, .height]
            addSubview(badge)
            activity = badge
        }
        let update = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let workspace = controller.workspace
            let tint = controller.toolbarEnvironmentColor
            switch pane {
            case .sidebar:
                let visible = workspace.panes.showingSidebar
                let expanded = visible && workspace.showsSidebarLabels
                let label = visible ? studioText(expanded ? "收起侧栏文字" : "显示侧栏文字") : studioText("显示侧栏")
                isEnabled = !visible || workspace.panes.sidebarHasRoom
                present(label: label, selected: expanded, environmentColor: tint)
                if !isEnabled { toolTip = studioText("加宽窗口以显示侧栏文字") }
                setAccessibilityHelp(toolTip)
                setAccessibilityExpanded(expanded)
            case .sessions:
                let visible = workspace.isConsoleVisible
                present(label: visible ? studioText("隐藏控制台") : studioText("显示控制台"),
                        selected: visible, environmentColor: tint)
                setAccessibilityExpanded(visible)
            case .assistant:
                let visible = workspace.isAssistantVisible && !workspace.showsAIWorkbench
                present(label: studioText("AI 助手"), selected: visible, environmentColor: tint)
                let status = DesktopAIActivityBadge.Status(workspace.aiAssistant)
                activity?.apply(status)
                symbolView.isHidden = status.running > 0
                toolTip = ([studioText("切换 AI 助手") + " ⇧⌘" + controller.assistantKey] + status.details).joined(separator: " · ")
                setAccessibilityHelp(toolTip)
                setAccessibilityExpanded(visible)
            }
        }
        update()
        updates = controller.toolbarButtonChanges.sink { _ in update() }
        if pane == .assistant {
            let assistant = controller.workspace.aiAssistant
            activityUpdates = assistant.objectWillChange
                .receive(on: DispatchQueue.main)
                .compactMap { [weak assistant] _ in assistant.map { DesktopAIActivityBadge.Status($0) } }
                .removeDuplicates()
                .sink { _ in update() }
        }
    }

    required init?(coder: NSCoder) { nil }
}

class DesktopToolbarButton: NSButton {
    enum Symbol: Equatable {
        case system(String)
        case asset(ImageResource)

        @MainActor func image(pointSize: CGFloat, tint: NSColor?) -> NSImage? {
            switch self {
            case .system(let name): desktopToolbarSymbol(name, pointSize: pointSize, tint: tint)
            case .asset(let resource): NSImage(resource: resource)
            }
        }
    }

    fileprivate let symbolView = NSImageView()
    var toolbarWidth: CGFloat { 36 }
    private var symbol: Symbol
    private(set) var symbolColor: DesktopScopeColor?
    private let pointSize: CGFloat
    private(set) var selected = false
    private var hoverTracking: NSTrackingArea?
    private var hovering = false
    private(set) var menuOpen = false

    init(symbol: Symbol, pointSize: CGFloat = 16) {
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
        symbolView.image = symbol.image(pointSize: pointSize, tint: nil)
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.setAccessibilityElement(false)
        addSubview(symbolView)
        updateSymbolTint()
    }

    required init?(coder: NSCoder) { nil }

    func setSymbol(_ name: Symbol, color: DesktopScopeColor?) {
        guard symbol != name || symbolColor != color else { return }
        symbol = name
        symbolColor = color
        updateSymbolImage()
        needsDisplay = true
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
            symbolView.image = symbol.image(pointSize: pointSize, tint: isEnabled ? symbolColor?.tint : nil)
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
        guard isEnabled, !selected, hovering || menuOpen || isHighlighted else { return }
        let highlightBounds = bounds.insetBy(dx: 2, dy: 2)
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.20 : 0.13).setFill()
        capsule(in: highlightBounds).fill()
    }

    func capsule(in rect: NSRect) -> NSBezierPath {
        let radius = min(rect.width, rect.height) / 2
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    private static let selectionColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(WorkbenchPalette(scheme: dark ? .dark : .light).reference)
    }

    func present(label: String, selected: Bool, environmentColor: DesktopScopeColor?) {
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? 1 : 0)
        state = .off
        self.selected = selected
        let tint = selected ? environmentColor : nil
        setSymbol(symbol, color: tint)
        contentTintColor = selected ? tint?.tint ?? Self.selectionColor : .secondaryLabelColor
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
