import CryptoKit
import Darwin
import Foundation

/// Both ends run as the user. No shell startup, clipboard credentials, persistent listener or environment dump.
struct AICodexImport: Codable, Equatable, Sendable {
    let executable: String
    let home: String
    let proxy: String
    let bypass: String
    let certificate: String
    let serviceAddress: String?
    let customService: Bool
    let environmentKey: Bool

    init(environment: [String: String]) throws {
        func value(_ name: String) -> String {
            environment[name] ?? environment[name.lowercased()] ?? ""
        }
        executable = Toolchain.find("codex", in: value("PATH").split(separator: ":").map(String.init)
            .filter(AICodexEnvironment.validPath)) ?? ""
        home = value("CODEX_HOME")
        let address = [value("HTTPS_PROXY"), value("ALL_PROXY"), value("HTTP_PROXY")].first { !$0.isEmpty } ?? ""
        proxy = address.isEmpty ? "" : try AICodexEnvironment.proxyURL(address)
        bypass = proxy.isEmpty ? "" : value("NO_PROXY")
        certificate = [value("CODEX_CA_CERTIFICATE"), value("SSL_CERT_FILE")].first { !$0.isEmpty } ?? ""
        serviceAddress = AICodexService.safeBase(value("OPENAI_BASE_URL"))?.absoluteString
        customService = !value("OPENAI_BASE_URL").isEmpty || !value("CHATGPT_BASE_URL").isEmpty
        environmentKey = !value("OPENAI_API_KEY").isEmpty || !value("CODEX_API_KEY").isEmpty
        try validate()
    }

    func validate() throws {
        if let serviceAddress, !customService || AICodexService.safeBase(serviceAddress) == nil {
            throw AIModelError.codex(.transfer)
        }
        for path in [executable, home, certificate] where !path.isEmpty {
            guard AICodexEnvironment.validPath(path) else { throw AIModelError.codex(.transfer) }
        }
        if !proxy.isEmpty {
            _ = try AICodexEnvironment(route: .terminal, proxy: proxy, bypass: bypass).network()
        } else if !bypass.isEmpty { throw AIModelError.codex(.transfer) }
    }

    func draft() throws -> AICodexEnvironment {
        try validate()
        var draft = AICodexEnvironment(home: home, route: proxy.isEmpty ? .automatic : .terminal, proxy: proxy, bypass: bypass)
        if !certificate.isEmpty {
            draft.certificate = certificate
            draft.certificateDigest = try AICodexEnvironment.ca(certificate).digest
        }
        let hints = draft.hints(FileManager.default.homeDirectoryForCurrentUser)
        if !customService && !hints.customProvider { draft.model = hints.model; draft.effort = hints.effort }
        return draft
    }

    // A single, short-lived FIFO in a private directory. Only write to our own FIFO, never to a caller-supplied file.
    static func path(_ token: UUID) -> String { "/private/tmp/leodeck-\(token.uuidString)/settings" }
    static func send(_ text: String, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard let token = UUID(uuidString: text) else { throw AIModelError.codex(.transfer) }
        try writePacket(JSONEncoder().encode(Self(environment: environment)), to: path(token))
    }

    fileprivate static func writePacket(_ data: Data, to location: String) throws {
        var info = stat()
        guard lstat((location as NSString).deletingLastPathComponent, &info) == 0, info.st_uid == getuid(),
              info.st_mode & (S_IFMT | 0o777) == S_IFDIR | 0o700, lstat(location, &info) == 0,
              info.st_mode & S_IFMT == S_IFIFO, info.st_uid == getuid() else { throw AIModelError.codex(.transfer) }
        let fd = open(location, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AIModelError.codex(.transfer) }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == info.st_dev,
              opened.st_mode & S_IFMT == S_IFIFO, data.count < 8192,
              data.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == data.count
        else { throw AIModelError.codex(.transfer) }
    }

