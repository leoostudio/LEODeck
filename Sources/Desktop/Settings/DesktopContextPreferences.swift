import Foundation

/// The persisted scope key for context preferences, search history, presets, and snapshots.
struct DesktopContextKey: Codable, Hashable, Sendable {
    let kubeconfig: String
    let context: String
    let cluster: String?
    let user: String?

    init(_ connection: DesktopConnection) {
        self.init(connection.context, kubeconfig: connection.environment["KUBECONFIG"])
    }

    init(_ context: KubernetesContext, kubeconfig: String?) {
        self.kubeconfig = kubeconfig ?? EnvironmentFiles.defaultKubeconfig
        self.context = context.name
        cluster = context.context.cluster
        user = context.context.user
    }
}

struct DesktopContextSettings: Codable, Sendable {
    // An empty name explicitly clears a legacy alias.
    var displayName: String?
    var readOnly: Bool?
    var defaultNamespace: String?
    var appearance: DesktopScopeAppearance?
    var namespaceAppearances: [String: DesktopScopeAppearance]?
    var configuredNamespaces: Set<String>?
    var batchDisplayTimeZone: String?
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
    case warning = "exclamationmark.shield"
    case flask = "flask"
    case shippingBox = "shippingbox"
    case code = "chevron.left.forwardslash.chevron.right"

    var title: String {
        switch self {
        case .server: studioText("服务器")
        case .grid: studioText("方格")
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
