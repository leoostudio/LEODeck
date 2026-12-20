import Foundation

extension MaintenanceSmoke {
    static func verifyProductP2Regression() {
        verifyManualFinderNamespace()
        verifyFinderKeyboardSelection()
        verifyRollingLogPresentation()
        print("PASS Finder manual namespace scope and exact keyboard selection")
        print("PASS rolling log presentation, filtering, and source line mapping")
    }

    private static func verifyRollingLogPresentation() {
        let prefix = "2026-12-08T14:40:02.742Z "
        let oldest = prefix + "Error 最早\r\n"
        let retained = prefix + prefix + "ERROR café 🌿\n"
        let first = oldest + retained + "\n" + prefix + "ER"
        let second = retained + "\n" + prefix + "ERROR 最新\r\n" + prefix + "Info done"
        let id = UUID()
        let query = PodLogDisplayBuffer.Query(term: "error", regex: false, inverted: false, matchesOnly: true)
        for mode in PodLogTimestampMode.allCases {
            var buffer = PodLogDisplayBuffer()
            let a = buffer.resolve(first, id: id, offset: 0, mode: mode, query: query)
            let b = buffer.resolve(second, id: id, offset: oldest.utf8.count, mode: mode, query: query)
            check(a.text == mode.display(first) && b.text == mode.display(second),
                  "log rendering matches the full projection after CRLF trimming and completing a partial UTF-8 record")
            check(a.matchingLines == [0, 1] && b.matchingLines == [0, 2] && b.matchCount == 2,
                  "visible log matches still map to raw lines after a head deletion and a partial line update")
            check(a.position?.id == b.position?.id && b.position?.start == mode.display(oldest).utf16.count,
                  "rolling display positions retain shared complete lines in TextKit's UTF-16 coordinates")
            check(a.filteredPosition?.id == b.filteredPosition?.id && b.filteredPosition?.start == mode.display(oldest).utf16.count - 1,
                  "filtered positions discard the first match with a single display line separator")

            let inverted = buffer.resolve(second, id: id, offset: oldest.utf8.count, mode: mode,
                query: .init(term: "ERROR", regex: true, inverted: true, matchesOnly: false))
            check(inverted.matchingLines == [3] && inverted.filteredText?.hasSuffix("Info done") == true,
                  "changing to an inverted regex recomputes the filter without matching empty separator lines")
            let invalid = buffer.resolve(second, id: id, offset: oldest.utf8.count, mode: mode,
                query: .init(term: "[", regex: true, inverted: false, matchesOnly: true))
            if case .failure? = invalid.pattern {
                check(invalid.filteredText == nil && invalid.matchCount == 0, "an invalid regex keeps the unfiltered display")
            } else { check(false, "an invalid regex retains its validation error") }

            let replaced = buffer.resolve(prefix + "new stream\n", id: UUID(), offset: 0, mode: mode, query: query)
            check(replaced.position?.id != b.position?.id && replaced.matchCount == 0,
                  "a new log source invalidates previous text positions and query results")
        }

        let dense = String(repeating: "\n", count: 17_000) + "error"
        var denseBuffer = PodLogDisplayBuffer()
        let fallback = denseBuffer.resolve(dense, id: id, offset: 0, mode: .hideKubernetes, query: query)
        check(fallback.text == dense && fallback.position == nil && fallback.filteredText == "error"
              && fallback.matchingLines == [17_000], "dense log output falls back to a full projection without losing line mapping")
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

        let stale = DesktopResourceSearchInventory.KeyboardSelection(rows: [.init(pod)], name: "api", highlighted: service.reference)
        check(stale.active?.reference == pod.reference && stale.exactMatchCount == 0,
              "a stale highlight falls back to the first partial result when no exact match exists")

        let partialDeployment = row(.deployments, "00-api-canary", in: "prod")
        let parts = [DesktopResourceSearchInventory([service]), .init([partialDeployment, prodDeployment]),
                     .init([pod]), .init([devDeployment])]
        let merged = DesktopResourceSearchInventory.groups(in: parts, name: " API ", labels: []).flatMap(\.rows)
        check(merged.map(\.reference) == [pod, devDeployment, prodDeployment, partialDeployment, service].map(\.reference),
              "progressively indexed namespaces retain type order and exact-name ordering across parts")
        let ranked = DesktopResourceSearchInventory.rankedGroups(in: parts, name: " API ", labels: [])
        check(ranked.flatMap(\.rows).map(\.reference) == [devDeployment, prodDeployment, service, pod, partialDeployment].map(\.reference)
              && Set(ranked.map(\.id)).count == ranked.count,
              "the first visible Finder result matches Return even when the same kind has partial and exact results")
        let prefixes = (1...30).map { row(.pods, "api-worker-\($0)", in: "qa") }
        let crowded = DesktopResourceSearchInventory.rankedGroups(in: [.init(prefixes), .init([service]), .init([devDeployment])],
                                                                 name: "api", labels: []).flatMap(\.rows)
        check(crowded.prefix(2).map(\.reference) == [devDeployment.reference, service.reference] && crowded.count == 32,
              "two exact targets stay above a screenful of earlier partial matches")
        let selection = DesktopResourceSearchInventory.KeyboardSelection(rows: merged, name: "api", highlighted: nil)
        check(selection.active?.reference == devDeployment.reference && selection.exactMatchCount == 3,
              "results from separate scope indexes preserve global exact keyboard selection")
    }
}
