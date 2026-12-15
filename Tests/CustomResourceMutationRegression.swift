import Foundation

extension MaintenanceSmoke {
    static func verifyCustomResourceMutationPreflight(in root: URL) async throws {
        let file = root.appendingPathComponent("mutation-state.json")
        func setState(_ change: (inout [String: Any]) -> Void) throws {
            var state = (try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]) ?? [:]
            change(&state)
            try JSONSerialization.data(withJSONObject: state).write(to: file)
        }
        func request(_ contextName: String = "dev-fixture") -> ResourceMutationRequest {
            let context = KubernetesContext(name: contextName, context: .init(cluster: contextName, user: "fixture", namespace: "qa"))
            let executable = root.appendingPathComponent("kubectl-resource-mutations.py").path
            let connection = DesktopConnection(context: context, executable: executable, environment: [
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            ])
            let api = DesktopAPIResource(name: "widgets", kind: "Widget", group: "example.test", version: "v1", namespaced: true)
            let resource = DesktopResourceReference(kind: .discovered(api), name: "worker", namespace: "qa",
                                                    uid: "\(contextName)-qa-Widget-worker")
            return .init(action: .editYAML, target: .init(connection: connection, resource: resource),
                         workspaceNamespace: .named("qa"), customResourceEditMode: .metadata)
        }

        let edit = request()
        let denied = request("prod-fixture")
        let allowed = try await ResourceMutations.canEditCustomResource(denied.target)
        check(!allowed, "custom inspector verifies resource-specific write RBAC")
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }

        let initial = try await ResourceMutations.prepare(edit)
        var metadata = try ResourceMutations.editableMetadata(in: initial)
        check(metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] == nil,
              "custom metadata form excludes protected annotations")
        metadata.annotations["app.example/note"] = "updated"
        let annotationsOnly = try await ResourceMutations.review(metadata, preview: initial)
        let diff = try YAMLMergeEngine.differences(from: initial.original!, to: annotationsOnly.editedJSON!)
        check(diff.count == 1 && !annotationsOnly.after.contains("labels:"),
              "an empty labels form does not add a phantom map to the field or YAML preview")
        metadata.labels["app.example/team"] = "platform"
        let local = try await ResourceMutations.review(metadata, preview: initial)
        check(Set(local.fields) == ["metadata.labels", "metadata.annotations"],
              "structured custom metadata editing produces metadata-only patches")
        if let yaml = initial.yaml {
            let altered = yaml.replacingOccurrences(of: "- array", with: "- metadata-only-denied")
            let specChange = try await ResourceMutations.review(altered, preview: initial)
            try await expectError("受保护字段") {
                _ = try await ResourceMutations.validateOnServer(specChange, request: edit, preview: initial, validate: {})
            }
            let spoof = try await ResourceMutations.review(yaml + "\nmetadata.labels: spoof\n", preview: initial)
            try await expectError("受保护字段") {
                _ = try await ResourceMutations.validateOnServer(spoof, request: edit, preview: initial, validate: {})
            }
            try await expectError("Unicode") {
                _ = try await ResourceMutations.review(yaml + "\nextra: {é: one, e\u{301}: two}\n", preview: initial)
            }
            var yamlEdit = edit
            yamlEdit.customResourceEditMode = .yaml
            let checked = try await ResourceMutations.validateOnServer(specChange, request: yamlEdit, preview: initial, validate: {})
            try await expectError("所选目标不一致") {
                _ = try await ResourceMutations.execute(edit, preview: initial, review: checked, validate: {})
            }
        }

        try await expectError("所选目标不一致") {
            _ = try await ResourceMutations.execute(edit, preview: initial, review: local, validate: {})
        }
        try setState { $0["reject_widget_dry_run"] = true }
        try await expectError("fixture admission denied") {
            _ = try await ResourceMutations.validateOnServer(local, request: edit, preview: initial, validate: {})
        }
        try setState { $0.removeValue(forKey: "reject_widget_dry_run") }
        let validated = try await ResourceMutations.validateOnServer(local, request: edit, preview: initial, validate: {})
        let unchanged = try await ResourceMutations.prepare(edit)
        check(initial.identity == unchanged.identity && validated.customResourcePreflightPassed,
              "server dry run validates the explicit patch without writing")

        guard let initialVersion = Int(initial.identity.version) else { throw ResourceMutationFailure.targetChanged }
        try setState { $0["dev-fixture/qa/Widget/version"] = initialVersion + 1 }
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(edit, preview: initial, review: validated, validate: {})
        }
        let fresh = try await ResourceMutations.prepare(edit)
        let current = try await ResourceMutations.review(metadata, preview: fresh)
        let confirmed = try await ResourceMutations.validateOnServer(current, request: edit, preview: fresh, validate: {})
        _ = try await ResourceMutations.execute(edit, preview: fresh, review: confirmed, validate: {})
        let saved = try await ResourceMutations.prepare(edit)
        let savedData = try ResourceMutations.editableMetadata(in: saved)
        check(savedData == metadata && saved.identity.version != fresh.identity.version,
              "metadata save persists selected custom resource changes after a fresh review")
        print("PASS custom resource metadata, write authorization, admission dry run, and stale patch protection")
    }
}
