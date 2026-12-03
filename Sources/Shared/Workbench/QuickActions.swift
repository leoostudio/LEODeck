import Foundation

enum QuickAction: Hashable, Codable, Sendable {
    case query(Query)
    case preset(CommandPreset)
    case favorite(UUID)
    case configuration
    case sessions

    var decoration: (title: String, icon: String) {
        switch self {
        case .query(let query): (query.title, query.icon)
        case .preset(let preset): (preset.title, preset.icon)
        case .favorite: (studioText("自定义命令"), "bookmark")
        case .configuration: (studioText("配置管理"), "square.stack")
        case .sessions: (studioText("日志与会话"), "rectangle.bottomthird.inset.filled")
        }
    }

    @MainActor
    func title(in model: WorkbenchModel) -> String {
        if case .favorite(let id) = self,
           let favorite = model.preferences.favorites.first(where: { $0.id == id }) { return favorite.title }
        return decoration.title
    }
}

enum QuickActionCategory: CaseIterable, Identifiable {
    case resources, troubleshooting, maintenance, local, aws, favorites

    var id: Self { self }

    var title: String {
        switch self {
        case .resources: studioText("资源与指标")
        case .troubleshooting: studioText("排障")
        case .maintenance: studioText("发布与维护")
        case .local: studioText("本机")
        case .aws: studioText("AWS / EKS 集成")
        case .favorites: studioText("我的命令")
        }
    }

    var builtIns: [QuickAction] {
        switch self {
        case .resources:
            [.configuration] + [Query.pods, .deployments, .services, .ingress, .autoscalers,
                                 .claims, .nodes, .podMetrics, .nodeMetrics].map(QuickAction.query)
        case .troubleshooting:
            [Query.events, .warnings].map(QuickAction.query)
                + [CommandPreset.describePod, .logs, .previousLogs, .shell, .forward, .k9s].map(QuickAction.preset)
                + [.sessions]
        case .maintenance:
            [CommandPreset.rolloutStatus, .rolloutHistory, .restart, .scale, .rollback].map(QuickAction.preset)
        case .local:
            [Query.containers, .ports].map(QuickAction.query)
        case .aws:
            [.query(.identity), .preset(.login)]
        case .favorites: []
        }
    }
}

enum QuickActionDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    case desktop, panel, terminal

    var id: Self { self }

    var title: String {
        switch self {
        case .desktop: studioText("桌面工作台")
        case .panel: studioText("快操作面板")
        case .terminal: "Terminal"
        }
    }
}

struct QuickActionItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var action: QuickAction
    var destination: QuickActionDestination?
    var logRange: PodLogRange?
    var localPort: Int?
}

struct QuickActionGroup: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var defaultTitle: String?
    var items: [QuickActionItem] = []

    var title: String {
        if !name.trimmed.isEmpty { return name.trimmed }
        return defaultTitle.map { StudioTranslations.lookup($0) } ?? studioText("未命名分组")
    }
}

struct QuickActionLayout: Codable, Equatable, Sendable {
    var columns = 2
    var groups: [QuickActionGroup]

    static let standard = QuickActionLayout(groups: [
        QuickActionGroup(defaultTitle: "排障", items: [
            QuickActionItem(action: .query(.pods)),
            QuickActionItem(action: .preset(.logs), destination: .desktop),
            QuickActionItem(action: .preset(.previousLogs), destination: .desktop),
            QuickActionItem(action: .query(.warnings)),
            QuickActionItem(action: .preset(.forward), destination: .desktop),
            QuickActionItem(action: .preset(.k9s)),
        ]),
    ])

    mutating func move(_ itemID: UUID, to groupID: UUID, before target: UUID? = nil) {
        guard itemID != target,
              let source = groups.firstIndex(where: { $0.items.contains { $0.id == itemID } }),
              let destination = groups.firstIndex(where: { $0.id == groupID }),
              let index = groups[source].items.firstIndex(where: { $0.id == itemID }) else { return }
        let item = groups[source].items.remove(at: index)
        let insertion = target.flatMap { id in groups[destination].items.firstIndex { $0.id == id } }
        groups[destination].items.insert(item, at: insertion ?? groups[destination].items.endIndex)
    }

    mutating func moveGroup(_ id: UUID, before target: UUID) {
        guard id != target, let source = groups.firstIndex(where: { $0.id == id }),
              let destination = groups.firstIndex(where: { $0.id == target }) else { return }
        let group = groups.remove(at: source)
        groups.insert(group, at: source < destination ? destination - 1 : destination)
    }
}
