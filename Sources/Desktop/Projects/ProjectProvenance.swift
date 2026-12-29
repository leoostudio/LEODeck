import Foundation

/// Evidence from one saved, local Kustomization graph. Keep only the public fields
/// that the Inspector can show. The rendered document is always the authority.
struct ProjectProvenance: Sendable {
    struct Layer: Sendable {
        let config: ParsedYAML
        let resources: [String]
        let patches: [String]
    }

    struct Source: Equatable, Sendable {
        let path: String
        let position: YAMLPosition
    }

    enum Key: Hashable, Sendable {
        case replicas
        case image(String)
    }

    struct Step: Equatable, Sendable {
        enum Role: Sendable { case base, patch, transform }
        let source: Source
        let value: String
        let role: Role
    }

    struct Trace: Identifiable, Sendable {
        let id: Key
        let steps: [Step]
    }

    private struct ID: Hashable, Sendable {
        let apiVersion, kind: String
        var name, namespace: String
    }

    private struct Record: Sendable {
        var id: ID
        let source: Source
        var fields = [Key: [Step]]()
    }

    private var records = [ID: Record]()

    private func record(for item: ProjectRenderedResource) -> Record? {
        guard !item.containsSecrets else { return nil }
        return records[ID(apiVersion: item.apiVersion, kind: item.kind, name: item.name, namespace: item.namespace)]
    }

    func source(for item: ProjectRenderedResource) -> Source? { record(for: item)?.source }

    func traces(for item: ProjectRenderedResource) -> [Trace] {
        guard let record = record(for: item) else { return [] }
        var result = [Trace]()
        func verify(_ key: Key, _ value: String) {
            guard let chain = record.fields[key], !value.isEmpty,
                  chain.last?.value.utf8.elementsEqual(value.utf8) == true else { return }
            result.append(Trace(id: key, steps: chain))
        }
        verify(.replicas, item.replicas)
        for (name, image) in item.imagesByContainer.sorted(by: { $0.key < $1.key }) {
            verify(.image(name), image)
        }
        return result
    }

    static func read(root: URL, manifest: String, layers: [String: Layer]) async -> Self {
        do {
            let files = Set(layers.values.flatMap { $0.resources + $0.patches }).subtracting(layers.keys)
            guard !files.isEmpty, files.count <= 256, layers.count <= 32 else { return .init() }
            let documents = try await documents(root: root, paths: files)
            var visited = Set<String>()
            func build(_ path: String) throws -> [Record] {
                try Task.checkCancellation()
                guard visited.insert(path).inserted else { throw Unknown.graph }
                guard let layer = layers[path] else {
                    guard let docs = documents[path] else { throw Unknown.graph }
                    return try docs.compactMap { try $0.record(patch: false) }
                }
                var records = try layer.resources.flatMap(build)
                try apply(layer, path: path, documents: documents, records: &records)
                return records
            }
            var result = Self()
            for record in try build(manifest) {
                guard result.records.updateValue(record, forKey: record.id) == nil else { throw Unknown.graph }
            }
            return result
        } catch {
            // Unsupported inputs must never prevent a successful render or
            // cause a best-guess attribution based only on the output value.
            return Self()
        }
    }

    private enum Unknown: Error { case graph }
    private typealias Map = [String: Any]

    /// One bounded syntax pass for all source files, retaining the original
    /// per-file line numbers (including CRLF and multi-document files).
    private static func documents(root: URL, paths: Set<String>) async throws -> [String: [Document]] {
        var stream = ""
        var offset = 0
        var offsets = [(path: String, offset: Int)]()
        for path in paths.sorted() {
            try Task.checkCancellation()
            guard ProjectDisk.editable(path) else { throw Unknown.graph }
            let source = try ProjectDisk.read(root, path)
            guard stream.utf8.count + source.utf8.count <= 4 * 1024 * 1024,
                  !source.hasPrefix("\u{FEFF}") else { throw Unknown.graph }
            offsets.append((path, offset))
            stream += source
            stream += "\n---\n"
            offset += YAMLSourceLines(source as NSString).starts.count + 1
        }
        var result = [String: [Document]]()
        for parsed in try await ConfigurationYAMLParser.manifests(stream) {
            try Task.checkCancellation()
            guard let line = parsed.fields[[]]?.line, let owner = offsets.last(where: { $0.offset < line }),
                  let object = try JSONSerialization.jsonObject(with: parsed.data) as? Map else { throw Unknown.graph }
            let document = Document(path: owner.path, offset: owner.offset, fields: parsed.fields, object: object)
            result[owner.path, default: []].append(document)
        }
        guard result.count == paths.count else { throw Unknown.graph }
        return result
    }

    private struct Document {
        let path: String
        let offset: Int
        let fields: [[String]: YAMLPosition]
        let object: Map

        func source(_ field: [String]) throws -> Source {
            guard let position = fields[field], position.line > offset else { throw Unknown.graph }
            return .init(path: path, position: .init(line: position.line - offset, column: position.column))
        }

