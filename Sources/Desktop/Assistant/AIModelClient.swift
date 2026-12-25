import Foundation
import Security

struct AIModelConfiguration: Codable, Equatable, Sendable {
    let endpoint: URL
    let model: String
    var credentialID: UUID?
    // Nil is the original Chat Completions format, including previously saved profiles.
    private var protocolOverride: AIServiceProtocol?
    // Older saved endpoints and the explicit cleartext transport keep their existing behavior.
    private var streamingRequested: Bool?
    var streaming: Bool { streamingRequested == true && endpoint.scheme?.lowercased() == "https" }
    var wire: AIServiceProtocol { protocolOverride ?? .chat }

    /// Compact destination for selectors and status strips. Omit the request path.
    var origin: String {
        guard let scheme = endpoint.scheme, let host = endpoint.host else { return "API" }
        return scheme.lowercased() + "://" + host + (endpoint.port.map { ":" + String($0) } ?? "")
    }

    init(address: String, model: String, credentialID: UUID? = nil, wire: AIServiceProtocol = .chat, streaming: Bool = false) throws {
        guard let endpoint = URL(string: address.trimmed, encodingInvalidCharacters: false) else {
            throw AIModelError.invalidEndpoint
        }
        self.endpoint = endpoint
        self.model = model.trimmed
        self.credentialID = credentialID
        self.protocolOverride = wire == .chat ? nil : wire
        streamingRequested = streaming && endpoint.scheme?.lowercased() == "https" ? true : nil
        try validate()
    }

    static func isAllowed(_ endpoint: URL) -> Bool {
        ["https", "http"].contains(endpoint.scheme?.lowercased() ?? "") && endpoint.host?.isEmpty == false
            && !endpoint.absoluteString.contains("\\") && endpoint.absoluteString.utf8.count <= 4096
            && endpoint.user == nil && endpoint.password == nil && endpoint.query == nil && endpoint.fragment == nil
            && endpoint.baseURL == nil && (1...65535).contains(endpoint.port ?? 443)
    }

