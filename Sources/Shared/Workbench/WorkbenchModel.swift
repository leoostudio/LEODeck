import AppKit
import Foundation
import SwiftUI

enum Query: String, Codable, CaseIterable, Identifiable, Sendable {
    case identity, pods, deployments, services, ingress, autoscalers, claims
    case nodes, podMetrics, nodeMetrics, events, warnings, containers, ports

    var id: Self { self }

    var title: String {
        switch self {
        case .identity: studioText("AWS 当前身份")
        case .pods: "Pods"
        case .deployments: "Deployments"
        case .services: "Services"
        case .ingress: "Ingress"
        case .autoscalers: "HPA"
        case .claims: "PVC"
        case .nodes: studioText("节点状态")
        case .podMetrics: studioText("Pod CPU / 内存")
        case .nodeMetrics: studioText("节点 CPU / 内存")
        case .events: studioText("最近事件")
        case .warnings: studioText("告警事件")
        case .containers: studioText("运行中的容器")
        case .ports: studioText("本机监听端口")
        }
    }

    var icon: String {
        switch self {
        case .identity: "person.text.rectangle"
        case .pods: "shippingbox"
        case .deployments: "square.stack.3d.up"
        case .services: "point.3.connected.trianglepath.dotted"
        case .ingress: "arrow.triangle.branch"
        case .autoscalers: "arrow.up.and.down"
        case .claims: "internaldrive"
        case .nodes: "server.rack"
        case .podMetrics, .nodeMetrics: "chart.bar.xaxis"
        case .events: "clock.arrow.circlepath"
        case .warnings: "exclamationmark.triangle"
        case .containers: "square.stack"
        case .ports: "network"
        }
    }

    var clusterScoped: Bool { self == .nodes || self == .nodeMetrics }

    var kubernetesArguments: [String]? {
        switch self {
        case .pods: ["get", "pods", "-o", "json"]
        case .deployments: ["get", "deployments", "-o", "json"]
        case .services: ["get", "services", "-o", "json"]
        case .ingress: ["get", "ingress", "-o", "json"]
        case .autoscalers: ["get", "hpa", "-o", "json"]
        case .claims: ["get", "pvc", "-o", "json"]
        case .nodes: ["get", "nodes", "-o", "json"]
        case .podMetrics: ["top", "pods"]
        case .nodeMetrics: ["top", "nodes"]
        case .events: ["get", "events", "-o", "json"]
        case .warnings: ["get", "events", "--field-selector=type=Warning", "-o", "json"]
        default: nil
        }
    }
}

enum KubernetesResourceKind: String, Hashable {
    case pod, deployment, service, configMap = "configmap", secret
    case statefulSet = "statefulset", daemonSet = "daemonset", replicaSet = "replicaset"

    var title: String {
        switch self {
        case .pod: "Pod"
        case .deployment: "Deployment"
        case .service: "Service"
        case .configMap: "ConfigMap"
        case .secret: "Secret"
        case .statefulSet: "StatefulSet"
        case .daemonSet: "DaemonSet"
        case .replicaSet: "ReplicaSet"
        }
    }

    func matches(_ spelling: String) -> Bool {
        if spelling == rawValue || spelling == rawValue + "s" { return true }
        switch self {
        case .pod: return spelling == "po"
        case .deployment: return spelling == "deploy"
        case .service: return spelling == "svc"
        case .configMap: return spelling == "cm"
        case .statefulSet: return spelling == "sts"
        case .daemonSet: return spelling == "ds"
        case .replicaSet: return spelling == "rs"
        case .secret: return false
        }
    }

    static func validNamespace(_ value: String) -> Bool {
        value.count <= 63 && value.range(of: #"\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z"#,
                                         options: .regularExpression) != nil
    }

    static func validName(_ value: String) -> Bool {
        value.count <= 253 && value.range(of: #"\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\z"#, options: .regularExpression) != nil
    }
}

struct KubernetesResource: Hashable {
    let kind: KubernetesResourceKind
    let name: String

    var argument: String { "\(kind.rawValue)/\(name)" }
}

struct KubernetesLookupScope: Hashable {
    let connection: KubernetesConnection
    let namespace: String

    var context: KubernetesContext { connection.context }
}

struct MenuDesktopLogSelection {
    let scope: KubernetesLookupScope
    let target: KubernetesResource
    let container: String
    let previous: Bool
    var range: PodLogRange? = nil
    var uid: String? = nil
}

private struct KubernetesLookupError: LocalizedError {
    var errorDescription: String? { studioText("资源列表读取失败。请检查集群连接和权限，或手动输入名称。") }
}

enum CommandPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case describePod, logs, previousLogs, shell, forward, k9s, login
    case rolloutStatus, rolloutHistory, restart, rollback, scale

    var id: Self { self }

    var title: String {
        switch self {
        case .describePod: studioText("Pod 详情")
        case .logs: studioText("跟踪日志")
        case .previousLogs: studioText("上次容器日志")
        case .shell: studioText("进入 Pod")
        case .forward: studioText("端口转发")
        case .k9s: studioText("打开 K9s")
        case .login: studioText("AWS SSO 登录")
        case .rolloutStatus: studioText("发布状态")
        case .rolloutHistory: studioText("发布历史")
        case .restart: studioText("滚动重启")
        case .rollback: studioText("回滚到指定版本")
        case .scale: studioText("调整副本数")
        }
    }

    var icon: String {
        switch self {
        case .describePod: "list.bullet.rectangle"
        case .logs: "text.alignleft"
        case .previousLogs: "clock.arrow.circlepath"
        case .shell: "terminal"
        case .forward: "arrow.left.arrow.right"
        case .k9s: "rectangle.3.group"
        case .login: "key"
        case .rolloutStatus: "checkmark.circle"
        case .rolloutHistory: "list.bullet"
        case .restart: "arrow.clockwise"
        case .rollback: "arrow.uturn.backward"
        case .scale: "arrow.up.and.down"
        }
    }

    var runsInApp: Bool { showsLogs || [.describePod, .rolloutStatus, .rolloutHistory].contains(self) }
    var showsLogs: Bool { self == .logs || self == .previousLogs }
    var acceptsContainer: Bool { [.logs, .previousLogs, .shell].contains(self) }
    var changesResource: Bool { [.restart, .rollback, .scale].contains(self) }

    var resourceKinds: [KubernetesResourceKind] {
        switch self {
        case .describePod, .previousLogs: [.pod]
        case .logs, .shell: [.pod, .deployment, .statefulSet, .daemonSet]
        case .forward: [.pod, .service, .deployment, .statefulSet, .daemonSet]
        case .rolloutStatus, .rolloutHistory, .restart, .rollback: [.deployment, .statefulSet, .daemonSet]
        case .scale: [.deployment, .statefulSet, .replicaSet]
        case .k9s, .login: []
        }
    }

