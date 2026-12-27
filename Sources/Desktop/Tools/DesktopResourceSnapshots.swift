import Foundation

struct DesktopResourceSnapshot: Codable, Identifiable, Sendable {
    let id: UUID
    var scope: DesktopContextKey
    let kind: String
    let name: String
    let namespace: String
    let uid: String
    let date: Date

    var target: String { [scope.context, namespace, kind + "/" + name].filter { !$0.isEmpty }.joined(separator: " / ") }

    func previous(in snapshots: [Self]) -> Self? {
        snapshots.filter {
            $0.date < date && $0.scope == scope && $0.kind == kind && $0.name == name
                && $0.namespace == namespace && $0.uid == uid
        }.max { $0.date < $1.date }
    }
}

struct DesktopSnapshotChange: Identifiable, Sendable {
    let path: [String]
    let before: String?
    let after: String?

    var id: [String] { path }
    var pointer: String {
        "/" + path.map { $0.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }
            .joined(separator: "/")
    }

    static func compare(previous: String, current: String) async throws -> [Self] {
        async let before = ConfigurationYAMLParser.parseEditing(previous, resource: true).data
        async let after = ConfigurationYAMLParser.parseEditing(current, resource: true).data
        let (previousJSON, currentJSON) = try await (before, after)
        return try await compare(previousJSON: previousJSON, currentJSON: currentJSON)
    }

    static func compare(previousJSON: Data, currentJSON: Data) async throws -> [Self] {
        let worker = Task.detached {
            let previous = try JSONSerialization.jsonObject(with: previousJSON)
            let current = try JSONSerialization.jsonObject(with: currentJSON)
            var changes: [Self] = []
            try collect(previous, current, path: [], into: &changes)
            return changes
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func collect(_ before: Any?, _ after: Any?, path: [String], into changes: inout [Self]) throws {
        try Task.checkCancellation()
        if let left = before as? [String: Any], let right = after as? [String: Any] {
            for key in Set(left.keys).union(right.keys).sorted() {
                try collect(left[key], right[key], path: path + [key], into: &changes)
            }
        } else {
            let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
            let previous = try before.map { try JSONSerialization.data(withJSONObject: $0, options: options) }
            let current = try after.map { try JSONSerialization.data(withJSONObject: $0, options: options) }
            if previous != current {
                changes.append(.init(path: path,
                    before: previous.map { String(decoding: $0, as: UTF8.self) },
                    after: current.map { String(decoding: $0, as: UTF8.self) }))
            }
        }
    }
}

struct DesktopSnapshotRequest: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let resource: DesktopResourceReference
}

actor DesktopSnapshotStore {
    private let directory: URL

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("ResourceSnapshots", isDirectory: true)
    }

    func save(_ yaml: String, connection: DesktopConnection, resource: DesktopResourceReference) throws -> DesktopResourceSnapshot {
        guard let uid = resource.uid, !uid.isEmpty else { throw ResourceMutationFailure.targetChanged }
        let record = DesktopResourceSnapshot(id: UUID(), scope: connection.environmentScope,
            kind: resource.kind.rawValue, name: resource.name, namespace: resource.namespace, uid: uid, date: Date())
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = directory.appendingPathComponent(".pending-" + record.id.uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        try JSONEncoder().encode(record).write(to: staging.appendingPathComponent("snapshot.json"), options: .atomic)
        try Data(yaml.utf8).write(to: staging.appendingPathComponent("resource.yaml"), options: .atomic)
        try manager.moveItem(at: staging, to: location(record.id))
        return record
    }

    func list(scope: DesktopContextKey, namespace: DesktopNamespace) throws -> [DesktopResourceSnapshot] {
        try records().filter { record in
            record.scope == scope && (record.namespace.isEmpty || namespace.contains(record.namespace))
        }.sorted { $0.date > $1.date }
    }

    func migrateScopes(using migration: LegacyContextMigration) throws {
        for var record in try records() {
            if let scope = migration.destination(for: record.scope) {
                record.scope = scope
                try JSONEncoder().encode(record).write(to: metadataLocation(record.id), options: .atomic)
            }
        }
    }

    private func records() throws -> [DesktopResourceSnapshot] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return entries.compactMap { entry -> DesktopResourceSnapshot? in
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  let data = try? Data(contentsOf: metadataLocation(id)),
                  let record = try? JSONDecoder().decode(DesktopResourceSnapshot.self, from: data),
                  record.id == id else { return nil }
            return record
        }
    }

    func yaml(for snapshot: DesktopResourceSnapshot, scope: DesktopContextKey) throws -> String {
        guard snapshot.scope == scope else { throw ResourceMutationFailure.changedScope }
        return try String(contentsOf: location(snapshot.id).appendingPathComponent("resource.yaml"), encoding: .utf8)
    }

    private func location(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func metadataLocation(_ id: UUID) -> URL {
        location(id).appendingPathComponent("snapshot.json")
    }
}

enum DesktopSnapshotCapture {
    static func yaml(_ resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> String {
        guard let resourceUID = resource.uid, !resourceUID.isEmpty else { throw ResourceMutationFailure.targetChanged }
        if resource.kind == .secrets {
            return try await DesktopResourceReader.row(resource, in: connection).redactedSecretYAML
        }
        let scope = resource.kind.clusterScoped ? [] : DesktopNamespace.named(resource.namespace).listArguments
        let data = try await DesktopResourceReader.read(connection.command(["get", resource.qualifiedName, "-o", "json"], namespace: scope))
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var metadata = object["metadata"] as? [String: Any],
              metadata["uid"] as? String == resourceUID, metadata["name"] as? String == resource.name,
              (metadata["namespace"] as? String ?? "") == resource.namespace else { throw ResourceMutationFailure.targetChanged }
        metadata.removeValue(forKey: "managedFields")
        if var annotations = metadata["annotations"] as? [String: String] {
            annotations.removeValue(forKey: "kubectl.kubernetes.io/last-applied-configuration")
            metadata["annotations"] = annotations
        }
        object["metadata"] = metadata
        return try await ConfigurationYAMLParser.renderResource(JSONSerialization.data(withJSONObject: object))
    }
}
