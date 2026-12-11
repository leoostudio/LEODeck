import Foundation

enum MenuBarField: String, CaseIterable, Codable, Identifiable, Sendable {
    case environment, namespace, awsProfile

    var id: Self { self }

    var label: String {
        switch self {
        case .environment: studioText("当前环境")
        case .namespace: "Namespace"
        case .awsProfile: "AWS Profile"
        }
    }
}

struct MenuBarSettings: Codable, Sendable {
    var fields: Set<MenuBarField> = [.environment, .namespace]
    var environmentNames: [String: String] = [:]

    private enum CodingKeys: String, CodingKey { case fields, environmentNames }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let saved = try values.decodeIfPresent([String].self, forKey: .fields) {
            let known = Set(saved.compactMap(MenuBarField.init(rawValue:)))
            if !known.isEmpty || saved.isEmpty { fields = known }
        }
        environmentNames = try values.decodeIfPresent([String: String].self, forKey: .environmentNames) ?? [:]
    }
}

struct MenuBarPresentation: Equatable {
    let title: String
    let details: String

    init(preferences: Preferences, config: KubernetesConfig, kubeconfig: String? = nil,
         selection: MenuBarNamespaceSelection? = nil) {
        let settings = preferences.menuBar ?? MenuBarSettings()
        let context = config.selectedContext(for: preferences, kubeconfig: kubeconfig)
        let environment = context.map {
            preferences.contextAlias(for: config.preferenceScope(for: $0, kubeconfig: kubeconfig)) ?? $0.label
        }
        let environmentDetails = context.flatMap { context in
            environment.map { $0 == context.name ? $0 : "\($0) (\(context.name))" }
        }
        let namespace = context.map { context in
            let scope = config.preferenceScope(for: context, kubeconfig: kubeconfig)
            let current = preferences.menuBarNamespace(for: context, scope: scope, selection: selection)
            let alias = preferences.namespaceAlias(for: current.name, in: scope)
            return NamespacePresentation(name: current.name, alias: alias, source: current.source)
        }
        let aws = context.flatMap {
            AWSIntegration.authentication(for: $0, config: config, preferences: preferences.awsSettings,
                                          inherited: ProcessInfo.processInfo.environment)
        }
        let candidates: [(MenuBarField, String?, String?)] = [
            (.environment, environment, environmentDetails),
            (.namespace, namespace?.name, namespace?.help),
            (.awsProfile, aws?.label, aws?.label)
        ]
        let visible = candidates.compactMap { field, label, fullName -> (String, String)? in
            guard settings.fields.contains(field), let label, let fullName else { return nil }
            return (Self.shortened(label), "\(field.label) · \(fullName)")
        }
        title = visible.map(\.0).joined(separator: "  ·  ")
        details = ([DeckBrand.name] + visible.map(\.1)).joined(separator: "\n")
    }

    private static func shortened(_ value: String) -> String {
        let limit = 24
        return value.count <= limit ? value : String(value.prefix(11)) + "…" + String(value.suffix(12))
    }
}
