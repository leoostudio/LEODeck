import Foundation
import Security

struct AIModelConfiguration: Codable, Equatable, Sendable {
    let endpoint: URL
    let model: String
    var credentialID: UUID?

    init(address: String, model: String, credentialID: UUID? = nil) throws {
        guard let endpoint = URL(string: address.trimmed), Self.isAllowed(endpoint) else {
            throw AIModelError.invalidEndpoint
        }
        let model = model.trimmed
        guard !model.isEmpty, model.utf8.count <= 256,
              model.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AIModelError.invalidModel
        }
        self.endpoint = endpoint
        self.model = model
        self.credentialID = credentialID
    }

    static func isAllowed(_ endpoint: URL) -> Bool {
        endpoint.scheme?.lowercased() == "https" && endpoint.host?.isEmpty == false
            && endpoint.user == nil && endpoint.password == nil && endpoint.query == nil && endpoint.fragment == nil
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
        case .api(let configuration): configuration.credentialID != nil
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
    case authentication, endpointNotFound, rateLimited, serverUnavailable, requestRejected, timedOut, connectionFailed
    case requestTooLarge, invalidResponse, incompleteResponse, invalidDiagnosis
    case invalidCLIExecutable, invalidCLIArguments, invalidCLIModel, cliIsolationUnavailable
    case cliFailed(Int32), cliInvalidOutput, cliTimedOut
    case agentCLIUnsupported, agentCLIUntrusted, agentCLIChanged, agentCLILogin(AIAgentCLI), agentCLIFailed(AIAgentCLI, Int32)

    var errorDescription: String? {
        switch self {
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
        case .cliInvalidOutput: studioText("本地 CLI 未返回有效的文本，或输出超出大小限制。")
        case .cliTimedOut: studioText("本地 CLI 推理超时。")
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
        guard !key.isEmpty, key.utf8.count <= 4096,
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIModelError.missingKey }
    }

    private static func query(_ id: UUID, endpoint: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString + ":" + endpoint.absoluteString]
    }

    static func read(_ configuration: AIModelConfiguration) throws -> String {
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

    private struct RequestBody: Encodable {
        let model: String
        let messages: [AIModelMessage]
        let stream = false
    }

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
            let finish_reason: String?
        }
        let choices: [Choice]
    }

    static func requestData(model: String, messages: [AIModelMessage]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try encoder.encode(RequestBody(model: model, messages: messages))
    }

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        guard AIModelConfiguration.isAllowed(configuration.endpoint) else { throw AIModelError.invalidEndpoint }
        try AIModelCredentials.validate(key)
        let body = try Self.requestData(model: configuration.model, messages: messages)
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
            switch response.statusCode {
            case 200...299: break
            case 401, 403: throw AIModelError.authentication
            case 404: throw AIModelError.endpointNotFound
            case 429: throw AIModelError.rateLimited
            case 500...599: throw AIModelError.serverUnavailable
            default: throw AIModelError.requestRejected
            }
            guard response.expectedContentLength <= AIModelLimits.response else { throw AIModelError.invalidResponse }
            var data = Data()
            for try await byte in stream {
                guard data.count < AIModelLimits.response else { throw AIModelError.invalidResponse }
                data.append(byte)
            }
            guard let choice = (try? JSONDecoder().decode(ResponseBody.self, from: data))?.choices.first else {
                throw AIModelError.invalidResponse
            }
            guard choice.finish_reason == nil || choice.finish_reason == "stop" else {
                throw AIModelError.incompleteResponse
            }
            guard let reply = choice.message.content?.trimmed, !reply.isEmpty else { throw AIModelError.invalidResponse }
            return reply
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? AIModelError.timedOut : AIModelError.connectionFailed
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
