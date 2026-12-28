import Foundation

/// The persisted scope key for context preferences, search history, presets, and snapshots.
struct DesktopContextKey: Codable, Hashable, Sendable {
    let kubeconfig: String
    let context: String
    let cluster: String?
    let user: String?
    let definitionSources: String?
    let preferenceTarget: String?

    init(_ context: KubernetesContext, kubeconfig: String?) {
        self.init(kubeconfig: kubeconfig ?? EnvironmentFiles.defaultKubeconfig, context: context.name,
                  cluster: context.context.cluster, user: context.context.user, definitionSources: nil, preferenceTarget: nil)
    }

    init(kubeconfig: String, context: String, cluster: String?, user: String?,
         definitionSources: String?, preferenceTarget: String?) {
        self.kubeconfig = kubeconfig
        self.context = context
        self.cluster = cluster
        self.user = user
        self.definitionSources = definitionSources
        self.preferenceTarget = preferenceTarget
    }

    func matchesLegacyContext(_ other: Self) -> Bool {
        other.preferenceTarget == nil && context == other.context && cluster == other.cluster && user == other.user
    }

    func usesSameDefinitions(as other: Self) -> Bool {
        definitionSources != nil && definitionSources == other.definitionSources && kubeconfig == other.kubeconfig
            && context == other.context && cluster == other.cluster && user == other.user
    }
}

struct LegacyContextMigration: Sendable {
    let scan: KubeconfigScan
    let recordedScopes: Set<DesktopContextKey>

    var hasRecordedScopes: Bool { !recordedScopes.isEmpty }

    func destination(for legacy: DesktopContextKey) -> DesktopContextKey? {
        guard let candidate = scan.candidates[legacy.context], let cluster = legacy.cluster, let user = legacy.user,
              candidate.preferenceScope.matchesLegacyContext(legacy), legacy.definitionSources == nil else { return nil }
        let scope = candidate.preferenceScope
        let paths = KubeconfigScan.sourcePaths(legacy.kubeconfig)
        let sources = Set(paths)
        // A source list only shows current precedence. The pre-upgrade scope must also attest to the endpoint.
        let recorded = recordedScopes.filter { sources.contains($0.kubeconfig) && $0.matchesLegacyContext(legacy) }
        guard recorded.count == 1, recorded.contains(scope) else { return nil }
        guard paths.allSatisfy({ scan.definitionsBySource[$0] != nil }) else { return nil }
        let contextName = Data(legacy.context.utf8)
        let clusterName = Data(cluster.utf8)
        let userName = Data(user.utf8)
        let contextSource = paths.first { scan.definitionsBySource[$0]?.contexts.contains(contextName) == true }
        let clusterSource = paths.first { scan.definitionsBySource[$0]?.clusters.contains(clusterName) == true }
        let userSource = paths.first { scan.definitionsBySource[$0]?.users.contains(userName) == true }
        guard contextSource == scope.kubeconfig, clusterSource == candidate.clusterSource, userSource == candidate.userSource else {
            return nil
        }
        return scope
    }
}

struct DesktopContextSettings: Codable, Sendable {
    // An empty name explicitly clears a legacy alias.
    var displayName: String?
    var readOnly: Bool?
    var operationPolicy: ResourceOperationPolicy?
    var defaultNamespace: String?
    var appearance: DesktopScopeAppearance?
    var namespaceAppearances: [String: DesktopScopeAppearance]?
    var configuredNamespaces: Set<String>?
    var namespaceGrouping: DesktopNamespaceGrouping?
    var batchDisplayTimeZone: String?
}

struct DesktopNamespaceGroup: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var color: DesktopScopeColor
    var members: Set<String>

    var appearance: DesktopScopeAppearance { .init(color: color, icon: .folders) }
    var title: String { "\(name) · \(members.count)" }
}

struct DesktopNamespaceGrouping: Codable, Equatable, Sendable {
    enum DefaultScope: Codable, Equatable, Sendable {
        case group(UUID), configured
    }

    var groups: [DesktopNamespaceGroup] = []
    // nil preserves the existing single-namespace preference, also used by the menu bar.
    var defaultScope: DefaultScope?

    func group(_ id: UUID) -> DesktopNamespaceGroup? { groups.first { $0.id == id } }

    func validationIssue(for group: DesktopNamespaceGroup) -> String? {
        if group.name.trimmed.isEmpty || group.name.contains(where: \.isNewline) {
            return studioText("请输入分组名称。")
        }
        if groups.contains(where: { $0.id != group.id && $0.name.trimmed.caseInsensitiveCompare(group.name.trimmed) == .orderedSame }) {
            return studioText("当前 Context 已有同名分组。")
        }
        if group.members.isEmpty { return studioText("请至少选择一个命名空间。") }
        return nil
    }

    func isValid(in configured: Set<String>) -> Bool {
        guard Set(groups.map(\.id)).count == groups.count,
              groups.allSatisfy({ validationIssue(for: $0) == nil && $0.members.isSubset(of: configured) }) else { return false }
        switch defaultScope {
        case .group(let id): return group(id) != nil
        case .configured: return !configured.isEmpty
        case nil: return true
        }
    }

    mutating func remove(_ id: UUID) {
        groups.removeAll { $0.id == id }
        if defaultScope == .group(id) { defaultScope = nil }
    }

    mutating func removeMember(_ name: String) {
        // Leave unrelated drafts (including an unfinished empty group) intact.
        for index in groups.indices.reversed() {
            guard groups[index].members.remove(name) != nil, groups[index].members.isEmpty else { continue }
            let id = groups.remove(at: index).id
            if defaultScope == .group(id) { defaultScope = nil }
        }
    }

