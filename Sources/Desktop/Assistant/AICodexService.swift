import Foundation
import CryptoKit
import Network

enum AIServiceProtocol: String, Codable, Sendable, CaseIterable {
    case chat, responses
    var title: String { self == .chat ? "Chat Completions" : "Responses API" }
    var suffix: String { self == .chat ? "/chat/completions" : "/responses" }

    static func infer(_ address: String) -> Self? {
        allCases.first { address.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix($0.suffix) }
    }

    // Resolve an imported provider base only after the user chooses a protocol.
    // A manually entered API endpoint is always used verbatim.
    func suggestedEndpoint(_ address: String) -> String {
        var base = address.trimmed
        guard !base.isEmpty else { return "" }
        while base.last == "/" { base.removeLast() }
        if let wire = Self.infer(base) { base.removeLast(wire.suffix.count) }
        return base + suffix
    }
}

/// A validated base plus an opaque selection ID or endpoint-specific Keychain reference.
/// The credential is tied to the exact Responses URL, never to a provider name.
struct AICodexService: Codable, Equatable, Sendable {
    var address: String
    var credentialID: UUID?
    var profileID: UUID?
    var identity: UUID? { profileID ?? credentialID }
    var origin: String {
        guard let url = Self.safeBase(address), let host = url.host else { return "Responses" }
        return (url.scheme ?? "https") + "://" + host + (url.port.map { ":" + String($0) } ?? "")
    }

    static func safeBase(_ value: String) -> URL? {
        guard value.utf8.count <= 1024,
              value.range(of: #"^https?://(?:[A-Za-z0-9.-]+|\[[a-fA-F0-9:]+\])(?::[0-9]{1,5})?(?:/[A-Za-z0-9._~-]*)*\z"#, options: .regularExpression) != nil,
              let url = URL(string: value, encodingInvalidCharacters: false),
              AIModelConfiguration.isAllowed(url), url.absoluteString == value,
              !url.pathComponents.contains("."), !url.pathComponents.contains(".."),
              !value.lowercased().contains("/sk-") else { return nil }
        return url
    }

    static func base(from address: String) -> String {
        var value = address.trimmed
        while value.last == "/" { value.removeLast() }
        if value.hasSuffix("/responses") { value.removeLast("/responses".count) }
        return value
    }

    func configuration(model: String) throws -> AIModelConfiguration {
        guard Self.safeBase(address) != nil else { throw AIModelError.codex(.serviceURL) }
        guard AIServiceProtocol.infer(address) != .chat else { throw AIModelError.codex(.wire) }
        guard AICodexEnvironment.validModel(model) else { throw AIModelError.codex(.serviceModel) }
        return try AIModelConfiguration(address: Self.base(from: address) + "/responses", model: model,
                                        credentialID: credentialID, wire: .responses)
    }

    func key(model: String, supplied: String?) throws -> String {
        let config = try configuration(model: model)
        if let supplied, !supplied.isEmpty {
            try AIModelCredentials.validate(supplied)
            return supplied
        }
        guard credentialID != nil else { throw AIModelError.codex(.serviceKey) }
        return try AIModelCredentials.read(config)
    }

    func arguments(model: String) throws -> [String] {
        _ = try configuration(model: model)
        let base = Self.base(from: address)
        // No token or user-supplied TOML fragments in argv. Use a private variable only in the signed exec child.
        let provider = #"model_providers.leodeck={ name="LEO Deck", base_url="\#(base)", env_key="LEO_DECK_SERVICE_KEY", wire_api="responses", requires_openai_auth=false, supports_websockets=false, request_max_retries=0, stream_max_retries=0 }"#
        return ["-c", #"model_provider="leodeck""#, "-c", provider]
    }

    static func issue(_ error: AIModelError) -> AIModelError {
        switch error {
        case .agentCLILogin, .authentication, .invalidKey, .codex(.refresh), .codex(.rejected): .codex(.serviceAuth)
        case .agentAccess, .forbidden, .invalidModel: .codex(.serviceModel)
        case .endpointNotFound: .codex(.serviceURL)
        case .requestRejected, .invalidResponse: .codex(.wire)
        case .missingKey: .codex(.serviceKey)
        default: error
        }
    }
}

/// Pins the reviewed configuration, never a credential. Only a user-approved, unscoped
/// key needs a fingerprint: a later login must not substitute a different account.
struct AICodexFollow: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case official, providerToken, environment, keychain, approvedFile, approvedEnvironment, pending
        var title: String {
            switch self {
            case .official: studioText("官方登录")
            case .providerToken: studioText("服务专用配置")
            case .environment, .approvedEnvironment: studioText("环境变量")
            case .keychain: studioText("此地址的钥匙串密钥")
            case .approvedFile: studioText("已授权的 auth.json")
            case .pending: studioText("等待授权")
            }
        }
    }
    let home: String
    let provider: String
    let address: String?
    let terminalBase: String?
    let variable: String?
    let hasToken: Bool
    let requiresLogin: Bool
    var source: Source
    var fingerprint: Data?
}

