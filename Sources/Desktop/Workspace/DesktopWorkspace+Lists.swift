import Combine
import SwiftUI

extension DesktopWorkspace {
    var resourceSearch: DesktopResourceSearch {
        if let query = cachedSearch, query.text == search.trimmed, query.mode == searchMode, query.inverted == invertSearch {
            return query
        }
        let query = DesktopResourceSearch(search, mode: searchMode, inverted: invertSearch)
        cachedSearch = query
        return query
    }

    func togglePodStatusFilter(_ status: DesktopPodState) {
        guard kind == .pods else { return }
        if podStatusFilters.contains(status) { podStatusFilters.remove(status) }
        else { podStatusFilters.insert(status) }
    }

    func clearPodStatusFilters() {
        if !podStatusFilters.isEmpty { podStatusFilters.removeAll() }
    }

    var filteredRows: [DesktopResourceRow] {
        let search = resourceSearch
        if search.text.isEmpty && !warningsOnly && (kind != .services || serviceTypeFilter == nil) { return rows }
        let onlyWarnings = warningsOnly
        return rows.filter { matchesResourceFilters($0, search: search, warningsOnly: onlyWarnings) }
    }

    var clusterStatusCandidates: [DesktopResourceRow] {
        guard kind == .events, warningsOnly else { return visibleRows }
        let search = resourceSearch
        return rows.filter { matchesResourceFilters($0, search: search, warningsOnly: false) }
    }

    private func matchesResourceFilters(_ row: DesktopResourceRow, search: DesktopResourceSearch, warningsOnly: Bool) -> Bool {
        if row.reference.kind == .services {
            if let type = serviceTypeFilter, row.service?.kind != type { return false }
            if warningsOnly {
                let endpointWarning = serviceReadiness(for: row).map { $0.total == 0 || $0.ready < $0.total } ?? false
                guard endpointWarning || row.service?.waitsForLoadBalancer == true || row.warning else { return false }
            }
            return search.text.isEmpty || search.matches([row.name] + (row.service?.searchableAddresses ?? []))
        }
        if warningsOnly {
            let abnormal = row.reference.kind.hasReplicaWorkbench
                ? row.workloadStatus.severity.rawValue >= StudioStatusSeverity.attention.rawValue
                : row.presentationStatus.needsAttention || row.warning || row.restarts > 0 || row.namespaceTerminating
                    || row.autoscaler?.limited == true || row.autoscaler?.metricsUnavailable == true
            guard abnormal else { return false }
        }
        if search.text.isEmpty { return true }
        switch row.reference.kind {
        case .nodes:
            return search.matches([row.name, row.nodeStatus?.internalIP ?? ""] + row.labels.map { $0 + "=" + $1 })
        case .namespaces:
            return search.matches([row.name] + row.labels.map { $0 + "=" + $1 })
        case .events:
            return search.matches([row.name, row.summary, row.namespace, row.eventDetail?.source ?? ""])
        case .horizontalpodautoscalers:
            return search.matches([row.name, row.namespace, row.autoscaler?.targetDisplay ?? ""]
                + (row.autoscaler?.metrics.map(\.name) ?? []))
        default:
            return search.matches(row.name)
        }
    }

    struct ServiceEndpointCount {
        let readiness: DesktopResourceRelations.EndpointReadiness
        let scope: DesktopInventoryAccess.Stamp
        let namespace: DesktopInventoryAccess.Stamp
    }

    func serviceReadiness(for row: DesktopResourceRow) -> DesktopResourceRelations.EndpointReadiness? {
        guard row.service?.kind != .externalName, let value = serviceEndpointReadiness[row.reference],
              value.scope.isVisible(in: inventoryAccess),
              value.namespace.isVisible(in: inventoryAccess) else { return nil }
        return value.readiness
    }

    enum PVCPodRead {
        case available(DesktopInventoryAccess.Stamp)
        case failed(DesktopPVCMetricIssue)
    }

