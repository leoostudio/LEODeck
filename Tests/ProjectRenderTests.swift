import Foundation

@MainActor
enum ProjectRenderTests {
    static func run(in root: URL) async throws {
        let deployment = """
        # source comments and spelling are significant
        apiVersion: apps/v1
        kind: Deployment
        metadata: {name: shop}
        spec:
          replicas: 2
          template:
            spec:
              containers:
                - {name: api, image: "store/api:v1", ports: [{containerPort: 8080}]}
                - {name: sidecar, image: "store/metrics:v1"}
        """
        let secret = """
        apiVersion: v1
        kind: Secret
        metadata: {name: auth, annotations: {source: PRIVATE-MARKER}}
        data: {token: YWJj}
        stringData: {user: PRIVATE-MARKER}
        """
        let service = """
        apiVersion: v1
        kind: Service
        metadata: {name: shop, namespace: dev}
        spec:
          ports: [{port: 80, targetPort: http}]
        """
        let input = [deployment, secret, service].joined(separator: "\n---\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let preview = try await ProjectRenderer.preview(input)
        MaintenanceSmoke.check(preview.resources.map(\.kind) == ["Deployment", "Secret", "Service"], "project document order")
        MaintenanceSmoke.check(preview.containsSecrets && !preview.yaml.contains("PRIVATE-MARKER")
            && !preview.yaml.contains("YWJj") && preview.resources[1].containsSecrets
            && !preview.resources[1].yaml.contains("token"), "secret values and annotations hidden")
        MaintenanceSmoke.check(preview.rawYAML.utf8.elementsEqual(input.utf8)
            && preview.resources.map(\.rawYAML).joined().utf8.elementsEqual(input.utf8), "project export exact bytes")
        MaintenanceSmoke.check(preview.resources[0].namespace.isEmpty && preview.resources[2].namespace == "dev"
            && preview.resources[0].details.map(\.value) == ["2", "store/api:v1, store/metrics:v1", "8080"]
            && preview.resources[2].details.map(\.value).contains("80 → http"), "project structured details")
        let nested = try await ProjectRenderer.preview("kind: List\nitems: [{kind: Secret, data: {a: TOKEN}}]")
        MaintenanceSmoke.check(nested.containsSecrets && !nested.yaml.contains("TOKEN"), "nested secret hidden")
        let patch = "- op: replace\n  path: /spec/replicas\n  value: 9"
        let patchPreview = try await ProjectRenderer.preview(patch)
        MaintenanceSmoke.check(patchPreview.yaml == patch && !patchPreview.containsSecrets, "sequence-root JSON Patch")
        for invalid in ["   ", "a: 1\na: 2", "a: &anchor test\nb: *anchor", "kind: [broken"] {
            do {
                _ = try await ProjectRenderer.preview(invalid)
                fatalError("accepted invalid or unsupported preview")
            } catch let error as ProjectRenderFailure {
                MaintenanceSmoke.check(!error.message.isEmpty, "localized YAML issue")
                if invalid.contains("a: 2") { MaintenanceSmoke.check(error.line == 2, "source line for duplicate") }
            }
        }
        print("PASS project multi-document preview, diagnostics, details and Secret redaction")
        if let path = ProcessInfo.processInfo.environment["LEODECK_TEST_KUBECTL"], !path.isEmpty {
            try await integration(in: root, kubectl: path, deployment: deployment)
            print("PASS local kubectl kustomize, overlay dependencies, patch changes and filesystem isolation")
        }
    }

    /// Opt in with a real installation. No kubeconfig, cluster or cloud credentials are needed.
    private static func integration(in root: URL, kubectl: String, deployment: String) async throws {
        let fm = FileManager.default
        let tmp = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let project = tmp.appendingPathComponent("local project", isDirectory: true)
        let base = project.appendingPathComponent("base", isDirectory: true)
        let entry = project.appendingPathComponent("overlays/prod", isDirectory: true)
        let sibling = tmp.appendingPathComponent("outside", isDirectory: true)
        for directory in [base, entry, sibling] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: tmp) }
        func write(_ text: String, _ directory: URL, _ name: String = "kustomization.yaml") throws {
            try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try write("resources: [deployment.yaml]", base)
        try write(deployment, base, "deployment.yaml")
        try write("""
        resources: [../../base]
        namespace: production
        images: [{name: store/api, newTag: v2}]
        replicas: [{name: shop, count: 6}]
        secretGenerator:
        - name: auth
          literals: [token=abc]
        """, entry)
        let output = try await ProjectRenderer.render(root: project, entry: entry, kubectl: kubectl)
        MaintenanceSmoke.check(output.version.hasPrefix("Kustomize") && output.containsSecrets
            && output.rawYAML.contains("YWJj") && !output.yaml.contains("YWJj"), "real build and generated Secret")
        let item = output.resources.first { $0.kind == "Deployment" }
        MaintenanceSmoke.check(item?.namespace == "production" && item?.yaml.contains("replicas: 6") == true
            && item?.yaml.contains("store/api:v2") == true, "real ../../base overlay build")

        let manifests = ["overlays/prod": "overlays/prod/kustomization.yaml", "base": "base/kustomization.yaml"]
        func inputs() async -> ProjectInputs? {
            await ProjectInputs.read(root: ProjectDisk.canonical(project), entry: "overlays/prod", manifests: manifests)
        }
        let generated = await inputs()
        MaintenanceSmoke.check(generated == nil, "generator must prevent exclusion of potentially related drafts")
        try write("resources: [../../base]\npatches:\n- path: patch.yaml", entry)
        for replicas in [6, 7] {
            try write("apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: shop}\nspec: {replicas: \(replicas)}", entry, "patch.yaml")
            let patched = try await ProjectRenderer.render(root: project, entry: entry, kubectl: kubectl)
            MaintenanceSmoke.check(patched.yaml.contains("replicas: \(replicas)"), "saved patch reflected in overlay")
        }
        let graph = await inputs()
        MaintenanceSmoke.check(graph?.paths == Set(manifests.values).union(["base/deployment.yaml", "overlays/prod/patch.yaml"])
            && graph?.patches == ["overlays/prod/patch.yaml"], "overlay includes its patch and base, excluding unrelated files")
        let unchanged = try ProjectDisk.read(ProjectDisk.canonical(project), "base/deployment.yaml")
        MaintenanceSmoke.check(unchanged == deployment, "rendering an overlay never modifies its base")
        try await workspaceScenario(root: project, kubectl: kubectl)

        let deep = project.appendingPathComponent("apps/overlays/prod", isDirectory: true)
        let component = project.appendingPathComponent("components/team", isDirectory: true)
        for directory in [deep, component] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        try write("apiVersion: kustomize.config.k8s.io/v1alpha1\nkind: Component\nnamePrefix: team-", component)
        try write("resources: [../../../base/]\ncomponents: [../../../components/team]", deep)
        let composed = try await ProjectRenderer.render(root: project, entry: deep, kubectl: kubectl)
        MaintenanceSmoke.check(composed.resources.first?.name == "team-shop", "three-level base and component")
        try write("resources: [../../../base]", deep)
        let deepInputs = await ProjectInputs.read(root: ProjectDisk.canonical(project), entry: "apps/overlays/prod",
            manifests: ["apps/overlays/prod": "apps/overlays/prod/kustomization.yaml", "base": "base/kustomization.yaml"])
        MaintenanceSmoke.check(deepInputs?.paths.contains("base/deployment.yaml") == true, "three-level dependency graph")
        try await verifyRootExpansion(project, kubectl: kubectl)
        for (config, line) in [("resources:\n- ../../../base/deployment.yaml", 2),
                              ("resources: [../../../base]\npatches:\n- path: ../../../base/deployment.yaml", 3)] {
            try write(config, deep)
            do {
                _ = try await ProjectRenderer.render(root: project, entry: deep, kubectl: kubectl)
                fatalError("accepted a file outside the current kustomization")
            } catch let error as ProjectRenderFailure {
                MaintenanceSmoke.check(error.message == ProjectReference.fileRestriction && error.line == line &&
                    error.file?.lastPathComponent == "kustomization.yaml", "individual file restriction points to its owner")
            }
        }

        try write("resources: [../../base]\npatches:\n- path: missing.yaml", entry)
        do {
            _ = try await ProjectRenderer.render(root: project, entry: entry, kubectl: kubectl)
            fatalError("accepted missing Kustomize patch")
        } catch let error as ProjectRenderFailure {
            MaintenanceSmoke.check(error.file?.lastPathComponent == "kustomization.yaml" && error.line == 3,
                                   "missing patch points to the owning Kustomization")
        }
        try write("resources: [outside.yaml]", sibling)
        try write(deployment, sibling, "outside.yaml")
        try fm.createSymbolicLink(at: project.appendingPathComponent("escape"), withDestinationURL: sibling)
        for path in ["../../../outside", "../../escape", "https://example.invalid/disabled.yaml"] {
            try write("resources: [\(path)]", entry)
            do {
                _ = try await ProjectRenderer.render(root: project, entry: entry, kubectl: kubectl)
                fatalError("sandbox accepted outside resource")
            } catch let error as ProjectRenderFailure {
                MaintenanceSmoke.check(!error.message.contains(path), "no raw Kustomize diagnostic disclosure")
            }
        }
        do {
            _ = try await ProjectRenderer.render(root: project, entry: sibling, kubectl: kubectl)
            fatalError("accepted outside entry")
        } catch is ProjectRenderFailure {}
    }