    static func receive(_ token: UUID, seconds: Int = 120) async throws -> Self {
        let data = try await readPacket(at: path(token), seconds: seconds)
        guard let value = try? JSONDecoder().decode(Self.self, from: data) else { throw AIModelError.codex(.transfer) }
        try value.validate()
        return value
    }

    fileprivate static func readPacket(at location: String, seconds: Int) async throws -> Data {
        let parent = (location as NSString).deletingLastPathComponent
        guard mkdir(parent, 0o700) == 0 else { throw AIModelError.codex(.transfer) }
        defer { rmdir(parent) }
        guard mkfifo(location, 0o600) == 0 else { throw AIModelError.codex(.transfer) }
        defer { unlink(location) }
        let fd = open(location, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AIModelError.codex(.transfer) }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = ContinuousClock.now + .seconds(seconds)
        while .now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { continue }
            guard n < buffer.count else { throw AIModelError.codex(.transfer) }
            return Data(buffer.prefix(n))
        }
        throw AIModelError.codex(.transfer)
    }
}

// Separate one-shot channel. Only the recipient's public key, the variable name and
// the destination host appear in the command. Never serialize a key into settings.
struct AICodexKeyImport: Sendable {
    private let recipient = Curve25519.KeyAgreement.PrivateKey()
    let id = UUID()
    let variable: String
    let destination: String

    static func allowed(_ variable: String) -> Bool {
        variable.range(of: #"^[A-Z][A-Z0-9_]{0,55}_API_KEY\z"#, options: .regularExpression) != nil
    }

    init(variable: String, destination: String) throws {
        guard Self.allowed(variable), Self.validHost(destination) else { throw AIModelError.codex(.serviceKey) }
        self.variable = variable
        self.destination = destination
    }

    private static func validHost(_ host: String) -> Bool {
        host.range(of: #"^(?:https?://)?(?:[a-zA-Z0-9.-]{1,253}|\[[0-9a-fA-F:]+\])(:[0-9]{1,5})?\z"#, options: .regularExpression) != nil
    }

    var arguments: [String] {
        [id.uuidString, recipient.publicKey.rawRepresentation.base64EncodedString(), variable, destination]
    }

    private static func path(_ id: UUID) -> String { "/private/tmp/leodeck-key-\(id.uuidString)/sealed" }
    private static func derive(_ secret: SharedSecret, arguments: [String]) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(arguments[0].utf8),
                                      sharedInfo: Data(arguments.joined(separator: ":").utf8), outputByteCount: 32)
    }

    static func send(_ args: [String], environment: [String: String], confirm: (String, String) -> Bool) throws {
        guard args.count == 4, let id = UUID(uuidString: args[0]), let data = Data(base64Encoded: args[1]),
              let target = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data),
              allowed(args[2]), validHost(args[3]), confirm(args[2], args[3]) else { throw AIModelError.codex(.transfer) }
        guard let value = environment[args[2]], (try? AIModelCredentials.validate(value)) != nil else {
            throw AIModelError.codex(.serviceKey)
        }
        let sender = Curve25519.KeyAgreement.PrivateKey()
        let secret = try sender.sharedSecretFromKeyAgreement(with: target)
        let encrypted = try AES.GCM.seal(Data(value.utf8), using: derive(secret, arguments: args))
        guard let packet = encrypted.combined else { throw AIModelError.codex(.transfer) }
        try AICodexImport.writePacket(sender.publicKey.rawRepresentation + packet, to: path(id))
    }

    func receive(seconds: Int = 120) async throws -> String {
        let packet = try await AICodexImport.readPacket(at: Self.path(id), seconds: seconds)
        try Task.checkCancellation()
        guard packet.count > 60,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: packet.prefix(32)),
              let secret = try? recipient.sharedSecretFromKeyAgreement(with: peer),
              let sealed = try? AES.GCM.SealedBox(combined: packet.dropFirst(32)),
              let data = try? AES.GCM.open(sealed, using: Self.derive(secret, arguments: arguments)),
              let value = String(data: data, encoding: .utf8) else { throw AIModelError.codex(.transfer) }
        try AIModelCredentials.validate(value)
        return value
    }
}