    struct PVCInventoryState {
        let inventory: DesktopPVCInventory
        let podReads: [String: PVCPodRead]
    }

    struct PVCInspection {
        let reference: DesktopResourceReference
        let claim: DesktopPVCInventory.Claim?
        let podRead: PVCPodRead
    }

    func pvcEntry(for row: DesktopResourceRow, at now: Date = .now, inspection: PVCInspection? = nil) -> DesktopPVCEntry {
        let access = DesktopInventoryAccess.Scope.list(.pods, namespace: .named(row.namespace))
        let detail = inspection.flatMap { $0.reference == row.reference ? $0 : nil }
        var claim: DesktopPVCInventory.Claim?
        var issue: DesktopPVCMetricIssue?
        switch detail?.podRead ?? pvcInventory?.podReads[row.namespace] {
        case .available(let stamp) where inventoryAccess.allows(access) && stamp.isVisible(in: inventoryAccess):
            claim = detail?.claim ?? pvcInventory?.inventory.claims[row.reference]
        case .available(let stamp):
            issue = inventoryAccess.allows(access) && inventoryAccess.allows(stamp.scope) ? .podReadFailed : .podAccessDenied
        case .failed(let reason): issue = reason
        case nil: break
        }
        return .init(row: row, inventory: claim, now: now, podIssue: issue)
    }

    var pvcOverview: DesktopPVCOverview { list().pvc ?? .init([]) }

    private func matchesPVC(_ entry: DesktopPVCEntry, search: DesktopResourceSearch) -> Bool {
        let row = entry.row
        guard search.matches([row.name, row.namespace, row.pvc?.storageClass, row.pvc?.volumeName].compactMap { $0 }),
              !warningsOnly || entry.needsAttention else { return false }
        switch pvcFilter {
        case .attention: return entry.needsAttention
        case .missingMetrics: return row.status == "Bound" && entry.metric == nil
        case nil: return true
        }
    }

    func togglePVCFilter(_ filter: DesktopPVCFilter) {
        guard usesPVCWorkbench else { return }
        pvcFilter = pvcFilter == filter ? nil : filter
        reconcileFilteredSelection()
    }

    // Keep one projection per window. Counts precede status filters, while the list reflects all filters.
    // Sorting replaces the unsorted buffer so large inventories do not need two retained copies.
    private func list(sorted: Bool = false) -> ListPresentation {
        let filters = listFilters
        var result: ListPresentation
        if let cached = listPresentation, cached.filters == filters, cached.pvc?.isCurrent(at: .now) != false {
            if !sorted || cached.sorted { return cached }
            result = cached
        } else {
            result = ListPresentation(filters: filters)
            let query = resourceSearch
            if usesPVCWorkbench {
                let now = Date.now
                let entries = rows.map { pvcEntry(for: $0, at: now) }
                result.pvc = DesktopPVCOverview(entries)
                result.matches = entries.filter { matchesPVC($0, search: query) }
                    .sorted { DesktopPVCEntry.ordered($0, $1, by: pvcSort) }.map(\.row)
                result.sorted = true
            } else if filters.kind == .pods {
                for row in rows where matchesResourceFilters(row, search: query, warningsOnly: filters.warningsOnly) {
                    let state = DesktopPodState(row)
                    result.podCounts[state, default: 0] += 1
                    if filters.pods.isEmpty || filters.pods.contains(state) { result.matches.append(row) }
                }
            } else if filters.kind.hasReplicaWorkbench {
                for row in rows where matchesResourceFilters(row, search: query, warningsOnly: filters.warningsOnly) {
                    if filters.kind == .replicasets, let owner = filters.owner, replicaOwnership(of: row) != owner { continue }
                    let state = row.workloadStatus
                    result.workloadCounts[state, default: 0] += 1
                    if filters.workloads.isEmpty || filters.workloads.contains(state) { result.matches.append(row) }
                }
            } else {
                result.matches = filteredRows
            }
        }
        if sorted && !result.sorted {
            result.matches = sortedRows(result.matches)
            result.sorted = true
        }
        listPresentation = result
        return result
    }

