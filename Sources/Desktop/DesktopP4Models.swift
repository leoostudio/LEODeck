import Foundation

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

struct DesktopResourceSearchScope: Codable, Equatable {
    private(set) var selection: Set<DesktopNamespace>

    init(_ namespace: DesktopNamespace) { selection = [namespace] }

    var namespaces: [DesktopNamespace] { selection.sorted { $0.title < $1.title } }

    mutating func set(_ namespace: DesktopNamespace, selected: Bool) {
        if !selected { selection.remove(namespace) }
        else if namespace == .all { selection = [.all] }
        else {
            selection.remove(.all)
            selection.insert(namespace)
        }
    }
}

struct DesktopResourceSearchHistory: Codable, Equatable {
    static let storageKey = "desktop.resourceSearchHistory"

    struct Query: Codable, Equatable {
        let kindValue: String?
        let scope: DesktopResourceSearchScope
        let name: String
        let labels: [DesktopResourceSearchInventory.Label]

        init(kind: DesktopResourceKind?, scope: DesktopResourceSearchScope, name: String,
             labels: [DesktopResourceSearchInventory.Label]) {
            kindValue = kind?.rawValue
            self.scope = scope
            self.name = name.trimmed
            self.labels = labels
        }

        var kind: DesktopResourceKind? { kindValue.flatMap(DesktopResourceKind.init(rawValue:)) }

        var isSearch: Bool {
            (!name.isEmpty || !labels.isEmpty) && !scope.selection.isEmpty
                && (kindValue == nil || kind.map(DesktopResourceSearchInventory.supportedKinds.contains) == true)
        }

        fileprivate func matches(_ other: Query) -> Bool {
            kindValue == other.kindValue && scope == other.scope && name.lowercased() == other.name.lowercased()
                && Set(labels) == Set(other.labels)
        }
    }

    struct Entry: Codable, Equatable, Identifiable {
        var id = UUID()
        let context: DesktopContextKey
        let query: Query
    }

    private var entries: [Entry] = []

    init() {}

    init(data: Data) {
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    static func dataByRecording(_ query: Query, in context: DesktopContextKey, from data: Data) -> Data? {
        let previous = Self(data: data)
        var updated = previous
        updated.record(query, in: context)
        guard updated != previous else { return nil }
        return try? JSONEncoder().encode(updated)
    }

    func entries(in context: DesktopContextKey) -> [Entry] {
        entries.filter { $0.context == context && $0.query.isSearch }
    }

    mutating func record(_ query: Query, in context: DesktopContextKey) {
        guard query.isSearch else { return }
        if let index = entries.firstIndex(where: { $0.context == context && $0.query.matches(query) }) {
            if index == 0 { return }
            let entry = entries.remove(at: index)
            entries.insert(entry, at: 0)
        } else {
            entries.insert(Entry(context: context, query: query), at: 0)
            if entries.count > 20 { entries.removeLast(entries.count - 20) }
        }
    }
}

struct DesktopResourceSearchInventory: Sendable {
    static let supportedKinds: [DesktopResourceKind] = [.pods, .deployments, .services]

    struct Label: Codable, Hashable {
        let key: String
        let value: String

        var title: String { key + "=" + value }
    }

    struct Group: Identifiable {
        let kind: DesktopResourceKind
        let rows: [DesktopResourceRow]

        var id: DesktopResourceKind { kind }
    }

    let labelValues: [String: [String]]
    let labelKeys: [String]
    private let rows: [DesktopResourceRow]

    init(_ rows: [DesktopResourceRow]) {
        self.rows = rows.sorted { lhs, rhs in
            if lhs.reference.name != rhs.reference.name { return lhs.reference.name < rhs.reference.name }
            return lhs.namespace < rhs.namespace
        }
        var values: [String: Set<String>] = [:]
        for row in rows {
            for (key, value) in row.labels { values[key, default: []].insert(value) }
        }
        labelValues = values.mapValues { $0.sorted() }
        labelKeys = values.keys.sorted()
    }

    func matches(name: String, labels: [Label]) -> [DesktopResourceRow] {
        let name = name.trimmed.lowercased()
        guard !name.isEmpty || !labels.isEmpty else { return [] }
        var exact: [DesktopResourceRow] = []
        var partial: [DesktopResourceRow] = []
        for row in rows where name.isEmpty || row.reference.name.contains(name) {
            guard labels.allSatisfy({ row.labels[$0.key] == $0.value }) else { continue }
            if row.reference.name == name { exact.append(row) }
            else { partial.append(row) }
        }
        return exact + partial
    }

    func groups(name: String, labels: [Label]) -> [Group] {
        let matchesByKind = Dictionary(grouping: matches(name: name, labels: labels), by: \.reference.kind)
        return Self.supportedKinds.compactMap { kind in
            matchesByKind[kind].map { Group(kind: kind, rows: $0) }
        }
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
