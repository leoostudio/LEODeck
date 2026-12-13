import AppKit
import SwiftUI

enum StudioSettingsSection: String, CaseIterable, Identifiable {
    case general, workbench, tools, environment, refresh, aws, terminal, aiAssistant, beta

    var id: Self { self }

    var title: String {
        switch self {
        case .general: studioText("通用")
        case .workbench: studioText("工作台")
        case .tools: studioText("集群连接")
        case .environment: studioText("环境")
        case .refresh: studioText("刷新策略")
        case .aws: studioText("AWS 认证")
        case .aiAssistant: studioText("AI 助手")
        case .terminal: studioText("终端")
        case .beta: studioText("Beta 功能")
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .workbench: "macwindow"
        case .tools: "point.3.connected.trianglepath.dotted"
        case .environment: "square.stack.3d.up"
        case .refresh: "arrow.clockwise"
        case .aws: "key"
        case .aiAssistant: "sparkles"
        case .terminal: "terminal"
        case .beta: "flask"
        }
    }

    var summary: String {
        switch self {
        case .general: studioText("管理界面语言、外观和应用更新。")
        case .workbench: studioText("设置菜单栏、快操作、查找快捷键和 Pod 日志。")
        case .tools: studioText("指定 kubectl 和 kubeconfig，管理工作台的集群配置来源。")
        case .environment: studioText("按 Context 管理工作台的默认 Namespace、标识和操作权限。")
        case .refresh: studioText("控制后台请求的频率和 Watch 中断后的重连等待。")
        case .aws: studioText("管理 AWS CLI、默认 Profile 和各 Context 的凭据。")
        case .terminal: studioText("选择外部终端，并设置 zsh 自动加载 Kubernetes 环境。")
        case .aiAssistant: studioText("为辅助诊断选择已安装的 CLI 或模型 API。")
        case .beta: studioText("按需启用新增的工作台功能。")
        }
    }
}

private enum StudioSettingsGroup: String, CaseIterable, Identifiable {
    case app, kubernetes, integrations, experiments

    var id: Self { self }

    var title: String {
        switch self {
        case .app: studioText("应用设置")
        case .kubernetes: "Kubernetes"
        case .integrations: studioText("集成")
        case .experiments: studioText("实验")
        }
    }

    var sections: [StudioSettingsSection] {
        switch self {
        case .app: [.general, .workbench]
        case .kubernetes: [.tools, .environment, .refresh]
        case .integrations: [.aws, .terminal, .aiAssistant]
        case .experiments: [.beta]
        }
    }
}

@MainActor
final class StudioSettingsNavigation: ObservableObject {
    enum Destination: Equatable {
        case section(StudioSettingsSection, focusKubectl: Bool = false)
        case environment(DesktopContextKey?)
        case aws(String)
        case menuBarFields
        case close
    }

    @Published private(set) var section: StudioSettingsSection = .general
    @Published var kubectlPathFocusRequest: UUID?
    @Published var menuBarFocusRequest: UUID?
    @Published private(set) var environmentSelection: DesktopContextKey?
    @Published var awsContextName: String?
    @Published var pendingDeparture: Destination?
    var closeWindow: () -> Void = {}
    private var editedSections: Set<StudioSettingsSection> = []

    func updateDraftStatus(_ changed: Bool, in section: StudioSettingsSection) {
        if changed { editedSections.insert(section) } else { editedSections.remove(section) }
    }

    func resolveEnvironmentSelection(_ scope: DesktopContextKey) {
        if environmentSelection != scope { environmentSelection = scope }
    }

    func request(_ destination: Destination) {
        switch destination {
        case .section(let target, _) where target == section:
            proceed(to: destination)
        case .environment(let scope) where section == .environment && scope == environmentSelection:
            break
        default:
            if editedSections.contains(section) { pendingDeparture = destination }
            else { proceed(to: destination) }
        }
    }

    func confirmDeparture(to destination: Destination) {
        pendingDeparture = nil
        updateDraftStatus(false, in: section)
        proceed(to: destination)
    }

    func canClose() -> Bool {
        guard editedSections.contains(section) else { return true }
        request(.close)
        return false
    }

    private func proceed(to destination: Destination) {
        switch destination {
        case .section(let target, let focusKubectl):
            section = target
            if focusKubectl { kubectlPathFocusRequest = UUID() }
        case .environment(let scope):
            environmentSelection = scope
            section = .environment
        case .aws(let name):
            awsContextName = name
            section = .aws
        case .menuBarFields:
            section = .workbench
            menuBarFocusRequest = UUID()
        case .close:
            closeWindow()
        }
    }
}

@MainActor
final class StudioSettingsWindowController: NSWindowController, NSWindowDelegate {
    let navigation = StudioSettingsNavigation()

    init(model: WorkbenchModel, updates: StudioUpdateController, betaPreferences: DesktopBetaPreferences,
         chooseFile: @escaping (@escaping (URL) -> Void) -> Void,
         chooseKubeconfigFiles: @escaping (@escaping ([URL]) -> Void) -> Void,
         editQuickActions: @escaping () -> Void) {
        let size = NSSize(width: 944, height: 790)
        let minimum = NSSize(width: 640, height: 470)
        let frameName = "LEOStudioGroupedSettingsWindow"
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        navigation.closeWindow = { [weak window] in window?.close() }
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.titlebarAppearsTransparent = true
        let host = NSHostingController(rootView: StudioSettingsView(
            model: model, navigation: navigation, updates: updates, betaPreferences: betaPreferences,
            chooseFile: chooseFile, chooseKubeconfigFiles: chooseKubeconfigFiles, editQuickActions: editQuickActions
        ).frame(minWidth: minimum.width, minHeight: minimum.height).studioLocalized())
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.contentMinSize = minimum
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(size)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        updateLocalizedLabels()
    }

    required init?(coder: NSCoder) { nil }

    func updateLocalizedLabels() { window?.title = studioText("设置") }

    func windowShouldClose(_ sender: NSWindow) -> Bool { navigation.canClose() }

    func windowWillClose(_ notification: Notification) {
        navigation.kubectlPathFocusRequest = nil
        navigation.menuBarFocusRequest = nil
    }
}

struct AWSContextProfileOptions: View {
    @ObservedObject var model: WorkbenchModel
    let context: KubernetesContext
    let authentication: AWSContextAuthentication

    var body: some View {
        if let pinned = authentication.pinnedProfile {
            Label(pinned, systemImage: "lock")
        } else {
            ForEach(authentication.profileOptions(discovered: model.profiles)) { choice in
                option(choice.title, selection: choice.id)
            }
        }
    }

