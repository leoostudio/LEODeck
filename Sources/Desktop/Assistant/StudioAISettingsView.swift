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
            guard let id = draft.credentialID, saved?.credentialID == id, draft.endpoint == saved?.endpoint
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
    @State private var testTask: Task<Void, Never>?
    @State private var testProgress = ""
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
        Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; status = nil })
    }

    var body: some View {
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
            .disabled(testTask != nil)
            Group {
                switch mode {
                case .agentCLI: agentFields
                case .api: apiFields
                case .cli: cliFields
                }
            }
            .disabled(testTask != nil)
            Section {
                HStack {
                    if testTask != nil {
                        ProgressView(testProgress).controlSize(.small)
                        Button(studioText("停止测试"), action: stopTest)
                    } else if mode == .agentCLI {
                        Button(action: test) {
                            AIProviderLabel(title: studioText("测试并启用"), brand: selectedAgent?.tool.brand, fallback: "play")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(scanning || selectedAgent?.canConnect != true)
                        .accessibilityIdentifier("aiTestAndEnableCLI")
                    } else {
                        Button(studioText("测试诊断"), action: test)
                            .disabled(!isEnabled)
                            .accessibilityIdentifier("aiTestConnection")
                        Button(studioText("保存"), action: save).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("aiSaveConfiguration")
                    }
                    Spacer()
                }
                if mode == .api, let target = removableKey {
                    Button(studioText("移除 \(target.host) 的本地密钥…"), role: .destructive) {
                        keyConfirmation = .remove(target)
                    }
                    .disabled(testTask != nil)
                    .accessibilityIdentifier("aiRemoveSavedKey")
                }
                if let status {
                    Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(failed ? .orange : .secondary)
                        .accessibilityIdentifier("aiSettingsStatus")
                }
                if mode != .agentCLI {
                    Text(studioText("测试使用模拟 Pod，检查模型能否返回诊断和有效的证据引用。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if mode == .api {
                    ForEach(unusedCredentials, id: \.credentialID) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(studioText("\(item.endpoint.absoluteString) 的未使用密钥仍在本机钥匙串中。"))
                                .foregroundStyle(.secondary).textSelection(.enabled)
                            Button(studioText("重试清理未使用的密钥")) { retryCleanup(item) }
                                .disabled(testTask != nil)
                                .accessibilityHint(item.endpoint.absoluteString)
                                .accessibilityIdentifier("aiRetryKeyCleanup")
                        }
                    }
                }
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
            if let selectedAgent, !agentInstallations.contains(selectedAgent) { self.selectedAgent = nil }
            if selectedAgent == nil, let savedAgent {
                selectedAgent = agentInstallations.first { $0.tool == savedAgent.tool && $0.path == savedAgent.path }
            }
            scanning = false
        }
        .fileImporter(isPresented: $choosingAgent, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            guard let installation = AIAgentCLIInstallation(tool: manualTool, path: url.path), installation.canConnect else {
                report(AIModelError.agentCLIUnsupported.localizedDescription, failed: true)
                return
            }
            manualInstallation = installation
            selectedAgent = installation
            status = nil
        }
        .onChange(of: mode) { status = nil }
        .onReceive(betaPreferences.$enabled) { enabled in
            if !enabled.contains(.aiAssistant) { stopTest(); status = nil }
        }
        .onDisappear { stopTest(); key = "" }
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
                    Button(studioText("自定义")) { address = ""; model = ""; key = ""; status = nil }
                } label: {
                    AIProviderLabel(title: apiPreset?.title ?? studioText("自定义"), brand: apiPreset?.brand, fallback: "slider.horizontal.3")
                }
                .accessibilityIdentifier("aiAPIPreset")
            }
            TextField(studioText("API 请求地址"), text: Binding(get: { address }, set: { value in
                if value.trimmed != address.trimmed { key = "" }
                address = value
                status = nil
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
        if address.trimmed != preset.endpoint { key = "" }
        address = preset.endpoint
        model = preset.model
        status = nil
    }

    private var agentInstallations: [AIAgentCLIInstallation] {
        guard let manualInstallation else { return installations }
        return [manualInstallation] + installations.filter { $0.id != manualInstallation.id }
    }

    private var agentFields: some View {
        Section(studioText("已安装的 AI CLI")) {
            if scanning {
                ProgressView(studioText("正在检测 CLI…")).controlSize(.small)
            } else if agentInstallations.isEmpty {
                Text(studioText("未找到支持识别的 AI CLI。可手动选择 Codex 或 Claude Code。"))
                    .foregroundStyle(.secondary)
            }
            ForEach(agentInstallations) { installation in
                if installation.canConnect {
                    Button {
                        selectedAgent = installation
                        status = nil
                    } label: {
                        agentRow(installation)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedAgent?.id == installation.id ? .isSelected : [])
                    .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                } else {
                    agentRow(installation)
                        .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                }
            }
            if let savedAgent, (try? savedAgent.validate()) == nil, !scanning {
                Label(AIModelError.agentCLIChanged.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(studioText("重新检测")) { scanRevision += 1; status = nil }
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
            Text(studioText("测试使用模拟诊断数据，并复用 CLI 登录。日常诊断会通过选定的服务发送已勾选的证据。"))
                .font(.caption).foregroundStyle(.secondary)
            if selectedAgent?.tool == .codex {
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
            Text(studioText("以独立参数填写 {model} 可传入所选模型路径。CLI 需从标准输入读取提示，并在标准输出返回诊断 JSON。"))
                .font(.caption).foregroundStyle(.secondary)
            Text(studioText("CLI 在离线隔离环境中运行，只能读取指定模型和运行所需文件。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apiDraft() throws -> (configuration: AIModelConfiguration, key: String?) {
        var configuration = try AIModelConfiguration(address: address, model: model)
        if !key.trimmed.isEmpty {
            try AIModelCredentials.validate(key.trimmed)
            return (configuration, key.trimmed)
        }
        if configuration.endpoint == saved?.endpoint {
            configuration.credentialID = saved?.credentialID
        }
        guard configuration.credentialID != nil else { throw AIModelError.missingKey }
        return (configuration, nil)
    }

    private func cliDraft() throws -> AILocalCLIConfiguration {
        let parameters = arguments.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
        let path = modelPath.trimmed
        return try AILocalCLIConfiguration(executablePath: executable, arguments: parameters,
                                          modelPath: path.isEmpty ? nil : path)
    }

    private func save() { save(approved: nil) }

    private func save(approved: APIKeyReplacement?) {
        guard testTask == nil, approved == nil || mode == .api else { return }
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
                        report(studioText("新配置已保存，旧密钥未能移除。"), failed: true)
                    } else {
                        report(studioText("新配置未保存，临时密钥未能移除。"), failed: true)
                    }
                    return
                }
            case .cli:
                guard try workbench.saveAIProvider(.cli(cliDraft())) else { throw AIModelError.saveFailed }
            }
            self.key = ""
            retainPrevious = false
            report(studioText("AI 设置已保存。"))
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
        guard testTask == nil, mode == .api else { return }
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
        guard mode == .api, testTask == nil else { return }
        do {
            try target.confirm(saved: saved, address: address, persist: {
                workbench.saveAIProvider(.api($0), activate: false)
            }, remove: AIModelCredentials.remove)
            report(studioText("API Key 已移除。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func test() {
        guard (isEnabled || mode == .agentCLI), testTask == nil else { return }
        do {
            let client: any AIModelClient
            let agent: AIAgentCLIClient?
            let mode = self.mode
            switch mode {
            case .agentCLI:
                guard let selectedAgent else { return }
                let connected = try AIAgentCLIClient(configuration: .init(installation: selectedAgent))
                agent = connected
                client = connected
            case .api:
                agent = nil
                let (configuration, suppliedKey) = try apiDraft()
                let key = try suppliedKey ?? AIModelCredentials.read(configuration)
                client = AIChatCompletionsClient(configuration: configuration, key: key)
            case .cli:
                agent = nil
                client = try AIProviderConfiguration.cli(cliDraft()).makeClient()
            }
            status = nil
            testProgress = studioText("正在检查接入方式…")
            testTask = Task {
                do {
                    try Task.checkCancellation()
                    try await agent?.verify()
                    try Task.checkCancellation()
                    testProgress = studioText("正在验证模拟诊断和证据引用…")
                    let sample = AIEvidence(id: "S1", kind: .status, title: studioText("容器状态"), text: "Pending · 0/1")
                    let input = AIDiagnosisInput(question: studioText("这个 Pod 当前是什么状态？下一步先检查什么？"),
                                                 namespace: "example", pod: "sample-pod", capturedAt: Date(),
                                                 logCapturedAt: nil, evidence: [sample], notices: [])
                    let messages = try input.messages(history: [], language: StudioLanguage.preference.resolved())
                    let response = try await client.complete(messages)
                    _ = try AIDiagnosis.decode(response, allowedIDs: [sample.id], evidence: [sample])
                    guard !Task.isCancelled else { return }
                    if let agent {
                        try agent.configuration.validate()
                        guard workbench.saveAIProvider(.agentCLI(agent.configuration)) else { throw AIModelError.saveFailed }
                        betaPreferences.setEnabled(true, for: .aiAssistant)
                        report(studioText("诊断测试通过，已启用 \(agent.configuration.tool.title)。"))
                    } else {
                        report(studioText("诊断格式和证据引用验证通过。"))
                    }
                    lastTestProvider = agent?.configuration.tool.title
                        ?? (mode == .api ? (URL(string: address)?.host ?? "") + " · " + model : mode.title)
                    lastTest = Date().timeIntervalSince1970
                } catch {
                    guard !Task.isCancelled else { return }
                    report(error.localizedDescription, failed: true)
                }
                testTask = nil
            }
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func stopTest() {
        testTask?.cancel()
        testTask = nil
    }

    private func report(_ message: String, failed: Bool = false) {
        status = message
        self.failed = failed
    }
}
