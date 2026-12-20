import CryptoKit
import Foundation

struct KubernetesConfig: Decodable, Sendable {
    var contexts: [KubernetesContext]?
    var users: [KubernetesUser]?
    var clusters: [Cluster]?
    var currentContext: String?
    var preferenceScopes: [String: DesktopContextKey] = [:]

    enum CodingKeys: String, CodingKey {
        case contexts, users, clusters
        case currentContext = "current-context"
    }

    static let empty = KubernetesConfig()

    func selectedContext(named selection: String?) -> KubernetesContext? {
        guard let name = selection ?? currentContext else { return nil }
        return contexts?.first { $0.name.utf8.elementsEqual(name.utf8) }
    }

    func preferenceScope(for context: KubernetesContext, kubeconfig: String?) -> DesktopContextKey {
        preferenceScopes[context.name] ?? DesktopContextKey(context, kubeconfig: kubeconfig)
    }

    func selectedContext(for preferences: Preferences, kubeconfig: String?) -> KubernetesContext? {
        guard let context = selectedContext(named: preferences.contextName) else { return nil }
        guard preferences.contextName != nil else { return context }
        let scope = preferenceScope(for: context, kubeconfig: kubeconfig)
        if let selected = preferences.selectedContextScope {
            return selected == scope || selected.usesSameDefinitions(as: scope) ? context : nil
        }
        let currentSources = kubeconfig ?? EnvironmentFiles.defaultKubeconfig
        return preferences.legacyNamespaceKubeconfig.map { $0 == currentSources } == false ? nil : context
    }

    func credentialPlugin(for context: KubernetesContext) -> KubernetesUser.Exec? {
        credentials(for: context)?.exec
    }

    private func credentials(for context: KubernetesContext) -> KubernetesUser.Credentials? {
        users?.first { $0.name == context.context.user }?.user
    }

    struct Cluster: Decodable, Sendable {
        let name: String
        let cluster: Fields

        struct Fields: Decodable, Hashable, Sendable {
            let server: String?
            let certificateAuthority: String?
            let tlsServerName: String?
            let insecureSkipTLSVerify: Bool?
            let proxyURL: String?

            enum CodingKeys: String, CodingKey {
                case server
                case certificateAuthority = "certificate-authority"
                case tlsServerName = "tls-server-name"
                case insecureSkipTLSVerify = "insecure-skip-tls-verify"
                case proxyURL = "proxy-url"
            }
        }
    }
}

struct KubernetesContext: Codable, Hashable, Identifiable, Sendable {
    let name: String
    var context: Fields

    var id: String { name }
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

    struct Credentials: Decodable, Hashable, Sendable {
        let exec: Exec?
        let username: String?
        let clientCertificate: String?
        let clientKey: String?
        let tokenFile: String?
        let authProvider: AuthProvider?

        enum CodingKeys: String, CodingKey {
            case exec, username, tokenFile
            case clientCertificate = "client-certificate"
            case clientKey = "client-key"
            case authProvider = "auth-provider"
        }

        struct AuthProvider: Decodable, Hashable, Sendable {
            let name: String
        }
    }

    struct Exec: Decodable, Hashable, Sendable {
        let command: String
        let args: [String]?
        let env: [Variable]?
        let apiVersion: String?
        let interactiveMode: String?
        let provideClusterInfo: Bool?

        struct Variable: Decodable, Hashable, Sendable {
            let name: String
            let value: String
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

struct DesktopRefreshIntervals: Codable, Equatable, Sendable {
    enum Source: String, CaseIterable, Identifiable {
        case resourceList, watchReconnect, workloadRelations, podMetrics, pulse

        var id: Self { self }

        var title: String {
            switch self {
            case .resourceList: studioText("资源列表轮询")
            case .watchReconnect: studioText("Watch 重连等待")
            case .workloadRelations: studioText("工作负载关系刷新")
            case .podMetrics: studioText("Pod 指标刷新")
            case .pulse: studioText("概览刷新")
            }
        }