extension AICodexEnvironment {
    private func snapshot(_ user: URL, terminal: String?, token: ((String) -> Void)? = nil) throws -> (Hints, AICodexFollow) {
        let root = try directory(user)
        let path = root.appendingPathComponent("config.toml").path
        var hints = Hints()
        var info = stat()
        if lstat(path, &info) == 0 {
            guard let bytes = try? Self.read(path, limit: 256 * 1024, owned: true),
                  let text = String(data: bytes, encoding: .utf8) else { throw AIModelError.codex(.directory) }
            hints = Hints(text, token: token)
        } else if errno != ENOENT { throw AIModelError.codex(.directory) }
        if hints.dynamicAuth { throw AIModelError.codex(.dynamicAuth) }
        if hints.ambiguous { throw AIModelError.codex(.conflict) }
        if hints.unsupported { throw AIModelError.codex(.unsupportedService) }
        if let terminal {
            guard AICodexService.safeBase(terminal) != nil else { throw AIModelError.codex(.serviceURL) }
            if let url = hints.endpoint, url.absoluteString != terminal { throw AIModelError.codex(.conflict) }
            if hints.provider != "openai" && hints.endpoint == nil { throw AIModelError.codex(.unsupportedService) }
        }
        let address = hints.endpoint?.absoluteString ?? terminal
        if hints.customProvider && address == nil { throw AIModelError.codex(.unsupportedService) }
        if hints.wire == .chat || AIServiceProtocol.infer(address ?? "") == .chat { throw AIModelError.codex(.wire) }
        let pin = AICodexFollow(home: root.path, provider: hints.provider, address: address, terminalBase: terminal,
                                 variable: hints.keyVariable, hasToken: hints.hasToken, requiresLogin: hints.requiresLogin,
                                 source: address == nil ? .official : .pending)
        return (hints, pin)
    }

    /// Only called to prepare a draft. Changing providers never mutates an activated connection.
    func following(_ user: URL, terminal: String? = nil, saved: [AIAgentCLIConfiguration] = [],
                   environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        var next = self
        if next.store == .dedicated { next.store = .automatic }
        let (hints, candidate) = try next.snapshot(user, terminal: terminal)
        var pin = candidate
        next.model = hints.model
        next.effort = hints.effort
        next.service = nil
        if let address = pin.address {
            let matches = saved.compactMap { $0.options.service }.filter { $0.address == address }
            let ids = Set(matches.compactMap(\.credentialID))
            var target = AICodexService(address: address)
            if pin.hasToken {
                pin.source = .providerToken
            } else if let variable = pin.variable, variable != "OPENAI_API_KEY", variable != "CODEX_API_KEY",
                      variable == pin.provider.uppercased().replacingOccurrences(of: "-", with: "_") + "_API_KEY",
                      environment[variable] != nil {
                pin.source = .environment
            } else if ids.count == 1 {
                pin.source = .keychain
                target.credentialID = ids.first
            } else if ids.count > 1 { throw AIModelError.codex(.conflict) }
            let prior = saved.first { $0.options.follow == pin && $0.options.service?.address == address }
            target.profileID = prior?.options.service?.profileID ?? UUID()
            next.service = target
        }
        next.follow = pin
        return next
    }

    func refreshed(_ user: URL, token: ((String) -> Void)? = nil) throws -> Self {
        guard let pin = follow else { return self }
        let (hints, candidate) = try snapshot(user, terminal: pin.terminalBase, token: token)
        var current = candidate
        current.source = pin.source
        current.fingerprint = pin.fingerprint
        guard current == pin, service?.address == pin.address, (pin.source == .official) == (service == nil)
        else { throw AIModelError.codex(.followChanged) }
        var next = self
        if !hints.model.isEmpty { next.model = hints.model }
        next.effort = hints.effort
        return next
    }

