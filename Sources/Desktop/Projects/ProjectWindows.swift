import AppKit
import Combine
import SwiftUI

@MainActor
final class ProjectWindows: ObservableObject {
    let model: WorkbenchModel
    let beta: DesktopBetaPreferences
    let preferences: ProjectPreferences
    let toolSettings: () -> Void
    let betaSettings: () -> Void
    @Published private(set) var windows: [ProjectWindowController] = []
    @Published private(set) var recent: [URL]
    private var shortcuts: Any?

    init(model: WorkbenchModel, beta: DesktopBetaPreferences, preferences: ProjectPreferences = .init(),
         betaSettings: @escaping () -> Void = {}, toolSettings: @escaping () -> Void) {
        self.model = model
        self.beta = beta
        self.preferences = preferences
        self.recent = preferences.recent
        self.toolSettings = toolSettings
        self.betaSettings = betaSettings
    }

    var hasHistory: Bool { !windows.isEmpty || !recent.isEmpty }
    var unopened: [URL] {
        let open = Set(windows.map { $0.workspace.root.path })
        return recent.filter { !open.contains($0.path) }
    }

    var showOpenShortcut: Bool {
        if case .key(let key) = model.desktopSearchShortcut,
           key.code == 31 && key.modifierMask == NSEvent.ModifierFlags.command.rawValue { return false }
        return true
    }

    // Local only, so the existing menu bar and its command routing stay intact.
    func installShortcuts() {
        shortcuts = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, beta.enabled.contains(.projects), NSApp.modalWindow == nil,
                  let window = NSApp.keyWindow, window.attachedSheet == nil, window.sheetParent == nil,
                  !(window is NSPanel) else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == .command, event.keyCode == 31 {
                if window.windowController is DesktopWindowController,
                   case .key(let shortcut) = model.desktopSearchShortcut, shortcut.matches(event) {
                    return event
                }
                if !event.isARepeat { choose() }
                return nil
            }
            guard let project = window.windowController as? ProjectWindowController else { return event }
            let workspace = project.workspace
            let files = project.workspace.files
            if (window.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
            if flags == [.command, .shift], event.keyCode == 3 {
                workspace.navigate(to: .search)
                return nil
            }
            if flags == .command, event.keyCode == 3, !workspace.showForm, let tab = files.active {
                // In compact preview the source TextKit view is currently unmounted.
                let needsEditor = workspace.usesCompactTree && workspace.compactPreview
                workspace.showEditor()
                if needsEditor { tab.session.pendingProjectFind = true }
                else { tab.session.projectFind() }
                return nil
            }
            if project.workspace.showForm, flags.contains(.command), [1, 11, 13, 35].contains(event.keyCode) {
                guard window.makeFirstResponder(nil) else { return nil }
            }
            if flags == [.command, .option], event.keyCode == 1 {
                _ = files.saveAll()
                return nil
            }
            if flags.isEmpty, event.keyCode == 53 {
                // Let an active field handle Escape before dismissing an underlying panel.
                if (window.firstResponder as? NSTextView)?.isFieldEditor == true { return event }
                if !workspace.showForm, files.active?.session.projectCancel() == true { return nil }
                if workspace.compactPreview || workspace.compactTree { workspace.showEditor(); return nil }
                guard workspace.panel != nil else { return event }
                workspace.panel = nil
                return nil
            }
            guard flags == .command else { return event }
            switch event.keyCode {
            case 1: if let path = files.selected { _ = files.save(path) }
            case 13:
                guard let path = files.selected else { return event }
                files.close(path)
            case 35: files.search()
            case 11: project.workspace.requestRender()
            default: return event
            }
            return nil
        }
    }

    func choose() { choose(replacing: nil) }

    func choose(replacing missing: URL?) {
        guard beta.enabled.contains(.projects) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = studioText("打开项目目录")
        if panel.runModal() == .OK, let url = panel.url {
            open(url)
            if let missing, missing.path != ProjectPreferences.canonical(url).path,
               windows.contains(where: { $0.workspace.root == ProjectPreferences.canonical(url) }) {
                forget(missing)
            }
        }
    }

    func open(_ url: URL) {
        guard beta.enabled.contains(.projects) else { return }
        let root = ProjectPreferences.canonical(url)
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              FileManager.default.isReadableFile(atPath: root.path) else {
            let alert = NSAlert()
            alert.messageText = studioText("无法读取项目目录，请检查路径和访问权限。")
            alert.informativeText = root.path
            alert.runModal()
            return
        }
        preferences.remember(root)
        recent = preferences.recent
        if let current = windows.first(where: { $0.workspace.root.path == root.path }) {
            current.activate()
            return
        }
        let previous = windows.last?.window?.frame
        let controller = ProjectWindowController(root: root, projects: self)
        windows.append(controller)
        if let previous {
            controller.window?.cascadeTopLeft(from: NSPoint(x: previous.minX, y: previous.maxY))
        }
        controller.activate()
    }