    var matchingPodRows: [DesktopResourceRow] { list().matches }
    var podStatusCounts: [DesktopPodState: Int] { list().podCounts }
    var workloadStatusCounts: [DesktopWorkloadStatus: Int] { list().workloadCounts }
    var visibleResourceCount: Int { isBatchPage ? batchOutline.matchCount : list().matches.count }

    var podListSections: [DesktopPodGroup.Section] {
        let result = list(sorted: true)
        if let sections = result.sections { return sections }
        let sections = DesktopPodGroup.sections(visible: result.matches, all: rows, replicaSets: podReplicaSets)
        listPresentation?.sections = sections
        return sections
    }

    var workloadResourceCount: String {
        let total = rows.count.formatted()
        let matched = visibleResourceCount.formatted()
        return total == matched ? studioText("\(total) 个资源") : studioText("显示 \(matched) / \(total) 个资源")
    }

    func replicaOwnership(of row: DesktopResourceRow) -> DesktopReplicaOwnership {
        guard let controller = row.controllerOwner else { return row.hasUnresolvedController ? .other : .independent }
        guard controller.kind == .deployments else { return .other }
        return visibleDeploymentReferences.contains(controller) ? .managed : .unavailable
    }

    func filterWorkloadStatus(_ status: DesktopWorkloadStatus?) {
        guard kind.hasReplicaWorkbench else { return }
        var statuses = workloadStatusFilters
        if let status {
            if statuses.remove(status) == nil { statuses.insert(status) }
        } else {
            statuses.removeAll()
        }
        workloadStatusesByKind[kind] = statuses
        reconcileFilteredSelection()
    }

    func filterReplicaOwnership(_ ownership: DesktopReplicaOwnership?) {
        guard kind == .replicasets else { return }
        replicaOwnershipFilter = ownership
        reconcileFilteredSelection()
    }

    func revisions(for deployment: DesktopResourceRow) -> DesktopDeploymentRevisions {
        .init(deployment: deployment, replicas: replicasByDeployment[deployment.reference] ?? [])
    }

    func toggleDeployment(_ deployment: DesktopResourceReference) {
        if expandedDeployments.remove(deployment) == nil { expandedDeployments.insert(deployment) }
    }

    func inspectReplica(_ replica: DesktopResourceRow, in deployment: DesktopResourceRow) {
        guard kind == .deployments, !batchMode, let connection,
              replica.deploymentController == deployment.reference,
              visibleRows.contains(where: { $0.reference == deployment.reference }) else { return }
        if relationInspection?.target == replica.reference { return }
        dismissFoundResource()
        dismissRelationInspection()
        selection = deployment.id
        inspectRelation(replica.reference, from: deployment.reference, in: connection)
    }

    var visibleRows: [DesktopResourceRow] {
        if isBatchPage {
            let outline = batchOutline
            return outline.plans.flatMap { [$0.row] + (isBatchPlanExpanded($0.id) ? $0.runs : []) }
                + outline.standalone + outline.ungrouped
        }
        return list(sorted: true).matches
    }

    func sortedRows(_ rows: [DesktopResourceRow]) -> [DesktopResourceRow] {
        DesktopTableSort.sorted(rows, by: sortOrder) { metrics(for: $0)?.total }
    }

    var batchOutline: DesktopBatchOutline {
        let filters = listFilters
        if let cachedBatch, cachedBatch.filters == filters { return cachedBatch.outline }
        let outline = DesktopBatchOutline(plans: sortedRows(rows.filter { $0.reference.kind == .cronjobs }),
                                          candidates: filteredRows, statuses: filters.batch, sort: sortedRows)
        cachedBatch = (filters, outline)
        return outline
    }

    var batchStatusCounts: [DesktopBatchStatus: Int] { batchOutline.counts }

