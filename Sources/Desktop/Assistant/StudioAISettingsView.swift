import SwiftUI
import UniformTypeIdentifiers

struct SavedAPIKeyRemoval: Identifiable, Equatable {
    let id: UUID
    let host: String
    private let configuration: AIModelConfiguration

    init?(saved: AIModelConfiguration?, address: String) {
        guard let saved, let id = saved.credentialID, let host = saved.endpoint.host,
              saved.endpoint.absoluteString == address.trimmed else { return nil }
        self.id = id
        self.host = host
        configuration = saved
    }

    func confirm(saved: AIModelConfiguration?, address: String,
                 persist: (AIModelConfiguration) -> Bool, remove: (AIModelConfiguration) throws -> Void) throws {
        guard self == Self(saved: saved, address: address) else { throw AIModelError.saveFailed }
        var updated = configuration
        updated.credentialID = nil
        guard persist(updated) else { throw AIModelError.saveFailed }
        do {
            try remove(configuration)
        } catch {
            // Keep the association usable when Keychain declined removal.
            guard persist(configuration) else { throw AIModelError.saveFailed }
            throw error
        }
    }
}

/// Replacement requires endpoint-specific approval. Explicitly retaining the previous
/// profile takes a separate save path that never removes its credential.
struct APIKeyReplacement: Equatable {
    let previous: AIModelConfiguration
    let destination: AIModelConfiguration

    init?(saved: AIModelConfiguration?, destination: AIModelConfiguration) {
        guard let saved, saved.credentialID != nil, destination.credentialID == nil else { return nil }
        previous = saved
        self.destination = destination
    }

    struct Cleanup: Equatable {
        let unused: AIModelConfiguration
        let savedNewConfiguration: Bool

        // A delayed retry must never touch the active configuration, even if
        // the user has changed settings since the failure was shown.
        static func retry(_ item: AIModelConfiguration, in pending: [AIModelConfiguration],
                          saved: AIModelConfiguration?, remove: (AIModelConfiguration) throws -> Void) throws -> [AIModelConfiguration] {
            guard let id = item.credentialID, id != saved?.credentialID, pending.contains(item) else {
                throw AIModelError.saveFailed
            }
            try remove(item)
            return pending.filter { $0.credentialID != id }
        }
    }

    static func save(_ draft: AIModelConfiguration, key: String?, saved: AIModelConfiguration?,
                     approved: Self?, store: (String, URL) throws -> UUID,
                     persist: (AIModelConfiguration) -> Bool,
                     remove: (AIModelConfiguration) throws -> Void) throws -> Cleanup? {
        guard approved == Self(saved: saved, destination: draft) else { throw AIModelError.saveFailed }
        var next = draft
        if let key {
            guard draft.credentialID == nil else { throw AIModelError.saveFailed }
            next.credentialID = try store(key, draft.endpoint)
        } else {
            guard let id = draft.credentialID, saved?.credentialID == id, draft.endpoint.absoluteString == saved?.endpoint.absoluteString
            else { throw AIModelError.missingKey }
        }
        guard persist(next) else {
            if key != nil {
                do { try remove(next) }
                catch { return Cleanup(unused: next, savedNewConfiguration: false) }
            }
            throw AIModelError.saveFailed
        }
        if let approved {
            do { try remove(approved.previous) }
            catch { return Cleanup(unused: approved.previous, savedNewConfiguration: true) }
        }
        return nil
    }
}

struct StudioAISettingsView: View {
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var betaPreferences: DesktopBetaPreferences