        var defaultSeconds: Int {
            switch self {
            case .resourceList, .workloadRelations: 12
            case .watchReconnect: 1
            case .podMetrics, .pulse: 15
            }
        }

        var range: ClosedRange<Int> {
            self == .watchReconnect ? 1...30 : 5...300
        }

        func bounded(_ seconds: Int) -> Int { min(max(seconds, range.lowerBound), range.upperBound) }
    }

    private var secondsBySource: [String: Int] = [:]

    subscript(_ source: Source) -> Int {
        get { source.bounded(secondsBySource[source.rawValue] ?? source.defaultSeconds) }
        set { secondsBySource[source.rawValue] = source.bounded(newValue) }
    }
}

struct Preferences: Codable, Sendable {
    var aiModel: AIModelConfiguration?
    var aiAlternateModels: [AIModelConfiguration]?
    var aiClusterProviders: [String: String]?
    // Explicit overrides are snapshots. A change to the global profile must not retarget a cluster.
    var aiClusterOverrides: [String: AIProviderConfiguration]?
    var aiConnectionMode: AIConnectionMode?
    var aiLocalCLI: AILocalCLIConfiguration?
    var aiAgentCLI: AIAgentCLIConfiguration?
    var aiAlternateAgents: [AIAgentCLIConfiguration]?
    var awsProfile: String?
    var contextName: String?
    var namespaces: [String: String] = [:]
    var selectedContextScope: DesktopContextKey?
    var rememberedNamespaces: [DesktopContextKey: String]?
    var legacyNamespaceKubeconfig: String?
    var awsExecutable = ""
    var awsIntegration: AWSPreferences?
    var kubectlExecutable = ""
    var kubeconfig = ""
    var favorites: [SavedCommand] = []
    var terminalKubeconfig: String?
    var terminalEnvironment: TerminalEnvironment?
    var menuBar: MenuBarSettings?
    var quickActions: QuickActionLayout?
    var podLogColor: PodLogColorMode?
    var readOnlyContexts: Set<String>?
    var theme: WorkbenchTheme?
    var terminal: TerminalPreference?
    var forwardPresets: [DesktopForwardPreset]?
    var resourceColumns: [DesktopColumnLayout]?
    var desktopRefreshIntervals: DesktopRefreshIntervals?
    var desktopSearchShortcut: DesktopSearchShortcut?
    var namespaceAliases: [DesktopNamespaceAlias]?
    var contextSettings: [DesktopContextKey: DesktopContextSettings]?
    var legacyContextAliasKubeconfig: String?
    var trustedKubeconfigDefinitions: Set<String>?
    var kubeconfigReadOnlyTargets: [String: Bool]?
    var preMigrationContextScopes: Set<DesktopContextKey>?

    var aiProvider: AIProviderConfiguration? {
        switch aiConnectionMode ?? .api {
        case .api: aiModel.map(AIProviderConfiguration.api)
        case .cli: aiLocalCLI.map(AIProviderConfiguration.cli)
        case .agentCLI: aiAgentCLI.map(AIProviderConfiguration.agentCLI)
        }
    }

    func contextAlias(for scope: DesktopContextKey) -> String? {
        if let scoped = contextSettings?[scope]?.displayName {
            return scoped.isEmpty ? nil : scoped
        }
        guard scope.preferenceTarget == nil,
              legacyContextAliasKubeconfig == nil || legacyContextAliasKubeconfig == scope.kubeconfig else { return nil }
        return menuBar?.environmentNames[scope.context]
    }

    func namespaceAlias(for name: String, in scope: DesktopContextKey) -> String? {
        namespaceAliases?.last { $0.scope == scope && $0.namespace == name }?.displayName
    }

    func contextAppearance(in scope: DesktopContextKey) -> DesktopScopeAppearance {
        contextSettings?[scope]?.appearance ?? DesktopScopeAppearance()
    }

