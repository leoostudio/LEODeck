import CryptoKit
import Darwin
import Foundation
import Security

/// Redacted history is kept separate from live evidence, prompts and exported reports.
/// The only records on disk are a single authenticated ciphertext and the retention preference.
actor AIConversationArchive {
    struct Entry: Codable, Identifiable, Sendable {
        let id: UUID
        let capturedAt: Date
        let question: String
        let summary: String
        fileprivate let created: Date

        func retained(in defaults: UserDefaults, now: Date = .now) -> Bool {
            guard let cutoff = defaults.object(forKey: AIConversationArchive.cutoffKey) as? Date else { return false }
            let days = defaults.integer(forKey: AIConversationArchive.daysKey)
            return created >= cutoff && created > now.addingTimeInterval(-Double(days) * 86400)
        }
    }

    struct Session: Codable, Identifiable, Sendable {
        let id: UUID
        let updated: Date
        let entries: [Entry]
        fileprivate let scope: Data
        fileprivate let privacy: Data
    }

    enum Failure: LocalizedError {
        case locked, invalid, capacity, storage
        var errorDescription: String? {
            switch self {
            case .locked: studioText("会话密钥不可用。请解锁本机钥匙串，不会改用明文。")
            case .invalid: studioText("无法验证加密会话，未读取或覆盖存档。请检查钥匙串或清除本机存档。")
            case .capacity: studioText("会话存档已满。请删除不再需要的本机会话。")
            case .storage: studioText("无法访问本机会话存档，请检查应用支持目录的权限与可用空间。")
            }
        }
    }

    struct Keys: Sendable {
        let read: @Sendable () throws -> SymmetricKey?
        let create: @Sendable (SymmetricKey) throws -> Void
        let remove: @Sendable () throws -> Void

        private static func query() -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "LEODeck") + ".ai-conversation",
             kSecAttrAccount as String: "local.archive.v1",
             kSecAttrSynchronizable as String: false]
        }

        static let keychain = Keys(read: {
            var request = query()
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = item as? Data, data.count == 32 else { throw Failure.locked }
            return SymmetricKey(data: data)
        }, create: { key in
            var request = query()
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            request[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw Failure.locked }
        }, remove: {
            let status = SecItemDelete(query() as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.locked }
        })
    }

    #if DESKTOP_GUI_REGRESSION
    static let shared = DesktopGUIRegression.testArchive()
    #else
    static let shared = AIConversationArchive(
        folder: EnvironmentFiles.applicationSupport.directory.appendingPathComponent("AI Conversations", isDirectory: true),
        suite: nil, keys: .keychain)
    #endif
    static let didChange = Notification.Name("LEODeck.AIConversationArchive.changed")
    static let daysKey = "aiConversationArchive.days"
    private static let cutoffKey = "aiConversationArchive.cutoff"
    private static let supported = [1, 7, 30]
    static var enabled: Bool { enabled(in: .standard) }
    static func enabled(in defaults: UserDefaults) -> Bool { supported.contains(defaults.integer(forKey: daysKey)) }

    private let folder: URL
    private let keys: Keys
    private let defaults: UserDefaults
    private let clock: @Sendable () -> Date
    private let files = FileManager.default
    private let aad = Data("LEODeck/AIConversationArchive/v1".utf8)
    private let limit = 16 * 1024 * 1024
    private var file: URL { folder.appendingPathComponent("sessions.v1") }
    private var days: Int { defaults.integer(forKey: Self.daysKey) }
    private var cutoff: Date { defaults.object(forKey: Self.cutoffKey) as? Date ?? .distantFuture }
    private var deleted = Set<UUID>()
    private var expiryTask: Task<Void, Never>?
    private var retryLockedSweep = false

    init(folder: URL, suite: String?, keys: Keys, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.folder = folder
        self.keys = keys
        self.defaults = suite.map { UserDefaults(suiteName: $0)! } ?? .standard
        self.clock = clock
    }

    /// Bind local access to the actual context, authentication overrides, workspace namespace and UID.
    /// No environment, Kubernetes path or identity is represented in a file name or UI identifier.
    private func identity(for scope: AIPodScope) throws -> Data? {
        let target: [String]
        switch scope.mode {
        case .resource:
            // Keep the exact v1 identity for existing resource archives.
            guard let uid = scope.pod.uid, !uid.isEmpty else { return nil }
            target = [scope.pod.kind.rawValue, scope.pod.namespace, scope.pod.name, uid]
        case .general, .cluster:
            target = ["chat.v1", scope.mode.rawValue]
        }
        let connection = scope.connection
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let values = try [
            encoder.encode(connection.environmentScope), encoder.encode(connection.context),
            encoder.encode(connection.environmentOverrides.variables),
            encoder.encode(connection.environmentOverrides.unset.sorted()),
            encoder.encode(scope.workspaceNamespace),
            encoder.encode(target)
        ]
        return Data(SHA256.hash(data: try encoder.encode(values)))
    }

    private func privacy(_ policy: AIPrivacyPolicy, customKeys: String) -> Data {
        Data(SHA256.hash(data: Data("\(policy.strict)/\(policy.offlineOnly)/\(policy.confirmExternal)/\(customKeys)".utf8)))
    }

    private func sanitize(_ value: String, for scope: AIPodScope, customKeys: String) -> String {
        var clean = AIEvidenceText.redact(value, preservingLogLines: false, strict: true, customKeys: customKeys)
        let identifiers = [scope.pod.name, scope.pod.namespace, scope.pod.uid ?? "",
                           scope.connection.context.name, scope.connection.context.context.user,
                           scope.workspaceNamespace.name ?? "", scope.connection.context.context.cluster]
        for id in identifiers.sorted(by: { $0.count > $1.count }) where !id.isEmpty {
            let literal = NSRegularExpression.escapedPattern(for: id)
            clean = clean.replacingOccurrences(of: "(?i)(?<![a-z0-9])" + literal + "(?![a-z0-9])",
                                                with: "[REDACTED]", options: .regularExpression)
        }
        return AIEvidenceText.clip(clean, bytes: 2048)
    }

    func save(_ turns: [AIDiagnosisTurn], for scope: AIPodScope, sessionID: UUID,
              replacing liveIDs: Set<UUID>? = nil) throws {
        guard Self.supported.contains(days), !deleted.contains(sessionID),
              let identity = try identity(for: scope) else { return }
        let policy = AIPrivacyPolicy.load(scope.connection, from: defaults)
        let customKeys = defaults.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? ""
        let now = clock()
        let expires = now.addingTimeInterval(-Double(days) * 86400)
        let since = cutoff
        let items: [Entry] = turns.suffix(100).compactMap { turn in
            guard turn.allowedForMemory, !turn.relatedEvidence, turn.createdAt >= since, turn.createdAt > expires, turn.createdAt <= now,
                  turn.privacy == policy, turn.customKeys == customKeys else { return nil }
            return Entry(id: turn.id, capturedAt: turn.input.capturedAt,
                         question: sanitize(turn.input.question, for: scope, customKeys: customKeys),
                         summary: sanitize(turn.diagnosis.summary, for: scope, customKeys: customKeys), created: turn.createdAt)
        }
        let (key, sessions) = try openArchive()
        var next = sessions.filter { $0.id != sessionID || $0.scope != identity }
        let fingerprint = privacy(policy, customKeys: customKeys)
        var entries = items
        if let liveIDs, scope.mode != .resource,
           let previous = sessions.first(where: { $0.id == sessionID && $0.scope == identity && $0.privacy == fingerprint }) {
            // Only replace this window's live turns. Read prior summaries from the authenticated
            // archive, never from a stale UI copy after expiry, deletion or a concurrent save.
            let replaced = liveIDs.union(items.map(\.id))
            entries += previous.entries.filter { !replaced.contains($0.id) }
            entries.sort { $0.created < $1.created }
        }
        if let latest = entries.last {
            next.append(Session(id: sessionID, updated: latest.created, entries: Array(entries.suffix(100)),
                                scope: identity, privacy: fingerprint))
        }
        try Task.checkCancellation()
        try commit(next, key: key)
    }

    func load(for scope: AIPodScope) throws -> [Session] {
        guard Self.supported.contains(days), let identity = try identity(for: scope) else { return [] }
        let policy = privacy(AIPrivacyPolicy.load(scope.connection, from: defaults),
                             customKeys: defaults.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? "")
        let (_, sessions) = try openArchive()
        return sessions.filter { $0.scope == identity && $0.privacy == policy }.sorted { $0.updated > $1.updated }
    }

    func remove(_ id: UUID, for scope: AIPodScope) throws {
        guard let identity = try identity(for: scope) else { return }
        guard Self.supported.contains(days) else { return }
        let (key, sessions) = try openArchive()
        let next = sessions.filter { $0.scope != identity || $0.id != id }
        // Only suppress queued writes after a successful deletion, including a pending first save.
        if next.count < sessions.count {
            try commit(next, key: key)
            notify(removed: id)
        }
        deleted.insert(id)
    }

    /// Starting or resuming archiving never backfills conversations created while it was disabled.
    func setRetention(_ requested: Int) throws {
        guard Self.supported.contains(requested) else { throw Failure.invalid }
        let now = clock()
        let wasEnabled = Self.supported.contains(days)
        let exists = try hasFile()
        if !exists {
            if try keys.read() == nil { try keys.create(SymmetricKey(size: .bits256)) }
        }
        if wasEnabled {
            // Sweep with the previous retention first, so an extension cannot bring expired entries back.
            _ = try openArchive()
        } else {
            guard !exists else { throw Failure.invalid }
            defaults.set(now, forKey: Self.cutoffKey)
        }
        defaults.set(max(cutoff, now.addingTimeInterval(-Double(requested) * 86400)), forKey: Self.cutoffKey)
        defaults.set(requested, forKey: Self.daysKey)
        defer { notify() }
        _ = try openArchive()
    }

    /// Can be invoked even when the key is unavailable or the file is corrupt.
    func erase() throws {
        expiryTask?.cancel()
        retryLockedSweep = false
        defaults.removeObject(forKey: Self.daysKey)
        defer { notify() }
        defaults.removeObject(forKey: Self.cutoffKey)
        if try hasFile() {
            do { try files.removeItem(at: file) } catch { throw Failure.storage }
        }
        try keys.remove()
    }

    private func notify(removed: UUID? = nil) {
        NotificationCenter.default.post(name: Self.didChange, object: removed)
    }

    private func hasFile() throws -> Bool {
        var info = stat()
        if lstat(folder.path, &info) != 0 {
            guard errno == ENOENT else { throw Failure.storage }
            return false
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              AILocalCLIConfiguration.physicalPath(folder.path) == folder.path else { throw Failure.storage }
        if lstat(file.path, &info) != 0 {
            guard errno == ENOENT else { throw Failure.storage }
            return false
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw Failure.storage }
        return true
    }

    private func openArchive() throws -> (SymmetricKey, [Session]) {
        guard let key = try keys.read() else { throw Failure.locked }
        retryLockedSweep = false
        guard try hasFile() else { return (key, []) }
        let sessions: [Session]
        do {
            let payload = try AICodexEnvironment.read(file.path, limit: limit, owned: true)
            let box = try AES.GCM.SealedBox(combined: payload)
            let plain = try AES.GCM.open(box, using: key, authenticating: aad)
            sessions = try JSONDecoder().decode([Session].self, from: plain)
        } catch { throw Failure.invalid }
        let expires = clock().addingTimeInterval(-Double(days) * 86400)
        let since = cutoff
        var changed = false
        let retained = sessions.compactMap { session -> Session? in
            let entries = session.entries.filter { $0.created > expires && $0.created >= since }
            if entries.count == session.entries.count { return session }
            changed = true
            guard let updated = entries.last?.created else { return nil }
            return Session(id: session.id, updated: updated, entries: entries, scope: session.scope, privacy: session.privacy)
        }
        if changed {
            try commit(retained, key: key)
            notify()
        } else { scheduleExpiry(retained) }
        return (key, retained)
    }

    private func commit(_ sessions: [Session], key: SymmetricKey) throws {
        guard !sessions.isEmpty else {
            if try hasFile() {
                do { try files.removeItem(at: file) } catch { throw Failure.storage }
            }
            expiryTask?.cancel()
            return
        }
        let encoded = try JSONEncoder().encode(sessions)
        guard encoded.count <= limit - 28 else { throw Failure.capacity }
        guard let ciphertext = try AES.GCM.seal(encoded, using: key, authenticating: aad).combined else { throw Failure.invalid }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = try hasFile()
            var url = folder
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try url.setResourceValues(flags)
            try ciphertext.write(to: file, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { throw Failure.storage }
        scheduleExpiry(sessions)
    }

    private func scheduleExpiry(_ sessions: [Session]) {
        expiryTask?.cancel()
        guard let first = sessions.compactMap({ $0.entries.first?.created }).min() else { return }
        let interval = max(1, first.timeIntervalSince(clock()) + Double(days) * 86400)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            await self?.sweep()
        }
    }

    func sweep() {
        guard Self.supported.contains(days) else { return }
        do { _ = try openArchive() }
        catch Failure.locked {
            retryLockedSweep = true
            notify()
        } catch { notify() }
    }

    // A locked keychain can interrupt the one-shot expiry task. Retry on activation
    // without polling the keychain or reopening a healthy archive on every focus change.
    func retrySweepIfNeeded() {
        if retryLockedSweep { sweep() }
    }
}