    @State private var mode = AIConnectionMode.agentCLI
    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    private enum KeyConfirmation: Identifiable {
        case remove(SavedAPIKeyRemoval)
        case replace(APIKeyReplacement)

        var id: String {
            switch self {
            case .remove(let target): "remove-" + target.id.uuidString
            case .replace(let target): "replace-" + target.destination.endpoint.absoluteString
            }
        }
    }
    @State private var keyConfirmation: KeyConfirmation?
    // Keep only configuration references for failed cleanup, never key material.
    @AppStorage("aiPendingCredentialCleanup") private var pendingCleanup = Data()
    @AppStorage(AIEvidenceText.customKeysDefaultsKey) private var customKeys = ""
    @State private var executable = ""
    @State private var arguments = ""
    @State private var modelPath = ""
    @State private var choosingExecutable = false
    @State private var choosingModel = false
    @State private var choosingAgent = false
    @State private var manualTool = AIAgentCLI.codex
    @State private var installations: [AIAgentCLIInstallation] = []
    @State private var manualInstallation: AIAgentCLIInstallation?
    @State private var selectedAgent: AIAgentCLIInstallation?
    @State private var scanRevision = 0
    @State private var scanning = true
    @State private var status: String?
    @State private var failed = false
    @StateObject private var connectionTest = AIConnectionTest()
    @State private var testedDraft: AIProviderConfiguration?
    @State private var retainPrevious = false
    @State private var confirmClearReports = false
    @AppStorage("aiLastDiagnosisTest") private var lastTest = 0.0
    @AppStorage("aiLastDiagnosisProvider") private var lastTestProvider = ""

    private var saved: AIModelConfiguration? { workbench.preferences.aiModel }
    private var removableKey: SavedAPIKeyRemoval? { SavedAPIKeyRemoval(saved: saved, address: address) }
    private var canReuseKey: Bool { removableKey != nil }
    private var isEnabled: Bool { betaPreferences.enabled.contains(.aiAssistant) }
    private var apiPreset: AIAPIPreset? { AIAPIPreset.matching(address) }
    private var savedAgent: AIAgentCLIConfiguration? { workbench.preferences.aiAgentCLI }

