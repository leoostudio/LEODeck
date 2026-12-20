import CFNetwork
import CryptoKit
import Darwin
import Foundation
import Security

/// No token, API key, credential-bearing URL or arbitrary environment dictionary is persisted.
struct AICodexEnvironment: Equatable, Codable, Sendable {
    enum Store: String, CaseIterable, Codable, Sendable { case automatic, file, keyring, auto, dedicated }
    enum Route: String, CaseIterable, Codable, Sendable { case automatic, system, terminal, custom, direct }
    var service: AICodexService?
    var follow: AICodexFollow?
    var home = ""
    var store = Store.automatic
    var route = Route.automatic
    var proxy = ""
    var bypass = ""
    var model = ""
    var effort = ""
    var certificate = ""
    var certificateDigest = ""
    static let efforts = ["", "none", "minimal", "low", "medium", "high", "xhigh"]
    static var dedicatedHome: URL { EnvironmentFiles.applicationSupport.directory.appendingPathComponent("Codex Login") }

    func directory(_ user: URL) throws -> URL {
        let candidate = store == .dedicated ? Self.dedicatedHome.path :
            (home.isEmpty ? user.appendingPathComponent(".codex").path : home)
        guard Self.validPath(candidate), let physical = AILocalCLIConfiguration.physicalPath(candidate),
              physical == candidate, physical != "/", physical != user.path,
              (try? URL(fileURLWithPath: physical).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { throw AIModelError.codex(home.isEmpty && store != .dedicated ? .missing : .directory) }
        return URL(fileURLWithPath: physical, isDirectory: true)
    }

    static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count < 1024 && path == path.trimmed &&
            path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func validModel(_ name: String) -> Bool {
        name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.:/-]{0,127}$"#, options: .regularExpression) != nil &&
            !name.lowercased().hasPrefix("sk-")
    }

