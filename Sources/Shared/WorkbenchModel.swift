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
    let context: KubernetesContext
    let namespace: String
    let profile: String?
    let pinnedProfile: String?
    let executable: String?
    let kubeconfig: String?
}

struct MenuDesktopLogSelection {
    let scope: KubernetesLookupScope
    let target: KubernetesResource
    let container: String
    let previous: Bool
    var range: PodLogRange? = nil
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
    case quick, environment, commands

    var id: Self { self }

    var title: String {
        switch self {
        case .quick: studioText("快操作")
        case .environment: studioText("环境")
        case .commands: studioText("全部操作")
        }
    }

    var symbol: String {
        switch self {
        case .quick: "bolt.circle"
        case .environment: "slider.horizontal.3"
        case .commands: "square.grid.2x2"
        }
    }
}

@MainActor
final class WorkbenchModel: ObservableObject {
    @Published private(set) var preferences = Preferences()
    @Published private(set) var tools = Toolchain(preferences: Preferences())
    @Published private(set) var profiles: [String] = []
    @Published private(set) var config = KubernetesConfig.empty
    @Published private(set) var namespaces: [String] = []
    @Published private(set) var refreshing = false
    @Published private(set) var loadingNamespaces = false
    @Published private(set) var kubeconfigIssue: String?
    @Published private(set) var namespaceIssue: String?
    @Published private(set) var storageIssue: String?
    @Published private(set) var output: QueryOutput?
    @Published private(set) var page = WorkbenchPage.quick
    @Published private(set) var panelVisible = false
    @Published private(set) var resultsExpanded = false
    @Published private(set) var terminalIssue: String?

    let files: EnvironmentFiles
    private var discoveryID = UUID()
    private var namespaceRequestID = UUID()
    private var settingsReadable = true
    private var outputTask: Task<Void, Never>?