    private func setting(_ value: Binding<String>) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: {
            guard value.wrappedValue != $0 else { return }
            value.wrappedValue = $0
            invalidateTest()
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsForm
            Divider()
            connectionFooter
        }
    }

    private var settingsForm: some View {
        Form {
            Section(studioText("Beta 功能")) {
                Toggle(studioText("AI 助手"), isOn: Binding(get: { isEnabled }, set: {
                    betaPreferences.setEnabled($0, for: .aiAssistant)
                }))
                .accessibilityIdentifier("aiSettingsEnabled")
            }
            Section {
                if let current = workbench.preferences.aiProvider {
                    LabeledContent(studioText("默认接入"), value: current.selectionLabel)
                }
                if lastTest > 0 {
                    Text(studioText("上次诊断测试通过：\(lastTestProvider) · \(Date(timeIntervalSince1970: lastTest).formatted())"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker(studioText("接入方式"), selection: $mode) {
                    ForEach(AIConnectionMode.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("aiConnectionMode")
            }
            .disabled(connectionTest.busy)
            Group {
                switch mode {
                case .agentCLI: agentFields
                case .api: apiFields
                case .cli: cliFields
                }
            }
            .disabled(connectionTest.busy)
            if mode == .api, removableKey != nil || !unusedCredentials.isEmpty {
                keyActions
            }
            Section(studioText("证据脱敏")) {
                TextField(studioText("额外遮盖的字段"), text: $customKeys, prompt: Text("customer_id, employee_code"))
                    .accessibilityIdentifier("aiCustomSensitiveKeys")
                Text(studioText("只填写字段名，用逗号或空格分隔。请勿在此输入密钥或其他敏感值。可在诊断的「证据」中设置集群隐私选项。"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(studioText("清除本机全部诊断记录…"), role: .destructive) { confirmClearReports = true }
                    .confirmationDialog(studioText("删除所有集群手动保存的诊断记录？"), isPresented: $confirmClearReports) {
                        Button(studioText("删除记录"), role: .destructive) { AILocalReport.clearAll() }
                        Button(studioText("取消"), role: .cancel) {}
                    }
            }
        }
        .formStyle(.grouped)
        .alert(item: $keyConfirmation) { confirmation in
            switch confirmation {
            case .remove(let target):
                Alert(title: Text(studioText("移除 \(target.host) 的本地 API Key？")),
                      message: Text(studioText("只会删除这台 Mac 钥匙串中的副本。若要再次使用，请重新输入密钥。")),
                      primaryButton: .destructive(Text(studioText("移除"))) { removeKey(target) },
                      secondaryButton: .cancel(Text(studioText("取消"))))
            case .replace(let target):
                Alert(title: Text(studioText("保存新配置并替换本地密钥？")),
                      message: Text(studioText("保存 \(target.destination.endpoint.absoluteString) 后，将移除 \(target.previous.endpoint.absoluteString) 的旧本地密钥。此操作不会吊销服务端密钥。")),
                      primaryButton: .destructive(Text(studioText("替换并保存"))) { save(approved: target) },
                      secondaryButton: .cancel(Text(studioText("取消"))))
            }
        }
        .onAppear {
            mode = workbench.preferences.aiConnectionMode ?? (saved == nil ? .agentCLI : .api)
            address = saved?.endpoint.absoluteString ?? ""
            model = saved?.model ?? ""
            if let cli = workbench.preferences.aiLocalCLI {
                executable = cli.executable.path
                arguments = cli.arguments.joined(separator: "\n")
                modelPath = cli.modelFile?.path ?? ""
            }
        }
        .task(id: scanRevision) {
            scanning = true
            let discovered = await Task.detached(priority: .utility) { AIAgentCLIInstallation.discover() }.value
            guard !Task.isCancelled else { return }
            installations = discovered
            if let known = manualInstallation {
                manualInstallation = AIAgentCLIInstallation(tool: known.tool, path: known.path)
            } else if let savedAgent, !discovered.contains(where: { $0.tool == savedAgent.tool && $0.path == savedAgent.path }) {
                manualInstallation = AIAgentCLIInstallation(tool: savedAgent.tool, path: savedAgent.path)
            }
            #if DESKTOP_GUI_REGRESSION
            if let fixture = DesktopGUIRegression.agentFixture {
                installations = [AIAgentCLIInstallation(tool: fixture.configuration.tool,
                                                        path: fixture.configuration.path)].compactMap { $0 }
            }
            #endif
            selectedAgent = AIConnectionTest.choice(agentInstallations, selection: selectedAgent, saved: savedAgent)
            scanning = false
        }
        .fileImporter(isPresented: $choosingAgent, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            guard let installation = AIAgentCLIInstallation(tool: manualTool, path: url.path), installation.canConnect else {
                connectionTest.reset()
                report(AIModelError.agentCLIUnsupported.localizedDescription, failed: true)
                return
            }
            manualInstallation = installation
            selectedAgent = installation
            status = nil
        }
        .onChange(of: selectedAgent) {
            // Discovery can finish after a draft test has already started in another tab.
            if mode == .agentCLI { invalidateTest() }
        }
        .onChange(of: mode) { invalidateTest() }
        .onReceive(betaPreferences.$enabled) { enabled in
            if !enabled.contains(.aiAssistant) { invalidateTest() }
        }
        .onDisappear { invalidateTest(); key = "" }
    }

    private var keyActions: some View {
        Section {
            if let target = removableKey {
                Button(studioText("移除 \(target.host) 的本地密钥…"), role: .destructive) {
                    keyConfirmation = .remove(target)
                }
                .accessibilityIdentifier("aiRemoveSavedKey")
            }
            ForEach(unusedCredentials, id: \.credentialID) { item in
                VStack(alignment: .leading, spacing: 5) {
                    Text(studioText("\(item.endpoint.absoluteString) 的未使用密钥仍在本机钥匙串中。"))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    Button(studioText("重试清理未使用的密钥")) { retryCleanup(item) }
                        .accessibilityHint(item.endpoint.absoluteString)
                        .accessibilityIdentifier("aiRetryKeyCleanup")
                }
            }
        }.disabled(connectionTest.busy)
    }

    private var apiFields: some View {
        Section(studioText("模型 API")) {
            if let alternatives = workbench.preferences.aiAlternateModels, !alternatives.isEmpty {
                Menu(studioText("切换已保存的 API")) {
                    ForEach(alternatives, id: \.credentialID) { profile in
                        Button(profile.endpoint.absoluteString + " · " + profile.model) {
                            guard workbench.preferences.aiAlternateModels?.contains(profile) == true,
                                  workbench.saveAIProvider(.api(profile), retainAPI: true) else {
                                report(AIModelError.saveFailed.localizedDescription, failed: true)
                                return
                            }
                            invalidateTest()
                            address = profile.endpoint.absoluteString
                            model = profile.model
                            key = ""
                            retainPrevious = false
                            report(studioText("AI 设置已保存。"))
                        }
                    }
                }
                .accessibilityIdentifier("aiSavedAPIs")
            }
            LabeledContent(studioText("服务预设")) {
                Menu {
                    ForEach(AIAPIPreset.allCases) { preset in
                        Button { apply(preset) } label: { AIProviderLabel(title: preset.title, brand: preset.brand) }
                    }
                    Divider()
                    Button(studioText("自定义")) { address = ""; model = ""; key = ""; retainPrevious = false; invalidateTest() }
                } label: {
                    AIProviderLabel(title: apiPreset?.title ?? studioText("自定义"), brand: apiPreset?.brand, fallback: "slider.horizontal.3")
                }
                .accessibilityIdentifier("aiAPIPreset")
            }
            TextField(studioText("API 请求地址"), text: Binding(get: { address }, set: { value in
                if value.trimmed != address.trimmed { key = ""; retainPrevious = false }
                address = value
                invalidateTest()
            }), prompt: Text("https://ai.example.com/v1/chat/completions"))
                .accessibilityIdentifier("aiEndpoint")
            TextField(studioText("模型名称"), text: setting($model))
                .accessibilityIdentifier("aiModel")
            SecureField("API Key", text: setting($key), prompt: Text(studioText(canReuseKey ? "已保存，可输入新密钥替换" : "输入 API Key")))
                .accessibilityIdentifier("aiAPIKey")
            if saved?.credentialID != nil && !key.trimmed.isEmpty {
                Toggle(studioText("保留原 API 配置和密钥，另存为新配置"), isOn: $retainPrevious)
                    .accessibilityIdentifier("aiRetainAPI")
            }
            Text(studioText("填写支持 Chat Completions 的完整 HTTPS 地址。API Key 保存在钥匙串中。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apply(_ preset: AIAPIPreset) {
        if address.trimmed != preset.endpoint { key = ""; retainPrevious = false }
        address = preset.endpoint
        model = preset.model
        invalidateTest()
    }

    private var agentInstallations: [AIAgentCLIInstallation] {
        guard let manualInstallation else { return installations }
        return [manualInstallation] + installations.filter { $0.id != manualInstallation.id }
    }

    private var agentAction: String {
        switch connectionTest.state {
        case .failed(.save, .agentSave): return studioText("重试保存")
        case .failed(.diagnosis, _): return studioText("重试诊断")
        case .failed: return studioText("重试")
        default:
            if isEnabled, workbench.preferences.aiConnectionMode == .agentCLI,
               savedAgent?.executable == selectedAgent?.executable, savedAgent != nil,
               (try? savedAgent?.validate()) != nil { return studioText("重新测试") }
            return studioText("测试并启用")
        }
    }

    private func testAgent() {
        guard let selectedAgent, !scanning, !connectionTest.busy else { return }
        status = nil
        func save(_ config: AIAgentCLIConfiguration) -> Bool {
            guard workbench.saveAIProvider(.agentCLI(config)) else { return false }
            betaPreferences.setEnabled(true, for: .aiAssistant)
            lastTestProvider = config.tool.title
            lastTest = Date().timeIntervalSince1970
            return true
        }
        #if DESKTOP_GUI_REGRESSION
        if let fixture = DesktopGUIRegression.agentFixture {
            guard selectedAgent.path == fixture.configuration.path else { return }
            connectionTest.run(fixture, save: save)
            return
        }
        #endif
        connectionTest.start(selectedAgent, save: save)
    }

    // Outside the scrolling form so both the action and its outcome stay in view.
    private var footerTitle: String {
        switch mode {
        case .agentCLI: selectedAgent?.tool.title ?? mode.title
        case .api: apiPreset?.title ?? URL(string: address.trimmed)?.host ?? mode.title
        case .cli: executable.trimmed.isEmpty ? mode.title : URL(fileURLWithPath: executable).lastPathComponent
        }
    }

    private var footerBrand: AIProviderBrand? {
        switch mode {
        case .agentCLI: selectedAgent?.tool.brand
        case .api: apiPreset?.brand
        case .cli: nil
        }
    }

    private var draftTestLabel: String {
        switch connectionTest.state {
        case .failed: studioText("重试诊断")
        case .verified: studioText("重新测试")
        default: studioText("测试诊断")
        }
    }

    private var draftTestButton: some View {
        Button(draftTestLabel, action: testDraft)
            .accessibilityIdentifier("aiTestConnection")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.draftTest, message: mode.rawValue, action: testDraft) }
            #endif
    }

    private var draftSaveButton: some View {
        Button(isEnabled ? studioText("保存为默认") : studioText("保存并启用"), action: save)
            .accessibilityIdentifier("aiSaveConfiguration")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.draftSave, message: mode.rawValue, action: save) }
            #endif
    }

    private var draftActions: some View {
        HStack(spacing: 8) {
            if connectionTest.state == .verified {
                draftTestButton
                draftSaveButton.buttonStyle(.borderedProminent)
            } else {
                draftTestButton.buttonStyle(.borderedProminent)
                draftSaveButton
            }
        }.fixedSize()
    }

    private var connectionFooter: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    AIProviderLabel(title: footerTitle, brand: footerBrand, fallback: mode == .api ? "network" : "terminal")
                        .lineLimit(1).truncationMode(.middle)
                    if let version = connectionTest.version { Text(verbatim: version).foregroundStyle(.secondary) }
                    if !connectionTest.busy && connectionTest.elapsed > 0 {
                        Text(studioText("\(connectionTest.elapsed) 秒")).foregroundStyle(.secondary)
                    }
                }.font(.callout.weight(.medium))
                connectionStatus
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("aiSettingsStatus")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.agentStatusProbe(connectionTest.state) }
                    #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if connectionTest.busy {
                Button(studioText("停止测试")) { connectionTest.cancel() }
                    .accessibilityIdentifier("aiStopAgentTest")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.agentCancel, action: connectionTest.cancel) }
                    #endif
            } else if mode != .agentCLI {
                draftActions
            } else {
                Button(agentAction, action: testAgent)
                    .buttonStyle(.borderedProminent)
                    .disabled(scanning || selectedAgent?.canConnect != true)
                    .accessibilityIdentifier("aiTestAndEnableCLI")
                    #if DESKTOP_GUI_REGRESSION
                    .background {
                        DesktopGUIRegression.probe(.agentStart, message: scanning ? nil : selectedAgent?.path, action: testAgent)
                    }
                    #endif
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityIdentifier(mode == .agentCLI ? "aiAgentFooter" : "aiDraftFooter")
    }

    @ViewBuilder private var connectionStatus: some View {
        let title = selectedAgent?.tool.title ?? ""
        if let status {
            Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.orange : Color.green)
        } else {
            switch connectionTest.state {
            case .idle:
                Group {
                    switch mode {
                    case .agentCLI:
                        Text(selectedAgent == nil ? studioText("请选择可用的 CLI。") : studioText("使用模拟 Pod 测试，通过后设为默认接入。"))
                    case .api: Text(studioText("测试只发送模拟数据，保存后才切换接入。"))
                    case .cli: Text(studioText("断网测试模拟 Pod，保存后才切换接入。"))
                    }
                }.foregroundStyle(.secondary)
            case .running(let stage):
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: mode == .agentCLI ? "\(stage.rawValue + 1)/\(AIConnectionTest.Stage.allCases.count) · " + stage.title : stage.title)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(studioText("\(connectionTest.seconds) 秒")).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            case .failed(let stage, let issue):
                VStack(alignment: .leading, spacing: 4) {
                    Label(mode == .cli && stage == .response ? studioText("离线推理失败") : stage.failureTitle,
                          systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(issue.localizedDescription).foregroundStyle(.secondary).textSelection(.enabled)
                }
            case .verified:
                Label(isEnabled && testedDraft == workbench.preferences.aiProvider
                      ? studioText("当前接入测试通过。") : studioText("测试通过。保存后将设为默认接入。"),
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .enabled:
                Label(studioText("诊断测试通过，已启用 \(title)。"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .cancelled:
                Text(studioText("测试已取消，原设置保持不变。")).foregroundStyle(.secondary)
            }
        }
    }

    private var agentFields: some View {
        Section(studioText("已安装的 AI CLI")) {
            if scanning {
                ProgressView(studioText("正在检测 CLI…")).controlSize(.small)
            } else if agentInstallations.isEmpty {
                Text(studioText("未找到支持识别的 AI CLI。可手动选择 Codex 或 Claude Code。"))
                    .foregroundStyle(.secondary)
            }
            ForEach(agentInstallations.filter(\.canConnect)) { installation in
                Button {
                    selectedAgent = installation
                    status = nil
                } label: {
                    agentRow(installation)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedAgent?.id == installation.id ? .isSelected : [])
                .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
            }
            let others = agentInstallations.filter { !$0.canConnect }
            if !others.isEmpty {
                DisclosureGroup(studioText("其他安装（\(others.count)）")) {
                    ForEach(others) { installation in
                        agentRow(installation)
                            .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                    }
                }
            }
            if let savedAgent, (try? savedAgent.validate()) == nil, !scanning {
                Label(AIModelError.agentCLIChanged.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(studioText("重新检测")) { connectionTest.reset(); scanRevision += 1; status = nil }
                    .disabled(scanning)
                    .accessibilityIdentifier("aiRescanCLI")
                Menu(studioText("手动选择 CLI…")) {
                    ForEach(AIAgentCLI.allCases.filter(\.supportsDiagnosis)) { tool in
                        Button(tool.title) { manualTool = tool; choosingAgent = true }
                    }
                }
                .fixedSize()
                Spacer()
            }
            Text(studioText("复用 CLI 登录。日常诊断只发送你确认的请求内容。"))
                .font(.caption).foregroundStyle(.secondary)
            if selectedAgent?.tool == .claude {
                Text(studioText("请使用原生 Claude Code。若登录过期，请在终端打开 claude，使用 /login 后再试。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if selectedAgent?.tool == .codex {
                Text(studioText("Codex 需要在 ~/.codex/auth.json 中保存的有效登录。请先在终端更新已过期的登录。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func agentRow(_ installation: AIAgentCLIInstallation) -> some View {
        let selected = selectedAgent?.id == installation.id
        let active = isEnabled && workbench.preferences.aiConnectionMode == .agentCLI
            && savedAgent?.tool == installation.tool && savedAgent?.executable == installation.executable
            && (try? savedAgent?.validate()) != nil
        return HStack(spacing: 9) {
            AIProviderMark(brand: installation.tool.brand, size: 21)
                .padding(6)
                .background(installation.tool.brand.tint.opacity(0.13), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(installation.tool.title).fontWeight(.medium)
                Text(verbatim: installation.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if active {
                Text(studioText("当前使用")).font(.caption).foregroundStyle(installation.tool.brand.tint)
            } else if !installation.canConnect {
                if !installation.tool.supportsDiagnosis, let preset = installation.tool.relatedAPI {
                    Button(studioText("使用 \(preset.title) API")) { apply(preset); mode = .api }
                        .controlSize(.small)
                        .accessibilityIdentifier("aiDiscoveredPreset." + installation.tool.rawValue)
                } else {
                    Text(studioText(installation.tool.supportsDiagnosis ? "需要原生版本" : "仅检测到安装"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if installation.canConnect {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? installation.tool.brand.tint : .secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .help(installation.path)
    }

    private var cliFields: some View {
        Section(studioText("离线 CLI")) {
            HStack {
                TextField(studioText("CLI 可执行文件"), text: setting($executable))
                    .accessibilityIdentifier("aiCLIExecutable")
                Button(studioText("选择可执行文件…")) { choosingExecutable = true }
                    .fileImporter(isPresented: $choosingExecutable, allowedContentTypes: [.item]) { result in
                        if case .success(let url) = result { setting($executable).wrappedValue = url.path }
                    }
            }
            HStack {
                TextField(studioText("GGUF 模型文件（可选）"), text: setting($modelPath))
                    .accessibilityIdentifier("aiCLIModel")
                Button(studioText("选择模型文件…")) { choosingModel = true }
                    .fileImporter(isPresented: $choosingModel, allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
                        if case .success(let url) = result { setting($modelPath).wrappedValue = url.path }
                    }
            }
            LabeledContent(studioText("CLI 参数（每行一个）")) {
                TextEditor(text: setting($arguments))
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 72)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    .accessibilityIdentifier("aiCLIArguments")
            }
            if !modelPath.trimmed.isEmpty && !AILocalCLIConfiguration.referencesModel(parameters, modelPath: modelPath.trimmed) {
                Label(studioText("已选择模型，但参数中没有路径。需要传入路径时，请添加 {model} 或 --model={model}。"),
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Text(studioText("每行一个参数，无需引号。可用 {model} 或 --model={model} 传入模型路径。CLI 需从标准输入读取请求并输出诊断 JSON。"))
                .font(.caption).foregroundStyle(.secondary)
            Text(studioText("CLI 在离线隔离环境中运行，只能读取指定模型和运行所需文件。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apiDraft() throws -> (configuration: AIModelConfiguration, key: String?) {
        var configuration = try AIModelConfiguration(address: address, model: model)
        if !key.isEmpty {
            try AIModelCredentials.validate(key.trimmed)
            return (configuration, key.trimmed)
        }
        if configuration.endpoint.absoluteString == saved?.endpoint.absoluteString {
            configuration.credentialID = saved?.credentialID
        }
        guard configuration.credentialID != nil else { throw AIModelError.missingKey }
        return (configuration, nil)
    }

    private var parameters: [String] {
        arguments.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
    }

    private func cliDraft() throws -> AILocalCLIConfiguration {
        let path = modelPath.trimmed
        return try AILocalCLIConfiguration(executablePath: executable, arguments: parameters,
                                          modelPath: path.isEmpty ? nil : path)
    }

    private func save() { save(approved: nil) }

    private func save(approved: APIKeyReplacement?) {
        guard !connectionTest.busy, approved == nil || mode == .api else { return }
        do {
            switch mode {
            case .agentCLI: return
            case .api:
                let draft = try apiDraft()
                let keep = retainPrevious && draft.key != nil && saved?.credentialID != nil
                let replacing = keep ? nil : saved
                if approved == nil, let target = APIKeyReplacement(saved: replacing, destination: draft.configuration) {
                    keyConfirmation = .replace(target)
                    return
                }
                if let cleanup = try APIKeyReplacement.save(draft.configuration, key: draft.key, saved: replacing, approved: approved,
                    store: AIModelCredentials.store, persist: { workbench.saveAIProvider(.api($0), retainAPI: keep) }, remove: AIModelCredentials.remove) {
                    rememberUnused(unusedCredentials + [cleanup.unused])
                    if cleanup.savedNewConfiguration {
                        self.key = ""
                        retainPrevious = false
                        betaPreferences.setEnabled(true, for: .aiAssistant)
                        invalidateTest()
                        report(studioText("新配置已保存，旧密钥未能移除。"), failed: true)
                    } else {
                        report(studioText("新配置未保存，临时密钥未能移除。"), failed: true)
                    }
                    return
                }
            case .cli:
                guard try workbench.saveAIProvider(.cli(cliDraft())) else { throw AIModelError.saveFailed }
            }
            if mode == .api {
                self.key = ""
                retainPrevious = false
            }
            betaPreferences.setEnabled(true, for: .aiAssistant)
            invalidateTest()
            report(studioText("已保存并设为默认接入。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private var unusedCredentials: [AIModelConfiguration] {
        let entries = (try? JSONDecoder().decode([AIModelConfiguration].self, from: pendingCleanup)) ?? []
        let retained = Set((workbench.preferences.aiAlternateModels ?? []).compactMap(\.credentialID))
        return entries.filter { item in
            guard let id = item.credentialID else { return false }
            return id != saved?.credentialID && !retained.contains(id)
        }
    }

    private func rememberUnused(_ entries: [AIModelConfiguration]) {
        if let data = try? JSONEncoder().encode(entries) { pendingCleanup = data }
    }

    private func retryCleanup(_ item: AIModelConfiguration) {
        guard !connectionTest.busy, mode == .api else { return }
        do {
            let remaining = try APIKeyReplacement.Cleanup.retry(item, in: unusedCredentials, saved: saved,
                                                                remove: AIModelCredentials.remove)
            rememberUnused(remaining)
            report(studioText("已清理未使用的密钥。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func removeKey(_ target: SavedAPIKeyRemoval) {
        guard mode == .api, !connectionTest.busy else { return }
        do {
            try target.confirm(saved: saved, address: address, persist: {
                workbench.saveAIProvider(.api($0), activate: false)
            }, remove: AIModelCredentials.remove)
            invalidateTest()
            report(studioText("API Key 已移除。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func invalidateTest() {
        connectionTest.reset()
        testedDraft = nil
        status = nil
    }

    private func testDraft() {
        guard !connectionTest.busy else { return }
        invalidateTest()
        do {
            let client: any AIModelClient
            let draft: AIProviderConfiguration
            switch mode {
            case .agentCLI: return
            case .api:
                let (configuration, suppliedKey) = try apiDraft()
                draft = .api(configuration)
                #if DESKTOP_GUI_REGRESSION
                if let fixture = DesktopGUIRegression.apiFixture {
                    client = fixture
                    break
                }
                #endif
                let secret = try suppliedKey ?? AIModelCredentials.read(configuration)
                client = AIChatCompletionsClient(configuration: configuration, key: secret)
            case .cli:
                draft = .cli(try cliDraft())
                client = try draft.makeClient()
            }
            connectionTest.testDraft(client) {
                testedDraft = draft
                lastTestProvider = draft.selectionLabel
                lastTest = Date().timeIntervalSince1970
            }
        } catch {
            report((error as? AIModelError ?? .invalidResponse).localizedDescription, failed: true)
        }
    }

    private func report(_ message: String, failed: Bool = false) {
        status = message
        self.failed = failed
    }
}
