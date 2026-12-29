import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
enum LEOStudioApp {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--send-codex-key" {
            do {
                try AICodexKeyImport.send(Array(CommandLine.arguments.dropFirst(2)),
                                          environment: ProcessInfo.processInfo.environment) { variable, host in
                    guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else { return false }
                    let prompt = studioText("只在目标服务和变量名与 LEO Deck 一致时输入 YES 授权导入。")
                    FileHandle.standardError.write(Data("\(variable) → \(host)\n\(prompt)\n".utf8))
                    return readLine() == "YES"
                }
            } catch {
                let issue = error as? AIModelError ?? .codex(.transfer)
                FileHandle.standardError.write(Data("LEO Deck: \(issue.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--send-codex-settings" {
            guard CommandLine.arguments.count == 3 else { exit(EXIT_FAILURE) }
            do { try AICodexImport.send(CommandLine.arguments[2]) }
            catch {
                FileHandle.standardError.write(Data("LEO Deck: \(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        #if DESKTOP_GUI_REGRESSION
        let application = DesktopGUIRegressionApplication.shared
        let delegate = DesktopGUIRegression.makeDelegate()
        #else
        let application = NSApplication.shared
        let delegate = LEOStudioDelegate()
        #endif
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class LEOStudioDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    // The menu bar and desktop windows share tool discovery and preferences through this model.
    // Each desktop window owns its active context and namespace in DesktopWorkspace.
    private let model: WorkbenchModel
    private let maintenance: MaintenanceSessions
    private let showQuickStartOnLaunch: Bool
    private let updates = StudioUpdateController()
    private let betaPreferences = DesktopBetaPreferences()
    private(set) lazy var projects = ProjectWindows(model: model, beta: betaPreferences,
        betaSettings: { [weak self] in self?.presentSettings(.beta) }) { [weak self] in
        self?.presentSettings(.tools, connectionFocus: .kubectl)
    }
    private let panel = WorkbenchPanel()
    private let menuEditor = StudioEditorSession()
    private var outsideClickMonitor: Any?
    private var filePicker: NSSavePanel?
    private var statusItem: NSStatusItem?
    private var statusUpdates: AnyCancellable?
    private var monitoring = Set<AnyCancellable>()
    private var sleeping = false
    private var appearanceUpdates: AnyCancellable?
    private var sizeUpdates: AnyCancellable?
    private var languageUpdates: AnyCancellable?
    private var displayedLanguage = StudioLanguage.preference.resolved()
    private var aboutWindow: StudioAboutWindowController?
    private var settingsWindow: StudioSettingsWindowController?
    private var quickActionWindow: StudioQuickActionWindowController?
    private var desktopWindows: [DesktopWindowController] = []

    init(model: WorkbenchModel, showQuickStartOnLaunch: Bool = false) {
        self.model = model
        self.showQuickStartOnLaunch = showQuickStartOnLaunch
        maintenance = MaintenanceSessions(workbench: model)
        super.init()
    }

    override convenience init() {
        let files = EnvironmentFiles.applicationSupport
        let showQuickStart = files.claimAutomaticQuickStart()
        self.init(model: WorkbenchModel(files: files), showQuickStartOnLaunch: showQuickStart)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CommandHistory.install(in: model.files.directory)
        if AIConversationArchive.enabled { Task { await AIConversationArchive.shared.sweep() } }
        appearanceUpdates = model.$preferences
            .map { $0.theme ?? .dark }
            .removeDuplicates()
            .sink { NSApp.appearance = $0.appearance }
        installMainMenu()
        projects.installShortcuts()
        let assistantEnabled = betaPreferences.$enabled.map { $0.contains(.aiAssistant) }.removeDuplicates()
        let searchShortcut = model.$preferences.map(\.desktopSearchShortcut).removeDuplicates()
        assistantEnabled.combineLatest(searchShortcut)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.installMainMenu() }
            .store(in: &monitoring)
        installMonitoring()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.image = DeckBrand.statusIcon
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePanel)
        }

        let host = NSHostingController(rootView: WorkbenchView(
            model: model,
            maintenance: maintenance,
            betaPreferences: betaPreferences,
            editorSession: menuEditor,
            chooseFile: { [weak self] selection in self?.chooseFile(selection) },
            saveYAMLFile: { [weak self] name, selection in
                guard let self else { selection(nil); return }
                self.saveYAMLFile(named: name, selection)
            },
            openSettings: { [weak self] in self?.showSettings() },
            openToolsSettings: { [weak self] in self?.presentSettings(.tools) },
            openMenuBarSettings: { [weak self] in self?.presentSettings(focusMenuBar: true) },
            openEnvironmentSettings: { [weak self] in
                guard let self else { return }
                self.presentSettings(.environment, environment: self.model.activeContext.map(self.model.contextScope(for:)))
            },
            health: model.health,
            openMonitoringSettings: { [weak self] in self?.presentSettings(.monitoring) },
            openDesktop: { [weak self] in _ = self?.openDesktopFromMenu() },
            openResource: { [weak self] route, scope in self?.openMenuBarResource(route, scope: scope) },
            chooseMaintenanceTarget: { [weak self] choice in self?.openMenuBarMaintenance(choice) },
            openCommandHistory: { [weak self] in self?.openDesktopFromMenu().workspace.openCommandHistory() },
            editQuickActions: { [weak self] in self?.presentQuickActionEditor() },
            openSessions: { [weak self] in
                guard let self else { return }
                let scope = self.model.kubernetesLookupScope
                let activeForward = self.maintenance.forwards.contains {
                    $0.active && $0.target.connection == scope?.connection && $0.target.resource.namespace == scope?.namespace
                }
                self.openDesktopFromMenu().workspace.showSessions(activeForward ? .forwards : .logs)
            },
            openMaintenance: { [weak self] action, resource, input, scope in
                self?.openMaintenanceFromMenu(action, resource: resource, input: input, scope: scope)
            },
            openDesktopLog: { [weak self] item in
                guard let self, item.scope == self.model.kubernetesLookupScope else { return }
                self.openDesktopFromMenu().workspace.openMenuLog(item)
            }
        ).studioLocalized(protecting: menuEditor))
        host.sizingOptions = []
        panel.contentViewController = host
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.closePanel() }
        sizeUpdates = model.$resultsExpanded.removeDuplicates().sink { [weak self] expanded in
            if let self, self.panel.isVisible {
                self.positionPanel(expanded: expanded, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
        statusUpdates = Publishers.CombineLatest4(model.$preferences, model.$config, model.$tools.map(\.kubeconfig).removeDuplicates(),
                                                   model.$menuBarNamespaceSelection)
            .map { preferences, config, kubeconfig, selection in
                MenuBarPresentation(preferences: preferences, config: config, kubeconfig: kubeconfig, selection: selection)
            }
            .removeDuplicates()
            .sink { [weak self] presentation in
                self?.updateStatusItem(presentation)
            }

        languageUpdates = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateLanguage() }

        if showQuickStartOnLaunch { _ = createDesktop(showQuickStart: true) }
        else { openDesktop() }
        updates.applicationDidBecomeActive()
        #if DESKTOP_GUI_REGRESSION
        Task { await DesktopGUIRegression.run(preferredDesktop, model: model) }
        #else
        Task { await model.refresh() }
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        updates.applicationDidBecomeActive()
        if AIConversationArchive.enabled { Task { await AIConversationArchive.shared.retrySweepIfNeeded() } }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDesktop()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let drafts = desktopWindows.count { $0.workspace.dialogs.editorSession.hasDraft } + (menuEditor.hasDraft ? 1 : 0)
        guard StudioEditorSession.confirmDiscard(count: drafts, quitting: true) else { return .terminateCancel }
        let sessions = desktopWindows.flatMap { $0.workspace.runningTerminalTitles }
        guard DesktopTerminalInteraction.confirmClose(sessions, quitting: true) else { return .terminateCancel }
        guard projects.confirmClose() else { return .terminateCancel }
        let writes = DesktopAIAssistant.pendingArchiveWrites
        guard !writes.isEmpty else { return .terminateNow }
        Task.detached {
            for write in writes { await write.value }
            // AppKit waits in a modal run loop even if terminate() was called from a main queue task.
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitoring.removeAll()
        projects.shutdown()
        model.health.shutdown()
        desktopWindows.forEach { $0.workspace.close() }
        maintenance.stopAll()
        model.removeKubeconfigSnapshots()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if panel.isVisible { positionPanel() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if filePicker == nil { closePanel() }
    }

    @objc func showSettings() { presentSettings() }

    private func presentSettings(_ section: StudioSettingsSection? = nil, connectionFocus: ConnectionFocus? = nil,
                                 environment: DesktopContextKey? = nil, groups: StudioSettingsNavigation.GroupRoute? = nil,
                                 awsContext: String? = nil, focusMenuBar: Bool = false) {
        closePanel()
        if settingsWindow == nil {
            settingsWindow = StudioSettingsWindowController(
                model: model, updates: updates, betaPreferences: betaPreferences,
                projects: projects,
                chooseFile: { [weak self] selection in self?.chooseFile(selection) },
                chooseKubeconfigFiles: { [weak self] selection in self?.chooseFiles(allowsMultipleSelection: true, selection) },
                editQuickActions: { [weak self] in self?.presentQuickActionEditor() }
            )
        }
        guard let settingsWindow else { return }
        settingsWindow.navigation.useNamespaceGroup = { [weak self] scope, id, origin in
            self?.useNamespaceGroup(id, in: scope, origin: origin)
        }
        if focusMenuBar {
            settingsWindow.navigation.request(.menuBarFields)
        } else if section == .environment {
            settingsWindow.navigation.request(.environment(environment, groups: groups))
        } else if let awsContext {
            settingsWindow.navigation.request(.aws(awsContext))
        } else if let section {
            settingsWindow.navigation.request(.section(section, focus: connectionFocus))
        }
        settingsWindow.updateLocalizedLabels()
        NSApp.activate()
        settingsWindow.showWindow(nil)
        settingsWindow.window?.makeKeyAndOrderFront(nil)
    }

    private func useNamespaceGroup(_ id: UUID, in scope: DesktopContextKey, origin: DesktopWorkspace?) {
        guard let context = model.contexts.first(where: { model.contextScope(for: $0) == scope }) else { return }
        let candidates = desktopWindows.filter {
            !$0.isShowingQuickStart && $0.workspace.namespaceScope == scope && $0.window?.attachedSheet == nil
        }
        let controller = candidates.first(where: { $0.workspace === origin })
            ?? candidates.first(where: { $0 === preferredDesktop }) ?? candidates.last ?? createDesktop()
        let workspace = controller.workspace
        workspace.setContext(context, workbench: model)
        workspace.synchronize(with: model)
        guard workspace.selectNamespaceGroup(id) else { return }
        if !workspace.hasResourceBrowser { workspace.setKind(.pods) }
        showDesktop(controller)
    }

    private func presentQuickActionEditor() {
        closePanel()
        if quickActionWindow == nil {
            quickActionWindow = StudioQuickActionWindowController(model: model) { [weak self] in
                self?.quickActionWindow = nil
            }
        }
        NSApp.activate()
        quickActionWindow?.showWindow(nil)
        quickActionWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openDesktop() {
        closePanel()
        if let existing = preferredDesktop {
            showDesktop(existing)
        } else {
            newDesktop()
        }
    }

    @objc private func newDesktop() { _ = createDesktop() }

    private var preferredDesktop: DesktopWindowController? {
        NSApp.orderedWindows.lazy.compactMap { $0.windowController as? DesktopWindowController }.first ?? desktopWindows.last
    }

    @objc private func showQuickStart() {
        if let controller = desktopWindows.first(where: \.isShowingQuickStart) ?? preferredDesktop {
            controller.showQuickStart()
            showDesktop(controller)
        } else {
            _ = createDesktop(showQuickStart: true)
        }
    }

    private func createDesktop(showQuickStart: Bool = false) -> DesktopWindowController {
        closePanel()
        let lastWindow = NSApp.mainWindow
        let controller = DesktopWindowController(
            workbench: model, maintenance: maintenance, betaPreferences: betaPreferences,
            projects: projects, showQuickStart: showQuickStart,
            openQuickCommands: { [weak self] workspace in
                self?.showQuickCommands(from: workspace)
            },
            openToolsSettings: { [weak self] in self?.presentSettings(.tools, connectionFocus: $0) },
            openAISettings: { [weak self] in self?.presentSettings(.aiAssistant) },
            openAWSSettings: { [weak self] context in self?.presentSettings(.aws, awsContext: context) },
            openTerminalSettings: { [weak self] in self?.presentSettings(.terminal) },
            openEnvironmentSettings: { [weak self] scope, route in
                self?.presentSettings(.environment, environment: scope, groups: route)
            },
            didClose: { [weak self] closed in self?.desktopWindows.removeAll { $0 === closed } }
        )
        if desktopWindows.isEmpty {
            controller.window?.setFrameAutosaveName("LEOStudioDesktopWindow")
        } else if let lastWindow, lastWindow.windowController is DesktopWindowController {
            controller.window?.cascadeTopLeft(from: NSPoint(x: lastWindow.frame.minX, y: lastWindow.frame.maxY))
        }
        controller.workspace.healthFeed = model.health.feed
        desktopWindows.append(controller)
        showDesktop(controller)
        return controller
    }

    private func showDesktop(_ controller: DesktopWindowController) {
        if controller.window?.isMiniaturized == true { controller.window?.deminiaturize(nil) }
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func openDesktopFromMenu() -> DesktopWindowController {
        closePanel()
        guard let context = model.activeContext, let namespace = model.activeNamespace else {
            if let existing = desktopWindows.last(where: { !$0.isShowingQuickStart }) {
                showDesktop(existing)
                return existing
            }
            return createDesktop()
        }
        let desired = DesktopNamespace.named(namespace)
        let controller = desktopWindows.first {
            !$0.isShowingQuickStart && $0.workspace.contextName == context.name && $0.workspace.namespace == desired
        }
            ?? createDesktop()
        controller.workspace.setContext(context, workbench: model)
        controller.workspace.synchronize(with: model)
        controller.workspace.setNamespace(desired, source: .fromMenuBar)
        showDesktop(controller)
        return controller
    }

    private func openMaintenanceFromMenu(_ preset: CommandPreset, resource: KubernetesResource, input: MaintenanceInput,
                                         scope: KubernetesLookupScope) {
        guard scope == model.kubernetesLookupScope, !model.isReadOnly(scope.connection),
              let action = MaintenanceAction(preset),
              let kind = DesktopResourceKind.allCases.first(where: { $0.presetKind == resource.kind }) else { return }
        let connection = scope.connection
        let reference = DesktopResourceReference(kind: kind, name: resource.name, namespace: scope.namespace, uid: nil)
        let workspace = openDesktopFromMenu().workspace
        workspace.dialogs.maintenanceRequest = MaintenanceRequest(action: action, target: .init(connection: connection, resource: reference),
                                                           input: input,
                                                           workspaceNamespace: action == .forward ? .named(scope.namespace) : nil)
    }

    private func openMenuBarResource(_ route: MenuBarResourceRoute, scope: KubernetesLookupScope) {
        guard scope == model.kubernetesLookupScope,
              route.kind.group.betaFeature.map({ betaPreferences.enabled.contains($0) }) ?? true else { return }
        openDesktopFromMenu().workspace.openMenuBarResources(route, scope: scope)
    }

    private func openMenuBarMaintenance(_ choice: MenuBarMaintenanceChoice) {
        guard choice.scope == model.kubernetesLookupScope, !model.isReadOnly(choice.scope.connection),
              let kind = choice.kinds.first, choice.action != nil else { return }
        let workspace = openDesktopFromMenu().workspace
        guard workspace.openMenuBarResources(.init(kind: kind), scope: choice.scope) else { return }
        workspace.dialogs.menuBarMaintenanceChoice = choice
    }

    private func showQuickCommands(from workspace: DesktopWorkspace) {
        guard workspace.shows(.tools) else { return }
        guard let connection = workspace.connection, workspace.matches(connection, workbench: model) else {
            model.navigate(to: .commands)
            showPanel()
            return
        }
        let context = connection.context
        switch workspace.namespace {
        case .named(let namespace):
            showQuickCommands(context: context, namespace: namespace)
        case .all, .configured:
            if let namespace = workspace.selectedRow?.namespace, !namespace.isEmpty {
                showQuickCommands(context: context, namespace: namespace)
            } else if let window = desktopWindows.first(where: { $0.workspace === workspace })?.window {
                let alert = NSAlert()
                alert.messageText = studioText("为快捷操作选择命名空间")
                let choices = NSComboBox(frame: NSRect(x: 0, y: 0, width: 270, height: 25))
                choices.addItems(withObjectValues: workspace.namespaceChoices)
                choices.completes = true
                choices.placeholderString = studioText("手动输入 namespace")
                choices.setAccessibilityLabel(studioText("命名空间"))
                alert.accessoryView = choices
                alert.window.initialFirstResponder = choices
                alert.addButton(withTitle: studioText("继续"))
                alert.addButton(withTitle: studioText("取消"))
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard let self, response == .alertFirstButtonReturn, workspace.shows(.tools),
                          workspace.matches(connection, workbench: self.model) else { return }
                    let namespace = choices.stringValue.trimmed
                    guard DesktopWorkspace.validNamespace(namespace) else {
                        let issue = NSAlert()
                        issue.messageText = studioText("请输入有效的命名空间")
                        issue.beginSheetModal(for: window)
                        return
                    }
                    guard workspace.namespace.contains(namespace) else {
                        let issue = NSAlert()
                        issue.messageText = studioText("此命名空间不在当前 Context 的配置中。")
                        issue.beginSheetModal(for: window)
                        return
                    }
                    self.showQuickCommands(context: context, namespace: namespace)
                }
            }
        }
    }

    private func showQuickCommands(context: KubernetesContext, namespace: String) {
        guard model.selectDesktopScope(context: context, namespace: namespace) else {
            let alert = NSAlert()
            alert.messageText = studioText("无法同步快捷操作环境")
            alert.informativeText = model.storageIssue ?? studioText("请检查设置存储。")
            if let window = activeDesktop?.window { alert.beginSheetModal(for: window) }
            return
        }
        model.navigate(to: .commands)
        showPanel()
    }

    private var activeDesktop: DesktopWindowController? {
        guard let desktop = NSApp.keyWindow?.windowController as? DesktopWindowController,
              !desktop.isShowingQuickStart else { return nil }
        return desktop
    }

    @objc private func closeActiveWindow() {
        if NSApp.keyWindow === panel { closePanel() }
        else { NSApp.keyWindow?.performClose(nil) }
    }

    @objc private func desktopCreateResource() { activeDesktop?.workspace.presentResourceCreation(.blank) }
    @objc private func desktopImportResources() { activeDesktop?.workspace.presentResourceCreation(.file) }
    @objc private func desktopFindResources() { activeDesktop?.showResourceFinder() }
    @objc private func desktopRefresh() { activeDesktop?.refreshResources() }
    @objc private func desktopFind() { activeDesktop?.findInWorkspace() }
    @objc private func desktopSidebar() { activeDesktop?.toggleSidebar() }
    @objc private func desktopInspector() { activeDesktop?.workspace.toggleInspector() }
    @objc private func desktopAssistant() { activeDesktop?.toggleAssistant() }
    @objc private func desktopAIConversations() { activeDesktop?.workspace.showAIConversationCenter() }
    @objc private func desktopOpenLocalTerminal() { activeDesktop?.workspace.openLocalTerminal() }

    @objc func togglePanel() {
        if panel.isVisible {
            closePanel()
        } else {
            model.navigate(to: .health)
            showPanel()
        }
    }

    @objc private func closePanel() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        model.setPanelVisible(false)
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func showPanel() {
        guard !panel.isVisible, positionPanel() else { return }
        panel.animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .utilityWindow
        panel.makeKeyAndOrderFront(nil)
        model.setPanelVisible(true)
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            guard let self, self.filePicker == nil else { return }
            self.closePanel()
        }
        if !model.refreshing { Task { await model.refresh() } }
    }

    @discardableResult
    private func positionPanel(expanded: Bool? = nil, animate: Bool = false) -> Bool {
        guard let button = statusItem?.button, let window = button.window, let screen = window.screen else {
            return false
        }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let frame = WorkbenchPanel.frame(under: anchor, within: screen.visibleFrame,
                                         expanded: expanded ?? model.resultsExpanded)
        guard !frame.isEmpty else { return false }
        panel.setFrame(frame, display: panel.isVisible, animate: animate)
        return true
    }

    private func chooseFile(_ selection: @escaping (URL) -> Void) {
        chooseFiles(allowsMultipleSelection: false) { urls in
            if let url = urls.first { selection(url) }
        }
    }

    private func chooseFiles(allowsMultipleSelection: Bool, _ selection: @escaping ([URL]) -> Void) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = allowsMultipleSelection
        presentPicker(picker) { response in
            if response == .OK { selection(picker.urls) }
        }
    }

    private func saveYAMLFile(named name: String, _ selection: @escaping (URL?) -> Void) {
        let picker = NSSavePanel()
        picker.nameFieldStringValue = name
        picker.allowedContentTypes = [UTType(filenameExtension: "yaml") ?? .plainText]
        picker.canCreateDirectories = true
        presentPicker(picker) { response in
            selection(response == .OK ? picker.url : nil)
        }
    }

    private func presentPicker(_ picker: NSSavePanel, _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard filePicker == nil else { completion(.cancel); return }
        filePicker = picker
        if let window = settingsWindow?.window, window.isKeyWindow {
            picker.beginSheetModal(for: window) { [weak self] response in
                self?.filePicker = nil
                completion(response)
            }
            return
        }
        NSApp.activate()
        picker.begin { [weak self] response in
            guard let self else { completion(.cancel); return }
            if self.panel.isVisible { self.panel.makeKeyAndOrderFront(nil) }
            self.filePicker = nil
            completion(response)
        }
    }

    private func installMonitoring() {
        let health = model.health
        health.notifications.openAlerts = { [weak self] identifier in
            guard let self, !menuEditor.hasDraft, model.health.scope == model.kubernetesLookupScope,
                  model.health.matchesNotification(identifier) else { return }
            model.navigate(to: .alerts)
            showPanel()
        }
        health.notifications.install()
        // Observe only inputs affecting the active connection. Waiting for the run loop
        // coalesces the preference, context and namespace changes made in a single selection.
        Publishers.MergeMany([
            model.$config.map { _ in () }.eraseToAnyPublisher(),
            model.$preferences.map { _ in () }.eraseToAnyPublisher(),
            model.$menuBarNamespaceSelection.map { _ in () }.eraseToAnyPublisher(),
            model.$refreshing.map { _ in () }.eraseToAnyPublisher(),
            model.$panelVisible.map { _ in () }.eraseToAnyPublisher(),
            model.$page.map { _ in () }.eraseToAnyPublisher()
        ]).debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] in self?.syncMonitoring() }.store(in: &monitoring)
        health.$badge.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            updateStatusItem(model.menuBarPresentation)
        }.store(in: &monitoring)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification).sink { [weak self] _ in
            self?.sleeping = true
            self?.syncMonitoring()
        }.store(in: &monitoring)
        center.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            guard let self else { return }
            Task {
                if self.model.health.settings.background || self.model.panelVisible { await self.model.refresh() }
                self.sleeping = false
                self.syncMonitoring()
            }
        }.store(in: &monitoring)
    }

    private func syncMonitoring() {
        let visible = model.panelVisible && (model.page == .health || model.page == .alerts)
        let changed = model.health.scope != model.kubernetesLookupScope
        model.health.configure(scope: model.kubernetesLookupScope, visible: visible, sleeping: sleeping)
        if changed { updateStatusItem(model.menuBarPresentation) }
    }

    private func updateStatusItem(_ presentation: MenuBarPresentation) {
        guard let button = statusItem?.button else { return }
        if let color = presentation.markerColor {
            let title = NSMutableAttributedString(string: "●", attributes: [
                .font: NSFont.systemFont(ofSize: 10), .foregroundColor: color.tint, .baselineOffset: 1
            ])
            title.append(NSAttributedString(string: " " + presentation.title, attributes: [
                .font: button.font ?? NSFont.menuBarFont(ofSize: 0)
            ]))
            button.attributedTitle = title
        } else {
            button.title = presentation.title
        }
        let badge = model.health.scope == model.kubernetesLookupScope ? model.health.badge : HealthMonitor.Badge()
        var details = presentation.details
        if badge.count > 0 || badge.incomplete {
            let title = NSMutableAttributedString(attributedString: button.attributedTitle)
            if badge.count > 0 {
                title.append(NSAttributedString(string: "  ⚠ \(badge.count)", attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: badge.critical ? NSColor.systemRed : NSColor.systemOrange
                ]))
                details += "\n" + studioText("进行中告警 \(badge.count)")
            }
            if badge.incomplete {
                title.append(NSAttributedString(string: "  ?"))
                details += "\n" + studioText("监控数据不完整")
            }
            button.attributedTitle = title
        }
        button.imagePosition = button.title.isEmpty ? .imageOnly : .imageLeft
        button.toolTip = details
        button.setAccessibilityLabel(details.replacingOccurrences(of: "\n", with: "，"))
        if panel.isVisible {
            DispatchQueue.main.async { [weak self] in
                if let self, self.panel.isVisible { self.positionPanel() }
            }
        }
    }