    private static func verifyRootExpansion(_ repository: URL, kubectl: String) async throws {
        let root = ProjectDisk.canonical(repository)
        let child = root.appendingPathComponent("apps/overlays", isDirectory: true)
        let suite = "LEODeck.RootExpansion." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ProjectPreferences(defaults: defaults)
        let model = WorkbenchModel(files: EnvironmentFiles(directory: root.deletingLastPathComponent().appendingPathComponent("prefs")))
        let workspace = ProjectWorkspace(root: child, model: model, preferences: preferences)
        defer { workspace.stop() }
        let files = workspace.files
        func settle() async throws {
            try await MaintenanceSmoke.wait {
                if !files.scanning { workspace.scanCompleted() }
                return !files.scanning && !workspace.indexing && !workspace.rendering
            }
        }
        try await settle()
        guard let plan = workspace.suggestedRoot else { fatalError("Missing parent suggestion") }
        MaintenanceSmoke.check(plan.proposed.path == root.path && plan.dependency == "base" && plan.prefix == "apps/overlays"
            && workspace.entry == "prod" && files.selected == "prod/kustomization.yaml", "minimal project scope")
        MaintenanceSmoke.check(workspace.approveRender(using: kubectl), "approve original scope")
        workspace.synchronize(force: true)
        try await settle()
        MaintenanceSmoke.check(workspace.error == ProjectReference.outsideProject, "initial scope denies base")
        let scope = DesktopContextKey(kubeconfig: "test", context: "prod", cluster: nil, user: nil,
                                      definitionSources: nil, preferenceTarget: nil)
        workspace.associate(scope)
        let original = files.active!
        files.update(original.path, text: "resources: [../../../missing]")
        try await settle()
        guard let missing = workspace.suggestedRoot else { fatalError("Missing invalid reference suggestion") }
        for rejected in [plan, missing] {
            do {
                try await workspace.expandRoot(rejected) { true }
                fatalError("Adopted stale or missing dependency")
            } catch is ProjectRenderFailure {}
            MaintenanceSmoke.check(workspace.root == child && files.active?.dirty == true && workspace.authorized &&
                workspace.context == scope && preferences.recent.isEmpty, "failed proposal changed scope or lost draft")
        }
        files.update(original.path, text: "resources: [../../../components/team]")
        try await settle()
        guard let wrongKind = workspace.suggestedRoot else { fatalError("Missing dependency candidate") }
        do {
            try await workspace.expandRoot(wrongKind) { true }
            fatalError("Accepted a Component in resources")
        } catch let error as ProjectRenderFailure {
            MaintenanceSmoke.check(error.message == studioText("请在 components 中引用此组件目录。") &&
                workspace.root == child && files.active?.session === original.session, "wrong dependency type rollback")
        }
        files.update(original.path, text: original.text + "\n# unsaved")
        try await settle()
        let cancelled = Task { try await workspace.expandRoot(plan) { true } }
        cancelled.cancel()
        do {
            try await cancelled.value
            fatalError("A cancelled scan changed the root")
        } catch is CancellationError {}
        MaintenanceSmoke.check(workspace.root == child && files.active?.session === original.session &&
            preferences.recent.isEmpty && workspace.authorized, "cancelled scan leaves old window intact")
        try await workspace.expandRoot(plan) { true }
        try await settle()
        let rebased = "apps/overlays/prod/kustomization.yaml"
        MaintenanceSmoke.check(workspace.root.path == root.path && workspace.context == scope &&
            workspace.entry == "apps/overlays/prod" && workspace.suggestedRoot == nil &&
            files.active?.session === original.session && files.previewPath == nil && files.dirtyPaths == [rebased] &&
            !workspace.authorized && workspace.authorizedTool == nil && workspace.output == nil && workspace.error == nil,
            "preserve editor state and invalidate rendering permission")
        MaintenanceSmoke.check(workspace.approveRender(using: kubectl), "approve expanded scope")
        workspace.synchronize(force: true)
        try await settle()
        MaintenanceSmoke.check(workspace.output?.resources.first?.name == "shop" && workspace.stale &&
            !workspace.exportable, "render saved overlay with retained draft")
        MaintenanceSmoke.check(files.save(rebased), "save retained draft")
        try await settle()
        MaintenanceSmoke.check(workspace.exportable && workspace.error == nil && workspace.issues.isEmpty,
                               "expanded root renders the shared base")
        print("PASS project automatic root discovery, stale and missing dependency rollback, reauthorization and real build")
    }

