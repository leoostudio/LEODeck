import Foundation
import Security

struct AIModelConfiguration: Codable, Equatable, Sendable {
    let endpoint: URL
    let model: String
    var credentialID: UUID?

    init(address: String, model: String, credentialID: UUID? = nil) throws {
        guard let endpoint = URL(string: address.trimmed, encodingInvalidCharacters: false) else {
            throw AIModelError.invalidEndpoint
        }
        self.endpoint = endpoint
        self.model = model.trimmed
        self.credentialID = credentialID
        try validate()
    }

    static func isAllowed(_ endpoint: URL) -> Bool {
        endpoint.scheme?.lowercased() == "https" && endpoint.host?.isEmpty == false
            && endpoint.user == nil && endpoint.password == nil && endpoint.query == nil && endpoint.fragment == nil
            && endpoint.baseURL == nil && (1...65535).contains(endpoint.port ?? 443)
    }

    // Older settings may have been decoded without going through the validating initializer.
    func validate() throws {
        guard Self.isAllowed(endpoint) else { throw AIModelError.invalidEndpoint }
        guard model == model.trimmed, !model.isEmpty, model.utf8.count <= 256,
              model.rangeOfCharacter(from: .controlCharacters) == nil else { throw AIModelError.invalidModel }
    }
}

enum AIConnectionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case agentCLI, api, cli

    var id: Self { self }

    var title: String {
        switch self {
        case .agentCLI: studioText("联网 CLI")
        case .api: studioText("模型 API")
        case .cli: studioText("离线 CLI")
        }
    }
}

enum AIProviderConfiguration: Equatable, Sendable {
    case api(AIModelConfiguration)
    case cli(AILocalCLIConfiguration)
    case agentCLI(AIAgentCLIConfiguration)

    var mode: AIConnectionMode {
        switch self {
        case .agentCLI: .agentCLI
        case .api: .api
        case .cli: .cli
        }
    }

    var brand: AIProviderBrand? {
        switch self {
        case .api(let configuration): AIAPIPreset.matching(configuration.endpoint.absoluteString)?.brand
        case .agentCLI(let configuration): configuration.tool.brand
        case .cli: nil
        }
    }

    var providerName: String? {
        switch self {
        case .api(let configuration): AIAPIPreset.matching(configuration.endpoint.absoluteString)?.title
        case .agentCLI(let configuration): configuration.tool.title
        case .cli: nil
        }
    }

    var isReady: Bool {
        switch self {
        case .api(let configuration): configuration.credentialID != nil && (try? configuration.validate()) != nil
        case .cli, .agentCLI: true
        }
    }

    func makeClient() throws -> any AIModelClient {
        switch self {
        case .api(let configuration):
            return AIChatCompletionsClient(configuration: configuration, key: try AIModelCredentials.read(configuration))
        case .cli(let configuration):
            return AILocalCLIClient(configuration: configuration)
        case .agentCLI(let configuration):
            try configuration.validate()
            return AIAgentCLIClient(configuration: configuration)
        }
    }
}

enum AIModelError: LocalizedError, Equatable {
    case invalidEndpoint, invalidModel, missingKey, keychain, saveFailed
    case offline(OfflineCLIError)
    case invalidKey, forbidden, quota, redirect, responseTooLarge, responseFiltered, unexpectedToolCall
    case authentication, endpointNotFound, rateLimited, serverUnavailable, requestRejected, timedOut, connectionFailed
    case requestTooLarge, invalidResponse, incompleteResponse, invalidDiagnosis
    case invalidCLIExecutable, invalidCLIArguments, invalidCLIModel, cliIsolationUnavailable
    case cliFailed(Int32), cliInvalidOutput, cliTimedOut
    case agentSchemaUnavailable, agentOutput, agentToolUse, agentProtocolError, agentTimeout(Int)
    case agentTLS, agentAccess, agentSave, agentVolume, agentInterrupted
    case agentCLIUnsupported, agentCLIUntrusted, agentCLIChanged, agentCLILogin(AIAgentCLI), agentCLIFailed(AIAgentCLI, Int32)

