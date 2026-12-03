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

    static func namedNamespace(_ input: String) -> DesktopNamespace? {
        let name = input.trimmed
        return KubernetesResourceKind.validNamespace(name) ? .named(name) : nil
    }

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

    struct KeyboardSelection {
        let active: DesktopResourceRow?
        let exactMatchCount: Int

        init(rows: [DesktopResourceRow], name: String, highlighted: DesktopResourceReference?) {
            let name = name.trimmed.lowercased()
            let exact = name.isEmpty ? [] : rows.filter { $0.reference.name == name }
            active = highlighted.flatMap { target in rows.first { $0.reference == target } } ?? exact.first ?? rows.first
            exactMatchCount = exact.count
        }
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
