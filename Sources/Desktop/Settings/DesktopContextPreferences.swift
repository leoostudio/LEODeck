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
}

struct DesktopNamespaceAlias: Codable, Sendable {
    let scope: DesktopContextKey
    let namespace: String
    let displayName: String
}
