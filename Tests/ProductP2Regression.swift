extension MaintenanceSmoke {
    static func verifyProductP2Regression() {
        verifyManualFinderNamespace()
        verifyFinderKeyboardSelection()
        print("PASS Finder manual namespace scope and exact keyboard selection")
    }

    private static func verifyManualFinderNamespace() {
        var scope = DesktopResourceSearchScope(.all)
        let fallback = DesktopNamespace.named("team-a")
        let restored = scope.available(configuredNamespaces: [], fallback: fallback)
        check(restored.namespaces == [fallback] && restored.inventoryNamespaces(configuredNamespaces: []) == [fallback],
              "restoring an all-namespaces search without a configured list searches the active namespace")
        let configured = ["team-a", "team-b"]
        check(scope.available(configuredNamespaces: configured, fallback: fallback) == scope
              && scope.inventoryNamespaces(configuredNamespaces: configured) == [.named("team-a"), .named("team-b")],
              "Finder tracks results and read errors separately for each configured namespace")
        let team = DesktopResourceSearchScope.namedNamespace("  team-a\n")
        check(team == .named("team-a"), "Finder normalizes a manually entered Kubernetes namespace")
        if let team { scope.set(team, selected: true) }
        if let known = DesktopResourceSearchScope.namedNamespace("known-but-not-listed") {
            scope.set(known, selected: true)
        }
        check(scope.namespaces == [.named("known-but-not-listed"), .named("team-a")],
              "manual namespaces can be combined and replace all namespaces even without enumeration")
        check(["", "Team", "-team", "team_a", "team other", String(repeating: "a", count: 64)]
            .allSatisfy { DesktopResourceSearchScope.namedNamespace($0) == nil },
              "Finder rejects malformed namespace entries")
    }

    private static func verifyFinderKeyboardSelection() {
        func row(_ kind: DesktopResourceKind, _ name: String, in namespace: String) -> DesktopResourceRow {
            .init(reference: .init(kind: kind, name: name, namespace: namespace, uid: "\(kind.rawValue)-\(namespace)-\(name)"),
                  name: name, status: "", summary: "", created: "", warning: false, labels: [:], annotations: [:])
        }

        let pod = row(.pods, "api-canary", in: "dev")
        let devDeployment = row(.deployments, "api", in: "dev")
        let prodDeployment = row(.deployments, "api", in: "prod")
        let service = row(.services, "api", in: "prod")
        let inventory = DesktopResourceSearchInventory([service, prodDeployment, pod, devDeployment])
        let results = inventory.groups(name: " API ", labels: []).flatMap(\.rows)
        check(results.first?.reference == pod.reference, "Finder retains its visual resource type groups")

        let initial = DesktopResourceSearchInventory.KeyboardSelection(rows: results, name: " API ", highlighted: nil)
        check(initial.active?.reference == devDeployment.reference && initial.exactMatchCount == 3,
              "Finder Return defaults to a global exact match and counts duplicates across types and namespaces")

        let highlighted = DesktopResourceSearchInventory.KeyboardSelection(rows: results, name: "api", highlighted: service.reference)
        check(highlighted.active?.reference == service.reference,
              "an explicit keyboard choice preserves the selected type and namespace")

        let stale = DesktopResourceSearchInventory.KeyboardSelection(rows: [pod], name: "api", highlighted: service.reference)
        check(stale.active?.reference == pod.reference && stale.exactMatchCount == 0,
              "a stale highlight falls back to the first partial result when no exact match exists")
    }
}
