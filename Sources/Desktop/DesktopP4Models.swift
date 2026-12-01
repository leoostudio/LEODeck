import Foundation

struct DesktopContextKey: Codable, Equatable, Sendable {
    let kubeconfig: String
    let context: String
    let cluster: String?
    let user: String?

    init(_ connection: DesktopConnection) {
        kubeconfig = connection.environment["KUBECONFIG"] ?? EnvironmentFiles.defaultKubeconfig
        context = connection.context.name
        cluster = connection.context.context.cluster
        user = connection.context.context.user
    }
}

struct DesktopForwardPreset: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let scope: DesktopContextKey
    let kind: String
    let resource: String
    let namespace: String
    let title: String
    let local: String
    let remote: String

    init(id: UUID = UUID(), target: MaintenanceTarget, title: String, ports: ForwardPorts) {
        self.id = id
        scope = DesktopContextKey(target.connection)
        kind = target.resource.kind.rawValue
        resource = target.resource.name
        namespace = target.resource.namespace
        self.title = title
        local = ports.local.map(String.init) ?? ""
        remote = ports.remote
    }

    func matches(_ target: MaintenanceTarget) -> Bool {
        scope == DesktopContextKey(target.connection) && namespace == target.resource.namespace
            && kind == target.resource.kind.rawValue && resource == target.resource.name
    }
}

enum DesktopSearchMode: String, CaseIterable, Identifiable, Sendable {
    case contains, fuzzy, regex

    var id: Self { self }
    var title: String {
        switch self {
        case .contains: studioText("包含")
        case .fuzzy: studioText("模糊匹配")
        case .regex: studioText("正则表达式")
        }
    }
}

struct DesktopResourceSearch {
    let text: String
    let mode: DesktopSearchMode
    let inverted: Bool
    private let expression: NSRegularExpression?

    init(_ text: String, mode: DesktopSearchMode, inverted: Bool) {
        self.text = text.trimmed
        self.mode = mode
        self.inverted = inverted
        expression = mode == .regex && self.text.count <= 512 ? try? NSRegularExpression(pattern: self.text) : nil
    }

    var isInvalid: Bool { !text.isEmpty && mode == .regex && expression == nil }

    func matches(_ fields: [String]) -> Bool {
        guard !text.isEmpty else { return true }
        guard !isInvalid else { return false }
        let match = fields.contains { field in
            switch mode {
            case .contains: return field.localizedStandardContains(text)
            case .regex:
                return expression?.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)) != nil
            case .fuzzy:
                var haystack = field.lowercased()[...]
                for character in text.lowercased() {
                    guard let index = haystack.firstIndex(of: character) else { return false }
                    haystack = haystack[haystack.index(after: index)...]
                }
                return true
            }
        }
        return inverted ? !match : match
    }
}

struct DesktopResourceColumn: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case namespace, status, ready, restarts, node, cpu, memory, summary, created, field
        var title: String {
            switch self {
            case .namespace: studioText("命名空间")
            case .status: studioText("状态")
            case .ready: studioText("就绪")
            case .restarts: studioText("重启")
            case .node: studioText("节点")
            case .cpu: "CPU"
            case .memory: studioText("内存")
            case .summary: studioText("摘要")
            case .created: studioText("创建时间")
            case .field: studioText("资源字段")
            }
        }
    }

    let kind: Kind
    var name: String? = nil
    var path: String? = nil
    var visible = true
    var id: String { kind == .field ? "field:" + (path ?? "") : kind.rawValue }
    var title: String { kind == .field ? name ?? kind.title : kind.title }

    var preferredWidth: CGFloat {
        switch kind {
        case .ready, .restarts: 52
        case .cpu, .memory: 56
        case .status: 168
        case .namespace: 92
        case .node, .created, .field: 110
        case .summary: 140
        }
    }
}

struct DesktopColumnLayout: Codable, Equatable, Sendable {
    let scope: DesktopContextKey
    let resource: String
    var columns: [DesktopResourceColumn]

