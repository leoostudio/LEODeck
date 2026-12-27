import AppKit
import SwiftUI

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

struct StudioConnectionSettings: View {
    @Environment(\.desktopGuidanceEnabled) private var guidance
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let chooseKubeconfigFiles: (@escaping ([URL]) -> Void) -> Void
    let scroll: ScrollViewProxy
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedToolPath: ToolPath?
    @FocusState private var focusedConnectionButton: ConnectionFocus?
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
        Group {
            if navigation.section == .tools {
                let request = navigation.connectionFocus
                toolsSection
                    .task(id: request) {
                        guard let request else { return }
                        await Task.yield()
                        guard !Task.isCancelled, navigation.connectionFocus == request else { return }
                        if request == .kubectl {
                            scroll.scrollTo(ToolPath.kubectl)
                            focusedToolPath = .kubectl
                        } else {
                            let target: ConnectionFocus
                            if case .trust(let name) = request, !toolPathsChanged,
                               model.kubeconfigTrustRequest(for: name) != nil { target = request }
                            else { target = .addFile }
                            scroll.scrollTo(target, anchor: .center)
                            focusedConnectionButton = target
                        }
                        navigation.connectionFocus = nil
                    }
                    .onChange(of: focusedKubeconfigEntry) { _, entry in
                        if let entry { scroll.scrollTo(entry) }
                    }
            } else {
                awsSection.task(id: model.preferences.awsSettings.isEnabled ? model.preferences.awsSettings.executable : nil) {
                    guard model.preferences.awsSettings.isEnabled else { return }
                    await CommandHistory.$source.withValue(.backgroundRefresh) { await model.refreshAWSProfiles() }
                }
            }
        }
        .onAppear {
            resetAWSChanges()
            resetToolPaths()
        }
        .onChange(of: toolPathsChanged, initial: true) { _, changed in
            navigation.updateDraftStatus(changed, in: .tools)
            if changed { pathsSaved = false }
        }
        .sheet(item: $reviewedKubeconfigTrust, content: kubeconfigTrustReview)
        .onChange(of: hasAWSChanges, initial: true) { _, changed in navigation.updateDraftStatus(changed, in: .aws) }
        .onChange(of: model.tools.kubeconfig) { _, _ in resetAWSChanges() }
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

    private func resetToolPaths() {
        kubectlPath = model.preferences.kubectlExecutable
        kubeconfigEntries = savedKubeconfigPaths.map { KubeconfigEntry(path: $0) }
        pathsSaved = false
    }

    @discardableResult private func saveToolPaths() -> Bool {
        guard model.saveToolPaths(kubectl: kubectlPath, kubeconfig: draftKubeconfigPaths.joined(separator: ":")) else { return false }
        resetToolPaths()
        pathsSaved = true
        return true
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
                if guidance {
                    DesktopLocalGuide(label: studioText("核对连接"), lines: [
                        model.tools.kubectl == nil ? studioText("未检测到 kubectl，请在集群连接设置中核对路径并重新检测。")
                            : studioText("核对 kubeconfig 来源和所选 Context，仅信任已确认的配置。"),
                        toolPathsChanged ? studioText("路径有未保存的变更，保存后再检测。")
                            : studioText("重新检测只验证当前配置。另行核对目标命名空间的读取权限。")
                    ], actionTitle: toolPathsChanged || model.refreshing ? nil : studioText("重新检测"),
                       action: { pathsSaved = false; Task { await model.refresh() } })
                }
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
                    Button(studioText("还原修改"), action: resetToolPaths)
                    Button(studioText("保存并重新检测")) { saveToolPaths() }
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
        .alert(studioText("保存集群连接修改？"), isPresented: Binding(
            get: { navigation.pendingDeparture != nil },
            set: { if !$0 { navigation.pendingDeparture = nil } }
        ), presenting: navigation.pendingDeparture) { destination in
            Button(studioText("保存并重新检测")) {
                if saveToolPaths() { navigation.confirmDeparture(to: destination) }
            }.disabled(model.refreshing)
            Button(studioText("放弃修改"), role: .destructive) {
                resetToolPaths()
                navigation.confirmDeparture(to: destination)
            }
            Button(studioText("继续编辑"), role: .cancel) {}
        } message: { _ in
            Text(studioText("有未保存的修改。"))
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
                if guidance {
                    DesktopLocalGuide(label: studioText("核对 AWS 认证"), lines: [
                        awsScopeCheck,
                        studioText("核对当前 Context 对应的 Profile 和账号，再检查登录是否过期。"),
                        studioText("请通过现有认证入口登录，勿粘贴凭据、令牌或登录链接。")
                    ])
                }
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

    private var awsScopeCheck: String {
        guard let context = selectedAWSContext else { return studioText("未选择 Context") }
        guard let current = model.awsAuthentication(for: context) else { return context.name + " · " + studioText("未启用") }
        let prefix = context.name + " · " + current.label + " · "
        if let profile = current.profile, !model.profiles.isEmpty, !model.profiles.contains(profile) {
            return prefix + studioText("本机清单未列出此 Profile，请核对来源。")
        }
        return prefix + studioText("账号与登录状态未验证。")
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
                .id(ConnectionFocus.addFile)
                .focused($focusedConnectionButton, equals: .addFile)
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
                            .id(ConnectionFocus.trust(request.context))
                            .focused($focusedConnectionButton, equals: .trust(request.context))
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
                    if let name = request.tlsServerName {
                        LabeledContent(studioText("指定的 TLS 服务器名称")) {
                            Text(verbatim: name).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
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
