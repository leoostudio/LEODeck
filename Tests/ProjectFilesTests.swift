import Foundation

@MainActor
enum ProjectFilesTests {
    static func run(in root: URL) async throws {
        let fm = FileManager.default
        let temp = root.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        let project = temp.appendingPathComponent("demo", isDirectory: true)
        let sibling = temp.appendingPathComponent("outside", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        for path in ["demo/base", "demo/overlays/qa", "demo/components", "demo/ambiguous", "demo/.git", "outside"] {
            try fm.createDirectory(at: temp.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        func write(_ text: String, _ path: String) throws {
            try text.write(to: project.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        func rejects(_ label: String, _ action: () throws -> Void) {
            do {
                try action()
                fatalError("Project files accepted " + label)
            } catch {}
        }
        let original = "kind: Deployment\r\n# 保留注释\r\nspec: {replicas: 2}\r\n"
        let source = "base/api.yaml"
        try write(original, source)
        try write("resources: [api.yaml]", "base/Kustomization")
        try write("resources: [../../base]", "overlays/qa/kustomization.yml")
        try write("kind: Component", "components/kustomization.yaml")
        try write("resources: []", "ambiguous/kustomization.yaml")
        try write("resources: []", "ambiguous/kustomization.yml")
        try write("ignored: true", ".git/hidden.yaml")
        try write("PORT=8000", "base/config.env")
        try write("{}", "extra.json")
        try write("private: true", "../outside/other.yaml")
        try fm.createSymbolicLink(at: project.appendingPathComponent("link"), withDestinationURL: sibling)
        try fm.createSymbolicLink(at: project.appendingPathComponent("file.yaml"),
                                  withDestinationURL: sibling.appendingPathComponent("other.yaml"))
        let files = ProjectFiles(root: project)
        defer { files.stop() }
        func scan() async throws {
            files.scan()
            let end = ContinuousClock.now + .seconds(5)
            while files.scanning, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            MaintenanceSmoke.check(!files.scanning, "project scan completed")
        }
        try await scan()
        MaintenanceSmoke.check(files.entries == ["base", "overlays/qa"] && files.messages.count == 1
            && files.entryPath("base") == "base/Kustomization", "multiple entry spellings, components and ambiguous entries")
        MaintenanceSmoke.check(files.paths.contains("extra.json") && !files.paths.contains("base/config.env")
            && !files.paths.contains("file.yaml") && !files.paths.contains("link/other.yaml")
            && !files.paths.contains(".git/hidden.yaml"), "project file filters")
        for path in ["../outside/other.yaml", "link/other.yaml", "file.yaml", "/api.yaml", ".git/hidden.yaml"] {
            rejects("unsafe read") { _ = try ProjectDisk.read(files.root, path) }
        }
        rejects("create outside project") { try files.create(path: "link/surprise.yaml", directory: false) }
        rejects("duplicate file") { try files.create(path: source, directory: false) }
        files.preview(source)
        files.preview("extra.json")
        MaintenanceSmoke.check(files.tabs.count == 1 && files.previewPath == "extra.json", "one unpinned tab")
        files.update("extra.json", text: "{ }")
        files.preview(source)
        MaintenanceSmoke.check(files.tabs.count == 2 && files.dirtyPaths == ["extra.json"], "typing pins the preview")
        files.navigate(-1)
        MaintenanceSmoke.check(files.selected == "extra.json" && files.canGoForward, "back preserves unsaved draft")
        files.navigate(1)
        files.discardTab("extra.json")
        files.pin(source)
        let session = files.active?.session
        let draft = original.replacingOccurrences(of: "2", with: "3")
        files.update(source, text: draft)
        files.open("base/Kustomization")
        MaintenanceSmoke.check(files.selected == "base/Kustomization", "nested Kustomization without extension opens")
        files.open(source)
        MaintenanceSmoke.check(files.active?.text == draft && files.active?.session === session && files.tabs.count == 2,
                               "switching tabs retains draft and undo session")
        guard let base = files.children(of: ".").first(where: { $0.name == "base" }) else { fatalError("missing base") }
        rejects("rename with dirty child") { try files.change(base, name: "renamed") }
        files.close(source)
        guard case .close(source) = files.dialog else { fatalError("unprotected dirty close") }
        files.dialog = nil
        let revision = files.revision
        MaintenanceSmoke.check(files.save(source) && files.revision > revision && files.dirtyPaths.isEmpty, "save invalidates preview immediately")
        let saved = try ProjectDisk.read(files.root, source)
        MaintenanceSmoke.check(saved.utf8.elementsEqual(draft.utf8), "source comments and CRLF preserved")
        try await scan()
        let previous = files.revision
        try write("PORT=9000", "base/config.env")
        try await scan()
        MaintenanceSmoke.check(files.revision > previous, "generator input change invalidates result")
        try write("kind: Pod", source)
        try await scan()
        MaintenanceSmoke.check(files.active?.text == "kind: Pod" && files.active?.dirty == false, "clean tab reloads external edit")
        files.update(source, text: "kind: Service")
        try write("kind: Job", source)
        MaintenanceSmoke.check(!files.save(source) && files.active?.conflicted == true && files.active?.text == "kind: Service",
                               "pre-save check detects edits before watcher")
        files.dialog = nil
        let external = try ProjectDisk.read(files.root, source)
        MaintenanceSmoke.check(external == "kind: Job", "external content was not overwritten")
        files.reload(source)
        files.update(source, text: "kind: ConfigMap")
        try fm.removeItem(at: project.appendingPathComponent(source))
        try await scan()
        MaintenanceSmoke.check(files.active?.conflicted == true && files.active?.text == "kind: ConfigMap" && !files.saveAll(),
                               "external deletion retains draft")
        files.dialog = nil
        files.discardTab(source)
        try files.create(path: "newdir", directory: true)
        try files.create(path: "newdir/other.yaml", directory: false)
        try await scan()
        guard let folder = files.children(of: ".").first(where: { $0.name == "newdir" }) else { fatalError("missing new folder") }
        try files.change(folder, name: "renamed")
        try await scan()
        MaintenanceSmoke.check(files.selected == "renamed/other.yaml" && files.paths.contains("renamed/other.yaml"),
                               "directory rename remaps open tabs")
        guard let item = files.children(of: "renamed").first else { fatalError("missing renamed file") }
        try write("replacement: true", item.path)
        rejects("stale rename sheet") { try files.change(item, name: "changed.yaml") }
        let afterReplacement = try ProjectDisk.read(files.root, item.path)
        MaintenanceSmoke.check(afterReplacement == "replacement: true", "replaced target protected")
        print("PASS project directory discovery, tabs, conflicts, external changes, safe saves and file actions")
    }
}
