import Foundation

struct AWSPreferences: Codable, Equatable, Sendable {
    // Settings saved before the integration switch was introduced kept AWS detection enabled.
    var enabled: Bool?
    var executable = ""
    var defaultProfile: String?
    var legacyContexts: [LegacyContextKey: ContextSettings] = [:]
    var scopedContexts: [DesktopContextKey: ContextSettings]?

    var isEnabled: Bool { enabled ?? true }

    private enum CodingKeys: String, CodingKey {
        case enabled, executable, defaultProfile, scopedContexts
        case legacyContexts = "contexts"
    }

    struct LegacyContextKey: Codable, Hashable, Sendable {
        let kubeconfig: String
        let name: String
        let cluster: String
        let user: String

        var scope: DesktopContextKey {
            .init(kubeconfig: kubeconfig, context: name, cluster: cluster, user: user,
                  definitionSources: nil, preferenceTarget: nil)
        }
    }

    func settings(in scope: DesktopContextKey) -> ContextSettings {
        scopedContexts?[scope] ?? .init()
    }

    mutating func configure(_ settings: ContextSettings, in scope: DesktopContextKey) {
        var contexts = scopedContexts ?? [:]
        // Keep an explicit default so a later migration cannot replace a user's reset.
        contexts[scope] = settings
        scopedContexts = contexts
    }

    mutating func migrateContexts(using migration: LegacyContextMigration) -> Bool {
        let candidates = legacyContexts.keys.compactMap { key in
            migration.destination(for: key.scope).map { (scope: $0, legacy: key) }
        }
        var changed = false
        for (scope, keys) in Dictionary(grouping: candidates, by: { $0.scope }) {
            if scopedContexts?[scope] == nil, keys.count == 1,
               let value = legacyContexts.removeValue(forKey: keys[0].legacy) {
                configure(value, in: scope)
                changed = true
            }
        }
        return changed
    }

    struct ContextSettings: Codable, Equatable, Sendable {
        var explicitlyEnabled = false
        var profile = ProfileSelection.integrationDefault
    }

    enum ProfileSelection: Codable, Hashable, Sendable {
        case integrationDefault, credentialChain, named(String)
    }
}

struct AWSContextAuthentication: Equatable, Sendable {
    let pinnedProfile: String?
    let selectedProfile: String?
    let selection: AWSPreferences.ProfileSelection
    let inheritedProfile: String?

    var profile: String? { selectedProfile ?? inheritedProfile }

    var profileSource: String {
        if pinnedProfile != nil { return studioText("由 kubeconfig 固定") }
        switch selection {
        case .named: return studioText("此 context 的 Profile")
        case .integrationDefault where selectedProfile != nil: return studioText("继承 AWS 集成默认值")
        default: return studioText("本机凭据链")
        }
    }

    var label: String { profile ?? studioText("默认凭证链") }
}

struct AWSIntegration {
    let preferences: AWSPreferences
    let executable: String?
    let baseEnvironment: [String: String]

    static func diagnosis(_ result: CommandResult) -> String {
        let hint = studioText("认证失败，请检查 AWS Profile 或重新登录")
        let error = result.errorText.lowercased()
        if !result.timedOut, error.contains("sso session") || error.contains("unable to locate credentials") { return hint }
        return commandDiagnosis(result, authenticationMessage: hint)
    }

    init(preferences: AWSPreferences, tools: Toolchain) {
        self.preferences = preferences
        executable = Toolchain.find("aws", override: preferences.executable, in: tools.searchPath)
        baseEnvironment = tools.environment
    }

    static func automaticallyDetected(_ plugin: KubernetesUser.Exec?) -> Bool {
        guard let plugin, URL(fileURLWithPath: plugin.command).lastPathComponent == "aws" else { return false }
        let arguments = plugin.args ?? []
        return zip(arguments, arguments.dropFirst()).contains { $0.0 == "eks" && $0.1 == "get-token" }
    }

    static func authentication(for context: KubernetesContext, config: KubernetesConfig,
                               preferences: AWSPreferences, inherited: [String: String]) -> AWSContextAuthentication? {
        guard preferences.isEnabled else { return nil }
        let plugin = config.credentialPlugin(for: context)
        let settings = config.preferenceScopes[context.name].map(preferences.settings(in:)) ?? .init()
        guard automaticallyDetected(plugin) || settings.explicitlyEnabled else { return nil }
        let pinned = plugin.flatMap(pinnedProfile)
        var selected = pinned
        if selected == nil {
            switch settings.profile {
            case .integrationDefault: selected = preferences.defaultProfile
            case .credentialChain: break
            case .named(let profile): selected = profile
            }
        }
        return AWSContextAuthentication(pinnedProfile: pinned, selectedProfile: selected, selection: settings.profile,
                                        inheritedProfile: inherited["AWS_DEFAULT_PROFILE"] ?? inherited["AWS_PROFILE"])
    }

    private static func pinnedProfile(_ plugin: KubernetesUser.Exec) -> String? {
        let env = plugin.env ?? []
        // Only the AWS CLI defines the meaning of --profile. Custom wrappers can pin via exec.env.
        if URL(fileURLWithPath: plugin.command).lastPathComponent == "aws" {
            var profile: String?
            var args = (plugin.args ?? []).makeIterator()
            while let argument = args.next() {
                if argument == "--profile" {
                    profile = args.next()
                } else if argument.hasPrefix("--profile=") {
                    profile = String(argument.dropFirst("--profile=".count))
                }
            }
            if let profile, !profile.isEmpty { return profile }
        }
        return env.last(where: { $0.name == "AWS_DEFAULT_PROFILE" })?.value
            ?? env.last(where: { $0.name == "AWS_PROFILE" })?.value
    }

    func environmentOverrides(for authentication: AWSContextAuthentication) -> CommandEnvironmentOverrides {
        let directory = executable.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        return Self.overrides(profile: authentication.selectedProfile, directory: directory)
    }

    var profilesCommand: Command? { command(["configure", "list-profiles"]) }

    func identityCommand(for authentication: AWSContextAuthentication?) -> Command? {
        let profile = if let authentication { authentication.selectedProfile } else { preferences.defaultProfile }
        return command(["sts", "get-caller-identity", "--output", "json", "--no-cli-pager"], profile: profile)
    }

    func loginShellCommand(for authentication: AWSContextAuthentication?) -> String {
        let profile = if let authentication { authentication.profile } else {
            preferences.defaultProfile ?? baseEnvironment["AWS_DEFAULT_PROFILE"] ?? baseEnvironment["AWS_PROFILE"]
        }
        return [executable ?? "aws", "sso", "login", "--profile", profile ?? "default"].map(Shell.quote).joined(separator: " ")
    }

    private func command(_ arguments: [String], profile: String? = nil) -> Command? {
        guard let executable else { return nil }
        let summary = arguments.first == "sts" ? "aws sts get-caller-identity" : "aws configure list-profiles"
        return Command(executable: executable, arguments: arguments + (profile.map { ["--profile", $0] } ?? []),
                       environment: Self.overrides(profile: profile, directory: nil).applying(to: baseEnvironment),
                       history: .init(summary, category: .environment, source: .settings))
    }

    private static func overrides(profile: String?, directory: String?) -> CommandEnvironmentOverrides {
        var variables = ["AWS_PAGER": "", "AWS_CLI_AUTO_PROMPT": "off"]
        variables["AWS_PROFILE"] = profile
        return .init(variables: variables, unset: profile == nil ? [] : ["AWS_DEFAULT_PROFILE"], executableDirectory: directory)
    }
}
