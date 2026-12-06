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
                         applications: [URL] = [URL(fileURLWithPath: "/Applications", isDirectory: true)]) -> [Self] {
        let directories = Toolchain.executableDirectories(path: path, home: home.path)
            + ["/opt/local/bin", home.appendingPathComponent(".npm-global/bin").path,
               home.appendingPathComponent(".volta/bin").path, home.appendingPathComponent(".local/share/pnpm").path]
            + versionedNodeBins(at: home.appendingPathComponent(".nvm/versions/node"), bin: "bin")
            + versionedNodeBins(at: home.appendingPathComponent(".local/share/fnm/node-versions"), bin: "installation/bin")
        let applicationDirectories = applications + [home.appendingPathComponent("Applications", isDirectory: true)]
        return AIAgentCLI.allCases.flatMap { tool in
            var seen = Set<URL>()
            let commands = tool.commands.flatMap { command in
                directories.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(command).path }
            }
            let bundled = tool.bundledPaths.flatMap { relative in
                applicationDirectories.map { $0.appendingPathComponent(relative).path }
            }
            let found = (commands + bundled).compactMap { Self(tool: tool, path: $0) }
                .filter { seen.insert($0.executable).inserted }
            let supported = found.filter(\.canConnect)
            return supported + found.filter { !supported.contains($0) }
        }
    }

    private static func versionedNodeBins(at directory: URL, bin: String) -> [String] {
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)) ?? []
        return children.filter { $0.lastPathComponent.range(of: #"^v\d+\.\d+\.\d+$"#, options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            .map { $0.appendingPathComponent(bin).path }
    }

    private static func codexNativeBinary(_ target: URL, tool: AIAgentCLI) -> URL? {
        // The npm wrapper selects a platform package. Run its native CLI without evaluating JavaScript.
        guard tool == .codex, target.lastPathComponent == "codex.js",
              target.deletingLastPathComponent().lastPathComponent == "bin" else { return nil }
        let package = target.deletingLastPathComponent().deletingLastPathComponent()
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
    var home = FileManager.default.homeDirectoryForCurrentUser
    var isTrusted: @Sendable (AIAgentCLIConfiguration) -> Bool = { $0.hasOfficialSignature }

    func verify() async throws {
        let tool = configuration.tool
        try await withInvocation { invocation in
            let version = try await invocation.run(["--version"])
            let name = tool == .codex ? "codex-cli" : "(Claude Code)"
            guard version.succeeded, String(decoding: version.stdout, as: UTF8.self).contains(name) else {
                throw AIModelError.agentCLIUnsupported
            }
            let help = try await invocation.run(tool == .codex ? ["exec", "--help"] : ["--help"])
            let documentation = String(decoding: help.stdout, as: UTF8.self)
            let required = tool == .codex ? ["--ignore-user-config", "--ephemeral", "--json", "--sandbox"]
                : ["--tools", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "--disable-slash-commands"]
            guard help.succeeded, required.allSatisfy(documentation.contains) else { throw AIModelError.agentCLIUnsupported }
            if tool == .codex || documentation.range(of: #"(?m)^\s+auth\s+"#, options: .regularExpression) != nil {
                let status = try await invocation.run(tool == .codex ? ["login", "status"] : ["auth", "status"])
                if status.exitCode == 1, tool == .claude || Self.isAuthenticationFailure(status) {
                    throw AIModelError.agentCLILogin(tool)
                }
                guard status.succeeded else { throw AIModelError.agentCLIFailed(tool, status.status) }
            }
        }
    }

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        let input = Data(messages.map { "[\($0.role.uppercased())]\n\($0.content)" }.joined(separator: "\n\n").utf8)
        guard input.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        let tool = configuration.tool
        let arguments = switch tool {
        case .codex:
            ["-a", "never", "exec", "--skip-git-repo-check", "--ignore-user-config", "--ephemeral", "--sandbox", "read-only",
             "-c", "features.shell_tool=false", "-c", "features.unified_exec=false", "-c", "features.apps=false",
             "-c", "features.plugins=false", "-c", "analytics.enabled=false", "-c", #"web_search="disabled""#, "--json", "-"]
        case .claude:
            ["--print", "--output-format", "json", "--tools", "", "--setting-sources", "", "--strict-mcp-config",
             "--disable-slash-commands", "--no-session-persistence", "--settings", #"{"disableAllHooks":true,"autoMemoryEnabled":false}"#]
        default: throw AIModelError.agentCLIUnsupported
        }
        return try await withInvocation { invocation in
            let result = try await invocation.run(arguments, input: input)
            guard result.succeeded, result.exitedNormally else {
                if Self.isAuthenticationFailure(result) { throw AIModelError.agentCLILogin(tool) }
                throw AIModelError.agentCLIFailed(tool, result.status)
            }
            return try Self.decode(result.stdout, tool: tool)
        }
    }

    static func decode(_ data: Data, tool: AIAgentCLI) throws -> String {
        let decoder = JSONDecoder()
        let text: String?
        switch tool {
        case .codex:
            var final: String?
            var completed = false
            for line in data.split(separator: 0x0A) {
                guard let event = try? decoder.decode(CodexEvent.self, from: Data(line)) else { throw AIModelError.cliInvalidOutput }
                switch event.type {
                case "turn.failed": throw AIModelError.cliInvalidOutput
                case "turn.completed": completed = true
                case "item.started", "item.completed", "item.updated":
                    guard let item = event.item, ["agent_message", "reasoning", "todo_list", "error"].contains(item.type) else {
                        throw AIModelError.cliInvalidOutput
                    }
                    if event.type == "item.completed", item.type == "agent_message" { final = item.text }
                default: break
                }
            }
            text = completed ? final : nil
        case .claude:
            let result = try? decoder.decode(ClaudeResult.self, from: data)
            text = result?.type == "result" && result?.is_error == false && result?.subtype == "success" ? result?.result : nil
        default: throw AIModelError.agentCLIUnsupported
        }
        guard let response = text?.trimmed, !response.isEmpty, response.utf8.count <= AIModelLimits.response else {
            throw AIModelError.cliInvalidOutput
        }
        return response
    }

    private static func isAuthenticationFailure(_ result: CommandResult) -> Bool {
        let details = String(decoding: result.stderr + result.stdout, as: UTF8.self).lowercased()
        return ["not logged in", "please run /login", "authentication_error", "invalid api key", "401 unauthorized"]
            .contains { details.contains($0) }
    }

    private func withInvocation<T>(_ work: (Invocation) async throws -> T) async throws -> T {
        try configuration.validate()
        guard isTrusted(configuration) else { throw AIModelError.agentCLIUntrusted }
        guard let invocation = try? Invocation(configuration: configuration, home: home) else {
            throw AIModelError.cliIsolationUnavailable
        }
        defer { try? FileManager.default.removeItem(at: invocation.directory) }
        return try await work(invocation)
    }

    private struct CodexEvent: Decodable {
        struct Item: Decodable { let type: String; let text: String? }
        let type: String
        let item: Item?
    }

    private struct ClaudeResult: Decodable {
        let type: String
        let is_error: Bool
        let subtype: String
        let result: String?
    }

    private struct Invocation {
        let configuration: AIAgentCLIConfiguration
        let directory: URL
        let workingDirectory: URL
        let environment: [String: String]
        let credentials: [URL]

        init(configuration: AIAgentCLIConfiguration, home: URL) throws {
            self.configuration = configuration
            let files = FileManager.default
            guard let physicalTemporary = AILocalCLIConfiguration.physicalPath(files.temporaryDirectory.path),
                  let physicalHome = AILocalCLIConfiguration.physicalPath(home.path) else { throw AIModelError.cliIsolationUnavailable }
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
                let paths = configuration.tool == .codex ? [".codex/auth.json"] : [".claude/.credentials.json", ".claude.json"]
                var grants: [URL] = []
                for path in paths {
                    let original = physicalHome + "/" + path
                    // Only the expected credential files may be read through the isolated home.
                    guard let source = AILocalCLIConfiguration.regularFile(original), source.path == original else { continue }
                    try files.createSymbolicLink(at: directory.appendingPathComponent(path), withDestinationURL: source)
                    grants.append(source)
                }
                credentials = grants
            } catch {
                try? files.removeItem(at: directory)
                throw error
            }
            environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "CODEX_HOME": codexHome.path,
                           "TMPDIR": temporary.path, "SHELL": "/bin/sh", "LC_ALL": "en_US.UTF-8", "USER": NSUserName(),
                           "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
                           "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_CODE_SKIP_PROMPT_HISTORY": "1"]
        }

        func run(_ arguments: [String], input: Data? = nil) async throws -> CommandResult {
            try configuration.validate()
            let sandbox = "/usr/bin/sandbox-exec"
            guard FileManager.default.isExecutableFile(atPath: sandbox) else { throw AIModelError.cliIsolationUnavailable }
            var parameters = ["-D", "AI_EXEC=\(configuration.executable.path)", "-D", "AI_DIR=\(directory.path)"]
            let grants = credentials.enumerated().map { index, source in
                let name = "AI_AUTH_\(index)"
                parameters += ["-D", "\(name)=\(source.path)"]
                return "(allow file-read* file-test-existence (literal (param \"\(name)\")))"
            }.joined(separator: "\n")
            var parentPaths = Set<String>()
            for url in [directory, configuration.executable] + credentials {
                var parent = url.deletingLastPathComponent()
                while parentPaths.insert(parent.path).inserted && parent.path != "/" {
                    parent.deleteLastPathComponent()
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
                (allow process-fork)
                (allow process-exec (literal "/usr/bin/security") (literal "/bin/sh") (literal "/bin/bash"))
                (allow file-read* file-test-existence file-map-executable
                    (literal "/usr/bin/security") (literal "/bin/sh") (literal "/bin/bash"))
                """ : "(deny process-fork)"
            let network: String
            if input == nil {
                network = ""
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
                \(network)
                \(grants)
                \(parentRules)
                """
            let command = Command(executable: sandbox, arguments: ["-p", profile] + parameters + [configuration.executable.path] + arguments,
                                  environment: environment, workingDirectory: workingDirectory)
            let result: CommandResult
            do {
                result = try await CommandRunner.runInMemory(command, input: input, timeout: input == nil ? 8 : 120,
                                                             outputLimit: input == nil ? 64 * 1024 : 512 * 1024)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AIModelError.cliIsolationUnavailable
            }
            if result.timedOut { throw AIModelError.cliTimedOut }
            if result.stderr.starts(with: Data("sandbox-exec:".utf8)) { throw AIModelError.cliIsolationUnavailable }
            if result.truncated { throw AIModelError.cliInvalidOutput }
            return result
        }
    }
}
