import Foundation

/// The first two checks fit on a dashboard row. Details expose all relevant checks.
enum MenuHealthCheck: String, Hashable {
    case events, resource, currentLog, previousLog

    var title: String {
        switch self {
        case .events: studioText("查看事件")
        case .resource: studioText("查看资源")
        case .currentLog: studioText("查看日志")
        case .previousLog: studioText("上次日志")
        }
    }

    static func checks(for alert: HealthAlert, member: DesktopResourceReference) -> [Self] {
        guard alert.recoveredAt == nil, member.uid?.isEmpty == false, alert.members.contains(member) else { return [] }
        if member.kind == .nodes {
            return alert.triage == .pressure ? [.resource, .events] : [.events, .resource]
        }
        guard member.kind == .pods else { return [] }
        let previous = alert.logContainer(for: member, previous: true) != nil
        if alert.isMemoryFailure(for: member) {
            return previous ? [.resource, .previousLog, .events, .currentLog] : [.resource, .events, .currentLog]
        }
        switch alert.triage {
        case .image, .scheduling: return [.events, .resource]
        case .crash, .restarts:
            if ["CreateContainerConfigError", "CreateContainerError", "RunContainerError"].contains(alert.reason) {
                return [.events, .resource]
            }
            return previous ? [.previousLog, .events, .resource, .currentLog] : [.events, .currentLog, .resource]
        case .readiness:
            return alert.reason == "Unknown" ? [.resource, .events, .currentLog] : [.currentLog, .events, .resource]
        default: return [.resource, .events, .currentLog]
        }
    }
}

struct MenuBarResourceRoute: Equatable {
    let kind: DesktopResourceKind
    var warningsOnly = false

    var selecting: DesktopResourceReference?
    var showEvents = false
    var showYAML = false

    func isValid(in namespace: String) -> Bool {
        if showYAML && (kind != .pods || showEvents) { return false }
        guard let selecting else { return !showEvents && !showYAML }
        return selecting.kind == kind && selecting.uid?.isEmpty == false &&
            selecting.namespace == (kind.clusterScoped ? "" : namespace)
    }

    init(kind: DesktopResourceKind, warningsOnly: Bool = false, selecting: DesktopResourceReference? = nil,
         showEvents: Bool = false, showYAML: Bool = false) {
        self.showEvents = showEvents
        self.showYAML = showYAML
        self.selecting = selecting
        self.kind = kind
        self.warningsOnly = warningsOnly
    }

    init?(_ query: Query) {
        switch query {
        case .pods: self.init(kind: .pods)
        case .deployments: self.init(kind: .deployments)
        case .services: self.init(kind: .services)
        case .ingress: self.init(kind: .ingresses)
        case .claims: self.init(kind: .persistentvolumeclaims)
        case .nodes: self.init(kind: .nodes)
        case .autoscalers: self.init(kind: .horizontalpodautoscalers)
        case .events: self.init(kind: .events)
        case .warnings: self.init(kind: .events, warningsOnly: true)
        case .identity, .podMetrics, .nodeMetrics, .containers, .ports: return nil
        }
    }
}

enum MenuBarObservations {
    static func overlap(_ pod: HealthAlert, node: HealthAlert, end: Date) -> ClosedRange<Date>? {
        guard node.resource.kind == .nodes, node.recoveredAt == nil, pod.resource.kind == .pods,
              pod.recoveredAt == nil, pod.members.contains(where: { node.relatedPods.contains($0) }) else { return nil }
        let start = max(pod.since, node.since)
        return start <= end ? start...end : nil
    }

    static func gaps(_ samples: [HealthSample], from cutoff: Date, to now: Date, fallback: TimeInterval) -> [Int] {
        samples.indices.dropFirst().reversed().filter { index in
            let newer = samples[index], older = samples[index - 1]
            return newer.date > cutoff && newer.date <= now && newer.date > older.date &&
                !newer.joins(older, fallbackGap: fallback)
        }
    }
}

struct MenuBarMaintenanceChoice: Identifiable {
    let id = UUID()
    let preset: CommandPreset
    let scope: KubernetesLookupScope
    var localPort: Int?

    var action: MaintenanceAction? { MaintenanceAction(preset) }
    var kinds: [DesktopResourceKind] {
        preset.resourceKinds.compactMap { kind in DesktopResourceKind.allCases.first { $0.presetKind == kind } }
    }

    func request(for resource: DesktopResourceReference) -> MaintenanceRequest? {
        guard let action, kinds.contains(resource.kind), resource.namespace == scope.namespace,
              resource.uid?.isEmpty == false else { return nil }
        let input: MaintenanceInput = action == .forward
            ? .forward(local: localPort.map(String.init) ?? "", remote: "") : .value("")
        return .init(action: action, target: .init(connection: scope.connection, resource: resource), input: input,
                     workspaceNamespace: .named(scope.namespace))
    }
}

enum MenuBarCommandSearch {
    static func matches(_ query: String, in terms: [String]) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            terms.contains { $0.localizedStandardContains(String(word)) }
        }
    }
}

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
    let markerColor: DesktopScopeColor?

    init(preferences: Preferences, config: KubernetesConfig, kubeconfig: String? = nil,
         selection: MenuBarNamespaceSelection? = nil) {
        let settings = preferences.menuBar ?? MenuBarSettings()
        let context = config.selectedContext(for: preferences, kubeconfig: kubeconfig)
        let scope = context.map { config.preferenceScope(for: $0, kubeconfig: kubeconfig) }
        let environment = scope.flatMap { preferences.contextAlias(for: $0) } ?? context?.label
        let environmentDetails = context.flatMap { context in
            environment.map { $0 == context.name ? $0 : "\($0) (\(context.name))" }
        }
        let namespace: NamespacePresentation?
        if let context, let scope {
            let current = preferences.menuBarNamespace(for: context, scope: scope, selection: selection)
            let alias = preferences.namespaceAlias(for: current.name, in: scope)
            namespace = NamespacePresentation(name: current.name, alias: alias, source: current.source)
        } else {
            namespace = nil
        }
        // The dot belongs to the first visible scope, never to the AWS profile or brand icon.
        if let scope, settings.fields.contains(.environment) {
            markerColor = preferences.contextAppearance(in: scope).color
        } else if let scope, let namespace, settings.fields.contains(.namespace) {
            markerColor = preferences.namespaceAppearance(for: namespace.name, in: scope).color
        } else {
            markerColor = nil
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
        let colorDetail = markerColor.map { studioText("环境颜色：\($0.title)") }
        details = ([DeckBrand.name] + visible.map(\.1) + [colorDetail].compactMap { $0 }).joined(separator: "\n")
    }

    private static func shortened(_ value: String) -> String {
        let limit = 24
        return value.count <= limit ? value : String(value.prefix(11)) + "…" + String(value.suffix(12))
    }
}
