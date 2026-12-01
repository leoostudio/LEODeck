import AppKit
import SwiftUI

enum StudioSettingsSection: String, CaseIterable, Identifiable {
    case general, menuBar, tools, shortcuts, terminal

    var id: Self { self }

    var title: String {
        switch self {
        case .general: studioText("通用")
        case .menuBar: studioText("菜单栏与快操作")
        case .shortcuts: studioText("快捷键")
        case .tools: studioText("工具与配置")
        case .terminal: studioText("终端集成")
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .menuBar: "menubar.rectangle"
        case .shortcuts: "keyboard"
        case .tools: "wrench.and.screwdriver"
        case .terminal: "terminal"
        }
    }
}

@MainActor
final class StudioSettingsNavigation: ObservableObject {
    @Published var section: StudioSettingsSection = .general
    @Published var kubectlPathFocusRequest: UUID?
}

@MainActor
final class StudioSettingsWindowController: NSWindowController, NSWindowDelegate {
    let navigation = StudioSettingsNavigation()

    init(model: WorkbenchModel, betaPreferences: DesktopBetaPreferences,
         chooseFile: @escaping (@escaping (URL) -> Void) -> Void,
         editQuickActions: @escaping () -> Void) {
        let size = NSSize(width: 748, height: 550)
        let minimum = NSSize(width: 640, height: 460)
        let frameName = "LEOStudioCompactSettingsWindow"
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.titlebarAppearsTransparent = true
        let host = NSHostingController(rootView: StudioSettingsView(
            model: model, navigation: navigation, betaPreferences: betaPreferences,
            chooseFile: chooseFile, editQuickActions: editQuickActions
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

    func windowWillClose(_ notification: Notification) { navigation.kubectlPathFocusRequest = nil }
}

struct StudioSettingsView: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @ObservedObject var betaPreferences: DesktopBetaPreferences
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let editQuickActions: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(StudioLanguage.defaultsKey) private var language = StudioLanguage.system
    @FocusState private var focusedToolPath: ToolPath?
    @State private var awsPath = ""
    @State private var kubectlPath = ""
    @State private var kubeconfigPath = ""
    @State private var pathsSaved = false
    @State private var copied = false
    @State private var shortcutRecorder: Any?
    @State private var shortcutIssue: String?

    private enum ToolPath: String {
        case aws = "AWS CLI"
        case kubectl = "kubectl"
        case kubeconfig = "Kubeconfig"
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<StudioSettingsSection?>(
                get: { navigation.section }, set: { if let value = $0 { navigation.section = value } }
            )) {
                ForEach(StudioSettingsSection.allCases) { section in
                    Label {
                        Text(section.title)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: section.icon)
                    }
                    .tag(section)
                    .accessibilityIdentifier("settingsSection." + section.rawValue)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 174, ideal: 196, max: 232)
            .safeAreaPadding(.top, 18)
        } detail: {
            VStack(alignment: .leading, spacing: 14) {
                Text(navigation.section.title)
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                ScrollViewReader { scroll in
                    ScrollView {
                        sectionContent(scroll: scroll)
                            .frame(maxWidth: 640)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let issue = model.storageIssue {
                    StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
                        .accessibilityIdentifier("settingsStorageIssue")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(20)
            .safeAreaPadding(.top, 18)
        }
        .onAppear {
            awsPath = model.preferences.awsExecutable
            kubectlPath = model.preferences.kubectlExecutable
            kubeconfigPath = model.preferences.kubeconfig
        }
        .onChange(of: awsPath) { pathsSaved = false }
        .onChange(of: kubectlPath) { pathsSaved = false }
        .onChange(of: kubeconfigPath) { pathsSaved = false }
    }

    @ViewBuilder private func sectionContent(scroll: ScrollViewProxy) -> some View {
        switch navigation.section {
        case .general: generalSection
        case .menuBar: menuBarSection
        case .tools:
            let request = navigation.kubectlPathFocusRequest
            toolsSection.task(id: request) {
                guard let request else { return }
                await Task.yield()
                guard !Task.isCancelled, navigation.kubectlPathFocusRequest == request else { return }
                scroll.scrollTo(ToolPath.kubectl)
                focusedToolPath = .kubectl
                navigation.kubectlPathFocusRequest = nil
            }
        case .terminal: terminalSection
        case .shortcuts: shortcutsSection
        }
    }

    private var generalSection: some View {
        Form {
            Picker(studioText("界面语言"), selection: $language) {
                ForEach(StudioLanguage.allCases) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("studioLanguagePicker")
            Section(studioText("Beta 功能")) {
                ForEach(DesktopBetaFeature.allCases) { feature in
                    Toggle(feature.title, isOn: Binding(
                        get: { betaPreferences.enabled.contains(feature) },
                        set: { betaPreferences.setEnabled($0, for: feature) }
                    ))
                    .accessibilityIdentifier("betaFeature." + feature.rawValue)
                }
            }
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
                LabeledContent(studioText("打开搜索")) {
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
                Text(studioText("快捷键在工作台窗口内生效。可录制包含 ⌘ 或 ⌃ 的组合键。⌘K 始终可打开搜索。"))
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
        VStack(alignment: .leading, spacing: 12) {
            heading(studioText("菜单栏"))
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
                        .accessibilityIdentifier("statusField.\(field.rawValue)")
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    if field != MenuBarField.allCases.last { rule }
                }
            }

            heading(studioText("快操作"))
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(studioText("快操作外观"), selection: Binding(get: { model.theme }, set: model.setTheme)) {
                        Text(studioText("浅色")).tag(WorkbenchTheme.light)
                        Text(studioText("深色")).tag(WorkbenchTheme.dark)
                    }
                    Divider()
                    HStack {
                        Text(studioText("快操作布局"))
                        Spacer()
                        Button(studioText("编辑完整布局…"), action: editQuickActions)
                            .accessibilityIdentifier("settingsEditQuickLayout")
                    }
                }
                .padding(11)
            }
        }
    }

    private var toolPathsChanged: Bool {
        awsPath.trimmed != model.preferences.awsExecutable
            || kubectlPath.trimmed != model.preferences.kubectlExecutable
            || kubeconfigPath.trimmed != model.preferences.kubeconfig
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelCard {
                VStack(alignment: .leading, spacing: 9) {
                    pathRow(.aws, value: $awsPath, saved: model.preferences.awsExecutable,
                            placeholder: model.tools.aws ?? studioText("自动检测"), status: executableStatus(model.tools.aws))
                    Divider()
                    pathRow(.kubectl, value: $kubectlPath, saved: model.preferences.kubectlExecutable,
                            placeholder: model.tools.kubectl ?? studioText("自动检测"), status: executableStatus(model.tools.kubectl))
                    Divider()
                    pathRow(.kubeconfig, value: $kubeconfigPath, saved: model.preferences.kubeconfig,
                            placeholder: model.tools.kubeconfig ?? "~/.kube/config", status: kubeconfigStatus)
                    if !model.refreshing, kubeconfigPath.trimmed == model.preferences.kubeconfig,
                       model.tools.kubectl != nil, let issue = model.kubeconfigIssue {
                        note(String(issue.prefix(350))).textSelection(.enabled)
                    }
                    note(studioText("多个 kubeconfig 路径以冒号分隔。更换配置会跟随新 context，并清除已记住的 namespace。"))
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
                        pathsSaved = model.saveToolPaths(aws: awsPath, kubectl: kubectlPath, kubeconfig: kubeconfigPath)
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
        let count = model.contexts.count
        return StudioStatus(title: studioText("\(count) 个 context"), severity: count == 0 ? .neutral : .healthy)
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
                note(studioText("在 zsh 中执行一次设置命令。之后新开的终端会加载所选的 AWS Profile 和 Kubernetes 环境。"))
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
        let rowStatus: StudioStatus
        if value.wrappedValue.trimmed != saved {
            rowStatus = StudioStatus(title: studioText("待保存"), severity: .neutral)
        } else if model.refreshing {
            rowStatus = StudioStatus(title: studioText("正在重新检测"), severity: .neutral)
        } else {
            rowStatus = status
        }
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

}