    func clearRecent() { preferences.clearRecent(); recent = [] }
    func openParent(_ plan: ProjectRootSuggestion) -> ProjectWindowController? {
        windows.first { $0.workspace.root.path == plan.proposed.path }
    }

    func expandRoot(_ plan: ProjectRootSuggestion, in workspace: ProjectWorkspace) async throws {
        guard let controller = windows.first(where: { $0.workspace === workspace }) else { throw CancellationError() }
        try await workspace.expandRoot(plan) {
            self.beta.enabled.contains(.projects) && self.openParent(plan) == nil &&
            self.windows.contains(where: { $0 === controller })
        }
        controller.window?.title = workspace.root.lastPathComponent + " — " + DeckBrand.name
        recent = preferences.recent
    }

    func forget(_ root: URL) { preferences.forget(root); recent = preferences.recent }
    func remove(_ closed: ProjectWindowController) { windows.removeAll { $0 === closed } }
    func confirmClose() -> Bool {
        for controller in windows where !controller.mayClose() { return false }
        return true
    }

    func closeAll() -> Bool {
        guard confirmClose() else { return false }
        for controller in windows { controller.close() }
        return true
    }

    func shutdown() {
        if let shortcuts { NSEvent.removeMonitor(shortcuts) }
        shortcuts = nil
        windows.forEach { $0.workspace.stop() }
    }
}

@MainActor
final class ProjectWindowController: NSWindowController, NSWindowDelegate, Identifiable {
    let workspace: ProjectWorkspace
    private weak var projects: ProjectWindows?
    private var modified: AnyCancellable?
    private var titleUpdates: AnyCancellable?
    private var controls: ProjectTitlebar?