    private func option(_ title: String, selection: AWSPreferences.ProfileSelection) -> some View {
        Button { model.selectAWSProfile(selection, for: context) } label: {
            if selection == authentication.selection { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }
}

extension AWSContextAuthentication {
    struct ProfileOption: Identifiable {
        let id: AWSPreferences.ProfileSelection
        let title: String
    }

    func profileOptions(discovered: [String]) -> [ProfileOption] {
        var profiles = discovered
        if case .named(let profile) = selection, !profiles.contains(profile) { profiles.append(profile) }
        return [
            ProfileOption(id: .integrationDefault, title: studioText("继承 AWS 集成默认值")),
            ProfileOption(id: .credentialChain, title: studioText("本机凭据链")),
        ] + profiles.map { ProfileOption(id: .named($0), title: $0) }
    }
}

struct StudioSettingsView: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @ObservedObject var updates: StudioUpdateController
    @ObservedObject var betaPreferences: DesktopBetaPreferences
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let chooseKubeconfigFiles: (@escaping ([URL]) -> Void) -> Void
    let editQuickActions: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(StudioLanguage.defaultsKey) private var language = StudioLanguage.system
    @FocusState private var focusedToolPath: ToolPath?
    @FocusState private var focusedMenuBarField: MenuBarField?
    @FocusState private var focusedKubeconfigEntry: UUID?
    @State private var awsPath = ""
    @State private var awsDefaultProfile = ""
    @State private var awsContextProfile = ""
    @State private var manualAWSProfileSelection: AWSPreferences.ProfileSelection?
    @State private var awsContextChanges: [DesktopContextKey: AWSPreferences.ContextSettings] = [:]
    @State private var confirmingAWSDisable = false
    @State private var awsSaved = false
    @State private var kubectlPath = ""
    @State private var kubeconfigEntries: [KubeconfigEntry] = []
    @State private var kubeconfigRowFrames: [UUID: CGRect] = [:]
    @State private var reviewedKubeconfigTrust: KubeconfigTrustRequest?
    @GestureState private var kubeconfigInsertionIndex: Int? = nil
    @State private var pathsSaved = false
    @State private var copied = false
    @State private var shortcutRecorder: Any?
    @State private var shortcutIssue: String?

    private enum ToolPath: String {
        case aws = "AWS CLI"
        case kubectl = "kubectl"
    }

    private enum AWSDeparture {
        case disable
        case navigate(StudioSettingsNavigation.Destination)
    }

    private struct KubeconfigEntry: Identifiable {
        let id = UUID()
        var path: String
    }

    private static let kubeconfigDragSpace = "settingsKubeconfigList"

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<StudioSettingsSection?>(
                get: { navigation.section }, set: { if let value = $0 { navigation.request(.section(value)) } }
            )) {
                ForEach(StudioSettingsGroup.allCases) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            sidebarLabel(section)
                                .tag(section)
                                .accessibilityIdentifier("settingsSection." + section.rawValue)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 27)
            .navigationSplitViewColumnWidth(min: 146, ideal: 157, max: 184)
            .safeAreaPadding(.top, 5)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(navigation.section.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text(navigation.section.summary).font(.callout).foregroundStyle(.secondary)
                }
                if navigation.section == .environment {
                    StudioEnvironmentSettings(model: model, navigation: navigation)
                        .frame(maxWidth: 940)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            sectionContent(scroll: scroll)
                                .frame(maxWidth: 680)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if let issue = model.storageIssue {
                    StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
                        .accessibilityIdentifier("settingsStorageIssue")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .safeAreaPadding(.top, 5)
        }
        .onAppear {
            resetAWSChanges()
            kubectlPath = model.preferences.kubectlExecutable
            kubeconfigEntries = savedKubeconfigPaths.map { KubeconfigEntry(path: $0) }
        }
        .onChange(of: kubectlPath) { pathsSaved = false }
        .onChange(of: kubeconfigPathsChanged) { _, changed in if changed { pathsSaved = false } }
        .sheet(item: $reviewedKubeconfigTrust, content: kubeconfigTrustReview)
        .onChange(of: hasAWSChanges, initial: true) { _, changed in navigation.updateDraftStatus(changed, in: .aws) }
        .onChange(of: model.tools.kubeconfig) { _, _ in resetAWSChanges() }
    }

    @ViewBuilder private func sidebarLabel(_ section: StudioSettingsSection) -> some View {
        if section == .aiAssistant {
            AIProviderLabel(title: section.title, brand: model.preferences.aiProvider?.brand, fallback: section.icon)
        } else {
            Label {
                Text(section.title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: section.icon)
            }
        }
    }

    @ViewBuilder private func sectionContent(scroll: ScrollViewProxy) -> some View {
        switch navigation.section {
        case .general: generalSection
        case .workbench:
            let request = navigation.menuBarFocusRequest
            workbenchSection.task(id: request) {
                guard let request, let first = MenuBarField.allCases.first else { return }
                await Task.yield()
                guard !Task.isCancelled, navigation.menuBarFocusRequest == request else { return }
                scroll.scrollTo(first, anchor: .center)
                focusedMenuBarField = first
                navigation.menuBarFocusRequest = nil
            }
        case .tools:
            let request = navigation.kubectlPathFocusRequest
            toolsSection
                .task(id: request) {
                    guard let request else { return }
                    await Task.yield()
                    guard !Task.isCancelled, navigation.kubectlPathFocusRequest == request else { return }
                    scroll.scrollTo(ToolPath.kubectl)
                    focusedToolPath = .kubectl
                    navigation.kubectlPathFocusRequest = nil
                }
                .onChange(of: focusedKubeconfigEntry) { _, entry in
                    if let entry { scroll.scrollTo(entry) }
                }
        case .terminal: terminalSection
        case .refresh: refreshSection
        case .beta: betaSection
        case .environment: EmptyView()
        case .aws:
            awsSection.task(id: model.preferences.awsSettings.isEnabled ? model.preferences.awsSettings.executable : nil) {
                guard model.preferences.awsSettings.isEnabled else { return }
                await CommandHistory.$source.withValue(.backgroundRefresh) { await model.refreshAWSProfiles() }
            }
        case .aiAssistant: StudioAISettingsView(workbench: model, betaPreferences: betaPreferences)
        }
    }

