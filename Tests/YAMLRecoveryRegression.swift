import Foundation

extension MaintenanceSmoke {
    static func verifyYAMLRecovery() async throws {
        let cache = YAMLParseCache()
        for scalar in ["on", "0123", "12:30", "'on'", "true", "80"] {
            let parsed = try await cache.parse("spec:\n  containers:\n  - name: web\n    value: " + scalar)
            check(parsed.position(forChangeID: "/spec/containers/@name=web/value") == .init(line: 4, column: 5),
                  "navigate to a nested field by name")
            let ambiguous = ["on", "0123", "12:30"].contains(scalar)
            check(ambiguous ? parsed.implicit == .init(line: 4, column: 12) : parsed.implicit == nil,
                  "only flag ambiguous YAML conversions, with source position")
        }
        let composed = try await cache.parse("key: é")
        let decomposed = try await cache.parse("key: e\u{301}")
        check(composed.data != decomposed.data, "parse reuse must be byte-exact")
        let request = UUID()
        func version(_ version: String, _ count: Int, _ image: String, uid: String = "a") async throws -> ResourceMutationPreview {
            let object: [String: Any] = [
                "apiVersion": "apps/v1", "kind": "Deployment", "metadata": ["name": "web", "namespace": "qa"],
                "spec": ["replicas": count, "template": ["spec": ["containers": [["name": "api", "image": image]]]]]
            ]
            let data = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
            return .init(requestID: request, identity: .init(apiVersion: "apps/v1", kind: "Deployment", uid: uid, version: version),
                         yaml: try await ConfigurationYAMLParser.renderResource(data), original: data, job: nil, jobName: nil)
        }
        let base = try await version("1", 2, "v1")
        let local = try await version("1", 2, "v2")
        let live = try await version("2", 4, "v1")
        guard let first = try await DesktopYAMLDraftRecovery.reconcile(previous: base, local: local.yaml!, updated: live)
        else { fatalError("missing recovery") }
        let result = try await ResourceMutations.review(first.proposed, preview: live)
        let diff = try YAMLMergeEngine.differences(from: live.original!, to: result.editedJSON!)
        check(first.proposed.contains("replicas: 4") && first.proposed.contains("v2") &&
              !first.touchesRemote(diff), "a clean merge retains remote replicas and applies the local image")
        let pasted = try YAMLMergeEngine.differences(from: live.original!, to: local.original!)
        check(first.touchesRemote(pasted), "pasting a stale manifest must flag a remote overwrite")
        for path in ["/spec", "/spec/replicas/\u{301}field"] {
            check(first.touchesRemote([.init(id: path, path: path, base: nil, local: nil, remote: nil)]),
                  "removing a parent or replacing a nested field can undo a server edit")
        }
        let edited = first.proposed.replacingOccurrences(of: "image: v2", with: "image: v3")
        let next = try await version("3", 5, "v4")
        guard let second = try await DesktopYAMLDraftRecovery.reconcile(previous: live, local: edited, updated: next, prior: first)
        else { fatalError("missing second recovery") }
        var choices = YAMLMergeChoices()
        check(second.firstDraft == local.yaml && second.firstOriginal == base.yaml && second.local == edited &&
              choices.remaining(second.engine) == 1, "second conflict retains the initial draft and current work")
        do {
            _ = try await second.resolve(choices)
            check(false, "unresolved conflict may not produce an editable result")
        } catch ConfigurationFailure.conflict {}
        let field = second.engine.conflicts[0]
        choices.decisions[field.id] = .local
        let ours = try await second.resolve(choices)
        choices.decisions[field.id] = .remote
        let theirs = try await second.resolve(choices)
        check(ours.contains("replicas: 5") && ours.contains("image: v3") && theirs == next.yaml,
              "choosing an image never resets independent remote changes")
        let applied = try await DesktopYAMLDraftRecovery.reconcile(previous: base, local: local.yaml!, updated: local)
        check(applied?.engine.conflicts.isEmpty == true && applied?.proposed == local.yaml, "no second write for identical edits")
        let undoApplied = try YAMLMergeEngine.differences(from: local.original!, to: base.original!)
        check(applied?.touchesRemote(undoApplied) == true, "a paste can also undo an identical concurrent edit")
        let later = try await version("4", 4, "v2")
        let concurrent = try await version("5", 5, "v2")
        let another = try await DesktopYAMLDraftRecovery.reconcile(previous: local, local: later.yaml!,
                                                                  updated: concurrent, prior: applied)
        check(another?.touchesRemote(undoApplied) == true && another?.firstOriginal == base.yaml,
              "a later merge retains overwrite detection and the initial base")
        let clean = try await DesktopYAMLDraftRecovery.reconcile(previous: local, local: local.yaml!,
                                                                updated: concurrent, prior: applied)
        check(clean?.latest == concurrent.yaml && clean?.proposed == concurrent.yaml &&
              clean?.firstDraft == local.yaml && clean?.touchesRemote(undoApplied) == true,
              "a clean draft still advances its baseline without losing the first draft")
        do {
            _ = try await DesktopYAMLDraftRecovery.reconcile(previous: base, local: local.yaml!, updated: live, prior: first)
            check(false, "an unrelated previous merge must not supply draft history")
        } catch ResourceMutationFailure.targetChanged {}
        let status = try await version("9", 2, "v1")
        let same = try await DesktopYAMLDraftRecovery.reconcile(previous: base, local: local.yaml!, updated: status)
        check(same == nil, "status-only updates do not rewrite the draft")
        do {
            _ = try await DesktopYAMLDraftRecovery.reconcile(previous: base, local: local.yaml!,
                                                            updated: version("4", 2, "v1", uid: "replacement"))
            check(false, "UID replacement must never rebase")
        } catch ResourceMutationFailure.targetChanged {}

        func config(_ data: [String: String], secret: Bool = false, uid: String = "uid", immutable: Bool = false,
                    version: String = "9", binary: [String: String]? = nil) -> KubernetesConfiguration {
            .init(kind: secret ? "Secret" : "ConfigMap",
                  metadata: .init(name: "config", namespace: "qa", uid: uid, resourceVersion: version),
                  type: secret ? "Opaque" : nil, data: data, binaryData: binary, immutable: immutable)
        }
        let old = config(["a": "1", "b": "2"])
        let draft = config(["a": "3", "b": "2"])
        let current = config(["a": "1", "b": "4", "c": "5"])
        let moved = [ConfigurationEntry(section: .binaryData, format: .base64, key: "a", value: "YQ==")]
        let move = try ConfigurationDraftRecovery(original: config(["a": "1"]), entries: moved, latest: config(["a": "2"]))
        let selected = try move.resolve(.init(decisions: ["/a": .local]))
        check(move.engine.conflicts.count == 1 && selected.count == 1 && selected.first?.section == .binaryData,
              "moving a key to binaryData competes with a text edit and never duplicates the key")
        let configMerge = try ConfigurationDraftRecovery(original: old, entries: draft.entries, latest: current)
        let merged = try configMerge.resolve(.init())
        let review = try current.review(merged)
        check(review.changes.map(\.key) == ["a"] && merged.map(\.value) == ["3", "4", "5"],
              "configuration recovery retains concurrent edits and adds without resubmitting them as user edits")
        let scope = KubernetesLookupScope(connection: KubernetesConnection(
            context: .init(name: "test", context: .init(cluster: "test", user: "fixture", namespace: nil)),
            executable: "/usr/bin/false", environment: [:]), namespace: "qa")
        let command = review.terminalCommand(in: scope) ?? ""
        check(command.contains("/data/a") && !command.contains(#""b":"4""#) && !command.contains(#""c":"5""#),
              "a full ConfigMap edit submits only reviewed keys")
        let expected = ["a": "3", "b": "4", "c": "5"]
        check(review.confirms(config(expected, version: "10")) && !review.confirms(config(expected)) &&
              !review.confirms(config(expected, uid: "other", version: "10")) &&
              !review.confirms(config(expected, immutable: true, version: "10")) &&
              !review.confirms(config(["a": "3", "b": "4"], version: "10")),
              "configuration verification requires a new version, same UID and complete intended values")
        let locked = KubernetesConfiguration.newDraft(for: .init(kind: .configMap, name: "config"), in: scope, immutable: true)
        let creation = try locked.review(draft.entries, operation: .create)
        check(creation.confirms(config(draft.data!, immutable: true)) && !creation.confirms(draft),
              "a create response must preserve the reviewed immutable setting")
        let remove = try current.reviewRemoving(.init(section: .data, name: "b"))
        let add = try current.reviewEntry(.init(section: .binaryData, format: .base64, key: "d", value: "YQ=="),
                                          replacing: nil)
        check(remove.confirms(config(["a": "1", "c": "5"], version: "10")) &&
              !remove.confirms(config(["a": "1"], version: "10")) &&
              add.confirms(config(current.data!, version: "10", binary: ["d": "YQ=="])) &&
              !add.confirms(config(current.data!, version: "10")),
              "single-key reviews verify deletion, addition and preservation of unrelated keys")
        let changed = try config(["k": "foo"]).review(config(["k": "é"]).entries)
        check(!changed.confirms(config(["k": "e\u{301}"], version: "10")), "configuration verification preserves value bytes")
        let mixed = config(["z": "text"], binary: ["a": "YQ=="])
        let sameMixed = try ConfigurationDraftRecovery(original: old, entries: mixed.entries, latest: mixed)
        let sameEntries = try sameMixed.resolve(.init())
        check(sameEntries.map(\.configurationKey) == mixed.entries.map(\.configurationKey),
              "equal text/binary merges use baseline section order")
        var history = ConfigurationMergeHistory()
        history.record(configMerge, draft: "draft-1")
        let nextConfig = config(["a": "1", "b": "4", "c": "6"], version: "10")
        let laterMerge = try ConfigurationDraftRecovery(original: current, entries: merged, latest: nextConfig)
        history.record(laterMerge, draft: "draft-2")
        let revertOld = try nextConfig.review(config(["a": "1", "b": "2", "c": "6"]).entries)
        check(history.firstDraft == "draft-1" && history.lastDraft == "draft-2" &&
              !history.touchesRemote(review) && history.touchesRemote(revertOld),
              "pasting a stale configuration after another merge must still require overwrite confirmation")
        for replacement in [config([:], uid: "replacement"), config([:], immutable: true)] {
            do {
                _ = try ConfigurationDraftRecovery(original: old, entries: draft.entries, latest: replacement)
                check(false, "a replaced or immutable resource cannot accept a draft")
            } catch ConfigurationFailure.conflict {} catch ConfigurationFailure.immutable {}
        }
        let secret = config(["key": "YQ=="], secret: true)
        let input = [ConfigurationEntry(section: .data, format: .text, key: "key", value: "private")]
        let conflict = try ConfigurationDraftRecovery(original: secret, entries: input, latest: config(["key": "Yg=="], secret: true))
        let key = conflict.engine.conflicts[0]
        check([key.local, key.base, key.remote].allSatisfy { conflict.display($0) == "••••••" },
              "secret merge comparisons never show plaintext or base64")
        let resolved = try conflict.resolve(.init(decisions: [key.id: .local]))
        check(resolved.first?.value == "private", "secret merge keeps the chosen bytes")
        let masked = try secret.review(resolved).hidingSecretValues()
        let savedWithDifferentType = KubernetesConfiguration(kind: "Secret",
            metadata: .init(name: "config", namespace: "qa", uid: "uid", resourceVersion: "10"),
            type: "example.test/custom", data: ["key": Data("private".utf8).base64EncodedString()], binaryData: nil, immutable: nil)
        check(masked.confirms(config(["key": Data("private".utf8).base64EncodedString()], secret: true, version: "10")) &&
              !masked.confirms(savedWithDifferentType) &&
              !masked.confirms(config(["key": "YQ=="], secret: true, version: "10")),
              "secret verification uses actual intended bytes even when the diff is masked")
        print("PASS repeated YAML conflicts, stale paste detection, field choices, configuration recovery and Secret masking")
    }
}