    var batchResourceCount: String {
        let outline = batchOutline
        let plans = outline.matchingPlanCount
        let jobs = outline.matchCount - plans
        let scheduleStatuses = Set(DesktopBatchStatus.schedules)
        let planCount = studioText("\(plans.formatted()) 个计划")
        let jobCount = studioText("\(jobs.formatted()) 个 Job")
        if !batchStatusFilters.isEmpty {
            if batchStatusFilters.isSubset(of: scheduleStatuses) { return planCount }
            if batchStatusFilters.isDisjoint(with: scheduleStatuses) { return jobCount }
        }
        return [planCount, jobCount].joined(separator: " · ")
    }

    private var expandsMatchingJobs: Bool {
        batchStatusFilters.isEmpty ? !search.trimmed.isEmpty
            : !batchStatusFilters.isSubset(of: Set(DesktopBatchStatus.schedules))
    }

    func isBatchPlanExpanded(_ id: DesktopResourceRow.ID) -> Bool {
        expandsMatchingJobs ? !batchCollapsedMatches.contains(id) : batchExpandedPlans.contains(id)
    }

    func toggleBatchPlan(_ id: DesktopResourceRow.ID) {
        if expandsMatchingJobs {
            if batchCollapsedMatches.remove(id) == nil { batchCollapsedMatches.insert(id) }
        } else if batchExpandedPlans.remove(id) == nil {
            batchExpandedPlans.insert(id)
        }
    }

    func filterBatchStatus(_ status: DesktopBatchStatus?) {
        guard isBatchPage else { return }
        if let status {
            if batchStatusFilters.remove(status) == nil { batchStatusFilters.insert(status) }
        } else {
            batchStatusFilters.removeAll()
        }
        batchCollapsedMatches.removeAll()
        guard let row = selectedRow, pendingSelection == nil, foundInspection == nil, relationInspection == nil else { return }
        if batchOutline.matchingIDs.contains(row.id) { revealBatchOwner(of: row) }
        else { selectBatchRow(nil) }
    }

    var firstBatchMatch: DesktopResourceRow? {
        let ids = batchOutline.matchingIDs
        return visibleRows.first { ids.contains($0.id) }
    }

    func selectBatchRow(_ id: DesktopResourceRow.ID?) {
        pendingBatchPosition = nil
        guard id != selection || relationInspection != nil || foundInspection != nil else { return }
        dismissRelationInspection()
        dismissFoundResource()
        selection = id
        inspectorTab = .overview
    }

    func inspectBatchRelation(_ target: DesktopResourceReference, from source: DesktopResourceReference, in connection: DesktopConnection) {
        guard !closed, self.connection == connection, inspectedResource == source else { return }
        if isBatchPage, hasResourceBrowser, relationInspection == nil, foundInspection == nil,
           let row = rows.first(where: { $0.reference == target }) {
            if filterHidesBatchRow(row) {
                batchStatusFilters.removeAll()
                batchCollapsedMatches.removeAll()
            }
            if !filteredRows.contains(where: { $0.id == row.id }) && !batchOutline.plans.contains(where: { $0.id == row.id }) {
                search = ""
                warningsOnly = false
                invertSearch = false
            }
            revealBatchOwner(of: row)
            selectBatchRow(row.id)
            inspectSelection()
        } else {
            inspectRelation(target, from: source, in: connection)
        }
    }

    func filterHidesBatchRow(_ row: DesktopResourceRow) -> Bool {
        if batchStatusFilters.isEmpty || row.batchStatus.map(batchStatusFilters.contains) == true { return false }
        return !batchOutline.plans.contains { $0.id == row.id }
    }

    func revealBatchOwner(of row: DesktopResourceRow) {
        guard let owner = row.cronJobOwner, let uid = owner.uid else { return }
        batchExpandedPlans.insert(uid)
        batchCollapsedMatches.remove(uid)
    }

    func usesBatchRunInventory(for plan: DesktopResourceReference, in connection: DesktopConnection) -> Bool {
        isBatchPage && self.connection == connection && plan.kind == .cronjobs && namespace.contains(plan.namespace)
    }

