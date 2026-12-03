extension MaintenanceSmoke {
    static func verifyBatchSelectionRegression() {
        func deployment(_ name: String, namespace: String, uid: String, warning: Bool = false) -> DesktopResourceRow {
            .init(reference: .init(kind: .deployments, name: name, namespace: namespace, uid: uid),
                  name: name, status: "", summary: "", created: "", warning: warning, labels: [:], annotations: [:])
        }

        let api = deployment("api", namespace: "dev", uid: "api-dev", warning: true)
        let healthyAPI = deployment("api", namespace: "prod", uid: "api-prod")
        let worker = deployment("worker", namespace: "dev", uid: "worker-dev")
        let unmarked = deployment("api-canary", namespace: "dev", uid: "canary-dev", warning: true)
        let rows = [healthyAPI, worker, unmarked, api]
        let marks: Set<DesktopResourceRow.ID> = [api.id, healthyAPI.id, worker.id]

        let names = DesktopResourceSearch("api", mode: .contains, inverted: false)
        let nameMatches = rows.filter { names.matches([$0.name]) }
        let nameSelection = BatchResourceSelection(marks: marks, visibleRows: nameMatches)
        check(nameSelection.visibleCount == 2 && nameSelection.hiddenCount == 1,
              "batch counts distinguish visible and hidden marks after filtering by name")
        check(nameSelection.targets(for: .delete, in: rows) == [api.reference, healthyAPI.reference],
              "batch delete excludes hidden and unmarked rows and preserves same-name resources in different namespaces")

        let warningSelection = BatchResourceSelection(marks: marks, visibleRows: nameMatches.filter(\.warning))
        check(warningSelection.targets(for: .delete, in: rows) == [api.reference],
              "batch delete excludes a same-name mark hidden by the warnings filter")
        check(warningSelection.targets(for: .restart, in: rows) == [api.reference, worker.reference, healthyAPI.reference],
              "batch restart preserves all marked targets across local filters")

        let noVisibleMarks = BatchResourceSelection(marks: marks, visibleRows: [unmarked])
        check(noVisibleMarks.visibleCount == 0 && noVisibleMarks.hiddenCount == 3
              && noVisibleMarks.targets(for: .delete, in: rows).isEmpty,
              "batch delete has no targets when the filter hides every marked resource")
        print("PASS batch delete visibility, review targets and preserved restart selection")
    }
}