    init(root: URL, projects: ProjectWindows) {
        self.projects = projects
        workspace = ProjectWorkspace(root: root, model: projects.model, preferences: projects.preferences)
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1320, height: 840)
        let size = NSSize(width: min(1320, screen.width - 40), height: min(840, screen.height - 40))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.title = root.lastPathComponent + " — " + DeckBrand.name
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.tabbingMode = .disallowed
        let host = NSHostingController(rootView: ProjectWorkspaceView(workspace: workspace, files: workspace.files,
                                                                     projects: projects, model: projects.model)
            .studioLocalized())
        host.sizingOptions = []
        window.contentViewController = host
        window.minSize = NSSize(width: min(660, size.width), height: min(525, size.height))
        installToolbar(window, projects: projects)
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.center()
        modified = workspace.files.$tabs.map { $0.contains(where: \.dirty) }.removeDuplicates()
            .sink { [weak window] in window?.isDocumentEdited = $0 }
    }

    private func installToolbar(_ window: NSWindow, projects: ProjectWindows) {
        let toolbar = NSToolbar(identifier: "LEOStudioProjects")
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        func configure(_ button: DesktopToolbarButton, _ label: String, _ id: String, _ action: Selector) {
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(id)
            button.present(label: label, selected: false, environmentColor: nil)
        }
        let left = DesktopToolbarButton(symbol: .asset(.toolbarSidebar))
        let right = DesktopToolbarButton(symbol: .system("sidebar.right"))
        let save = DesktopToolbarButton(symbol: .system("square.and.arrow.down"))
        configure(left, studioText("切换侧栏"), "project.sidebar", #selector(toggleSidebar))
        configure(right, studioText("切换渲染结果面板"), "project.inspectorToggle", #selector(toggleInspector))
        configure(save, studioText("保存") + " ⌘S", "project.save", #selector(saveFile))
        let actions = DesktopToolbarAccessory(groups: [[right]], edge: .right, spacing: 8)
        let controls = ProjectTitlebar(workspace: workspace, projects: projects, sidebar: left,
                                       save: save, actionsWidth: actions.view.frame.width)
        self.controls = controls
        controls.resize(for: window.frame.width)
        let middle = NSTitlebarAccessoryViewController()
        middle.layoutAttribute = .left
        middle.view = controls
        window.addTitlebarAccessoryViewController(middle)
        window.addTitlebarAccessoryViewController(actions)
        titleUpdates = workspace.objectWillChange.merge(with: workspace.files.objectWillChange,
                                                        projects.model.$tools.map { _ in () })
            .receive(on: RunLoop.main).sink { [weak controls] in controls?.refresh() }
    }

    func windowDidResize(_ notification: Notification) {
        if let window { controls?.resize(for: window.frame.width) }
    }

    @objc private func toggleSidebar() {
        if workspace.usesCompactTree { workspace.compactPreview = false; workspace.compactTree.toggle() }
        else { workspace.showSidebar.toggle() }
    }

    @objc private func toggleInspector() {
        if workspace.usesDrawer { workspace.compactTree = false; workspace.compactPreview.toggle() }
        else { workspace.showPreview.toggle() }
    }

    @objc private func saveFile() {
        guard !workspace.showForm || window?.makeFirstResponder(nil) != false else { return }
        if let path = workspace.files.selected { workspace.files.save(path) }
    }

    required init?(coder: NSCoder) { nil }

    func activate() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func mayClose() -> Bool {
        let files = workspace.files
        if workspace.showForm, window?.makeFirstResponder(nil) == false { return false }
        guard !files.dirtyPaths.isEmpty else { return true }
        activate()
        let prompt = NSAlert()
        prompt.messageText = studioText("保存项目的未完成修改？")
        prompt.informativeText = ([workspace.root.path] + files.dirtyPaths).joined(separator: "\n")
        prompt.addButton(withTitle: studioText("全部保存"))
        prompt.addButton(withTitle: studioText("取消")).keyEquivalent = "\u{1b}"
        prompt.addButton(withTitle: studioText("不保存")).hasDestructiveAction = true
        switch prompt.runModal() {
        case .alertFirstButtonReturn: return files.saveAll() && files.dirtyPaths.isEmpty
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { mayClose() }
    func windowWillClose(_ notification: Notification) {
        workspace.stop()
        projects?.remove(self)
    }
}

/// Use the same glass surface for Play and Stop so neither the icon nor its hit area moves.
private final class ProjectButtons: NSView {
    let buttons: [DesktopToolbarButton]
    private let separator = NSBox()

    init(_ buttons: [DesktopToolbarButton], divided: Bool = false) {
        self.buttons = buttons
        super.init(frame: .zero)
        buttons.forEach { addSubview($0) }
        clipsToBounds = true
        separator.boxType = .separator
        if divided { addSubview(separator) }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        for button in buttons where button.isHidden { button.frame = .zero }
        let visible = buttons.filter { !$0.isHidden }
        separator.isHidden = visible.count < 2
        separator.frame = bounds.isEmpty || separator.isHidden ? .zero :
            NSRect(x: bounds.midX, y: bounds.midY - 10, width: 1, height: 20)
        let width = bounds.width / CGFloat(max(1, visible.count))
        for (index, button) in visible.enumerated() {
            button.frame = NSRect(x: width * CGFloat(index), y: bounds.midY - 16, width: width, height: 32)
        }
    }
}

private final class ProjectTitlebar: NSView {
    private let workspace: ProjectWorkspace
    private let actionsWidth: CGFloat
    private var columns: ProjectColumns?
    private let split = NSBox()
    private let play = DesktopToolbarButton(symbol: .system("play.fill"))
    private let stop = DesktopToolbarButton(symbol: .system("stop.fill"))
    private let back = DesktopToolbarButton(symbol: .system("chevron.left"))
    private let forward = DesktopToolbarButton(symbol: .system("chevron.right"))
    private var showsSave = false
    private var issueWidth: CGFloat = 0
    private var destinationLabels: ProjectDestinationLayout
    private let navigation = NSGlassEffectView()
    private let render = NSGlassEffectView()
    private let history = NSGlassEffectView()
    private let saveGroup = NSGlassEffectView()
    private let destination = NSGlassEffectView()
    private let issues = NSGlassEffectView()
    private let title = NSGlassEffectView()
    private var preferredTitleWidth: CGFloat = 144
    private var titleName = ""
    private var windowWidth: CGFloat = 0

    init(workspace: ProjectWorkspace, projects: ProjectWindows, sidebar: DesktopToolbarButton,
         save: DesktopToolbarButton, actionsWidth: CGFloat) {
        self.workspace = workspace
        self.actionsWidth = actionsWidth
        destinationLabels = ProjectDestinationLayout(workspace)
        func hosted(_ group: ProjectToolbarControl.Group) -> NSView {
            let content = NSHostingView(rootView: ProjectToolbarControl(group: group, workspace: workspace,
                files: workspace.files, projects: projects, model: projects.model).studioLocalized())
            content.sizingOptions = []
            return content
        }
        super.init(frame: .zero)
        func configure(_ button: DesktopToolbarButton, _ label: String, _ id: String, _ action: Selector) {
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(id)
            button.present(label: label, selected: false, environmentColor: nil)
        }
        configure(play, studioText("渲染已保存的配置") + " ⌘B", "project.render", #selector(startRender))
        configure(stop, studioText("停止渲染"), "project.stop", #selector(stopRender))
        configure(back, studioText("后退"), "project.back", #selector(goBack))
        configure(forward, studioText("前进"), "project.forward", #selector(goForward))
        func install(_ glass: NSGlassEffectView, _ content: NSView) {
            glass.cornerRadius = ProjectMetrics.rail / 2
            glass.contentView = content
            addSubview(glass)
        }
        install(navigation, ProjectButtons([sidebar]))
        install(render, ProjectButtons([play, stop]))
        split.identifier = NSUserInterfaceItemIdentifier("project.split")
        split.boxType = .separator
        addSubview(split)
        install(history, ProjectButtons([back, forward], divided: true))
        title.identifier = NSUserInterfaceItemIdentifier("project.title")
        install(title, hosted(.project))
        saveGroup.identifier = NSUserInterfaceItemIdentifier("project.saveGroup")
        issues.identifier = NSUserInterfaceItemIdentifier("project.issueGroup")
        destination.identifier = NSUserInterfaceItemIdentifier("project.destination")
        install(saveGroup, ProjectButtons([save]))
        install(destination, hosted(.destination))
        install(issues, hosted(.issues))
    }

    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { true }

    @objc private func startRender() { workspace.requestRender(); refresh() }
    @objc private func stopRender() { workspace.cancelRender(); refresh() }
    @objc private func goBack() { workspace.files.navigate(-1) }
    @objc private func goForward() { workspace.files.navigate(1) }

    func refresh() {
        let files = workspace.files
        if titleName != workspace.root.lastPathComponent {
            titleName = workspace.root.lastPathComponent
            let nameWidth = (titleName as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]).width
            preferredTitleWidth = min(216, max(144, ceil(nameWidth) + 68))
            needsLayout = true
        }
        play.isEnabled = !workspace.needsTarget && !workspace.rendering &&
            (workspace.entry == nil ? files.active != nil : workspace.model.tools.kubectl != nil)
        back.isEnabled = files.canGoBack
        forward.isEnabled = files.canGoForward
        let layout = ProjectColumns(width: windowWidth, workspace: workspace)
        let dirty = files.active?.dirty == true
        let badge = ProjectIssueCounts(workspace).width
        let labels = ProjectDestinationLayout(workspace)
        if stop.isEnabled != workspace.rendering || stop.isHidden == workspace.rendering {
            play.isHidden = workspace.rendering
            stop.isHidden = !workspace.rendering
            stop.isEnabled = workspace.rendering
            render.contentView?.needsLayout = true
        }
        if columns != layout || showsSave != dirty || issueWidth != badge || destinationLabels != labels {
            destinationLabels = labels
            columns = layout
            showsSave = dirty
            issueWidth = badge
            needsLayout = true
        }
    }

    func resize(for width: CGFloat) {
        windowWidth = width
        // The leading accessory begins after the standard window controls.
        let available = max(1, width - 88 - actionsWidth - ProjectMetrics.inset)
        let size = NSSize(width: available, height: max(ProjectMetrics.rail, frame.height))
        if frame.size != size { setFrameSize(size) }
        refresh()
    }

    override func layout() {
        super.layout()
        guard let columns, bounds.width > 0 else { return }
        let gap = ProjectMetrics.inset
        let height = ProjectMetrics.rail
        let button: CGFloat = 40
        func place(_ view: NSView, _ x: CGFloat, _ width: CGFloat) {
            view.isHidden = width <= 0
            // Clear the composited frame when a control disappears during resize.
            view.frame = width > 0 ? NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height) : .zero
        }

        let origin = convert(bounds, to: nil).minX
        let sidebar = columns.tree > 0
        let edge = sidebar ? columns.tree - origin : 2 * (button + gap)
        split.isHidden = !sidebar
        split.frame = sidebar ? NSRect(x: edge, y: 0, width: 1, height: bounds.height) : .zero
        place(navigation, 0, button)
        place(render, edge - gap - button, button)

        // Pack transient actions against the inspector toggle. When the inspector
        // is visible they should never displace the editor's project or destination.
        var right = bounds.maxX
        place(saveGroup, right - button, showsSave ? button : 0)
        if showsSave { right -= button + gap }
        place(issues, right - issueWidth, issueWidth)
        if issueWidth > 0 { right -= issueWidth + gap }

        let start = edge + (sidebar ? gap : 0)
        let end = min(right, windowWidth - columns.preview - origin - gap)
        let room = end - start
        let historyWidth: CGFloat = 74
        let showHistory = room >= 390
        place(history, start, showHistory ? historyWidth : 0)
        let titleX = start + (showHistory ? historyWidth + gap : 0)
        let available = end - titleX - gap
        // Preserve the full destination label when both labels can fit. The
        // narrowest windows retain the folder, project name and context control.
        let limit = available >= 360 ? available - min(220, destinationLabels.preferredWidth) : floor(available * 0.42)
        let titleWidth = min(preferredTitleWidth, max(116, limit))
        let targetWidth = destinationLabels.fittedWidth(in: available - titleWidth)
        place(title, titleX, titleWidth)
        place(destination, end - targetWidth, targetWidth)
    }
}
