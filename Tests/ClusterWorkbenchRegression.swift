import Foundation

extension MaintenanceSmoke {
    static func verifyClusterWorkbenchEdits(in root: URL) async throws {
        let fixture = root.appendingPathComponent("kubectl-resource-mutations.py").path
        func connection(_ name: String) -> DesktopConnection {
            .init(context: .init(name: name, context: .init(cluster: name, user: "fixture", namespace: "qa")),
                  executable: fixture, environment: ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"])
        }
        let dev = connection("dev-fixture")
        func request(_ kind: DesktopResourceKind, _ mode: ClusterResourceEditMode) -> ResourceMutationRequest {
            let namespace = kind.clusterScoped ? "" : "qa"
            let reference = DesktopResourceReference(kind: kind, name: "worker", namespace: namespace,
                                                     uid: "dev-fixture-\(namespace)-\(kind.objectKind)-worker")
            return .init(action: .editYAML, target: .init(connection: dev, resource: reference),
                         workspaceNamespace: .named("qa"), clusterEditMode: mode)
        }
        func update(_ request: ResourceMutationRequest, preview: ResourceMutationPreview, draft: ClusterResourceDraft) async throws {
            let local = try ResourceMutations.review(draft, preview: preview)
            try await expectError("所选目标不一致") {
                _ = try await ResourceMutations.execute(request, preview: preview, review: local, validate: {})
            }
            let verified = try await ResourceMutations.validateOnServer(local, request: request, preview: preview, validate: {})
            let afterDryRun = try await ResourceMutations.prepare(request)
            check(verified.serverPreflightPassed && preview.identity == afterDryRun.identity,
                  "cluster dry run validates the patch without changing the persisted resource version")
            _ = try await ResourceMutations.execute(request, preview: preview, review: verified, validate: {})
        }

        for kind: DesktopResourceKind in [.nodes, .namespaces] {
            let mutation = request(kind, .labels)
            let before = try await ResourceMutations.prepare(mutation)
            var draft = try ResourceMutations.clusterDraft(.labels, preview: before)
            check(draft.reservedLabels["kubernetes.io/metadata.name"] == "worker", "system label locked in structured editor")
            draft.labelText = "team=sre\napp.example.test/name="
            try await update(mutation, preview: before, draft: draft)
            let saved = try await ResourceMutations.prepare(mutation)
            let labels = try ResourceMutations.editableMetadata(in: saved).labels
            check(labels["team"] == "sre" && labels["app.example.test/name"] == ""
                  && labels["kubernetes.io/metadata.name"] == "worker", "structured label edits persist and retain reserved keys")
        }

        let quotas = try await DesktopResourceQuota.list(in: dev, namespace: .named("qa"))
        check(quotas.first?.utilization("pods") == 0.375 && quotas.first?.scopeDescription == "NotBestEffort",
              "quota inventory reads used, hard, and scope separately")
        let quota = request(.resourceQuota, .quota)
        let quotaPreview = try await ResourceMutations.prepare(quota)
        var quotaDraft = try ResourceMutations.clusterDraft(.quota, preview: quotaPreview)
        quotaDraft.fields[0].value = "1K"
        try await expectError("请输入有效的 Kubernetes 数量") { _ = try ResourceMutations.review(quotaDraft, preview: quotaPreview) }
        quotaDraft.fields[0].value = "12"
        check(quotaPreview.clusterQuotaUsage["pods"] == "3", "quota preview retains current use separately from editable hard limits")
        try await update(quota, preview: quotaPreview, draft: quotaDraft)
        let savedQuota = try await DesktopResourceQuota.list(in: dev, namespace: .named("qa"))
        check(savedQuota.first?.hardLimits == ["pods": "12", "requests.cpu": "2"]
              && savedQuota.first?.scopeDescription == "NotBestEffort", "quota writes retain unrelated entries and scope")

        let hpa = request(.horizontalpodautoscalers, .autoscaler)
        let hpaPreview = try await ResourceMutations.prepare(hpa)
        var hpaDraft = try ResourceMutations.clusterDraft(.autoscaler, preview: hpaPreview)
        hpaDraft.fields[0].value = "8"
        try await expectError("最少副本不能超过最多副本") { _ = try ResourceMutations.review(hpaDraft, preview: hpaPreview) }
        hpaDraft.fields[0].value = "3"
        hpaDraft.fields[1].value = "10"
        hpaDraft.fields[2].value = ""
        hpaDraft.fields[3].value = "70"
        hpaDraft.fields[4].value = "175"
        try await update(hpa, preview: hpaPreview, draft: hpaDraft)
        let savedHPA = try await DesktopResourceReader.row(hpa.target.resource, in: dev)
        check(savedHPA.autoscaler?.minimum == 3 && savedHPA.autoscaler?.maximum == 10
              && savedHPA.autoscaler?.current == 4 && savedHPA.autoscaler?.desired == 5
              && savedHPA.autoscaler?.metrics.map(\.currentDisplay) == ["76%", "175"]
              && savedHPA.autoscaler?.metrics.map(\.goalDisplay) == ["70%", "175"],
              "HPA keeps observed values separate and pairs reordered status metrics to their targets")
        let savedPreview = try await ResourceMutations.prepare(hpa)
        let raw = savedPreview.original.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check(raw.contains("\"periodSeconds\":30") && raw.contains("\"queue\":\"payments\"")
              && !raw.contains("stabilizationWindowSeconds"), "HPA preserves scale policies and selectors when clearing the explicit window")

        let create = try ClusterNamespaceCreation(name: "cluster-edit-test", team: "platform")
        try await expectError("权限不足") {
            _ = try await create.submit(in: connection("prod-fixture"), dryRun: true, validate: {})
        }
        let proposed = try await create.submit(in: dev, dryRun: true, validate: {})
        let created = try await create.submit(in: dev, dryRun: false, validate: {})
        check(proposed.labels["team"] == "platform" && created.reference.uid == "created-cluster-edit-test",
              "namespace preflight and actual create return the requested target")
        try await expectError("AlreadyExists") { _ = try await create.submit(in: dev, dryRun: false, validate: {}) }

        print("PASS cluster workbench labels, quotas, HPA policy, and namespace creation")
    }
}