    private func unscopedKey(_ user: URL, file: Bool, environment: [String: String]) throws -> String {
        if !file {
            guard let name = follow?.variable, AICodexKeyImport.allowed(name), let key = environment[name]
            else { throw AIModelError.codex(.terminalKey) }
            return key
        }
        let path = try directory(user).appendingPathComponent("auth.json").path
        guard let data = try? Self.read(path, limit: 64 * 1024, owned: true),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["auth_mode", "OPENAI_API_KEY", "tokens", "last_refresh"]),
              object["auth_mode"] == nil || object["auth_mode"] as? String == "apikey",
              object["tokens"] == nil || object["tokens"] is NSNull,
              object["last_refresh"] == nil || object["last_refresh"] is NSNull,
              let key = object["OPENAI_API_KEY"] as? String else { throw AIModelError.codex(.unbound) }
        return key
    }

    // Invoked only by the explicit authorization button for the visible target.
    func authorizing(_ user: URL, file: Bool, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        var next = try refreshed(user)
        guard next.service != nil, next.follow?.source == .pending else { throw AIModelError.codex(.unbound) }
        let key = try next.unscopedKey(user, file: file, environment: environment)
        try AIModelCredentials.validate(key)
        next.follow?.source = file ? .approvedFile : .approvedEnvironment
        next.follow?.fingerprint = Data(SHA256.hash(data: Data(key.utf8)))
        return next
    }

    func serviceKey(_ user: URL, supplied: String?, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        var token: String?
        let current = try refreshed(user) { token = $0 }
        guard let service = current.service else { throw AIModelError.codex(.serviceURL) }
        _ = try service.configuration(model: current.model)
        if supplied?.isEmpty == false || follow == nil || follow?.source == .keychain {
            return try service.key(model: current.model, supplied: supplied)
        }
        guard let pin = follow else { throw AIModelError.codex(.unbound) }
        let key: String
        switch pin.source {
        case .providerToken:
            guard let token else { throw AIModelError.codex(.rotated) }
            key = token
        case .environment, .approvedEnvironment, .approvedFile:
            key = try current.unscopedKey(user, file: pin.source == .approvedFile, environment: environment)
            if pin.source != .environment, pin.fingerprint != Data(SHA256.hash(data: Data(key.utf8))) {
                throw AIModelError.codex(.rotated)
            }
        case .pending: throw AIModelError.codex(pin.variable == nil ? .unbound : .terminalKey)
        default: throw AIModelError.codex(.unbound)
        }
        guard (try? AIModelCredentials.validate(key)) != nil else { throw AIModelError.codex(.rotated) }
        return key
    }
}


/// Standalone follows 307/308 redirects, including the original POST body. For HTTP
/// give it only a one-use loopback capability. The upstream request has one fixed
/// endpoint, no forwarded headers and no redirects. No listener survives the invocation.
final class AICodexHTTPRelay: Sendable {
    private let listener: NWListener
    private let events: AsyncThrowingStream<NWConnection?, Error>
    let capability = UUID().uuidString

    init() throws {
        let settings = NWParameters.tcp
        settings.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: settings)
        listener.newConnectionLimit = 1
        self.listener = listener
        events = AsyncThrowingStream { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(nil)
                case .failed, .waiting, .cancelled: continuation.finish(throwing: AIModelError.connectionFailed)
                default: break
                }
            }
            listener.newConnectionHandler = { connection in
                continuation.yield(connection)
                continuation.finish()
            }
        }
    }

    func start() async throws -> UInt16 {
        listener.start(queue: .global(qos: .userInitiated))
        var iterator = events.makeAsyncIterator()
        guard let event = try await iterator.next(), event == nil, let port = listener.port else {
            throw AIModelError.connectionFailed
        }
        return port.rawValue
    }

    func stop() { listener.cancel() }

    func serve(endpoint: URL, key: String, proxy: [String: String]) async throws {
        var iterator = events.makeAsyncIterator()
        guard let client = try await iterator.next() ?? nil else { throw AIModelError.connectionFailed }
        listener.cancel()
        client.start(queue: .global(qos: .userInitiated))
        defer { client.cancel() }
        try await withTaskCancellationHandler {
            let input = try await request(client)
            try Task.checkCancellation()
            let (status, body) = try await AIChatCompletionsClient.httpResponse(input, endpoint: endpoint, key: key,
                                                                                proxy: proxy, stream: true)
            let contentType = (200...299).contains(status) ? "text/event-stream" : "application/json"
            var output = Data("HTTP/1.1 \(status) Result\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            output.append(body)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                client.send(content: output, completion: .contentProcessed { error in
                    if error != nil { continuation.resume(throwing: AIModelError.connectionFailed) }
                    else { continuation.resume() }
                })
            }
        } onCancel: { client.cancel() }
    }

    private func request(_ client: NWConnection) async throws -> Data {
        var buffer = Data()
        var start: Int?
        var size = 0
        while true {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, _, _, error in
                    guard error == nil, let bytes, !bytes.isEmpty else {
                        continuation.resume(throwing: AIModelError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: bytes)
                }
            }
            buffer.append(chunk)
            if start == nil {
                guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if buffer.count > 16384 { throw AIModelError.invalidResponse }
                    continue
                }
                let lines = String(decoding: buffer[..<separator.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var headers = [String: String]()
                for line in lines.dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2 else { throw AIModelError.invalidResponse }
                    let name = parts[0].lowercased()
                    guard headers[name] == nil else { throw AIModelError.invalidResponse }
                    headers[name] = String(parts[1]).trimmed
                }
                guard lines.first == "POST /v1/responses HTTP/1.1",
                      headers["authorization"] == "Bearer " + capability,
                      headers["transfer-encoding"] == nil, headers["content-encoding"] == nil,
                      let length = Int(headers["content-length"] ?? ""), (1...524288).contains(length)
                else { throw AIModelError.invalidResponse }
                start = separator.upperBound
                size = length
            }
            if let start, buffer.count >= start + size {
                let data = Data(buffer[start...])
                guard data.count == size, String(data: data, encoding: .utf8) != nil,
                      (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw AIModelError.invalidResponse }
                return data
            }
        }
    }
}