    var errorDescription: String? {
        switch self {
        case .offline(let error): error.errorDescription
        case .invalidKey: studioText("请只填写 API Key，不要包含空格、换行或 Bearer 前缀。")
        case .forbidden: studioText("模型服务拒绝访问，请检查密钥的模型权限及工作区限制。")
        case .quota: studioText("模型服务额度不足，请检查账户余额和用量限制。")
        case .redirect: studioText("已阻止 API 重定向。请直接填写最终的 HTTPS 请求地址。")
        case .responseTooLarge: studioText("模型响应过大。请缩小问题范围或更换模型。")
        case .responseFiltered: studioText("模型未能返回诊断。请检查请求内容和服务的内容限制。")
        case .unexpectedToolCall: studioText("模型返回了工具调用，已拒绝该结果。请使用支持纯文本诊断的模型。")
        case .invalidEndpoint: studioText("请输入完整的 HTTPS 请求地址，地址中不能包含账号、查询参数或片段。")
        case .invalidModel: studioText("请输入有效的模型名称。")
        case .missingKey: studioText("请在 AI 设置中填写 API Key。")
        case .keychain: studioText("无法访问钥匙串中的 API Key。")
        case .saveFailed: studioText("无法保存 AI 设置。")
        case .authentication: studioText("模型服务拒绝了认证，请检查 API Key 和模型访问权限。")
        case .endpointNotFound: studioText("找不到模型端点，请检查完整请求地址和模型名。")
        case .rateLimited: studioText("模型服务限流，请稍后重试。")
        case .serverUnavailable: studioText("模型服务暂时不可用，请稍后重试。")
        case .requestRejected: studioText("模型服务拒绝了请求，请检查端点和模型的兼容性。")
        case .timedOut: studioText("等待模型回复超时。")
        case .connectionFailed: studioText("无法连接模型服务，请检查网络、地址和 TLS 配置。")
        case .requestTooLarge: studioText("请求超出大小限制，请减少证据或缩短问题后再发送。")
        case .invalidResponse: studioText("模型服务返回的内容不符合 Chat Completions 格式。")
        case .incompleteResponse: studioText("模型回复未完成，请重试。")
        case .invalidDiagnosis: studioText("模型没有返回可验证的证据引用，请重试。")
        case .invalidCLIExecutable: studioText("请选择一个有效的本机 macOS 可执行文件。")
        case .invalidCLIArguments: studioText("CLI 参数无效。请每行填写一个参数，并为 {model} 选择 GGUF 模型。")
        case .invalidCLIModel: studioText("无法读取所选 GGUF 模型文件。")
        case .cliIsolationUnavailable: studioText("无法启动本地 CLI 隔离环境，未运行配置的 CLI。")
        case .cliFailed(let code): studioText("本地 CLI 运行失败（退出状态 \(code)）。请检查模型、参数和隔离要求。")
        case .cliInvalidOutput: studioText("标准输出不是有效的 UTF-8 文本。请仅输出诊断 JSON。")
        case .cliTimedOut: studioText("离线推理超过 180 秒。请检查 CLI 是否等待交互，或尝试较小的模型。")
        case .agentSchemaUnavailable: studioText("当前 CLI 缺少结构化输出支持，请更新后重新检测。")
        case .agentOutput: studioText("CLI 返回的数据格式异常。请重试诊断，若仍失败请更新 CLI。")
        case .agentToolUse: studioText("CLI 尝试使用工具，已拒绝该结果。请检查 CLI 版本和隔离设置。")
        case .agentProtocolError: studioText("模型已响应，但诊断结构不完整。请重试诊断。")
        case .agentTimeout(let seconds): studioText("等待超过 \(seconds) 秒。请检查网络和 CLI 响应后重试。")
        case .agentTLS: studioText("无法验证服务证书。请检查系统时间、代理和证书信任设置。")
        case .agentAccess: studioText("当前账号无权使用该模型。请检查工作区和模型权限。")
        case .agentSave: studioText("诊断已通过，但设置写入失败。请检查设置目录权限后重试保存。")
        case .agentVolume: studioText("CLI 输出过长，已停止解析。请减少证据或更新 CLI。")
        case .agentInterrupted: studioText("CLI 响应中断，未收到完整结果。请检查连接后重试。")
        case .agentCLIUnsupported: studioText("此 CLI 安装不支持所需的非交互模式。请更新到官方 macOS 原生版本后重试。")
        case .agentCLIUntrusted: studioText("无法验证 CLI 的官方签名。请安装供应商签名的 macOS 版本后重试。")
        case .agentCLIChanged: studioText("CLI 安装已移动、更新或移除。请在 AI 设置中重新检测并测试。")
        case .agentCLILogin(.codex): studioText("请在终端使用 Codex 的文件凭据模式重新登录，确认凭据保存在 ~/.codex/auth.json 后再测试。也可改用模型 API。")
        case .agentCLILogin(.claude): studioText("请在终端打开 claude，使用 /login 登录后重新测试。")
        case .agentCLILogin(let tool): studioText("请先在终端登录 \(tool.title)，然后重新测试。")
        case .agentCLIFailed(let tool, let code): studioText("\(tool.title) 运行失败（退出状态 \(code)）。请检查登录状态和网络，然后重新测试。")
        }
    }
}

