import CoreFoundation
import Foundation

struct DesktopCustomResourceCondition: Identifiable, Equatable, Sendable {
    let type: String
    let status: String
    let reason: String
    let message: String
    let lastTransitionTime: String
    let observedGeneration: Int?
    let parent: String?
    private let parentIndex: Int?

    var id: String { parentIndex.map { "\($0)/\(type)" } ?? type }

    fileprivate static func read(_ state: [String: Any], parent: String? = nil, parentIndex: Int? = nil) -> [Self] {
        let conditions = state["conditions"] as? [[String: Any]] ?? []
        var types: Set<String> = []
        return conditions.compactMap { condition in
            guard let type = condition["type"] as? String, !type.isEmpty, types.insert(type).inserted else { return nil }
            return .init(type: type, status: condition["status"] as? String ?? "",
                         reason: condition["reason"] as? String ?? "", message: condition["message"] as? String ?? "",
                         lastTransitionTime: condition["lastTransitionTime"] as? String ?? "",
                         observedGeneration: condition["observedGeneration"] as? Int ?? state["observedGeneration"] as? Int,
                         parent: parent, parentIndex: parentIndex)
        }
    }

    fileprivate static func instanceConditions(_ state: [String: Any], namespace: String) -> [Self] {
        let parents = state["parents"] as? [[String: Any]] ?? []
        return read(state) + parents.enumerated().flatMap { index, parent in
            let reference = parent["parentRef"] as? [String: Any] ?? [:]
            let name = reference["name"] as? String ?? ""
            let scope = reference["namespace"] as? String ?? namespace
            let section = reference["sectionName"] as? String ?? ""
            let label = [scope, name, section].filter { !$0.isEmpty }.joined(separator: "/")
            return read(parent, parent: name.isEmpty ? nil : label, parentIndex: index)
        }
    }
}

enum DesktopCustomResourceHealth: String, CaseIterable, Identifiable, Sendable {
    case ready, progressing, failed, unknown

    var id: Self { self }

    var presentation: StudioStatus {
        switch self {
        case .ready: .init(title: studioText("就绪"), severity: .healthy)
        case .progressing: .init(title: studioText("进行中"), severity: .attention)
        case .failed: .init(title: studioText("异常"), severity: .failure)
        case .unknown: .init(title: studioText("未知"), severity: .neutral)
        }
    }

