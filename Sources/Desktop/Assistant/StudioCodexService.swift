import SwiftUI

struct StudioHTTPWarning: View {
    var body: some View {
        Label(AICodexIssue.httpNotice, systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.httpWarning, message: "CDX-323") }
            #endif
    }
}

struct CodexServiceConfirmation: ViewModifier {
    @Binding var presented: Bool
    let proceed: () -> Void
    let custom: () -> Void
    let api: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(studioText("检测到自定义服务，请选择接入方式"),
                                   isPresented: $presented, titleVisibility: .visible) {
            Button(studioText("配置自定义 Codex 服务"), action: custom)
            Button(studioText("转到模型 API 配置"), action: api)
            Button(studioText("测试官方服务"), action: proceed)
            Button(studioText("取消"), role: .cancel) {}
        } message: {
            Text(studioText("Codex CLI 使用 Responses。其他协议请选模型 API。仅测试官方服务会使用官方登录。"))
        }
    }
}

struct StudioTerminalKeyImport: View {
    let address: String
    let hint: String?
    @Binding var key: String
    @State private var variable = ""
    @State private var active: AICodexKeyImport?
    @State private var task: Task<Void, Never>?
    @State private var message: String?
    @State private var expanded = false

    private var host: String? {
        guard let url = URL(string: address, encodingInvalidCharacters: false), AIModelConfiguration.isAllowed(url),
              let host = url.host else { return nil }
        return (url.scheme?.lowercased() ?? "https") + "://" + host + (url.port.map { ":" + String($0) } ?? "")
    }

    var body: some View {
        DisclosureGroup(studioText("从终端授权导入密钥"), isExpanded: $expanded) {
            Text(studioText("只允许导入以 _API_KEY 结尾的变量。请确认它属于目标服务，切勿导入官方登录令牌。"))
                .font(.caption)
            if let host { Text(verbatim: host).fontWeight(.medium) }
            TextField(studioText("密钥变量名"), text: $variable, prompt: Text(verbatim: "PROVIDER_API_KEY"))
                .disabled(active != nil)
            if let active, let executable = Bundle.main.executableURL?.path {
                let command = Shell.quote(executable) + " --send-codex-key " + active.arguments.map { Shell.quote($0) }.joined(separator: " ")
                Text(studioText("在 iTerm2 运行命令，核对目标后输入 YES。两分钟内有效，命令不含密钥。"))
                Text(verbatim: command).font(.caption.monospaced()).textSelection(.enabled)
                HStack {
                    Button(studioText("复制导入命令")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    Button(studioText("取消"), action: stop)
                }
            } else {
                Button(studioText("生成一次性授权命令"), action: begin)
                    .disabled(host == nil || !AICodexKeyImport.allowed(variable))
            }
            if let message { Text(message).font(.caption) }
        }
        .onAppear { if variable.isEmpty { variable = hint ?? "" } }
        .onChange(of: address) { stop(); message = nil }
        .onChange(of: expanded) { if !expanded { stop() } }
        .onDisappear(perform: stop)
    }

    private func stop() {
        task?.cancel()
        task = nil
        active = nil
    }

    private func begin() {
        guard let host, let transfer = try? AICodexKeyImport(variable: variable, destination: host) else { return }
        stop()
        active = transfer
        message = nil
        task = Task { @MainActor in
            defer { if active?.id == transfer.id { active = nil; task = nil } }
            do {
                let secret = try await transfer.receive()
                guard active?.id == transfer.id, !Task.isCancelled else { return }
                key = secret
                message = studioText("密钥已填入草稿，保存后才会写入钥匙串。")
            } catch {
                guard !Task.isCancelled else { return }
                message = AIModelError.codex(.transfer).localizedDescription
            }
        }
    }
}

struct StudioCustomCodexFields: View {
    @Binding var options: AICodexEnvironment
    @Binding var secret: String
    let hints: AICodexEnvironment.Hints
    let saved: [AIAgentCLIConfiguration]
    let api: () -> Void
    @State private var changed = false
    @State private var authorizationError: String?

