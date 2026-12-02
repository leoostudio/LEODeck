import CryptoKit
import Foundation

struct KubernetesConfig: Decodable, Sendable {
    var contexts: [KubernetesContext]?
    var users: [KubernetesUser]?
    var currentContext: String?

    enum CodingKeys: String, CodingKey {
        case contexts, users
        case currentContext = "current-context"
    }

    static let empty = KubernetesConfig()

    func selectedContext(named selection: String?) -> KubernetesContext? {
        guard let name = selection ?? currentContext else { return nil }
        return contexts?.first { $0.name == name }
    }

    func authenticationProfile(for context: KubernetesContext) -> String? {
        users?.first(where: { $0.name == context.context.user })?.user.exec?.awsProfile
    }
}

struct KubernetesContext: Codable, Hashable, Identifiable, Sendable {
    let name: String
    var context: Fields

    var id: String { name }
    var isEKS: Bool { context.cluster.contains(":eks:") || name.contains(":eks:") }
    var label: String {
        name.contains(":eks:") ? name.components(separatedBy: ":cluster/").last ?? name : name
    }

    struct Fields: Codable, Hashable, Sendable {
        let cluster: String
        let user: String
        var namespace: String?
    }
}

struct KubernetesUser: Decodable, Sendable {
    let name: String
    let user: Credentials

    struct Credentials: Decodable, Sendable {
        let exec: Exec?
    }

    struct Exec: Decodable, Sendable {
        let command: String
        let args: [String]?
        let env: [Variable]?

        struct Variable: Decodable, Sendable {
            let name: String
            let value: String
        }

        var awsProfile: String? {
            guard URL(fileURLWithPath: command).lastPathComponent == "aws" else { return nil }
            var profile: String?
            var remaining = (args ?? []).makeIterator()
            while let argument = remaining.next() {
                if argument == "--profile" {
                    profile = remaining.next()
                } else if argument.hasPrefix("--profile=") {
                    profile = String(argument.dropFirst("--profile=".count))
                }
            }
            return profile ?? env?.last(where: { $0.name == "AWS_DEFAULT_PROFILE" })?.value
                ?? env?.last(where: { $0.name == "AWS_PROFILE" })?.value
        }
    }
}

struct SavedCommand: Codable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var command: String
}

enum WorkbenchTheme: String, Codable, Sendable {
    case light, dark
}

enum TerminalPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, iTerm, terminal

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: studioText("自动（优先 iTerm2）")
        case .iTerm: "iTerm2"
        case .terminal: "Terminal"
        }
    }
}

struct Preferences: Codable, Sendable {
    var awsProfile: String?
    var contextName: String?
    var namespaces: [String: String] = [:]
    var awsExecutable = ""
    var kubectlExecutable = ""
    var kubeconfig = ""
    var favorites: [SavedCommand] = []
    var terminalKubeconfig: String?
    var menuBar: MenuBarSettings?
    var quickActions: QuickActionLayout?
    var podLogColor: PodLogColorMode?
    var readOnlyContexts: Set<String>?
    var theme: WorkbenchTheme?
    var terminal: TerminalPreference?
    var forwardPresets: [DesktopForwardPreset]?
    var resourceColumns: [DesktopColumnLayout]?
    var desktopSearchShortcut: DesktopSearchShortcut?

    func namespace(for context: KubernetesContext) -> String {
        namespaces[context.name] ?? context.context.namespace ?? "default"
    }
}

struct Toolchain: Sendable {
    let path: String
    let kubeconfig: String?
    let aws: String?
    let kubectl: String?
    let docker: String?
    let k9s: String?
    let helm: String?

    init(preferences: Preferences, files: EnvironmentFiles = .applicationSupport) {
        let inherited = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin",
            "/usr/sbin", "/sbin", "\(home)/.local/bin", "\(home)/bin"
        ]
        let inheritedDirectories = (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        let overrides = [preferences.awsExecutable, preferences.kubectlExecutable]
            .filter { !$0.trimmed.isEmpty }
            .map { URL(fileURLWithPath: Self.expand($0)).deletingLastPathComponent().path }
        var seen = Set<String>()
        let searchPath = (overrides + inheritedDirectories + directories)
            .filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        path = searchPath.joined(separator: ":")
        let configured = Self.kubeconfigPaths(preferences.kubeconfig)
        if configured.isEmpty {
            let originalPaths = inherited["KUBECONFIG"]?.split(separator: ":").map(String.init)
                .filter { !$0.hasPrefix(files.kubeDirectory.path + "/") } ?? []
            kubeconfig = originalPaths.isEmpty ? nil : originalPaths.joined(separator: ":")
        } else {
            kubeconfig = configured.map(Self.expand).joined(separator: ":")
        }
        aws = Self.find("aws", override: preferences.awsExecutable, in: searchPath)
        kubectl = Self.find("kubectl", override: preferences.kubectlExecutable, in: searchPath)
        docker = Self.find("docker", in: searchPath)
        k9s = Self.find("k9s", in: searchPath)
        helm = Self.find("helm", in: searchPath)
    }

