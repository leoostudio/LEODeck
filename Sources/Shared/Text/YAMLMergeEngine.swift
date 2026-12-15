import Foundation

/// JSON spellings preserve the difference between an absent field (nil), a
/// literal null, and strings such as "null". IDs are independent of list indices.
struct YAMLMergeChange: Identifiable, Sendable {
    let id: String
    let path: String
    let base: String?
    let local: String?
    let remote: String?
}

/// Inputs are parsed JSON objects, after the editor's YAML and identity checks.
/// The plan is immutable, so toggling a choice never mutates an earlier draft.
struct YAMLMergeEngine: Sendable {
    let conflicts: [YAMLMergeChange]
    let automatic: [YAMLMergeChange]
    let remoteOnly: [YAMLMergeChange]
    /// Includes matching edits on both sides. A subsequent paste can undo
    /// those server changes even though the initial merge needed no choice.
    let remotePaths: Set<String>
    private let plan: Node

    init(base: Data, local: Data, remote: Data) throws {
        let original = try Self.object(base)
        let draft = try Self.object(local)
        let latest = remote == base ? original : try Self.object(remote)
        var builder = Builder(podSpec: Self.podSpec(in: original))
        plan = try builder.merge(original, draft, latest, at: Path())
        conflicts = builder.conflicts
        automatic = builder.automatic
        remoteOnly = builder.remoteOnly
        remotePaths = builder.remotePaths
    }