    private static func workspaceScenario(root: URL, kubectl: String) async throws {
        let suite = "LEODeck.ProjectScenario." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = EnvironmentFiles(directory: root.deletingLastPathComponent().appendingPathComponent("prefs"))
        var settings = Preferences()
        settings.kubectlExecutable = kubectl
        try env.save(settings)
        let model = WorkbenchModel(files: env)
        let project = ProjectWorkspace(root: ProjectDisk.canonical(root), model: model,
                                       preferences: ProjectPreferences(defaults: defaults))
        defer { project.stop() }
        let files = project.files
        func settle() async throws {
            let end = ContinuousClock.now + .seconds(30)
            repeat {
                try await Task.sleep(for: .milliseconds(30))
                if !files.scanning {
                    project.scanCompleted()
                    if !project.rendering { return }
                }
            } while ContinuousClock.now < end
            fatalError("workspace did not settle")
        }
        try await settle()
        MaintenanceSmoke.check(project.needsTarget && project.output == nil && !project.authorized, "multiple targets require an explicit selection")
        let prod = "overlays/prod", patch = prod + "/patch.yaml", manifest = prod + "/kustomization.yaml"
        project.select(prod)
        MaintenanceSmoke.check(!project.authorized && !project.approveRender(using: "/invalid") && project.output == nil,
                               "workspace must require approval for the configured executable")
        MaintenanceSmoke.check(project.approveRender(using: kubectl), "approve current tool for one window")
        project.synchronize(force: true)
        try await settle()
        MaintenanceSmoke.check(project.exportable && project.references == [patch] &&
            project.output?.yaml.contains("replicas: 7") == true, "workspace resolved overlay and linked its patch")
        project.synchronize(force: true)
        project.cancelRender()
        MaintenanceSmoke.check(!project.rendering && project.renderCancelled && !project.exportable &&
            project.output?.yaml.contains("replicas: 7") == true, "stop retains the last result without allowing export")
        project.synchronize(force: true)
        try await settle()
        MaintenanceSmoke.check(project.exportable && !project.renderCancelled, "render can restart after cancellation")
        let trace = project.resource.flatMap { project.provenance.traces(for: $0).first { $0.id == .replicas } }
        MaintenanceSmoke.check(trace?.steps.map(\.value) == ["2", "7"] && trace?.steps.last?.source.path == patch,
                               "verified base and patch provenance")
        files.open(patch)
        files.update(patch, text: files.active!.text.replacingOccurrences(of: "replicas: 7", with: "replicas: 8"))
        MaintenanceSmoke.check(project.stale && !project.exportable, "pending overlay edit blocks export")
        project.select("base")
        try await settle()
        MaintenanceSmoke.check(files.selected == patch && project.excluded(patch) && project.exportable &&
            project.output?.yaml.contains("replicas: 2") == true, "base excludes overlay draft and keeps editor selection")
        project.select(prod)
        project.select("base")
        project.select(prod)
        try await settle()
        MaintenanceSmoke.check(project.stale && project.output?.yaml.contains("replicas: 7") == true,
                               "rapid entry changes only publish the last saved target")
        MaintenanceSmoke.check(files.save(patch), "save overlay draft")
        try await settle()
        MaintenanceSmoke.check(project.exportable && project.output?.yaml.contains("replicas: 8") == true,
                               "workspace refreshed the saved patch")
        files.open(manifest)
        let valid = files.active!.text
        files.update(manifest, text: valid.replacingOccurrences(of: "patch.yaml", with: "missing.yaml"))
        MaintenanceSmoke.check(files.save(manifest), "save incorrect path")
        try await settle()
        MaintenanceSmoke.check(!project.exportable && project.location?.path == manifest &&
            project.location?.position.line == 3 && project.output?.yaml.contains("replicas: 8") == true,
            "missing patch points to its exact line and retains last successful preview")
        files.update(manifest, text: valid)
        MaintenanceSmoke.check(files.save(manifest), "restore path")
        try await settle()
        MaintenanceSmoke.check(project.exportable && project.error == nil, "workspace recovered")
        project.toolChanged()
        MaintenanceSmoke.check(!project.authorized && !project.exportable && project.output == nil, "changing tool revokes approval")
        print("PASS project workspace entry switching, saved/draft isolation, tool approval, stale export and recovery")
    }
}