    static func defaults(_ kind: DesktopResourceKind, status: Bool = true, details: Bool = true, age: Bool = true)
        -> [DesktopResourceColumn] {
        let resourceFields: [DesktopResourceColumn.Kind] = kind == .pods ? [.ready, .restarts, .node, .cpu, .memory] : [.summary]
        return ([.namespace, .status] + resourceFields + [.created]).map { kind in
            .init(kind: kind, visible: kind == .namespace || (kind == .status ? status : kind == .created ? age : details))
        }
    }

    static func resourceKey(_ kind: DesktopResourceKind) -> String {
        if case .discovered(let api) = kind { return api.groupVersion + "/" + api.name }
        return kind.apiGroup + "/" + kind.rawValue
    }

    static let minimumNameWidth: CGFloat = 142
    static let batchColumnWidth: CGFloat = 40

    static func fitting(_ columns: [DesktopResourceColumn], width: CGFloat, batchMode: Bool)
        -> (columns: [DesktopResourceColumn], nameWidth: CGFloat) {
        let priorities: [DesktopResourceColumn.Kind] = [.namespace, .status, .ready, .restarts]
        // The native table adds space between cells and at the edges of the header.
        let columnSpacing: CGFloat = 18
        let batchWidth = batchMode ? batchColumnWidth + columnSpacing : 0
        let nameAndDataWidth = width - 12 - columnSpacing - batchWidth
        let reservedNameWidth = width < 420 ? minimumNameWidth : 180
        var remaining = nameAndDataWidth - reservedNameWidth
        var included: Set<DesktopResourceColumn.ID> = []
        let ordered = priorities.flatMap { kind in columns.filter { $0.kind == kind } }
            + columns.filter { !priorities.contains($0.kind) }
        for column in ordered {
            let cost = column.preferredWidth + columnSpacing
            guard remaining >= cost else { continue }
            included.insert(column.id)
            remaining -= cost
        }
        return (columns.filter { included.contains($0.id) }, max(minimumNameWidth, reservedNameWidth + remaining))
    }
}

struct DesktopTableSort: SortComparator {
    var column: DesktopResourceColumn? = nil
    var order: SortOrder = .forward

    func compare(_ lhs: DesktopResourceRow, _ rhs: DesktopResourceRow) -> ComparisonResult {
        compare(lhs, rhs, leftMetrics: nil, rightMetrics: nil)
    }

    func compare(_ lhs: DesktopResourceRow, _ rhs: DesktopResourceRow,
                 leftMetrics: DesktopCompute?, rightMetrics: DesktopCompute?) -> ComparisonResult {
        let result: ComparisonResult
        switch column?.kind {
        case nil: result = lhs.name.localizedStandardCompare(rhs.name)
        case .namespace: result = lhs.namespace.localizedStandardCompare(rhs.namespace)
        case .status: result = lhs.presentationStatus.title.localizedStandardCompare(rhs.presentationStatus.title)
        case .ready: result = lhs.ready.localizedStandardCompare(rhs.ready)
        case .restarts: result = lhs.restarts == rhs.restarts ? .orderedSame : lhs.restarts < rhs.restarts ? .orderedAscending : .orderedDescending
        case .node: result = (lhs.node ?? "").localizedStandardCompare(rhs.node ?? "")
        case .summary: result = lhs.summary.localizedStandardCompare(rhs.summary)
        case .created: result = lhs.created.localizedStandardCompare(rhs.created)
        case .field:
            let path = column?.path ?? ""
            result = (lhs.tableField(path) ?? "").localizedStandardCompare(rhs.tableField(path) ?? "")
        case .cpu, .memory:
            let left = (column?.kind == .cpu ? leftMetrics?.cpu : leftMetrics?.memory).flatMap(DesktopCompute.quantity)
            let right = (column?.kind == .cpu ? rightMetrics?.cpu : rightMetrics?.memory).flatMap(DesktopCompute.quantity)
            result = left == right ? .orderedSame : (left ?? -1) < (right ?? -1) ? .orderedAscending : .orderedDescending
        }
        guard order == .reverse, result != .orderedSame else { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}