    func target(for input: String, defaultKind: KubernetesResourceKind? = nil) -> KubernetesResource? {
        let parts = input.trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, KubernetesResourceKind.validName(name) else { return nil }
        let kind: KubernetesResourceKind?
        switch parts.count {
        case 1: kind = defaultKind ?? resourceKinds.first
        case 2: kind = resourceKinds.first { $0.matches(parts[0]) }
        default: return nil
        }
        guard let kind, resourceKinds.contains(kind) else { return nil }
        return KubernetesResource(kind: kind, name: name)
    }

    var numberPrompt: String? {
        switch self {
        case .forward: studioText("本机端口:目标端口")
        case .rollback: studioText("目标 Revision")
        case .scale: studioText("目标副本数")
        default: nil
        }
    }

    func kubectlArguments(resource: String, container: String, number: String) -> [String]? {
        guard let resource = target(for: resource) else { return nil }
        let target = resource.argument

        let container = container.trimmed
        var containerFlag: [String] = []
        if acceptsContainer, !container.isEmpty {
            guard KubernetesResourceKind.validName(container) else { return nil }
            containerFlag = ["--container", container]
        }
        let number = number.trimmed
        switch self {
        case .describePod: return ["describe", target]
        case .logs: return ["logs", target, "--follow", "--tail=150", "--timestamps"] + containerFlag
        case .previousLogs: return ["logs", target, "--previous", "--tail=150", "--timestamps"] + containerFlag
        case .shell: return ["exec", "-it", target] + containerFlag + ["--", "/bin/sh"]
        case .forward:
            let inputs = number.split(separator: ":", omittingEmptySubsequences: false)
            guard inputs.count == 2 else { return nil }
            let remote = String(inputs[1]).trimmed
            let names = KubernetesResourceKind.validNamespace(remote) ? [remote] : []
            guard let ports = ForwardPorts(local: String(inputs[0]), remote: remote, namedPorts: names) else { return nil }
            return ["port-forward", target, ports.argument]
        case .rolloutStatus: return ["rollout", "status", target, "--watch=false"]
        case .rolloutHistory: return ["rollout", "history", target]
        case .restart: return ["rollout", "restart", target]
        case .rollback:
            guard let revision = Self.integer(number), revision > 0 else { return nil }
            return ["rollout", "undo", target, "--to-revision=\(revision)"]
        case .scale:
            guard let replicas = Self.integer(number), replicas <= Int32.max else { return nil }
            return ["scale", target, "--replicas=\(replicas)"]
        case .k9s, .login: return nil
        }
    }

    private static func integer(_ value: String) -> Int? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }
}

struct QueryOutput {
    let id = UUID()
    let title: String
    let scope: String
    let environment: KubernetesLookupScope?
    let query: Query?
    var preset: CommandPreset? = nil
    let command: Command
    var elapsed: TimeInterval?
    var result: CommandResult?
    var presentation: RenderedCommandResult?
    var error: String?

    var finished: Bool { result != nil || error != nil }
}

enum WorkbenchPage: String, CaseIterable, Identifiable {
    case health, alerts, commands, environment

    var id: Self { self }

    var title: String {
        switch self {
        case .health: studioText("健康")
        case .alerts: studioText("告警")
        case .environment: studioText("环境")
        case .commands: studioText("命令")
        }
    }

    var symbol: String {
        switch self {
        case .health: "waveform.path.ecg"
        case .alerts: "bell"
        case .environment: "slider.horizontal.3"
        case .commands: "terminal"
        }
    }
}

@MainActor
final class WorkbenchModel: ObservableObject {
    @Published private(set) var preferences = Preferences() {
        didSet { discardStaleAWSIdentity() }
    }
    @Published private(set) var menuBarNamespaceSelection: MenuBarNamespaceSelection?
    @Published private(set) var tools = Toolchain(preferences: Preferences()) {
        didSet { discardStaleAWSIdentity() }
    }
    @Published private(set) var profiles: [String] = []
    @Published private(set) var loadingAWSProfiles = false
    @Published private(set) var awsProfilesIssue: String?
    @Published private(set) var config = KubernetesConfig.empty {
        didSet { discardStaleAWSIdentity() }
    }
    @Published private(set) var namespaces: [String] = []
    @Published private(set) var refreshing = false
    @Published private(set) var loadingNamespaces = false
    @Published private(set) var kubeconfigIssue: String?
    @Published private(set) var pendingKubeconfigTrust: [KubeconfigTrustRequest] = []
    @Published private(set) var namespaceIssue: String?
    @Published private(set) var namespaceDiagnosis: CommandHistory.Diagnosis?
    @Published private(set) var storageIssue: String?
    @Published private(set) var output: QueryOutput?
    @Published private(set) var page = WorkbenchPage.health
    @Published private(set) var panelVisible = false
    @Published private(set) var resultsExpanded = false
    @Published private(set) var terminalIssue: String?

    let files: EnvironmentFiles
    let snapshotStore: DesktopSnapshotStore
    private let searchHistoryDefaults: UserDefaults
    private var discoveryID = UUID()
    private var namespaceRequestID = UUID()
    private var awsProfilesRequestID = UUID()
    private var settingsReadable = true
    private var outputTask: Task<Void, Never>?
    private var kubeconfigSnapshots: KubeconfigSnapshotStore?
    private var terminalKubeconfigSnapshots: KubeconfigSnapshotStore?
    private var activeKubeconfigTargets: [String: (url: URL, policyTarget: String)] = [:]
    private var discoveredKubeconfigTargets: [String: String] = [:]

    let health: HealthMonitor
    let batchLogArchive: BatchLogArchive

    init(files: EnvironmentFiles = .applicationSupport, searchHistoryDefaults: UserDefaults = .standard) {
        self.files = files
        self.searchHistoryDefaults = searchHistoryDefaults
        snapshotStore = DesktopSnapshotStore(directory: files.directory)
        health = HealthMonitor(directory: files.directory)
        batchLogArchive = BatchLogArchive(directory: files.directory)
        do {
            preferences = try files.load()
            preferences.recordPreMigrationContextScopes()
            if preferences.awsIntegration == nil, preferences.awsProfile != nil || !preferences.awsExecutable.isEmpty {
                preferences.awsSettings = preferences.awsSettings
            }
            tools = Toolchain(preferences: preferences, files: files)
            if preferences.legacyNamespaceKubeconfig == nil,
               !preferences.namespaces.isEmpty || (preferences.contextName != nil && preferences.selectedContextScope == nil) {
                preferences.legacyNamespaceKubeconfig = tools.kubeconfig ?? EnvironmentFiles.defaultKubeconfig
            }
            if preferences.legacyContextAliasKubeconfig == nil, preferences.menuBar?.environmentNames.isEmpty == false {
                preferences.legacyContextAliasKubeconfig = tools.kubeconfig ?? EnvironmentFiles.defaultKubeconfig
            }
            // Restore shell synchronization only after the current configuration passes discovery and trust checks.
            preferences.terminalKubeconfig = nil
            preferences.terminalEnvironment = nil
            try files.save(preferences)
        } catch {
            storageIssue = error.localizedDescription
            settingsReadable = (try? files.load()) != nil
        }
    }