    func hasBatchRuns(for plan: DesktopResourceReference, in connection: DesktopConnection) -> Bool {
        usesBatchRunInventory(for: plan, in: connection) && plan.uid?.isEmpty == false && batchRunInventory != nil
            && inventoryAccess.allows(.list(.jobs, namespace: namespace))
    }

    func batchRuns(for plan: DesktopResourceReference, in connection: DesktopConnection) -> [DesktopResourceRow]? {
        batchRunHistory(for: plan, in: connection)?.runs
    }

    func batchRunHistory(for plan: DesktopResourceReference, in connection: DesktopConnection)
        -> DesktopResourceRelations.CronJobRunHistory? {
        guard hasBatchRuns(for: plan, in: connection) else { return nil }
        return batchRunInventory?[plan] ?? .init(runs: [])
    }

    var additionalFilterCount: Int {
        [searchMode != .contains, invertSearch, warningsOnly, !labelSelector.isEmpty,
         relatedOwner != nil, !podStatusFilters.isEmpty, !workloadStatusFilters.isEmpty, !batchStatusFilters.isEmpty,
         serviceTypeFilter != nil, kind == .replicasets && replicaOwnershipFilter != nil, usesPVCWorkbench && pvcFilter != nil]
            .count { $0 }
    }

    var hasActiveListFilters: Bool { !search.isEmpty || additionalFilterCount > 0 }

    var warningsHideSearchResults: Bool {
        guard warningsOnly, !search.trimmed.isEmpty, !resourceSearch.isInvalid, kind == .pods,
              matchingPodRows.isEmpty else { return false }
        let query = resourceSearch
        return rows.contains {
            matchesResourceFilters($0, search: query, warningsOnly: false)
                && (podStatusFilters.isEmpty || podStatusFilters.contains(DesktopPodState($0)))
        }
    }

    func resetListFilters() {
        clearRelatedOwner()
        clearNavigationFilters()
        if usesPVCWorkbench { pvcFilter = nil }
    }

    // Recheck after both local edits and inventory updates. Never move actions to a different
    // resource or dismiss an independent inspection when a row stops matching.
    func reconcileFilteredSelection() {
        guard hasResourceBrowser, hasVisibleInventory, !kind.hasClusterWorkbench,
              foundInspection == nil, relationInspection == nil, pendingSelection == nil,
              let row = selectedRow else { return }
        if isBatchPage {
            guard !batchStatusFilters.isEmpty || warningsOnly || !search.trimmed.isEmpty else { return }
            // A collapsed run is still a match, and a grouping-only plan remains inspectable.
            let outline = batchOutline
            if !outline.matchingIDs.contains(row.id) && !outline.plans.contains(where: { $0.id == row.id }) {
                selection = nil
            }
            return
        }
        if usesPVCWorkbench {
            if !matchesPVC(pvcEntry(for: row), search: resourceSearch) { selection = nil }
            return
        }
        if !matchesResourceFilters(row, search: resourceSearch, warningsOnly: warningsOnly)
            || (kind == .pods && !podStatusFilters.isEmpty && !podStatusFilters.contains(DesktopPodState(row)))
            || (kind.hasReplicaWorkbench && !workloadStatusFilters.isEmpty && !workloadStatusFilters.contains(row.workloadStatus))
            || (kind == .replicasets && replicaOwnershipFilter.map { replicaOwnership(of: row) != $0 } == true) {
            if kind == .pods { podListIdentity = UUID() }
            selection = nil
        }
    }

    func clearNavigationFilters() {
        search = ""
        searchMode = .contains
        invertSearch = false
        warningsOnly = false
        clearPodStatusFilters()
        batchStatusFilters.removeAll()
        workloadStatusesByKind[kind] = nil
        serviceTypeFilter = nil
        if kind == .replicasets { replicaOwnershipFilter = nil }
        applyLabels("")
    }
}