    init(files: EnvironmentFiles = .applicationSupport) {
        self.files = files
        do {
            preferences = try files.load()
            tools = Toolchain(preferences: preferences, files: files)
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
        config.selectedContext(named: preferences.contextName)
    }

    var activeNamespace: String? {
        activeContext.map { preferences.namespace(for: $0) }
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
        MenuBarPresentation(preferences: preferences, config: config)
    }

    var pinnedProfile: String? {
        activeContext.flatMap { config.authenticationProfile(for: $0) }
    }

    var namespaceChoices: [String] {
        Set(namespaces + [activeNamespace, activeContext?.context.namespace, "default"].compactMap { $0 })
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
        let toolchain = Toolchain(preferences: preferences, files: files)
        tools = toolchain
        let environment = toolchain.environment(preferences: preferences)
        async let aws = discover(toolchain.aws, ["configure", "list-profiles"], environment: environment)
        async let kube = discover(toolchain.kubectl, ["config", "view", "-o", "json"], environment: environment)
        let (awsResult, kubeResult) = await (aws, kube)
        guard discoveryID == request else { return }
        refreshing = false

        let profileNames = awsResult.map { String(decoding: $0.stdout, as: UTF8.self) } ?? ""
        profiles = Array(Set(profileNames.split(whereSeparator: \.isNewline).map(String.init))).sorted()

        let oldContext = activeContext
        if let kubeResult, kubeResult.succeeded,
           let discovered = try? JSONDecoder().decode(KubernetesConfig.self, from: kubeResult.stdout) {
            config = discovered
            kubeconfigIssue = nil
            if activeContext != oldContext { resetNamespaces() }
            if settingsReadable, preferences.contextName == nil || activeContext != nil,
               let next = try? withTerminalSelection(preferences, tools: tools, config: config),
               next.terminalKubeconfig != preferences.terminalKubeconfig {
                persist(next)
            }
        } else {
            config = .empty
            resetNamespaces()
            if toolchain.kubectl == nil {
                kubeconfigIssue = studioText("找不到 kubectl。可以在设置里指定路径。")
            } else {
                let details = kubeResult?.errorText ?? ""
                kubeconfigIssue = details.isEmpty ? studioText("无法读取 kubeconfig。") : details
            }
        }
    }


    func selectProfile(_ profile: String?) {
        var next = preferences
        next.awsProfile = profile
        if persist(next) { resetNamespaces() }
    }

    func selectContext(_ context: KubernetesContext?) {
        var next = preferences
        next.contextName = context?.name
        if persistWithTerminalSelection(next) { resetNamespaces() }
    }

    func selectNamespace(_ namespace: String?) {
        guard let context = activeContext else { return }
        var next = preferences
        next.namespaces[context.name] = namespace
        persistWithTerminalSelection(next)
    }

    @discardableResult
    func selectDesktopScope(context: KubernetesContext, namespace: String?) -> Bool {
        var next = preferences
        next.contextName = context.name
        if let namespace { next.namespaces[context.name] = namespace }
        guard next.contextName != preferences.contextName || next.namespaces != preferences.namespaces else { return true }
        let changedContext = activeContext?.name != context.name
        guard persistWithTerminalSelection(next) else { return false }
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

    func saveContextSettings(displayName: String?, readOnly: Bool?, for context: KubernetesContext) -> Bool {
        guard contexts.contains(context) else { return false }
        var next = preferences
        if let displayName {
            var settings = menuBarSettings
            let trimmed = displayName.trimmed
            settings.environmentNames[context.name] = trimmed.isEmpty ? nil : trimmed
            next.menuBar = settings
        }
        if let readOnly {
            var names = next.readOnlyContexts ?? []
            if readOnly { names.insert(context.name) } else { names.remove(context.name) }
            next.readOnlyContexts = names
        }
        return persist(next)
    }

    func saveToolPaths(aws: String, kubectl: String, kubeconfig: String) -> Bool {
        var next = preferences
        next.awsExecutable = aws.trimmed
        next.kubectlExecutable = kubectl.trimmed
        next.kubeconfig = Toolchain.kubeconfigPaths(kubeconfig).joined(separator: ":")
        let newTools = Toolchain(preferences: next, files: files)
        let sourceChanged = newTools.kubeconfig != tools.kubeconfig
        if sourceChanged {
            next.contextName = nil
            next.namespaces = [:]
            next.terminalKubeconfig = newTools.kubeconfig
        }
        guard persist(next) else { return false }
        tools = newTools
        if sourceChanged {
            config = .empty
            resetNamespaces()
        }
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
        guard let context = activeContext, let executable = tools.kubectl, !loadingNamespaces else { return }
        let request = UUID()
        namespaceRequestID = request
        loadingNamespaces = true
        namespaceIssue = nil
        let command = Command(
            executable: executable,
            arguments: ["--context", context.name, "--request-timeout=12s", "get", "namespaces",
                        "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"],
            environment: tools.environment(preferences: preferences)
        )
        let result = await discover(command.executable, command.arguments, environment: command.environment)
        guard request == namespaceRequestID else { return }
        loadingNamespaces = false
        guard !Task.isCancelled else { return }
        if let result, result.succeeded {
            namespaces = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
                .map(String.init)
        } else {
            let details = result?.output ?? ""
            namespaceIssue = details.isEmpty ? studioText("读取失败，可以手动填写 namespace。") : details
        }
    }

    var kubernetesLookupScope: KubernetesLookupScope? {
        guard let context = activeContext, let namespace = activeNamespace else { return nil }
        return lookupScope(for: context, namespace: namespace)
    }

    func lookupScope(for context: KubernetesContext, namespace: String) -> KubernetesLookupScope? {
        guard contexts.contains(context) else { return nil }
        return KubernetesLookupScope(context: context, namespace: namespace, profile: preferences.awsProfile,
                                     pinnedProfile: config.authenticationProfile(for: context), executable: tools.kubectl,
                                     kubeconfig: tools.kubeconfig)
    }

    func isReadOnly(_ contextName: String?) -> Bool {
        contextName.map { preferences.readOnlyContexts?.contains($0) == true } ?? false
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
        let result = try await CommandRunner.run(command)
        try Task.checkCancellation()
        guard scope == kubernetesLookupScope, result.succeeded, !result.truncated else {
            throw KubernetesLookupError()
        }
        return String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    func command(for query: Query) -> Command? {
        let env = tools.environment(preferences: preferences)
        if let arguments = query.kubernetesArguments {
            return kubectlCommand(arguments, clusterScoped: query.clusterScoped)
        }

        switch query {
        case .identity:
            guard let aws = tools.aws else { return nil }
            let profile = preferences.awsProfile.map { ["--profile", $0] } ?? []
            return Command(executable: aws, arguments: profile + [
                "sts", "get-caller-identity", "--output", "json", "--no-cli-pager"
            ], environment: env)
        case .containers:
            guard let docker = tools.docker else { return nil }
            return Command(executable: docker, arguments: ["ps"], environment: env)
        case .ports:
            return Command(executable: "/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN"], environment: env)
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
                        requestTimeout: String = "12s") -> Command? {
        guard let executable = tools.kubectl, let context = activeContext, let namespace = activeNamespace else { return nil }
        let scope = clusterScoped ? [] : ["--namespace", namespace]
        return Command(
            executable: executable,
            arguments: ["--context", context.name] + scope + ["--request-timeout=\(requestTimeout)"] + arguments,
            environment: tools.environment(preferences: preferences)
        )
    }

    func run(_ query: Query) {
        guard let command = command(for: query) else { return }
        let scope: String
        if query.kubernetesArguments != nil {
            scope = kubernetesScope(clusterScoped: query.clusterScoped)
        } else if query == .identity {
            scope = preferences.awsProfile ?? studioText("默认 AWS Profile")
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
         (pinnedProfile ?? preferences.awsProfile).map { studioText("认证 Profile \($0)") }]
            .compactMap { $0 }.joined(separator: " / ")
    }

    func refreshOutput() {
        guard let result = output, result.environment == nil || result.environment == kubernetesLookupScope else { return }
        run(result)
    }

    func refreshOutputAfterScopeChange() {
        guard let output, let scope = output.environment, scope != kubernetesLookupScope else { return }
        guard let query = output.query, command(for: query) != nil else { dismissOutput(); return }
        run(query)
    }

    func logCommand(for target: KubernetesResource, container: String, previous: Bool, range: PodLogRange? = nil) -> Command? {
        let preset: CommandPreset = previous ? .previousLogs : .logs
        guard var args = preset.kubectlArguments(resource: target.argument, container: container, number: "") else {
            return nil
        }
        if let range, let index = args.firstIndex(of: "--tail=150") { args[index] = range.argument }
        return kubectlCommand(args, requestTimeout: previous ? "12s" : "0")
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
                let result = try await CommandRunner.runInMemory(current.command)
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
            let profile = preferences.awsProfile ?? pinnedProfile ?? "default"
            return [tools.aws ?? "aws", "sso", "login", "--profile", profile].map(Shell.quote).joined(separator: " ")
        }
        guard let context = activeContext, let namespace = activeNamespace else { return nil }
        let readOnly = isReadOnly(context.name)
        guard !readOnly || action == .k9s else { return nil }
        let arguments: [String]
        if action == .k9s {
            arguments = [tools.k9s ?? "k9s", "--context", context.name, "-n", namespace] + (readOnly ? ["--readonly"] : [])
        } else {
            guard !action.runsInApp,
                  let operation = action.kubectlArguments(resource: resource, container: container, number: number) else { return nil }
            arguments = [tools.kubectl ?? "kubectl", "--context", context.name, "--namespace", namespace] + operation
        }
        var assignment = ["/usr/bin/env"]
        if let profile = preferences.awsProfile {
            assignment += ["-u", "AWS_DEFAULT_PROFILE", "AWS_PROFILE=" + Shell.quote(profile)]
        }
        assignment.append("KUBECONFIG=" + Shell.quote(tools.kubeconfig ?? EnvironmentFiles.defaultKubeconfig))
        if let aws = tools.aws {
            let directory = URL(fileURLWithPath: aws).deletingLastPathComponent().path
            assignment.append("PATH=" + Shell.quote(directory) + ":\"$PATH\"")
        }
        return (assignment + arguments.map(Shell.quote)).joined(separator: " ")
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

    private func discover(_ executable: String?, _ arguments: [String], environment: [String: String]) async -> CommandResult? {
        guard let executable else { return nil }
        return try? await CommandRunner.run(Command(executable: executable, arguments: arguments, environment: environment))
    }

    private func resetNamespaces() {
        namespaceRequestID = UUID()
        loadingNamespaces = false
        namespaces = []
        namespaceIssue = nil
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
        let name = next.contextName ?? config.currentContext
        if let name, let context = config.contexts?.first(where: { $0.name == name }),
           next.contextName != nil || next.namespaces[name] != nil {
            next.terminalKubeconfig = try files.terminalKubeconfig(
                context: context, namespace: next.namespaces[name], base: tools.kubeconfig
            )
        } else {
            next.terminalKubeconfig = tools.kubeconfig
        }
        return next
    }
}