    mutating func restrict(to names: Set<String>) {
        for i in groups.indices { groups[i].members.formIntersection(names) }
        groups.removeAll { $0.members.isEmpty }
        if case .group(let id) = defaultScope, group(id) == nil { defaultScope = nil }
        if names.isEmpty { defaultScope = nil }
    }
}

enum DesktopDefaultNamespaceUpdate {
    case unchanged
    case set(String?)
}

struct DesktopNamespaceSettingsChange: Equatable {
    var displayName: String?
    var appearance: DesktopScopeAppearance?
    var originalAppearance: DesktopScopeAppearance?
    var includeInSettings: Bool?

    func appearance(over current: DesktopScopeAppearance) -> DesktopScopeAppearance {
        guard let appearance else { return current }
        guard let originalAppearance else { return appearance }
        return current.applyingChanges(from: originalAppearance, to: appearance)
    }
}

enum DesktopScopeColor: String, CaseIterable, Codable, Sendable {
    case red, green, amber, blue, purple

    var title: String {
        switch self {
        case .red: studioText("红色")
        case .green: studioText("绿色")
        case .amber: studioText("琥珀色")
        case .blue: studioText("蓝色")
        case .purple: studioText("紫色")
        }
    }
}

enum DesktopScopeIcon: String, CaseIterable, Codable, Sendable {
    case server = "server.rack"
    case grid = "square.grid.2x2"
    case folder = "folder"
    case folders = "square.stack.3d.up"
    case warning = "exclamationmark.shield"
    case flask = "flask"
    case shippingBox = "shippingbox"
    case code = "chevron.left.forwardslash.chevron.right"

    var title: String {
        switch self {
        case .server: studioText("服务器")
        case .grid: studioText("方格")
        case .folder: studioText("文件夹")
        case .folders: studioText("Namespace 分组")
        case .warning: studioText("警示盾牌")
        case .flask: studioText("烧瓶")
        case .shippingBox: studioText("箱子")
        case .code: studioText("代码")
        }
    }
}

struct DesktopScopeAppearance: Codable, Equatable, Sendable {
    var color: DesktopScopeColor?
    var icon: DesktopScopeIcon?

    var isEmpty: Bool { color == nil && icon == nil }

    func inheriting(_ context: Self) -> Self {
        Self(color: color ?? context.color, icon: icon ?? context.icon)
    }

    func applyingChanges(from original: Self, to edited: Self) -> Self {
        Self(color: edited.color == original.color ? color : edited.color,
             icon: edited.icon == original.icon ? icon : edited.icon)
    }
}

struct DesktopNamespaceAlias: Codable, Sendable {
    let scope: DesktopContextKey
    let namespace: String
    let displayName: String
}

struct DesktopNamespaceConfiguration: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let name: String
        let included: Bool
        var alias: String?
        var appearance: DesktopScopeAppearance?

        var id: String { name }
    }

    private static let currentVersion = 1
    static let maximumFileSize = 1024 * 1024
    private let version: Int
    var defaultNamespace: String?
    var namespaces: [Entry]

    init(defaultNamespace: String?, namespaces: [Entry]) {
        version = Self.currentVersion
        self.defaultNamespace = defaultNamespace
        self.namespaces = namespaces
    }

    var isValid: Bool {
        version == Self.currentVersion
            && (defaultNamespace.map(KubernetesResourceKind.validNamespace) ?? true)
            && namespaces.allSatisfy { entry in
                KubernetesResourceKind.validNamespace(entry.name)
                    && (entry.alias.map { !$0.isEmpty && $0 == $0.trimmed } ?? true)
                    && (entry.included || entry.alias != nil || entry.appearance?.isEmpty == false)
            }
            && Set(namespaces.map(\.name)).count == namespaces.count
    }

    var isEmpty: Bool { defaultNamespace == nil && namespaces.isEmpty }

    var workspaceNames: [String] {
        Set(namespaces.filter(\.included).map(\.name) + [defaultNamespace].compactMap { $0 }).sorted()
    }

    func merging(_ incoming: Self, replacingConflicts: Bool) -> Self {
        func choose<T>(_ local: T?, _ imported: T?) -> T? {
            replacingConflicts ? imported ?? local : local ?? imported
        }

        var entries = Dictionary(uniqueKeysWithValues: namespaces.map { ($0.name, $0) })
        for imported in incoming.namespaces {
            let local = entries[imported.name]
            let appearance = DesktopScopeAppearance(
                color: choose(local?.appearance?.color, imported.appearance?.color),
                icon: choose(local?.appearance?.icon, imported.appearance?.icon)
            )
            entries[imported.name] = Entry(name: imported.name, included: (local?.included ?? false) || imported.included,
                alias: choose(local?.alias, imported.alias), appearance: appearance.isEmpty ? nil : appearance)
        }
        return Self(defaultNamespace: choose(defaultNamespace, incoming.defaultNamespace),
                    namespaces: entries.values.sorted { $0.name < $1.name })
    }

    func changes(from previous: Self) -> [String: DesktopNamespaceSettingsChange] {
        let baseline = Dictionary(uniqueKeysWithValues: previous.namespaces.map { ($0.name, $0) })
        var changes: [String: DesktopNamespaceSettingsChange] = [:]
        for entry in namespaces {
            let original = baseline[entry.name]
            let change = DesktopNamespaceSettingsChange(
                displayName: entry.alias != original?.alias ? entry.alias : nil,
                appearance: entry.appearance != original?.appearance ? entry.appearance : nil,
                includeInSettings: entry.included && original?.included != true ? true : nil
            )
            if change != .init() { changes[entry.name] = change }
        }
        return changes
    }
}
