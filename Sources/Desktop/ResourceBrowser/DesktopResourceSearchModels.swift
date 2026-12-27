import Foundation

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
    private let fuzzyText: String

    init(_ text: String, mode: DesktopSearchMode, inverted: Bool) {
        self.text = text.trimmed
        self.mode = mode
        self.inverted = inverted
        fuzzyText = mode == .fuzzy ? self.text.lowercased() : ""
        expression = mode == .regex && !self.text.isEmpty && self.text.count <= 512 ? try? NSRegularExpression(pattern: self.text) : nil
    }

    var isInvalid: Bool { !text.isEmpty && mode == .regex && expression == nil }

    func matches(_ field: String) -> Bool {
        guard !text.isEmpty else { return true }
        guard !isInvalid else { return false }
        return containsMatch(field) != inverted
    }

    func matches(_ fields: [String]) -> Bool {
        guard !text.isEmpty else { return true }
        guard !isInvalid else { return false }
        return fields.contains(where: containsMatch) != inverted
    }

    private func containsMatch(_ field: String) -> Bool {
        switch mode {
        case .contains: return field.localizedStandardContains(text)
        case .regex:
            guard let expression else { return false }
            let range = NSRange(location: 0, length: field.utf16.count)
            return expression.rangeOfFirstMatch(in: field, range: range).location != NSNotFound
        case .fuzzy:
            var haystack = field.lowercased()[...]
            for character in fuzzyText {
                guard let index = haystack.firstIndex(of: character) else { return false }
                haystack = haystack[haystack.index(after: index)...]
            }
            return true
        }
    }
}

struct DesktopResourceSearchScope: Codable, Equatable, Sendable {
    private(set) var selection: Set<DesktopNamespace>

    init(_ namespace: DesktopNamespace) { selection = [namespace.isAggregate ? .all : namespace] }

    var namespaces: [DesktopNamespace] { selection.sorted { $0.title < $1.title } }

    func available(configuredNamespaces: [String], fallback: DesktopNamespace) -> Self {
        guard configuredNamespaces.isEmpty, selection.contains(where: \.isAggregate), !fallback.isAggregate else { return self }
        return .init(fallback)
    }

    func inventoryNamespaces(configuredNamespaces: [String]) -> [DesktopNamespace] {
        if selection.contains(where: \.isAggregate) { return configuredNamespaces.map(DesktopNamespace.named) }
        return namespaces
    }

    static func namedNamespace(_ input: String) -> DesktopNamespace? {
        let name = input.trimmed
        return KubernetesResourceKind.validNamespace(name) ? .named(name) : nil
    }

    mutating func set(_ namespace: DesktopNamespace, selected: Bool) {
        if !selected { selection.remove(namespace) }
        else if namespace.isAggregate { selection = [.all] }
        else {
            selection = selection.filter { !$0.isAggregate }
            selection.insert(namespace)
        }
    }
}

struct DesktopResourceSearchHistory: Codable, Equatable {
    static let storageKey = "desktop.resourceSearchHistory"

    struct Query: Codable, Equatable, Sendable {
        let kindValue: String?
        let allBuiltIns: Bool?
        let discoveredArgument: String?
        let scope: DesktopResourceSearchScope
        let name: String
        let labels: [DesktopResourceSearchInventory.Label]

        init(kind: DesktopResourceKind?, scope: DesktopResourceSearchScope, name: String,
             labels: [DesktopResourceSearchInventory.Label], allBuiltIns: Bool = false) {
            self.allBuiltIns = allBuiltIns ? true : nil
            if case .discovered(let api) = kind {
                discoveredArgument = api.argument
                kindValue = nil
            } else {
                discoveredArgument = nil
                kindValue = kind?.rawValue
            }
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
            kindValue == other.kindValue && allBuiltIns == other.allBuiltIns && discoveredArgument == other.discoveredArgument && scope == other.scope && name.lowercased() == other.name.lowercased()
                && Set(labels) == Set(other.labels)
        }
    }

    struct Entry: Codable, Equatable, Identifiable {
        var id = UUID()
        var context: DesktopContextKey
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

