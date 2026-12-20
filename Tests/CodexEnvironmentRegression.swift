import Foundation

@MainActor
enum CodexEnvironmentRegression {
    private static func standalone(_ executable: URL, in root: URL) throws -> AIAgentCLIInstallation {
        let files = FileManager.default
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let release = root.appendingPathComponent("packages/standalone/releases/0.179.0-\(triple)")
        let bin = release.appendingPathComponent("bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let entry = bin.appendingPathComponent("codex")
        let native = executable.resolvingSymlinksInPath()
        if native.path.hasSuffix("/CodexCLI.app/Contents/MacOS/codex") {
            // The bundled CLI's signature covers its Info.plist and resources.
            let bundle = native.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            try files.copyItem(at: bundle, to: release.appendingPathComponent("CodexCLI.app"))
            try files.createSymbolicLink(atPath: entry.path, withDestinationPath: "../CodexCLI.app/Contents/MacOS/codex")
        } else {
            try files.copyItem(at: native, to: entry)
        }
        try Data("secret".utf8).write(to: bin.appendingPathComponent("private.txt"))
        guard let canonical = AILocalCLIConfiguration.physicalPath(root.path) else { throw CocoaError(.fileNoSuchFile) }
        let packages = AIAgentCLIInstallation.standalone(in: URL(fileURLWithPath: canonical))
        guard packages.count == 1, let cli = packages.first, cli.origin == "Standalone"
        else { throw DesktopReadError("Missing Standalone release") }
        return cli
    }

    /// No real login, model request or new Keychain item. Use a fresh namespace and a synthetic file fallback.
    static func inspect(_ path: String, in root: URL) async throws {
        let scope = root.appendingPathComponent("empty-keychain-test")
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        try Data("this is deliberately invalid TOML".utf8).write(to: scope.appendingPathComponent("config.toml"))
        try Data(#"{"OPENAI_API_KEY":"synthetic-offline-key"}"#.utf8).write(to: scope.appendingPathComponent("auth.json"))
        let installation = try standalone(URL(fileURLWithPath: path), in: scope)
        guard let physical = AILocalCLIConfiguration.physicalPath(scope.path) else { throw AIModelError.agentCLIUnsupported }
        for store in [AICodexEnvironment.Store.keyring, .auto, .file] {
            let options = AICodexEnvironment(home: physical, store: store, route: .direct)
            let client = AIAgentCLIClient(configuration: try .init(installation: installation, options: options))
            do {
                try await client.verify()
                if store == .keyring { throw DesktopReadError("Empty Keychain unexpectedly signed in") }
            } catch AIModelError.agentCLILogin(.codex) where store == .keyring { continue }
        }
        if ProcessInfo.processInfo.environment["LEODECK_TEST_CODEX_HTTPS"] == "1" {
            let probe = AIConnectionTest()
            let missing = AICodexEnvironment(home: physical + "/missing", route: .direct)
            probe.checkNetwork(installation, options: missing)
            try await MaintenanceSmoke.wait { !probe.busy }
            guard probe.state == .verified, probe.passed == [.network], probe.resolvedStore == nil else {
                throw DesktopReadError("Anonymous network test depended on a sign-in")
            }
        }
        if let base = ProcessInfo.processInfo.environment["LEODECK_HTTP_BASE"] {
            guard base.hasPrefix("http://127.0.0.1:") else { throw AIModelError.invalidEndpoint }
            try Data("""
            model = "custom-qa"
            model_provider = "fixture"
            [model_providers.fixture]
            base_url = "\(base)"
            experimental_bearer_token = "synthetic-secret"
            """.utf8).write(to: scope.appendingPathComponent("config.toml"))
            let options = try AICodexEnvironment(home: physical, route: .direct).following(root)
            let activated = try AIAgentCLIConfiguration(installation: installation, options: options)
            let files = EnvironmentFiles(directory: root.appendingPathComponent("follow-persistence"))
            let model = WorkbenchModel(files: files)
            guard model.saveAIProvider(.agentCLI(activated)), case .agentCLI(let loaded) = try files.load().aiProvider,
                  loaded.options == options, loaded.options.service?.credentialID == nil,
                  loaded.options.service?.profileID != nil,
                  !String(decoding: try JSONEncoder().encode(loaded), as: UTF8.self).contains("synthetic-secret")
            else { throw AIModelError.saveFailed }
            let client = AIAgentCLIClient(configuration: loaded)
            try await client.verify()
            try await client.checkNetwork()
            let input = [AIModelMessage(role: "user", content: "synthetic-status-marker\n\"example\"")]
            let result = try await client.complete(input)
            guard result.contains("Fixture result") else { throw AIModelError.invalidResponse }
            let blocked = AICodexEnvironment(service: .init(address: base + "/redirect"), route: .direct, model: "custom-qa")
            let redirected = AIAgentCLIClient(configuration: try .init(installation: installation, options: blocked),
                                              draftKey: "synthetic-secret")
            do {
                _ = try await redirected.complete(input)
                throw DesktopReadError("CLI followed an HTTP redirect")
            } catch AIModelError.redirect { }
            for path in ["/chat/completions", "/redirect"] {
                let config = try AIModelConfiguration(address: base + path, model: "custom-qa")
                let api = AIChatCompletionsClient(configuration: config, key: "synthetic-secret")
                do {
                    let answer = try await api.complete(input)
                    guard path != "/redirect", answer == "Fixture result" else { throw AIModelError.invalidResponse }
                } catch AIModelError.redirect where path == "/redirect" { }
            }
            print("PASS signed Standalone HTTP config reuse, anonymous HEAD, direct HTTP API and redirect refusal")
        }
        if let base = ProcessInfo.processInfo.environment["LEODECK_CUSTOM_BASE"],
           let certificate = ProcessInfo.processInfo.environment["LEODECK_CUSTOM_CA"] {
            guard base.hasPrefix("https://127.0.0.1:") else { throw AIModelError.invalidEndpoint }
            let options = AICodexEnvironment(service: .init(address: base), home: physical + "/missing",
                                              route: .direct, model: "custom-qa", certificate: certificate,
                                              certificateDigest: try AICodexEnvironment.ca(certificate).digest)
            let config = try AIAgentCLIConfiguration(installation: installation, options: options)
            let client = AIAgentCLIClient(configuration: config, draftKey: "synthetic-secret")
            try await client.verify()
            try await client.checkNetwork()
            let result = try await client.complete([.init(role: "user", content: "synthetic-status-marker")])
            guard result.contains("Fixture result") else { throw AIModelError.invalidResponse }
            if ProcessInfo.processInfo.environment["LEODECK_TEST_SERVICE_KEYCHAIN"] == "1" {
                var record = try options.service!.configuration(model: options.model)
                let id = try AIModelCredentials.store("synthetic-secret", endpoint: record.endpoint)
                record.credentialID = id
                defer { try? AIModelCredentials.remove(record) }
                let other = try AIModelConfiguration(address: "https://fixture.invalid/v1/responses", model: "custom-qa",
                                                     credentialID: id, wire: .responses)
                guard (try? AIModelCredentials.read(other)) == nil else { throw AIModelError.keychain }
                let saved = try config.withServiceCredential(id)
                let followHome = root.appendingPathComponent("saved-key-follow")
                try FileManager.default.createDirectory(at: followHome, withIntermediateDirectories: true)
                try Data("model='custom-qa'\nopenai_base_url='\(base)'".utf8)
                    .write(to: followHome.appendingPathComponent("config.toml"))
                guard let canonical = AILocalCLIConfiguration.physicalPath(followHome.path) else { throw CocoaError(.fileNoSuchFile) }
                let matched = try AICodexEnvironment(home: canonical)
                    .following(root, saved: [saved])
                guard matched.follow?.source == .keychain, try matched.serviceKey(root, supplied: nil) == "synthetic-secret"
                else { throw AIModelError.keychain }
                let stored = try JSONDecoder().decode(AIAgentCLIConfiguration.self, from: JSONEncoder().encode(saved))
                let restored = try AIProviderConfiguration.agentCLI(stored).makeClient()
                _ = try await restored.complete([.init(role: "user", content: "synthetic-status-marker")])
                try AIModelCredentials.remove(record)
                guard (try? AIModelCredentials.read(record)) == nil else { throw AIModelError.keychain }
                print("PASS temporary Keychain service credential, different endpoint denied, restored CLI and cleanup")
            }
            print("PASS real signed Standalone routes to isolated HTTPS Responses fixture without official auth")
        }
        print("PASS signed Standalone inside CODEX_HOME ignores hidden config, distinguishes empty Keychain and uses isolated auto fallback")
    }

    private static func followRegression(_ root: URL) throws {
        let folder = root.appendingPathComponent("follow")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let options = AICodexEnvironment(home: AILocalCLIConfiguration.physicalPath(folder.path)!, route: .direct)
        let auth = folder.appendingPathComponent("auth.json")
        let file = folder.appendingPathComponent("config.toml")
        func write(_ extra: String, endpoint: String = "http://localhost:7890/v1", model: String = "fixture") throws {
            try Data("""
            model = "\(model)"
            model_provider = "example"
            [model_providers.example]
            base_url = "\(endpoint)"
            wire_api = "responses"
            \(extra)
            """.utf8).write(to: file)
        }
        let official = try options.following(root)
        try write("experimental_bearer_token='demo-marker'")
        let draft = try options.following(root)
        let output = try JSONEncoder().encode(draft)
        guard !String(decoding: output, as: UTF8.self).contains("demo-marker"),
              try draft.serviceKey(root, supplied: nil) == "demo-marker",
              (try? official.refreshed(root)) == nil else { throw DesktopReadError("Provider pin failed") }
        try write("experimental_bearer_token='replacement'", model: "next")
        guard try draft.refreshed(root).model == "next", try draft.serviceKey(root, supplied: nil) == "replacement"
        else { throw DesktopReadError("Provider rotation failed") }
        for url in ["https://localhost:7890/v1", "http://localhost:7891/v1", "http://localhost:7890/v2"] {
            try write("experimental_bearer_token='replacement'", endpoint: url)
            guard (try? draft.serviceKey(root, supplied: nil)) == nil else { throw DesktopReadError("Redirected credential") }
        }
        for setting in ["[model_providers.example.auth]\ncommand='false'", "env_key='AWS_SECRET_ACCESS_KEY'",
                        "env_key='TEST_API_KEY'\nexperimental_bearer_token='key'", "base_url='https://other.invalid'"] {
            try write(setting)
            guard (try? options.following(root)) == nil else { throw DesktopReadError("Ambiguous auth accepted") }
        }
        let env = ["EXAMPLE_API_KEY": "dedicated", "OPENAI_API_KEY": "unbound"]
        let override = "openai_base_url='http://localhost:7890/v1'"
        try Data(override.utf8).write(to: file)
        guard try options.following(root).service?.address == "http://localhost:7890/v1" else {
            throw DesktopReadError("Standalone OpenAI override rejected")
        }
        for prefix in [override + "\nmodel_provider='example'", "model_provider='example'\n" + override] {
            try Data((prefix + "\n[model_providers.example]\nexperimental_bearer_token='demo-marker'").utf8).write(to: file)
            guard (try? options.following(root)) == nil, (try? draft.serviceKey(root, supplied: nil)) == nil else {
                throw DesktopReadError("Provider credential inherited the global OpenAI destination")
            }
        }
        try write("env_key='EXAMPLE_API_KEY'")
        let provider = try options.following(root, environment: env)
        guard try provider.serviceKey(root, supplied: nil, environment: env) == "dedicated",
              (try? provider.serviceKey(root, supplied: nil, environment: [:])) == nil else { throw AIModelError.invalidKey }
        try write("env_key='OPENAI_API_KEY'")
        let shared = try options.following(root, environment: env)
        guard (try? shared.serviceKey(root, supplied: nil, environment: env)) == nil,
              try shared.authorizing(root, file: false, environment: env).serviceKey(root, supplied: nil, environment: env) == "unbound"
        else { throw DesktopReadError("Shared variable was not bound") }
        try write("requires_openai_auth=true")
        let pending = try options.following(root)
        try Data(#"{"tokens":{"access_token":"marker"},"OPENAI_API_KEY":"bad"}"#.utf8).write(to: auth)
        guard (try? pending.authorizing(root, file: true)) == nil else { throw DesktopReadError("OAuth mixed into custom service") }
        try Data(#"{"OPENAI_API_KEY":"demo-marker"}"#.utf8).write(to: auth)
        let authorized = try pending.authorizing(root, file: true)
        guard try authorized.serviceKey(root, supplied: nil) == "demo-marker" else { throw AIModelError.missingKey }
        try Data(#"{"OPENAI_API_KEY":"new-login"}"#.utf8).write(to: auth)
        guard (try? authorized.serviceKey(root, supplied: nil)) == nil else { throw DesktopReadError("Login changed silently") }
        try FileManager.default.removeItem(at: auth)
        try FileManager.default.createSymbolicLink(at: auth, withDestinationURL: file)
        guard (try? pending.authorizing(root, file: true)) == nil else { throw DesktopReadError("Followed auth symlink") }
        print("PASS Codex provider pinning, rotation, drift, restricted env, explicit file binding, OAuth isolation")
    }

    static func run(root: URL, binary: URL) async throws {
        typealias Options = AICodexEnvironment
        let files = FileManager.default
        let env = ["PATH": binary.deletingLastPathComponent().path, "CODEX_HOME": root.path,
                   "AWS_SECRET_ACCESS_KEY": "private-marker", "OPENAI_API_KEY": "private-marker", "SSH_AUTH_SOCK": "private-marker",
                   "HTTPS_PROXY": "http://localhost:7890", "NO_PROXY": "localhost", "KUBECONFIG": "private-marker"]
        try followRegression(root)
        let settings = try AICodexImport(environment: env)
        let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        MaintenanceSmoke.check(settings.environmentKey && !encoded.contains("private-marker") && settings.proxy == "http://localhost:7890",
                               "terminal import never serializes unrelated environment or credentials")
        for value in ["http://user:pass@localhost:9000", "https://foo.com:123/path", "https://localhost:89?token=x",
                      "file:///etc/passwd", "http://localhost:99999", "http://localhost:90\nunsafe"] {
            MaintenanceSmoke.check((try? Options.proxyURL(value)) == nil, "unsafe proxy rejected")
        }
        let inactive = try AIAgentCLIConfiguration(installation: AIAgentCLIInstallation(tool: .codex, path: binary.path)!,
                                                    options: Options(route: .direct, proxy: "http://private-marker:pw@localhost:8080"))
        let persisted = String(decoding: try JSONEncoder().encode(inactive), as: UTF8.self)
        MaintenanceSmoke.check(!persisted.contains("private-marker"), "disabled proxy secrets are not persisted")
        let proxy = try Options.systemProxy(["HTTPSEnable": 1, "HTTPSProxy": "localhost", "HTTPSPort": 8080])
        MaintenanceSmoke.check(proxy == "http://localhost:8080", "system HTTPS proxy resolved")
        do {
            _ = try Options.systemProxy(["ProxyAutoConfigEnable": 1])
            throw DesktopReadError("PAC silently bypassed")
        } catch AIModelError.codex(.pac) {}
        let hints = Options.Hints("""
            model = "test-1" # custom
            model_reasoning_effort = "medium"
            cli_auth_credentials_store = 'keyring'
            model_provider = "local"
            [model_providers.local]
            base_url = "https://example.com/v1"
            wire_api = "responses"
            env_key = "CUSTOM_API_KEY"
            [hooks]
            command = "private-marker"
            model = "unsafe"
            """)
        MaintenanceSmoke.check(hints.storage == "keyring" && hints.model == "test-1" && hints.effort == "medium" &&
                               hints.customProvider && hints.wire == .responses && hints.keyVariable == "CUSTOM_API_KEY" && hints.endpoint?.host == "example.com", "only inert config values read")
        for bad in ["ftp://fixture.invalid", "https://user:pass@fixture.invalid", "https://fixture.invalid/?key=value",
                    "https://fixture.invalid/../v1", "https://fixture.invalid/\" #", "https://fixture.invalid/%0a"] {
            MaintenanceSmoke.check(AICodexService.safeBase(bad) == nil, "unsafe provider address rejected")
        }
        let transfer = try AICodexKeyImport(variable: "FIXTURE_API_KEY", destination: "fixture.invalid")
        let secret = "synthetic-secret"
        let receiving = Task { try await transfer.receive(seconds: 4) }
        try await MaintenanceSmoke.wait { files.fileExists(atPath: "/private/tmp/leodeck-key-\(transfer.id.uuidString)/sealed") }
        let values = ["FIXTURE_API_KEY": secret, "AWS_SECRET_ACCESS_KEY": "private-marker"]
        do {
            try AICodexKeyImport.send(transfer.arguments, environment: values) { _, _ in false }
            throw DesktopReadError("Denied terminal authorization accepted")
        } catch AIModelError.codex(.transfer) {}
        try AICodexKeyImport.send(transfer.arguments, environment: values) { $0 == "FIXTURE_API_KEY" && $1 == "fixture.invalid" }
        let received = try await receiving.value
        MaintenanceSmoke.check(received == secret && !transfer.arguments.contains(secret) &&
                               !AICodexKeyImport.allowed("SSH_AUTH_SOCK"), "encrypted import only after terminal confirmation")
        do {
            try AICodexKeyImport.send(transfer.arguments, environment: values) { _, _ in true }
            throw DesktopReadError("Reused terminal authorization accepted")
        } catch AIModelError.codex(.transfer) {}
        print("PASS custom provider input validation, encrypted terminal authorization, cancellation and replay rejection")
        let token = UUID()
        let task = Task { try await AICodexImport.receive(token, seconds: 4) }
        try await MaintenanceSmoke.wait { files.fileExists(atPath: AICodexImport.path(token)) }
        try AICodexImport.send(token.uuidString, environment: env)
        let delivered = try await task.value
        MaintenanceSmoke.check(delivered == settings && !files.fileExists(atPath: AICodexImport.path(token)),
                               "one-time import removes private pipe")
        do {
            try AICodexImport.send(token.uuidString, environment: env)
            throw DesktopReadError("expired import accepted")
        } catch AIModelError.codex(.transfer) {}
        let report = AICodexDiagnostics.report(Options(home: "private-marker", proxy: "private-marker"),
                                               version: "private-marker", steps: [], error: .agentTLS, elapsed: 2)
        MaintenanceSmoke.check(!report.contains("private-marker") && report.contains("CDX-404"), "report is allowlisted")
        let synthetic = CommandResult(status: 0, stdout: Data(), stderr: Data("Logged in using an API key - private-marker".utf8),
                                      timedOut: false, truncated: false)
        MaintenanceSmoke.check(AIAgentCLIClient.LoginKind(synthetic) == .apiKey, "CLI login category excludes key material")
        let refresh = CommandResult(status: 1, stdout: Data(#"{"type":"turn.failed","error":{"message":"401 Unauthorized"}}"#.utf8),
                                    stderr: Data("refresh_token_reused".utf8), timedOut: false, truncated: false)
        MaintenanceSmoke.check(AIAgentCLIClient.failure(refresh, tool: .codex) == .codex(.refresh),
                               "specific refresh failure takes precedence over the final HTTP error")
        let privateCode = "ABCD-1234"
        MaintenanceSmoke.check(AIAgentCLIClient.deviceCode("https://auth.openai.com/codex/device\n\u{1b}[32m\(privateCode)\u{1b}[0m") == privateCode &&
                               AIAgentCLIClient.deviceCode("https://example.com/codex/device\n\(privateCode)") == nil,
                               "device code displayed only with official URL")
        let custom = root.appendingPathComponent("isolated-home/.codex")
        let package = try standalone(binary, in: custom)
        let host = URL(fileURLWithPath: AILocalCLIConfiguration.physicalPath(custom.deletingLastPathComponent().path)!)
        let alias = host.appendingPathComponent(".local/bin/codex")
        try files.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: package.executable)
        let found = AIAgentCLIInstallation.discover(path: alias.deletingLastPathComponent().path, home: host, applications: [])
        MaintenanceSmoke.check(found.filter { $0.executable == package.executable }.count == 1 &&
                               found.first(where: { $0.executable == package.executable })?.origin == "Standalone",
                               "Standalone discovery deduplicates PATH aliases")
        let module = root.appendingPathComponent(".asdf/installs/nodejs/24.0.0")
        let wrapper = module.appendingPathComponent("lib/node_modules/@openai/codex/bin/codex.js")
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let executable = module.appendingPathComponent("lib/node_modules/@openai/codex/vendor/\(triple)/bin/codex")
        let path = module.appendingPathComponent("bin/codex")
        for item in [wrapper, executable, path] {
            try files.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("throw new Error('do not execute')".utf8).write(to: wrapper)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        try files.copyItem(at: binary, to: executable)
        try files.createSymbolicLink(at: path, withDestinationURL: wrapper)
        let list = AIAgentCLIInstallation.discover(path: "", home: root, applications: [])
        MaintenanceSmoke.check(list.contains { $0.executable.path == AILocalCLIConfiguration.physicalPath(executable.path) && $0.canConnect }, "asdf npm native resolution")
        let old = try AIAgentCLIConfiguration(installation: AIAgentCLIInstallation(tool: .codex, path: path.path)!)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let updated = try AIProviderConfiguration.agentCLI(old).makeClient()
        do {
            _ = try await updated.complete([])
            throw DesktopReadError("unsigned update received user input")
        } catch AIModelError.agentCLIUntrusted {}
        print("PASS Codex native npm resolution, terminal whitelist, one-time import, proxy, config and report privacy")
    }

    static func isolation(home: URL, cli: AIAgentCLIInstallation, https: Bool) async throws {
        let root = home.resolvingSymlinksInPath().appendingPathComponent("keychain-test")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("routed".utf8).write(to: root.appendingPathComponent("auth.json"))
        try Data("cli_auth_credentials_store = \"keyring\"\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        guard let canonical = AILocalCLIConfiguration.physicalPath(root.path) else { throw CocoaError(.fileNoSuchFile) }
        let nested = try standalone(cli.executable, in: root)
        let id = root.appendingPathComponent("installation_id")
        let value = Data(UUID().uuidString.utf8)
        try value.write(to: id)
        let duplicate = root.appendingPathComponent("id-link")
        try FileManager.default.linkItem(at: id, to: duplicate)
        MaintenanceSmoke.check((try? AICodexEnvironment.validateInstallationID(canonical + "/installation_id")) == nil,
                               "hard-linked installation ID rejected")
        try FileManager.default.removeItem(at: duplicate)
        var options = AICodexEnvironment(home: canonical, route: .custom, proxy: "http://127.0.0.1:5555",
                                         bypass: "localhost", model: "test-model", effort: "low")
        func client() throws -> AIAgentCLIClient {
            let config = try AIAgentCLIConfiguration(installation: nested, options: options)
            let restored = try JSONDecoder().decode(AIAgentCLIConfiguration.self, from: JSONEncoder().encode(config))
            MaintenanceSmoke.check(config == restored, "Codex choices round trip")
            return AIAgentCLIClient(configuration: restored, home: home, isTrusted: { _ in true })
        }
        let check = AIConnectionTest()
        check.run(try client(), localOnly: true) { _ in fatalError("local checks must not save") }
        try await MaintenanceSmoke.wait { !check.busy }
        guard check.state == .verified, check.resolvedStore == .keyring, check.nestedExecutable == true,
              check.passed.last == .network, !check.passed.contains(.response)
        else { throw DesktopReadError("local Keychain scope failed \(check.state)") }
        for store in [AICodexEnvironment.Store.file, .auto] {
            options.store = store
            let active = try client()
            try await active.verify()
            _ = try await active.complete([.init(role: "user", content: "synthetic-status-marker")])
        }
        let custom = AICodexEnvironment(service: .init(address: "https://fixture.invalid/v1"), home: canonical + "/missing",
                                         route: .direct, model: "custom-qa")
        let config = try AIAgentCLIConfiguration(installation: nested, options: custom)
        var customClient = AIAgentCLIClient(configuration: config, draftKey: "synthetic-secret", home: home, isTrusted: { _ in true })
        let probe = AIConnectionTest()
        probe.run(customClient) { _ in true }
        try await MaintenanceSmoke.wait { !probe.busy }
        guard probe.state == .enabled, probe.loginKind == .apiKey, probe.resolvedStore == nil else {
            throw DesktopReadError("Custom service isolation failure \(probe.state)")
        }
        customClient.draftKey = "synthetic-denied"
        probe.run(customClient) { _ in fatalError("Rejected service cannot save") }
        try await MaintenanceSmoke.wait { !probe.busy }
        let serialized = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        MaintenanceSmoke.check(probe.state == .failed(.response, .codex(.serviceAuth)) && !serialized.contains("synthetic-secret"),
                               "service authentication rejected without saving or exposing the key")
        let workbench = WorkbenchModel(files: EnvironmentFiles(directory: root.appendingPathComponent("profiles")))
        let official = try AIAgentCLIConfiguration(installation: nested)
        let one = try config.withServiceCredential(UUID())
        let two = try config.withServiceCredential(UUID())
        MaintenanceSmoke.check(workbench.saveAIProvider(.agentCLI(official)) && workbench.saveAIProvider(.agentCLI(one)) &&
                               workbench.saveAIProvider(.agentCLI(two)) && workbench.saveAIProvider(.agentCLI(official)) &&
                               Set(workbench.preferences.aiChoices.map(\.selectionID)).count == 3,
                               "custom selections retain separate identities from official Codex")
        print("PASS Codex custom child credentials, isolated home, remote 401 and independent saved services")
        let unchanged = try Data(contentsOf: id)
        MaintenanceSmoke.check(unchanged == value, "opening the installation ID does not change its contents")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        options.home = link.path
        MaintenanceSmoke.check((try? options.resolve(home)) == nil, "redirected authentication root rejected")
        if https {
            options = AICodexEnvironment()
            try await client().checkNetwork()
            print("PASS anonymous credential-free network check in macOS sandbox")
        }
        print("PASS Codex Standalone sibling isolation, Keychain scope, read-only auto fallback, alternate home, no model on local checks and explicit proxy")
    }
}