    func namespaceAppearanceOverride(for name: String, in scope: DesktopContextKey) -> DesktopScopeAppearance {
        contextSettings?[scope]?.namespaceAppearances?[name] ?? DesktopScopeAppearance()
    }

    func styledNamespaceNames(in scope: DesktopContextKey) -> [String] {
        contextSettings?[scope]?.namespaceAppearances?.keys.map { $0 } ?? []
    }

    func configuredNamespaces(in scope: DesktopContextKey) -> Set<String> {
        guard let settings = contextSettings?[scope] else { return [] }
        var names = settings.configuredNamespaces ?? []
        if let name = settings.defaultNamespace { names.insert(name) }
        return names.filter(KubernetesResourceKind.validNamespace)
    }

    func namespaceAppearance(for name: String?, in scope: DesktopContextKey) -> DesktopScopeAppearance {
        let context = contextAppearance(in: scope)
        guard let name else { return context }
        return namespaceAppearanceOverride(for: name, in: scope).inheriting(context)
    }

    func isContextReadOnly(_ scope: DesktopContextKey, target: String? = nil) -> Bool {
        if let target, let policy = kubeconfigReadOnlyTargets?[target] { return policy }
        if contextSettings?.contains(where: { previous, settings in
            previous.context == scope.context && previous.cluster == scope.cluster && previous.user == scope.user
                && settings.readOnly == true
        }) == true { return true }
        return contextSettings?[scope]?.readOnly ?? (readOnlyContexts?.contains(scope.context) == true)
    }

    func rememberedNamespace(in scope: DesktopContextKey) -> String? {
        if let remembered = rememberedNamespaces?[scope] { return remembered }
        guard scope.preferenceTarget == nil,
              legacyNamespaceKubeconfig == nil || legacyNamespaceKubeconfig == scope.kubeconfig else { return nil }
        return namespaces[scope.context]
    }

    mutating func rememberNamespace(_ namespace: String?, in scope: DesktopContextKey) {
        var selections = rememberedNamespaces ?? [:]
        selections[scope] = namespace
        rememberedNamespaces = selections
        if scope.preferenceTarget == nil && (legacyNamespaceKubeconfig == nil || legacyNamespaceKubeconfig == scope.kubeconfig) {
            namespaces[scope.context] = nil
        }
    }

    func namespaceOverride(in scope: DesktopContextKey) -> String? {
        rememberedNamespace(in: scope) ?? contextSettings?[scope]?.defaultNamespace
    }

    func workspaceNamespace(for context: KubernetesContext, scope: DesktopContextKey,
                            defaultUpdate: DesktopDefaultNamespaceUpdate = .unchanged,
                            configuredNamespaces: [String] = []) -> NamespaceDefault {
        let configured = switch defaultUpdate {
        case .unchanged: contextSettings?[scope]?.defaultNamespace
        case .set(let name): name
        }
        if let name = configured, KubernetesResourceKind.validNamespace(name) {
            return NamespaceDefault(name: name, source: .environment)
        }
        if let name = rememberedNamespace(in: scope), configuredNamespaces.isEmpty || configuredNamespaces.contains(name) {
            return NamespaceDefault(name: name, source: .menuBar)
        }
        let inherited = kubeconfigNamespace(for: context)
        if let first = configuredNamespaces.first, !configuredNamespaces.contains(inherited.name) {
            return NamespaceDefault(name: first, source: .environment)
        }
        return inherited
    }

    func menuBarNamespace(for context: KubernetesContext, scope: DesktopContextKey,
                          selection: MenuBarNamespaceSelection? = nil) -> NamespaceDefault {
        if let name = rememberedNamespace(in: scope) {
            let source = selection?.scope == scope && selection?.namespace == name ? selection?.source : nil
            return NamespaceDefault(name: name, source: source ?? .menuBar)
        }
        return menuBarDefaultNamespace(for: context, scope: scope)
    }

