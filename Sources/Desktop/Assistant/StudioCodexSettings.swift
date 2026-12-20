import SwiftUI
import UniformTypeIdentifiers

struct StudioCodexSettings: View {
    @Binding var options: AICodexEnvironment
    @ObservedObject var test: AIConnectionTest
    @ObservedObject var local: AIConnectionTest
    @ObservedObject var network: AIConnectionTest
    @Binding var customService: Bool
    @Binding var environmentKey: Bool
    @Binding var terminalBase: String?
    @Binding var serviceKey: String
    let savedServices: [AIAgentCLIConfiguration]
    let fullAction: String
    let fullTest: (Bool) -> Void
    let scanning: Bool
    let installation: AIAgentCLIInstallation?
    let select: (AIAgentCLIInstallation) -> Void
    let api: (String, String, AIServiceProtocol, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var token: UUID?
    @State private var pending: AICodexImport?
    @State private var code: String?
    @State private var feedback: String?
    @State private var operationError: AIModelError?
    @State private var job: Task<Void, Never>?
    @State private var certificatePicker = false
    @State private var confirmLogin = false
    @State private var confirmOfficial = false
    @State private var onlyTesting = false
    @State private var showReport = false
    @State private var copied = false
    private struct EnvironmentReading: Sendable {
        let options: AICodexEnvironment
        let hints: AICodexEnvironment.Hints
        let localStore: AICodexEnvironment.Store?
        let proxyConfigured: Bool?
    }

    @State private var reading: EnvironmentReading?

    // During the debounce interval, never present the previous draft's credentials or proxy.
    private var currentReading: EnvironmentReading? { reading?.options == options ? reading : nil }
    private var hints: AICodexEnvironment.Hints { currentReading?.hints ?? .init() }
    private var localStore: AICodexEnvironment.Store? { currentReading?.localStore }
    private var proxyConfigured: Bool? { currentReading?.proxyConfigured }

    private var busy: Bool { job != nil || test.busy || local.busy || network.busy }
    private var differentService: Bool {
        options.service == nil && options.store != .dedicated && (customService || hints.customProvider)
    }

    private func result(_ probe: AIConnectionTest) -> String {
        let status: String = switch probe.state {
        case .idle: "not run"
        case .running(let stage): "running \(stage)"
        case .verified: "passed"
        case .enabled: "enabled"
        case .cancelled: "cancelled"
        case .failed(let stage, let error): "failed \(stage) " + AICodexDiagnostics(error).code
        }
        let nested = probe.nestedExecutable.map { String($0) } ?? "—"
        let storage = probe.resolvedStore?.rawValue ?? "—"
        return "\(status) · \(probe.elapsed)s · \(storage) · \(probe.loginKind?.rawValue ?? "—") · nested: \(nested)"
    }

    private var report: String {
        if installation == nil && operationError == nil { return "LEO Deck · Codex CLI · CDX-101" }
        let issue: AIModelError? = if case .failed(_, let error) = test.state { error } else { nil }
        let details = AICodexDiagnostics.report(options, version: test.version ?? local.version, steps: test.passed.map(\.title),
                                                error: issue, elapsed: test.elapsed)
        return [details, options.service == nil ? "Service: OpenAI" : "Service: custom · Responses",
                "Installation: \(installation?.origin ?? "—")",
                "Full: " + result(test), "Local: " + result(local), "Network: " + result(network),
                "Proxy configured: \(proxyConfigured.map { String($0) } ?? "—") · Custom model: \(!options.model.isEmpty)",
                "Custom service hint: \(differentService) · Terminal key hint: \(environmentKey)",
                operationError.map { "Operation: " + AICodexDiagnostics($0).code }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        feedback = nil
        operationError = nil
        job = Task { @MainActor in
            defer { token = nil; code = nil; job = nil }
            do { try await action() }
            catch {
                guard !Task.isCancelled else { return }
                let safe = error as? AIModelError ?? .cliIsolationUnavailable
                operationError = safe
                feedback = AICodexDiagnostics(safe).code + " · " + safe.localizedDescription
            }
        }
    }

    private func check() {
        guard let installation else { return }
        operationError = nil
        feedback = nil
        #if DESKTOP_GUI_REGRESSION
        if let fixture = DesktopGUIRegression.agentFixture {
            local.run(fixture, localOnly: true) { _ in false }
            return
        }
        #endif
        local.start(installation, options: options, draftKey: serviceKey, localOnly: true) { _ in false }
    }

    private func requestFullTest() { requestFullTest(only: false) }

    private func requestFullTest(only: Bool) {
        guard !busy, !scanning, pending == nil, installation != nil else { return }
        onlyTesting = only
        if test.needsOfficialConfirmation(options: options, home: settingsHome, customService: customService, testOnly: only) {
            confirmOfficial = true
        } else {
            fullTest(only)
        }
    }

    private func login() {
        guard let installation else { return }
        var draft = options
        draft.follow = nil
        draft.store = .dedicated
        draft.home = ""
        run {
            let config = try AIAgentCLIConfiguration(installation: installation, options: draft)
            let client = AIAgentCLIClient(configuration: config)
            try await client.signIn { value in
                await MainActor.run { if !Task.isCancelled { code = value } }
            }
            try Task.checkCancellation()
            options = draft
            // Signing in again can replace credentials without changing any draft fields.
            test.reset()
            network.reset()
            local.start(installation, options: draft, localOnly: true) { _ in false }
        }
    }

    private func receive() {
        let id = UUID()
        token = id
        pending = nil
        run {
            let imported = try await AICodexImport.receive(id)
            try Task.checkCancellation()
            guard token == id else { return }
            pending = imported
        }
    }

    private func accept(_ info: AICodexImport) {
        guard !busy, pending == info else { return }
        do {
            let draft = try info.draft()
            var importedCLI: AIAgentCLIInstallation?
            if !info.executable.isEmpty {
                guard let cli = AIAgentCLIInstallation(tool: .codex, path: info.executable), cli.canConnect
                else { throw AIModelError.agentCLIUnsupported }
                importedCLI = cli
            }
            if info.customService && info.serviceAddress == nil { throw AIModelError.codex(.serviceURL) }
            let next: AICodexEnvironment
            do {
                next = try draft.following(FileManager.default.homeDirectoryForCurrentUser,
                                           terminal: info.serviceAddress, saved: savedServices)
            } catch AIModelError.codex(.missing) {
                next = draft
            } catch AIModelError.codex(.wire) {
                options = draft
                terminalBase = info.serviceAddress
                serviceKey = ""
                pending = nil
                openAPI()
                return
            }
            // A rejected import must leave the selected executable and verified draft intact.
            if let importedCLI { select(importedCLI) }
            options = next
            terminalBase = info.serviceAddress
            serviceKey = ""
            customService = info.customService
            environmentKey = info.environmentKey
            pending = nil
            test.reset()
            local.reset()
            network.reset()
            feedback = nil
        } catch { feedback = error.localizedDescription }
    }

    private var settingsHome: URL {
        #if DESKTOP_GUI_REGRESSION
        if let fixture = DesktopGUIRegression.agentFixture { return fixture.home }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private func openAPI() {
        let current = options.hints(settingsHome)
        let base = options.service?.address ?? terminalBase ?? current.endpoint?.absoluteString ?? ""
        api(base, options.service == nil ? current.model : options.model,
            AIServiceProtocol.infer(base) ?? current.wire ?? .responses, current.keyVariable)
        dismiss()
    }

    private func useCustom() {
        let current = options.hints(settingsHome)
        if current.wire == .chat || current.unsupported || AIServiceProtocol.infer(terminalBase ?? current.endpoint?.absoluteString ?? "") == .chat { openAPI(); return }
        var draft = options
        draft.follow = nil
        draft.service = AICodexService(address: terminalBase ?? current.endpoint?.absoluteString ?? "")
        draft.model = current.model
        draft.effort = current.effort
        serviceKey = ""
        options = draft
    }

    private func useOfficial() {
        var draft = options
        draft.follow = nil
        draft.service = nil
        draft.model = ""
        draft.effort = ""
        serviceKey = ""
        options = draft
    }

    private var serviceMenu: some View {
        Menu {
            Button(studioText("跟随 Codex 配置")) {
                do {
                    options = try options.following(FileManager.default.homeDirectoryForCurrentUser,
                                                    terminal: terminalBase, saved: savedServices)
                    serviceKey = ""
                    feedback = nil
                } catch { feedback = error.localizedDescription }
            }
            Button(studioText("OpenAI 官方服务"), action: useOfficial)
            Button(studioText("配置自定义 Codex 服务"), action: useCustom)
            Button(studioText("模型 API"), action: openAPI)
        } label: {
            Text(options.follow == nil ? (options.service == nil ? "OpenAI" : studioText("自定义")) : studioText("跟随 Codex 配置"))
        }
        .fixedSize().disabled(busy || pending != nil)
        .accessibilityIdentifier("codexSheetService")
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(.codexService, message: busy || pending != nil ? "busy" : (options.service == nil ? "official" : "custom")) {
                if options.service == nil {
                    useCustom()
                } else {
                    useOfficial()
                }
            }
        }
        #endif
    }

    var body: some View {
        let currentReport = report
        VStack(spacing: 0) {
            HStack {
                Text(studioText("Codex 环境与排障")).font(.headline)
                Spacer()
                serviceMenu
                Button(studioText("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding()
            Divider()
            Form {
                if options.service != nil {
                    if case .failed = test.state { advice(test) }
                    StudioCustomCodexFields(options: $options, secret: $serviceKey, hints: hints, saved: savedServices, api: openAPI)
                        .disabled(busy || pending != nil)
                }
                checks(report: currentReport).disabled(pending != nil)
                if let feedback { Text(feedback).textSelection(.enabled) }
                if let token, let path = Bundle.main.executableURL?.path {
                    Section(studioText("在已登录的终端执行，命令两分钟内有效")) {
                        let command = Shell.quote(path) + " --send-codex-settings " + token.uuidString
                        Text(verbatim: command).font(.caption.monospaced()).textSelection(.enabled)
                        Button(studioText("复制导入命令")) { copy(command) }
                        Text(studioText("仅导入路径、代理、可验证的服务地址及存在标记，不含密钥。"))
                    }
                }
                if let pending { preview(pending) }
                if let code {
                    Section(studioText("在 OpenAI 官方页面输入设备码，请勿分享")) {
                        Text(verbatim: code).font(.title2.monospaced()).privacySensitive().textSelection(.enabled)
                        Link(studioText("打开设备登录页面"), destination: AIAgentCLIClient.deviceURL)
                    }
                }
                if job != nil {
                    HStack { ProgressView().controlSize(.small); Button(studioText("取消")) { job?.cancel() } }
                }
                Group { if options.service == nil { authentication }; routing; modelSettings }
                    .disabled(busy || pending != nil)
            }
            .formStyle(.grouped)
            // The grouped form retains its scroll anchor when rows are inserted above Checks.
            // A different service starts at its own first row, including the custom address field.
            .id(options.service != nil)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if installation != nil {
                    Text((options.service?.origin ?? "OpenAI") + " · " +
                         studioText("完整测试使用模拟数据，可能消耗额度。仅测试不会切换接入。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                actions(report: currentReport)
            }
            .padding(12).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        }
        .frame(minWidth: 430, idealWidth: 520, minHeight: 360, idealHeight: 540)
        .modifier(CodexServiceConfirmation(presented: $confirmOfficial, proceed: { fullTest(onlyTesting) }, custom: useCustom, api: openAPI))
        #if DESKTOP_GUI_REGRESSION
        .onChange(of: currentReport, initial: true) {
            DesktopGUIRegression.recordReport(currentReport) { dismiss() }
        }
        #endif
        .task(id: options) { [current = options] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            let user = settingsHome
            let result = await Task.detached(priority: .utility) {
                EnvironmentReading(options: current, hints: current.hints(user),
                                   localStore: current.service == nil ? try? current.resolve(user).mode : nil,
                                   proxyConfigured: try? current.network()["HTTPS_PROXY"] != nil)
            }.value
            guard !Task.isCancelled, options == current else { return }
            reading = result
        }
        .onChange(of: options.store) { if options.store == .dedicated { options.follow = nil } }
        .onChange(of: options) { copied = false; operationError = nil; feedback = nil }
        .onChange(of: currentReport) { copied = false }
        .onDisappear { job?.cancel(); local.cancel(); network.cancel() }
        .fileImporter(isPresented: $certificatePicker, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            do {
                let checked = try AICodexEnvironment.ca(url.path)
                options.certificate = url.path
                options.certificateDigest = checked.digest
            } catch { feedback = error.localizedDescription }
        }
        .confirmationDialog(studioText("使用独立的 Codex 钥匙串登录？"), isPresented: $confirmLogin) {
            Button(studioText("继续登录"), action: login)
        } message: {
            Text(studioText("官方 CLI 将连接 OpenAI，成功后会更新 LEO Deck 专用登录，不会替换终端登录。"))
        }
    }

    private func actions(report: String) -> some View {
        HStack {
            Button(copied ? studioText("已复制") : studioText("复制诊断报告")) { copy(report); copied = true }
            Spacer()
            if let running = [test, local, network].first(where: \.busy) {
                Button(studioText("停止测试")) { running.cancel() }
            } else {
                Button(studioText("仅测试")) { requestFullTest(only: true) }
                    .disabled(busy || scanning || installation == nil || pending != nil)
                    .accessibilityIdentifier("codexOnlyTest")
                Button(fullAction, action: requestFullTest)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || scanning || installation == nil || pending != nil)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.agentFullCheck, action: requestFullTest) }
                    #endif
            }
        }
    }

    @ViewBuilder private func outcome(_ probe: AIConnectionTest, title: String) -> some View {
        HStack {
            Text(title).fontWeight(.medium)
            Spacer()
            switch probe.state {
            case .idle: Text(studioText("未检查")).foregroundStyle(.secondary)
            case .running(let stage):
                ProgressView().controlSize(.small)
                Text(stage.title)
            case .failed(let stage, let issue):
                Text(probe === network ? studioText("网络检查失败") :
                     issue == .codex(.rejected) ? studioText("模型服务拒绝认证") : stage.failureTitle)
                    .foregroundStyle(.orange)
            case .verified: Label(studioText("通过"), systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .enabled: Label(studioText("已通过并启用"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .cancelled: Text(studioText("已取消")).foregroundStyle(.secondary)
            }
        }
        if let date = probe.finishedAt {
            let target = probe === local ? (installation?.origin ?? "CLI") :
                options.service?.origin ?? (probe === network ? "chatgpt.com" : "OpenAI")
            Text(verbatim: target + " · " + date.formatted(date: .abbreviated, time: .standard))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func advice(_ probe: AIConnectionTest) -> some View {
        if case .failed(let stage, let error) = probe.state {
            let help = AICodexDiagnostics(error)
            VStack(alignment: .leading, spacing: 5) {
                let scope = probe === test ? studioText("完整连接测试") :
                    probe === local ? studioText("本地环境与登录") : studioText("匿名网络检查")
                Text(scope + " · " + help.code + " · " + error.localizedDescription).foregroundStyle(.orange)
                if options.service == nil && probe === test && stage == .response && test.passed.contains(.login) {
                    Text(studioText("CLI 在本机找到了登录凭据，模型请求未通过。"))
                }
                if help.advice != error.localizedDescription { Text(help.advice) }
            }
            .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func checks(report: String) -> some View {
        Section {
            if let installation {
                HStack {
                    Button(studioText("检查本地环境"), action: check)
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.agentLocalCheck, action: check) }
                        #endif
                    Button(studioText("检查网络")) { network.checkNetwork(installation, options: options) }
                }.disabled(busy || scanning)
                outcome(test, title: studioText("完整连接测试"))
                outcome(local, title: options.service == nil ? studioText("本地环境与登录") : studioText("本地环境与密钥"))
                outcome(network, title: studioText("匿名网络检查"))
                if options.service == nil { advice(test) }
                advice(local)
                advice(network)
                if differentService {
                    Text(studioText("CDX-310 · 检测到自定义服务。当前仍选择官方服务。"))
                        .foregroundStyle(.orange)
                }
                if environmentKey && options.service == nil && options.store != .dedicated { keyWarning }
                Text(options.service == nil ? studioText("网络检查只向 chatgpt.com 发送匿名 HTTPS 请求。") :
                    studioText("仅向所选服务发送匿名 HEAD 请求，不发送密钥。")).font(.caption)
                DisclosureGroup(studioText("安装与检查详情")) {
                    Text(verbatim: installation.origin + " · " + installation.executable.lastPathComponent).font(.caption)
                    if let version = test.version ?? local.version { LabeledContent(studioText("CLI 版本"), value: version) }
                    if let mode = test.resolvedStore {
                        LabeledContent(studioText("完整测试凭据模式"), value: mode.rawValue)
                    }
                    if let kind = test.loginKind ?? local.loginKind, kind != .unknown {
                        LabeledContent(studioText("CLI 报告的登录方式"), value: kind.rawValue)
                    }
                    if !test.passed.isEmpty {
                        Text(studioText("完整测试中通过的步骤") + " · " + test.passed.map(\.title).joined(separator: " / "))
                    }
                    if !local.passed.isEmpty {
                        Text(studioText("本地检查中通过的步骤") + " · " + local.passed.map(\.title).joined(separator: " / "))
                    }
                }
            } else {
                Text(studioText("CDX-101 · 未选择可用的 Codex。请导入终端配置或手动选择官方程序。"))
            }
            DisclosureGroup(studioText("脱敏诊断报告"), isExpanded: $showReport) {
                Text(verbatim: report).font(.caption.monospaced()).textSelection(.enabled)
            }
            Button(studioText("从终端导入…"), action: receive).disabled(busy)
        }
    }

    private var keyWarning: some View {
        Text(studioText("CDX-309 · 终端设置了 API 密钥变量。LEO Deck 不导入密钥，请核对 Codex 登录或单独配置模型 API。"))
            .foregroundStyle(.orange)
    }

    @ViewBuilder private func preview(_ item: AICodexImport) -> some View {
        Section(studioText("确认导入范围")) {
            let values = [item.executable, item.home, item.proxy, item.bypass, item.certificate, item.serviceAddress ?? ""]
            ForEach(values.indices, id: \.self) { i in
                let value = values[i]
                if !value.isEmpty {
                    LabeledContent(["CLI", "CODEX_HOME", "HTTPS_PROXY", "NO_PROXY", "CA", "OPENAI_BASE_URL"][i], value: value)
                }
            }
            Text(studioText("应用草稿会替换当前的 Codex 草稿。测试通过后才会保存。")).font(.caption)
            let user = FileManager.default.homeDirectoryForCurrentUser
            let imported = AICodexEnvironment(home: item.home)
            let importedHints = imported.hints(user)
            if !importedHints.model.isEmpty && !importedHints.customProvider && !item.customService {
                LabeledContent(studioText("模型对比"), value: (options.model.isEmpty ? studioText("默认") : options.model) + " → " + importedHints.model)
            }
            if !item.customService && !importedHints.customProvider, let mode = try? imported.resolve(user).mode {
                LabeledContent(studioText("凭据模式对比"), value: (localStore?.rawValue ?? "—") + " → " + mode.rawValue)
            }
            if (try? imported.directory(user)) != (try? options.directory(user)) ||
                (!item.executable.isEmpty && AIAgentCLIInstallation(tool: .codex, path: item.executable)?.executable != installation?.executable) {
                Text(studioText("终端使用的程序或认证目录与当前选择不同。"))
            }
            if item.environmentKey { keyWarning }
            if item.customService || importedHints.customProvider {
                if item.serviceAddress == nil, let endpoint = importedHints.endpoint {
                    Text(verbatim: endpoint.absoluteString).textSelection(.enabled)
                }
                Text(studioText("检测到自定义服务。应用后请核对目标和认证来源，需要时再授权。"))
            }
            HStack {
                Button(studioText("应用到草稿")) { accept(item) }
                Button(studioText("取消")) { pending = nil }
            }
        }
    }

    @ViewBuilder private var authentication: some View {
        Section(studioText("登录与认证")) {
            Picker(studioText("凭据存储"), selection: $options.store) {
                Text(studioText("跟随 Codex 配置")).tag(AICodexEnvironment.Store.automatic)
                Text("auth.json").tag(AICodexEnvironment.Store.file)
                Text("Keychain").tag(AICodexEnvironment.Store.keyring)
                Text("auto · Keychain / auth.json").tag(AICodexEnvironment.Store.auto)
                Text(studioText("独立登录")).tag(AICodexEnvironment.Store.dedicated)
            }
            if let localStore {
                LabeledContent(studioText("当前凭据模式"), value: localStore.rawValue).font(.caption)
            }
            if options.store != .dedicated {
                TextField("CODEX_HOME", text: Binding(get: { options.home }, set: {
                    options.follow = nil
                    options.home = $0
                }), prompt: Text(verbatim: "~/.codex"))
                Text(studioText("在 iTerm2 中确认使用同一 CLI 和 CODEX_HOME，再运行 codex login status。文件凭据只读，过期时请在终端重新登录。")).font(.caption)
                Button(studioText("复制终端登录命令")) { copy("codex login") }
            }
            Button(studioText("使用设备码独立登录…")) { confirmLogin = true }
                .disabled(installation == nil)
        }
    }

    @ViewBuilder private var routing: some View {
        Section(studioText("网络与证书")) {
            Picker(studioText("代理模式"), selection: $options.route) {
                Text(studioText("自动检测")).tag(AICodexEnvironment.Route.automatic)
                Text(studioText("系统代理")).tag(AICodexEnvironment.Route.system)
                Text(studioText("终端代理")).tag(AICodexEnvironment.Route.terminal)
                Text(studioText("自定义代理")).tag(AICodexEnvironment.Route.custom)
                Text(studioText("直接连接")).tag(AICodexEnvironment.Route.direct)
            }
            if options.route == .terminal || options.route == .custom {
                TextField("HTTPS_PROXY", text: $options.proxy, prompt: Text(verbatim: "http://127.0.0.1:7890"))
                TextField("NO_PROXY", text: $options.bypass)
            }
            if !options.certificate.isEmpty {
                Text(verbatim: options.certificate).font(.caption)
                Button(studioText("移除证书")) { options.certificate = ""; options.certificateDigest = "" }
            }
            Button(studioText("选择可信 CA 证书包…")) { certificatePicker = true }
        }
    }

    @ViewBuilder private var modelSettings: some View {
        Section(studioText("模型与服务")) {
            if options.service == nil {
                TextField(studioText("模型（可选）"), text: $options.model)
                    .disabled(options.follow != nil && !hints.model.isEmpty)
            }
            Picker(studioText("推理强度"), selection: $options.effort) {
                ForEach(AICodexEnvironment.efforts, id: \.self) { value in
                    Text(value.isEmpty ? studioText("默认") : value).tag(value)
                }
            }
            .disabled(options.follow != nil)
            if differentService {
                if let address = terminalBase ?? hints.endpoint?.absoluteString {
                    Text(verbatim: address).textSelection(.enabled)
                }
                if hints.unsupported { Text("CDX-318 · " + AIModelError.codex(.unsupportedService).localizedDescription) }
                Button(studioText("配置自定义 Codex 服务"), action: useCustom)
                Button(studioText("转到模型 API 配置"), action: openAPI)
            } else if options.follow == nil && !hints.model.isEmpty {
                Button(studioText("使用配置中的模型和推理强度")) {
                    options.model = hints.model; options.effort = hints.effort
                }
            }
        }
    }
}