    /// Unselected conflicts use the latest value for the editable preview.
    func merged(takingLocal ids: Set<String>) throws -> Data {
        guard let object = try plan.resolved(ids) else { throw CocoaError(.propertyListReadCorrupt) }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func differences(from old: Data, to new: Data) throws -> [YAMLMergeChange] {
        try Self(base: old, local: new, remote: old).automatic
    }

    /// NSDictionary can hold two byte-distinct JSON keys which Swift String
    /// treats as equal. Check before bridging any level, including array items.
    static func object(_ data: Data) throws -> [String: Any] {
        let raw = try JSONSerialization.jsonObject(with: data)
        if data.contains(where: { $0 >= 0x80 || $0 == 0x5c }) {
            try validateKeys(raw)
        }
        guard let object = raw as? [String: Any] else { throw ConfigurationFailure.invalidYAML }
        return object
    }

    private static func validateKeys(_ raw: Any) throws {
        if let map = raw as? NSDictionary {
            var keys = Set<String>()
            for (key, child) in map {
                guard let key = key as? String, keys.insert(key).inserted else {
                    throw ConfigurationFailure.unicodeKeyCollision
                }
                try validateKeys(child)
            }
        } else if let list = raw as? NSArray {
            for child in list { try validateKeys(child) }
        }
    }

    /// Paths in a JSON patch must use the exact UTF-8 spelling on the server.
    static func distinctKeys(_ maps: [String: Any]...) throws -> [String] {
        var keys = Set<String>()
        for map in maps {
            for key in map.keys {
                let (inserted, existing) = keys.insert(key)
                guard inserted || existing.utf8.elementsEqual(key.utf8) else {
                    throw ConfigurationFailure.unicodeKeyCollision
                }
            }
        }
        return keys.sorted()
    }

    // Avoid inferring merge semantics from similarly named fields in custom resources.
    private static func podSpec(in object: [String: Any]) -> String? {
        switch (object["apiVersion"] as? String, object["kind"] as? String) {
        case ("v1", "Pod"): return "/spec"
        case ("apps/v1", "Deployment"), ("apps/v1", "StatefulSet"), ("apps/v1", "DaemonSet"),
             ("apps/v1", "ReplicaSet"), ("batch/v1", "Job"), ("v1", "ReplicationController"):
            return "/spec/template/spec"
        case ("batch/v1", "CronJob"): return "/spec/jobTemplate/spec/template/spec"
        default: return nil
        }
    }

    private struct Path {
        var id = ""
        var display = ""
        var isContainer = false
        var isEnvironment = false

        func child(_ key: String, named: Bool = false, container: Bool = false) -> Self {
            let escaped = key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
            let token = named ? "@name=" + escaped : escaped
            let label: String
            if named {
                label = "[name=" + key + "]"
            } else if key.isEmpty || key.contains(where: { ".[]".contains($0) }) {
                label = "[" + String(reflecting: key) + "]"
            } else {
                label = (display.isEmpty ? "" : ".") + key
            }
            return Self(id: id + "/" + token, display: display + label, isContainer: container,
                        isEnvironment: isContainer && key == "env")
        }
    }

    private enum Node: Sendable {
        case object([String: Node])
        case list([Node])
        case value(Data?)
        case choice(YAMLMergeChange)

        func resolved(_ ids: Set<String>) throws -> Any? {
            switch self {
            case .object(let fields): return try fields.compactMapValues { try $0.resolved(ids) }
            case .list(let entries): return try entries.compactMap { try $0.resolved(ids) }
            case .value(let data):
                return try data.map { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
            case .choice(let change):
                let selected = ids.contains(change.id) ? change.local : change.remote
                return try selected.map { try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) }
            }
        }
    }

    private struct NamedList {
        var names: [String] = []
        var items: [String: [String: Any]] = [:]

        init?(_ value: Any?) {
            guard let list = value as? [[String: Any]] else { return nil }
            for item in list {
                guard let name = item["name"] as? String, !name.isEmpty, items[name] == nil else { return nil }
                names.append(name)
                items[name] = item
            }
        }
    }

    private struct Builder {
        let podSpec: String?
        var automatic: [YAMLMergeChange] = []
        var remoteOnly: [YAMLMergeChange] = []
        var conflicts: [YAMLMergeChange] = []
        var remotePaths: Set<String> = []

        mutating func merge(_ base: Any?, _ local: Any?, _ remote: Any?, at path: Path) throws -> Node {
            try Task.checkCancellation()
            // Two additions to the same missing object have no shared base.
            // Combining their children can manufacture a third configuration
            // neither author intended. Metadata maps are independent per key.
            let metadataMap = path.id == "/metadata/labels" || path.id == "/metadata/annotations"
            if let left = local as? [String: Any], let right = remote as? [String: Any],
               let old = base as? [String: Any] ?? (base == nil && metadataMap ? [:] : nil) {
                var fields: [String: Node] = [:]
                for key in try YAMLMergeEngine.distinctKeys(old, left, right) {
                    fields[key] = try merge(old[key], left[key], right[key], at: path.child(key))
                }
                return .object(fields)
            }

            let containers = podSpec.map { prefix in
                ["containers", "initContainers", "ephemeralContainers"].contains { path.id == prefix + "/" + $0 }
            } ?? false
            if containers || path.isEnvironment,
               let old = NamedList(base), let left = NamedList(local), let right = NamedList(remote),
               let order = Self.order(old, left, right) {
                var entries: [Node] = []
                for name in order {
                    let member = path.child(name, named: true, container: containers)
                    entries.append(try merge(old.items[name], left.items[name], right.items[name], at: member))
                }
                return .list(entries)
            }
            return try leaf(base, local, remote, at: path)
        }

        /// Preserve the exact order from the side that inserted members. When
        /// both lists only remove entries, the original order also gives a
        /// deleted item its correct position if a modify/delete conflict is kept.
        /// Reorders, ambiguous insertions and duplicate names are atomic.
        private static func order(_ base: NamedList, _ local: NamedList, _ remote: NamedList) -> [String]? {
            let old = base.names
            // Distinct UTF-8 names cannot identify the same list member.
            for name in old {
                for items in [local.items, remote.items] {
                    if let index = items.index(forKey: name), !items[index].key.utf8.elementsEqual(name.utf8) { return nil }
                }
            }
            // Both sides inserted the same names at the same positions. Keep
            // the agreed order and resolve competing additions per member.
            if local.names.count > old.count, local.names == remote.names,
               zip(local.names, remote.names).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }),
               local.names.filter({ base.items[$0] != nil }) == old { return local.names }
            if old.filter({ local.items[$0] != nil }) == local.names,
               old.filter({ remote.items[$0] != nil }) == remote.names {
                return old
            }
            if local.names == old, remote.names.filter({ base.items[$0] != nil }) == old { return remote.names }
            if remote.names == old, local.names.filter({ base.items[$0] != nil }) == old { return local.names }
            return nil
        }

        mutating func leaf(_ base: Any?, _ local: Any?, _ remote: Any?, at path: Path) throws -> Node {
            func encode(_ value: Any?) throws -> Data? {
                try value.map {
                    try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
                }
            }
            func text(_ value: Data?) -> String? { value.map { String(decoding: $0, as: UTF8.self) } }
            let left = try encode(local), right = try encode(remote)
            let old = try encode(base)
            if old != right { remotePaths.insert(path.id) }
            guard left != right else { return .value(right) }
            let change = YAMLMergeChange(id: path.id, path: path.display, base: text(old), local: text(left), remote: text(right))
            if old == right {
                automatic.append(change)
                return .value(left)
            }
            if old == left {
                remoteOnly.append(change)
                return .value(right)
            }
            conflicts.append(change)
            return .choice(change)
        }
    }
}