    func menuBarDefaultNamespace(for context: KubernetesContext, scope: DesktopContextKey) -> NamespaceDefault {
        if let name = contextSettings?[scope]?.defaultNamespace {
            return NamespaceDefault(name: name, source: .environment)
        }
        return kubeconfigNamespace(for: context)
    }

    private func kubeconfigNamespace(for context: KubernetesContext) -> NamespaceDefault {
        if let name = context.context.namespace, !name.isEmpty {
            return NamespaceDefault(name: name, source: .kubeconfig)
        }
        return NamespaceDefault(name: "default", source: .fallback)
    }

    var awsSettings: AWSPreferences {
        get { awsIntegration ?? AWSPreferences(executable: awsExecutable, defaultProfile: awsProfile) }
        set {
            awsIntegration = newValue
            awsProfile = nil
            awsExecutable = ""
        }
    }
}

extension Preferences {
    mutating func recordPreMigrationContextScopes() {
        guard preMigrationContextScopes == nil else { return }
        var scopes = Set((contextSettings ?? [:]).keys)
        scopes.formUnion((rememberedNamespaces ?? [:]).keys)
        scopes.formUnion((namespaceAliases ?? []).map(\.scope))
        if let selectedContextScope { scopes.insert(selectedContextScope) }
        preMigrationContextScopes = scopes.filter { $0.preferenceTarget != nil && $0.definitionSources != nil }
    }

    mutating func migrateWorkspaceData(using migration: LegacyContextMigration) -> Bool {
        guard migration.hasRecordedScopes else { return false }
        var changed = false
        if var aws = awsIntegration, aws.migrateContexts(using: migration) {
            awsIntegration = aws
            changed = true
        }
        if var presets = forwardPresets {
            var updated = false
            for index in presets.indices {
                if let scope = migration.destination(for: presets[index].scope) {
                    presets[index].scope = scope
                    updated = true
                }
            }
            if updated {
                forwardPresets = presets
                changed = true
            }
        }
        if var columns = resourceColumns {
            let candidates = columns.indices.compactMap { index in
                migration.destination(for: columns[index].scope).map { (scope: $0, index: index) }
            }
            var updated = false
            for (scope, layouts) in Dictionary(grouping: candidates, by: { $0.scope }) {
                let byResource = Dictionary(grouping: layouts.map(\.index), by: { columns[$0].resource })
                for (resource, indices) in byResource where indices.count == 1 {
                    if !columns.contains(where: { $0.scope == scope && $0.resource == resource }) {
                        columns[indices[0]].scope = scope
                        updated = true
                    }
                }
            }
            if updated {
                resourceColumns = columns
                changed = true
            }
        }
        return changed
    }