        func record(patch: Bool) throws -> Record? {
            guard let kind = object["kind"] as? String, let api = object["apiVersion"] as? String,
                  (api == "apps/v1" && ["Deployment", "StatefulSet", "DaemonSet"].contains(kind)) ||
                  (api == "v1" && ["Pod", "Service", "ConfigMap"].contains(kind)) else { return nil }
            guard let meta = object["metadata"] as? Map, let name = meta["name"] as? String, !name.isEmpty,
                  Self.simple(object, patch: patch) else { throw Unknown.graph }
            let id = ID(apiVersion: api, kind: kind, name: name, namespace: meta["namespace"] as? String ?? "")
            var record = Record(id: id, source: try source(["metadata", "name"]))
            guard kind != "Service", kind != "ConfigMap", let spec = object["spec"] as? Map else { return record }
            let role: Step.Role = patch ? .patch : .base
            if let replicas = spec["replicas"] {
                let value = try ProjectProvenance.count(replicas)
                record.fields[.replicas] = [Step(source: try source(["spec", "replicas"]), value: value, role: role)]
            }
            let keys = kind == "Pod" ? ["spec"] : ["spec", "template", "spec"]
            let pod = keys.reduce(object) { ($0[$1] as? Map) ?? [:] }
            var names = Set<String>()
            for container in pod["containers"] as? [Map] ?? [] {
                guard let name = container["name"] as? String, !name.isEmpty, names.insert(name).inserted else {
                    throw Unknown.graph
                }
                guard let image = container["image"] as? String, !image.isEmpty else { continue }
                let field = keys + ["containers", "@name=" + name, "image"]
                record.fields[.image(name)] = [Step(source: try source(field), value: image, role: role)]
            }
            return record
        }

        /// Do not infer strategic merge deletion, list order directives or
        /// values from documents that the renderer would mask.
        private static func simple(_ value: Any, patch: Bool) -> Bool {
            if let map = value as? Map {
                let kind = (map["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard kind != "secret", kind != "secretlist", map["stringData"] == nil, map["secretGenerator"] == nil,
                      !(kind == "config" && map["users"] != nil) else { return false }
                return map.allSatisfy { !$0.key.hasPrefix("$") && simple($0.value, patch: patch) }
            }
            if let list = value as? [Any] { return list.allSatisfy { simple($0, patch: patch) } }
            return !patch || !(value is NSNull)
        }
    }

    private static func count(_ value: Any?) throws -> String {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = Int32(number.stringValue), value >= 0 else { throw Unknown.graph }
        return String(value)
    }

    private static func apply(_ layer: Layer, path: String, documents: [String: [Document]],
                              records: inout [Record]) throws {
        guard let config = try JSONSerialization.jsonObject(with: layer.config.data) as? Map else { throw Unknown.graph }
        let patches = config["patches"] as? [Map] ?? []
        guard patches.count == layer.patches.count else { throw Unknown.graph }
        for (patch, file) in zip(patches, layer.patches) {
            guard patch.keys.allSatisfy({ ["path", "target"].contains($0) }),
                  let docs = documents[file], docs.count == 1, let changes = try docs.first?.record(patch: true) else {
                throw Unknown.graph
            }
            let id = changes.id
            let candidates = records.indices.filter { records[$0].id == id }
            guard candidates.count == 1, let i = candidates.first else { throw Unknown.graph }
            if let selector = patch["target"] {
                // Only a literal, unambiguous name/kind target. Regexes and
                // label selectors require Kustomize's full selection logic.
                guard let target = selector as? [String: String], target == ["kind": id.kind, "name": id.name],
                      id.name.range(of: #"^[a-z0-9-]+\z"#, options: .regularExpression) != nil,
                      records.filter({ $0.id.kind == id.kind && $0.id.name == id.name }).count == 1 else {
                    throw Unknown.graph
                }
            }
            for (key, steps) in changes.fields {
                records[i].fields[key, default: []].append(contentsOf: steps)
            }
        }

        func transform(_ field: [String], _ value: String) throws -> Step {
            guard let position = layer.config.fields[field] else { throw Unknown.graph }
            return Step(source: Source(path: path, position: position), value: value, role: .transform)
        }
        var names = Set<String>()
        for replica in config["replicas"] as? [Map] ?? [] {
            guard let name = replica["name"] as? String, names.insert(name).inserted else { throw Unknown.graph }
            let matching = records.indices.filter { records[$0].id.name == name &&
                ["Deployment", "StatefulSet"].contains(records[$0].id.kind) }
            guard matching.count == 1, let i = matching.first else { throw Unknown.graph }
            let step = try transform(["replicas", "@name=" + name, "count"], count(replica["count"]))
            records[i].fields[.replicas, default: []].append(step)
        }
        var tags = [String: String]()
        for image in config["images"] as? [Map] ?? [] {
            guard let name = image["name"] as? String, let tag = image["newTag"] as? String,
                  image.count == 2, !name.isEmpty, !tag.isEmpty, tags.updateValue(tag, forKey: name) == nil else {
                throw Unknown.graph
            }
        }
        for i in records.indices {
            if let namespace = config["namespace"] as? String { records[i].id.namespace = namespace }
            if let prefix = config["namePrefix"] as? String { records[i].id.name = prefix + records[i].id.name }
            if let suffix = config["nameSuffix"] as? String { records[i].id.name += suffix }
            for (key, steps) in records[i].fields where !tags.isEmpty {
                guard case .image = key, let value = steps.last?.value, !value.contains("@") else { continue }
                // A colon before the last slash is a registry port, not a tag.
                let last = value.split(separator: "/").last ?? ""
                let name = last.lastIndex(of: ":").map { String(value[..<$0]) } ?? value
                guard let tag = tags[name] else { continue }
                let step = try transform(["images", "@name=" + name, "newTag"], name + ":" + tag)
                records[i].fields[key, default: []].append(step)
            }
        }
    }
}
