import Foundation

extension MaintenanceSmoke {
    static func verifyProjectForms() async throws {
        let deployment = """
        # 保存格式 👀
        apiVersion: apps/v1
        kind: Deployment
        metadata: {name: store-api}
        spec:
          replicas: 2  # base
          template:
            spec:
              containers:
              - {name: web, image: 'repo/api:v1', ports: [{containerPort: 8080}]}
              - {name: metrics, image: "repo/metrics:v1"}
        """
        let service = """
        apiVersion: v1
        kind: Service
        spec: {ports: [{port: 80, targetPort: http}, {port: 81, targetPort: 8081}]}
        """
        let map = """
        kind: ConfigMap
        data:
          banner: |- # keep
            中文
            welcome
          other: foo
        """
        let stream = [deployment, service, map].joined(separator: "\n---\n")
        let source = stream.replacingOccurrences(of: "\n", with: "\r\n")
        var form = try await ProjectForm.parse(source, path: "base/all.yaml")
        let marker = (source as NSString).range(of: "---")
        let targetKey = (source as NSString).range(of: "targetPort: http")
        check(form.selection(at: marker.location)?.document == 1 &&
              form.selection(at: targetKey.location)?.field?.value == "http", "document and inline field anchors")
        check(form.documents.map(\.kind) == ["Deployment", "Service", "ConfigMap"], "multi-document form selector")
        check(form.documents[0].fields.map(\.role) == [.replicas, .containerName, .image, .containerPort, .containerName, .image],
              "all deployment containers and ports")
        check(form.documents[0].fields.map(\.group) == [0, 0, 0, 0, 1, 1], "container grouping")
        check(form.documents[1].fields.count == 4 && form.documents[1].fields[1].bounds == nil
              && form.documents[1].fields[3].bounds != nil, "named and numeric port types")
        check(form.documents[2].fields.map(\.key) == ["banner", "other"] && form.documents[2].fields[0].multiline,
              "multiline literal block support")
        for (doc, field, bad) in [(0, 0, "-1"), (0, 3, "65536"), (1, 2, "0"), (2, 0, " ambiguous")] {
            do {
                try form.replace(document: doc, field: field, with: bad)
                fatalError("Accepted invalid form field")
            } catch is YAMLDiagnostic { check(form.source == source, "invalid input preserves the entire form source") }
        }
        let edit = try form.replace(document: 0, field: 0, with: "12")
        check(form.selection(at: marker.location + 1)?.document == 1 &&
              form.selection(at: targetKey.location + 1)?.field?.value == "http", "edits rebase subsequent document and key offsets")
        check((source as NSString).replacingCharacters(in: edit.range, with: edit.replacement) == form.source,
              "undo edit matches exact binding contents")
        try form.replace(document: 0, field: 2, with: "repo/store:v2")
        try form.replace(document: 0, field: 5, with: "repo/metrics:v2")
        try form.replace(document: 1, field: 1, with: "012")
        try form.replace(document: 1, field: 3, with: "9091")
        try form.replace(document: 2, field: 0, with: "🎉\ncheckout")
        try form.replace(document: 2, field: 1, with: "true")
        let expected = source.replacingOccurrences(of: "replicas: 2", with: "replicas: 12")
            .replacingOccurrences(of: "repo/api:v1", with: "repo/store:v2")
            .replacingOccurrences(of: "repo/metrics:v1", with: "repo/metrics:v2")
            .replacingOccurrences(of: "targetPort: http", with: "targetPort: \"012\"")
            .replacingOccurrences(of: "targetPort: 8081", with: "targetPort: 9091")
            .replacingOccurrences(of: "中文\r\n    welcome", with: "🎉\r\n    checkout")
            .replacingOccurrences(of: "other: foo", with: "other: \"true\"")
        check(form.source.utf8.elementsEqual(expected.utf8), "comments, CRLF, document order, quotes and offsets preserved")
        try await ProjectForm.validate(form.source)
        let overlay = """
        namespace: dev
        images: [{name: store, newTag: v1}]
        patches: [{path: patch.yaml}]
        """
        var entry = try await ProjectForm.parse(overlay, path: "overlays/dev/Kustomization")
        check(entry.documents[0].fields.map(\.role) == [.namespace, .newTag, .patch], "entry without kind")
        try entry.replace(document: 0, field: 1, with: "1.0")
        try entry.replace(document: 0, field: 2, with: "../my patch.yaml")
        check(entry.source.contains("newTag: \"1.0\"") && entry.source.contains("path: \"../my patch.yaml\""),
              "quote ambiguous and spaced scalars")
        let patch = try await ProjectForm.parse("kind: Deployment\nspec: {replicas: 6}", path: "patch.yaml")
        check(patch.documents[0].fields.map(\.role) == [.replicas], "incomplete patch exposes no synthesized fields")
        var flow = try await ProjectForm.parse("kind: ConfigMap\ndata: {key: before}", path: "config.yaml")
        try flow.replace(document: 0, field: 0, with: "after:")
        try await ProjectForm.validate(flow.source)
        check(flow.source.hasSuffix("{key: \"after:\"}"), "quote flow delimiters typed in a form")
        let json = #"{"kind":"ConfigMap","data":{"title":"火箭🚀","unit":"store"}}"#
        var config = try await ProjectForm.parse(json, path: "config.json")
        try config.replace(document: 0, field: 1, with: "team: 2")
        check(config.source == json.replacingOccurrences(of: "store", with: "team: 2"), "JSON editing respects UTF-16 ranges")
        let raw = [overlay, "- op: replace\n  path: /spec/replicas\n  value: 3",
                   "kind: Secret\ndata: {token: abcd}", "kind: ConfigMap\ndata: {first: &a hello, second: *a}",
                   "apiVersion: custom/v1\nkind: Deployment\nspec: {replicas: 2}",
                   "kind: Deployment\nspec: {replicas: '2'}", "kind: Deployment\nspec: {replicas: 012}",
                   "kind: ConfigMap\ndata: {other: !foo abc}"]
        for sample in raw {
            try await ProjectForm.validate(sample)
            let parsed = try await ProjectForm.parse(sample, path: "custom.yaml")
            check(parsed.documents.allSatisfy { $0.fields.isEmpty }, "unsupported document is source-only")
        }
        do {
            try await ProjectForm.validate("kind: Deployment\nspec:\n  replicas: 1\n  replicas: 2")
            fatalError("Duplicate keys accepted")
        } catch let issue as YAMLDiagnostic {
            check(issue.position?.line == 4, "duplicate key position")
        }
        print("PASS project forms, patches, multi-document edits, Unicode, CRLF, safe fallback and diagnostics")
    }
}
