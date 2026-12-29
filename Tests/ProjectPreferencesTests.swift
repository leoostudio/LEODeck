import Foundation

extension MaintenanceSmoke {
    static func verifyProjectPreferences() throws {
        let suite = "LEODeck.ProjectTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectPreferences(defaults: defaults)
        let beta = DesktopBetaPreferences(defaults: defaults)
        check(!beta.enabled.contains(.projects), "project workspace defaults off")
        beta.setEnabled(true, for: .projects)
        _ = DesktopBetaPreferences(defaults: defaults)
        check(defaults.string(forKey: "desktop.sidebarHiddenItems") == nil, "first opt-in shows the project shortcut")
        defaults.removeObject(forKey: "desktop.projects.sidebarIntroduced")
        defaults.set("existing", forKey: "desktop.sidebarHiddenItems")
        _ = DesktopBetaPreferences(defaults: defaults)
        let hidden = defaults.string(forKey: "desktop.sidebarHiddenItems")?.split(separator: ",") ?? []
        check(hidden.contains("existing") && hidden.contains(Substring(DesktopBetaPreferences.projectID)),
              "upgrading an enabled Beta keeps the existing sidebar layout")
        let first = URL(fileURLWithPath: "/private/tmp/test-a/api")
        let second = URL(fileURLWithPath: "/private/tmp/test-b/api")
        func scope(_ source: String) -> DesktopContextKey {
            .init(kubeconfig: source, context: "qa", cluster: "dev", user: "reader",
                  definitionSources: nil, preferenceTarget: nil)
        }
        store.associate(scope("one"), with: first)
        store.associate(scope("two"), with: second)
        store.setEntry("overlays/prod", for: first)
        store.saveWidths(first, sidebar: 248, preview: 400)
        store.remember(first)
        store.remember(second)
        store.remember(first)
        let reload = ProjectPreferences(defaults: defaults)
        check(reload.width(first, field: "sidebar", fallback: 230) == 248 &&
              reload.width(first, field: "preview", fallback: 364) == 400 &&
              reload.width(second, field: "preview", fallback: 364) == 364,
              "window split sizes persist independently for each project")
        check(reload.association(first) == scope("one") && reload.association(second) == scope("two"),
              "same file name and same context name never share a project association")
        check(reload.recent.map(\.path) == [first.path, second.path] && reload.entry(second) == nil,
              "recent folders are unique and render entry is project-specific")
        reload.associate(nil, with: first)
        reload.forget(first)
        reload.setPane(false, first, field: "showSidebar")
        check(store.recent.map(\.path) == [second.path] && !store.pane(first, field: "showSidebar")
              && store.pane(second, field: "showSidebar"), "pane visibility and forgotten project are isolated")
        reload.clearRecent()
        check(store.association(first) == nil && store.association(second) == scope("two") && store.recent.isEmpty,
              "unlinking and clearing recents preserve the other project's association")
        print("PASS project context and entry isolation, unlinking and recent folders")
    }
}