    private func authorize(file: Bool) {
        do {
            options = try options.authorizing(FileManager.default.homeDirectoryForCurrentUser, file: file)
            authorizationError = nil
            secret = ""
        } catch { authorizationError = error.localizedDescription }
    }

    @ViewBuilder private func credentials(_ service: AICodexService) -> some View {
        StudioTerminalKeyImport(address: service.address, hint: options.follow?.variable ?? hints.keyVariable, key: $secret)
            .id(service.address)
        SecureField("API Key", text: $secret, prompt: Text(studioText(service.credentialID == nil ? "输入 API Key" : "已保存，可输入新密钥替换")))
            .accessibilityIdentifier("codexServiceKey")
    }

    @ViewBuilder private func followFields(_ pin: AICodexFollow, service: AICodexService) -> some View {
        LabeledContent(studioText("认证来源"), value: secret.isEmpty ? pin.source.title : studioText("临时密钥"))
        if pin.source == .pending {
            Text(studioText("仅授权属于上方地址的 API Key。不会导入 ChatGPT 登录令牌。")).font(.caption)
            if let variable = pin.variable {
                Text(verbatim: variable).font(.caption.monospaced())
                if ProcessInfo.processInfo.environment[variable] != nil {
                    Button(studioText("授权使用此环境变量")) { authorize(file: false) }
                } else {
                    Text(studioText("若变量只在 iTerm2 中可见，请展开下方终端授权，无需粘贴密钥。")).font(.caption)
                }
            }
            Button(studioText("授权此地址使用 auth.json 的 API Key")) { authorize(file: true) }
            if let authorizationError { Text(authorizationError).foregroundStyle(.orange).font(.caption) }
            credentials(service)
        } else {
            DisclosureGroup(studioText("更换密钥或从终端授权")) { credentials(service) }
        }
    }

    var body: some View {
        if let service = options.service {
            Section(studioText("自定义 Codex · Responses API")) {
                TextField(studioText("服务基础地址"), text: Binding(get: { options.service?.address ?? "" }, set: { value in
                    guard value != options.service?.address else { return }
                    if options.service?.identity != nil || !secret.isEmpty { changed = true }
                    options.follow = nil
                    authorizationError = nil
                    secret = ""
                    options.service = AICodexService(address: value)
                }), prompt: Text(verbatim: "https://gateway.example.com/v1"))
                .accessibilityIdentifier("codexServiceAddress")
                #if DESKTOP_GUI_REGRESSION
                .background {
                    DesktopGUIRegression.probe(.codexCustomFields, message: secret.isEmpty ? "empty" : "typed") {
                        if let draft = DesktopGUIRegression.followDraft { options = draft }
                    }
                }
                #endif
                if service.address.hasPrefix("http://") { StudioHTTPWarning() }
                TextField(studioText("模型名称"), text: $options.model)
                    .disabled(options.follow != nil && !hints.model.isEmpty)
                if let pin = options.follow {
                    followFields(pin, service: service)
                } else {
                    credentials(service)
                }
                if changed && secret.isEmpty && service.credentialID == nil {
                    Text("CDX-317 · " + AIModelError.codex(.serviceChanged).localizedDescription).foregroundStyle(.orange)
                }
                let matches = saved.filter { $0.options.service?.address == service.address && $0.options.service?.credentialID != nil }
                if !matches.isEmpty {
                    Menu(studioText("使用此地址已保存的密钥")) {
                        ForEach(matches, id: \.options.service?.credentialID) { item in
                            Button(item.options.model + " · " + String((item.options.service?.credentialID?.uuidString ?? "").prefix(6))) {
                                secret = ""
                                options.follow = nil
                                options.service = item.options.service
                            }
                        }
                    }
                }
                if let config = try? service.configuration(model: options.model) {
                    Text(verbatim: config.endpoint.absoluteString).font(.caption).textSelection(.enabled)
                }
                Text(studioText("仅向所选服务提供密钥。不会将密钥写入偏好设置。"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(studioText("改用模型 API"), action: api)
            }
        }
    }
}
