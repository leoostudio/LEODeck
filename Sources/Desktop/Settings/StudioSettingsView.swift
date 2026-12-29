import AppKit
import SwiftUI

struct StudioSettingsView: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @ObservedObject var updates: StudioUpdateController
    @ObservedObject var betaPreferences: DesktopBetaPreferences
    let projects: ProjectWindows?
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let chooseKubeconfigFiles: (@escaping ([URL]) -> Void) -> Void
    let editQuickActions: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(StudioLanguage.defaultsKey) private var language = StudioLanguage.system
    @FocusState private var focusedMenuBarField: MenuBarField?
    @State private var copied = false
    @State private var terminalCheck: String?
    @State private var shortcutRecorder: Any?
    @State private var shortcutIssue: String?

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        // Measure outside NavigationSplitView. Multiline sidebar labels can otherwise size
        // both columns to the entire list, placing the pinned actions outside the window.
        GeometryReader { bounds in
            splitView(height: bounds.size.height)
                .environment(\.desktopGuidanceEnabled, betaPreferences.enabled.contains(.aiAssistant))
        }
    }

    private func splitView(height: CGFloat) -> some View {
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
            .safeAreaPadding(.top, 5)
            .frame(height: height)
            .navigationSplitViewColumnWidth(min: 146, ideal: 157, max: 184)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                if navigation.section != .aiAssistant {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(navigation.section.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text(navigation.section.summary).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if navigation.section == .aiAssistant {
                    StudioAISettingsView(workbench: model, betaPreferences: betaPreferences)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else if navigation.section == .environment {
                    StudioEnvironmentSettings(model: model, navigation: navigation)
                        .frame(maxWidth: 940)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if navigation.section == .monitoring {
                    MonitoringSettingsView(health: model.health)
                        .frame(maxWidth: 680)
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
            .padding(.horizontal, navigation.section == .aiAssistant ? 0 : 18)
            .padding(.vertical, 12)
            .safeAreaPadding(.top, 5)
            .frame(height: height)
        }
    }

    @ViewBuilder private func sidebarLabel(_ section: StudioSettingsSection) -> some View {
        Label {
            Text(section.title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: section.icon)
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
        case .tools, .aws:
            StudioConnectionSettings(model: model, navigation: navigation, chooseFile: chooseFile,
                                     chooseKubeconfigFiles: chooseKubeconfigFiles, scroll: scroll)
        case .terminal: terminalSection
        case .refresh: refreshSection
        case .beta: betaSection
        case .environment, .monitoring, .aiAssistant: EmptyView()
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
                .help(studioText("外观仅影响应用界面，不会改变工作台的当前环境和会话。"))
            }
            Section(studioText("更新")) {
                Toggle(studioText("每天自动检查更新"), isOn: $updates.automaticallyChecks)
                    .accessibilityIdentifier("automaticUpdateChecks")
                Toggle(studioText("检查更新时包含测试版"), isOn: $updates.includesPrereleases)
                    .accessibilityIdentifier("includePrereleaseUpdates")
                    .help(studioText("启用后检查更新时也会查找测试版。更改此项不会立即安装更新。"))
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
                let intervals = model.preferences.desktopRefreshIntervals ?? .init()
                DesktopLocalGuide(label: studioText("查看刷新策略"), lines: [
                    studioText("列表轮询 \(intervals[.resourceList]) 秒 · Watch 重连 \(intervals[.watchReconnect]) 秒"),
                    studioText("先确认自动刷新、最后更新时间和中断原因。频繁重连时先核对连接与权限。")
                ] + refreshEvidence)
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

    private var refreshEvidence: [String] {
        guard betaPreferences.enabled.contains(.aiAssistant),
              let workspace = NSApp.orderedWindows.compactMap({ ($0.windowController as? DesktopWindowController)?.workspace })
                .first(where: { $0.hasResourceBrowser && $0.connection != nil }) else { return [] }
        let scope = [workspace.contextName ?? "—", workspace.namespace.title, workspace.kind.title].joined(separator: " / ")
        let state = !workspace.autoRefresh ? studioText("手动更新") :
            workspace.watching ? studioText("实时更新") : workspace.hasWatchCheckpoint ? studioText("正在连接实时更新…") : studioText("定时刷新")
        var lines = [scope + " · " + state]
        if workspace.inventoryAccess.authenticationIssue != nil { lines.append(studioText("身份验证失败")) }
        else if workspace.resourceListAccessDenied { lines.append(studioText("权限不足")) }
        else if workspace.listError != nil { lines.append(studioText("读取失败")) }
        else if workspace.watchIsDisconnected() { lines.append(studioText("连接已中断")) }
        if let date = workspace.watchLastSuccess { lines.append("Watch · " + studioText("更新于 ") + date.formatted()) }
        else if let date = workspace.updatedAt, workspace.listError == nil { lines.append(studioText("更新于 ") + date.formatted()) }
        if workspace.watchSubscriptions > 0 {
            lines.append(studioText("当前列表已重新订阅 Watch \(workspace.watchSubscriptions - 1) 次，包含正常续订。"))
        }
        return lines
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
                        set: { enabled in
                            if feature == .projects, !enabled, projects?.closeAll() == false { return }
                            betaPreferences.setEnabled(enabled, for: feature)
                        }
                    ))
                    .accessibilityIdentifier("betaFeature." + feature.rawValue)
                    if feature == .projects, !betaPreferences.enabled.contains(.projects) {
                        Text(studioText("打开本地 YAML 目录，使用表单编辑或预览 Kustomize。"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if betaPreferences.enabled.contains(.projects), let projects {
                Section(studioText("项目工作台")) {
                    ProjectOpenControls(projects: projects)
                    Text(studioText("编辑本地 YAML，预览并导出 Kustomize 清单。每个项目独立关联 Context，无需访问集群。"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var workbenchSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading(studioText("菜单栏"))
            menuBarSection
            heading(studioText("固定操作与快捷键"))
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
                DesktopLocalGuide(label: studioText("估算日志读取量"), lines: [
                    studioText("默认每个容器最近 200 行。若有 10 个容器，初次最多约 2000 行，后续实时输出另计。"),
                    studioText("按时间读取时，行数随日志频率变化。扩大时间范围或选择全部容器会增加读取量。"),
                    studioText("组日志实时跟随上限为 \(DesktopGroupLogCollector.liveLimit) 个 Pod。")
                ])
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
                    DesktopLocalGuide(label: studioText("查看冲突配置"), lines: [
                        shortcutIssue, studioText("当前生效") + " · " + model.desktopSearchShortcut.title
                    ])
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
        let presentation = model.menuBarPresentation
        return PanelCard {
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
                    if let color = presentation.markerColor {
                        Circle().fill(color.foreground).frame(width: 7, height: 7)
                    }
                    if !presentation.title.isEmpty {
                        Text(presentation.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .contentTransition(reduceMotion ? .identity : .opacity)
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(palette.well, in: Capsule())
                .help(presentation.details)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(presentation.details)
                .animation(PanelMotion.feedback(reduceMotion), value: presentation)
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
                    DesktopLocalGuide(label: studioText("查看终端集成"), lines: [
                        model.terminalPreference.title,
                        terminalCheck ?? studioText("终端程序与同步脚本尚未检查。"),
                        model.isReadOnly(model.activeContext?.name) ? studioText("此 Context 已启用只读模式。")
                            : studioText("打开终端后核对实际 Context 和命名空间。"),
                        studioText("如需同步，核对下方 zsh 设置是否已在新终端生效。这里不读取 Shell 配置。")
                    ], actionTitle: studioText("本机检查"), action: checkTerminal)
                    .onChange(of: model.terminalPreference) { terminalCheck = nil }
                    if let terminalCheck, betaPreferences.enabled.contains(.aiAssistant) { note(terminalCheck) }
                    note(studioText("命令会先复制，打开终端后可检查并粘贴执行。"))
                }
                .padding(12)
            }
            zshSection
        }
    }

    private func checkTerminal() {
        let preferred = model.terminalPreference == .terminal ? nil : model.iTermURL
        let url = preferred ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let app = FileManager.default.fileExists(atPath: url.path) ? url.lastPathComponent : studioText("未找到终端程序")
        let script = FileManager.default.isReadableFile(atPath: model.files.shellScript.path)
            ? studioText("同步脚本可读，尚未验证新终端是否加载。") : studioText("同步脚本不存在或不可读。")
        terminalCheck = app + " · " + script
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