    /// Open a bounded regular file, never a symlink or blocking pipe.
    static func read(_ path: String, limit: Int, owned: Bool = false) throws -> Data {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              !owned || (info.st_uid == getuid() && info.st_nlink == 1 && info.st_mode & 0o022 == 0),
              let data = try file.read(upToCount: limit + 1), data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    /// Intentionally accept only simple, quoted top-level values. Never load hooks, providers or commands.
    struct Hints: Equatable, Sendable {
        var storage: String?
        var model = ""
        var effort = ""
        var customProvider = false
        var endpoint: URL?
        var wire: AIServiceProtocol?
        var keyVariable: String?
        var unsupported = false
        var provider = "openai"
        var dynamicAuth = false
        var hasToken = false
        var requiresLogin = false
        var ambiguous = false

        // A deliberately narrow TOML subset. Never evaluate config, hooks, commands or shell expansions.
        init(_ text: String = "", token: ((String) -> Void)? = nil) {
            var section = ""
            var seen = Set<String>()
            var providerTable = false
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = String(raw).trimmed
                if line.hasPrefix("#") || line.isEmpty { continue }
                if line.contains("\"\"\"") || line.contains("'''") { unsupported = true; break }
                let table = "model_providers." + provider
                if line.hasPrefix("[") {
                    let header = String(line.prefix { $0 != "#" }).trimmed
                    guard header.last == "]" else { unsupported = true; break }
                    section = String(header.dropFirst().dropLast()).trimmed
                    guard !section.isEmpty else { unsupported = true; break }
                    if section == table {
                        if providerTable { ambiguous = true }
                        providerTable = true
                    } else if section == table + ".auth" { dynamicAuth = true }
                    else if section.hasPrefix(table + ".") { unsupported = true }
                    continue
                }
                guard section.isEmpty || section == table else { continue }
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let key = String(parts[0]).trimmed
                let value = String(parts[1]).trimmed
                if section.isEmpty {
                    if key == "profile" || key.hasPrefix("model_providers.") || key == "model_providers" {
                        unsupported = true
                    }
                    guard ["model", "model_provider", "openai_base_url", "chatgpt_base_url",
                           "model_reasoning_effort", "cli_auth_credentials_store"].contains(key) else { continue }
                } else {
                    if key == "auth" || key.hasPrefix("auth.") { dynamicAuth = true }
                    if ["http_headers", "env_http_headers", "query_params"].contains(key) { unsupported = true }
                    guard ["base_url", "env_key", "wire_api", "experimental_bearer_token", "requires_openai_auth"].contains(key) else { continue }
                }
                guard seen.insert(section + ":" + key).inserted else { ambiguous = true; continue }
                if key == "requires_openai_auth" {
                    let flag = String(value.prefix { $0 != "#" }).trimmed
                    if !["true","false"].contains(flag) { unsupported = true }
                    requiresLogin = flag == "true"
                    continue
                }
                guard let quote = value.first, quote == "\"" || quote == "'",
                      let end = value.dropFirst().firstIndex(of: quote) else { unsupported = true; continue }
                let tail = String(value[value.index(after: end)...]).trimmed
                let item = String(value[value.index(after: value.startIndex)..<end])
                guard (tail.isEmpty || tail.hasPrefix("#")), !item.contains("\\") else { unsupported = true; continue }
                switch key {
                case "model_provider":
                    guard item.range(of: #"^[A-Za-z0-9_-]{1,80}\z"#, options: .regularExpression) != nil,
                          !item.lowercased().hasPrefix("sk-") else { unsupported = true; continue }
                    provider = item
                    customProvider = item != "openai" || customProvider
                case "openai_base_url", "base_url":
                    if endpoint != nil { ambiguous = true }
                    customProvider = true
                    endpoint = AICodexService.safeBase(item)
                    if endpoint == nil { unsupported = true }
                case "env_key":
                    if AICodexKeyImport.allowed(item) { keyVariable = item } else { unsupported = true }
                case "experimental_bearer_token":
                    hasToken = true
                    token?(item)
                case "wire_api":
                    wire = AIServiceProtocol(rawValue: item)
                    if wire == nil { unsupported = true }
                case "cli_auth_credentials_store": storage = item
                case "model" where validModel(item): model = item
                case "model_reasoning_effort" where efforts.contains(item): effort = item
                case "chatgpt_base_url": customProvider = true; unsupported = true
                default: break
                }
            }
            // A top-level OpenAI override cannot supply the destination for a
            // different provider's credentials, regardless of declaration order.
            if seen.contains(":openai_base_url") && (provider != "openai" || providerTable) {
                ambiguous = true
            }
            if hasToken && keyVariable != nil { ambiguous = true }
        }
    }

    func hints(_ user: URL) -> Hints {
        guard store != .dedicated, let root = try? directory(user),
              let data = try? Self.read(root.appendingPathComponent("config.toml").path, limit: 256 * 1024),
              let text = String(data: data, encoding: .utf8) else { return Hints() }
        return Hints(text)
    }

    struct Login: Sendable {
        let directory: URL
        let mode: Store
        let file: URL?
        var usesRealPath: Bool { mode != .file }
    }

    // Codex opens this UUID O_RDWR on app-server startup, even when it already exists.
    // Never grant directory writes, follow links, or allow replacing another user's file.
    static func validateInstallationID(_ file: String) throws -> Bool {
        var info = stat()
        if lstat(file, &info) != 0 {
            if errno == ENOENT { return false }
            throw AIModelError.codex(.installationID)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o022 == 0, AILocalCLIConfiguration.physicalPath(file) == file,
              let data = try? read(file, limit: 64), let value = String(data: data, encoding: .ascii),
              UUID(uuidString: value.trimmed) != nil else { throw AIModelError.codex(.installationID) }
        return true
    }

    func resolve(_ user: URL) throws -> Login {
        let root = try directory(user)
        let path = root.appendingPathComponent("auth.json").path
        let file = AILocalCLIConfiguration.regularFile(path)
        var mode = store
        if mode == .dedicated { mode = .keyring }
        if mode == .automatic {
            switch hints(user).storage {
            case "file": mode = .file
            case "keyring": mode = .keyring
            case "auto": mode = .auto
            case nil: mode = file == nil ? .auto : .file
            default: throw AIModelError.codex(.temporary)
            }
        }
        if mode != .keyring && file != nil && file?.path != path { throw AIModelError.codex(.directory) }
        if mode == .file && file == nil { throw AIModelError.codex(.missing) }
        return Login(directory: root, mode: mode, file: mode == .keyring ? nil : file)
    }

    static func proxyURL(_ text: String) throws -> String {
        guard text.utf8.count < 512, !text.contains("%"), !text.contains("\\"),
              let url = URL(string: text, encodingInvalidCharacters: false),
              ["http", "https", "socks5", "socks5h"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, let port = url.port, (1...65535).contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path), !text.contains("@") else { throw AIModelError.codex(.proxy) }
        return url.absoluteString
    }

    static func systemProxy(_ settings: [String: Any]) throws -> String? {
        func enabled(_ key: String) -> Bool { (settings[key] as? NSNumber)?.boolValue == true }
        if enabled("ProxyAutoConfigEnable") || enabled("ProxyAutoDiscoveryEnable") {
            throw AIModelError.codex(.pac)
        }
        for prefix in ["HTTPS", "SOCKS"] where enabled(prefix + "Enable") {
            guard let host = settings[prefix + "Proxy"] as? String, let port = settings[prefix + "Port"] as? Int,
                  !host.contains("/"), !host.contains("@") else { throw AIModelError.codex(.proxy) }
            return try proxyURL((prefix == "SOCKS" ? "socks5h://" : "http://") + host + ":\(port)")
        }
        return nil
    }

    func network() throws -> [String: String] {
        var address: String?
        var exceptions = ""
        switch route {
        case .direct: break
        case .terminal, .custom:
            address = try Self.proxyURL(proxy)
            exceptions = bypass
        case .automatic, .system:
            let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
            address = try Self.systemProxy(settings)
            if route == .system && address == nil { throw AIModelError.codex(.proxy) }
            if let list = settings["ExceptionsList"] as? [String] {
                exceptions = list.map { $0.hasPrefix("*.") ? String($0.dropFirst()) : $0 }.joined(separator: ",")
            }
        }
        guard let address else { return [:] }
        var result = ["HTTPS_PROXY": address, "HTTP_PROXY": address, "ALL_PROXY": address]
        if !exceptions.isEmpty {
            guard exceptions.utf8.count < 4096, exceptions.range(of: #"^[a-zA-Z0-9_.:,\[\]/ *-]+$"#, options: .regularExpression) != nil
            else { throw AIModelError.codex(.proxy) }
            result["NO_PROXY"] = exceptions
        }
        return result
    }

    static func ca(_ path: String) throws -> (data: Data, digest: String) {
        guard validPath(path), AILocalCLIConfiguration.physicalPath(path) == path,
              let data = try? read(path, limit: 2 * 1024 * 1024),
              let text = String(data: data, encoding: .ascii) else { throw AIModelError.codex(.certificate) }
        var pem = ""
        var inside = false
        var count = 0
        for line in text.split(whereSeparator: \.isNewline) {
            if !inside && (line.hasPrefix("#") || line.trimmingCharacters(in: .whitespaces).isEmpty) { continue }
            if !inside && line == "-----BEGIN CERTIFICATE-----" { inside = true; continue }
            guard inside else { throw AIModelError.codex(.certificate) }
            if line == "-----END CERTIFICATE-----" {
                guard let der = Data(base64Encoded: pem), SecCertificateCreateWithData(nil, der as CFData) != nil
                else { throw AIModelError.codex(.certificate) }
                count += 1; inside = false; pem = ""
            } else { pem += line }
        }
        guard count > 0 && !inside else { throw AIModelError.codex(.certificate) }
        return (data, Data(SHA256.hash(data: data)).base64EncodedString())
    }

    func validate() throws {
        if let service { _ = try service.configuration(model: model) }
        guard model.isEmpty || Self.validModel(model), Self.efforts.contains(effort) else { throw AIModelError.invalidModel }
        if !certificate.isEmpty {
            guard try Self.ca(certificate).digest == certificateDigest else { throw AIModelError.codex(.certificate) }
        }
        _ = try network()
    }
}
