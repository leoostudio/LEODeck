import Foundation

/// A missing decision must never silently select the server value.
struct YAMLMergeChoices {
    enum Side { case local, remote }
    var decisions: [String: Side] = [:]

    func remaining(_ engine: YAMLMergeEngine) -> Int {
        engine.conflicts.filter { decisions[$0.id] == nil }.count
    }

    func resolved(_ engine: YAMLMergeEngine) throws -> Data {
        guard remaining(engine) == 0 else { throw ConfigurationFailure.conflict }
        return try engine.merged(takingLocal: Set(decisions.compactMap { $0.value == .local ? $0.key : nil }))
    }
}

/// Preserve the first draft across repeated rebases as well as the most recent
/// attempt. Only the latter participates in the next merge.
struct DesktopYAMLDraftRecovery: Sendable {
    let original: String
    let local: String
    let latest: String
    let firstDraft: String
    let firstOriginal: String
    let engine: YAMLMergeEngine
    let proposed: String
    let previousVersion: String
    private let requestID: UUID
    private let remotePaths: Set<String>

    static func reconcile(previous: ResourceMutationPreview, local: String,
                          updated: ResourceMutationPreview, prior: Self? = nil,
                          reviewedJSON: Data? = nil) async throws -> Self? {
        guard previous.requestID == updated.requestID, previous.identity.uid == updated.identity.uid,
              previous.identity.kind == updated.identity.kind, previous.identity.apiVersion == updated.identity.apiVersion,
              let original = previous.yaml, let latest = updated.yaml else { throw ResourceMutationFailure.targetChanged }
        if let prior {
            guard prior.requestID == previous.requestID, prior.latest.utf8.elementsEqual(original.utf8)
            else { throw ResourceMutationFailure.targetChanged }
        }
        // After choosing the entire cluster version the current text can be
        // clean, but an earlier draft still needs a valid, up-to-date baseline.
        guard prior != nil || !original.utf8.elementsEqual(local.utf8),
              !original.utf8.elementsEqual(latest.utf8) else { return nil }
        let base = try await json(previous.original, yaml: original)
        let remote = try await json(updated.original, yaml: latest)
        let draft = try await json(reviewedJSON, yaml: local)
        let engine = try YAMLMergeEngine(base: base, local: draft, remote: remote)
        let proposed = engine.automatic.isEmpty ? latest :
            try await ConfigurationYAMLParser.renderResource(engine.merged(takingLocal: []))
        // Include convergent edits. An older draft can still undo them on a
        // later round, even though no choice was needed when they first landed.
        let paths = (prior?.remotePaths ?? []).union(engine.remotePaths)
        return Self(original: original, local: local, latest: latest,
                    firstDraft: prior?.firstDraft ?? local, firstOriginal: prior?.firstOriginal ?? original,
                    engine: engine, proposed: proposed, previousVersion: previous.identity.version,
                    requestID: previous.requestID, remotePaths: paths)
    }

    private static func json(_ data: Data?, yaml: String) async throws -> Data {
        if let data { return data }
        return try await ConfigurationYAMLParser.parseEditing(yaml, resource: true).data
    }

    func resolve(_ choices: YAMLMergeChoices) async throws -> String {
        try await ConfigurationYAMLParser.renderResource(choices.resolved(engine))
    }

    /// If the user subsequently pastes an old draft, call out edits that undo
    /// remote changes, including a removal of a whole parent object.
    func touchesRemote(_ changes: [YAMLMergeChange]) -> Bool {
        let paths = remotePaths
        guard !paths.isEmpty else { return false }
        func prefixes(_ path: String) -> [String] {
            // A following combining mark can make "/" part of a grapheme.
            path.utf8.indices.compactMap { index in
                path.utf8[index] == 47 ? String(decoding: path.utf8[..<index], as: UTF8.self) : nil
            }
        }
        let parents = Set(paths.flatMap(prefixes))
        return changes.contains { change in
            paths.contains(change.id) || parents.contains(change.id) ||
                prefixes(change.id).contains(where: paths.contains)
        }
    }
}

struct ConfigurationDraftRecovery {
    let latest: KubernetesConfiguration
    let engine: YAMLMergeEngine

    init(original: KubernetesConfiguration, entries: [ConfigurationEntry], latest: KubernetesConfiguration) throws {
        let a = original.metadata, b = latest.metadata
        guard original.kind == latest.kind, a.name == b.name, a.namespace == b.namespace,
              !a.uid.isEmpty, a.uid == b.uid, !b.resourceVersion.isEmpty, original.type == latest.type
        else { throw ConfigurationFailure.conflict }
        guard latest.immutable != true else { throw ConfigurationFailure.immutable }
        self.latest = latest
        // A key can only belong to one section. Model its section and encoded
        // value as an atomic pair so a move conflicts with a concurrent edit.
        func encode(_ values: [ConfigurationEntry]) throws -> Data {
            var fields: [String: [String]] = [:]
            for (section, map) in try original.encodedData(values) {
                for (key, value) in map { fields[key] = [section.rawValue, value] }
            }
            return try JSONEncoder().encode(fields)
        }
        engine = try YAMLMergeEngine(base: encode(original.entries), local: encode(entries), remote: encode(latest.entries))
    }

    func resolve(_ choices: YAMLMergeChoices) throws -> [ConfigurationEntry] {
        let fields = try JSONDecoder().decode([String: [String]].self, from: choices.resolved(engine))
        let entries: [ConfigurationEntry] = try fields.sorted(by: { $0.key < $1.key }).map { key, pair in
            guard pair.count == 2, let section = ConfigurationSection(rawValue: pair[0]),
                  !latest.isSecret || section == .data else { throw ConfigurationFailure.invalidYAML }
            let shown = latest.display(pair[1], section: section)
            return ConfigurationEntry(section: section, format: shown.format, key: key, value: shown.value)
        }
        _ = try latest.encodedData(entries)
        // Use the same order as KubernetesConfiguration.entries, so accepting
        // all remote values never creates a phantom edit for mixed sections.
        return ConfigurationSection.allCases.flatMap { section in entries.filter { $0.section == section } }
    }

    func display(_ value: String?) -> String? {
        guard let value else { return nil }
        guard !latest.isSecret else { return "••••••" }
        guard let pair = try? JSONDecoder().decode([String].self, from: Data(value.utf8)), pair.count == 2
        else { return nil }
        return pair[0] + " · " + pair[1]
    }
}

/// Retain text locally only for this editor. A new merge replaces the most
/// recent attempt but must not clear its predecessor's overwrite protection.
struct ConfigurationMergeHistory {
    private(set) var firstDraft: String?
    private(set) var lastDraft: String?
    private var remoteKeys: Set<String> = []

    mutating func record(_ merge: ConfigurationDraftRecovery, draft: String) {
        if let firstDraft {
            lastDraft = draft.utf8.elementsEqual(firstDraft.utf8) ? nil : draft
        } else {
            firstDraft = draft
        }
        // ConfigMap and Secret keys are flat and cannot contain JSON Pointer
        // escape characters. The first slash belongs to the root object.
        remoteKeys.formUnion(merge.engine.remotePaths.map { String($0.dropFirst()) })
    }

    func touchesRemote(_ review: ConfigurationReview) -> Bool {
        review.changes.contains { remoteKeys.contains($0.key) }
    }
}
