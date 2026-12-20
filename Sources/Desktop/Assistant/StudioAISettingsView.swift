import SwiftUI
import UniformTypeIdentifiers

struct SavedAPIKeyRemoval: Identifiable, Equatable {
    let id: UUID
    let host: String
    private let configuration: AIModelConfiguration

    init?(saved: AIModelConfiguration?, address: String) {
        guard let saved, let id = saved.credentialID, saved.endpoint.host != nil,
              saved.endpoint.absoluteString == address.trimmed else { return nil }
        self.id = id
        self.host = saved.origin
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
    @State private var codexOptions = AICodexEnvironment()
    @State private var showCodexSettings = false
    @State private var verifiedInstallations: Set<URL> = []
    @State private var manualTool = AIAgentCLI.codex
    @State private var installations: [AIAgentCLIInstallation] = []
    @State private var manualInstallation: AIAgentCLIInstallation?
    @State private var selectedAgent: AIAgentCLIInstallation?
    @State private var scanRevision = 0
    @State private var scanning = true
    @State private var status: String?
    @State private var failed = false
    @StateObject private var connectionTest = AIConnectionTest()
    @StateObject private var codexLocal = AIConnectionTest()
    @StateObject private var codexNetwork = AIConnectionTest()
    @State private var terminalService = false
    @State private var terminalKey = false
    @State private var terminalBase: String?
    @State private var serviceKey = ""
    @State private var apiWire = AIServiceProtocol.chat
    @State private var apiStreaming = false
    @State private var variableHint: String?
    @State private var confirmOfficial = false
    @State private var onlyTesting = false
    @State private var appliedToCluster = false
    @State private var apiProfile: AIModelConfiguration?
    @State private var testedCluster: String?
    @AppStorage("aiVerifiedConnections.v1") private var verificationData = Data()
    @State private var retainPrevious = false
    @State private var confirmClearReports = false
    private var saved: AIModelConfiguration? { workbench.preferences.aiModel }
    private var draftProfile: AIModelConfiguration? {
        if let apiProfile, workbench.preferences.aiAlternateModels?.contains(apiProfile) == true { return apiProfile }
        return saved
    }
    private var cluster: DesktopConnection? { workbench.activeContext.flatMap(workbench.connection(for:)) }
    private var clusterKey: String? { cluster.map { AIPrivacyPolicy.key($0) } }
    private var effective: AIProviderConfiguration? { workbench.preferences.aiProvider(for: cluster) }
    private var hasOverride: Bool { clusterKey.flatMap { workbench.preferences.aiClusterProviders?[$0] } != nil }
    private var sharedCredentialIDs: Set<UUID> {
        var result = Set<UUID>()
        for provider in (workbench.preferences.aiClusterOverrides ?? [:]).values {
            if case .api(let item) = provider, let id = item.credentialID { result.insert(id) }
            if case .agentCLI(let agent) = provider, let id = agent.options.service?.credentialID { result.insert(id) }
        }
        return result
    }
    private var receipts: [String: Date] {
        (try? JSONDecoder().decode([String: Date].self, from: verificationData)) ?? [:]
    }
    private var verifiedAt: Date? {
        guard let effective, let identity = try? AIConnectionIdentity(effective) else { return nil }
        return receipts[identity.digest]
    }
    private func recordVerification(_ provider: AIProviderConfiguration) {
        guard let identity = try? AIConnectionIdentity(provider) else { return }
        var entries = receipts
        entries[identity.digest] = connectionTest.finishedAt ?? Date()
        if entries.count > 64, let oldest = entries.min(by: { $0.value < $1.value })?.key { entries[oldest] = nil }
        if let data = try? JSONEncoder().encode(entries) { verificationData = data }
    }
    private var removableKey: SavedAPIKeyRemoval? { SavedAPIKeyRemoval(saved: saved, address: address) }
    private var canReuseKey: Bool { SavedAPIKeyRemoval(saved: draftProfile, address: address) != nil }
    private var isEnabled: Bool { betaPreferences.enabled.contains(.aiAssistant) }
    private var apiPreset: AIAPIPreset? { AIAPIPreset.matching(address) }
    private var savedAgent: AIAgentCLIConfiguration? { workbench.preferences.aiAgentCLI }

    private func setting<Value: Equatable>(_ value: Binding<Value>) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: {
            guard value.wrappedValue != $0 else { return }
            value.wrappedValue = $0
            invalidateTest()
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            StudioAIConnectionSummary(cluster: cluster?.context.name, override: hasOverride, enabled: isEnabled,
                                      effective: effective, verified: verifiedAt)
                .padding(.horizontal, 12).padding(.vertical, 7)
            Divider()
            settingsForm.frame(maxHeight: .infinity)
            Divider()
            connectionFooter
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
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
                if let current = workbench.preferences.aiProvider, hasOverride {
                    LabeledContent(studioText("全局默认"), value: current.connectionSummary)
                }
                if let cluster, hasOverride {
                    Button(studioText("跟随默认设置")) {
                        if !workbench.selectAIProvider("", for: cluster) {
                            report(AIModelError.saveFailed.localizedDescription, failed: true)
                        }
                    }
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
            StudioAIInspectionSettings(assistantEnabled: isEnabled, offline: workbench.preferences.aiLocalCLI)
            StudioConversationStorage()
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
            if let savedAgent, savedAgent.tool == .codex {
                codexOptions = savedAgent.options
                terminalBase = codexOptions.follow?.terminalBase
                refreshCodex()
            } else if savedAgent == nil {
                #if !DESKTOP_GUI_REGRESSION
                followCodex(initial: true)
                #endif
            }
            mode = workbench.preferences.aiConnectionMode ?? (saved == nil ? .agentCLI : .api)
            address = saved?.endpoint.absoluteString ?? ""
            model = saved?.model ?? ""
            apiWire = saved?.wire ?? .chat
            apiStreaming = saved?.streaming ?? false
            if let cli = workbench.preferences.aiLocalCLI {
                executable = cli.executable.path
                arguments = cli.arguments.joined(separator: "\n")
                modelPath = cli.modelFile?.path ?? ""
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if selectedAgent?.tool == .codex { refreshCodex() }
        }
        .task(id: scanRevision) {
            refreshCodex()
            scanning = true
            let root = codexOptions.home.isEmpty ? nil : URL(fileURLWithPath: codexOptions.home)
            let (discovered, verified) = await Task.detached(priority: .utility) {
                let discovered = AIAgentCLIInstallation.discover(codexHome: root)
                let verified = discovered.filter {
                    guard $0.tool == .codex, let config = try? AIAgentCLIConfiguration(installation: $0) else { return false }
                    return config.compatibleArchitecture && config.hasOfficialSignature
                }
                return (discovered, Set(verified.map(\.executable)))
            }.value
            guard !Task.isCancelled else { return }
            verifiedInstallations = verified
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
            let preferred = agentInstallations.filter { verified.contains($0.executable) }
            selectedAgent = AIConnectionTest.choice(agentInstallations, selection: selectedAgent ?? (savedAgent == nil ? preferred.first : nil), saved: savedAgent)
            scanning = false
        }
        .fileImporter(isPresented: $choosingAgent, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            guard let installation = AIAgentCLIInstallation(tool: manualTool, path: url.path), installation.canConnect else {
                invalidateTest()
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
            if selectedAgent?.tool != .codex { serviceKey = "" }
        }
        .sheet(isPresented: $showCodexSettings) {
            StudioCodexSettings(options: setting($codexOptions), test: connectionTest, local: codexLocal, network: codexNetwork,
            customService: $terminalService, environmentKey: $terminalKey, terminalBase: $terminalBase,
            serviceKey: setting($serviceKey), savedServices: savedServices,
            fullAction: agentTestLabel, fullTest: { onlyTesting = $0; startAgent() }, scanning: scanning,
            installation: selectedAgent?.tool == .codex ? selectedAgent : nil, select: {
                manualInstallation = $0
                selectedAgent = $0
            }, api: openServiceAPI)
        }
        .modifier(CodexServiceConfirmation(presented: $confirmOfficial, proceed: startAgent, custom: {
            chooseService(custom: true)
            if mode == .agentCLI { showCodexSettings = true }
        }, api: openDetectedAPI))
        .onChange(of: mode) { invalidateTest() }
        .onChange(of: clusterKey) { invalidateTest() }
        .onChange(of: connectionTest.state) {
            if connectionTest.state == .verified, let current = try? currentDraft(),
               connectionTest.verifiedIdentity?.matches(current) == true, current == effective {
                recordVerification(current)
            }
        }
        .onReceive(betaPreferences.$enabled) { enabled in
            if !enabled.contains(.aiAssistant) { invalidateTest() }
        }
        .onDisappear { invalidateTest(); key = ""; serviceKey = "" }
    }

    private var keyActions: some View {
        Section {
            if let target = removableKey, draftProfile == saved {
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
                            guard workbench.preferences.aiAlternateModels?.contains(profile) == true else {
                                report(AIModelError.saveFailed.localizedDescription, failed: true)
                                return
                            }
                            invalidateTest()
                            apiProfile = profile
                            address = profile.endpoint.absoluteString
                            model = profile.model
                            apiWire = profile.wire
                            apiStreaming = profile.streaming
                            key = ""
                            retainPrevious = false
                            report(studioText("已修改，待验证。"))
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
                    Button(studioText("自定义")) { address = ""; model = ""; apiWire = .chat; apiStreaming = false; key = ""; retainPrevious = false; invalidateTest() }
                } label: {
                    AIProviderLabel(title: apiPreset?.title ?? studioText("自定义"), brand: apiPreset?.brand, fallback: "slider.horizontal.3")
                }
                .accessibilityIdentifier("aiAPIPreset")
            }
            Picker(studioText("接口协议"), selection: Binding(get: { apiWire }, set: { wire in
                if wire != apiWire {
                    if AIServiceProtocol.infer(address) != nil { address = wire.suggestedEndpoint(address) }
                    apiWire = wire
                    apiStreaming = false
                    key = ""
                    invalidateTest()
                }
            })) {
                ForEach(AIServiceProtocol.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }.accessibilityIdentifier("aiServiceProtocol")
            TextField(studioText("API 请求地址"), text: Binding(get: { address }, set: { value in
                if value.trimmed != address.trimmed { key = ""; retainPrevious = false; apiStreaming = false }
                address = value
                invalidateTest()
            }), prompt: Text("https://ai.example.com/v1/chat/completions"))
                .accessibilityIdentifier("aiEndpoint")
            TextField(studioText("模型名称"), text: setting($model))
                .accessibilityIdentifier("aiModel")
            SecureField("API Key", text: setting($key), prompt: Text(studioText(canReuseKey ? "已保存，可输入新密钥替换" : "输入 API Key")))
                .accessibilityIdentifier("aiAPIKey")
            if address.trimmed.lowercased().hasPrefix("https://") {
                Toggle(studioText("接收流式响应（SSE）"), isOn: Binding(get: { apiStreaming }, set: { apiStreaming = $0; invalidateTest() }))
                    .accessibilityIdentifier("aiAPIStreaming")
                if apiStreaming {
                    Text(studioText("仅对支持 SSE 的服务开启。收到首段内容后更新状态，核验完整回复后显示。失败不会自动重发。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            StudioTerminalKeyImport(address: address, hint: variableHint, key: setting($key)).id(address)
            if saved?.credentialID != nil && !key.trimmed.isEmpty {
                Toggle(studioText("保留原 API 配置和密钥，另存为新配置"), isOn: $retainPrevious)
                    .accessibilityIdentifier("aiRetainAPI")
            }
            Text(studioText("填写完整的 HTTP 或 HTTPS 请求地址。保存后密钥将存入钥匙串。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apply(_ preset: AIAPIPreset) {
        if address.trimmed != preset.endpoint { key = ""; retainPrevious = false }
        apiWire = .chat
        apiStreaming = false
        address = preset.endpoint
        model = preset.model
        invalidateTest()
    }

    private var agentInstallations: [AIAgentCLIInstallation] {
        guard let manualInstallation else { return installations }
        return [manualInstallation] + installations.filter { $0.id != manualInstallation.id }
    }

    private var agentTestLabel: String {
        if connectionTest.state == .failed(.save, .agentSave) { return studioText("重试保存") }
        if isEnabled && draftIsEffective && effective == workbench.preferences.aiProvider { return studioText("重新测试") }
        return studioText("测试并启用")
    }

    private var savedServices: [AIAgentCLIConfiguration] {
        workbench.preferences.aiChoices.compactMap { choice in
            if case .agentCLI(let agent) = choice, agent.tool == .codex { return agent }
            return nil
        }
    }

    private func openServiceAPI(_ endpoint: String, _ name: String, _ wire: AIServiceProtocol, _ variable: String?) {
        invalidateTest()
        address = wire.suggestedEndpoint(endpoint)
        model = name
        apiWire = wire
        apiStreaming = false
        variableHint = variable
        key = ""
        serviceKey = ""
        retainPrevious = true
        mode = .api
    }

    private func openDetectedAPI() {
        let hints = codexOptions.hints(FileManager.default.homeDirectoryForCurrentUser)
        let base = terminalBase ?? hints.endpoint?.absoluteString ?? ""
        openServiceAPI(base, hints.model, AIServiceProtocol.infer(base) ?? hints.wire ?? .responses, hints.keyVariable)
    }

    private func refreshCodex() {
        guard codexOptions.follow != nil, !connectionTest.busy, !codexLocal.busy, !codexNetwork.busy,
              serviceKey.isEmpty else { return }
        do {
            let updated = try codexOptions.refreshed(FileManager.default.homeDirectoryForCurrentUser)
            if updated != codexOptions { invalidateTest(); codexOptions = updated }
        } catch {
            invalidateTest()
            report(error.localizedDescription, failed: true)
        }
    }

    private func followCodex(initial: Bool = false) {
        do {
            var draft = codexOptions
            if initial {
                let info = try AICodexImport(environment: ProcessInfo.processInfo.environment)
                terminalBase = info.serviceAddress
                terminalService = info.customService
                terminalKey = info.environmentKey
                draft = try info.draft()
                if info.customService && terminalBase == nil { throw AIModelError.codex(.serviceURL) }
            }
            let next = try draft.following(FileManager.default.homeDirectoryForCurrentUser,
                                           terminal: terminalBase, saved: savedServices)
            invalidateTest()
            serviceKey = ""
            codexOptions = next
            if !initial && next.follow?.source == .pending { showCodexSettings = true }
        } catch {
            if !initial || (error as? AIModelError) != .codex(.missing) {
                if initial { terminalService = true }
                report(error.localizedDescription, failed: true)
            }
        }
    }

    private func chooseService(custom: Bool) {
        invalidateTest()
        serviceKey = ""
        let hints = codexOptions.hints(FileManager.default.homeDirectoryForCurrentUser)
        var draft = codexOptions
        draft.follow = nil
        if custom {
            if hints.wire == .chat || hints.unsupported || AIServiceProtocol.infer(terminalBase ?? hints.endpoint?.absoluteString ?? "") == .chat { openDetectedAPI(); return }
            draft.service = AICodexService(address: terminalBase ?? hints.endpoint?.absoluteString ?? "")
            draft.model = hints.model
            draft.effort = hints.effort
        } else {
            draft.service = nil
            draft.model = ""
            draft.effort = ""
        }
        codexOptions = draft
    }

    @ViewBuilder private var serviceMenu: some View {
        Menu {
            Button(studioText("跟随 Codex 配置")) { followCodex() }
            Button(studioText("OpenAI 官方服务")) { chooseService(custom: false) }
            Button(studioText("配置自定义 Codex 服务")) {
                chooseService(custom: true)
                if mode == .agentCLI { showCodexSettings = true }
            }
            Button(studioText("转到模型 API 配置"), action: openDetectedAPI)
            if !savedServices.isEmpty {
                Divider()
                ForEach(savedServices, id: \.options.service?.identity) { saved in
                    Button(AIProviderConfiguration.agentCLI(saved).selectionLabel + " · " +
                           String((saved.options.service?.identity?.uuidString ?? "OpenAI").prefix(6))) {
                        guard let cli = AIAgentCLIInstallation(tool: .codex, path: saved.path), cli.canConnect else {
                            report(AIModelError.agentCLIChanged.localizedDescription, failed: true)
                            return
                        }
                        invalidateTest()
                        serviceKey = ""
                        selectedAgent = cli
                        manualInstallation = cli
                        codexOptions = saved.options
                        terminalBase = saved.options.follow?.terminalBase
                        refreshCodex()
                    }
                }
            }
        } label: {
            Text(studioText("模型服务") + " · " + (codexOptions.service?.origin ?? "OpenAI"))
        }.accessibilityIdentifier("codexServicePicker")
    }

    private func testAgent(only: Bool) {
        onlyTesting = only
        if selectedAgent?.tool == .codex,
           connectionTest.needsOfficialConfirmation(options: codexOptions, home: FileManager.default.homeDirectoryForCurrentUser,
                                                    customService: terminalService, testOnly: only) {
            confirmOfficial = true
            return
        }
        startAgent()
    }

    private func currentDraft() throws -> AIProviderConfiguration {
        switch mode {
        case .api: return .api(try apiDraft().configuration)
        case .cli: return .cli(try cliDraft())
        case .agentCLI:
            guard let selectedAgent else { throw AIModelError.agentCLIUnsupported }
            #if DESKTOP_GUI_REGRESSION
            if let fixture = DesktopGUIRegression.agentFixture, fixture.configuration.path == selectedAgent.path,
               fixture.configuration.options == codexOptions { return .agentCLI(fixture.configuration) }
            #endif
            return .agentCLI(try .init(installation: selectedAgent, options: codexOptions))
        }
    }

    private var draftIsEffective: Bool {
        guard let effective, let current = try? currentDraft(), effective == current else { return false }
        return mode != .agentCLI || serviceKey.isEmpty
    }

    private var canApply: Bool {
        guard connectionTest.state == .verified, let current = try? currentDraft() else { return false }
        return connectionTest.verifiedIdentity?.matches(current) == true
    }

    private func persist(_ provider: AIProviderConfiguration, toCluster: Bool, retainAPI: Bool = false) -> Bool {
        let success: Bool
        if toCluster {
            guard let cluster, testedCluster == AIPrivacyPolicy.key(cluster) else { return false }
            success = workbench.applyAIProvider(provider, to: cluster)
        } else {
            success = workbench.saveAIProvider(provider, retainAPI: retainAPI)
        }
        if success {
            appliedToCluster = toCluster
            recordVerification(provider)
        }
        return success
    }

    private func saveAgent(_ config: AIAgentCLIConfiguration, toCluster: Bool) -> Bool {
        if let service = config.options.service {
            guard let endpoint = try? service.configuration(model: config.options.model) else { return false }
            var staged = endpoint
            do {
                if !serviceKey.isEmpty { staged.credentialID = try AIModelCredentials.store(serviceKey, endpoint: endpoint.endpoint) }
                let updated = try staged.credentialID.map { try config.withServiceCredential($0) } ?? config
                guard persist(.agentCLI(updated), toCluster: toCluster) else { throw AIModelError.saveFailed }
                codexOptions = updated.options
                serviceKey = ""
            } catch {
                if !serviceKey.isEmpty && staged.credentialID != endpoint.credentialID {
                    do { try AIModelCredentials.remove(staged) }
                    catch { rememberUnused(unusedCredentials + [staged]) }
                }
                return false
            }
        } else if !persist(.agentCLI(config), toCluster: toCluster) { return false }
        betaPreferences.setEnabled(true, for: .aiAssistant)
        return true
    }

    private func startAgent() {
        guard let selectedAgent, !scanning, !connectionTest.busy, !codexLocal.busy, !codexNetwork.busy else { return }
        status = nil
        testedCluster = clusterKey
        let activate: (AIAgentCLIConfiguration) -> Bool = { saveAgent($0, toCluster: false) }
        #if DESKTOP_GUI_REGRESSION
        if let fixture = DesktopGUIRegression.agentFixture {
            guard selectedAgent.path == fixture.configuration.path else { return }
            connectionTest.run(fixture, testOnly: onlyTesting, save: activate)
            return
        }
        #endif
        connectionTest.start(selectedAgent, options: codexOptions, draftKey: serviceKey, testOnly: onlyTesting, save: activate)
    }

    // Outside the scrolling form so both the action and its outcome stay in view.
    private var footerTitle: String {
        switch mode {
        case .agentCLI:
            if selectedAgent?.tool == .codex, let service = codexOptions.service {
                "Codex · " + service.origin
            } else { selectedAgent?.tool.title ?? mode.title }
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

    private var connectionActions: some View {
        StudioAIConnectionActions(mode: mode, canTest: mode != .agentCLI || (!scanning && selectedAgent?.canConnect == true),
            canApply: canApply, cluster: cluster?.context.name, primaryTitle: agentTestLabel,
            agentPath: scanning ? nil : selectedAgent?.path,
            testOnly: { if mode == .agentCLI { testAgent(only: true) } else { testDraft(enable: false) } },
            testAndEnable: { if mode == .agentCLI { testAgent(only: false) } else { testDraft(enable: true) } },
            applyDefault: save, applyCluster: { save(approved: nil, toCluster: true) })
    }

    private var connectionFooter: some View {
        VStack(alignment: .trailing, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(studioText("草稿")).font(.caption).foregroundStyle(.secondary)
                    AIProviderLabel(title: footerTitle, brand: footerBrand, fallback: mode == .api ? "network" : "terminal")
                        .lineLimit(1).truncationMode(.middle)
                    if let version = connectionTest.version { Text(verbatim: version).foregroundStyle(.secondary) }
                    if !connectionTest.busy && connectionTest.elapsed > 0 {
                        Text(studioText("\(connectionTest.elapsed) 秒")).foregroundStyle(.secondary)
                    }
                }.font(.callout.weight(.medium))
                if (mode == .agentCLI && selectedAgent?.tool == .codex && codexOptions.service?.address.hasPrefix("http://") == true)
                    || (mode == .api && address.trimmed.lowercased().hasPrefix("http://")) {
                    StudioHTTPWarning()
                }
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
            } else {
                connectionActions
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityIdentifier(mode == .agentCLI ? "aiAgentFooter" : "aiDraftFooter")
    }

    @ViewBuilder private var connectionStatus: some View {
        if let status {
            Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.orange : Color.green)
        } else {
            switch connectionTest.state {
            case .idle:
                if mode == .agentCLI && selectedAgent == nil {
                    Text(studioText("请选择可用的 CLI。")).foregroundStyle(.secondary)
                } else {
                    Text((draftIsEffective ? "" : studioText("已修改，待验证。") + " ") +
                         studioText("仅测试使用模拟数据，不切换接入。测试并启用会更新全局默认。"))
                        .foregroundStyle(.secondary)
                }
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
                    let failure = issue == .codex(.rejected) ? studioText("模型服务拒绝认证") : stage.failureTitle
                    Label(mode == .cli && stage == .response ? studioText("离线推理失败") : failure,
                          systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    if mode == .agentCLI && selectedAgent?.tool == .codex {
                        let authentication = stage == .login || issue == .codex(.rejected) || issue == .codex(.refresh)
                        let action = authentication ? studioText("检查认证来源") : studioText("查看脱敏详情")
                        Button(AICodexDiagnostics(issue).code + " · " + action) {
                            showCodexSettings = true
                        }.buttonStyle(.link).accessibilityIdentifier("aiCodexTroubleshoot")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.agentHelp, action: { showCodexSettings = true }) }
                        #endif
                    } else {
                        let problem = mode == .api && apiPreset == nil ? AICodexService.issue(issue) : issue
                        let label = problem != issue ? AICodexDiagnostics(problem).code + " · " : ""
                        Text(label + problem.localizedDescription).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            case .verified:
                Label(canApply ? studioText("完整测试通过，尚未切换接入。") : studioText("配置已变化，请重新测试。"),
                      systemImage: canApply ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(canApply ? Color.green : Color.orange)
            case .enabled:
                Label(appliedToCluster ? studioText("已应用到当前集群，全局默认未变。") : studioText("已保存并设为默认接入。"),
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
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
                Button(studioText("重新检测")) { invalidateTest(); scanRevision += 1 }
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
            if selectedAgent?.tool == .codex || selectedAgent == nil || !agentInstallations.contains(where: { $0.tool == .codex && $0.canConnect }) {
                Button(studioText("Codex 环境与排障")) { showCodexSettings = true }
                    .accessibilityIdentifier("aiCodexSettings")
            }
            if selectedAgent?.tool == .codex {
                serviceMenu
                if let follow = codexOptions.follow {
                    Text(studioText("跟随 Codex 配置") + " · " + follow.source.title)
                        .font(.caption).foregroundStyle(.secondary)
                    if follow.source == .pending && serviceKey.isEmpty {
                        Button(studioText("核对地址并授权")) { showCodexSettings = true }
                    }
                }
                if let service = codexOptions.service {
                    Text(verbatim: service.origin + " · " + codexOptions.model).font(.caption).textSelection(.enabled)
                }
            }
            if selectedAgent?.tool != .codex || codexOptions.service == nil {
                Text(studioText("复用 CLI 登录。日常诊断只发送你确认的请求内容。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selectedAgent?.tool == .claude {
                Text(studioText("请使用原生 Claude Code。若登录过期，请在终端打开 claude，使用 /login 后再试。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if selectedAgent?.tool == .codex {
                Text(codexOptions.service == nil ? studioText("使用官方服务和现有登录。测试发送模拟数据，可能占用模型额度。") :
                     studioText("测试会向上方选定的自定义服务发送模拟数据，可能消耗额度。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func agentRow(_ installation: AIAgentCLIInstallation) -> some View {
        let selected = selectedAgent?.id == installation.id
        let active = isEnabled && selected && draftIsEffective
        return HStack(spacing: 9) {
            AIProviderMark(brand: installation.tool.brand, size: 21)
                .padding(6)
                .background(installation.tool.brand.tint.opacity(0.13), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(installation.tool.title).fontWeight(.medium)
                    if installation.tool == .codex {
                        if installation.origin != "CLI" {
                            Text(verbatim: installation.origin).font(.caption).foregroundStyle(.secondary)
                        }
                        if verifiedInstallations.contains(installation.executable) {
                            Image(systemName: "checkmark.shield").foregroundStyle(.green)
                                .help(studioText("已验证官方签名"))
                        }
                    }
                }
                Text(verbatim: installation.executable.lastPathComponent).font(.caption).foregroundStyle(.secondary)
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
        .help(installation.origin + " · " + installation.executable.lastPathComponent)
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
        var configuration = try AIModelConfiguration(address: address, model: model, wire: apiWire, streaming: apiStreaming)
        if !key.isEmpty {
            try AIModelCredentials.validate(key.trimmed)
            return (configuration, key.trimmed)
        }
        if configuration.endpoint.absoluteString == draftProfile?.endpoint.absoluteString {
            configuration.credentialID = draftProfile?.credentialID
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

    private func save(approved: APIKeyReplacement?, toCluster: Bool = false) {
        guard !connectionTest.busy, approved == nil || mode == .api else { return }
        guard canApply, !toCluster || (cluster != nil && clusterKey == testedCluster) else {
            invalidateTest()
            report(studioText("配置已变化，请重新测试。"), failed: true)
            return
        }
        do {
            switch mode {
            case .agentCLI:
                guard case .agentCLI(let current) = try currentDraft() else { return }
                connectionTest.applyVerifiedAgent(current) {
                    let saved = saveAgent($0, toCluster: toCluster)
                    if !saved { report(AIModelError.saveFailed.localizedDescription, failed: true) }
                    return saved
                }
                return
            case .api:
                let draft = try apiDraft()
                let shared = saved?.credentialID.map { sharedCredentialIDs.contains($0) } == true
                let keep = toCluster || draftProfile != saved || (draft.key != nil && (retainPrevious || shared))
                let replacing = draft.key == nil ? draftProfile : (keep ? nil : saved)
                if approved == nil, let target = APIKeyReplacement(saved: replacing, destination: draft.configuration) {
                    keyConfirmation = .replace(target)
                    return
                }
                if let cleanup = try APIKeyReplacement.save(draft.configuration, key: draft.key, saved: replacing, approved: approved,
                    store: AIModelCredentials.store, persist: { persist(.api($0), toCluster: toCluster, retainAPI: keep) }, remove: AIModelCredentials.remove) {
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
                guard try persist(.cli(cliDraft()), toCluster: toCluster) else { throw AIModelError.saveFailed }
            }
            if mode == .api {
                self.key = ""
                apiProfile = nil
                retainPrevious = false
            }
            betaPreferences.setEnabled(true, for: .aiAssistant)
            invalidateTest()
            report(toCluster ? studioText("已应用到当前集群，全局默认未变。") : studioText("已保存并设为默认接入。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private var unusedCredentials: [AIModelConfiguration] {
        let entries = (try? JSONDecoder().decode([AIModelConfiguration].self, from: pendingCleanup)) ?? []
        let retained = Set((workbench.preferences.aiAlternateModels ?? []).compactMap(\.credentialID))
        return entries.filter { item in
            guard let id = item.credentialID else { return false }
            return id != saved?.credentialID && !retained.contains(id) && !sharedCredentialIDs.contains(id)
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
            guard !sharedCredentialIDs.contains(target.id) else {
                report(studioText("此密钥仍由集群使用，请先更换集群接入。"), failed: true)
                return
            }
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
        codexLocal.reset()
        codexNetwork.reset()
        testedCluster = nil
        appliedToCluster = false
        status = nil
    }

    private func testDraft(enable: Bool) {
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
            testedCluster = clusterKey
            let identity = try AIConnectionIdentity(draft)
            connectionTest.testDraft(client, identity: identity) {
                guard let live = try? currentDraft(), identity.matches(live) else {
                    invalidateTest()
                    report(studioText("配置已变化，请重新测试。"), failed: true)
                    return
                }
                if enable { save() }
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

private struct StudioAIInspectionSettings: View {
    let assistantEnabled: Bool
    let offline: AILocalCLIConfiguration?
    @AppStorage(AIAutoInspection.enabledKey) private var enabled = false
    @AppStorage(AIAutoInspection.offlineKey) private var approved = ""

    private var identity: String? {
        guard let offline else { return nil }
        return try? AIConnectionIdentity(.cli(offline)).digest
    }

    var body: some View {
        Section(studioText("自动巡检与主动分析")) {
            Toggle(studioText("启用自动巡检"), isOn: Binding(get: { enabled }, set: { value in
                enabled = value
                if !value { approved = "" }
            }))
            .accessibilityIdentifier("aiAutoInspectionEnabled")
            .disabled(!assistantEnabled && !enabled)
            Text(studioText("每 5 分钟只读检查所有未最小化工作台的当前集群和命名空间。发现新的异常或异常变化时，在 AI 会话中提供本机排查建议。巡检独立于自动刷新，不调用联网模型。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !assistantEnabled {
                Text(studioText("AI 助手已关闭，巡检已暂停。")).font(.caption).foregroundStyle(.secondary)
            } else if enabled {
                let digest = identity
                Toggle(studioText("允许自动调用离线 CLI 分析异常"), isOn: Binding(
                    get: { !approved.isEmpty && digest == approved },
                    set: { approved = $0 ? (digest ?? "") : "" }))
                    .accessibilityIdentifier("aiAutoInspectionOffline")
                    .disabled(digest == nil)
                if let offline, digest != nil {
                    LabeledContent(studioText("已保存的离线 CLI"), value: offline.executable.path)
                    Text(studioText("仅在工作台使用此离线配置时自动分析概览摘要。执行文件、参数或模型发生变化后需重新授权。"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(studioText("请先配置并保存离线 CLI。")).font(.caption).foregroundStyle(.secondary)
                }
                if !approved.isEmpty && digest != approved {
                    Button(studioText("撤销旧配置的自动分析授权")) { approved = "" }
                }
            }
        }
    }
}