    private var generalSection: some View {
        Form {
            Section(studioText("语言与外观")) {
                Picker(studioText("界面语言"), selection: $language) {
                    ForEach(StudioLanguage.allCases) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("studioLanguagePicker")
                Picker(studioText("应用外观"), selection: Binding(get: { model.theme }, set: model.setTheme)) {
                    Text(studioText("浅色")).tag(WorkbenchTheme.light)
                    Text(studioText("深色")).tag(WorkbenchTheme.dark)
                }
                .accessibilityIdentifier("studioAppearancePicker")
            }
            Section(studioText("更新")) {
                Toggle(studioText("每天自动检查更新"), isOn: $updates.automaticallyChecks)
                    .accessibilityIdentifier("automaticUpdateChecks")
                Toggle(studioText("检查更新时包含测试版"), isOn: $updates.includesPrereleases)
                    .accessibilityIdentifier("includePrereleaseUpdates")
                githubUpdateConnection
            }
        }
        .formStyle(.grouped)
    }

    private var githubUpdateConnection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("GitHub") {
                HStack {
                    if let login = updates.githubLogin {
                        Text(studioText("已连接 @\(login)"))
                            .foregroundStyle(.secondary)
                        Button(studioText("断开连接"), action: updates.disconnectGitHub)
                    } else if updates.isAuthorizingGitHub {
                        if updates.githubDeviceCode == nil { ProgressView().controlSize(.small) }
                        Button(studioText("取消"), action: updates.cancelGitHubAuthorization)
                    } else {
                        Button(studioText("连接 GitHub"), action: updates.connectGitHub)
                            .disabled(!updates.canConnectGitHub)
                            .accessibilityIdentifier("connectGitHubUpdates")
                    }
                }
            }

            if let code = updates.githubDeviceCode {
                Text(studioText("在 GitHub 上输入以下代码以授权更新检查。"))
                    .foregroundStyle(.secondary)
                HStack {
                    Text(code)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Button(studioText("复制代码")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    }
                    Link(studioText("在 GitHub 上授权"), destination: StudioGitHubOAuth.verificationPage)
                }
            } else if let message = updates.githubConnectionMessage {
                Text(studioText(message)).foregroundStyle(.secondary)
            } else if !updates.canConnectGitHub {
                Text(studioText("此版本尚未配置 GitHub OAuth。")).foregroundStyle(.secondary)
            }
        }
    }

    private var refreshSection: some View {
        Form {
            Section {
                refreshRow(.resourceList)
                refreshRow(.watchReconnect)
            } header: {
                Text(studioText("资源列表"))
            } footer: {
                Text(studioText("自动刷新开启时，无法使用 Watch 的资源列表会轮询。手动刷新会立即请求集群。"))
            }
            Section(studioText("工作台数据")) {
                refreshRow(.workloadRelations)
                refreshRow(.podMetrics)
                refreshRow(.pulse)
            }
        }
        .formStyle(.grouped)
    }

    private func refreshRow(_ source: DesktopRefreshIntervals.Source) -> some View {
        RefreshIntervalControl(source: source, seconds: (model.preferences.desktopRefreshIntervals ?? .init())[source]) {
            model.setDesktopRefreshInterval($0, for: source)
        }
    }

    private var betaSection: some View {
        Form {
            Section(studioText("Beta 功能")) {
                ForEach(DesktopBetaFeature.allCases) { feature in
                    Toggle(feature.title, isOn: Binding(
                        get: { betaPreferences.enabled.contains(feature) },
                        set: { betaPreferences.setEnabled($0, for: feature) }
                    ))
                    .accessibilityIdentifier("betaFeature." + feature.rawValue)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var workbenchSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading(studioText("菜单栏"))
            menuBarSection
            heading(studioText("快操作与快捷键"))
            quickActionsSection
            shortcutsSection
            logSection
        }
    }

    private var logSection: some View {
        Form {
            Section(studioText("日志")) {
                Picker(studioText("Pod 日志级别颜色"), selection: Binding(get: { model.podLogColor }, set: model.setPodLogColor)) {
                    ForEach(PodLogColorMode.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("podLogColorMode")
                VStack(alignment: .leading, spacing: 4) {
                    logPreview("TRACE", "poll complete")
                    logPreview("DEBUG", "loaded configuration")
                    logPreview("INFO", "ready to serve")
                    logPreview("WARN", "request retry scheduled")
                    logPreview("ERROR", "request timed out")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    private func logPreview(_ label: String, _ message: String) -> some View {
        let mode = model.podLogColor
        let color = PodLogLevel(token: label)?.textColor(in: scheme, mode: mode) ?? .labelColor
        let token = Text(verbatim: label + " ").foregroundColor(Color(nsColor: color))
        let body = Text(verbatim: message).foregroundColor(Color(nsColor: mode == .message ? color : .labelColor))
        return Text("\(token)\(body)").font(.body.monospaced())
    }

    private var shortcutsSection: some View {
        Form {
            Section {
                LabeledContent(studioText("查找资源")) {
                    Text(shortcutRecorder == nil ? model.desktopSearchShortcut.title : studioText("请按下组合键…"))
                        .monospaced()
                        .accessibilityIdentifier("desktopSearchShortcut")
                }
                ViewThatFits(in: .horizontal) {
                    HStack {
                        shortcutActions
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) {
                        shortcutActions
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let shortcutIssue {
                    StudioStatusLabel(StudioStatus(title: shortcutIssue, severity: .attention))
                }
            } footer: {
                Text(studioText("在工作台中，⌘K 打开「查找资源」。可录制包含 ⌘ 或 ⌃ 的其他组合键。终端输入时，⌃ 组合键优先发给终端。"))
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: stopRecordingSearchShortcut)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if (notification.object as? NSWindow)?.windowController is StudioSettingsWindowController {
                stopRecordingSearchShortcut()
            }
        }
    }

    @ViewBuilder private var shortcutActions: some View {
        if shortcutRecorder == nil {
            Button(studioText("录制快捷键…"), action: recordSearchShortcut)
                .accessibilityIdentifier("recordDesktopSearchShortcut")
        } else {
            Button(studioText("取消"), action: stopRecordingSearchShortcut)
        }
        Button(studioText("关闭额外快捷键")) { saveSearchShortcut(.disabled) }
            .disabled(model.desktopSearchShortcut == .disabled && shortcutRecorder == nil)
            .accessibilityIdentifier("disableDesktopSearchShortcut")
        Button(studioText("恢复默认")) { saveSearchShortcut(.doubleShift) }
            .disabled(model.desktopSearchShortcut == .doubleShift && shortcutRecorder == nil)
            .accessibilityIdentifier("resetDesktopSearchShortcut")
    }

    private func recordSearchShortcut() {
        guard shortcutRecorder == nil, let window = NSApp.keyWindow else { return }
        shortcutIssue = nil
        shortcutRecorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, window.isKeyWindow, event.window == nil || event.window === window else { return event }
            guard !event.isARepeat else { return nil }
            if event.keyCode == 53 && event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers).isEmpty {
                stopRecordingSearchShortcut()
            } else if let key = DesktopSearchShortcut.Key(event: event) {
                let batchShortcut = event.charactersIgnoringModifiers?.lowercased() == "a"
                    && event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers) == [.command, .shift]
                if batchShortcut || NSApp.mainMenu.map({ key.conflicts(with: $0) }) == true {
                    shortcutIssue = studioText("此组合键已被占用，请换一个。")
                } else {
                    saveSearchShortcut(.key(key))
                }
            } else {
                shortcutIssue = studioText("请使用包含 ⌘ 或 ⌃ 的组合键。")
            }
            return nil
        }
    }

    private func saveSearchShortcut(_ shortcut: DesktopSearchShortcut) {
        if model.setDesktopSearchShortcut(shortcut) { stopRecordingSearchShortcut() }
    }

    private func stopRecordingSearchShortcut() {
        if let shortcutRecorder { NSEvent.removeMonitor(shortcutRecorder) }
        shortcutRecorder = nil
        shortcutIssue = nil
    }

    private var menuBarSection: some View {
        PanelCard {
            HStack(spacing: 9) {
                Text(studioText("菜单栏预览"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.muted)
                    .fixedSize()
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(nsImage: DeckBrand.statusIcon)
                        .renderingMode(.template)
                        .accessibilityHidden(true)
                    if !model.menuBarPresentation.title.isEmpty {
                        Text(model.menuBarPresentation.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .contentTransition(reduceMotion ? .identity : .opacity)
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(palette.well, in: Capsule())
                .help(model.menuBarPresentation.details)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.menuBarPresentation.details)
                .animation(PanelMotion.feedback(reduceMotion), value: model.menuBarPresentation.title)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            rule

            ForEach(MenuBarField.allCases) { field in
                HStack {
                    Text(field.label)
                        .font(.system(size: 12))
                        .accessibilityHidden(true)
                    Spacer()
                    Toggle(field.label, isOn: Binding(
                        get: { model.menuBarSettings.fields.contains(field) },
                        set: { model.showMenuBarField(field, $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .focused($focusedMenuBarField, equals: field)
                    .accessibilityIdentifier("statusField.\(field.rawValue)")
                }
                .id(field)
                .padding(.horizontal, 11)
                .frame(height: 34)
                if field != MenuBarField.allCases.last { rule }
            }
        }
    }

    private var quickActionsSection: some View {
        let layout = model.quickActions
        let groupCount = layout.groups.count
        let actionCount = layout.groups.reduce(0) { $0 + $1.items.count }
        let groups = groupCount == 1 ? studioText("1 个分组") : studioText("\(groupCount) 个分组")
        let actions = actionCount == 1 ? studioText("1 个操作") : studioText("\(actionCount) 个操作")
        let columns = layout.columns == 1 ? studioText("单列") : studioText("双列")

        return PanelCard {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(studioText("当前布局"))
                        .font(.system(size: 12, weight: .medium))
                    Text(studioText("\(groups) · \(actions) · \(columns)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settingsQuickLayoutSummary")
                }
                Spacer(minLength: 0)
                Button(studioText("编辑布局…"), action: editQuickActions)
                    .fixedSize()
                    .accessibilityIdentifier("settingsEditQuickLayout")
            }
            .padding(11)
        }
    }

    private var toolPathsChanged: Bool {
        kubectlPath.trimmed != model.preferences.kubectlExecutable || kubeconfigPathsChanged
    }

    private var savedKubeconfigPaths: [String] {
        Toolchain.kubeconfigPaths(model.preferences.kubeconfig)
    }

    private var draftKubeconfigPaths: [String] {
        kubeconfigEntries.flatMap { Toolchain.kubeconfigPaths($0.path) }
    }

    private var kubeconfigPathsChanged: Bool {
        draftKubeconfigPaths != savedKubeconfigPaths
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelCard {
                VStack(alignment: .leading, spacing: 9) {
                    pathRow(.kubectl, value: $kubectlPath, saved: model.preferences.kubectlExecutable,
                            placeholder: model.tools.kubectl ?? studioText("自动检测"), status: executableStatus(model.tools.kubectl))
                    Divider()
                    kubeconfigEditor
                }
                .padding(11)
            }
            HStack(spacing: 8) {
                if model.refreshing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(studioText("正在重新检测"))
                } else if pathsSaved {
                    StudioStatusLabel(StudioStatus(title: studioText("路径已保存"), severity: .healthy))
                        .font(.system(size: 11))
                        .transition(PanelMotion.transition(reduceMotion))
                }
                Spacer()
                if toolPathsChanged {
                    Button(studioText("保存并重新检测")) {
                        pathsSaved = model.saveToolPaths(kubectl: kubectlPath, kubeconfig: draftKubeconfigPaths.joined(separator: ":"))
                        if pathsSaved { kubeconfigEntries = savedKubeconfigPaths.map { KubeconfigEntry(path: $0) } }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("settingsSaveToolPaths")
                } else {
                    Button(studioText("重新检测")) {
                        pathsSaved = false
                        Task { await model.refresh() }
                    }
                    .accessibilityIdentifier("settingsRescanTools")
                }
            }
            .controlSize(.small)
            .disabled(model.refreshing)
            .animation(PanelMotion.feedback(reduceMotion), value: pathsSaved)
            .animation(PanelMotion.feedback(reduceMotion), value: model.refreshing)
        }
    }

    private var awsSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            PanelCard {
                Toggle(isOn: Binding(get: { model.preferences.awsSettings.isEnabled }, set: { enabled in
                    if !enabled && hasAWSChanges { confirmingAWSDisable = true }
                    else { model.setAWSIntegrationEnabled(enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        heading(studioText("启用 AWS 认证"))
                        note(studioText("开关立即生效。开启后可配置 AWS CLI 和 Profile。"))
                    }
                }
                .toggleStyle(.switch)
                .padding(12)
                .accessibilityIdentifier("settingsAWSAuthenticationEnabled")
            }
            if model.preferences.awsSettings.isEnabled {
                awsContextCard
                awsToolsCard
                HStack(spacing: 8) {
                    if hasAWSChanges { note(studioText("有未保存的修改。")) }
                    else if awsSaved { note(studioText("AWS 认证设置已保存。")) }
                    Spacer(minLength: 0)
                    if hasAWSChanges {
                        Button(studioText("还原修改"), action: resetAWSChanges)
                    }
                    Button(studioText("保存 AWS 认证")) { saveAWSChanges() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!hasAWSChanges || !validAWSPath)
                        .accessibilityIdentifier("settingsSaveAWSIntegration")
                }
                .controlSize(.small)
                Divider()
            }
        }
        .alert(studioText("保存 AWS 认证修改？"), isPresented: Binding(get: {
            awsDeparture != nil
        }, set: { if !$0 { confirmingAWSDisable = false; navigation.pendingDeparture = nil } }), presenting: awsDeparture) { departure in
            Button(studioText("保存")) { finishAWSDeparture(departure, save: true) }.disabled(!validAWSPath)
            Button(studioText("放弃修改"), role: .destructive) { finishAWSDeparture(departure, save: false) }
            Button(studioText("继续编辑"), role: .cancel) {}
        } message: { _ in
            Text(studioText("有未保存的修改。"))
        }
    }

    private var awsDeparture: AWSDeparture? {
        if confirmingAWSDisable { return .disable }
        return navigation.pendingDeparture.map(AWSDeparture.navigate)
    }

    private var hasAWSChanges: Bool {
        let settings = model.preferences.awsSettings
        return awsPath.trimmed != settings.executable || awsDefaultProfile.trimmed != (settings.defaultProfile ?? "")
            || !awsContextChanges.isEmpty
    }

    private var validAWSPath: Bool { awsPath.trimmed.isEmpty || Toolchain.expand(awsPath).hasPrefix("/") }

    private func resetAWSChanges() {
        awsPath = model.preferences.awsSettings.executable
        awsDefaultProfile = model.preferences.awsSettings.defaultProfile ?? ""
        awsContextChanges = [:]
        manualAWSProfileSelection = nil
        awsSaved = false
    }

    @discardableResult private func saveAWSChanges() -> Bool {
        guard validAWSPath, model.saveAWSIntegration(executable: awsPath, defaultProfile: awsDefaultProfile,
                                       contextChanges: awsContextChanges) else { return false }
        resetAWSChanges()
        awsSaved = true
        return true
    }

    private func finishAWSDeparture(_ departure: AWSDeparture, save: Bool) {
        confirmingAWSDisable = false
        navigation.pendingDeparture = nil
        if save {
            guard saveAWSChanges() else { return }
        } else { resetAWSChanges() }
        switch departure {
        case .disable: model.setAWSIntegrationEnabled(false)
        case .navigate(let destination): navigation.confirmDeparture(to: destination)
        }
    }

    private var awsToolsCard: some View {
        let settings = model.preferences.awsSettings
        return PanelCard {
            VStack(alignment: .leading, spacing: 10) {
                heading(studioText("AWS CLI 与默认凭据"))
                pathRow(.aws, value: $awsPath, saved: settings.executable,
                        placeholder: model.awsExecutable ?? studioText("自动检测"), status: executableStatus(model.awsExecutable))
                if !validAWSPath { note(studioText("请输入绝对路径，或留空以自动检测。")) }
                Divider()
                heading(studioText("AWS 默认 Profile"))
                HStack {
                    TextField(studioText("AWS 默认 Profile"), text: $awsDefaultProfile,
                              prompt: Text(studioText("本机凭据链")))
                        .accessibilityIdentifier("settingsAWSDefaultProfile")
                    Menu(studioText("已发现的 Profile")) {
                        Button(studioText("本机凭据链")) { awsDefaultProfile = "" }
                        ForEach(model.profiles, id: \.self) { profile in
                            Button(profile) { awsDefaultProfile = profile }
                        }
                    }
                }
                note(studioText("此默认值仅用于选择继承的 Context。留空时使用本机凭据链。"))
                if let issue = model.awsProfilesIssue { note(issue) }
                HStack {
                    Button(studioText("刷新 AWS Profile")) { Task { await model.refreshAWSProfiles() } }
                        .disabled(model.loadingAWSProfiles || model.awsExecutable == nil)
                    if model.loadingAWSProfiles { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
            }
            .padding(11)
        }
    }

    private var selectedAWSContext: KubernetesContext? {
        model.contexts.first { $0.name == navigation.awsContextName }
            ?? model.activeContext.flatMap { model.awsAuthentication(for: $0) == nil ? nil : $0 }
            ?? model.contexts.first { model.awsAuthentication(for: $0) != nil }
            ?? model.activeContext ?? model.contexts.first
    }

    private var awsContextCard: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    heading(studioText("Context 认证"))
                    Spacer(minLength: 0)
                    if let context = selectedAWSContext {
                        Button(studioText("查看环境")) { navigation.request(.environment(model.contextScope(for: context))) }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("settingsAWSEnvironment")
                    }
                }
                if let context = selectedAWSContext {
                    Picker("Context", selection: Binding(get: { context.name }, set: { navigation.awsContextName = $0 })) {
                        ForEach(model.contexts) { value in Text(value.name).tag(value.name) }
                    }
                    .accessibilityIdentifier("settingsAWSContext")
                    awsContextDetails(context)
                        .id(model.contextScope(for: context))
                        .onAppear { manualAWSProfileSelection = nil }
                } else {
                    note(studioText("先在集群连接中加载 kubeconfig。"))
                }
            }
            .padding(11)
        }
    }

    @ViewBuilder private func awsContextDetails(_ context: KubernetesContext) -> some View {
        let scope = model.contextScope(for: context)
        let settings = awsContextChanges[scope] ?? model.awsContextSettings(for: context)
        let plugin = model.config.credentialPlugin(for: context)
        if AWSIntegration.automaticallyDetected(plugin) {
            LabeledContent(studioText("凭据插件"), value: "aws eks get-token")
        } else {
            Toggle(studioText("对此 Context 启用 AWS 认证集成"), isOn: Binding(get: { settings.explicitlyEnabled }, set: { enabled in
                var next = settings
                next.explicitlyEnabled = enabled
                stageAWSContext(next, in: scope)
            }))
            .accessibilityIdentifier("settingsAWSContextOverride")
            note(studioText("适用于 kubeconfig 通过自定义凭据脚本使用 AWS 的 Context。"))
        }
        let saved = model.awsAuthentication(for: context)
        let proposed = proposedAWSAuthentication(for: context, scope: scope, settings: settings)
        if saved != nil || proposed != nil {
            LabeledContent(studioText("当前生效的 Profile"), value: saved?.label ?? studioText("未启用"))
            if proposed?.label != saved?.label {
                LabeledContent(studioText("待保存"), value: proposed?.label ?? studioText("未启用"))
            }
        }
        if let authentication = proposed {
            LabeledContent(studioText("Profile 来源"), value: authentication.profileSource)
            if authentication.pinnedProfile == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Menu(studioText("更改 Profile")) {
                        ForEach(authentication.profileOptions(discovered: model.profiles)) { option in
                            Button {
                                stageAWSProfile(option.id, in: scope, settings: settings)
                                manualAWSProfileSelection = nil
                            } label: {
                                if option.id == authentication.selection { Label(option.title, systemImage: "checkmark") }
                                else { Text(option.title) }
                            }
                        }
                        Divider()
                        Button(studioText("手动输入 Profile…")) {
                            if case .named(let profile) = settings.profile { awsContextProfile = profile }
                            else { awsContextProfile = "" }
                            manualAWSProfileSelection = settings.profile
                        }
                    }
                    .accessibilityIdentifier("settingsAWSContextProfile")
                    if let previousSelection = manualAWSProfileSelection {
                        TextField(studioText("手动输入 Profile…"), text: Binding(get: { awsContextProfile }, set: { value in
                            awsContextProfile = value
                            let name = value.trimmed
                            stageAWSProfile(name.isEmpty ? previousSelection : .named(name), in: scope, settings: settings)
                        }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("settingsAWSManualProfile")
                    }
                }
            }
        }
        if saved != nil, let command = model.awsLoginCommand(for: context) {
            Button {
                model.copy(command)
                model.openTerminal()
            } label: {
                Label(studioText("复制 SSO 登录命令并打开终端"), systemImage: "terminal")
            }
            .accessibilityIdentifier("settingsAWSLogin")
            if let issue = model.terminalIssue { note(issue) }
        }
    }

    private func proposedAWSAuthentication(for context: KubernetesContext, scope: DesktopContextKey,
                                           settings: AWSPreferences.ContextSettings) -> AWSContextAuthentication? {
        var preferences = model.preferences.awsSettings
        preferences.configure(settings, in: scope)
        preferences.defaultProfile = awsDefaultProfile.trimmed.isEmpty ? nil : awsDefaultProfile.trimmed
        return AWSIntegration.authentication(for: context, config: model.config,
                                             preferences: preferences, inherited: model.tools.environment)
    }

    private func stageAWSContext(_ settings: AWSPreferences.ContextSettings, in scope: DesktopContextKey) {
        awsContextChanges[scope] = settings == model.preferences.awsSettings.settings(in: scope) ? nil : settings
    }

    private func stageAWSProfile(_ selection: AWSPreferences.ProfileSelection, in scope: DesktopContextKey,
                                 settings: AWSPreferences.ContextSettings) {
        var next = settings
        next.profile = selection
        stageAWSContext(next, in: scope)
    }

    private var kubeconfigEditor: some View {
        let label = "kubeconfig"
        let status = toolPathStatus(kubeconfigStatus, changed: kubeconfigPathsChanged)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 12, weight: .semibold))
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                StudioStatusLabel(status)
                    .font(.system(size: 11))
                    .accessibilityLabel(label + ", " + status.title)
                    .accessibilityIdentifier("settingsToolStatus.kubeconfig")
                Button {
                    chooseKubeconfigFiles { urls in
                        appendKubeconfigPaths(urls.map(\.path))
                    }
                } label: {
                    Label(studioText("添加文件…"), systemImage: "folder.badge.plus")
                }
                .controlSize(.small)
                .accessibilityIdentifier("settingsAddKubeconfigFiles")
            }

            VStack(spacing: 8) {
                ForEach($kubeconfigEntries) { entry in
                    kubeconfigRow(entry)
                }
            }
            .coordinateSpace(name: Self.kubeconfigDragSpace)

            HStack(spacing: 12) {
                Button {
                    includeInheritedKubeconfigPaths()
                    let entry = KubeconfigEntry(path: "")
                    kubeconfigEntries.append(entry)
                    focusedKubeconfigEntry = entry.id
                } label: {
                    Label(studioText("添加路径"), systemImage: "plus")
                }
                .accessibilityIdentifier("settingsAddKubeconfigPath")
                Button {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        appendKubeconfigPaths(Toolchain.kubeconfigPaths(text))
                    }
                } label: {
                    Label(studioText("粘贴路径"), systemImage: "clipboard")
                }
                .accessibilityIdentifier("settingsPasteKubeconfigPaths")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)

            if !model.refreshing, !kubeconfigPathsChanged, model.tools.kubectl != nil, let issue = model.kubeconfigIssue {
                note(String(issue.prefix(350))).textSelection(.enabled)
            }
            note(studioText("按列表顺序加载。列表为空时使用 KUBECONFIG 或默认路径。"))
            note(studioText("请仅添加可信的 kubeconfig。凭据插件可以执行本机命令。"))
            if !toolPathsChanged && !model.pendingKubeconfigTrust.isEmpty {
                ForEach(model.pendingKubeconfigTrust) { request in
                    HStack {
                        Label { Text(verbatim: request.context) } icon: { Image(systemName: "lock.shield") }
                            .lineLimit(2)
                        Spacer()
                        Button(studioText("核对并信任…")) { reviewedKubeconfigTrust = request }
                            .disabled(model.refreshing)
                            .accessibilityIdentifier("settingsReviewKubeconfigTrust")
                    }
                    .controlSize(.small)
                }
            }
            Button(studioText("管理环境…")) {
                navigation.request(.environment(nil))
            }
            .controlSize(.small)
            .accessibilityIdentifier("settingsManageEnvironments")
        }
    }

    private func kubeconfigTrustReview(_ request: KubeconfigTrustRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(studioText("信任此 kubeconfig 配置？")).font(.headline)
            Text(verbatim: request.context).font(.callout.monospaced()).textSelection(.enabled)
            Text(studioText("仅在你信任以下配置来源时允许连接。"))
                .font(.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(request.sources, id: \.self) { source in
                        Text(verbatim: source).font(.callout.monospaced()).textSelection(.enabled)
                    }
                    if let executable = request.executable {
                        LabeledContent(studioText("凭据命令")) {
                            Text(verbatim: executable).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                    if request.usesLocalFiles { Text(studioText("此配置引用本机证书、密钥或令牌文件。")) }
                    if request.usesAuthProvider { Text(studioText("此配置使用额外的身份验证提供程序。")) }
                    if request.overridesTransport { Text(studioText("此配置使用代理或更改 TLS 安全设置。")) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.callout)
            }
            .frame(maxHeight: 210)
            HStack {
                Spacer()
                Button(studioText("取消")) { reviewedKubeconfigTrust = nil }
                    .keyboardShortcut(.cancelAction)
                Button(studioText("信任并允许连接")) {
                    reviewedKubeconfigTrust = nil
                    Task { await model.approveKubeconfigTrust(request) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("settingsApproveKubeconfigTrust")
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func kubeconfigRow(_ entry: Binding<KubeconfigEntry>) -> some View {
        let id = entry.wrappedValue.id
        let path = entry.wrappedValue.path
        let label = path.trimmed.isEmpty ? studioText("kubeconfig 路径") : path
        let insertingAtEnd = kubeconfigInsertionIndex == kubeconfigEntries.count

        return HStack(spacing: 3) {
            kubeconfigDragHandle(id, label: label)
            TextField(studioText("kubeconfig 路径"), text: entry.path, prompt: Text("~/.kube/config"))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .focused($focusedKubeconfigEntry, equals: id)
                .help(label)
                .accessibilityIdentifier("settingsToolPath.kubeconfig")
                .padding(.trailing, 4)
            Button {
                kubeconfigEntries.removeAll { $0.id == id }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(studioText("移除"))
            .accessibilityLabel(studioText("移除 \(label)"))
            .accessibilityIdentifier("settingsKubeconfigRemove")
        }
        .overlay(alignment: insertingAtEnd ? .bottom : .top) {
            if let index = kubeconfigInsertionIndex, (0...kubeconfigEntries.count).contains(index),
               id == (insertingAtEnd ? kubeconfigEntries.last?.id : kubeconfigEntries[index].id) {
                Capsule().fill(Color.accentColor).frame(height: 2)
                    .offset(y: insertingAtEnd ? 4 : -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.kubeconfigDragSpace)) } action: {
            kubeconfigRowFrames[id] = $0
        }
        .onDisappear { kubeconfigRowFrames[id] = nil }
        .id(id)
    }

    private func kubeconfigDragHandle(_ id: UUID, label: String) -> some View {
        let title = studioText("拖动以排序")
        let canReorder = kubeconfigEntries.count > 1
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.muted)
            .opacity(canReorder ? 1 : 0.4)
            .frame(width: 21, height: 24)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.kubeconfigDragSpace))
                .updating($kubeconfigInsertionIndex) { drag, index, _ in
                    index = kubeconfigInsertionIndex(for: id, at: drag.location)
                }
                .onEnded { drag in
                    if let destination = kubeconfigInsertionIndex(for: id, at: drag.location),
                       let source = kubeconfigEntries.firstIndex(where: { $0.id == id }) {
                        withAnimation(PanelMotion.feedback(reduceMotion)) {
                            kubeconfigEntries.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
                        }
                    }
                }, including: canReorder ? .all : .none)
            .contextMenu {
                Button(studioText("上移")) { moveKubeconfigEntry(id, by: -1) }
                    .disabled(id == kubeconfigEntries.first?.id)
                Button(studioText("下移")) { moveKubeconfigEntry(id, by: 1) }
                    .disabled(id == kubeconfigEntries.last?.id)
            }
            .accessibilityLabel(studioText("拖动 \(label) 以排序"))
            .accessibilityAction(named: Text(studioText("上移"))) { moveKubeconfigEntry(id, by: -1) }
            .accessibilityAction(named: Text(studioText("下移"))) { moveKubeconfigEntry(id, by: 1) }
            .accessibilityIdentifier("settingsKubeconfigDragHandle")
            .help(title)
    }

    private func kubeconfigInsertionIndex(for id: UUID, at point: CGPoint) -> Int? {
        guard let source = kubeconfigEntries.firstIndex(where: { $0.id == id }),
              let first = kubeconfigEntries.first.flatMap({ kubeconfigRowFrames[$0.id] }),
              let last = kubeconfigEntries.last.flatMap({ kubeconfigRowFrames[$0.id] }),
              first.union(last).insetBy(dx: -4, dy: -4).contains(point) else { return nil }

        let insertion = kubeconfigEntries.firstIndex {
            kubeconfigRowFrames[$0.id].map { point.y < $0.midY } ?? false
        } ?? kubeconfigEntries.count
        return insertion == source || insertion == source + 1 ? nil : insertion
    }

    private func appendKubeconfigPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        includeInheritedKubeconfigPaths()
        var seen = Set(draftKubeconfigPaths.map(Toolchain.expand))
        let added = paths.filter { seen.insert(Toolchain.expand($0)).inserted }
        kubeconfigEntries.append(contentsOf: added.map { KubeconfigEntry(path: $0) })
    }

    private func includeInheritedKubeconfigPaths() {
        guard savedKubeconfigPaths.isEmpty, kubeconfigEntries.isEmpty else { return }
        let paths = model.tools.kubeconfig.map(Toolchain.kubeconfigPaths)
            ?? [EnvironmentFiles.defaultKubeconfig].filter { FileManager.default.fileExists(atPath: $0) }
        kubeconfigEntries = paths.map { KubeconfigEntry(path: $0) }
    }

    private func moveKubeconfigEntry(_ id: UUID, by offset: Int) {
        guard let index = kubeconfigEntries.firstIndex(where: { $0.id == id }),
              kubeconfigEntries.indices.contains(index + offset) else { return }
        kubeconfigEntries.swapAt(index, index + offset)
    }

    private func executableStatus(_ path: String?) -> StudioStatus {
        if path != nil {
            return StudioStatus(title: studioText("已找到"), severity: .healthy)
        }
        return StudioStatus(title: studioText("未找到"), severity: .attention)
    }

    private var kubeconfigStatus: StudioStatus {
        if model.tools.kubectl == nil {
            return StudioStatus(title: studioText("需要 kubectl"), severity: .attention)
        }
        if model.kubeconfigIssue != nil {
            return StudioStatus(title: studioText("读取失败"), severity: .attention)
        }
        if !model.pendingKubeconfigTrust.isEmpty {
            return StudioStatus(title: studioText("需要确认 kubeconfig 信任"), severity: .attention)
        }
        let count = model.contexts.count
        return StudioStatus(title: studioText("\(count) 个 Context"), severity: count == 0 ? .neutral : .healthy)
    }

    private var terminalSection: some View {
        VStack(spacing: 11) {
            PanelCard {
                VStack(alignment: .leading, spacing: 7) {
                    Picker(studioText("打开外部终端"), selection: Binding(get: { model.terminalPreference }, set: model.selectTerminal)) {
                        ForEach(TerminalPreference.allCases) { terminal in
                            Text(terminal.title).tag(terminal).disabled(terminal == .iTerm && model.iTermURL == nil)
                        }
                    }
                    .controlSize(.small)
                    if model.iTermURL == nil { note(studioText("找不到 iTerm2 时会打开系统 Terminal。")) }
                    note(studioText("命令会先复制，打开终端后可检查并粘贴执行。"))
                }
                .padding(12)
            }
            zshSection
        }
    }

    private var zshSection: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 9) {
                heading(studioText("zsh 自动加载"))
                note(studioText("在 zsh 中执行一次设置命令。之后新开的终端会加载所选 Kubernetes 环境及该 Context 的认证设置。"))
                Button {
                    model.copy(model.files.installCommand)
                    copied = true
                } label: {
                    Label(copied ? studioText("已复制设置命令") : studioText("复制设置命令"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(reduceMotion ? .identity : .opacity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                note(studioText("需要停用时，从 .zshrc 中删除 \(DeckBrand.name) 的 source 行。"))
            }
            .animation(PanelMotion.feedback(reduceMotion), value: copied)
            .padding(12)
        }
    }

    private var rule: some View {
        Divider().overlay(palette.border).padding(.horizontal, 11)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func pathRow(_ tool: ToolPath, value: Binding<String>, saved: String, placeholder: String,
                         status: StudioStatus) -> some View {
        let label = tool.rawValue
        let rowStatus = toolPathStatus(status, changed: value.wrappedValue.trimmed != saved)
        return HStack(spacing: 8) {
            Text(label).font(.system(size: 12, weight: .semibold))
                .frame(width: 72, alignment: .leading)
                .accessibilityHidden(true)
            TextField(label, text: value, prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .focused($focusedToolPath, equals: tool)
                .accessibilityIdentifier("settingsToolPath.\(tool)")
                .help(value.wrappedValue.isEmpty ? placeholder : value.wrappedValue)
            Button {
                chooseFile { value.wrappedValue = $0.path }
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.muted)
                    .frame(width: 29, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .accessibilityLabel(studioText("选取 \(label)"))
            .help(studioText("选取 \(label)"))
            StudioStatusLabel(rowStatus)
                .font(.system(size: 11))
                .frame(width: 108, alignment: .leading)
                .accessibilityLabel(label + ", " + rowStatus.title)
                .accessibilityIdentifier("settingsToolStatus.\(tool)")
        }
        .id(tool)
    }

    private func toolPathStatus(_ status: StudioStatus, changed: Bool) -> StudioStatus {
        if changed { return .init(title: studioText("待保存"), severity: .neutral) }
        if model.refreshing { return .init(title: studioText("正在重新检测"), severity: .neutral) }
        return status
    }

}

private struct RefreshIntervalControl: View {
    let source: DesktopRefreshIntervals.Source
    let seconds: Int
    let save: (Int) -> Void

    @State private var secondsDraft: String?
    @FocusState private var editingSeconds: Bool
    @GestureState private var draggedSeconds: Int?

    private let thumbWidth: CGFloat = 24
    private var identifier: String { "desktopRefreshInterval." + source.rawValue }
    private var preview: Int { draggedSeconds ?? seconds }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(source.title)
                Text(studioText("\(source.range.lowerBound)–\(source.range.upperBound) 秒"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 174, alignment: .leading)

            slider

            HStack(spacing: 6) {
                TextField(studioText("\(source.title)（秒）"), text: Binding(
                    get: { draggedSeconds.map(String.init) ?? secondsDraft ?? String(seconds) },
                    set: { secondsDraft = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 46)
                .focused($editingSeconds)
                .onSubmit { submitSeconds() }
                .onChange(of: editingSeconds) { _, editing in
                    if !editing { submitSeconds() }
                }
                .accessibilityIdentifier(identifier + ".seconds")
                Text(studioText("秒"))
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var slider: some View {
        GeometryReader { geometry in
            let inset = thumbWidth / 2
            let travel = max(1, geometry.size.width - thumbWidth)
            let filledWidth = progress(for: preview) * travel

            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                    .frame(height: 4)
                    .padding(.horizontal, inset)
                Capsule().fill(Color.accentColor)
                    .frame(width: filledWidth, height: 4)
                    .offset(x: inset)
                Color.clear
                    .frame(width: thumbWidth, height: 16)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 7.5))
                    .offset(x: filledWidth)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($draggedSeconds) { drag, value, _ in
                    value = seconds(at: drag, travel: travel)
                }
                .onEnded { drag in commit(seconds(at: drag, travel: travel)) })
        }
        .frame(minWidth: 52, idealWidth: 160, maxWidth: .infinity)
        .frame(height: 28)
        .focusable()
        .onMoveCommand { direction in
            switch direction {
            case .left, .down: commit(seconds - 1)
            case .right, .up: commit(seconds + 1)
            default: break
            }
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(preview) }, set: { commit(Int($0.rounded())) }),
                   in: Double(source.range.lowerBound)...Double(source.range.upperBound), step: 1) {
                Text(source.title)
            }
            .accessibilityValue(Text(studioText("\(preview) 秒")))
            .accessibilityIdentifier(identifier)
        }
    }

    private func progress(for value: Int) -> CGFloat {
        CGFloat(value - source.range.lowerBound) / CGFloat(source.range.upperBound - source.range.lowerBound)
    }

    private func seconds(at drag: DragGesture.Value, travel: CGFloat) -> Int {
        let inset = thumbWidth / 2
        let startOffset = drag.startLocation.x - (inset + progress(for: seconds) * travel)
        let grabOffset = abs(startOffset) <= inset ? startOffset : 0
        let fraction = min(1, max(0, (drag.location.x - inset - grabOffset) / travel))
        let span = source.range.upperBound - source.range.lowerBound
        return source.range.lowerBound + Int((fraction * CGFloat(span)).rounded())
    }

    private func submitSeconds() {
        if let secondsDraft, let value = Int(secondsDraft.trimmed) { commit(value) }
        secondsDraft = nil
    }

    private func commit(_ value: Int) {
        let bounded = source.bounded(value)
        if bounded != seconds { save(bounded) }
    }
}