    var contexts: [KubernetesContext] {
        (config.contexts ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var activeContext: KubernetesContext? {
        config.selectedContext(for: preferences, kubeconfig: tools.kubeconfig)
    }

    var activeNamespace: String? { activeMenuBarNamespace?.name }

    var activeMenuBarNamespace: NamespaceDefault? {
        activeContext.map { preferences.menuBarNamespace(for: $0, scope: contextScope(for: $0), selection: menuBarNamespaceSelection) }
    }

    var menuBarDefaultNamespace: String? {
        activeContext.map { preferences.menuBarDefaultNamespace(for: $0, scope: contextScope(for: $0)).name }
    }

    var menuBarNamespacePresentation: NamespacePresentation? {
        guard let context = activeContext, let current = activeMenuBarNamespace else { return nil }
        return NamespacePresentation(name: current.name, alias: preferences.namespaceAlias(for: current.name, in: contextScope(for: context)),
                                     source: current.source)
    }

    var menuBarSettings: MenuBarSettings { preferences.menuBar ?? MenuBarSettings() }
    var theme: WorkbenchTheme { preferences.theme ?? .dark }
    var quickActions: QuickActionLayout { preferences.quickActions ?? .standard }
    var podLogColor: PodLogColorMode { preferences.podLogColor ?? .level }
    var desktopSearchShortcut: DesktopSearchShortcut { preferences.desktopSearchShortcut ?? .doubleShift }

    @discardableResult
    func setDesktopSearchShortcut(_ shortcut: DesktopSearchShortcut) -> Bool {
        var next = preferences
        next.desktopSearchShortcut = shortcut
        return persist(next)
    }

    func saveQuickActions(_ layout: QuickActionLayout) -> Bool {
        var next = preferences
        var saved = layout
        let favorites = Set(next.favorites.map(\.id))
        for index in saved.groups.indices {
            saved.groups[index].items.removeAll {
                if case .favorite(let id) = $0.action { return !favorites.contains(id) }
                return false
            }
        }
        next.quickActions = saved
        return persist(next)
    }

    func setPodLogColor(_ mode: PodLogColorMode) {
        var next = preferences
        next.podLogColor = mode
        persist(next)
    }
    var terminalPreference: TerminalPreference { preferences.terminal ?? .automatic }
    var iTermURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2") }

    var menuBarPresentation: MenuBarPresentation {
        MenuBarPresentation(preferences: preferences, config: config, kubeconfig: tools.kubeconfig,
                            selection: menuBarNamespaceSelection)
    }

    private var awsIntegration: AWSIntegration { AWSIntegration(preferences: preferences.awsSettings, tools: tools) }
    var awsExecutable: String? { awsIntegration.executable }
    var activeAWSAuthentication: AWSContextAuthentication? { activeContext.flatMap(awsAuthentication) }

    func awsAuthentication(for context: KubernetesContext) -> AWSContextAuthentication? {
        AWSIntegration.authentication(for: context, config: config, preferences: preferences.awsSettings, inherited: tools.environment)
    }

    func awsContextSettings(for context: KubernetesContext) -> AWSPreferences.ContextSettings {
        preferences.awsSettings.settings(in: contextScope(for: context))
    }

    func awsLoginCommand(for context: KubernetesContext?) -> String? {
        guard preferences.awsSettings.isEnabled else { return nil }
        return awsIntegration.loginShellCommand(for: context.flatMap(awsAuthentication))
    }

    var namespaceChoices: [String] {
        guard let context = activeContext else { return [] }
        let scope = contextScope(for: context)
        // Users with namespace-only access may not be allowed to list namespaces.
        return preferences.configuredNamespaces(in: scope)
            .union(preferences.styledNamespaceNames(in: scope))
            .union(namespaceDisplayNames(in: scope).keys)
            .union(namespaces)
            .union([activeNamespace, context.context.namespace, "default"].compactMap { $0 })
            .filter(KubernetesResourceKind.validNamespace)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }


    func navigate(to destination: WorkbenchPage) {
        dismissOutput()
        terminalIssue = nil
        if page != destination { page = destination }
    }

    func setPanelVisible(_ visible: Bool) {
        if panelVisible != visible { panelVisible = visible }
    }

    func toggleResultsSize() { resultsExpanded.toggle() }

    func setTheme(_ theme: WorkbenchTheme) {
        var next = preferences
        next.theme = theme
        persist(next)
    }

    func selectTerminal(_ selection: TerminalPreference) {
        var next = preferences
        next.terminal = selection
        persist(next)
    }

    func refresh() async {
        let request = UUID()
        discoveryID = request
        refreshing = true
        let previousConnection = activeContext.flatMap(connection)
        let toolchain = Toolchain(preferences: preferences, files: files)
        if toolchain.kubeconfig != tools.kubeconfig || toolchain.kubectl != tools.kubectl {
            clearKubeconfigDiscovery()
            updateManagedTerminal()
        }
        tools = toolchain
        defer { if discoveryID == request { refreshing = false } }
        guard let executable = toolchain.kubectl else {
            clearKubeconfigDiscovery()
            kubeconfigIssue = studioText("找不到 kubectl。可以在设置里指定路径。")
            updateManagedTerminal()
            return
        }
        var snapshotMigrationIssue: String?
        do {
            let scan = try await KubeconfigScan.load(using: toolchain, executable: executable)
            guard !Task.isCancelled, discoveryID == request,
                  tools.kubeconfig == toolchain.kubeconfig, tools.kubectl == executable else { return }
            let migration = LegacyContextMigration(scan: scan, recordedScopes: preferences.preMigrationContextScopes ?? [])
            if migration.hasRecordedScopes {
                do { try await snapshotStore.migrateScopes(using: migration) }
                catch { snapshotMigrationIssue = error.localizedDescription }
                guard !Task.isCancelled, discoveryID == request else { return }
            }
            let trusted = preferences.trustedKubeconfigDefinitions ?? []
            let pending = scan.candidates.values.compactMap(\.trust).filter { !trusted.contains($0.id) }
            let eligible = scan.candidates.filter { _, candidate in candidate.trust.map { trusted.contains($0.id) } ?? true }
            var targets: [String: (url: URL, policyTarget: String)] = [:]
            if !eligible.isEmpty {
                let store = try kubeconfigSnapshots ?? KubeconfigSnapshotStore()
                kubeconfigSnapshots = store
                for (name, candidate) in eligible {
                    targets[name] = (url: try store.url(for: candidate.contents), policyTarget: candidate.policyTarget)
                }
            }
            activeKubeconfigTargets = targets
            discoveredKubeconfigTargets = scan.candidates.mapValues(\.policyTarget)
            pendingKubeconfigTrust = pending.sorted { $0.context.localizedStandardCompare($1.context) == .orderedAscending }
            var migrated = preferences
            let contextChanged = migrated.migrateContextPreferences(from: scan)
            let workspaceChanged = migrated.migrateWorkspaceData(using: migration)
            if contextChanged || workspaceChanged { persist(migrated) }
            if migration.hasRecordedScopes, let data = searchHistoryDefaults.data(forKey: DesktopResourceSearchHistory.storageKey),
               let updated = DesktopResourceSearchHistory.dataByMigrating(data, using: migration) {
                searchHistoryDefaults.set(updated, forKey: DesktopResourceSearchHistory.storageKey)
            }
            config = scan.config
            batchLogArchive.updateConnections(contexts.compactMap(connection(for:)))
            kubeconfigIssue = scan.candidates.isEmpty
                ? KubeconfigScan.sourceIssue(using: toolchain) ?? studioText("kubeconfig 中没有可用的 Context。")
                : nil
            if let selection = menuBarNamespaceSelection, selection.scope != activeContext.map(contextScope(for:)) {
                menuBarNamespaceSelection = nil
            }
            if activeContext.flatMap(connection) != previousConnection { resetNamespaces() }
        } catch {
            guard !Task.isCancelled, discoveryID == request else { return }
            clearKubeconfigDiscovery()
            kubeconfigIssue = KubeconfigScan.sourceIssue(using: toolchain) ?? studioText("无法读取 kubeconfig。")
        }
        updateManagedTerminal()
        if let snapshotMigrationIssue { storageIssue = snapshotMigrationIssue }
    }

    func approveKubeconfigTrust(_ request: KubeconfigTrustRequest) async {
        guard !refreshing, pendingKubeconfigTrust.contains(request) else { return }
        var next = preferences
        next.trustedKubeconfigDefinitions = (next.trustedKubeconfigDefinitions ?? []).union([request.id])
        if persist(next) { await refresh() }
    }

    func kubeconfigTrustRequest(for context: String?) -> KubeconfigTrustRequest? {
        pendingKubeconfigTrust.first { $0.context == context }
    }

    func removeKubeconfigSnapshots() {
        batchLogArchive.stop()
        kubeconfigSnapshots?.removeSnapshots()
        terminalKubeconfigSnapshots?.removeSnapshots()
    }

    private func clearKubeconfigDiscovery() {
        activeKubeconfigTargets = [:]
        discoveredKubeconfigTargets = [:]
        pendingKubeconfigTrust = []
        config = .empty
        batchLogArchive.updateConnections([])
        resetNamespaces()
    }

    private func updateManagedTerminal() {
        guard settingsReadable else { return }
        var next: Preferences
        do {
            next = try withTerminalSelection(preferences, tools: tools, config: config)
        } catch {
            next = preferences
            next.terminalKubeconfig = nil
            next.terminalEnvironment = nil
        }
        if next.terminalKubeconfig != preferences.terminalKubeconfig || next.terminalEnvironment != preferences.terminalEnvironment {
            persist(next)
        }
    }

    func refreshAWSProfiles() async {
        let request = UUID()
        awsProfilesRequestID = request
        awsProfilesIssue = nil
        guard preferences.awsSettings.isEnabled, let command = awsIntegration.profilesCommand else {
            profiles = []
            loadingAWSProfiles = false
            return
        }
        loadingAWSProfiles = true
        let result = try? await CommandRunner.runInMemory(command)
        guard awsProfilesRequestID == request else { return }
        loadingAWSProfiles = false
        guard !Task.isCancelled else { return }
        guard let result, result.succeeded, !result.truncated else {
            profiles = []
            awsProfilesIssue = studioText("无法读取 AWS Profile。请检查 AWS CLI 和本机配置。")
            return
        }
        let names = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        profiles = Array(Set(names)).sorted()
    }

    @discardableResult
    func saveAWSIntegration(executable: String, defaultProfile: String,
                            contextChanges: [DesktopContextKey: AWSPreferences.ContextSettings] = [:]) -> Bool {
        var settings = preferences.awsSettings
        settings.executable = executable.trimmed
        settings.defaultProfile = defaultProfile.trimmed.isEmpty ? nil : defaultProfile.trimmed
        let currentKeys = Set(config.preferenceScopes.values)
        guard contextChanges.keys.allSatisfy(currentKeys.contains) else { return false }
        for (key, value) in contextChanges {
            settings.configure(value, in: key)
        }
        return persistAWSSettings(settings)
    }

    @discardableResult
    func setAWSIntegrationEnabled(_ enabled: Bool) -> Bool {
        var settings = preferences.awsSettings
        guard settings.isEnabled != enabled else { return true }
        settings.enabled = enabled
        return persistAWSSettings(settings)
    }

    @discardableResult
    func saveAWSContextSettings(_ settings: AWSPreferences.ContextSettings, for context: KubernetesContext) -> Bool {
        guard contexts.contains(context), let scope = config.preferenceScopes[context.name] else { return false }
        var aws = preferences.awsSettings
        aws.configure(settings, in: scope)
        return persistAWSSettings(aws)
    }

    func selectAWSProfile(_ selection: AWSPreferences.ProfileSelection, for context: KubernetesContext) {
        guard let authentication = awsAuthentication(for: context), authentication.pinnedProfile == nil else { return }
        var settings = awsContextSettings(for: context)
        settings.profile = selection
        saveAWSContextSettings(settings, for: context)
    }

    private func persistAWSSettings(_ settings: AWSPreferences) -> Bool {
        let previous = preferences.awsSettings
        let previousConnection = activeContext.flatMap(connection)
        var next = preferences
        next.awsSettings = settings
        guard persistWithTerminalSelection(next) else { return false }
        if previous.executable != settings.executable || previous.isEnabled != settings.isEnabled {
            awsProfilesRequestID = UUID()
            loadingAWSProfiles = false
            profiles = []
            awsProfilesIssue = nil
        }
        batchLogArchive.updateConnections(contexts.compactMap(connection(for:)))
        if activeContext.flatMap(connection) != previousConnection { resetNamespaces() }
        return true
    }

    func selectContext(_ context: KubernetesContext?) {
        let previousScope = activeContext.map(contextScope(for:))
        var next = preferences
        next.contextName = context?.name
        next.selectedContextScope = context.map(contextScope(for:))
        if persistWithTerminalSelection(next) {
            if previousScope != activeContext.map(contextScope(for:)) { menuBarNamespaceSelection = nil }
            resetNamespaces()
        }
    }

    func selectNamespace(_ namespace: String?) {
        guard let context = activeContext, namespace.map(KubernetesResourceKind.validNamespace) ?? true else { return }
        let scope = contextScope(for: context)
        var next = preferences
        next.rememberNamespace(namespace, in: scope)
        if persistWithTerminalSelection(next) {
            menuBarNamespaceSelection = namespace.map {
                MenuBarNamespaceSelection(scope: scope, namespace: $0, source: .manual)
            }
        }
    }

    @discardableResult
    func selectDesktopScope(context: KubernetesContext, namespace: String?) -> Bool {
        let scope = contextScope(for: context)
        var next = preferences
        next.contextName = context.name
        next.selectedContextScope = scope
        if let namespace { next.rememberNamespace(namespace, in: scope) }
        let changedContext = activeContext.map(contextScope(for:)) != scope
        if next.selectedContextScope != preferences.selectedContextScope || next.rememberedNamespaces != preferences.rememberedNamespaces {
            guard persistWithTerminalSelection(next) else { return false }
        }
        if let namespace {
            menuBarNamespaceSelection = MenuBarNamespaceSelection(scope: scope, namespace: namespace, source: .fromWorkspace)
        } else if changedContext {
            menuBarNamespaceSelection = nil
        }
        if changedContext { resetNamespaces() }
        return true
    }

    func showMenuBarField(_ field: MenuBarField, _ isVisible: Bool) {
        var settings = menuBarSettings
        if isVisible {
            settings.fields.insert(field)
        } else {
            settings.fields.remove(field)
        }
        var next = preferences
        next.menuBar = settings
        persist(next)
    }

    func contextScope(for context: KubernetesContext) -> DesktopContextKey {
        config.preferenceScope(for: context, kubeconfig: tools.kubeconfig)
    }

    func contextAlias(for context: KubernetesContext) -> String? {
        preferences.contextAlias(for: contextScope(for: context))
    }

    func operationPolicy(for connection: KubernetesConnection) -> ResourceOperationPolicy {
        preferences.contextSettings?[connection.environmentScope]?.operationPolicy ?? .init()
    }

    func saveContextSettings(displayName: String?, readOnly: Bool?, appearance: DesktopScopeAppearance? = nil,
                             operationPolicy: ResourceOperationPolicy? = nil,
                             defaultNamespace: DesktopDefaultNamespaceUpdate = .unchanged,
                             namespaceGrouping: DesktopNamespaceGrouping? = nil,
                             namespaceChanges: [String: DesktopNamespaceSettingsChange] = [:],
                             for scope: DesktopContextKey) -> Bool {
        guard contexts.contains(where: { contextScope(for: $0) == scope }),
              namespaceChanges.keys.allSatisfy(KubernetesResourceKind.validNamespace) else { return false }
        var next = preferences
        var settings = next.contextSettings ?? [:]
        var scoped = settings[scope] ?? DesktopContextSettings()
        if let displayName { scoped.displayName = displayName.trimmed }
        if let operationPolicy { scoped.operationPolicy = operationPolicy }
        if let appearance { scoped.appearance = appearance.isEmpty ? nil : appearance }
        if let readOnly {
            scoped.readOnly = readOnly
            if let policyTarget = discoveredKubeconfigTargets[scope.context] {
                var policies = next.kubeconfigReadOnlyTargets ?? [:]
                policies[policyTarget] = readOnly
                next.kubeconfigReadOnlyTargets = policies
            }
        }
        if case .set(let name) = defaultNamespace {
            guard name.map(KubernetesResourceKind.validNamespace) ?? true else { return false }
            scoped.defaultNamespace = name
        }
        var aliases = next.namespaceAliases ?? []
        var appearances = scoped.namespaceAppearances ?? [:]
        var configured = scoped.configuredNamespaces ?? []
        for (name, change) in namespaceChanges {
            if let displayName = change.displayName {
                aliases.removeAll { $0.scope == scope && $0.namespace == name }
                let label = displayName.trimmed
                if !label.isEmpty {
                    aliases.append(.init(scope: scope, namespace: name, displayName: label))
                }
            }
            if change.appearance != nil {
                let appearance = change.appearance(over: appearances[name] ?? .init())
                appearances[name] = appearance.isEmpty ? nil : appearance
            }
            switch change.includeInSettings {
            case true?: configured.insert(name)
            case false?: configured.remove(name)
            case nil: break
            }
        }
        if !namespaceChanges.isEmpty {
            next.namespaceAliases = aliases.isEmpty ? nil : aliases
            scoped.namespaceAppearances = appearances.isEmpty ? nil : appearances
            scoped.configuredNamespaces = configured.isEmpty ? nil : configured
        }
        var grouping = namespaceGrouping ?? scoped.namespaceGrouping ?? .init()
        if let name = scoped.defaultNamespace { configured.insert(name) }
        if namespaceGrouping == nil {
            grouping.restrict(to: configured)
            if case .set = defaultNamespace { grouping.defaultScope = nil }
        }
        guard grouping.isValid(in: configured) else { return false }
        // A default can be the only reason a namespace appears in the picker.
        // Keep it configured once grouped so importing a new default cannot drop the member.
        if let name = scoped.defaultNamespace, grouping.groups.contains(where: { $0.members.contains(name) }) {
            scoped.configuredNamespaces = configured
        }
        for i in grouping.groups.indices { grouping.groups[i].name = grouping.groups[i].name.trimmed }
        scoped.namespaceGrouping = grouping == .init() ? nil : grouping
        settings[scope] = scoped
        next.contextSettings = settings
        if case .set = defaultNamespace { return persistWithTerminalSelection(next) }
        return persist(next)
    }

    func saveDefaultNamespace(_ name: String?, for scope: DesktopContextKey) -> Bool {
        saveContextSettings(displayName: nil, readOnly: nil, defaultNamespace: .set(name), for: scope)
    }

    func batchDisplayTimeZoneID(for connection: DesktopConnection) -> String? {
        preferences.contextSettings?[connection.environmentScope]?.batchDisplayTimeZone
    }

    func batchDisplayTimeZone(for connection: DesktopConnection) -> TimeZone {
        batchDisplayTimeZoneID(for: connection).flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
    }

    @discardableResult
    func saveBatchDisplayTimeZone(_ identifier: String?, for connection: DesktopConnection) -> Bool {
        guard self.connection(for: connection.context) == connection,
              identifier.map({ TimeZone(identifier: $0) != nil }) ?? true else { return false }
        var next = preferences
        let scope = connection.environmentScope
        var settings = next.contextSettings ?? [:]
        var scoped = settings[scope] ?? DesktopContextSettings()
        guard scoped.batchDisplayTimeZone != identifier else { return true }
        scoped.batchDisplayTimeZone = identifier
        settings[scope] = scoped
        next.contextSettings = settings
        return persist(next)
    }

    func namespaceDisplayNames(in scope: DesktopContextKey) -> [String: String] {
        var names: [String: String] = [:]
        for alias in preferences.namespaceAliases ?? [] where alias.scope == scope {
            names[alias.namespace] = alias.displayName
        }
        return names
    }

    func namespaceConfiguration(in scope: DesktopContextKey) -> DesktopNamespaceConfiguration {
        let settings = preferences.contextSettings?[scope]
        let aliases = namespaceDisplayNames(in: scope)
        let styles = settings?.namespaceAppearances ?? [:]
        let configured = settings?.configuredNamespaces ?? []
        let names = configured.union(aliases.keys).union(styles.keys)
        return DesktopNamespaceConfiguration(defaultNamespace: settings?.defaultNamespace,
            namespaces: names.sorted().map {
                .init(name: $0, included: configured.contains($0), alias: aliases[$0], appearance: styles[$0])
            })
    }

    func importNamespaceConfiguration(_ incoming: DesktopNamespaceConfiguration, into scope: DesktopContextKey,
                                      replacingConflicts: Bool, reviewed baseline: DesktopNamespaceConfiguration) -> Bool {
        guard incoming.isValid, baseline == namespaceConfiguration(in: scope) else { return false }
        let merged = baseline.merging(incoming, replacingConflicts: replacingConflicts)
        let defaultUpdate: DesktopDefaultNamespaceUpdate = merged.defaultNamespace == baseline.defaultNamespace
            ? .unchanged : .set(merged.defaultNamespace)
        return saveContextSettings(displayName: nil, readOnly: nil, defaultNamespace: defaultUpdate,
                                   namespaceChanges: merged.changes(from: baseline), for: scope)
    }

    func saveNamespaceSettings(displayName: String?, appearance: DesktopScopeAppearance?,
                               for namespace: String, in scope: DesktopContextKey) -> Bool {
        saveContextSettings(displayName: nil, readOnly: nil,
                            namespaceChanges: [namespace: .init(displayName: displayName, appearance: appearance)], for: scope)
    }

    func saveToolPaths(kubectl: String, kubeconfig: String) -> Bool {
        var next = preferences
        next.kubectlExecutable = kubectl.trimmed
        next.kubeconfig = Toolchain.kubeconfigPaths(kubeconfig).joined(separator: ":")
        let newTools = Toolchain(preferences: next, files: files)
        let discoveryChanged = newTools.kubeconfig != tools.kubeconfig || newTools.kubectl != tools.kubectl
        if discoveryChanged {
            next.terminalKubeconfig = nil
            next.terminalEnvironment = nil
        }
        guard persist(next) else { return false }
        if discoveryChanged {
            discoveryID = UUID()
            refreshing = false
            clearKubeconfigDiscovery()
        }
        tools = newTools
        Task { await refresh() }
        return true
    }

    func saveFavorite(_ favorite: SavedCommand) -> Bool {
        var next = preferences
        if let index = next.favorites.firstIndex(where: { $0.id == favorite.id }) {
            next.favorites[index] = favorite
        } else {
            next.favorites.append(favorite)
        }
        return persist(next)
    }

    func deleteFavorite(_ id: UUID) -> Bool {
        var next = preferences
        next.favorites.removeAll { $0.id == id }
        if var layout = next.quickActions {
            for index in layout.groups.indices { layout.groups[index].items.removeAll { $0.action == .favorite(id) } }
            next.quickActions = layout
        }
        return persist(next)
    }

    func refreshNamespaces() async {
        guard let context = activeContext, let connection = connection(for: context), !loadingNamespaces else { return }
        let request = UUID()
        namespaceRequestID = request
        loadingNamespaces = true
        namespaceIssue = nil
        namespaceDiagnosis = nil
        let command = connection.command(["get", "namespaces", "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"],
                                         historySource: .backgroundRefresh)
        let result = try? await CommandRunner.run(command)
        guard request == namespaceRequestID else { return }
        loadingNamespaces = false
        guard !Task.isCancelled, connection == self.connection(for: context) else { return }
        if let result, result.succeeded {
            namespaces = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
                .map(String.init)
        } else {
            let details = result?.output ?? ""
            namespaceIssue = details.isEmpty ? studioText("读取失败，可以手动填写 namespace。") : details
            namespaceDiagnosis = result.map(CommandHistory.Diagnosis.init)
        }
    }

    var kubernetesLookupScope: KubernetesLookupScope? {
        guard let context = activeContext, let namespace = activeNamespace else { return nil }
        return lookupScope(for: context, namespace: namespace)
    }

    func lookupScope(for context: KubernetesContext, namespace: String) -> KubernetesLookupScope? {
        connection(for: context).map { KubernetesLookupScope(connection: $0, namespace: namespace) }
    }

    func connection(for context: KubernetesContext) -> KubernetesConnection? {
        guard config.contexts?.contains(context) == true, let executable = tools.kubectl,
              let captured = activeKubeconfigTargets[context.name] else { return nil }
        let overrides = awsAuthentication(for: context).map { awsIntegration.environmentOverrides(for: $0) } ?? .init()
        return KubernetesConnection(context: context, executable: executable, environment: overrides.applying(to: tools.environment),
                                    environmentOverrides: overrides, kubeconfigSnapshot: captured.url,
                                    readOnlyPolicyTarget: captured.policyTarget, preferenceScope: contextScope(for: context))
    }

    func isReadOnly(_ contextName: String?) -> Bool {
        guard let contextName else { return false }
        if let context = contexts.first(where: { $0.name == contextName }) {
            return isReadOnly(contextScope(for: context))
        }
        return preferences.readOnlyContexts?.contains(contextName) == true
    }

    func isReadOnly(_ connection: KubernetesConnection) -> Bool {
        preferences.isContextReadOnly(connection.environmentScope, target: connection.readOnlyPolicyTarget)
    }

    func isReadOnly(_ scope: DesktopContextKey) -> Bool {
        preferences.isContextReadOnly(scope, target: discoveredKubeconfigTargets[scope.context])
    }

    func resourceNames(_ kind: KubernetesResourceKind, in scope: KubernetesLookupScope) async throws -> [String] {
        // The CLI prints only identifiers, including when listing Secret resources.
        let output = try await lookupNames(["get", kind.rawValue, "-o", "name"], in: scope)
        let names = output.compactMap { line -> String? in
            let parts = line.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = parts[0].split(separator: ".").first,
                  kind.matches(String(prefix)) else { return nil }
            return String(parts[1])
        }
        return Array(Set(names.filter(KubernetesResourceKind.validName))).sorted()
    }

    func containerNames(for resource: KubernetesResource, in scope: KubernetesLookupScope) async throws -> [String] {
        let prefix = resource.kind == .pod ? ".spec" : ".spec.template.spec"
        let paths = ["containers", "initContainers", "ephemeralContainers"]
        let expression = paths.map { "{range \(prefix).\($0)[*]}{.name}{\"\\n\"}{end}" }.joined()
        let names = try await lookupNames(["get", resource.argument, "-o", "jsonpath=" + expression], in: scope)
        var seen: Set<String> = []
        return names.filter { KubernetesResourceKind.validName($0) && seen.insert($0).inserted }
    }

    private func lookupNames(_ arguments: [String], in scope: KubernetesLookupScope) async throws -> [String] {
        try Task.checkCancellation()
        guard scope == kubernetesLookupScope, let command = kubectlCommand(arguments) else {
            throw KubernetesLookupError()
        }
        let result = try await CommandHistory.$source.withValue(.backgroundRefresh) { try await CommandRunner.run(command) }
        try Task.checkCancellation()
        guard scope == kubernetesLookupScope, result.succeeded, !result.truncated else {
            throw KubernetesLookupError()
        }
        return String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    func command(for query: Query) -> Command? {
        if let arguments = query.kubernetesArguments {
            return kubectlCommand(arguments, clusterScoped: query.clusterScoped)
        }

        switch query {
        case .identity:
            guard preferences.awsSettings.isEnabled else { return nil }
            return awsIntegration.identityCommand(for: activeAWSAuthentication)
        case .containers:
            guard let docker = tools.docker else { return nil }
            return Command(executable: docker, arguments: ["ps"], environment: tools.environment,
                           history: .init("docker ps", category: .query, source: .menuBar))
        case .ports:
            return Command(executable: "/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN"], environment: tools.environment,
                           history: .init("lsof -nP -iTCP -sTCP:LISTEN", category: .diagnostics, source: .menuBar))
        default:
            return nil
        }
    }

    func command(for preset: CommandPreset, resource: String, container: String, number: String) -> Command? {
        guard preset.runsInApp,
              let arguments = preset.kubectlArguments(resource: resource, container: container, number: number) else { return nil }
        return kubectlCommand(arguments)
    }

    func kubectlCommand(_ arguments: [String], clusterScoped: Bool = false,
                        requestTimeout: String = "12s", historyCategory: CommandHistory.Category? = nil,
                        historySource: CommandHistory.Source? = nil) -> Command? {
        guard let scope = kubernetesLookupScope else { return nil }
        return scope.connection.command(arguments, namespace: clusterScoped ? [] : ["--namespace", scope.namespace],
                                        requestTimeout: requestTimeout,
                                        historyCategory: historyCategory, historySource: historySource)
    }

    func run(_ query: Query) {
        guard let command = command(for: query) else { return }
        let scope: String
        if query.kubernetesArguments != nil {
            scope = kubernetesScope(clusterScoped: query.clusterScoped)
        } else if query == .identity {
            scope = activeAWSAuthentication?.label ?? preferences.awsSettings.defaultProfile ?? studioText("默认凭证链")
        } else {
            scope = studioText("本机")
        }
        run(QueryOutput(title: query.title, scope: scope,
                        environment: query.kubernetesArguments == nil ? nil : kubernetesLookupScope,
                        query: query, command: command))
    }

    func run(_ preset: CommandPreset, resource: String, container: String, number: String) {
        guard let command = command(for: preset, resource: resource, container: container, number: number) else { return }
        run(QueryOutput(title: preset.title, scope: kubernetesScope(),
                        environment: kubernetesLookupScope, query: nil, preset: preset, command: command))
    }

    func kubernetesScope(clusterScoped: Bool = false) -> String {
        [activeContext?.name, clusterScoped ? studioText("集群级") : activeNamespace,
         activeAWSAuthentication?.profile.map { studioText("认证 Profile \($0)") }]
            .compactMap { $0 }.joined(separator: " / ")
    }

    func refreshOutput() {
        guard let result = output, result.environment == nil || result.environment == kubernetesLookupScope else { return }
        if result.query == .identity { run(.identity) }
        else { run(result) }
    }

    func refreshOutputAfterScopeChange() {
        guard let output, let scope = output.environment, scope != kubernetesLookupScope else { return }
        guard let query = output.query, command(for: query) != nil else { dismissOutput(); return }
        run(query)
    }

    // STS can run without a Kubernetes connection. Its scope follows the AWS CLI and credential selection.
    private func discardStaleAWSIdentity() {
        guard let output, output.query == .identity else { return }
        guard let current = command(for: .identity), current.executable == output.command.executable,
              current.arguments == output.command.arguments, current.environment == output.command.environment else {
            dismissOutput()
            return
        }
    }

    func logCommand(for target: KubernetesResource, container: String, previous: Bool, range: PodLogRange? = nil) -> Command? {
        let preset: CommandPreset = previous ? .previousLogs : .logs
        guard var args = preset.kubectlArguments(resource: target.argument, container: container, number: "") else {
            return nil
        }
        if let range, let index = args.firstIndex(of: "--tail=150") { args[index] = range.argument }
        return kubectlCommand(args, requestTimeout: previous ? "12s" : "0", historySource: .menuBar)
    }

    private func run(_ current: QueryOutput) {
        outputTask?.cancel()
        var pending = current
        pending.result = nil
        pending.error = nil
        pending.elapsed = nil
        output = pending
        let start = ProcessInfo.processInfo.systemUptime
        outputTask = Task {
            do {
                let result = try await CommandHistory.$source.withValue(.menuBar) {
                    try await CommandRunner.runInMemory(current.command)
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let presentation = await Task.detached {
                    RenderedCommandResult(current.query, preset: current.preset, result: result)
                }.value
                guard !Task.isCancelled, output?.id == current.id,
                      current.environment == nil || current.environment == kubernetesLookupScope else { return }
                pending.result = result
                pending.presentation = presentation
                pending.elapsed = elapsed
            } catch {
                guard !Task.isCancelled, output?.id == current.id,
                      current.environment == nil || current.environment == kubernetesLookupScope else { return }
                pending.error = error.localizedDescription
                pending.presentation = nil
                pending.elapsed = ProcessInfo.processInfo.systemUptime - start
            }
            output = pending
        }
    }

    func dismissOutput() {
        outputTask?.cancel()
        outputTask = nil
        output = nil
        resultsExpanded = false
    }

    func terminalCommand(_ action: CommandPreset, resource: String, container: String, number: String) -> String? {
        if action == .login {
            return awsLoginCommand(for: activeContext)
        }
        guard let scope = kubernetesLookupScope else { return nil }
        let context = scope.context, namespace = scope.namespace
        let readOnly = isReadOnly(scope.connection)
        guard !readOnly || action == .k9s else { return nil }
        if action == .k9s {
            return scope.connection.terminalInvocation([tools.k9s ?? "k9s", "--context", context.name, "-n", namespace]
                                                       + (readOnly ? ["--readonly"] : []))
        }
        guard !action.runsInApp,
              let operation = action.kubectlArguments(resource: resource, container: container, number: number) else { return nil }
        return scope.connection.terminalCommand(operation, namespace: namespace)
    }

    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    func openTerminal() {
        terminalIssue = nil
        let systemTerminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        let preferred = terminalPreference == .terminal ? nil : iTermURL
        NSWorkspace.shared.openApplication(at: preferred ?? systemTerminal, configuration: .init()) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in self?.terminalIssue = studioText("无法打开终端。命令已复制，可手动粘贴。\n\(error.localizedDescription)") }
        }
    }

    private func resetNamespaces() {
        namespaceRequestID = UUID()
        loadingNamespaces = false
        namespaces = []
        namespaceIssue = nil
        namespaceDiagnosis = nil
    }

    @discardableResult
    func saveForwardPreset(_ preset: DesktopForwardPreset) -> Bool {
        var next = preferences
        var saved = next.forwardPresets ?? []
        saved.removeAll { $0.scope == preset.scope && $0.kind == preset.kind && $0.resource == preset.resource
            && $0.namespace == preset.namespace && $0.title == preset.title }
        saved.append(preset)
        next.forwardPresets = saved
        return persist(next)
    }

    func removeForwardPreset(_ preset: DesktopForwardPreset) -> Bool {
        var next = preferences
        next.forwardPresets?.removeAll { $0.id == preset.id }
        return persist(next)
    }

    func saveDesktopColumns(_ layout: DesktopColumnLayout) -> Bool {
        var next = preferences
        var saved = next.resourceColumns ?? []
        saved.removeAll { $0.scope == layout.scope && $0.resource == layout.resource }
        saved.append(layout)
        next.resourceColumns = saved
        return persist(next)
    }

    func recordResourceSearch(_ query: DesktopResourceSearchHistory.Query, in scope: DesktopContextKey) {
        let key = DesktopResourceSearchHistory.storageKey
        let data = searchHistoryDefaults.data(forKey: key) ?? Data()
        if let updated = DesktopResourceSearchHistory.dataByRecording(query, in: scope, from: data) {
            searchHistoryDefaults.set(updated, forKey: key)
        }
    }

    func setDesktopRefreshInterval(_ seconds: Int, for source: DesktopRefreshIntervals.Source) {
        var next = preferences
        var intervals = next.desktopRefreshIntervals ?? .init()
        intervals[source] = seconds
        next.desktopRefreshIntervals = intervals
        persist(next)
    }

    @discardableResult
    func saveAIProvider(_ configuration: AIProviderConfiguration, activate: Bool = true, retainAPI: Bool = false) -> Bool {
        var next = preferences
        switch configuration {
        case .api(let api):
            if retainAPI {
                var alternatives = (next.aiAlternateModels ?? []).filter { $0.credentialID != api.credentialID }
                if let saved = next.aiModel, let id = saved.credentialID, id != api.credentialID,
                   !alternatives.contains(where: { $0.credentialID == id }) {
                    alternatives.append(saved)
                }
                next.aiAlternateModels = alternatives
            }
            next.aiModel = api
        case .cli(let cli): next.aiLocalCLI = cli
        case .agentCLI(let cli):
            // Retain other tested tools and custom services for cluster and conversation selection.
            if let service = cli.options.service {
                let live = cli.options.follow.map { pin in
                    service.profileID != nil && pin.address == service.address &&
                    [.environment, .approvedEnvironment, .approvedFile, .providerToken].contains(pin.source)
                } ?? false
                guard cli.tool == .codex, service.credentialID != nil || live,
                      (try? service.configuration(model: cli.options.model)) != nil else { return false }
            }
            let id = configuration.selectionID
            var others = (next.aiAlternateAgents ?? []).filter { AIProviderConfiguration.agentCLI($0).selectionID != id }
            if !activate {
                // Saving a discovered tool must never replace the active CLI or an existing profile.
                if let previous = next.aiChoices.first(where: { $0.selectionID == id }) {
                    return previous == configuration
                }
                others.append(cli)
                next.aiAlternateAgents = others
                return persist(next)
            }
            if let old = next.aiAgentCLI, AIProviderConfiguration.agentCLI(old).selectionID != id {
                others.append(old)
            }
            next.aiAlternateAgents = others.isEmpty ? nil : others
            next.aiAgentCLI = cli
        }
        if activate { next.aiConnectionMode = configuration.mode }
        return persist(next)
    }

    /// Write the profile and destination in one transaction without changing the global default.
    @discardableResult
    func applyAIProvider(_ provider: AIProviderConfiguration, to connection: DesktopConnection) -> Bool {
        guard provider.isReady else { return false }
        if case .agentCLI(let cli) = provider, let service = cli.options.service {
            guard cli.tool == .codex, (try? service.configuration(model: cli.options.model)) != nil,
                  service.credentialID != nil || (service.profileID != nil && cli.options.follow?.address == service.address &&
                  [.environment, .approvedEnvironment, .approvedFile, .providerToken].contains(cli.options.follow?.source)) else { return false }
        }
        let scope = AIPrivacyPolicy.key(connection)
        var next = preferences
        var snapshots = next.aiClusterOverrides ?? [:]
        var assignments = next.aiClusterProviders ?? [:]
        snapshots[scope] = provider
        assignments[scope] = Preferences.aiClusterOverrideID
        next.aiClusterOverrides = snapshots
        next.aiClusterProviders = assignments
        return persist(next)
    }

    @discardableResult
    func selectAIProvider(_ id: String, for connection: DesktopConnection) -> Bool {
        let scope = AIPrivacyPolicy.key(connection)
        guard id.isEmpty || preferences.aiChoices.contains(where: { $0.selectionID == id }) ||
              (id == Preferences.aiClusterOverrideID && preferences.aiClusterOverrides?[scope] != nil) else { return false }
        var next = preferences
        var assignments = next.aiClusterProviders ?? [:]
        assignments[scope] = id.isEmpty ? nil : id
        next.aiClusterProviders = assignments
        return persist(next)
    }

    @discardableResult
    private func persist(_ next: Preferences) -> Bool {
        guard settingsReadable else { return false }
        do {
            try files.save(next)
            preferences = next
            storageIssue = nil
            return true
        } catch {
            storageIssue = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func persistWithTerminalSelection(_ next: Preferences) -> Bool {
        guard settingsReadable else { return false }
        do {
            return persist(try withTerminalSelection(next, tools: tools, config: config))
        } catch {
            storageIssue = error.localizedDescription
            return false
        }
    }

    private func withTerminalSelection(
        _ preferences: Preferences, tools: Toolchain, config: KubernetesConfig
    ) throws -> Preferences {
        var next = preferences
        let context = config.selectedContext(for: next, kubeconfig: tools.kubeconfig)
        guard let context, let captured = activeKubeconfigTargets[context.name] else {
            next.terminalKubeconfig = nil
            next.terminalEnvironment = nil
            return next
        }
        // Shell commands can edit kubeconfig. Keep the reviewed in-app revision separate from the shell's copy.
        let store = try terminalKubeconfigSnapshots ?? KubeconfigSnapshotStore()
        terminalKubeconfigSnapshots = store
        let base = try store.url(for: Data(contentsOf: captured.url), replacingExisting: true).path
        next.terminalKubeconfig = base
        let override = next.namespaceOverride(in: config.preferenceScope(for: context, kubeconfig: tools.kubeconfig))
        if next.contextName != nil || override != nil {
            next.terminalKubeconfig = try files.terminalKubeconfig(
                context: context, namespace: override, base: base
            )
        }
        let settings = preferences.awsSettings
        next.terminalEnvironment = AWSIntegration.authentication(for: context, config: config,
            preferences: settings, inherited: tools.environment
        ).map { TerminalEnvironment(AWSIntegration(preferences: settings, tools: tools).environmentOverrides(for: $0)) }
        return next
    }
}
