import Foundation

extension MaintenanceSmoke {
    static func verifyYAMLMerge() throws {
        func json(_ value: String) -> Data { Data(value.utf8) }
        func merge(_ base: String, _ local: String, _ remote: String) throws -> YAMLMergeEngine {
            try YAMLMergeEngine(base: json(base), local: json(local), remote: json(remote))
        }
        func expect(_ plan: YAMLMergeEngine, _ value: String, takingLocal: Set<String> = []) throws {
            let actual = try plan.merged(takingLocal: takingLocal)
            let expected = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: json(value)),
                                                      options: [.sortedKeys, .withoutEscapingSlashes])
            check(actual == expected, "unexpected merge result: " + String(decoding: actual, as: UTF8.self))
        }

        func deployment(_ containers: String, replicas: Int = 2) -> String {
            #"{"apiVersion":"apps/v1","kind":"Deployment","spec":{"replicas":\#(replicas),"template":{"spec":{"containers":[\#(containers)]}}}}"#
        }
        let web = #"{"name":"web","image":"v1","env":[{"name":"PORT","value":"80"},{"name":"MODE","value":"dev"}]}"#
        let sidecar = #"{"name":"sidecar","image":"log"}"#
        let containers = web + "," + sidecar
        let local = containers.replacingOccurrences(of: "v1", with: "v2").replacingOccurrences(of: "80", with: "81")
        let remote = containers.replacingOccurrences(of: "dev", with: "prod")
        let merged = local.replacingOccurrences(of: "dev", with: "prod")
        let base = deployment(containers)
        let plan = try merge(base, deployment(local), deployment(remote, replicas: 4))
        let image = "spec.template.spec.containers[name=web].image"
        let env = "spec.template.spec.containers[name=web].env"
        check(plan.conflicts.isEmpty && plan.automatic.map(\.path) == [env + "[name=PORT].value", image]
              && plan.remoteOnly.map(\.path) == ["spec.replicas", env + "[name=MODE].value"],
              "separate container and env edits must merge by name, preserving remote replicas")
        try expect(plan, deployment(merged, replicas: 4))
        let diff = try YAMLMergeEngine.differences(from: json(base), to: json(deployment(local)))
        check(diff.map(\.path) == plan.automatic.map(\.path) && diff.last?.base == #""v1""# && diff.last?.local == #""v2""#,
              "preview names only the changed leaves and preserves JSON value types")

        let same = try merge(base, deployment(local), deployment(local))
        check(same.conflicts.isEmpty && same.automatic.isEmpty && same.remoteOnly.isEmpty, "matching edits need no decisions")
        check(same.remotePaths == Set(diff.map(\.id)), "agreeing edits must still be guarded against a later stale paste")
        try expect(same, deployment(local))
        let rival = remote.replacingOccurrences(of: "v1", with: "v3")
        let contested = try merge(base, deployment(local), deployment(rival, replicas: 4))
        check(contested.conflicts.map(\.path) == [image], "two edits to the same image need a single decision")
        try expect(contested, deployment(merged.replacingOccurrences(of: "v2", with: "v3"), replicas: 4))
        try expect(contested, deployment(merged, replicas: 4), takingLocal: Set(contested.conflicts.map(\.id)))
        let inserted = sidecar + "," + web
        let adding = try merge(deployment(web), deployment(inserted), deployment(web.replacingOccurrences(of: "80", with: "90")))
        try expect(adding, deployment(inserted.replacingOccurrences(of: "80", with: "90")))
        let deletion = try merge(base, deployment(sidecar), deployment(remote))
        check(deletion.conflicts.map(\.path) == ["spec.template.spec.containers[name=web]"],
              "removing a concurrently edited item needs an explicit choice")
        try expect(deletion, deployment(remote))
        try expect(deletion, deployment(sidecar), takingLocal: Set(deletion.conflicts.map(\.id)))
        let competingInsertions = try merge(deployment(web), deployment(containers), deployment(web + "," + #"{"name":"proxy"}"#))
        check(competingInsertions.conflicts.map(\.path) == ["spec.template.spec.containers"],
              "don't guess the order of two new members")
        let newLocal = #"{"name":"proxy","image":"local"}"#
        let newRemote = #"{"name":"proxy","image":"remote","args":["--debug"]}"#
        let competingMember = try merge(base, deployment(local + "," + newLocal), deployment(remote + "," + newRemote))
        check(competingMember.conflicts.map(\.path) == ["spec.template.spec.containers[name=proxy]"],
              "concurrent definitions of a new named member compete as whole objects")
        try expect(competingMember, deployment(merged + "," + newRemote))
        try expect(competingMember, deployment(merged + "," + newLocal), takingLocal: Set(competingMember.conflicts.map(\.id)))
        let commonInsertion = try merge(base, deployment(local + "," + newLocal), deployment(remote + "," + newLocal))
        check(commonInsertion.conflicts.isEmpty, "the same insertion must not force a choice over independent edits to existing members")
        try expect(commonInsertion, deployment(merged + "," + newLocal))

        for ambiguous in [inserted, web + "," + web, containers + "," + #"{"image":"no-name"}"#] {
            let atomic = try merge(base, deployment(ambiguous), deployment(remote))
            check(atomic.conflicts.map(\.path) == ["spec.template.spec.containers"],
                  "reordered, duplicate, and unnamed items cannot be matched by position")
            try expect(atomic, deployment(ambiguous), takingLocal: Set(atomic.conflicts.map(\.id)))
            try expect(atomic, deployment(remote))
        }
        func custom(_ value: String) -> String { value.replacingOccurrences(of: "apps/v1", with: "custom.example/v1") }
        let unknown = try merge(custom(base), custom(deployment(local)), custom(deployment(remote)))
        check(unknown.conflicts.map(\.path) == ["spec.template.spec.containers"], "never infer merge semantics for custom lists")
        let primitive = try merge(#"{"args":["a","b"]}"#, #"{"args":["A","b"]}"#, #"{"args":["a","B"]}"#)
        check(primitive.conflicts.map(\.path) == ["args"], "unnamed lists are atomic even at matching lengths")

        let values = try merge(#"{"a":1,"b":null,"c":true,"d":"é","x":{"y":1}}"#,
                               #"{"a":null,"b":"null","c":1,"d":"e\u0301"}"#,
                               #"{"a":2,"b":null,"c":false,"d":"é","x":{"y":2}}"#)
        check(values.conflicts.map(\.id) == ["/a", "/c", "/x"] && values.conflicts.first?.local == "null"
              && values.conflicts.last?.local == nil, "distinguish removal, null, numbers and booleans")
        try expect(values, #"{"a":null,"b":"null","c":false,"d":"e\u0301"}"#, takingLocal: ["/a", "/x"])
        try expect(values, #"{"a":2,"b":"null","c":1,"d":"e\u0301","x":{"y":2}}"#, takingLocal: ["/c"])
        let absent = try merge(#"{"a":null,"b":null}"#, #"{"b":null,"c":null}"#, #"{"a":null,"d":null}"#)
        try expect(absent, #"{"c":null,"d":null}"#)
        let sameRemoval = try merge(#"{"item":null}"#, "{}", "{}")
        check(sameRemoval.remotePaths == ["/item"], "the remote history includes agreed removals of explicit nulls")

        let keys = try merge(#"{"a/b":1,"a":{"b":1},"a~1b":1}"#, #"{"a/b":2,"a":{"b":2},"a~1b":2}"#,
                             #"{"a/b":3,"a":{"b":3},"a~1b":3}"#)
        check(Set(keys.conflicts.map(\.id)) == ["/a~1b", "/a/b", "/a~01b"], "escaped IDs distinguish keys from nested fields")
        try expect(keys, #"{"a/b":2,"a":{"b":3},"a~1b":3}"#, takingLocal: ["/a~1b"])
        let config = try merge(#"{"config.yaml":["data","old"]}"#, #"{"config.yaml":["binaryData","new"]}"#,
                               #"{"config.yaml":["data","remote"]}"#)
        check(config.conflicts.count == 1, "configuration key values are atomic")
        let additions = try merge(#"{"metadata":{}}"#, #"{"metadata":{"labels":{"app":"one"}}}"#,
                                  #"{"metadata":{"labels":{"team":"two"}}}"#)
        try expect(additions, #"{"metadata":{"labels":{"app":"one","team":"two"}}}"#)
        let ours = #"{"spec":{"proxy":{"host":"local"}}}"#
        let theirs = #"{"spec":{"proxy":{"mode":"remote"}}}"#
        for missing in [#"{"spec":{}}"#, #"{"spec":{"proxy":null}}"#] {
            let added = try merge(missing, ours, theirs)
            check(added.conflicts.map(\.id) == ["/spec/proxy"], "never synthesize a new object from two independent additions")
            try expect(added, theirs)
            try expect(added, ours, takingLocal: ["/spec/proxy"])
        }
        let composed = #"{"spec":{"é":1}}"#
        let decomposed = #"{"spec":{"e\u0301":1}}"#
        do {
            _ = try merge(composed, #"{"spec":{"é":2}}"#, decomposed)
            check(false, "merging a byte-distinct key rename could overwrite the wrong JSON pointer")
        } catch ConfigurationFailure.unicodeKeyCollision {}
        for duplicate in [#"{"é":1,"e\u0301":2}"#, #"{"items":[{"\u00e9":1,"e\u0301":2}]}"#] {
            do {
                _ = try YAMLMergeEngine.object(json(duplicate))
                check(false, "equivalent JSON keys must not collapse when bridging to Swift")
            } catch ConfigurationFailure.unicodeKeyCollision {}
        }
        let keyed = try merge(decomposed, #"{"spec":{"e\u0301":2}}"#, decomposed)
        try expect(keyed, #"{"spec":{"e\u0301":2}}"#)
        for bad in ["{", "[]", "null"] {
            do {
                _ = try merge("{}", bad, "{}")
                check(false, "reject malformed or non-object input")
            } catch {}
        }
        print("PASS YAML three-way merge, field previews, keyed lists, atomic fallback and explicit conflict choices")
    }
}