    var symbol: String {
        switch self {
        case .ready: "checkmark.circle"
        case .progressing: "clock"
        case .failed: "exclamationmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    private static let readiness: Set<String> = ["ready", "available", "accepted", "programmed", "resolvedrefs", "healthy"]
    private static let failures: Set<String> = ["degraded", "failed", "stalled", "error"]
    private static let progress: Set<String> = ["progressing", "reconciling", "issuing", "pending", "terminating"]
    private static let failureReasons: Set<String> = [
        "failed", "error", "rejected", "issuancefailed", "reconciliationfailed", "installfailed", "upgradefailed",
        "backendnotfound", "invalidkind", "refnotpermitted", "unsupportedvalue", "noparent", "nomatchingparent"
    ]

    static func read(_ object: [String: Any]) -> Self {
        let metadata = object["metadata"] as? [String: Any] ?? [:]
        if let timestamp = metadata["deletionTimestamp"] as? String, !timestamp.isEmpty { return .progressing }
        let generation = metadata["generation"] as? Int
        let state = object["status"] as? [String: Any] ?? [:]
        let observed = state["observedGeneration"] as? Int
        let summary = classify(state, generation: generation, observed: observed)
        guard summary == .unknown, let parents = state["parents"] as? [[String: Any]], !parents.isEmpty else {
            return summary
        }
        // Gateway routes publish their conditions independently for each attached parent.
        let parentStates = parents.map { classify($0, generation: generation, observed: observed) }
        if parentStates.contains(.failed) { return .failed }
        if parentStates.contains(.progressing) { return .progressing }
        return parentStates.allSatisfy { $0 == .ready } ? .ready : .unknown
    }

    private static func classify(_ state: [String: Any], generation: Int?, observed: Int?) -> Self {
        let conditions = state["conditions"] as? [[String: Any]] ?? []
        var ready = false
        var unverified = false
        var progressing = false
        for condition in conditions {
            guard let type = (condition["type"] as? String)?.lowercased(),
                  let status = (condition["status"] as? String)?.lowercased() else { continue }
            let isReadiness = readiness.contains(type)
            let conditionGeneration = condition["observedGeneration"] as? Int ?? observed
            if let generation, let conditionGeneration, conditionGeneration != generation {
                if isReadiness { unverified = true }
                continue
            }
            let reason = (condition["reason"] as? String)?.lowercased() ?? ""
            if status == "true", failures.contains(type) { return .failed }
            if status == "true", progress.contains(type) { progressing = true }
            guard isReadiness else { continue }
            if status == "true" { ready = true }
            else {
                unverified = true
                if status == "false", failureReasons.contains(reason) { return .failed }
                if status == "false", progress.contains(reason) { progressing = true }
            }
        }
        if progressing { return .progressing }
        return ready && !unverified ? .ready : .unknown
    }
}

struct DesktopCustomResourceDetail: Sendable {
    struct Owner: Identifiable, Sendable {
        let kind: String
        let name: String
        let apiVersion: String
        let uid: String
        let controller: Bool

        var id: String { uid }
    }

    let row: DesktopResourceRow
    let yaml: String
    let conditions: [DesktopCustomResourceCondition]
    let owners: [Owner]
    let health: DesktopCustomResourceHealth
    let columnValues: [String: String]
    var generation: Int?
    var observedGeneration: Int?

    var generationNotes: [String] {
        guard let generation else { return [] }
        var result = ["metadata.generation · " + String(generation)]
        if let observedGeneration { result.append("status.observedGeneration · " + String(observedGeneration)) }
        for item in conditions {
            guard let observed = item.observedGeneration else { continue }
            let identity = [item.parent, item.type].compactMap { $0 }.joined(separator: " / ")
            result.append(identity + " · observedGeneration " + String(observed))
        }
        if ([observedGeneration] + conditions.map(\.observedGeneration)).compactMap({ $0 }).contains(where: { $0 != generation }) {
            result.append(studioText("存在与当前代次不一致的观测。请对照各条件的转换时间，不能据此推断持续时长。"))
        }
        return result
    }
}

struct DesktopCustomResourceCatalog: Sendable {
    enum Source: String, Sendable {
        case customDefinition, builtIn, discovered
    }

    struct PrinterColumn: Identifiable, Hashable, Sendable {
        let name: String
        let type: String
        let jsonPath: String
        let description: String
        let priority: Int

        var id: String { name }

        fileprivate var reportsStatus: Bool { jsonPath.hasPrefix(".status.") }
    }

    struct SchemaField: Identifiable, Hashable, Sendable {
        let path: String
        let type: String
        let required: Bool
        let description: String
        let defaultValue: String?

        var id: String { path }

        // Schema arrays use [] regardless of the instance index. Never select a sibling.
        static func lookup(_ query: String, in fields: [Self]) -> (field: Self, exact: Bool)? {
            guard query.utf8.count <= 512 else { return nil }
            var path = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix(".") { path.removeFirst() }
            path = path.replacingOccurrences(of: #"\[[0-9]+\]"#, with: "[]", options: .regularExpression)
            let original = path
            while !path.isEmpty {
                if let match = fields.first(where: { $0.path == path }) { return (match, path == original) }
                if path.hasSuffix("[]") { path.removeLast(2) }
                else if let end = path.lastIndex(of: ".") { path = String(path[..<end]) }
                else { return nil }
            }
            return nil
        }
    }

    struct Version: Identifiable, Hashable, Sendable {
        let name: String
        let served: Bool
        let storage: Bool
        let api: DesktopAPIResource
        let columns: [PrinterColumn]
        let schema: [SchemaField]
        var specializedKind: DesktopResourceKind? = nil
        var schemaDescription: String? = nil

        var id: String { name }

        var summaryColumn: PrinterColumn? {
            columns.first { $0.priority == 0 && !$0.reportsStatus }
                ?? columns.first { $0.priority == 0 }
                ?? columns.first { !$0.reportsStatus }
                ?? columns.first
        }

        fileprivate var resourceKind: DesktopResourceKind {
            if let specializedKind { return specializedKind }
            guard api.group.isEmpty else { return .discovered(api) }
            // Preserve the dedicated metadata-only lookup and redaction of built-in Secrets.
            if api.name == "secrets" { return .secrets }
            if api.name == "namespaces" { return .namespaces }
            return .discovered(api)
        }
    }

    struct Definition: Equatable, Sendable {
        let name: String
        let created: String
        let resourceVersion: String
        let labels: [String: String]
        let annotations: [String: String]
        let conditions: [DesktopCustomResourceCondition]
        fileprivate let json: Data
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let plural: String
        let kind: String
        let group: String
        let namespaced: Bool
        let shortNames: [String]
        let source: Source
        let versions: [Version]
        let definition: Definition?

        var id: String { group + "/" + plural }
        var preferredVersion: Version? { versions.first { $0.served && $0.storage } ?? versions.first(where: \.served) }
    }

    struct Instance: Identifiable, Sendable {
        let row: DesktopResourceRow
        let columns: [String: String]
        let specializedRow: DesktopResourceRow?
        let health: DesktopCustomResourceHealth

        var id: String { row.id }
    }

    struct InstanceSnapshot: Sendable {
        let instances: [Instance]
        let resourceVersion: String?
    }

    let entries: [Entry]
    let crdIssue: String?
    let discoveryIssue: String?
    let crdAccessDenial: DesktopAccessDenial?
    let discoveryAccessDenial: DesktopAccessDenial?

    static func load(in connection: DesktopConnection) async throws -> Self {
        async let definitions = readDefinitions(in: connection)
        async let discovery = readDiscovery(in: connection)
        let (knownDefinitions, discovered) = try await (definitions, discovery)
        return .init(entries: merge(definitions: knownDefinitions.entries, discovered: discovered.catalog.resources),
                     crdIssue: knownDefinitions.issue, discoveryIssue: discovered.catalog.warning,
                     crdAccessDenial: knownDefinitions.accessDenial, discoveryAccessDenial: discovered.accessDenial)
    }

    static func list(_ version: Version, in connection: DesktopConnection,
                     namespace: DesktopNamespace) async throws -> [Instance] {
        try await snapshot(version, in: connection, namespace: namespace).instances
    }

    static func watchSource(_ version: Version, in connection: DesktopConnection,
                            namespace: DesktopNamespace) -> DesktopWatchSource? {
        guard version.served, namespace.configuredNames == nil else { return nil }
        let kind = version.resourceKind
        return DesktopWatchSource(.init(connection: connection, namespace: kind.clusterScoped ? .all : namespace,
                                        kind: kind, selector: "", owner: nil))
    }

    static func snapshot(_ version: Version, in connection: DesktopConnection,
                         namespace: DesktopNamespace) async throws -> InstanceSnapshot {
        guard version.served else { throw DesktopReadError(studioText("此 API 版本未启用。")) }
        let kind = version.resourceKind
        if kind == .secrets || kind == .namespaces {
            let list = try await DesktopResourceReader.listSnapshot(kind, in: connection, namespace: namespace)
            return .init(instances: list.rows.map {
                .init(row: $0, columns: [:], specializedRow: version.specializedKind == nil ? nil : $0, health: .unknown)
            },
                         resourceVersion: list.version)
        }
        let scopes = kind.clusterScoped ? [DesktopNamespace.all] :
            namespace.configuredNames.map { names in names.map(DesktopNamespace.named) } ?? [namespace]
        let columns = printerPaths(version.columns)
        var instances: [Instance] = []
        var resourceVersion: String?
        for scope in scopes {
            try Task.checkCancellation()
            let request = DesktopListRequest(connection: connection, namespace: scope, kind: kind, selector: "", owner: nil)
            guard let path = DesktopWatchSource(request)?.path() else { throw ResourceMutationFailure.changedScope }
            let historyScope = kind.clusterScoped ? CommandHistory.Scope.cluster : .from(arguments: scope.listArguments)
            let command = connection.command(["get", "--raw", path], requestTimeout: "30s",
                                             historyScope: historyScope, historyResource: version.api.name)
            let data = try await DesktopReadError.scoped(to: scope.name) {
                try await DesktopResourceReader.read(command, timeout: 35, outputLimit: 64 * 1024 * 1024)
            }
            let document = try dictionary(data)
            if scopes.count == 1, namespace.configuredNames == nil {
                let metadata = document["metadata"] as? [String: Any]
                if let version = metadata?["resourceVersion"] as? String, !version.isEmpty, version != "0" {
                    resourceVersion = version
                }
            }
            guard let items = document["items"] as? [[String: Any]] else {
                throw DesktopReadError(studioText("集群返回了无法识别的资源列表。"))
            }
            for object in items {
                guard matches(object, api: version.api, listItem: true),
                      let row = DesktopResourceRow(kind: kind, object: object),
                      KubernetesResourceName.valid(row.reference.name, kind: row.reference.kind),
                      kind.clusterScoped ? row.namespace.isEmpty :
                        KubernetesResourceKind.validNamespace(row.namespace) && scope.contains(row.namespace)
                else { throw ResourceMutationFailure.changedScope }
                instances.append(.init(row: row, columns: printerValues(columns, in: object),
                                       specializedRow: version.specializedKind == nil ? nil : row,
                                       health: version.specializedKind == nil ? .read(object) : .unknown))
            }
        }
        return .init(instances: instances, resourceVersion: resourceVersion)
    }

    static func definitionYAML(_ definition: Definition) async throws -> String {
        try await ConfigurationYAMLParser.renderResource(definition.json)
    }

    static func detail(for target: DesktopResourceReference, in connection: DesktopConnection,
                       columns: [PrinterColumn] = []) async throws -> DesktopCustomResourceDetail {
        if target.kind == .secrets {
            let row = try await DesktopResourceReader.row(target, in: connection)
            return .init(row: row, yaml: row.redactedSecretYAML, conditions: [], owners: [], health: .unknown, columnValues: [:])
        }
        guard KubernetesResourceName.valid(target.name, kind: target.kind),
              target.kind.clusterScoped ? target.namespace.isEmpty : KubernetesResourceKind.validNamespace(target.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let scope = target.kind.clusterScoped ? DesktopNamespace.all : .named(target.namespace)
        let request = DesktopListRequest(connection: connection, namespace: scope, kind: target.kind, selector: "", owner: nil)
        guard let collection = DesktopWatchSource(request)?.path() else { throw ResourceMutationFailure.changedScope }
        let historyScope = target.kind.clusterScoped ? CommandHistory.Scope.cluster : .from(arguments: scope.listArguments)
        let command = connection.command(["get", "--raw", collection + "/" + KubernetesResourceName.pathSegment(target.name)],
                                         historyScope: historyScope, historyResource: target.kind.resourcePlural)
        let data = try await DesktopResourceReader.read(command, outputLimit: ConfigurationYAMLFile.maximumBytes)
        let object = try dictionary(data)
        if case .discovered(let api) = target.kind, !matches(object, api: api, listItem: false) {
            throw ResourceMutationFailure.targetChanged
        }
        guard let row = DesktopResourceRow(kind: target.kind, object: object),
              row.reference.name == target.name, row.namespace == target.namespace,
              target.uid == nil || row.reference.uid == target.uid
        else { throw ResourceMutationFailure.targetChanged }
        let metadata = object["metadata"] as? [String: Any] ?? [:]
        let owners = (metadata["ownerReferences"] as? [[String: Any]] ?? []).compactMap { reference -> DesktopCustomResourceDetail.Owner? in
            guard let name = reference["name"] as? String, let kind = reference["kind"] as? String,
                  let version = reference["apiVersion"] as? String, let uid = reference["uid"] as? String,
                  !name.isEmpty, !kind.isEmpty, !version.isEmpty, !uid.isEmpty else { return nil }
            return .init(kind: kind, name: name, apiVersion: version, uid: uid,
                         controller: reference["controller"] as? Bool == true)
        }
        let state = object["status"] as? [String: Any] ?? [:]
        let yaml = try await ConfigurationYAMLParser.renderResource(sanitizedManifest(object))
        return .init(row: row, yaml: yaml, conditions: DesktopCustomResourceCondition.instanceConditions(state, namespace: row.namespace), owners: owners,
                     health: .read(object), columnValues: printerValues(printerPaths(columns), in: object),
                     generation: metadata["generation"] as? Int, observedGeneration: state["observedGeneration"] as? Int)
    }

    private static func printerPaths(_ columns: [PrinterColumn]) -> [(PrinterColumn, DesktopCustomResourceJSONPath)] {
        columns.compactMap { column in DesktopCustomResourceJSONPath(column.jsonPath).map { (column, $0) } }
    }

    private static func printerValues(_ columns: [(PrinterColumn, DesktopCustomResourceJSONPath)],
                                      in object: [String: Any]) -> [String: String] {
        let values = columns.compactMap { column, path in
            path.value(in: object, type: column.type).map { (column.id, $0) }
        }
        return Dictionary(values, uniquingKeysWith: { first, _ in first })
    }

    private static func readDefinitions(in connection: DesktopConnection) async throws
        -> (entries: [Entry], issue: String?, accessDenial: DesktopAccessDenial?) {
        do {
            let command = connection.command(["get", "--raw", "/apis/apiextensions.k8s.io/v1/customresourcedefinitions"],
                                             requestTimeout: "30s", historyScope: .cluster,
                                             historyResource: "customresourcedefinitions")
            let data = try await DesktopResourceReader.read(command, timeout: 35,
                                                            outputLimit: 64 * 1024 * 1024)
            return (try decodeDefinitions(data), nil, nil)
        } catch {
            try Task.checkCancellation()
            return ([], error.localizedDescription, (error as? DesktopReadError)?.accessDenial)
        }
    }

    private static func readDiscovery(in connection: DesktopConnection) async throws
        -> (catalog: DesktopAPIResource.Catalog, accessDenial: DesktopAccessDenial?) {
        do {
            return (try await DesktopAPIResource.discover(in: connection, includingBuiltIn: true), nil)
        } catch {
            try Task.checkCancellation()
            return (.init(resources: [], warning: error.localizedDescription), (error as? DesktopReadError)?.accessDenial)
        }
    }

    static func decodeDefinitions(_ data: Data) throws -> [Entry] {
        let document = try dictionary(data)
        guard let items = document["items"] as? [[String: Any]] else {
            throw DesktopReadError(studioText("集群返回了无法识别的资源列表。"))
        }
        return try items.map(parseDefinition)
    }

    static func merge(definitions: [Entry], discovered: [DesktopAPIResource]) -> [Entry] {
        let catalog = Dictionary(grouping: discovered, by: { $0.group + "/" + $0.name })
        var types = Dictionary(definitions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, apis) in catalog where types[id] == nil {
            guard let resource = apis.first else { continue }
            let source: Source = resource.group.isEmpty || DesktopResourceKind.allCases.contains(where: {
                $0.apiGroup == resource.group && $0.resourcePlural == resource.name
            }) ? .builtIn : .discovered
            let versions = apis.map { api in
                Version(name: api.version, served: true, storage: false, api: api, columns: [], schema: [],
                        specializedKind: specializedKind(for: api))
            }.sorted { precedes($0.name, $1.name) }
            types[id] = .init(plural: resource.name, kind: resource.kind, group: resource.group,
                              namespaced: resource.namespaced, shortNames: resource.shortNames,
                              source: source, versions: versions, definition: nil)
        }
        return types.values.sorted {
            let order = $0.kind.localizedStandardCompare($1.kind)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private static func specializedKind(for api: DesktopAPIResource) -> DesktopResourceKind? {
        DesktopResourceKind.allCases.first { kind in
            kind.apiGroup == api.group && kind.resourcePlural == api.name && kind.objectKind == api.kind
                && kind.clusterScoped != api.namespaced
                && api.version == kind.apiVersion
        }
    }

    private static func parseDefinition(_ object: [String: Any]) throws -> Entry {
        guard let metadata = object["metadata"] as? [String: Any],
              let spec = object["spec"] as? [String: Any], let names = spec["names"] as? [String: Any],
              let group = spec["group"] as? String, KubernetesResourceKind.validName(group),
              let plural = names["plural"] as? String, KubernetesResourceKind.validName(plural),
              let kind = names["kind"] as? String, !kind.isEmpty,
              let name = metadata["name"] as? String, name == plural + "." + group,
              let scope = spec["scope"] as? String, ["Namespaced", "Cluster"].contains(scope),
              let declaredVersions = spec["versions"] as? [[String: Any]]
        else { throw DesktopReadError(studioText("集群返回了无法识别的资源列表。")) }
        let namespaced = scope == "Namespaced"
        let shortNames = names["shortNames"] as? [String] ?? []
        let versions = try declaredVersions.map { version -> Version in
            guard let name = version["name"] as? String, KubernetesResourceKind.validName(name),
                  let served = version["served"] as? Bool, let storage = version["storage"] as? Bool
            else { throw DesktopReadError(studioText("集群返回了无法识别的资源列表。")) }
            let api = DesktopAPIResource(name: plural, singularName: names["singular"] as? String ?? "", kind: kind,
                                         group: group, version: name, namespaced: namespaced, shortNames: shortNames)
            let schema = (version["schema"] as? [String: Any])?["openAPIV3Schema"] as? [String: Any]
            return .init(name: name, served: served, storage: storage, api: api,
                         columns: printerColumns(version), schema: schema.map(schemaFields) ?? [],
                         schemaDescription: (schema?["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
        }.sorted { precedes($0.name, $1.name) }
        let state = object["status"] as? [String: Any] ?? [:]
        let definition = Definition(name: name, created: metadata["creationTimestamp"] as? String ?? "",
                                    resourceVersion: metadata["resourceVersion"] as? String ?? "",
                                    labels: metadata["labels"] as? [String: String] ?? [:],
                                    annotations: metadata["annotations"] as? [String: String] ?? [:],
                                    conditions: DesktopCustomResourceCondition.read(state), json: try sanitizedManifest(object))
        return .init(plural: plural, kind: kind, group: group, namespaced: namespaced,
                     shortNames: shortNames, source: .customDefinition, versions: versions, definition: definition)
    }

    private static func printerColumns(_ version: [String: Any]) -> [PrinterColumn] {
        var names: Set<String> = []
        return (version["additionalPrinterColumns"] as? [[String: Any]] ?? []).compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty, names.insert(name).inserted,
                  let type = item["type"] as? String, let path = item["jsonPath"] as? String else { return nil }
            return .init(name: name, type: type, jsonPath: path, description: item["description"] as? String ?? "",
                         priority: item["priority"] as? Int ?? 0)
        }
    }

    private static func schemaFields(_ schema: [String: Any]) -> [SchemaField] {
        var result: [SchemaField] = []
        func collect(_ node: [String: Any], path: String, required: Bool, depth: Int) {
            guard depth <= 20, result.count < 1_000 else { return }
            if !path.isEmpty {
                let defaultValue = node["default"].flatMap {
                    try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys])
                }.map { String(decoding: $0, as: UTF8.self) }
                let type = node["type"] as? String ?? (node["x-kubernetes-int-or-string"] as? Bool == true
                    ? "integer | string" : "")
                result.append(.init(path: path, type: type, required: required,
                                    description: node["description"] as? String ?? "", defaultValue: defaultValue))
            }
            if let properties = node["properties"] as? [String: [String: Any]] {
                let requiredNames = Set(node["required"] as? [String] ?? [])
                for key in properties.keys.sorted() {
                    if let child = properties[key] {
                        collect(child, path: path.isEmpty ? key : path + "." + key,
                                required: requiredNames.contains(key), depth: depth + 1)
                    }
                }
            }
            if let items = node["items"] as? [String: Any] {
                collect(items, path: path + "[]", required: false, depth: depth + 1)
            }
            if let value = node["additionalProperties"] as? [String: Any] {
                collect(value, path: path + "[*]", required: false, depth: depth + 1)
            }
        }
        collect(schema, path: "", required: false, depth: 0)
        return result
    }

    private static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        func priority(_ version: String) -> (Int, Int, Int)? {
            guard let match = version.wholeMatch(of: #/v([0-9]+)(?:(alpha|beta)([0-9]+))?/#),
                  let major = Int(match.1) else { return nil }
            let stability = match.2 == "alpha" ? 0 : match.2 == "beta" ? 1 : 2
            return (stability, major, match.3.flatMap { Int($0) } ?? 0)
        }
        switch (priority(lhs), priority(rhs)) {
        case (let left?, let right?): return left == right ? lhs < rhs : left > right
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return lhs < rhs
        }
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopReadError(studioText("集群返回了无法识别的资源。"))
        }
        return object
    }

    private static func matches(_ object: [String: Any], api: DesktopAPIResource, listItem: Bool) -> Bool {
        (object["kind"] as? String ?? (listItem ? api.kind : "")) == api.kind &&
            (object["apiVersion"] as? String ?? (listItem ? api.groupVersion : "")) == api.groupVersion
    }

    private static func sanitizedManifest(_ object: [String: Any]) throws -> Data {
        var manifest = object
        if var metadata = manifest["metadata"] as? [String: Any] {
            metadata.removeValue(forKey: "managedFields")
            if var annotations = metadata["annotations"] as? [String: String] {
                annotations.removeValue(forKey: "kubectl.kubernetes.io/last-applied-configuration")
                metadata["annotations"] = annotations
            }
            manifest["metadata"] = metadata
        }
        return try JSONSerialization.data(withJSONObject: manifest)
    }
}

/// Evaluates common printer-column paths without executing templates or issuing a request per column.
/// Operators outside this subset leave the cell empty.
struct DesktopCustomResourceJSONPath {
    private enum Step {
        case field(String)
        case index(Int)
        case wildcard
        case equals(fields: [String], literal: Literal)
    }

    private enum Literal {
        case string(String)
        case number(Double)
        case boolean(Bool)
        case null

        init?(_ text: String) {
            if let value = DesktopCustomResourceJSONPath.quotedString(text) { self = .string(value) }
            else if text == "true" { self = .boolean(true) }
            else if text == "false" { self = .boolean(false) }
            else if text == "null" { self = .null }
            else if let value = Double(text), value.isFinite { self = .number(value) }
            else { return nil }
        }

        func matches(_ object: Any?) -> Bool {
            switch self {
            case .string(let expected): return object as? String == expected
            case .number(let expected):
                guard let number = object as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                return number.doubleValue == expected
            case .boolean(let expected):
                guard let number = object as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
                return number.boolValue == expected
            case .null: return object is NSNull
            }
        }
    }

    private let steps: [Step]

    init?(_ path: String) {
        guard path.utf8.count <= 1_024 else { return nil }
        let text = path.first == "$" ? path.dropFirst() : path[...]
        var parser = Parser(text)
        var steps: [Step] = []
        while !parser.isAtEnd {
            guard steps.count < 64, let step = parser.readStep() else { return nil }
            steps.append(step)
        }
        guard !steps.isEmpty else { return nil }
        self.steps = steps
    }

    func value(in document: [String: Any], type: String) -> String? {
        var matches: [Any] = [document]
        for step in steps {
            switch step {
            case .field(let field):
                matches = matches.compactMap { ($0 as? [String: Any])?[field] }
            case .index(let index):
                matches = matches.compactMap { value in
                    guard let children = value as? [Any], children.indices.contains(index) else { return nil }
                    return children[index]
                }
            case .wildcard:
                matches = Array(matches.lazy.flatMap { value -> [Any] in
                    if let array = value as? [Any] { return array }
                    guard let object = value as? [String: Any] else { return [] }
                    return object.keys.sorted().compactMap { object[$0] }
                }.prefix(256))
            case .equals(let fields, let literal):
                matches = Array(matches.lazy.flatMap { $0 as? [Any] ?? [] }.filter { value in
                    let resolved = fields.reduce(value as Any?) { ($0 as? [String: Any])?[$1] }
                    return literal.matches(resolved)
                }.prefix(256))
            }
            guard !matches.isEmpty else { return nil }
        }
        guard let value = matches.first else { return nil }
        switch type {
        case "string", "date":
            return (value as? String).map { String($0.prefix(512)) }
        case "boolean":
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue ? "true" : "false"
        case "integer", "number":
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  type == "number" || number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
            return number.stringValue
        default:
            return nil
        }
    }

    private static func quotedString(_ text: String) -> String? {
        guard let quote = text.first, quote == "'" || quote == "\"", text.last == quote, text.count >= 2 else { return nil }
        if quote == "\"" { return try? JSONDecoder().decode(String.self, from: Data(text.utf8)) }
        var parser = Parser(text.dropFirst().dropLast())
        var string = ""
        while let character = parser.take() {
            if character == "\\" {
                guard let escaped = parser.take(), escaped == "\\" || escaped == quote else { return nil }
                string.append(escaped)
            } else if character == quote {
                return nil
            } else {
                string.append(character)
            }
        }
        return string
    }

    private struct Parser {
        private var rest: Substring

        init(_ text: Substring) { rest = text }
        var isAtEnd: Bool { rest.isEmpty }

        mutating func take() -> Character? { rest.popFirst() }

        mutating func readStep() -> Step? {
            switch take() {
            case ".":
                var field = ""
                while let character = rest.first, character != ".", character != "[" {
                    rest.removeFirst()
                    if character == "\\" {
                        guard let escaped = take() else { return nil }
                        field.append(escaped)
                    } else {
                        field.append(character)
                    }
                }
                if field == "*" { return .wildcard }
                return field.isEmpty ? nil : .field(field)
            case "[":
                guard let body = bracket() else { return nil }
                if body == "*" { return .wildcard }
                if let index = Int(body), index >= 0 { return .index(index) }
                if let field = quotedString(body), !field.isEmpty { return .field(field) }
                guard let filter = body.wholeMatch(of: #/\?\(@\.([a-zA-Z0-9_.-]+)\s*==\s*(.*?)\)/#),
                      let literal = Literal(String(filter.2)) else { return nil }
                return .equals(fields: filter.1.split(separator: ".").map(String.init), literal: literal)
            default:
                return nil
            }
        }

        private mutating func bracket() -> String? {
            var field = ""
            var quote: Character?
            while let character = take() {
                if let active = quote {
                    if character == "\\" {
                        guard let escaped = take() else { return nil }
                        field.append(character)
                        field.append(escaped)
                        continue
                    }
                    if active == character { quote = nil }
                } else if character == "'" || character == "\"" {
                    quote = character
                } else if character == "]" {
                    return field.trimmingCharacters(in: .whitespaces)
                }
                field.append(character)
            }
            return nil
        }
    }
}