enum AIModelCredentials {
    private static let service = (Bundle.main.bundleIdentifier ?? "LEODeck") + ".ai-model"

    static func validate(_ key: String) throws {
        guard !key.isEmpty else { throw AIModelError.missingKey }
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIModelError.invalidKey }
    }

    private static func query(_ id: UUID, endpoint: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString + ":" + endpoint.absoluteString]
    }

    static func read(_ configuration: AIModelConfiguration) throws -> String {
        try configuration.validate()
        guard let id = configuration.credentialID else { throw AIModelError.missingKey }
        var request = query(id, endpoint: configuration.endpoint)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { throw AIModelError.missingKey }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw AIModelError.keychain
        }
        try validate(key)
        return key
    }

    static func store(_ key: String, endpoint: URL) throws -> UUID {
        guard AIModelConfiguration.isAllowed(endpoint) else { throw AIModelError.invalidEndpoint }
        try validate(key)
        let id = UUID()
        var request = query(id, endpoint: endpoint)
        request[kSecValueData as String] = Data(key.utf8)
        guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw AIModelError.keychain }
        return id
    }

    static func remove(_ configuration: AIModelConfiguration) throws {
        guard let id = configuration.credentialID else { return }
        let status = SecItemDelete(query(id, endpoint: configuration.endpoint) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AIModelError.keychain }
    }
}

struct AIModelMessage: Codable, Sendable {
    let role: String
    let content: String
}

protocol AIModelClient: Sendable {
    func complete(_ messages: [AIModelMessage]) async throws -> String
}

enum AIModelLimits {
    static let request = 24 * 1024
    static let response = 128 * 1024
}

struct AIChatCompletionsClient: AIModelClient {
    let configuration: AIModelConfiguration
    private let key: String
    private let session: URLSession

    init(configuration: AIModelConfiguration, key: String, session: URLSession? = nil) {
        self.configuration = configuration
        self.key = key
        self.session = session ?? Self.session
    }

    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 45
        settings.timeoutIntervalForResource = 45
        return URLSession(configuration: settings, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func requestData(model: String, messages: [AIModelMessage], configuration: AIModelConfiguration? = nil) throws -> Data {
        var body: [String: Any] = ["model": model, "stream": false,
                                   "messages": messages.map { ["role": $0.role, "content": $0.content] }]
        // Custom endpoints, changed models and auto-routing gateways may reject provider-specific options.
        if let configuration, configuration.model == model,
           let preset = AIAPIPreset.matching(configuration.endpoint.absoluteString), model == preset.model {
            switch preset {
            case .openAI, .gemini:
                let schema = try JSONSerialization.jsonObject(with: AIDiagnosis.diagnosisSchema)
                body["response_format"] = ["type": "json_schema",
                                           "json_schema": ["name": "diagnosis", "strict": true, "schema": schema]]
            case .deepSeek, .zai, .bigModel, .siliconFlow:
                body["response_format"] = ["type": "json_object"]
            case .openRouter: break
            }
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])
    }

    // Only inspect status and machine-readable error codes. Provider messages may contain credentials or evidence.
    private static func failure(status: Int, error: [String: Any]?) -> AIModelError {
        let codes = ["code", "type", "status"].compactMap { (error?[$0] as? String)?.lowercased() }
        for code in codes {
            switch code {
            case "invalid_api_key", "authentication_error", "unauthenticated": return .authentication
            case "permission_denied": return .forbidden
            case "model_not_found": return .endpointNotFound
            case "insufficient_quota", "insufficient_balance", "billing_hard_limit_reached": return .quota
            case "rate_limit_exceeded", "resource_exhausted": return .rateLimited
            case "context_length_exceeded": return .requestTooLarge
            case "content_filter", "content_policy_violation": return .responseFiltered
            default: continue
            }
        }
        switch status {
        case 300...399: return .redirect
        case 401: return .authentication
        case 402: return .quota
        case 403: return .forbidden
        case 404, 405: return .endpointNotFound
        case 408, 504: return .timedOut
        case 413: return .requestTooLarge
        case 429: return .rateLimited
        case 500...599: return .serverUnavailable
        default: return .requestRejected
        }
    }

