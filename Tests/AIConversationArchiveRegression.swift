import CryptoKit
import Foundation
import Synchronization

/// Uses an isolated preferences suite and in-memory key provider. Never accesses the user's Keychain.
@MainActor
enum AIConversationArchiveRegression {
    private struct Reply: AIModelClient {
        let general: Bool
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            general ? #"{"summary":"archived-answer-marker","evidenceIDs":[],"nextSteps":[]}"#
                : #"{"summary":"archived-answer-marker","evidenceIDs":["S1"],"nextSteps":[]}"#
        }
    }

    private static func verifyChatRecovery(archive: AIConversationArchive, reopen: () -> AIConversationArchive,
                                           defaults: UserDefaults, connection: DesktopConnection,
                                           config: AIProviderConfiguration) async throws {
        let namespace = DesktopNamespace.named("private-ns")
        let general = AIPodScope.chat(.general, connection: connection, namespace: namespace)
        let cluster = AIPodScope.chat(.cluster, connection: connection, namespace: namespace)
        func window(_ store: AIConversationArchive, marker: String) -> DesktopAIAssistant {
            let assistant = DesktopAIAssistant(isEnabled: true, defaults: defaults, archive: store)
            assistant.providerForScope = { _ in config }
            assistant.validSummary = { _ in true }
            assistant.readSummary = {
                AIClusterSummary(evidence: [.init(id: "S1", kind: .status, title: "Pods", text: marker)])
            }
            return assistant
        }
        func send(_ assistant: DesktopAIAssistant, question: String) async {
            assistant.question = question
            assistant.send(configuration: config, client: Reply(general: assistant.current.mode == .general))
            await assistant.current.task?.value
        }
        let first = window(archive, marker: "old-status")
        var ids = [UUID]()
        for scope in [general, cluster] {
            guard first.create(scope) else { throw DesktopReadError("No chat") }
            first.refresh()
            await first.current.task?.value
            ids.append(first.current.id)
            first.remember = false
            await send(first, question: "never-persist")
            await send(first, question: "approved-\(scope.mode.rawValue) private-ns password=private-marker")
            first.question = "unsubmitted-draft"
        }
        first.close()
        await DesktopAIAssistant.finishArchiveWrites()
        let store = reopen()
        let next = window(store, marker: "new-status")
        _ = next.create(cluster)
        next.question = "keep this draft"
        let draft = next.current
        for (id, scope) in zip(ids, [general, cluster]) {
            let records = try await next.archivedSessions(for: scope.mode)
            guard records.count == 1, records.first?.id == id, records[0].entries.count == 1,
                  let entry = records.first?.entries.first, entry.question.contains("approved-"),
                  !entry.question.contains("private-"), !entry.question.contains("draft"),
                  entry.summary == "archived-answer-marker" else { throw DesktopReadError("Chat scope, privacy or redaction") }
            let other = AIPodScope.chat(scope.mode, connection: connection, namespace: .named("other"))
            let wrong = try await store.load(for: other)
            MaintenanceSmoke.check(wrong.isEmpty, "namespace isolation for chat archives")
            guard try await next.restoreArchive(id, for: scope.mode) else { throw DesktopReadError("Chat restore") }
            await next.current.task?.value
            next.question = "follow-up"
            guard let preview = next.preview(for: config), preview.historyCount == 0,
                  !preview.messages.map(\.content).joined().contains("archived-answer-marker"),
                  next.current.id == id, next.current.restoredEntries.count == 1, next.turns.isEmpty,
                  draft.question == "keep this draft",
                  scope.mode == .general ? preview.input.evidence.isEmpty : preview.input.evidence.first?.text == "new-status"
            else { throw DesktopReadError("Restore changed a draft, sent old history or trusted old evidence") }
            let restored = next.current
            guard try await next.restoreArchive(id, for: scope.mode), next.current === restored,
                  next.question == "follow-up" else { throw DesktopReadError("Repeated restore lost draft") }
            await send(next, question: "follow-up")
            let extended = try await next.archivedSessions()
            guard extended.count == 1, extended[0].entries.count == 2,
                  extended[0].entries.last?.question == "follow-up", let latest = next.turns.last
            else { throw DesktopReadError("Continuation replaced archived summaries") }
            next.excludeTurn(latest.id, remove: true)
            let trimmed = try await next.archivedSessions()
            MaintenanceSmoke.check(trimmed.first?.entries.map(\.id) == [entry.id], "remove a new turn without losing restored entries")
            let peer = window(store, marker: "peer-status")
            _ = peer.create(general)
            guard try await peer.restoreArchive(id, for: scope.mode) else { throw DesktopReadError("Second window restore") }
            await peer.current.task?.value
            await send(next, question: "first window")
            await send(peer, question: "another window")
            let merged = try await next.archivedSessions()
            guard let entries = merged.first?.entries, entries.count == 3,
                  Set(entries.map(\.question)) == [entry.question, "first window", "another window"]
            else { throw DesktopReadError("Two windows overwrote the restored chat") }
            try await next.removeArchive(id, for: scope.mode)
            peer.persist(peer.current)
            let removed = try await next.archivedSessions()
            MaintenanceSmoke.check(removed.isEmpty && restored.restoredEntries.isEmpty, "delete restored archive")
        }
        let disconnected = AIPodScope.chat(.general, connection: DesktopWorkspace.standaloneAI, namespace: .all)
        _ = next.create(disconnected)
        next.refresh()
        await send(next, question: "disconnected")
        let standaloneID = next.current.id
        next.close()
        let last = window(reopen(), marker: "none")
        _ = last.create(disconnected)
        guard try await last.restoreArchive(standaloneID, for: .general),
              last.current.restoredEntries.first?.question == "disconnected",
              last.archiveScope(for: .cluster) == nil else { throw DesktopReadError("Disconnected chat restore") }
        last.deleteSession(last.current)
        await DesktopAIAssistant.finishArchiveWrites()
        print("PASS general, cluster and disconnected archive restore after window close and relaunch, continuation, privacy and deletion")
    }

    static func run() async throws {
        let suite = "archive-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let files = FileManager.default
        guard let tmp = AILocalCLIConfiguration.physicalPath(files.temporaryDirectory.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let root = URL(fileURLWithPath: tmp, isDirectory: true).appendingPathComponent(suite, isDirectory: true)
        let payload = root.appendingPathComponent("sessions.v1")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: root)
        }
        let key = Mutex<SymmetricKey?>(nil)
        let locked = Mutex(false)
        let keyReads = Mutex(0)
        let time = Mutex(Date().addingTimeInterval(-5))
        let keys = AIConversationArchive.Keys(read: {
            keyReads.withLock { $0 += 1 }
            if locked.withLock({ $0 }) { throw AIConversationArchive.Failure.locked }
            return key.withLock { $0 }
        }, create: { value in key.withLock { $0 = value } }, remove: { key.withLock { $0 = nil } })
        let archive = AIConversationArchive(folder: root, suite: suite, keys: keys, clock: { time.withLock { $0 } })
        let id = UUID()
        func makeScope(user: String = "fixture", cluster: String = "cluster", uid: String? = "uid") -> AIPodScope {
            let context = KubernetesContext(name: "test", context: .init(cluster: cluster, user: user))
            return .init(connection: .init(context: context, executable: "/usr/bin/false", environment: [:]),
                         workspaceNamespace: .named("ns"),
                         pod: .init(kind: .pods, name: "sample-resource", namespace: "ns", uid: uid))
        }
        let scope = makeScope()
        let config = try AIProviderConfiguration.api(.init(address: "https://private.invalid/api", model: "model"))
        func turn(_ question: String) -> AIDiagnosisTurn {
            let item = AIEvidence(id: "S1", kind: .status, title: "fixture", text: "raw-evidence-marker")
            let input = AIDiagnosisInput(question: question, namespace: "ns", pod: "sample-resource",
                                         capturedAt: Date(), logCapturedAt: nil, evidence: [item], notices: [])
            let diagnosis = AIDiagnosis(summary: "sample-resource at 10.11.12.13", evidenceIDs: ["S1"],
                                        nextSteps: [], missingInformation: nil)
            return .init(configuration: config, input: input, diagnosis: diagnosis, log: nil)
        }
        let before = turn("before-opt-in")
        try await archive.save([before], for: scope, sessionID: id)
        MaintenanceSmoke.check(!files.fileExists(atPath: root.path) && key.withLock { $0 == nil }, "memory only by default")
        time.withLock { $0 = Date() }
        try await archive.setRetention(1)
        var hidden = turn("never-persist")
        hidden.allowedForMemory = false
        let visible = turn("approved-question password=private-marker")
        time.withLock { $0 = Date().addingTimeInterval(10) }
        try await archive.save([before, hidden, visible], for: scope, sessionID: id)
        let ciphertext = try Data(contentsOf: payload)
        MaintenanceSmoke.check(ciphertext.range(of: Data("approved-question".utf8)) == nil, "no plaintext archive")
        let reopened = AIConversationArchive(folder: root, suite: suite, keys: keys, clock: { time.withLock { $0 } })
        let items = try await reopened.load(for: scope)
        guard items.count == 1, items[0].id == id, items[0].entries.count == 1, let entry = items[0].entries.first else {
            throw DesktopReadError("Missing or unauthorized archive entries")
        }
        MaintenanceSmoke.check(entry.question.contains("approved-question") && !entry.question.contains("private-marker")
            && !entry.summary.contains("sample-resource") && !entry.summary.contains("10.11.12.13"),
            "archive masks secrets and identifiers")
        for target in [makeScope(user: "new"), makeScope(cluster: "other"), makeScope(uid: "new"), makeScope(uid: nil)] {
            let result = try await reopened.load(for: target)
            MaintenanceSmoke.check(result.isEmpty, "resource and cluster identities are isolated")
        }
        AIPrivacyPolicy(strict: true).save(scope.connection, to: defaults)
        let stricter = try await reopened.load(for: scope)
        MaintenanceSmoke.check(stricter.isEmpty, "archived text is hidden after a policy change")
        AIPrivacyPolicy().save(scope.connection, to: defaults)
        try await verifyChatRecovery(archive: archive, reopen: {
            AIConversationArchive(folder: root, suite: suite, keys: keys, clock: { time.withLock { $0 } })
        }, defaults: defaults, connection: scope.connection, config: config)
        let priorToLock = try Data(contentsOf: payload)
        locked.withLock { $0 = true }
        do {
            try await archive.save([visible], for: scope, sessionID: id)
            throw DesktopReadError("Archive updated with a locked keychain")
        } catch AIConversationArchive.Failure.locked {}
        let intact = try Data(contentsOf: payload)
        MaintenanceSmoke.check(intact == priorToLock, "locked storage never falls back to plaintext")
        locked.withLock { $0 = false }
        time.withLock { $0 = $0.addingTimeInterval(86400) }
        try await archive.setRetention(30)
        let expired = try await archive.load(for: scope)
        MaintenanceSmoke.check(expired.isEmpty && !files.fileExists(atPath: payload.path), "expiry before extending retention")
        let next = UUID()
        let second = turn("recent")
        try await archive.save([second], for: scope, sessionID: next)
        try await archive.remove(next, for: scope)
        try await archive.save([second], for: scope, sessionID: next)
        let removed = try await archive.load(for: scope)
        MaintenanceSmoke.check(removed.isEmpty, "late autosave cannot restore a deleted session")
        let racing = UUID()
        async let writing: Void = archive.save([second], for: scope, sessionID: racing)
        try await archive.remove(racing, for: scope)
        try await writing
        let concurrent = try await archive.load(for: scope)
        MaintenanceSmoke.check(concurrent.isEmpty, "deletion also wins when it reaches storage before the first save")
        let field = "fixture_internal_reference"
        defaults.set(field, forKey: AIEvidenceText.customKeysDefaultsKey)
        var custom = turn("question \(field)=custom-private-marker")
        custom.customKeys = field
        try await archive.save([custom], for: scope, sessionID: UUID())
        let redacted = try await archive.load(for: scope)
        MaintenanceSmoke.check(redacted.first?.entries.first?.question.contains("custom-private-marker") == false,
                               "archive redaction uses the same preferences as the saved privacy policy")
        locked.withLock { $0 = true }
        time.withLock { $0 = $0.addingTimeInterval(31 * 86400) }
        await archive.sweep()
        MaintenanceSmoke.check(files.fileExists(atPath: payload.path), "lock preserves archive until authenticated expiry")
        locked.withLock { $0 = false }
        await archive.retrySweepIfNeeded()
        let reads = keyReads.withLock { $0 }
        await archive.retrySweepIfNeeded()
        MaintenanceSmoke.check(!files.fileExists(atPath: payload.path) && keyReads.withLock { $0 } == reads,
                               "activation retries a locked expiry once without polling a healthy keychain")
        try ciphertext.dropLast().write(to: payload)
        do {
            _ = try await archive.load(for: scope)
            throw DesktopReadError("Truncated encrypted data was accepted")
        } catch AIConversationArchive.Failure.invalid {}
        try await archive.erase()
        MaintenanceSmoke.check(!files.fileExists(atPath: payload.path) && key.withLock { $0 == nil },
                               "archive erasure also removes its key")
        print("PASS encrypted conversation history, opt-in, private turns, scope, redaction, lock, expiry, corruption and deletion")
    }
}
