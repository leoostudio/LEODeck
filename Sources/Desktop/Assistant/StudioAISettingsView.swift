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

    @Environment(\.colorScheme) private var scheme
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
    private var saved: AIModelConfiguration? { workbench.preferences.aiModel }
    private var savedAPIs: [AIModelConfiguration] {
        var profiles = workbench.preferences.aiChoices.compactMap { choice -> AIModelConfiguration? in
            if case .api(let api) = choice { return api }
            return nil
        }
        if case .api(let profile) = effective, profile.credentialID != nil, !profiles.contains(profile) {
            profiles.append(profile)
        }
        return profiles
    }
    private var draftProfile: AIModelConfiguration? {
        guard let apiProfile else { return saved }
        // A removed profile must not silently use another account on the same endpoint.
        return savedAPIs.contains(apiProfile) ? apiProfile : nil
    }
    private var cluster: DesktopConnection? { workbench.activeContext.flatMap(workbench.connection(for:)) }
    private var clusterKey: String? { cluster.map { AIPrivacyPolicy.key($0) } }
    private var effective: AIProviderConfiguration? { workbench.preferences.aiProvider(for: cluster) }
    private var hasOverride: Bool { clusterKey.flatMap { workbench.preferences.aiClusterProviders?[$0] } != nil }
    private var sharedCredentialIDs: Set<UUID> {
        // A cluster can pin a saved profile by ID or keep an independent snapshot.
        let preferences = workbench.preferences
        let assigned = Set((preferences.aiClusterProviders ?? [:]).values)
        let retained = preferences.aiChoices.filter { assigned.contains($0.selectionID) }
            + (preferences.aiClusterOverrides ?? [:]).values
        return Set(retained.compactMap { provider in
            switch provider {
            case .api(let item): item.credentialID
            case .agentCLI(let agent): agent.options.service?.credentialID
            case .cli: nil
            }
        })
    }
    private var mustRetainSavedAPI: Bool {
        draftProfile != saved || saved?.credentialID.map { sharedCredentialIDs.contains($0) } == true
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
        verificationData = identity.record(in: verificationData, at: connectionTest.finishedAt ?? Date())
    }
    private var removableKey: SavedAPIKeyRemoval? {
        guard draftProfile == saved else { return nil }
        return SavedAPIKeyRemoval(saved: saved, address: address)
    }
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
            settingsHeader
                .padding(.horizontal, 20)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            settingsForm.frame(maxHeight: .infinity)
            Divider().padding(.horizontal, 20)
            connectionFooter
                .padding(.horizontal, 20)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
    }

    private var connectionChecks: [String] {
        var lines = [cluster?.context.name ?? studioText("全局默认")]
        if let effective {
            lines.append(studioText("当前生效") + " · " + effective.connectionSummary)
            lines.append(verifiedAt.map { studioText("此接入上次验证于 \($0.formatted())") }
                ?? studioText("当前接入没有匹配的验证记录。"))
        }
        switch connectionTest.state {
        case .failed(let stage, let error):
            lines.append(stage.failureTitle + " · " + error.localizedDescription)
        case .running(let stage): lines.append(stage.title)
        case .verified:
            lines.append(canApply ? studioText("完整测试通过，尚未切换接入。") : studioText("配置已变化，请重新测试。"))
        default: lines.append(studioText("核对所选服务、模型与访问方式。仅在点击测试时发起连接测试。"))
        }
        if UserDefaults.standard.bool(forKey: AIAutoInspection.enabledKey) {
            let approved = UserDefaults.standard.string(forKey: AIAutoInspection.offlineKey) ?? ""
            let offline = workbench.preferences.aiLocalCLI.flatMap { try? AIConnectionIdentity(.cli($0)).digest }
            lines.append(!approved.isEmpty && approved == offline
                ? studioText("巡检已获准使用当前离线 CLI。") : studioText("巡检只提供本机建议，未授权当前离线 CLI。"))
        }
        lines.append(UserDefaults.standard.integer(forKey: AIConversationArchive.daysKey) == 0
            ? studioText("会话与隐私") + " · " + studioText("仅内存")
            : studioText("会话存档解锁失败时请核对本机钥匙串，重新测试模型不会解锁存档。"))
        return lines
    }

    private var settingsHeader: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text(StudioSettingsSection.aiAssistant.title)
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("Beta")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: .rect(cornerRadius: 5))
                Spacer()
                if isEnabled {
                    DesktopLocalGuide(label: studioText("查看连接诊断"), lines: connectionChecks)
                }
                Toggle(isOn: Binding(get: { isEnabled }, set: {
                    betaPreferences.setEnabled($0, for: .aiAssistant)
                })) {
                    Text(studioText(isEnabled ? "已启用" : "已关闭"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .accessibilityLabel(studioText("AI 助手"))
                .accessibilityIdentifier("aiSettingsEnabled")
            }
            StudioAIConnectionSummary(cluster: cluster?.context.name, override: hasOverride, enabled: isEnabled,
                                      effective: effective, verified: verifiedAt)
            if hasOverride {
                HStack {
                    if let current = workbench.preferences.aiProvider {
                        AIProviderLabel(title: studioText("全局默认") + " · " + current.shortTitle, brand: current.brand,
                                        fallback: current.mode == .cli ? "terminal" : "network")
                            .lineLimit(1).truncationMode(.middle)
                            .help(current.connectionSummary)
                    }
                    Spacer(minLength: 4)
                    if let cluster {
                        Button(studioText("跟随默认设置")) {
                            if !workbench.selectAIProvider("", for: cluster) {
                                report(AIModelError.saveFailed.localizedDescription, failed: true)
                            }
                        }
                        .buttonStyle(.link).fixedSize()
                        .disabled(connectionTest.busy)
                    }
                }
                .font(.callout)
            }
            Picker(studioText("接入方式"), selection: $mode) {
                ForEach(AIConnectionMode.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .disabled(connectionTest.busy)
            .accessibilityIdentifier("aiConnectionMode")
        }
    }

    private var settingsForm: some View {
        Form {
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
            Section {
                StudioAIInspectionSettings(assistantEnabled: isEnabled, offline: workbench.preferences.aiLocalCLI)
                StudioConversationStorage()
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.vertical, 0, for: .scrollContent)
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
            apiProfile = saved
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
        .onChange(of: mode) {
            invalidateTest()
            if mode == .agentCLI, selectedAgent?.tool == .codex { refreshCodex() }
        }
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
            if let target = removableKey {
                if sharedCredentialIDs.contains(target.id) {
                    Text(studioText("此密钥仍由集群使用，请先更换集群接入。")).foregroundStyle(.secondary)
                } else {
                    Button(studioText("移除 \(target.host) 的本地密钥…"), role: .destructive) {
                        keyConfirmation = .remove(target)
                    }
                    .accessibilityIdentifier("aiRemoveSavedKey")
                }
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

    @ViewBuilder private var apiFields: some View {
        Section {
            StudioAIProviderPicker(selection: apiPreset, profiles: savedAPIs, choose: apply, load: loadAPIProfile)
        }
        Section {
            TextField(studioText("模型名称"), text: setting($model))
                .accessibilityIdentifier("aiModel")
            TextField(studioText("API 请求地址"), text: Binding(get: { address }, set: { value in
                guard value.trimmed != address.trimmed else { address = value; return }
                resetAPICredentials()
                apiStreaming = false
                address = value
                invalidateTest()
            }), prompt: Text("https://ai.example.com/v1/chat/completions"))
                .accessibilityIdentifier("aiEndpoint")
            SecureField("API Key", text: setting($key), prompt: Text(studioText(canReuseKey ? "已保存，可输入新密钥替换" : "输入 API Key")))
                .accessibilityIdentifier("aiAPIKey")
            StudioTerminalKeyImport(address: address, hint: variableHint, key: setting($key)).id(address)
            if saved?.credentialID != nil && !key.trimmed.isEmpty {
                let required = mustRetainSavedAPI
                Toggle(studioText("保留原 API 配置和密钥，另存为新配置"), isOn: required ? .constant(true) : $retainPrevious)
                    .disabled(required)
                    .accessibilityIdentifier("aiRetainAPI")
            }
            apiAdvancedFields
            Text(studioText("填写完整的 HTTP 或 HTTPS 请求地址。保存后密钥将存入钥匙串。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var apiAdvancedFields: some View {
        let supportsStreaming = address.trimmed.lowercased().hasPrefix("https://")
        let streamState = apiStreaming ? studioText("流式开启") : studioText("流式关闭")
        return DisclosureGroup {
            Picker(studioText("接口协议"), selection: Binding(get: { apiWire }, set: { wire in
                if wire != apiWire {
                    if AIServiceProtocol.infer(address) != nil {
                        address = wire.suggestedEndpoint(address)
                        resetAPICredentials()
                    }
                    apiWire = wire
                    apiStreaming = false
                    key = ""
                    invalidateTest()
                }
            })) {
                ForEach(AIServiceProtocol.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }.accessibilityIdentifier("aiServiceProtocol")
            if supportsStreaming {
                Toggle(studioText("接收流式响应（SSE）"), isOn: Binding(get: { apiStreaming }, set: { apiStreaming = $0; invalidateTest() }))
                    .accessibilityIdentifier("aiAPIStreaming")
                if apiStreaming {
                    Text(studioText("仅对支持 SSE 的服务开启。收到首段内容后更新状态，核验完整回复后显示。失败不会自动重发。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } label: {
            HStack {
                Text(studioText("高级设置"))
                Spacer(minLength: 8)
                Text(verbatim: supportsStreaming ? apiWire.title + " · " + streamState : apiWire.title)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("aiAPIAdvanced")
    }

    private func resetAPICredentials() {
        key = ""
        retainPrevious = false
        variableHint = nil
        apiProfile = nil
    }

    private func loadAPIProfile(_ profile: AIModelConfiguration) {
        guard savedAPIs.contains(profile) else {
            report(AIModelError.saveFailed.localizedDescription, failed: true)
            return
        }
        guard profile != apiProfile || profile.endpoint.absoluteString != address.trimmed else { return }
        invalidateTest()
        resetAPICredentials()
        apiProfile = profile
        address = profile.endpoint.absoluteString
        model = profile.model
        apiWire = profile.wire
        apiStreaming = profile.streaming
    }

    private func apply(_ preset: AIAPIPreset?) {
        // Re-selecting a highlighted tile should leave an edited or verified draft intact.
        guard preset != apiPreset else { return }
        resetAPICredentials()
        apiWire = .chat
        apiStreaming = false
        address = preset?.endpoint ?? ""
        model = preset?.model ?? ""
        invalidateTest()
    }

    private var agentInstallations: [AIAgentCLIInstallation] {
        guard let manualInstallation else { return installations }
        return [manualInstallation] + installations.filter { $0.id != manualInstallation.id }
    }

    private var agentTestLabel: String {
        if connectionTest.state == .failed(.save, .agentSave) { return studioText("重试保存") }
        if isEnabled && draftIsEffective && effective == workbench.preferences.aiProvider { return studioText("重新测试") }
        return studioText("测试并设为全局默认")
    }

    private var savedServices: [AIAgentCLIConfiguration] {
        workbench.preferences.aiChoices.compactMap { choice in
            if case .agentCLI(let agent) = choice, agent.tool == .codex { return agent }
            return nil
        }
    }

    private func openServiceAPI(_ endpoint: String, _ name: String, _ wire: AIServiceProtocol, _ variable: String?) {
        invalidateTest()
        resetAPICredentials()
        address = wire.suggestedEndpoint(endpoint)
        model = name
        apiWire = wire
        apiStreaming = false
        variableHint = variable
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
        guard mode == .agentCLI, codexOptions.follow != nil, !connectionTest.busy, !codexLocal.busy, !codexNetwork.busy,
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
            Button { followCodex() } label: {
                AIProviderLabel(title: studioText("跟随 Codex 配置"), brand: .codex)
            }
            Button { chooseService(custom: false) } label: {
                AIProviderLabel(title: studioText("OpenAI 官方服务"), brand: .openAI)
            }
            Button(studioText("配置自定义 Codex 服务"), systemImage: "slider.horizontal.3") {
                chooseService(custom: true)
                if mode == .agentCLI { showCodexSettings = true }
            }
            Button(studioText("转到模型 API 配置"), systemImage: "network", action: openDetectedAPI)
            if !savedServices.isEmpty {
                Divider()
                ForEach(savedServices, id: \.options.service?.identity) { saved in
                    Button {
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
                    } label: {
                        AIProviderLabel(title: AIProviderConfiguration.agentCLI(saved).selectionLabel + " · " +
                                        String((saved.options.service?.identity?.uuidString ?? "OpenAI").prefix(6)),
                                        brand: saved.options.service == nil ? .openAI : nil, fallback: "network")
                    }
                }
            }
        } label: {
            AIProviderLabel(title: codexOptions.service?.origin ?? "OpenAI",
                            brand: codexOptions.service == nil ? .openAI : nil, fallback: "network")
                .lineLimit(1).truncationMode(.middle)
        }
        .help(codexOptions.service?.origin ?? "OpenAI")
        .accessibilityIdentifier("codexServicePicker")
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

    private var connectionActions: some View {
        StudioAIConnectionActions(mode: mode, canTest: mode != .agentCLI || (!scanning && selectedAgent?.canConnect == true),
            canApply: canApply, cluster: cluster?.context.name, primaryTitle: agentTestLabel,
            agentPath: scanning ? nil : selectedAgent?.path,
            testOnly: { if mode == .agentCLI { testAgent(only: true) } else { testDraft(enable: false) } },
            testAndEnable: { if mode == .agentCLI { testAgent(only: false) } else { testDraft(enable: true) } },
            applyDefault: save, applyCluster: { save(approved: nil, toCluster: true) })
    }

    private var connectionFooter: some View {
        let info = footerInfo.frame(maxWidth: .infinity, alignment: .leading)
        let buttons = footerButtons
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                info
                buttons.fixedSize()
            }
            VStack(alignment: .trailing, spacing: 6) {
                info
                buttons
            }
        }
        .padding(.vertical, 9)
        .accessibilityIdentifier(mode == .agentCLI ? "aiAgentFooter" : "aiDraftFooter")
    }

    @ViewBuilder private var footerButtons: some View {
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

    private var footerInfo: some View {
        let brand: AIProviderBrand? = switch mode {
        case .api: apiPreset?.brand
        case .agentCLI: selectedAgent?.tool.brand
        case .cli: nil
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                AIProviderMark(brand: brand, fallback: mode == .api ? "network" : "terminal", size: 17)
                Text(verbatim: footerTitle).font(.callout.weight(.semibold))
                    .truncationMode(.middle).help(footerTitle)
                if connectionTest.state == .idle, status == nil, mode != .agentCLI || selectedAgent != nil, !draftIsEffective {
                    Text(studioText("草稿") + " · " + studioText("待验证"))
                        .foregroundStyle(.secondary).fixedSize()
                }
                if let version = connectionTest.version { Text(verbatim: version).foregroundStyle(.secondary) }
                if !connectionTest.busy && connectionTest.elapsed > 0 {
                    Text(studioText("\(connectionTest.elapsed) 秒")).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            if (mode == .agentCLI && selectedAgent?.tool == .codex && codexOptions.service?.address.hasPrefix("http://") == true)
                || (mode == .api && address.trimmed.lowercased().hasPrefix("http://")) {
                StudioHTTPWarning()
            }
            connectionStatus
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("aiSettingsStatus")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.agentStatusProbe(connectionTest.state) }
                #endif
        }
        .font(.caption)
    }

    @ViewBuilder private var connectionStatus: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        if let status {
            Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? palette.warning : palette.positive)
        } else {
            switch connectionTest.state {
            case .idle:
                if mode == .agentCLI && selectedAgent == nil {
                    Text(studioText("请选择可用的 CLI。")).foregroundStyle(.secondary)
                } else {
                    Text(mode == .cli ? studioText("仅测试不会切换接入。") : studioText("测试使用模拟数据，可能消耗额度。"))
                        .foregroundStyle(palette.muted)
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
                          systemImage: "exclamationmark.circle").foregroundStyle(palette.warning)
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
                    .foregroundStyle(canApply ? palette.positive : palette.warning)
            case .enabled:
                Label(appliedToCluster ? studioText("已应用到当前集群，全局默认未变。") : studioText("已保存并设为默认接入。"),
                      systemImage: "checkmark.circle.fill").foregroundStyle(palette.positive)
            case .cancelled:
                Text(studioText("测试已取消，原设置保持不变。")).foregroundStyle(.secondary)
            }
        }
    }

    private var agentFields: some View {
        let groups = Dictionary(grouping: agentInstallations, by: \.canConnect)
        let available = groups[true] ?? []
        let others = groups[false] ?? []
        return Section(studioText("已安装的 AI CLI")) {
            if scanning {
                ProgressView(studioText("正在检测 CLI…")).controlSize(.small)
            } else if available.isEmpty && others.isEmpty {
                Text(studioText("未找到支持识别的 AI CLI。可手动选择 Codex 或 Claude Code。"))
                    .foregroundStyle(.secondary)
            }
            if !available.isEmpty {
                LazyVGrid(columns: [GridItem(available.count == 1 ? .flexible() : .adaptive(minimum: 224), spacing: 8)],
                          spacing: 8) {
                    ForEach(available) { installation in
                        agentCard(installation)
                    }
                }
                .padding(.vertical, 2)
            }
            if !others.isEmpty {
                DisclosureGroup(studioText("其他安装（\(others.count)）")) {
                    ForEach(others) { installation in
                        HStack(spacing: 9) {
                            installationLabel(installation)
                            Spacer(minLength: 0)
                            if !installation.tool.supportsDiagnosis, let preset = installation.tool.relatedAPI {
                                Button(studioText("使用 \(preset.title) API")) { apply(preset); mode = .api }
                                    .controlSize(.small)
                                    .accessibilityIdentifier("aiDiscoveredPreset." + installation.tool.rawValue)
                            } else {
                                Text(studioText(installation.tool.supportsDiagnosis ? "需要原生版本" : "仅检测到安装"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                        .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                    }
                }
            }
            if let savedAgent, (try? savedAgent.validate()) == nil, !scanning {
                Label(AIModelError.agentCLIChanged.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button(studioText("重新检测"), systemImage: "arrow.clockwise") { invalidateTest(); scanRevision += 1 }
                    .disabled(scanning)
                    .accessibilityIdentifier("aiRescanCLI")
                Spacer(minLength: 4)
                Menu(studioText("手动选择 CLI…")) {
                    ForEach(AIAgentCLI.allCases.filter(\.supportsDiagnosis)) { tool in
                        Button { manualTool = tool; choosingAgent = true } label: {
                            AIProviderLabel(title: tool.title, brand: tool.brand)
                        }
                    }
                }
                .fixedSize()
            }
            .controlSize(.small)
            if selectedAgent?.tool == .codex {
                codexServiceFields
            }
            if selectedAgent?.tool == .codex || selectedAgent == nil || !available.contains(where: { $0.tool == .codex }) {
                Button(studioText("Codex 环境与排障"), systemImage: "wrench.and.screwdriver") { showCodexSettings = true }
                    .accessibilityIdentifier("aiCodexSettings")
            }
            agentNotes
        }
    }

    private var codexServiceFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent(studioText("模型服务")) { serviceMenu }
            if let follow = codexOptions.follow {
                Text(studioText("跟随 Codex 配置") + " · " + follow.source.title)
                    .font(.caption).foregroundStyle(.secondary)
                if follow.source == .pending && serviceKey.isEmpty {
                    Button(studioText("核对地址并授权")) { showCodexSettings = true }
                }
            }
            if let service = codexOptions.service {
                Text(verbatim: service.origin + " · " + codexOptions.model)
                    .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var agentNotes: some View {
        VStack(alignment: .leading, spacing: 4) {
            if selectedAgent?.tool != .codex || codexOptions.service == nil {
                Text(studioText("复用 CLI 登录。日常诊断只发送你确认的请求内容。"))
            }
            if selectedAgent?.tool == .claude {
                Text(studioText("请使用原生 Claude Code。若登录过期，请在终端打开 claude，使用 /login 后再试。"))
            } else if selectedAgent?.tool == .codex {
                Text(codexOptions.service == nil ? studioText("使用官方服务和现有登录。测试发送模拟数据，可能占用模型额度。") :
                     studioText("测试会向上方选定的自定义服务发送模拟数据，可能消耗额度。"))
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func agentCard(_ installation: AIAgentCLIInstallation) -> some View {
        let selected = selectedAgent?.id == installation.id
        return Button {
            selectedAgent = installation
            status = nil
        } label: {
            installationLabel(installation, active: isEnabled && selected && draftIsEffective)
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                .padding(.vertical, 10).padding(.leading, 12).padding(.trailing, 28)
                .aiProviderTile(selected: selected)
                .overlay(alignment: .trailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14)).foregroundStyle(Color.accentColor)
                            .padding(7).accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
    }

    private func installationLabel(_ installation: AIAgentCLIInstallation, active: Bool = false) -> some View {
        let binary = installation.executable.lastPathComponent
        let detail = installation.origin == "CLI" ? binary : installation.origin + " · " + binary
        return HStack(spacing: 10) {
            AIProviderMark(brand: installation.tool.brand, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(installation.tool.title).fontWeight(.medium)
                    if installation.tool == .codex && verifiedInstallations.contains(installation.executable) {
                        Image(systemName: "checkmark.shield").foregroundStyle(.green)
                            .accessibilityLabel(studioText("已验证官方签名"))
                            .help(studioText("已验证官方签名"))
                    }
                }
                HStack(spacing: 5) {
                    if active {
                        Text(studioText("当前使用")).foregroundStyle(WorkbenchPalette(scheme: scheme).positive).fixedSize()
                    }
                    Text(verbatim: detail).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.caption)
            }
        }
        .help(installation.origin + " · " + installation.executable.path)
    }

    private var cliFields: some View {
        Section(studioText("离线 CLI")) {
            cliFileField(studioText("CLI 可执行文件"), path: setting($executable), identifier: "aiCLIExecutable",
                         choose: studioText("选择可执行文件…"), presented: $choosingExecutable, type: .item)
            cliFileField(studioText("GGUF 模型文件（可选）"), path: setting($modelPath), identifier: "aiCLIModel",
                         choose: studioText("选择模型文件…"), presented: $choosingModel, type: UTType(filenameExtension: "gguf") ?? .data)
            DisclosureGroup {
                TextEditor(text: setting($arguments))
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 72)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    .accessibilityLabel(studioText("CLI 参数（每行一个）"))
                    .accessibilityIdentifier("aiCLIArguments")
                Text(studioText("每行一个参数，无需引号。可用 {model} 或 --model={model} 传入模型路径。CLI 需从标准输入读取请求并输出诊断 JSON。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } label: {
                HStack {
                    Text(studioText("CLI 参数（每行一个）"))
                    Spacer()
                    Text(parameters.count, format: .number).foregroundStyle(.secondary)
                }
            }
            if !modelPath.trimmed.isEmpty && !AILocalCLIConfiguration.referencesModel(parameters, modelPath: modelPath.trimmed) {
                Label(studioText("已选择模型，但参数中没有路径。需要传入路径时，请添加 {model} 或 --model={model}。"),
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Label(studioText("CLI 在离线隔离环境中运行，只能读取指定模型和运行所需文件。"), systemImage: "lock.shield")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func cliFileField(_ title: String, path: Binding<String>, identifier: String, choose: String,
                              presented: Binding<Bool>, type: UTType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Button(choose, systemImage: "folder") { presented.wrappedValue = true }
                    .controlSize(.small)
                    .fileImporter(isPresented: presented, allowedContentTypes: [type]) { result in
                        if case .success(let url) = result { path.wrappedValue = url.path }
                    }
            }
            TextField(title, text: path)
                .labelsHidden().textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .help(path.wrappedValue.isEmpty ? title : path.wrappedValue)
                .accessibilityIdentifier(identifier)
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
        status = nil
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
                let keep = toCluster || mustRetainSavedAPI || (draft.key != nil && retainPrevious)
                let replacing = draft.key == nil ? draftProfile : (keep ? nil : saved)
                if approved == nil, let target = APIKeyReplacement(saved: replacing, destination: draft.configuration) {
                    keyConfirmation = .replace(target)
                    return
                }
                if let cleanup = try APIKeyReplacement.save(draft.configuration, key: draft.key, saved: replacing, approved: approved,
                    store: AIModelCredentials.store, persist: { persist(.api($0), toCluster: toCluster, retainAPI: keep) }, remove: AIModelCredentials.remove) {
                    rememberUnused(unusedCredentials + [cleanup.unused])
                    if cleanup.savedNewConfiguration {
                        resetAPICredentials()
                        apiProfile = saved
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
                resetAPICredentials()
                if toCluster, case .api(let applied) = effective { apiProfile = applied }
                else { apiProfile = saved }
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
            apiProfile = nil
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
        DisclosureGroup {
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
        } label: {
            LabeledContent(studioText("自动巡检")) {
                Text(enabled && !assistantEnabled ? studioText("已暂停") : studioText(enabled ? "已启用" : "已关闭"))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("aiInspectionSettings")
    }
}
