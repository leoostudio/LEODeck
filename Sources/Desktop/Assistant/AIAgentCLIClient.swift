import Darwin
import Foundation
import Security

struct AIAgentCLIInstallation: Identifiable, Hashable, Sendable {
    let tool: AIAgentCLI
    let path: String
    let executable: URL

    var id: String { tool.rawValue + ":" + executable.path }
    var canConnect: Bool { tool.supportsDiagnosis && AILocalCLIConfiguration.isMachO(executable) }

    init?(tool: AIAgentCLI, path: String) {
        guard let target = AILocalCLIConfiguration.regularFile(path),
              FileManager.default.isExecutableFile(atPath: target.path)
                || (tool == .zcode && tool.bundledPaths.contains(where: { path.hasSuffix("/" + $0) })) else { return nil }
        self.tool = tool
        self.path = path
        executable = Self.codexNativeBinary(target, tool: tool) ?? target
    }

    static func discover(path: String? = ProcessInfo.processInfo.environment["PATH"],
                         home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         codexHome: URL? = nil,
                         applications: [URL] = [URL(fileURLWithPath: "/Applications", isDirectory: true)],
                         tools: [AIAgentCLI] = AIAgentCLI.allCases) -> [Self] {
        var directories = Toolchain.executableDirectories(path: path, home: home.path)
            + ["/opt/local/bin", home.appendingPathComponent(".npm-global/bin").path,
               home.appendingPathComponent(".volta/bin").path, home.appendingPathComponent(".local/share/pnpm").path]
            + versionedNodeBins(at: home.appendingPathComponent(".nvm/versions/node"), bin: "bin")
            + versionedNodeBins(at: home.appendingPathComponent(".local/share/fnm/node-versions"), bin: "installation/bin")
        directories += [".bun/bin", "Library/pnpm", ".asdf/shims", ".local/share/mise/shims",
                        ".volta/tools/image/packages/@openai/codex/bin", ".volta/tools/image/packages/codex/bin"]
            .map { home.appendingPathComponent($0).path }
        for (root, bin) in [(".asdf/installs/nodejs", "bin"), (".local/share/mise/installs/node", "bin"),
                            ("Library/Application Support/fnm/node-versions", "installation/bin"),
                            (".volta/tools/image/node", "bin"), (".local/share/mise/installs/codex", ""),
                            (".local/share/mise/installs/codex", "bin")] {
            directories += versionedNodeBins(at: home.appendingPathComponent(root), bin: bin)
        }
        let applicationDirectories = applications + [home.appendingPathComponent("Applications", isDirectory: true)]
        return tools.flatMap { tool in
            var seen = Set<URL>()
            let commands = tool.commands.flatMap { command in
                directories.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(command).path }
            }
            let bundled = tool.bundledPaths.flatMap { relative in
                applicationDirectories.map { $0.appendingPathComponent(relative).path }
            }
            let packages = tool == .codex ? standalone(in: codexHome ?? home.appendingPathComponent(".codex")) : []
            let found = (commands.compactMap { Self(tool: tool, path: $0) } + packages
                         + bundled.compactMap { Self(tool: tool, path: $0) })
                .filter { seen.insert($0.executable).inserted }
            let supported = found.filter(\.canConnect)
            return supported + found.filter { !supported.contains($0) }
        }
    }

    // One native entry per tool. Only inspect files here. Login and model checks require a click.
    static func assistantInstallations() -> [Self] {
        let tools = AIAgentCLI.allCases.filter(\.supportsDiagnosis)
        #if DESKTOP_GUI_REGRESSION
        guard let root = ProcessInfo.processInfo.environment["LEODECK_DESKTOP_GUI_FIXTURE"] else { return [] }
        return tools.compactMap { Self(tool: $0, path: URL(fileURLWithPath: root).resolvingSymlinksInPath()
            .appendingPathComponent($0.rawValue).path) }.filter(\.canConnect)
        #else
        let candidates = discover(tools: tools).filter(\.canConnect)
        return tools.compactMap { tool in
            let matches = candidates.filter { $0.tool == tool }
            guard matches.count > 1 else { return matches.first }
            return matches.first { installation in
                guard let config = try? AIAgentCLIConfiguration(installation: installation) else { return false }
                return config.compatibleArchitecture && config.hasOfficialSignature
            } ?? matches.first
        }
        #endif
    }

    // Only enumerate native releases. Never run the installer or evaluate a shell shim.
    static func standalone(in directory: URL) -> [Self] {
        let root = directory.appendingPathComponent("packages/standalone")
        guard let physical = AILocalCLIConfiguration.physicalPath(root.path),
              physical == root.path else { return [] }
        let releases = root.appendingPathComponent("releases")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: releases.path)) ?? []
        let versions = names.filter {
            $0.range(of: #"^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?-\#(nativeTriple)$"#, options: .regularExpression) != nil
        }.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        let paths = ["current/bin/codex", "bin/codex"] + versions.map { "releases/" + $0 + "/bin/codex" }
        var seen = Set<URL>()
        return paths.compactMap { name in
            guard let cli = Self(tool: .codex, path: root.appendingPathComponent(name).path),
                  cli.executable.path.hasPrefix(physical + "/"), cli.canConnect,
                  seen.insert(cli.executable).inserted else { return nil }
            return cli
        }
    }

    #if arch(arm64)
    private static let nativeTriple = "aarch64-apple-darwin"
    #else
    private static let nativeTriple = "x86_64-apple-darwin"
    #endif

    private static func versionedNodeBins(at directory: URL, bin: String) -> [String] {
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)) ?? []
        return children.filter { $0.lastPathComponent.range(of: #"^v?\d+\.\d+\.\d+$"#, options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            .map { $0.appendingPathComponent(bin).path }
    }

    var origin: String {
        if tool == .codex && executable.path.contains("/packages/standalone/") { return "Standalone" }
        let text = path + " " + executable.path
        for (needle, label) in [("ChatGPT.app/", "ChatGPT"), ("Codex.app/", "Codex"), ("/.nvm/", "nvm"),
                                ("/fnm/", "fnm"), ("/.volta/", "Volta"), ("/pnpm/", "pnpm"), ("/.pnpm/", "pnpm"),
                                ("/.bun/", "Bun"), ("/mise/", "mise"), ("/.asdf/", "asdf"),
                                ("/node_modules/", "npm"), ("/Caskroom/", "Homebrew"), ("/homebrew/", "Homebrew")] {
            if text.contains(needle) { return label }
        }
        return "CLI"
    }

    private static func codexNativeBinary(_ target: URL, tool: AIAgentCLI) -> URL? {
        // The npm wrapper selects a platform package. Run its native CLI without evaluating JavaScript.
        guard tool == .codex, !AILocalCLIConfiguration.isMachO(target) else { return nil }
        var entry = target
        if target.lastPathComponent == "codex" {
            // Resolve common package-manager shims by layout, without reading/executing shim code.
            let bin = target.deletingLastPathComponent()
            let wrappers = ["../@openai/codex", "../node_modules/@openai/codex", "../lib/node_modules/@openai/codex",
                            "../install/global/node_modules/@openai/codex", "global/5/node_modules/@openai/codex",
                            "global/6/node_modules/@openai/codex"]
            guard let js = wrappers.compactMap({ AILocalCLIConfiguration.regularFile(
                bin.appendingPathComponent($0 + "/bin/codex.js").path) }).first else { return nil }
            entry = js
        }
        guard entry.lastPathComponent == "codex.js", entry.deletingLastPathComponent().lastPathComponent == "bin" else { return nil }
        let package = entry.deletingLastPathComponent().deletingLastPathComponent()
        guard package.lastPathComponent == "codex", package.deletingLastPathComponent().lastPathComponent == "@openai" else { return nil }
        #if arch(arm64)
        let architecture = "arm64"
        let triple = "aarch64-apple-darwin"
        #else
        let architecture = "x64"
        let triple = "x86_64-apple-darwin"
        #endif
        let platform = "codex-darwin-" + architecture
        let roots = [package.appendingPathComponent("node_modules/@openai/" + platform),
                     package.deletingLastPathComponent().appendingPathComponent(platform), package]
        return roots.lazy.flatMap { root in
            ["vendor/\(triple)/codex/codex", "vendor/\(triple)/bin/codex"].map { root.appendingPathComponent($0).path }
        }.compactMap { AILocalCLIConfiguration.regularFile($0) }.first {
            FileManager.default.isExecutableFile(atPath: $0.path) && AILocalCLIConfiguration.isMachO($0)
        }
    }
}