    static func dataByMigrating(_ data: Data, using migration: LegacyContextMigration) -> Data? {
        guard var history = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        let previous = history.entries
        history.entries = []
        for var entry in previous {
            if let scope = migration.destination(for: entry.context) { entry.context = scope }
            if entry.context.preferenceTarget != nil,
               history.entries.contains(where: { $0.context == entry.context && $0.query.matches(entry.query) }) { continue }
            history.entries.append(entry)
        }
        guard history.entries != previous else { return nil }
        return try? JSONEncoder().encode(history)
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

struct DesktopFinderInventoryPart: Sendable {
    let rows: [DesktopResourceRow]
    let ticket: DesktopInventoryAccess.Ticket
    let receivedAt: ContinuousClock.Instant?

    init(rows: [DesktopResourceRow], ticket: DesktopInventoryAccess.Ticket, receivedAt: ContinuousClock.Instant? = nil) {
        self.rows = rows
        self.ticket = ticket
        self.receivedAt = receivedAt
    }

    func isVisible(in scope: DesktopInventoryAccess.Scope, access: DesktopInventoryAccess) -> Bool {
        access.allows(scope) && access.ticket(for: scope) == ticket
    }
}

struct DesktopFinderInventoryCoverage {
    private(set) var parts: [DesktopInventoryAccess.Scope: DesktopFinderInventoryPart] = [:]
    private var confirmed: Set<DesktopInventoryAccess.Scope> = []

    mutating func retainAuthorized(in scopes: Set<DesktopInventoryAccess.Scope>, access: DesktopInventoryAccess) {
        parts = parts.filter { scopes.contains($0.key) && $0.value.isVisible(in: $0.key, access: access) }
        confirmed.formIntersection(parts.keys)
    }

    mutating func seed(_ part: DesktopFinderInventoryPart, for scope: DesktopInventoryAccess.Scope) {
        if parts[scope] == nil { parts[scope] = part }
    }

    mutating func confirm(_ part: DesktopFinderInventoryPart, for scope: DesktopInventoryAccess.Scope) {
        parts[scope] = part
        confirmed.insert(scope)
    }

    mutating func fail(_ scope: DesktopInventoryAccess.Scope, accessDenied: Bool) {
        confirmed.remove(scope)
        if accessDenied { parts[scope] = nil }
    }

    func covers(_ scopes: Set<DesktopInventoryAccess.Scope>, access: DesktopInventoryAccess) -> Bool {
        confirmedCount(in: scopes, access: access) == scopes.count
    }

    func confirmedCount(in scopes: Set<DesktopInventoryAccess.Scope>, access: DesktopInventoryAccess) -> Int {
        scopes.count { isConfirmed($0, access: access) }
    }

    func isConfirmed(_ scope: DesktopInventoryAccess.Scope, access: DesktopInventoryAccess) -> Bool {
        confirmed.contains(scope) && parts[scope]?.isVisible(in: scope, access: access) == true
    }
}

struct DesktopFinderResultPresentation: Equatable {
    let query: DesktopResourceSearchHistory.Query
    let matchCount: Int
    let hasFullCoverage: Bool
    let revalidating: Bool

    func showsMatchCount(preserving emptyQuery: DesktopResourceSearchHistory.Query?) -> Bool {
        query.isSearch && hasFullCoverage && (matchCount > 0 || !revalidating || emptyQuery == query)
    }

    func confirmedEmptyQuery(preserving previous: DesktopResourceSearchHistory.Query?) -> DesktopResourceSearchHistory.Query? {
        guard query.isSearch, matchCount == 0, hasFullCoverage, !revalidating || previous == query else { return nil }
        return query
    }
}

struct DesktopResourceSearchInventory: Sendable {
    static let commonKinds: [DesktopResourceKind] = [.pods, .deployments, .services]
    static let supportedKinds = commonKinds + DesktopResourceKind.allCases.filter { !commonKinds.contains($0) }

    static func queries(kinds: [DesktopResourceKind], namespaces: [DesktopNamespace]) -> [(kind: DesktopResourceKind, namespace: DesktopNamespace)] {
        kinds.flatMap { kind -> [(DesktopResourceKind, DesktopNamespace)] in
            if !kind.clusterScoped { return namespaces.map { (kind, $0) } }
            if kind == .namespaces {
                let names = namespaces.compactMap(\.name)
                if !names.isEmpty { return [(kind, .configured(names))] }
            }
            return [(kind, .all)]
        }
    }

    struct Label: Codable, Hashable, Sendable {
        let key: String
        let value: String

        var title: String { key + "=" + value }
    }

    // The authorized inventory already retains the resource rows. Keep only the
    // fields needed for matching, display and navigation in the sorted index.
    struct Hit: Sendable {
        let reference: DesktopResourceReference
        let labels: [String: String]
        let document: DesktopSearchDocument
        let presentationStatus: StudioStatus
        var namespace: String { reference.namespace }

        init(_ row: DesktopResourceRow) {
            reference = row.reference
            labels = row.labels
            document = .init(row)
            presentationStatus = row.presentationStatus
        }
    }

    struct Group: Identifiable, Sendable {
        let kind: DesktopResourceKind
        let rows: [Hit]

        var exact = false

        var id: String { (exact ? "exact-" : "partial-") + kind.rawValue }
    }

    struct KeyboardSelection: Sendable {
        let active: Hit?
        let exactMatchCount: Int

        init(rows: [Hit], name: String, highlighted: DesktopResourceReference?) {
            let name = DesktopSearchDocument.Filter(name).name
            var firstExact: Hit?
            var count = 0
            if !name.isEmpty {
                for row in rows where row.reference.name.lowercased() == name {
                    if firstExact == nil { firstExact = row }
                    count += 1
                }
            }
            active = highlighted.flatMap { target in rows.first { $0.reference == target } } ?? firstExact ?? rows.first
            exactMatchCount = count
        }
    }

    let labelValues: [String: [String]]
    let labelKeys: [String]
    private let rows: [Hit]

    init(_ rows: [DesktopResourceRow]) {
        var hits: [Hit] = []
        hits.reserveCapacity(rows.count)
        var values: [String: Set<String>] = [:]
        for row in rows {
            hits.append(Hit(row))
            for (key, value) in row.labels { values[key, default: []].insert(value) }
        }
        hits.sort(by: Self.precedes)
        self.rows = hits
        labelValues = values.mapValues { $0.sorted() }
        labelKeys = values.keys.sorted()
    }

    func matches(name: String, labels: [Label]) -> [Hit] {
        guard !name.trimmed.isEmpty || !labels.isEmpty else { return [] }
        let filter = DesktopSearchDocument.Filter(name)
        let name = filter.name
        let labels = labels + filter.labels
        var exact: [Hit] = []
        var partial: [Hit] = []
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { return [] }
            guard name.isEmpty || row.reference.name.lowercased().contains(name),
                  filter.namespace == nil || filter.namespace == row.namespace,
                  (filter.kind == nil || filter.accepts(row.reference.kind)), row.document.matches(filter) else { continue }
            guard labels.allSatisfy({ row.labels[$0.key] == $0.value }) else { continue }
            if row.reference.name.lowercased() == name { exact.append(row) }
            else { partial.append(row) }
        }
        return exact.isEmpty ? partial : exact + partial
    }

    func groups(name: String, labels: [Label]) -> [Group] {
        Self.groups(in: [self], name: name, labels: labels)
    }

    static func groups(in inventories: [Self], name: String, labels: [Label]) -> [Group] {
        let matchesByKind = Dictionary(grouping: inventories.lazy.flatMap { $0.matches(name: name, labels: labels) }, by: \.reference.kind)
        let term = DesktopSearchDocument.Filter(name).name
        let extra = matchesByKind.keys.filter { $0.group == .discovered }.sorted { $0.rawValue < $1.rawValue }
        return (supportedKinds + extra).compactMap { kind in
            guard let matches = matchesByKind[kind], !Task.isCancelled else { return nil }
            let ordered = inventories.count == 1 ? matches : matches.sorted { lhs, rhs in
                let leftExact = lhs.reference.name.lowercased() == term
                let rightExact = rhs.reference.name.lowercased() == term
                if leftExact != rightExact { return leftExact }
                return precedes(lhs, rhs)
            }
            return Group(kind: kind, rows: ordered)
        }
    }

    // Keep the visible order and the keyboard order identical even when another
    // kind has many prefix matches before the only exact match.
    static func rankedGroups(in inventories: [Self], name: String, labels: [Label]) -> [Group] {
        let grouped = groups(in: inventories, name: name, labels: labels)
        let term = DesktopSearchDocument.Filter(name).name
        guard !term.isEmpty else { return grouped }
        var exact: [Group] = []
        var partial: [Group] = []
        for group in grouped {
            let prefix = group.rows.prefix { $0.reference.name.lowercased() == term }
            if !prefix.isEmpty { exact.append(Group(kind: group.kind, rows: Array(prefix), exact: true)) }
            if prefix.isEmpty { partial.append(group) }
            else if prefix.count < group.rows.count {
                partial.append(Group(kind: group.kind, rows: Array(group.rows.dropFirst(prefix.count))))
            }
        }
        return exact + partial
    }

    private static func precedes(_ lhs: Hit, _ rhs: Hit) -> Bool {
        if lhs.reference.name != rhs.reference.name { return lhs.reference.name < rhs.reference.name }
        return lhs.namespace < rhs.namespace
    }
}