    private static func decode(_ data: Data, status: Int) throws -> String {
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = envelope?["error"] as? [String: Any]
        guard (200...299).contains(status) else { throw failure(status: status, error: error) }
        if let value = envelope?["error"], !(value is NSNull) {
            let code = error?["code"] as? Int ?? (error?["code"] as? String).flatMap(Int.init)
            throw failure(status: code ?? status, error: error)
        }
        guard let choice = (envelope?["choices"] as? [[String: Any]])?.first else { throw AIModelError.invalidResponse }
        if let reason = choice["finish_reason"], !(reason is NSNull) {
            switch reason as? String {
            case "stop": break
            case "tool_calls", "function_call": throw AIModelError.unexpectedToolCall
            case "content_filter", "sensitive": throw AIModelError.responseFiltered
            default: throw AIModelError.incompleteResponse
            }
        }
        guard let message = choice["message"] as? [String: Any] else { throw AIModelError.invalidResponse }
        for key in ["tool_calls", "function_call"] {
            if let value = message[key], !(value is NSNull), (value as? [Any])?.isEmpty != true {
                throw AIModelError.unexpectedToolCall
            }
        }
        if let refusal = message["refusal"], !(refusal is NSNull), (refusal as? String) != "" {
            throw AIModelError.responseFiltered
        }
        let text: String
        if let parts = message["content"] as? [[String: Any]] {
            text = try parts.map { part in
                guard part["type"] as? String == "text", let text = part["text"] as? String else {
                    throw AIModelError.invalidResponse
                }
                return text
            }.joined().trimmed
        } else {
            text = (message["content"] as? String)?.trimmed ?? ""
        }
        guard !text.isEmpty else { throw AIModelError.invalidResponse }
        return text
    }

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        try Task.checkCancellation()
        try configuration.validate()
        try AIModelCredentials.validate(key)
        let body = try Self.requestData(model: configuration.model, messages: messages, configuration: configuration)
        guard body.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        var request = URLRequest(url: configuration.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw AIModelError.invalidResponse }
            let status = response.statusCode
            if (300...399).contains(status) { throw AIModelError.redirect }
            let success = (200...299).contains(status)
            let limit = success ? AIModelLimits.response : 8192
            let tooLarge: AIModelError = success ? .responseTooLarge : Self.failure(status: status, error: nil)
            guard response.expectedContentLength <= limit else { throw tooLarge }
            var data = Data()
            for try await byte in stream {
                guard data.count < limit else { throw tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try Self.decode(data, status: status)
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            switch error.code {
            case .timedOut: throw AIModelError.timedOut
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .secureConnectionFailed: throw AIModelError.agentTLS
            default: throw AIModelError.connectionFailed
            }
        }
    }
}

extension AIProviderConfiguration {
    var selectionID: String {
        switch self {
        case .api(let api): "api-" + (api.credentialID?.uuidString ?? "")
        case .agentCLI(let agent): "agent-" + agent.tool.rawValue
        case .cli: "offline"
        }
    }

    var selectionLabel: String {
        switch self {
        case .api(let api): (api.endpoint.host ?? api.endpoint.absoluteString) + " · " + api.model
        case .agentCLI(let agent): agent.tool.title
        case .cli(let cli): studioText("离线 CLI") + " · " + cli.executable.lastPathComponent
        }
    }
}

extension Preferences {
    var aiChoices: [AIProviderConfiguration] {
        var choices = [AIProviderConfiguration]()
        if let cli = aiLocalCLI { choices.append(.cli(cli)) }
        if let agent = aiAgentCLI { choices.append(.agentCLI(agent)) }
        for api in [aiModel].compactMap({ $0 }) + (aiAlternateModels ?? []) where api.credentialID != nil {
            choices.append(.api(api))
        }
        return choices
    }

    func aiProvider(for connection: DesktopConnection?) -> AIProviderConfiguration? {
        guard let connection, let id = aiClusterProviders?[AIPrivacyPolicy.key(connection)] else { return aiProvider }
        // If the pinned provider disappears, require another explicit choice. Don't fall back to a different host.
        return aiChoices.first { $0.selectionID == id }
    }
}