    mutating func migrateContextPreferences(from scan: KubeconfigScan) -> Bool {
        func matches(_ kubeconfig: String, candidate: KubeconfigScan.Candidate) -> Bool {
            let paths = KubeconfigScan.sourcePaths(kubeconfig)
            let included = Set(paths)
            // A legacy list must contain the winning definitions in the same merge order.
            return candidate.sources.isSubset(of: included) && scan.sources.filter(included.contains) == paths
        }

        var changed = false
        let legacyKeys = Set((contextSettings ?? [:]).keys).union((namespaceAliases ?? []).map(\.scope))
        for (name, candidate) in scan.candidates {
            let scope = candidate.preferenceScope
            if contextSettings?[scope] == nil {
                let compatible = legacyKeys.filter {
                    scope.matchesLegacyContext($0) && matches($0.kubeconfig, candidate: candidate)
                }
                let exact = compatible.filter { KubeconfigScan.sourcePaths($0.kubeconfig) == scan.sources }
                let legacy = exact.count == 1 ? exact.first : compatible.count == 1 ? compatible.first : nil
                if let legacy {
                    var settings = contextSettings ?? [:]
                    settings[scope] = settings.removeValue(forKey: legacy) ?? .init()
                    contextSettings = settings
                    namespaceAliases = namespaceAliases?.map { alias in
                        guard alias.scope == legacy else { return alias }
                        return .init(scope: scope, namespace: alias.namespace, displayName: alias.displayName)
                    }
                    changed = true
                }
            }
            if let aliasSource = legacyContextAliasKubeconfig, matches(aliasSource, candidate: candidate),
               let alias = menuBar?.environmentNames.removeValue(forKey: name) {
                var settings = contextSettings ?? [:]
                var scoped = settings[scope] ?? .init()
                if scoped.displayName == nil { scoped.displayName = alias }
                settings[scope] = scoped
                contextSettings = settings
                changed = true
            }
            if let selectionSource = legacyNamespaceKubeconfig, matches(selectionSource, candidate: candidate) {
                if let namespace = namespaces.removeValue(forKey: name) {
                    if rememberedNamespaces?[scope] == nil { rememberNamespace(namespace, in: scope) }
                    changed = true
                }
                if contextName == name, selectedContextScope == nil {
                    selectedContextScope = scope
                    changed = true
                }
            }
        }
        return changed
    }
}

struct NamespaceDefault {
    let name: String
    let source: NamespaceSource
}

struct MenuBarNamespaceSelection {
    let scope: DesktopContextKey
    let namespace: String
    let source: NamespaceSource
}

enum NamespaceSource {
    case environment, menuBar, kubeconfig, fallback
    case manual, windowHistory, fromMenuBar, fromWorkspace, resourceNavigation

    var title: String {
        switch self {
        case .environment: studioText("环境默认值")
        case .menuBar: studioText("上次选择 · 菜单栏")
        case .kubeconfig: studioText("kubeconfig 默认值")
        case .fallback: studioText("内置默认值")
        case .manual: studioText("手动选择")
        case .windowHistory: studioText("上次选择 · 此窗口")
        case .fromMenuBar: studioText("来自菜单栏")
        case .fromWorkspace: studioText("来自工作台")
        case .resourceNavigation: studioText("资源导航")
        }
    }

    var menuTitle: String { studioText("当前来源：\(title)") }
    var helpLine: String { studioText("来源：\(title)") }
}

struct NamespacePresentation {
    let name: String
    let alias: String?
    let source: NamespaceSource?

    var title: String {
        guard let alias, alias != name else { return name }
        return "\(alias) (\(name))"
    }

    var help: String {
        source.map { "\(title)\n\($0.helpLine)" } ?? title
    }

    var menuName: String { studioText("真实名称：\(name)") }

    static func resetTitle(target: String?) -> String {
        guard let target else { return studioText("使用环境默认值") }
        return studioText("使用环境默认值 · \(target)")
    }
}

struct TerminalEnvironment: Codable, Equatable, Sendable {
    let assignments: [String]
    let unset: [String]
    let executableDirectory: String?

    init(_ overrides: CommandEnvironmentOverrides) {
        assignments = overrides.assignments
        unset = overrides.unset
        executableDirectory = overrides.executableDirectory
    }
}

struct Toolchain: Sendable {
    let searchPath: [String]
    let kubeconfig: String?
    let kubectl: String?
    let docker: String?
    let k9s: String?
    let helm: String?
    let environment: [String: String]

    init(preferences: Preferences, files: EnvironmentFiles = .applicationSupport) {
        let inherited = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let overrides = [preferences.kubectlExecutable]
            .filter { !$0.trimmed.isEmpty }
            .map { URL(fileURLWithPath: Self.expand($0)).deletingLastPathComponent().path }
        searchPath = Self.executableDirectories(path: inherited["PATH"], home: home, overrides: overrides)
        let configured = Self.kubeconfigPaths(preferences.kubeconfig)
        if configured.isEmpty {
            let originalPaths = inherited["KUBECONFIG"]?.split(separator: ":").map(String.init)
                .filter { !$0.hasPrefix(files.kubeDirectory.path + "/") && !KubeconfigSnapshotStore.isManagedPath($0) } ?? []
            kubeconfig = originalPaths.isEmpty ? nil : originalPaths.joined(separator: ":")
        } else {
            kubeconfig = configured.map(Self.expand).joined(separator: ":")
        }
        kubectl = Self.find("kubectl", override: preferences.kubectlExecutable, in: searchPath)
        docker = Self.find("docker", in: searchPath)
        k9s = Self.find("k9s", in: searchPath)
        helm = Self.find("helm", in: searchPath)
        var environment = inherited
        environment["PATH"] = searchPath.joined(separator: ":")
        environment["KUBECONFIG"] = kubeconfig
        self.environment = environment
    }