    private func updateLanguage() {
        let language = StudioLanguage.preference.resolved()
        guard language != displayedLanguage else { return }
        displayedLanguage = language
        installMainMenu()
        updateStatusItem(model.menuBarPresentation)
        desktopWindows.forEach { $0.updateLocalizedLabels() }
        aboutWindow?.updateLocalizedLabels()
        settingsWindow?.updateLocalizedLabels()
        quickActionWindow?.updateLocalizedLabels()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: DeckBrand.name)
        appMenu.addItem(menuItem(studioText("关于 \(DeckBrand.name)"), #selector(showAbout), ""))
        appMenu.addItem(menuItem(studioText("检查更新…"), #selector(checkForUpdates), ""))
        appMenu.addItem(.separator())
        let settings = NSMenuItem(title: studioText("设置…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: studioText("退出 \(DeckBrand.name)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: studioText("文件"))
        fileMenu.addItem(menuItem(studioText("新建工作台窗口"), #selector(newDesktop), "n"))
        let creation = menuItem(studioText("新建 Kubernetes 资源…"), #selector(desktopCreateResource), "n")
        creation.keyEquivalentModifierMask = [.command, .shift]
        if case .key(let key) = model.desktopSearchShortcut, key.code == 45,
           key.modifierMask == NSEvent.ModifierFlags([.command, .shift]).rawValue {
            creation.keyEquivalent = ""
        }
        fileMenu.addItem(creation)
        fileMenu.addItem(menuItem(studioText("导入 YAML 文件…"), #selector(desktopImportResources), ""))
        fileMenu.addItem(menuItem(studioText("打开工作台"), #selector(openDesktop), ""))
        fileMenu.addItem(.separator())
        fileMenu.addItem(menuItem(studioText("关闭窗口"), #selector(closeActiveWindow), "w"))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: studioText("编辑"))
        editMenu.addItem(withTitle: studioText("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: studioText("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: studioText("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: studioText("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(menuItem(studioText("查找…"), #selector(desktopFind), "f"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: studioText("显示"))
        viewMenu.addItem(menuItem(studioText("查找资源…"), #selector(desktopFindResources), "k"))
        viewMenu.addItem(menuItem(studioText("刷新资源"), #selector(desktopRefresh), "r"))
        viewMenu.addItem(.separator())
        viewMenu.addItem(menuItem(studioText("切换侧栏"), #selector(desktopSidebar), ""))
        viewMenu.addItem(menuItem(studioText("切换资源视图"), #selector(desktopInspector), ""))
        if betaPreferences.enabled.contains(.aiAssistant) {
            let assistant = menuItem(studioText("切换 AI 助手"), #selector(desktopAssistant),
                                     DesktopWindowController.assistantShortcut(for: model.desktopSearchShortcut))
            assistant.keyEquivalentModifierMask = [.command, .shift]
            viewMenu.addItem(assistant)
            viewMenu.addItem(menuItem(studioText("AI 会话中心…"), #selector(desktopAIConversations), ""))
        }
        let localTerminal = menuItem(studioText("打开本地终端"), #selector(desktopOpenLocalTerminal), "T")
        localTerminal.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(localTerminal)
        let fullscreen = NSMenuItem(title: studioText("切换全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullscreen)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: studioText("窗口"))
        windowMenu.addItem(withTitle: studioText("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: studioText("缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: studioText("帮助"))
        helpMenu.addItem(menuItem(studioText("快速入门"), #selector(showQuickStart), ""))
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func checkForUpdates() { updates.checkManually() }

    @objc private func showAbout() {
        let controller = aboutWindow ?? StudioAboutWindowController()
        aboutWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }
}

extension LEOStudioDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(desktopCreateResource), #selector(desktopImportResources):
            activeDesktop?.workspace.canPresentResourceCreation == true && activeDesktop?.window?.attachedSheet == nil
        case #selector(desktopFindResources): activeDesktop?.workspace.connection != nil
        case #selector(desktopInspector): activeDesktop?.workspace.canShowInspector == true
        case #selector(desktopAssistant), #selector(desktopAIConversations):
            activeDesktop?.workspace.shows(.aiAssistant) == true && activeDesktop?.window?.attachedSheet == nil
        case #selector(desktopRefresh), #selector(desktopFind),
             #selector(desktopSidebar), #selector(desktopOpenLocalTerminal): activeDesktop != nil
        case #selector(closeActiveWindow): NSApp.keyWindow != nil
        case #selector(checkForUpdates): updates.canCheckManually
        default: true
        }
    }
}

@MainActor
final class WorkbenchPanel: NSPanel {
    private static let preferredSize = NSSize(width: 450, height: 609)
    private static let expandedSize = NSSize(width: 656, height: 660)

    var onEscape: (() -> Void)?

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.preferredSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    static func frame(under anchor: NSRect, within visibleFrame: NSRect, expanded: Bool = false) -> NSRect {
        let available = visibleFrame.insetBy(dx: 8, dy: 8)
        let preferredSize = expanded ? Self.expandedSize : Self.preferredSize
        let top = min(anchor.minY - 4, available.maxY)
        let width = min(preferredSize.width, available.width)
        let height = min(preferredSize.height, top - available.minY)
        guard width > 0, height > 0 else { return .zero }
        let left = min(max(anchor.midX - width / 2, available.minX), available.maxX - width)
        return NSRect(x: left, y: top - height, width: width, height: height)
    }
}
