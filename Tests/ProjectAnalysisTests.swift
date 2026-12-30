import Foundation

@MainActor
enum ProjectAnalysisTests {
    static func run(in parent: URL) async throws {
        let root = ProjectDisk.canonical(parent).appendingPathComponent("index-fixture")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let index = ProjectIndex()
        let path = "main.yaml"
        let doc = "apiVersion: apps/v1\r\nkind: Deployment\r\nmetadata:\r\n  name: web\r\nspec:\r\n"
        let source = doc + """
          replicas: -1
          template:
            spec:
              containers:
                - name: web
                  imagePullPolcy: Always
                  ports:
                    - containerPort: 65536
        """
        let drafts = [
            path: source,
            "secret.yaml": "kind: Secret\napiVersion: v1\nmetadata: {name: private}\nstringData: {x: hidden-token}",
            "dup.yaml": "kind: Service\nkind: Pod\n",
            "base/kustomization.yaml": "resources: [../prod]\n",
            "prod/kustomization.yaml": "resources: [../base, missing.yaml]\n",
            "other.yaml": "apiVersion: company/v1\nkind: Deployment\nspec: {replicas: -2}\n",
            "broken.yaml": "invalid: [\n",
            "cm.yaml": "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: web-config}\n"
        ]
        let snapshot = await index.update(root: root, paths: [], entries: ["base", "prod"],
                                          drafts: drafts, active: path, revision: 0)
        func check(_ condition: Bool, _ label: String) { MaintenanceSmoke.check(condition, label) }
        let issues = snapshot.issues.filter { $0.path == path }
        check(issues.count == 3 && issues.compactMap(\.fix).first?.replacement == "imagePullPolicy",
              "typed checks and unambiguous spell fix")
        check(snapshot.issues.filter { $0.path.hasSuffix("kustomization.yaml") }.count == 3, "cycle and missing reference")
        check(snapshot.issues.contains { $0.path == "broken.yaml" } && snapshot.issues.contains { $0.path == "dup.yaml" },
              "syntax and duplicate keys")
        check(!snapshot.issues.contains { $0.path == "other.yaml" }, "custom schema remains syntax-only")
        check(await index.search("hidden-token").isEmpty, "search never returns Secret text")
        check(await index.search("web-config").first?.path == "cm.yaml", "search locates indexed drafts")
        func suggest(_ text: String, _ file: String = "main.yaml") -> [String] {
            snapshot.suggestions(source: text, path: file, offset: text.utf16.count, manual: false).map(\.title)
        }
        let partial = doc + "  re"
        check(suggest(partial).contains("replicas") && suggest(partial).contains("revisionHistoryLimit"), "incomplete deployment")
        let container = doc + "  template:\n    spec:\n      containers:\n        - name: web\n          "
        check(suggest(container + "imagePullPolicy: If") == ["IfNotPresent"], "image policy")
        check(suggest(container + "envFrom:\n            - configMapRef:\n                name: web") == ["web-config"], "local object reference")
        check(suggest(doc + "  # re").isEmpty, "comments are quiet")
        let paths = await index.update(root: root, paths: [], entries: ["base", "overlays/prod"],
            drafts: ["base/kustomization.yaml": "resources: [deployment.yaml]",
                     "base/deployment.yaml": source,
                     "overlays/prod/kustomization.yaml": "resources: [../../base]"],
            active: "overlays/prod/kustomization.yaml", revision: 1)
        let relative = "resources:\n  - ../../b"
        let options = paths.suggestions(source: relative, path: "overlays/prod/kustomization.yaml",
                                        offset: relative.utf16.count, manual: true)
        check(options.contains { $0.title == "../../base" }, "valid sibling relative paths")
        let reverse = "resources:\n  - ../"
        check(!paths.suggestions(source: reverse, path: "base/kustomization.yaml", offset: reverse.utf16.count,
                                 manual: true).contains { $0.title == "../overlays/prod" }, "exclude cycles")
        let deep = "apps/overlays/prod/kustomization.yaml"
        let component = "components/team/kustomization.yaml"
        let nested = await index.update(root: root, paths: [], entries: ["apps/base", "apps/overlays/prod"],
            drafts: [
                deep: """
                resources:
                  - '../../../apps/base/'
                  - ../../../apps/base/service.yaml
                  - ../../../../escape
                components: [../../../components/team]
                patches:
                  - path: ../../../apps/base/service.yaml
                """,
                "apps/base/kustomization.yaml": "resources: [service.yaml]",
                "apps/base/service.yaml": "kind: Service",
                component: "apiVersion: kustomize.config.k8s.io/v1alpha1\nkind: Component\nresources: [../../apps/base]"
            ], active: deep, revision: 2)
        check(nested.issues.map { $0.position.line } == [3, 4, 7] &&
              nested.issues.map { $0.message } == [ProjectReference.fileRestriction, ProjectReference.outsideProject,
                                                   ProjectReference.fileRestriction], "three parents, project escape and file load restrictions")
        func pathsFor(_ text: String) -> [String] {
            nested.suggestions(source: text, path: deep, offset: text.utf16.count, manual: true).map(\.title)
        }
        check(pathsFor("resources:\n- ../../../apps/b") == ["../../../apps/base"] &&
              pathsFor("resources:\n- ../../b") == ["../../base"], "explicit descent back into shared parent and shortest path")
        check(pathsFor("components:\n- ../../../") == ["../../../components/team"], "component directories are not build entries")
        check(pathsFor("patches:\n- path: ../../../apps/base").isEmpty &&
              pathsFor("resources:\n- ../../../../").isEmpty, "no prohibited external file or escaped suggestions")
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let narrow = repo.appendingPathComponent("app/overlays", isDirectory: true)
        let graph = await index.update(root: narrow, paths: [], entries: ["prod", "common", "dev", "local"], drafts: [
            "prod/kustomization.yaml": "resources: [../common, ../../near]",
            "common/kustomization.yaml": "components: [../../../shared/team]",
            "dev/kustomization.yaml": "resources: [../../../../unrelated]",
            "local/kustomization.yaml": "resources: [../../../file.yaml, https://example.invalid/pkg]\npatches:\n- path: ../../../patch.yaml"
        ], active: nil)
        let plan = graph.suggestedRoot(for: narrow, entry: "prod")
        check(plan?.proposed.path == repo.path && plan?.source == "common/kustomization.yaml" &&
              plan?.component == true && plan?.rebased(".") == "app/overlays",
              "find common ancestor of reachable dependencies only")
        check(graph.suggestedRoot(for: narrow, entry: "local") == nil,
              "files, patches and remote URLs cannot request a wider root")
        let timer = ContinuousClock()
        var timings = [Duration]()
        for _ in 0..<100 {
            let start = timer.now
            _ = suggest(partial)
            timings.append(start.duration(to: timer.now))
        }
        let p95 = timings.sorted()[94]
        check(p95 < .milliseconds(120), "hot completion latency")
        let clean = await index.update(root: root, paths: [], entries: [], drafts: [path: doc + "  replicas: 3"],
                                       active: path, revision: 1)
        check(clean.issues.isEmpty && clean.objects.isEmpty && clean.symbols.keys.sorted() == [path], "replacing drafts clears old diagnostics and references")
        print("PASS project analysis, CRLF, completion, secret privacy, cycles and typing p95 \(p95)")
    }
}