    // Older settings may have been decoded without going through the validating initializer.
    func validate() throws {
        guard Self.isAllowed(endpoint) else { throw AIModelError.invalidEndpoint }
        if let inferred = AIServiceProtocol.infer(endpoint.absoluteString), inferred != wire {
            throw AIModelError.codex(.wire)
        }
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

enum AIProviderConfiguration: Codable, Equatable, Sendable {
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

    var shortTitle: String {
        switch self {
        case .api(let api): providerName ?? api.endpoint.host ?? api.origin
        case .agentCLI(let cli): cli.tool.title
        case .cli: mode.title
        }
    }

    var menuTitle: String {
        switch self {
        case .api(let api):
            return [providerName ?? api.origin, api.model].joined(separator: " · ")
        case .agentCLI(let agent):
            return [agent.tool.title, agent.options.service?.origin, agent.options.model]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        case .cli(let cli):
            return [cli.executable.lastPathComponent, cli.modelFile?.lastPathComponent]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    var isReady: Bool {
        switch self {
        case .api(let configuration): configuration.credentialID != nil && (try? configuration.validate()) != nil
        case .cli, .agentCLI: true
        }
    }

    func makeClient(frozen: Bool = false) throws -> any AIModelClient {
        switch self {
        case .api(let configuration):
            return AIChatCompletionsClient(configuration: configuration, key: try AIModelCredentials.read(configuration))
        case .cli(let configuration):
            return AILocalCLIClient(configuration: configuration)
        case .agentCLI(let configuration):
            do {
                try configuration.validate()
                return AIAgentCLIClient(configuration: configuration, frozen: frozen)
            } catch {
                // Never substitute another installation. Recheck trust, capabilities and login at the pinned entry.
                guard configuration.tool == .codex, let updated = AIAgentCLIInstallation(tool: .codex, path: configuration.path),
                      updated.canConnect, updated.executable.lastPathComponent == configuration.executable.lastPathComponent
                else { throw AIModelError.agentCLIChanged }
                return AIAgentCLIClient(configuration: try .init(installation: updated, options: configuration.options),
                                        recheckUpdate: true, frozen: frozen)
            }
        }
    }
}

enum AIModelError: LocalizedError, Equatable {
    case invalidEndpoint, invalidModel, missingKey, keychain, saveFailed
    case codex(AICodexIssue)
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
        case .codex(let issue): issue.errorDescription
        case .offline(let error): error.errorDescription
        case .invalidKey: studioText("请只填写 API Key，不要包含空格、换行或 Bearer 前缀。")
        case .forbidden: studioText("模型服务拒绝访问，请检查密钥的模型权限及工作区限制。")
        case .quota: studioText("模型服务额度不足，请检查账户余额和用量限制。")
        case .redirect: studioText("已阻止 API 重定向。请直接填写最终请求地址。")
        case .responseTooLarge: studioText("模型响应过大。请缩小问题范围或更换模型。")
        case .responseFiltered: studioText("模型未能返回诊断。请检查请求内容和服务的内容限制。")
        case .unexpectedToolCall: studioText("模型返回了工具调用，已拒绝该结果。请使用支持纯文本诊断的模型。")
        case .invalidEndpoint: studioText("请输入完整的 HTTP 或 HTTPS 请求地址，不能包含账号、查询参数或片段。")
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
        case .agentCLILogin(.codex): studioText("未能验证 Codex 登录。请核对认证目录和登录方式。")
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
    // Local transport metadata. Only the trusted initial system message selects a contract.
    var outputContract: AIOutputContract = .diagnosisV1
    private enum CodingKeys: String, CodingKey { case role, content }

    static func contract(for messages: [Self]) -> AIOutputContract {
        guard let first = messages.first, first.role == "system" else { return .diagnosisV1 }
        return first.outputContract
    }
}

/// Report observable transport milestones only. Never expose unverified text, reasoning or token fragments.
enum AIModelProgress: Sendable, Equatable {
    case invoking
    case receiving
}

typealias AIModelProgressHandler = @Sendable (AIModelProgress) async -> Void

protocol AIModelClient: Sendable {
    func complete(_ messages: [AIModelMessage]) async throws -> String
    func complete(_ messages: [AIModelMessage], progress: AIModelProgressHandler) async throws -> String
}

extension AIModelClient {
    func complete(_ messages: [AIModelMessage], progress: AIModelProgressHandler) async throws -> String {
        try Task.checkCancellation()
        await progress(.invoking)
        try Task.checkCancellation()
        return try await complete(messages)
    }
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
        if configuration?.wire == .responses {
            let body: [String: Any] = ["model": model, "stream": configuration?.streaming == true, "store": false,
                                       "input": messages.map { ["role": $0.role, "content": $0.content] }]
            return try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])
        }
        var body: [String: Any] = ["model": model, "stream": configuration?.streaming == true,
                                   "messages": messages.map { ["role": $0.role, "content": $0.content] }]
        // Custom endpoints, changed models and auto-routing gateways may reject provider-specific options.
        if let configuration, configuration.model == model,
           let preset = AIAPIPreset.matching(configuration.endpoint.absoluteString), model == preset.model {
            switch preset {
            case .openAI, .gemini:
                let contract = AIModelMessage.contract(for: messages)
                let schema = try JSONSerialization.jsonObject(with: contract.schema())
                body["response_format"] = ["type": "json_schema",
                                           "json_schema": ["name": contract.name, "strict": true, "schema": schema]]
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

    static func decode(_ data: Data, status: Int, wire: AIServiceProtocol = .chat) throws -> String {
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = envelope?["error"] as? [String: Any]
        guard (200...299).contains(status) else { throw failure(status: status, error: error) }
        if let value = envelope?["error"], !(value is NSNull) {
            let code = error?["code"] as? Int ?? (error?["code"] as? String).flatMap(Int.init)
            throw failure(status: code ?? status, error: error)
        }
        if wire == .responses {
            guard envelope?["status"] as? String == "completed" else { throw AIModelError.incompleteResponse }
            guard let output = envelope?["output"] as? [[String: Any]] else { throw AIModelError.invalidResponse }
            var text = ""
            for item in output {
                if item["type"] as? String == "reasoning" { continue }
                guard item["type"] as? String == "message" else { throw AIModelError.unexpectedToolCall }
                try validateMessage(item)
                guard item["role"] as? String == "assistant", item["status"] == nil || item["status"] as? String == "completed",
                      let parts = item["content"] as? [[String: Any]] else { throw AIModelError.invalidResponse }
                for part in parts {
                    if part["type"] as? String == "refusal" { throw AIModelError.responseFiltered }
                    guard part["type"] as? String == "output_text", let value = part["text"] as? String else {
                        throw AIModelError.invalidResponse
                    }
                    text += value
                }
            }
            guard !text.trimmed.isEmpty else { throw AIModelError.invalidResponse }
            return text.trimmed
        }
        guard let choice = (envelope?["choices"] as? [[String: Any]])?.first else { throw AIModelError.invalidResponse }
        if let reason = choice["finish_reason"], !(reason is NSNull) { try validateFinish(reason) }
        guard let message = choice["message"] as? [String: Any] else { throw AIModelError.invalidResponse }
        try validateMessage(message)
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

    private static func validateFinish(_ reason: Any) throws {
        switch reason as? String {
        case "stop": break
        case "tool_calls", "function_call": throw AIModelError.unexpectedToolCall
        case "content_filter", "sensitive": throw AIModelError.responseFiltered
        default: throw AIModelError.incompleteResponse
        }
    }

    private static func validateMessage(_ message: [String: Any]) throws {
        for key in ["tool_calls", "function_call"] {
            if let value = message[key], !(value is NSNull), (value as? [Any])?.isEmpty != true {
                throw AIModelError.unexpectedToolCall
            }
        }
        if let refusal = message["refusal"], !(refusal is NSNull), (refusal as? String) != "" {
            throw AIModelError.responseFiltered
        }
    }

    // Await only the first actual content delta. Keep partial output private until the
    // protocol terminal event and the same whole-answer validation as non-streaming.
    private func readEvents(_ stream: URLSession.AsyncBytes, expected: Int64,
                            progress: AIModelProgressHandler) async throws -> String {
        defer { stream.task.cancel() }
        let wireLimit = 2 * 1024 * 1024
        guard expected <= wireLimit else { throw AIModelError.responseTooLarge }
        var received = 0
        var decoder = StreamDecoder(wire: configuration.wire)
        var signalled = false
        for try await byte in stream {
            received += 1
            guard received <= wireLimit else { throw AIModelError.responseTooLarge }
            if received.isMultiple(of: 4096) { try Task.checkCancellation() }
            if let result = try decoder.feed(byte) {
                try Task.checkCancellation()
                return result
            }
            if !signalled && !decoder.content.isEmpty {
                try Task.checkCancellation()
                signalled = true
                await progress(.receiving)
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        throw AIModelError.incompleteResponse
    }

    private struct StreamDecoder {
        let wire: AIServiceProtocol
        var line = Data()
        var payload = Data()
        var previousCR = false
        var firstLine = true
        var event = ""
        var sequence: Int?
        var responseID: String?
        var content = Data()
        var stopped = false

        // Frame on bytes so that split multibyte scalars are decoded only once complete.
        mutating func feed(_ byte: UInt8) throws -> String? {
            let skip = previousCR && byte == 10
            previousCR = byte == 13
            if skip { return nil }
            guard previousCR || byte == 10 else {
                guard line.count < AIModelLimits.response else { throw AIModelError.responseTooLarge }
                line.append(byte)
                return nil
            }
            defer { line.removeAll(keepingCapacity: true) }
            if firstLine {
                if line.starts(with: [0xef, 0xbb, 0xbf]) { line.removeFirst(3) }
                firstLine = false
            }
            if line.isEmpty {
                defer { payload.removeAll(keepingCapacity: true); event = "" }
                return payload.isEmpty ? nil : try dispatch()
            }
            guard let field = String(data: line, encoding: .utf8) else { throw AIModelError.invalidResponse }
            let parts = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let value = parts.count == 2 ? parts[1] : Substring()
            let text = value.first == " " ? value.dropFirst() : value
            switch parts.first {
            case "event": event = String(text)
            case "data":
                if !payload.isEmpty { payload.append(10) }
                guard payload.count + text.utf8.count <= AIModelLimits.response else { throw AIModelError.responseTooLarge }
                payload.append(contentsOf: text.utf8)
            default: break // SSE comments, IDs, and reconnect hints never trigger a retry.
            }
            return nil
        }

        mutating func append(_ chunk: String) throws {
            guard content.count + chunk.utf8.count <= AIModelLimits.response else { throw AIModelError.responseTooLarge }
            content.append(contentsOf: chunk.utf8)
        }

        mutating func dispatch() throws -> String? {
            if wire == .chat && payload == Data("[DONE]".utf8) {
                let answer = String(decoding: content, as: UTF8.self).trimmed
                guard (event.isEmpty || event == "message"), stopped, !answer.isEmpty else {
                    throw AIModelError.incompleteResponse
                }
                return answer
            }
            guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw AIModelError.invalidResponse
            }
            if let error = json["error"], !(error is NSNull) {
                let details = error as? [String: Any]
                throw AIChatCompletionsClient.failure(status: details?["code"] as? Int ?? 200, error: details)
            }
            guard event != "error", json["type"] as? String != "error" else {
                throw AIChatCompletionsClient.failure(status: 200, error: json)
            }
            // Never mix different responses or replay out-of-order numbered events.
            let identity = wire == .chat ? json["id"] : (json["response"] as? [String: Any])?["id"]
            if let identity {
                guard let id = identity as? String, !id.isEmpty, responseID == nil || responseID == id else {
                    throw AIModelError.invalidResponse
                }
                responseID = id
            }
            if let raw = json["sequence_number"] {
                guard let number = raw as? Int, number >= 0, sequence.map({ number > $0 }) ?? true else {
                    throw AIModelError.invalidResponse
                }
                sequence = number
            }
            if wire == .responses { return try responses(json) }
            guard event.isEmpty || event == "message" || event == "chat.completion.chunk" else {
                throw AIModelError.invalidResponse
            }
            guard let choices = json["choices"] as? [[String: Any]] else { throw AIModelError.invalidResponse }
            if choices.isEmpty && json["usage"] != nil { return nil }
            guard !stopped, choices.count == 1, let choice = choices.first,
                  choice["index"] == nil || choice["index"] as? Int == 0, let delta = choice["delta"] as? [String: Any] else {
                throw AIModelError.invalidResponse
            }
            if let role = delta["role"], role as? String != "assistant" { throw AIModelError.invalidResponse }
            try AIChatCompletionsClient.validateMessage(delta)
            if let value = delta["content"], !(value is NSNull) {
                guard let text = value as? String else { throw AIModelError.invalidResponse }
                try append(text)
            }
            if let reason = choice["finish_reason"], !(reason is NSNull) {
                try AIChatCompletionsClient.validateFinish(reason)
                stopped = true
            }
            return nil
        }

        mutating func responses(_ json: [String: Any]) throws -> String? {
            guard let type = json["type"] as? String, event.isEmpty || event == "message" || event == type else {
                throw AIModelError.invalidResponse
            }
            switch type {
            case "response.output_text.delta":
                guard let chunk = json["delta"] as? String else { throw AIModelError.invalidResponse }
                try append(chunk)
            case "response.completed":
                guard let reply = json["response"] as? [String: Any] else { throw AIModelError.invalidResponse }
                let final = try JSONSerialization.data(withJSONObject: reply)
                guard final.count <= AIModelLimits.response else { throw AIModelError.responseTooLarge }
                let text = try AIChatCompletionsClient.decode(final, status: 200, wire: .responses)
                guard content.isEmpty || text == String(decoding: content, as: UTF8.self).trimmed else {
                    throw AIModelError.incompleteResponse
                }
                return text
            case "response.output_item.added", "response.output_item.done":
                guard let item = json["item"] as? [String: Any] else { throw AIModelError.invalidResponse }
                try AIChatCompletionsClient.validateMessage(item)
                guard let kind = item["type"] as? String, kind == "message" || kind == "reasoning" else {
                    throw AIModelError.unexpectedToolCall
                }
            case "response.content_part.added", "response.content_part.done":
                let part = json["part"] as? [String: Any]
                if part?["type"] as? String == "refusal" { throw AIModelError.responseFiltered }
                guard part?["type"] as? String == "output_text" else { throw AIModelError.invalidResponse }
            case "response.refusal.delta", "response.refusal.done": throw AIModelError.responseFiltered
            case "response.failed":
                let reply = json["response"] as? [String: Any]
                throw AIChatCompletionsClient.failure(status: 200, error: reply?["error"] as? [String: Any])
            case "response.incomplete": throw AIModelError.incompleteResponse
            case "response.created", "response.queued", "response.in_progress", "response.output_text.done",
                 "response.output_text.annotation.added": break
            default:
                if type.hasPrefix("response.reasoning_") { break }
                if type.contains("call") || type.contains("tool") { throw AIModelError.unexpectedToolCall }
                throw AIModelError.invalidResponse
            }
            return nil
        }
    }

    // Isolate explicit cleartext requests without a global ATS exception. Credentials and
    // evidence travel over stdin, never argv, shell, history, disk or inherited proxy settings.
    private func sendHTTP(_ body: Data) async throws -> String {
        let (status, payload) = try await Self.httpResponse(body, endpoint: configuration.endpoint, key: key)
        return try Self.decode(payload, status: status, wire: configuration.wire)
    }

    static func httpResponse(_ body: Data, endpoint: URL, key: String, proxy: [String: String] = [:],
                             stream: Bool = false) async throws -> (Int, Data) {
        guard endpoint.scheme?.lowercased() == "http", AIModelConfiguration.isAllowed(endpoint) else {
            throw AIModelError.invalidEndpoint
        }
        try AIModelCredentials.validate(key)
        let timeout = stream ? 108 : 45
        let limit = stream ? 2 * 1024 * 1024 : AIModelLimits.response
        func quoted(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
        }
        let input = """
        header = "Authorization: Bearer \(quoted(key))"
        header = "Content-Type: application/json"
        header = "Accept: \(stream ? "text/event-stream" : "application/json")"
        data-raw = "\(quoted(String(decoding: body, as: UTF8.self)))"

        """
        let command = Command(executable: "/usr/bin/curl", arguments: [
            "-q", "--silent", "--globoff", "--proto", "=http", "--max-time", String(timeout), "--no-location",
            "--max-redirs", "0", "--config", "-", "--write-out", "%{http_code}", "--url", endpoint.absoluteString
        ], environment: proxy)
        let result = try await CommandRunner.runInMemory(command, input: Data(input.utf8), timeout: TimeInterval(timeout + 3),
                                                         outputLimit: limit + 3)
        try Task.checkCancellation()
        if result.timedOut || result.exitCode == 28 { throw AIModelError.timedOut }
        if result.truncated { throw AIModelError.responseTooLarge }
        guard result.succeeded, result.exitedNormally,
              let status = Int(String(decoding: result.stdout.suffix(3), as: UTF8.self)) else { throw AIModelError.connectionFailed }
        if (300...399).contains(status) { throw AIModelError.redirect }
        return (status, result.stdout.dropLast(3))
    }

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        try await complete(messages, progress: { _ in })
    }

    func complete(_ messages: [AIModelMessage], progress: AIModelProgressHandler) async throws -> String {
        try Task.checkCancellation()
        try configuration.validate()
        try AIModelCredentials.validate(key)
        let body = try Self.requestData(model: configuration.model, messages: messages, configuration: configuration)
        guard body.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        await progress(.invoking)
        try Task.checkCancellation()
        if configuration.endpoint.scheme?.lowercased() == "http" { return try await sendHTTP(body) }
        var request = URLRequest(url: configuration.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw AIModelError.invalidResponse }
            let status = response.statusCode
            if (300...399).contains(status) { throw AIModelError.redirect }
            let success = (200...299).contains(status)
            if success, configuration.streaming, response.mimeType?.lowercased() == "text/event-stream" {
                return try await readEvents(stream, expected: response.expectedContentLength, progress: progress)
            }
            // Some gateways ignore stream=true and reply with a complete JSON document.
            // Parse that one response normally; never replay an already submitted request.
            let limit = success ? AIModelLimits.response : 8192
            let tooLarge: AIModelError = success ? .responseTooLarge : Self.failure(status: status, error: nil)
            guard response.expectedContentLength <= limit else { throw tooLarge }
            var data = Data()
            for try await byte in stream {
                guard data.count < limit else { throw tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try Self.decode(data, status: status, wire: configuration.wire)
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
        case .agentCLI(let agent): agent.options.service.map { "codex-service-" + ($0.identity?.uuidString ?? "draft") } ?? ("agent-" + agent.tool.rawValue)
        case .cli: "offline"
        }
    }

    var selectionLabel: String {
        switch self {
        case .api(let api): api.origin + " · " + api.model
        case .agentCLI(let agent):
            if let service = agent.options.service {
                "Codex · " + service.origin + " · " + agent.options.model
            } else { agent.tool.title }
        case .cli(let cli): studioText("离线 CLI") + " · " + cli.executable.lastPathComponent
        }
    }
}

extension Preferences {
    var aiChoices: [AIProviderConfiguration] {
        var choices = [AIProviderConfiguration]()
        if let cli = aiLocalCLI { choices.append(.cli(cli)) }
        if let agent = aiAgentCLI { choices.append(.agentCLI(agent)) }
        for agent in aiAlternateAgents ?? [] where !choices.contains(.agentCLI(agent)) {
            choices.append(.agentCLI(agent))
        }
        for api in [aiModel].compactMap({ $0 }) + (aiAlternateModels ?? []) where api.credentialID != nil {
            choices.append(.api(api))
        }
        return choices
    }

    static let aiClusterOverrideID = "cluster-override"

    func aiProvider(for connection: DesktopConnection?) -> AIProviderConfiguration? {
        guard let connection else { return aiProvider }
        let scope = AIPrivacyPolicy.key(connection)
        guard let id = aiClusterProviders?[scope] else { return aiProvider }
        if id == Self.aiClusterOverrideID { return aiClusterOverrides?[scope] }
        // If the pinned provider disappears, require another explicit choice. Don't fall back to a different host.
        return aiChoices.first { $0.selectionID == id }
    }
}