    static func expand(_ path: String) -> String {
        (path.trimmed as NSString).expandingTildeInPath
    }

    static func executableDirectories(path: String?, home: String, overrides: [String] = []) -> [String] {
        let defaults = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin",
                        "/usr/sbin", "/sbin", "\(home)/.local/bin", "\(home)/bin"]
        let inherited = (path ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        return (overrides + inherited + defaults).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    static func kubeconfigPaths(_ text: String) -> [String] {
        text.split { $0 == ":" || $0.isNewline }
            .map { String($0).trimmed }
            .filter { !$0.isEmpty }
    }

    static func find(_ executable: String, override: String = "", in directories: [String]) -> String? {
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

    func claimAutomaticQuickStart(defaults: UserDefaults = .standard) -> Bool {
        let key = "desktop.quickStartSeen"
        guard !defaults.bool(forKey: key) else { return false }
        // WorkbenchModel writes environment.json even on a fresh launch. Check before creating it.
        let hasUsedApp = FileManager.default.fileExists(atPath: settings.path)
        defaults.set(true, forKey: key)
        return !hasUsedApp
    }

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
        guard FileManager.default.fileExists(atPath: settings.path) else {
            var preferences = Preferences()
            preferences.awsSettings = AWSPreferences(enabled: false)
            return preferences
        }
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
        [[ ${LEODECK_MANAGED_TERMINAL:-} != 1 ]] || return 0
        [[ -r "$config" ]] || return 0
        local settings="$(<"$config")"
        local value entry name index
        if value="$(/usr/bin/plutil -extract kubectlExecutable raw -expect string -o - - 2>/dev/null <<< "$settings")" && [[ -n "$value" ]]; then
            value="${value/#\~/$HOME}"
            [[ -x "$value" ]] && export PATH="${value:h}:$PATH"
        fi
        value="$(/usr/bin/plutil -extract terminalKubeconfig raw -expect string -o - - 2>/dev/null <<< "$settings")" || return 0
        # A missing namespace overlay would silently select the base config's namespace.
        [[ -n "$value" ]] || return 0
        for entry in "${(@s.:.)value}"; do
            [[ -f "$entry" && -r "$entry" ]] || return 0
        done
        export KUBECONFIG="$value"
        /usr/bin/plutil -type terminalEnvironment -expect dictionary - 2>/dev/null <<< "$settings" >/dev/null || return 0
        if value="$(/usr/bin/plutil -extract terminalEnvironment.executableDirectory raw -expect string -o - - 2>/dev/null <<< "$settings")" && [[ -d "$value" ]]; then
            export PATH="$value:$PATH"
        fi
        for (( index = 0; ; index++ )); do
            name="$(/usr/bin/plutil -extract "terminalEnvironment.unset.$index" raw -expect string -o - - 2>/dev/null <<< "$settings")" || break
            [[ "$name" =~ '^[A-Z_][A-Z0-9_]*$' ]] && unset -- "$name"
        done
        for (( index = 0; ; index++ )); do
            entry="$(/usr/bin/plutil -extract "terminalEnvironment.assignments.$index" raw -expect string -o - - 2>/dev/null <<< "$settings")" || break
            name="${entry%%=*}"
            [[ "$entry" == *=* && "$name" =~ '^[A-Z_][A-Z0-9_]*$' ]] && export -- "$entry"
        done
        return 0
    }
    """# + "\n"
}