struct AIAgentCLIConfiguration: Codable, Equatable, Sendable {
    let tool: AIAgentCLI
    let path: String
    let executable: URL
    private let identity: FileIdentity
    private(set) var codex: AICodexEnvironment?
    var options: AICodexEnvironment { codex ?? AICodexEnvironment() }

    init(installation: AIAgentCLIInstallation, options: AICodexEnvironment) throws {
        try self.init(installation: installation)
        if tool == .codex {
            var selected = options
            // Never persist hidden, unvalidated proxy drafts after switching routes.
            if selected.route != .terminal && selected.route != .custom {
                selected.proxy = ""
                selected.bypass = ""
            }
            if selected.store == .dedicated { selected.home = "" }
            codex = selected
        }
    }

    init(installation: AIAgentCLIInstallation) throws {
        guard installation.canConnect, let identity = FileIdentity(installation.executable) else {
            throw AIModelError.agentCLIUnsupported
        }
        self.identity = identity
        tool = installation.tool
        path = installation.path
        executable = installation.executable
    }

    func validate() throws {
        guard let current = AIAgentCLIInstallation(tool: tool, path: path), current.canConnect,
              current.executable == executable, FileIdentity(executable) == identity else {
            throw AIModelError.agentCLIChanged
        }
    }

    func refreshedForConversation() throws -> Self {
        guard tool == .codex, options.follow != nil else { return self }
        var current = self
        current.codex = try options.refreshed(FileManager.default.homeDirectoryForCurrentUser)
        return current
    }

    func withServiceCredential(_ id: UUID) throws -> Self {
        try validate()
        guard tool == .codex, options.service != nil else { throw AIModelError.agentCLIChanged }
        var updated = self
        updated.codex?.service?.credentialID = id
        if updated.codex?.follow != nil {
            updated.codex?.follow?.source = .keychain
            updated.codex?.follow?.fingerprint = nil
        }
        return updated
    }

    var compatibleArchitecture: Bool {
        guard let reader = try? FileHandle(forReadingFrom: executable) else { return false }
        defer { try? reader.close() }
        guard let header = try? reader.read(upToCount: 8), header.count == 8 else { return false }
        guard header.first == 0xcf else { return true } // universal executable
        #if arch(arm64)
        return header[4] == 12 || header[4] == 7
        #else
        return header[4] == 7
        #endif
    }