    func environment(preferences: Preferences) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path
        environment["KUBECONFIG"] = kubeconfig
        environment["AWS_PAGER"] = ""
        environment["AWS_CLI_AUTO_PROMPT"] = "off"
        if let profile = preferences.awsProfile {
            environment["AWS_PROFILE"] = profile
            environment["AWS_DEFAULT_PROFILE"] = nil
        }
        return environment
    }

    static func expand(_ path: String) -> String {
        (path.trimmed as NSString).expandingTildeInPath
    }

    static func kubeconfigPaths(_ text: String) -> [String] {
        text.split { $0 == ":" || $0.isNewline }
            .map { String($0).trimmed }
            .filter { !$0.isEmpty }
    }

    private static func find(_ executable: String, override: String = "", in directories: [String]) -> String? {
        let files = FileManager.default
        if !override.trimmed.isEmpty {
            let path = expand(override)
            return path.hasPrefix("/") && files.isExecutableFile(atPath: path) ? path : nil
        }
        return directories.lazy.map { $0 + "/" + executable }.first { files.isExecutableFile(atPath: $0) }
    }
}

struct EnvironmentFiles {
    let directory: URL

    static var applicationSupport: EnvironmentFiles {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        // Keep existing settings and the path sourced by previously configured shells.
        return EnvironmentFiles(directory: root.appendingPathComponent("Superloo Workbench", isDirectory: true))
    }

    var settings: URL { directory.appendingPathComponent("environment.json") }
    var shellScript: URL { directory.appendingPathComponent("environment.zsh") }
    var kubeDirectory: URL { directory.appendingPathComponent("kube", isDirectory: true) }

    static let defaultKubeconfig = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".kube/config").path

    var shellSource: String {
        let path = Shell.quote(shellScript.path)
        return "[[ -r \(path) ]] && source \(path)"
    }

    var installCommand: String {
        let line = Shell.quote(shellSource)
        return #"() { local rc="${ZDOTDIR:-$HOME}/.zshrc"; /usr/bin/touch "$rc" && { /usr/bin/grep -Fqx -- \#(line) "$rc" || printf '\n%s\n' \#(line) >> "$rc"; }; }"#
    }

    func load() throws -> Preferences {
        guard FileManager.default.fileExists(atPath: settings.path) else { return Preferences() }
        return try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: settings))
    }

    func save(_ preferences: Preferences) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try writeIfChanged(Data(Self.integrationScript.utf8), to: shellScript)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(preferences).write(to: settings, options: .atomic)
    }

    func terminalKubeconfig(
        context: KubernetesContext, namespace: String?, base: String?
    ) throws -> String {
        let folder = kubeDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var target = context
        target.context.namespace = namespace ?? target.context.namespace
        let document = TerminalKubeconfig(contexts: [target], currentContext: target.name)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(document)
        let filename = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let overlay = folder.appendingPathComponent(filename + ".json")
        try writeIfChanged(data, to: overlay)
        return overlay.path + ":" + (base ?? Self.defaultKubeconfig)
    }

    private func writeIfChanged(_ data: Data, to url: URL) throws {
        if (try? Data(contentsOf: url)) != data {
            try data.write(to: url, options: .atomic)
        }
    }

    private struct TerminalKubeconfig: Encodable {
        let apiVersion = "v1"
        let kind = "Config"
        let contexts: [KubernetesContext]
        let currentContext: String

        enum CodingKeys: String, CodingKey {
            case apiVersion, kind, contexts
            case currentContext = "current-context"
        }
    }

    private static let integrationScript = #"""
    # Loaded once per interactive zsh session.
    () {
        local config="${${(%):-%x}:A:h}/environment.json"
        [[ -r "$config" ]] || return 0
        local value
        if value="$(/usr/bin/plutil -extract awsExecutable raw -expect string -o - "$config" 2>/dev/null)" && [[ -n "$value" ]]; then
            value="${value/#\~/$HOME}"
            [[ -x "$value" ]] && export PATH="${value:h}:$PATH"
        fi
        if value="$(/usr/bin/plutil -extract kubectlExecutable raw -expect string -o - "$config" 2>/dev/null)" && [[ -n "$value" ]]; then
            value="${value/#\~/$HOME}"
            [[ -x "$value" ]] && export PATH="${value:h}:$PATH"
        fi
        if value="$(/usr/bin/plutil -extract awsProfile raw -expect string -o - "$config" 2>/dev/null)" && [[ -n "$value" ]]; then
            export AWS_PROFILE="$value"
            unset AWS_DEFAULT_PROFILE
        fi
        if value="$(/usr/bin/plutil -extract terminalKubeconfig raw -expect string -o - "$config" 2>/dev/null)" && [[ -n "$value" ]]; then
            export KUBECONFIG="$value"
        fi
        return 0
    }
    """# + "\n"
}