    var hasOfficialSignature: Bool {
        let team: String
        switch tool {
        case .codex: team = "2DC432GLL2"
        case .claude: team = "Q6L2SF6YDW"
        default: return false
        }
        let flags = SecCSFlags(rawValue: 0)
        let expression = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(executable as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, flags, &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    private struct FileIdentity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let changed: Int
        let nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }
}

struct AIAgentCLIClient: AIModelClient {
    let configuration: AIAgentCLIConfiguration
    // Only a requested diagnosis can trigger this path. A save retry must always compare the original identity.
    var recheckUpdate = false
    var frozen = false
    // Supplied drafts live only for this test. Never include them in configuration, argv, or history.
    var draftKey: String?
    var home = FileManager.default.homeDirectoryForCurrentUser
    var isTrusted: @Sendable (AIAgentCLIConfiguration) -> Bool = { $0.hasOfficialSignature }

    static let deviceURL = URL(string: "https://auth.openai.com/codex/device")!

    static func deviceCode(_ prompt: String) -> String? {
        let clean = prompt.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
        let lines = clean.split(whereSeparator: \.isNewline).map { String($0).trimmed }
        guard let index = lines.firstIndex(of: deviceURL.absoluteString) else { return nil }
        return lines.dropFirst(index + 1).first {
            $0.range(of: #"^[A-Z0-9]{4,6}-?[A-Z0-9]{4,6}$"#, options: .regularExpression) != nil
        }
    }

    /// A separate Keychain identity avoids overwriting a terminal user's account or refreshing a file in place.
    func signIn(code: @Sendable (String) async -> Void) async throws {
        guard configuration.tool == .codex, configuration.options.service == nil, configuration.options.store == .dedicated,
              isTrusted(configuration) else { throw AIModelError.agentCLIUntrusted }
        try configuration.validate()
        try configuration.options.validate()
        try FileManager.default.createDirectory(at: AICodexEnvironment.dedicatedHome, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try await withInvocation { invocation in
            let command = try invocation.command(["login", "--device-auth"], online: true)
            let process = try CommandLogProcess(command)
            defer { process.stop() }
            let deadline = ContinuousClock.now + .seconds(600)
            var revision = -1
            var displayed = false
            while .now < deadline {
                try Task.checkCancellation()
                if let (next, snapshot) = process.snapshot(after: revision) {
                    revision = next
                    let prompt = snapshot.stderr + "\n" + snapshot.stdout
                    guard !snapshot.truncated else { throw AIModelError.agentVolume }
                    if let status = snapshot.status {
                        guard status == 0 else {
                            throw Self.classified(prompt, tool: .codex) ?? AIModelError.codex(.loginFlow)
                        }
                        return
                    }
                    if !displayed, let value = Self.deviceCode(prompt) {
                        displayed = true
                        await code(value)
                    }
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AIModelError.codex(.loginFlow)
        }
    }

    // Anonymous, opt-in transport check. No model input, authentication grants, redirects or cookie store.
    func checkNetwork() async throws {
        guard configuration.tool == .codex else { throw AIModelError.agentCLIUnsupported }
        try configuration.options.validate()
        try await withInvocation(inspecting: true) { invocation in
            let target = configuration.options.service?.address ?? "https://chatgpt.com/robots.txt"
            let command = try invocation.command(["-q", "--globoff", "--silent", "--head", "--max-time", "10", "--proto", target.hasPrefix("http://") ? "=http" : "=https",
                                                   "--output", "/dev/null", target],
                                                 online: true, networkProbe: true)
            let result = try await CommandRunner.runInMemory(command, timeout: 12, outputLimit: 4096)
            if result.timedOut { throw AIModelError.agentTimeout(12) }
            if result.errorText.hasPrefix("sandbox-exec:") { throw AIModelError.cliIsolationUnavailable }
            switch result.exitCode {
            case 0: return
            case 5, 97: throw AIModelError.codex(.proxy)
            case 6: throw AIModelError.codex(.dns)
            case 35, 51, 60, 77: throw AIModelError.agentTLS
            default: throw AIModelError.connectionFailed
            }
        }
    }

    enum LoginKind: String, Sendable {
        case chatGPT = "ChatGPT", apiKey = "API key", unknown = "unknown"
        // Never retain the status line. Some releases include a partially masked key.
        init(_ result: CommandResult) {
            let status = String(decoding: result.stdout + result.stderr, as: UTF8.self).lowercased()
            if status.contains("logged in using an api key") || status.contains("logged in using api key") {
                self = .apiKey
            } else if status.contains("logged in using chatgpt") { self = .chatGPT }
            else { self = .unknown }
        }
    }

    @discardableResult
    func verify(onEnvironment: @Sendable (AICodexEnvironment.Store, Bool) async -> Void = { _, _ in },
                progress: @Sendable (AIConnectionTest.Stage) async -> Void = { _ in }, onLogin: @Sendable (String?) async -> Void = { _ in }) async throws -> LoginKind? {
        let tool = configuration.tool
        let inspection: (String?, Bool) = try await withInvocation(inspecting: true) { invocation in
            await progress(.capabilities)
            let version = try await invocation.run(["--version"])
            let name = tool == .codex ? "codex-cli" : "(Claude Code)"
            guard version.succeeded, String(decoding: version.stdout, as: UTF8.self).contains(name) else {
                throw AIModelError.agentCLIUnsupported
            }
            let number = String(decoding: version.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace)
                .first { $0.range(of: #"^\d+\.\d+\.\d+[-+.a-zA-Z0-9]{0,32}$"#, options: .regularExpression) != nil }
            let help = try await invocation.run(tool == .codex ? ["exec", "--help"] : ["--help"])
            let documentation = String(decoding: help.stdout, as: UTF8.self)
            let required = tool == .codex ? ["--ignore-user-config", "--ephemeral", "--json", "--sandbox"]
                : ["--print", "--output-format", "--tools", "--no-session-persistence", "--strict-mcp-config",
                   "--setting-sources", "--settings", "--disable-slash-commands"]
            guard help.succeeded, required.allSatisfy(documentation.contains) else { throw AIModelError.agentCLIUnsupported }
            guard documentation.contains(tool == .codex ? "--output-schema" : "--json-schema") else {
                throw AIModelError.agentSchemaUnavailable
            }
            let checkStatus = tool == .codex || documentation.range(of: #"(?m)^\s*auth(?:\s|$)"#, options: .regularExpression) != nil
            return (number.map(String.init), checkStatus)
        }
        await progress(.environment)
        try Task.checkCancellation()
        let kind: LoginKind? = try await withInvocation { invocation in
            if let login = invocation.login {
                await onEnvironment(login.mode, configuration.executable.path.hasPrefix(login.directory.path + "/"))
            }
            await onLogin(inspection.0)
            try Task.checkCancellation()
            if configuration.options.service != nil {
                // Never run login status, device auth or any official credential lookup for this provider.
                _ = try invocation.options.serviceKey(invocation.user, supplied: draftKey)
                return .apiKey
            }
            if inspection.1 {
                let status = try await invocation.run(tool == .codex ? ["login", "status"] : ["auth", "status"])
                if tool == .claude, let login = try? JSONDecoder().decode(ClaudeLogin.self, from: status.stdout),
                   !login.loggedIn {
                    throw AIModelError.agentCLILogin(tool)
                }
                if !status.succeeded {
                    let cause = Self.failure(status, tool: tool)
                    if status.exitCode == 1 && cause == .agentCLIFailed(tool, 1) &&
                        (tool == .claude || String(decoding: status.stdout, as: UTF8.self).lowercased().contains("not logged in")) {
                        throw AIModelError.agentCLILogin(tool)
                    }
                    throw cause
                }
                if tool == .codex { return LoginKind(status) }
            }
            return nil
        }
        if tool == .codex {
            await progress(.network)
            try configuration.options.validate()
        }
        return kind
    }

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        try await complete(messages, progress: { _ in })
    }

    func complete(_ messages: [AIModelMessage], progress: AIModelProgressHandler) async throws -> String {
        if recheckUpdate {
            try await verify()
            try Task.checkCancellation()
        }
        let input = AIRequestBuilder.cliData(messages)
        guard input.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        let contract = AIModelMessage.contract(for: messages)
        let schema = try contract.schema()
        let tool = configuration.tool
        var arguments = switch tool {
        case .codex:
            ["-a", "never", "exec", "--skip-git-repo-check", "--ignore-user-config", "--ephemeral", "--sandbox", "read-only",
             "-c", "features.shell_tool=false", "-c", "features.unified_exec=false", "-c", "features.apps=false",
             "-c", "features.plugins=false", "-c", "analytics.enabled=false", "-c", #"web_search="disabled""#, "--json", "-"]
        case .claude:
            ["--print", "--output-format", "json", "--json-schema", String(decoding: schema, as: UTF8.self),
             "--tools", "", "--setting-sources", "", "--strict-mcp-config",
             "--disable-slash-commands", "--no-session-persistence", "--settings", #"{"disableAllHooks":true,"autoMemoryEnabled":false}"#]
        default: throw AIModelError.agentCLIUnsupported
        }
        return try await withInvocation { invocation in
            if tool == .codex {
                let options = invocation.options
                if frozen, options != configuration.options { throw AIModelError.codex(.followChanged) }
                try options.validate()
                if !options.model.isEmpty { arguments.insert(contentsOf: ["--model", options.model], at: arguments.count - 1) }
                if !options.effort.isEmpty {
                    arguments.insert(contentsOf: ["-c", "model_reasoning_effort=\"\(options.effort)\""], at: arguments.count - 1)
                }
                let file = invocation.directory.appendingPathComponent("diagnosis.schema.json")
                do { try schema.write(to: file, options: .withoutOverwriting) }
                catch { throw AIModelError.cliIsolationUnavailable }
                arguments.insert(contentsOf: ["--output-schema", file.path], at: arguments.count - 1)
            }
            let result = try await invocation.run(arguments, input: input, draftKey: draftKey,
                                                  frozen: frozen, progress: progress)
            let text: String
            do {
                guard result.succeeded, result.exitedNormally else {
                    throw Self.failure(result, tool: tool)
                }
                text = try Self.decode(result.stdout, tool: tool)
            } catch let error as AIModelError where configuration.options.service != nil {
                throw AICodexService.issue(error)
            } catch AIModelError.agentCLILogin(.codex) {
                // A successful login status only proves that the CLI found credentials.
                throw AIModelError.codex(.rejected)
            }
            // The runtime validates a decision against its frozen action list and evidence.
            // Native CLI tool use is rejected by decode() above for both contracts.
            if case .decisionV1 = contract { return text }
            guard let diagnosis = try? JSONDecoder().decode(AIDiagnosis.self, from: Data(text.utf8)),
                  diagnosis.observations != nil, diagnosis.hypotheses != nil, diagnosis.recoveryChecks != nil,
                  let checks = diagnosis.checks, checks.count <= 2,
                  checks.allSatisfy({ PodCheck(rawValue: $0) != nil })
            else { throw AIModelError.agentProtocolError }
            return text
        }
    }

    static func decode(_ data: Data, tool: AIAgentCLI) throws -> String {
        let decoder = JSONDecoder()
        let text: String?
        switch tool {
        case .codex:
            var final: String?
            var completed = false
            var failureMessage: String?
            for line in data.split(separator: 0x0A) {
                guard let event = try? decoder.decode(CodexEvent.self, from: Data(line)) else { throw AIModelError.agentOutput }
                switch event.type {
                case "error": failureMessage = event.message
                case "turn.failed":
                    throw classified(event.error?.message ?? failureMessage ?? "", tool: tool) ?? AIModelError.agentInterrupted
                case "turn.completed": completed = true
                case "item.started", "item.completed", "item.updated":
                    guard !completed, let item = event.item else { throw AIModelError.agentOutput }
                    guard ["agent_message", "reasoning", "todo_list", "error"].contains(item.type) else {
                        throw AIModelError.agentToolUse
                    }
                    if event.type == "item.completed", item.type == "agent_message" { final = item.text }
                default: break
                }
            }
            guard completed else { throw classified(failureMessage ?? "", tool: tool) ?? AIModelError.agentInterrupted }
            text = final
        case .claude:
            guard let result = try? decoder.decode(ClaudeResult.self, from: data), result.type == "result" else {
                throw AIModelError.agentOutput
            }
            if result.hasTools { throw AIModelError.agentToolUse }
            guard !result.is_error, result.subtype == "success" else {
                throw classified(result.failureDetails, tool: .claude) ?? AIModelError.agentInterrupted
            }
            // Claude may put prose in result even when the schema response is present.
            guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AIModelError.agentOutput
            }
            if let structured = envelope["structured_output"] {
                guard let object = structured as? [String: Any],
                      let payload = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
                    throw AIModelError.agentProtocolError
                }
                text = String(decoding: payload, as: UTF8.self)
            } else {
                text = result.result
            }
        default: throw AIModelError.agentCLIUnsupported
        }
        guard let response = text?.trimmed, !response.isEmpty else { throw AIModelError.agentOutput }
        guard response.utf8.count <= AIModelLimits.response else { throw AIModelError.agentVolume }
        return response
    }

    // Do not surface CLI output: it can contain tokens, model text or environment details.
    static func failure(_ result: CommandResult, tool: AIAgentCLI) -> AIModelError {
        if tool == .codex {
            // A generic final 401 can follow a more specific credential refresh error on stderr.
            let detail = classified(String(decoding: result.stderr, as: UTF8.self), tool: tool)
            if let detail, detail == .codex(.refresh) || detail == .codex(.writeDenied) || detail == .codex(.keychain) {
                return detail
            }
            for line in result.stdout.split(separator: 0x0A).reversed() {
                guard let event = try? JSONDecoder().decode(CodexEvent.self, from: Data(line)),
                      event.type == "turn.failed" || event.type == "error" else { continue }
                if let cause = classified(event.error?.message ?? event.message ?? "", tool: tool) { return cause }
            }
        } else if tool == .claude, let report = try? JSONDecoder().decode(ClaudeResult.self, from: result.stdout) {
            if report.hasTools { return .agentToolUse }
            if report.is_error || report.subtype != "success",
               let cause = classified(report.failureDetails, tool: tool) { return cause }
        } else if tool == .claude, let cause = classified(String(decoding: result.stdout, as: UTF8.self), tool: tool) {
            return cause
        }
        return classified(String(decoding: result.stderr, as: UTF8.self), tool: tool) ?? .agentCLIFailed(tool, result.status)
    }

    private static func classified(_ message: String, tool: AIAgentCLI) -> AIModelError? {
        let text = message.lowercased()
        func contains(_ tokens: String...) -> Bool { tokens.contains(where: text.contains) }
        if tool == .claude {
            if contains("unknown option '--json-schema'", "invalid json schema") { return .agentSchemaUnavailable }
            if contains("error_max_structured_output_retries", "structured output validation") { return .agentProtocolError }
            if contains("oauth token has expired", "api error: 401", "invalid authentication credentials") {
                return .agentCLILogin(.claude)
            }
            if contains("api error: 429", "usage_limit_reached") { return .rateLimited }
            if contains("api error: 403", "permission_error") { return .agentAccess }
            if contains("overloaded_error", "api error: 529") { return .serverUnavailable }
            if contains("enotfound", "econnrefused", "econnreset", "etimedout", "unable to connect") { return .connectionFailed }
        }
        if tool == .codex {
            if contains("auth.json", "save auth", "persist auth", "write credentials") &&
                contains("permission denied", "operation not permitted", "read-only file system") {
                return .codex(.writeDenied)
            }
            if contains("installation_id") && contains("no such file", "operation not permitted", "permission denied") {
                return .codex(.installationID)
            }
            if contains("failed to load cli auth from keyring", "default keychain", "keychain access", "keyring error") { return .codex(.keychain) }
            if contains("refresh_token", "refresh token", "invalid_grant", "token refresh", "token has expired", "token_expired") {
                return .codex(.refresh)
            }
            if contains("invalid_api_key", "incorrect api key", "invalid_token", "status 401", "http 401", "401: unauthorized") {
                return .agentCLILogin(.codex)
            }
            if contains("unexpected status 404", "404 not found", "405 method not allowed") { return .endpointNotFound }
            if contains("unsupported wire", "unsupported protocol", "unexpected status 400", "unsupported parameter") { return .requestRejected }
            if contains("proxy connect", "proxy authentication", "proxy error", "tunnel unsuccessful") { return .codex(.proxy) }
            if contains("failed to lookup address", "name resolution", "resolve host") { return .codex(.dns) }
        }
        if contains("not logged in", "please run /login", "authentication_error", "invalid api key", "401 unauthorized",
                    "refresh_token", "token has expired", "token_expired", "unauthorized_error", "invalid_grant") {
            return .agentCLILogin(tool)
        }
        if contains("too many requests", "rate_limit", "rate limit", "usage limit", "insufficient_quota", "status 429") {
            return .rateLimited
        }
        if contains("403 forbidden", "permission_denied", "model_not_found", "does not have access") { return .agentAccess }
        if contains("certificate", "invalid peer", "unknownissuer", "tls handshake") { return .agentTLS }
        if contains("502 bad gateway", "503 service", "504 gateway", "500 internal", "server_error") { return .serverUnavailable }
        if contains("dns error", "resolve host", "network is unreachable", "connection refused", "error sending request",
                    "connection reset", "connect error", "timed out", "stream disconnected", "name resolution") {
            return .connectionFailed
        }
        if tool == .codex && contains("unexpected argument '--output-schema'", "invalid_json_schema") {
            return .agentSchemaUnavailable
        }
        return nil
    }

    private func withInvocation<T>(inspecting: Bool = false, _ work: (Invocation) async throws -> T) async throws -> T {
        try configuration.validate()
        guard configuration.tool != .codex || configuration.compatibleArchitecture else { throw AIModelError.codex(.architecture) }
        guard isTrusted(configuration) else { throw AIModelError.agentCLIUntrusted }
        let invocation: Invocation
        do { invocation = try Invocation(configuration: configuration, home: home, inspecting: inspecting) }
        catch let error as AIModelError { throw error }
        catch { throw AIModelError.cliIsolationUnavailable }
        defer { try? FileManager.default.removeItem(at: invocation.directory) }
        return try await work(invocation)
    }

    private struct CodexEvent: Decodable {
        struct Item: Decodable { let type: String; let text: String? }
        let type: String
        let item: Item?
        let message: String?
        struct Failure: Decodable { let message: String? }
        let error: Failure?
    }

    private struct ClaudeLogin: Decodable {
        let loggedIn: Bool
    }

    private struct ClaudeResult: Decodable {
        struct Entry: Decodable {}
        struct Usage: Decodable {
            struct ServerTools: Decodable {
                let web_search_requests: Int?
                let web_fetch_requests: Int?
            }
            let server_tool_use: ServerTools?
        }
        let type: String
        let is_error: Bool
        let subtype: String
        let result: String?
        let errors: [String]?
        let stop_reason: String?
        let tool_use_id: String?
        let permission_denials: [Entry]?
        let usage: Usage?

        var hasTools: Bool {
            stop_reason == "tool_use" || tool_use_id != nil || permission_denials?.isEmpty == false ||
                (usage?.server_tool_use?.web_search_requests ?? 0) > 0 ||
                (usage?.server_tool_use?.web_fetch_requests ?? 0) > 0
        }

        var failureDetails: String {
            ([subtype, result ?? ""] + (errors ?? [])).joined(separator: "\n")
        }
    }

    private struct Invocation {
        let configuration: AIAgentCLIConfiguration
        let directory: URL
        let workingDirectory: URL
        let environment: [String: String]
        let credentials: [URL]

        let login: AICodexEnvironment.Login?
        let user: URL
        let options: AICodexEnvironment

        init(configuration: AIAgentCLIConfiguration, home: URL, inspecting: Bool) throws {
            self.configuration = configuration
            let files = FileManager.default
            guard let physicalTemporary = AILocalCLIConfiguration.physicalPath(files.temporaryDirectory.path),
                  let physicalHome = AILocalCLIConfiguration.physicalPath(home.path) else { throw AIModelError.cliIsolationUnavailable }
            user = URL(fileURLWithPath: physicalHome, isDirectory: true)
            options = try configuration.options.refreshed(user)
            login = configuration.tool == .codex && configuration.options.service == nil && !inspecting ? try configuration.options.resolve(user) : nil
            directory = URL(fileURLWithPath: physicalTemporary, isDirectory: true)
                .appendingPathComponent("leodeck-ai-" + UUID().uuidString, isDirectory: true)
            workingDirectory = directory.appendingPathComponent("work", isDirectory: true)
            let codexHome = directory.appendingPathComponent(".codex", isDirectory: true)
            let claudeHome = directory.appendingPathComponent(".claude", isDirectory: true)
            let temporary = directory.appendingPathComponent("tmp", isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                for folder in [workingDirectory, codexHome, claudeHome, temporary] {
                    try files.createDirectory(at: folder, withIntermediateDirectories: false)
                }
                var grants = [URL]()
                if let file = login?.file {
                    if login?.usesRealPath != true {
                        try files.createSymbolicLink(at: codexHome.appendingPathComponent("auth.json"), withDestinationURL: file)
                    }
                    grants.append(file)
                }
                if configuration.tool == .claude && !inspecting {
                    for path in [".claude/.credentials.json", ".claude.json"] {
                        let original = physicalHome + "/" + path
                        guard let source = AILocalCLIConfiguration.regularFile(original), source.path == original else { continue }
                        try files.createSymbolicLink(at: directory.appendingPathComponent(path), withDestinationURL: source)
                        grants.append(source)
                    }
                }
                credentials = grants
            } catch {
                try? files.removeItem(at: directory)
                throw error
            }
            let authPath = login.flatMap { $0.usesRealPath ? $0.directory.path : nil } ?? codexHome.path
            // Security.framework locates the default login keychain relative to HOME.
            // Retaining the name grants no data access to the user's home.
            let runtimeHome = login?.usesRealPath == true ? physicalHome : directory.path
            environment = ["PATH": "/usr/bin:/bin", "HOME": runtimeHome, "CODEX_HOME": authPath,
                           "TMPDIR": temporary.path, "SHELL": "/bin/sh", "LC_ALL": "en_US.UTF-8", "USER": NSUserName(),
                           "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
                           "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_CODE_SKIP_PROMPT_HISTORY": "1"]
        }

        func command(_ arguments: [String], online: Bool, networkProbe: Bool = false, draftKey: String? = nil,
                     relay: (port: UInt16, capability: String)? = nil) throws -> Command {
            try configuration.validate()
            let sandbox = "/usr/bin/sandbox-exec"
            guard FileManager.default.isExecutableFile(atPath: sandbox) else { throw AIModelError.cliIsolationUnavailable }
            let program = networkProbe ? "/usr/bin/curl" : configuration.executable.path
            var parameters = ["-D", "AI_EXEC=\(program)", "-D", "AI_DIR=\(directory.path)"]
            let inspecting = arguments.contains("--version") || arguments.contains("--help")
            var env = environment
            var args = arguments
            if let login {
                args = ["-c", "cli_auth_credentials_store=\"\(login.mode.rawValue)\""] + args
            }
            if online && configuration.tool == .codex {
                if let service = options.service, !networkProbe {
                    guard arguments.contains("exec"), arguments.contains("--ignore-user-config"),
                          login == nil, credentials.isEmpty else { throw AIModelError.cliIsolationUnavailable }
                    if let relay {
                        let local = AICodexService(address: "http://127.0.0.1:\(relay.port)/v1")
                        args = try local.arguments(model: options.model) + args
                        env["LEO_DECK_SERVICE_KEY"] = relay.capability
                    } else {
                        guard !service.address.hasPrefix("http://") else { throw AIModelError.cliIsolationUnavailable }
                        args = try service.arguments(model: options.model) + args
                        env["LEO_DECK_SERVICE_KEY"] = try options.serviceKey(user, supplied: draftKey)
                    }
                }
                if relay == nil { env.merge(try options.network()) { _, new in new } }
                if !options.certificate.isEmpty {
                    let ca = try AICodexEnvironment.ca(options.certificate)
                    guard ca.digest == options.certificateDigest else { throw AIModelError.codex(.certificate) }
                    let destination = directory.appendingPathComponent("ca.pem")
                    try ca.data.write(to: destination, options: .withoutOverwriting)
                    env["CODEX_CA_CERTIFICATE"] = destination.path
                    if networkProbe { args.insert(contentsOf: ["--cacert", destination.path], at: 1) }
                }
            }
            let readable = inspecting || networkProbe ? [] : credentials
            let grants = readable.enumerated().map { index, source in
                let name = "AI_AUTH_\(index)"
                parameters += ["-D", "\(name)=\(source.path)"]
                return "(allow file-read* file-test-existence (literal (param \"\(name)\")))"
            }.joined(separator: "\n")
            var parentPaths = Set<String>()
            for url in [directory, configuration.executable] + readable {
                var parent = url.deletingLastPathComponent()
                while parentPaths.insert(parent.path).inserted && parent.path != "/" {
                    parent.deleteLastPathComponent()
                }
            }
            var hideConfiguration = ""
            if let login, login.usesRealPath {
                // Keychain identity depends on the canonical home. Only existence checks, never enumerate or load its config.
                var folder = login.directory
                while folder.path != "/" {
                    parentPaths.insert(folder.path)
                    folder.deleteLastPathComponent()
                }
                guard let user = environment["HOME"] else { throw AIModelError.cliIsolationUnavailable }
                parameters += ["-D", "CODEX_DIR=\(login.directory.path)", "-D", "LOGIN_KEYS=\(user)/Library/Keychains"]
                // Standalone lives inside CODEX_DIR. Preserve the exact verified executable grant, never its siblings.
                // Return ENOENT for optional config lookups. Match the auth grant's operation class so
                // auto storage can still read exactly auth.json. No Keychain database content is granted.
                hideConfiguration = """
                    (deny file-read* file-test-existence (with errno ENOENT)
                        (require-all (subpath (param "CODEX_DIR"))
                            (require-not (literal (param "CODEX_DIR")))
                            (require-not (literal (param "AI_EXEC")))))
                    (allow file-test-existence (subpath (param "LOGIN_KEYS")))
                    """
                if online {
                    env["CODEX_SQLITE_HOME"] = directory.path
                    env["CODEX_LOG_DIR"] = directory.path
                    let path = login.directory.appendingPathComponent("installation_id").path
                    let exists = try AICodexEnvironment.validateInstallationID(path)
                    let dedicated = configuration.options.store == .dedicated
                    if exists || dedicated {
                        parameters += ["-D", "CLI_ID=\(path)"]
                        let create = dedicated && !exists ? "file-write-create" : ""
                        hideConfiguration += "\n(allow file-read* file-test-existence file-write-data \(create) (literal (param \"CLI_ID\")))"
                    }
                }
            }
            let parentRules = parentPaths.sorted().enumerated().map { index, path in
                let name = "AI_PARENT_\(index)"
                parameters += ["-D", "\(name)=\(path)"]
                return "(allow file-test-existence (literal (param \"\(name)\")))"
            }.joined(separator: "\n")
            // Claude's launcher calls the macOS Keychain helper through the system shell; built-in tools and hooks stay disabled.
            let runtime = configuration.tool == .claude ? """
                (allow dynamic-code-generation)
                """ : "(deny process-fork)"
            let keychain = configuration.tool == .claude && !inspecting ? """
                (allow process-fork)
                (allow process-exec (literal "/usr/bin/security") (literal "/bin/sh") (literal "/bin/bash"))
                (allow file-read* file-test-existence file-map-executable
                    (literal "/usr/bin/security") (literal "/bin/sh") (literal "/bin/bash"))
                """ : ""
            let network: String
            if !online {
                network = ""
            } else if let relay {
                network = "(allow network-outbound (remote tcp \"localhost:\(relay.port)\"))"
            } else if configuration.tool == .codex {
                // The macOS resolver checks both socket paths before connecting to mDNSResponder.
                network = """
                    (allow network-outbound (remote tcp) (remote udp) (literal "/private/var/run/mDNSResponder"))
                    (allow file-test-existence (literal "/var/run/mDNSResponder") (literal "/private/var/run/mDNSResponder"))
                    """
            } else {
                network = "(allow network-outbound (remote tcp) (remote udp))"
            }
            // The in-process app-server uses macOS services outside the explicit filesystem and network grants.
            let bootstrap = configuration.tool == .codex ? """
                (allow default)
                (deny file-read* file-test-existence file-map-executable file-write*)
                (deny process-exec process-fork network*)
                """ : "(deny default)"
            // macOS checks executable path existence separately from reading and mapping the file.
            let profile = """
                (version 3)
                \(bootstrap)
                (import "dyld-support.sb")
                (allow syscall* mach-bootstrap sysctl-read)
                (allow system-fcntl (fcntl-command F_GETFD F_SETFD F_GETFL F_SETFL F_DUPFD F_DUPFD_CLOEXEC F_SETNOSIGPIPE F_GETNOSIGPIPE))
                (allow system-fcntl (fcntl-command F_GETLK F_SETLK F_SETLKW F_FULLFSYNC F_PREALLOCATE))
                (allow process-info* (target self))
                (allow file-read-metadata)
                (allow file-test-existence (subpath "/etc") (subpath "/private/etc"))
                (allow file-read* file-test-existence file-map-executable
                    (literal (param "AI_EXEC")) (subpath "/System/Library") (subpath "/usr/lib"))
                (allow file-read* file-test-existence (subpath (param "AI_DIR")) (subpath "/usr/share/locale")
                    (subpath "/usr/share/icu") (subpath "/private/etc/ssl")
                    (literal "/private/etc/hosts") (literal "/private/var/run/resolv.conf")
                    (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/zero")
                    (literal "/dev/stdin") (literal "/dev/stdout") (literal "/dev/stderr") (subpath "/dev/fd"))
                (allow file-write* (subpath (param "AI_DIR")) (literal "/dev/null")
                    (literal "/dev/stdout") (literal "/dev/stderr") (subpath "/dev/fd"))
                (allow process-exec (literal (param "AI_EXEC")))
                (allow mach-lookup (global-name "com.apple.securityd" "com.apple.SecurityServer" "com.apple.trustd" "com.apple.trustd.agent"
                    "com.apple.mDNSResponder" "com.apple.SystemConfiguration.configd" "com.apple.system.opendirectoryd.libinfo"))
                (allow system-socket (socket-domain AF_SYSTEM) (socket-protocol 2))
                \(runtime)
                \(keychain)
                \(network)
                \(hideConfiguration)
                \(grants)
                \(parentRules)
                """
            return Command(executable: sandbox, arguments: ["-p", profile] + parameters + [program] + args,
                           environment: env, workingDirectory: workingDirectory)
        }

        func run(_ arguments: [String], input: Data? = nil, draftKey: String? = nil, frozen: Bool = false,
                 progress: AIModelProgressHandler = { _ in }) async throws -> CommandResult {
            var relay: AICodexHTTPRelay?
            var target: (port: UInt16, capability: String)?
            var forwarding: Task<Void, Error>?
            defer { forwarding?.cancel(); relay?.stop() }
            if input != nil, let service = options.service, service.address.hasPrefix("http://") {
                let endpoint = try service.configuration(model: options.model).endpoint
                let proxy = try options.network()
                let key = try options.serviceKey(user, supplied: draftKey)
                let server = try AICodexHTTPRelay()
                relay = server
                target = (try await server.start(), server.capability)
                forwarding = Task { try await server.serve(endpoint: endpoint, key: key, proxy: proxy) }
            }
            let command = try command(arguments, online: input != nil, draftKey: draftKey, relay: target)
            let result: CommandResult
            let timeout = input == nil ? 8 : 120
            if input != nil {
                await progress(.invoking)
                try Task.checkCancellation()
                if frozen, options.follow != nil, try options.refreshed(user) != options {
                    throw AIModelError.codex(.followChanged)
                }
            }
            do {
                result = try await CommandRunner.runInMemory(command, input: input, timeout: TimeInterval(timeout),
                                                             outputLimit: input == nil ? 64 * 1024 : 512 * 1024)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AIModelError.cliIsolationUnavailable
            }
            try Task.checkCancellation()
            if result.timedOut { throw AIModelError.agentTimeout(timeout) }
            if result.stderr.starts(with: Data("sandbox-exec:".utf8)) {
                if configuration.tool == .codex, configuration.executable.path.contains("/packages/standalone/"),
                   result.errorText.contains("execvp()") { throw AIModelError.codex(.standalone) }
                throw AIModelError.cliIsolationUnavailable
            }
            if result.truncated { throw AIModelError.agentVolume }
            if let forwarding {
                if !result.succeeded { forwarding.cancel(); relay?.stop() }
                do { try await forwarding.value }
                catch is CancellationError where !Task.isCancelled { return result }
            }
            return result
        }
    }
}
