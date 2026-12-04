import Combine
import Foundation
import SwiftUI

struct DesktopConfigurationEdit: Identifiable {
    enum Action {
        case editResource(startsInYAML: Bool)
        case addKey
        case changeKey(ConfigurationKey)
        case createTLS
    }

    let id = UUID()
    let connection: DesktopConnection
    let reference: DesktopResourceReference?
    let workspaceNamespace: DesktopNamespace
    let action: Action
}

struct DesktopConfigurationFocus {
    let id = UUID()
    let connection: DesktopConnection
    let reference: DesktopResourceReference
    let key: ConfigurationKey
}

struct DesktopTerminalAction: Identifiable {
    let id = UUID()
    let preset: CommandPreset
    let connection: DesktopConnection
    let namespace: String
    let resource: KubernetesResource
    let containers: [String]
}

enum DesktopInspectorTab: String, CaseIterable, Identifiable {
    case overview = "概览"
    case containers = "容器"
    case logs = "日志"
    case data = "数据"
    case metadata = "元数据"
    case events = "事件"
    case yaml = "YAML"
    case describe = "Describe"
    case rollout = "发布"
    case relations = "关联资源"

    var id: Self { self }

    func title(in language: StudioLanguage = .preference) -> String {
        StudioTranslations.lookup(self == .describe ? "资源描述" : rawValue, language: language)
    }

    func configurationVersion(for row: DesktopResourceRow) -> String? {
        guard self == .data || self == .yaml, row.reference.kind.configurationKind != nil else { return nil }
        return row.resourceVersion
    }
}

struct DesktopResourceInspection: Identifiable {
    struct LoadKey: Equatable {
        let inspection: UUID
        let revision: Int
    }

    let id = UUID()
    var target: DesktopResourceReference
    let connection: DesktopConnection
    var row: DesktopResourceRow?
    var issue: String?
    var loadedRevision: Int?

    func loadKey(revision: Int) -> LoadKey { .init(inspection: id, revision: revision) }
}

enum DesktopInspectionSource: Equatable {
    case finder, relation
}

enum DesktopSessionTab: String, CaseIterable, Identifiable {
    case logs = "容器日志"
    case terminal = "终端会话"
    case localTerminal = "本地终端"
    case forwards = "端口转发"
    case activity = "操作记录"

    var id: Self { self }
}

enum DesktopSessionIssueTarget: Hashable {
    case log(UUID, DesktopLogSession.Issue)
    case container(UUID)
    case localTerminal, localScope
    case forward(UUID)
    case activity(UUID)

    var tab: DesktopSessionTab {
        switch self {
        case .log: .logs
        case .container: .terminal
        case .localTerminal, .localScope: .localTerminal
        case .forward: .forwards
        case .activity: .activity
        }
    }
}

struct DesktopSessionIssue: Identifiable, Equatable {
    let target: DesktopSessionIssueTarget
    let title: String
    var scope: String? = nil
    let reason: String
    let severity: StudioStatusSeverity
    var date: Date? = nil
    var id: DesktopSessionIssueTarget { target }

    private struct DuplicateKey: Hashable {
        let tab: DesktopSessionTab
        let title: String
        let scope: String?
        let reason: String
        let severity: StudioStatusSeverity
        let second: TimeInterval
    }

    private var duplicateKey: DuplicateKey? {
        guard let date else { return nil }
        return .init(tab: target.tab, title: title, scope: scope, reason: reason, severity: severity,
                     second: floor(date.timeIntervalSinceReferenceDate))
    }

    static func duplicateOrdinals(in issues: [Self]) -> [ID: Int] {
        let groups = Dictionary(grouping: issues, by: \.duplicateKey)
        var ordinals: [ID: Int] = [:]
        for (key, matches) in groups where key != nil && matches.count > 1 {
            for (index, issue) in matches.enumerated() {
                ordinals[issue.id] = index + 1
            }
        }
        return ordinals
    }
}

@MainActor
final class DesktopWorkspace: ObservableObject {
    let maintenance: MaintenanceSessions
    let aiAssistant: DesktopAIAssistant
    @Published private(set) var betaFeatures: Set<DesktopBetaFeature>
    @Published private(set) var connection: DesktopConnection?
    @Published private(set) var contextName: String?
    @Published private(set) var namespace: DesktopNamespace = .named("default")
    @Published private(set) var namespaceSource: NamespaceSource?
    @Published private(set) var kind: DesktopResourceKind = .pods
    @Published private(set) var namespaces: [String] = []
    @Published private(set) var namespaceError: String?
    @Published private(set) var rows: [DesktopResourceRow] = []
    @Published private(set) var batchStatusFilter: DesktopBatchStatus?
    @Published private(set) var workloadStatusFilters: [DesktopResourceKind: DesktopWorkloadStatus] = [:]
    @Published private(set) var replicaOwnershipFilter: DesktopReplicaOwnership?
    @Published private(set) var expandedDeployments: Set<DesktopResourceReference> = []
    @Published private(set) var workloadRelationsIssue: String?
    @Published private(set) var hasCheckedReplicaOwnership = false
    @Published private var replicasByDeployment: [DesktopResourceReference: [DesktopResourceRow]] = [:]
    @Published private var visibleDeploymentReferences: Set<DesktopResourceReference> = []
    @Published private(set) var batchExpandedPlans: Set<DesktopResourceRow.ID> = []
    @Published private(set) var batchCollapsedMatches: Set<DesktopResourceRow.ID> = []
    @Published private(set) var listError: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var watching = false
    @Published private(set) var watchIssue: String?
    @Published private(set) var podMetrics: [String: DesktopPodMetric] = [:]
    @Published private(set) var podDeploymentOwners: [DesktopResourceReference: DesktopResourceReference] = [:]
    @Published private(set) var metricsIssue: String?
    @Published private(set) var loading = false
    @Published private(set) var logs: [DesktopLogSession] = []
    @Published private(set) var labelSelector = ""
    @Published private(set) var relatedOwner: DesktopResourceReference?
    @Published private(set) var revision = 0
    @Published private(set) var discovered: [DesktopAPIResource] = []
    @Published private(set) var discoveryIssue: String?
    @Published private(set) var discovering = false
    @Published private(set) var navigationIssue: String?
    @Published private(set) var canNavigateBack = false
    @Published private(set) var showingPulse = false
    @Published private(set) var showingCommandHistory = false
    @Published private(set) var auxiliaryPage: DesktopAuxiliaryPage?
    @Published private(set) var auxiliaryRevision = UUID()
    @Published var snapshotRequest: DesktopSnapshotRequest?
    @Published private(set) var xrayRequest: DesktopXRayRequest?
    @Published private(set) var xraySelection: DesktopResourceReference?
    @Published private(set) var xrayRow: DesktopResourceRow?
    @Published private(set) var xrayIssue: String?
    @Published private(set) var rbacSubjectRequest: DesktopRBACSubjectRequest?
    @Published private(set) var foundInspection: DesktopResourceInspection?
    @Published private(set) var relationInspection: DesktopResourceInspection?
    @Published var showingResourceCatalog = false
    @Published private(set) var readOnly = false
    @Published var autoRefresh = true
    @Published var search = ""
    @Published var searchMode = DesktopSearchMode.contains
    @Published var invertSearch = false
    @Published var warningsOnly = false
    @Published var groupPodsByWorkload = true
    @Published var sortOrder: [DesktopTableSort] = [.init()]
    @Published var selection: DesktopResourceRow.ID? {
        didSet {
            if oldValue != selection, foundInspection == nil, xrayRequest == nil {
                dismissRelationInspection()
                if kind == .pods || kind.hasReplicaWorkbench || oldValue == nil || selection == nil { inspectorTab = .overview }
            }
            if selection == nil, foundInspection == nil, xrayRequest == nil { compactInspectorOpen = false }
        }
    }
    @Published var inspectorTab = DesktopInspectorTab.overview
    @Published var activeLog: DesktopLogSession.ID?
    @Published var sessionsVisible = false
    @Published var showingInspector = true
    @Published private(set) var showingAssistant = false
    @Published var compactResourceLayout = false
    @Published var compactInspectorOpen = false
    @Published var showingSidebar = true
    @Published var resourceFinder: DesktopResourceFinderRequest?
    @Published var showingNamespaceEntry = false
    @Published var findRequest = 0
    @Published var logFindRequest = 0
    @Published var activityFindRequest = 0
    @Published var commandHistoryFindRequest = 0
    @Published var sessionPaneExpanded = false
    @Published var batchMode = false
    @Published var batchMarks: Set<DesktopResourceRow.ID> = []
    private var batchAnchor: DesktopResourceRow.ID?
    @Published var batchRequest: BatchResourceRequest?
    @Published var nodeMaintenance: NodeMaintenanceRequest?
    @Published var resourceMutation: ResourceMutationRequest?
    @Published var configurationEdit: DesktopConfigurationEdit?
    @Published private(set) var configurationFocus: DesktopConfigurationFocus?
    @Published var terminalAction: DesktopTerminalAction?
    @Published private(set) var localTerminal: DesktopLocalTerminalSession?
    @Published var containerRequest: DesktopContainerRequest?
    @Published private(set) var containerSessions: [DesktopContainerSession] = []
    @Published var activeContainerSession: UUID?
    @Published var maintenanceRequest: MaintenanceRequest?
    @Published var sessionTab = DesktopSessionTab.logs {
        didSet {
            if let sessionIssueDetail, sessionIssueDetail.tab != sessionTab { dismissSessionIssue() }
        }
    }
    @Published var forwardDetailID: ForwardSession.ID?
    @Published private(set) var sessionIssueDetail: DesktopSessionIssueTarget?
    var logSearchFocused = false
    var activitySearchFocused = false
    var resourceSearchActive = false

    private var namespaceScope: DesktopContextKey?
    private var namespacesByContext: [DesktopContextKey: DesktopNamespace] = [:]
    private var filledRequest: DesktopListRequest?
    private var loadedBatchKinds: Set<DesktopResourceKind> = []
    private var pendingSelection: DesktopResourceReference?
    private var pendingMenuLog: (item: MenuDesktopLogSelection, connection: DesktopConnection)?
    private var closed = false
    private var connectionGeneration = UUID()
    private var discoveryGeneration = UUID()
    private var watchSubscription: DesktopWatchSubscription?
    private var betaUpdates: AnyCancellable?
    private var previousKinds: [DesktopResourceKind] = []
    private var history: [NavigationStep] = []
    private var restoringTab: DesktopInspectorTab?
    private var relationHistory: [RelationStep] = []

    private struct RelationStep {
        let source: DesktopResourceReference
        let inspection: DesktopResourceInspection?
        let tab: DesktopInspectorTab
        let filters: RelationFilters?
    }

    private struct RelationFilters {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
    }

    private struct NavigationStep {
        let request: DesktopListRequest
        let resource: DesktopResourceReference
        let search: String
        let searchMode: DesktopSearchMode
        let invertSearch: Bool
        let warningsOnly: Bool
        let batchStatus: DesktopBatchStatus?
        let workloadStatus: DesktopWorkloadStatus?
        let replicaOwnership: DesktopReplicaOwnership?
        let sortOrder: [DesktopTableSort]
        let tab: DesktopInspectorTab
    }

    init(maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences) {
        self.maintenance = maintenance
        betaFeatures = betaPreferences.enabled
        aiAssistant = DesktopAIAssistant(isEnabled: betaPreferences.enabled.contains(.aiAssistant))
        betaUpdates = betaPreferences.$enabled.sink { [weak self] in self?.updateBetaFeatures($0) }
    }

    func shows(_ feature: DesktopBetaFeature) -> Bool { betaFeatures.contains(feature) }

    func showsResourceGroup(_ group: DesktopResourceGroup) -> Bool {
        group.betaFeature.map { shows($0) } ?? true
    }

    func showsResource(_ kind: DesktopResourceKind) -> Bool { showsResourceGroup(kind.group) }

    private func updateBetaFeatures(_ enabled: Set<DesktopBetaFeature>) {
        guard enabled != betaFeatures else { return }
        let disabled = betaFeatures.subtracting(enabled)
        betaFeatures = enabled

        aiAssistant.setEnabled(enabled.contains(.aiAssistant))
        if disabled.contains(.aiAssistant) { showingAssistant = false }
        if disabled.contains(.tools) {
            showingPulse = false
            closeAuxiliary()
        }
        if disabled.contains(.rbac) { closeRBACSubjects() }
        if disabled.contains(.moreResources) {
            showingResourceCatalog = false
            clearDiscovery()
        }
        if let snapshotRequest, !shows(.tools) || !showsResource(snapshotRequest.resource.kind) {
            self.snapshotRequest = nil
        }
        if !disabled.isEmpty {
            history.removeAll { !showsResource($0.request.kind) }
            canNavigateBack = !history.isEmpty
            if let relationInspection, !showsResource(relationInspection.target.kind)
                || relationHistory.contains(where: { !showsResource($0.source.kind) }) {
                dismissRelationInspection()
            }
        }
        if !showsResource(kind) {
            nodeMaintenance = nil
            resourceMutation = nil
            batchRequest = nil
            changeKind(previousKinds.last(where: { showsResource($0) }) ?? .pods, preservingPage: true)
        } else if let xraySelection, !showsResource(xraySelection.kind) {
            self.xraySelection = nil
            xrayRow = nil
            xrayIssue = nil
            compactInspectorOpen = false
        }
    }

    var request: DesktopListRequest? {
        connection.map {
            .init(connection: $0, namespace: namespace, kind: kind, selector: labelSelector, owner: relatedOwner,
                  includesBatchResources: isBatchPage)
        }
    }

    var isBatchPage: Bool { kind == .cronjobs }

    var workloadStatusFilter: DesktopWorkloadStatus? { workloadStatusFilters[kind] }

    var resourceTitle: String { isBatchPage ? studioText("批处理") : kind.title }

    var selectedRow: DesktopResourceRow? { rows.first { $0.id == selection } }

    var foundResource: DesktopResourceRow? { foundInspection?.row }

    var hasResourceBrowser: Bool {
        !showingCommandHistory && !showingPulse && auxiliaryPage == nil && xrayRequest == nil && rbacSubjectRequest == nil
    }

    var hasInspectorContent: Bool {
        relationInspection != nil || foundInspection != nil || xrayRequest != nil
            || (hasResourceBrowser && selectedRow != nil && connection != nil)
    }

    var canShowInspector: Bool {
        if showingCommandHistory { return false }
        if hasResourceBrowser && batchMode && foundInspection == nil { return false }
        return compactResourceLayout ? hasInspectorContent : hasResourceBrowser || hasInspectorContent
    }

    var isInspectorVisible: Bool {
        showingInspector && !showingAssistant && !sessionPaneExpanded && canShowInspector
            && (!compactResourceLayout || compactInspectorOpen)
    }

    var isAssistantVisible: Bool { shows(.aiAssistant) && showingAssistant && !sessionPaneExpanded && !showingCommandHistory }

    var usesResourceList: Bool {
        hasResourceBrowser && !batchMode && !compactResourceLayout && (isInspectorVisible || isAssistantVisible)
    }

    var usesPodGroups: Bool { kind == .pods && groupPodsByWorkload && !batchMode }

    func inspectSelection(tab: DesktopInspectorTab? = nil) {
        dismissRelationInspection()
        dismissFoundResource()
        if let tab { inspectorTab = tab }
        showResourceInspector()
    }

    func showResourceInspector() {
        showingAssistant = false
        showingInspector = true
        compactInspectorOpen = compactResourceLayout
        sessionPaneExpanded = false
    }

    func closeRightPane() {
        showingAssistant = false
        compactInspectorOpen = false
        if !compactResourceLayout { showingInspector = false }
    }

    @discardableResult
    func inspectFoundResource(_ row: DesktopResourceRow, in connection: DesktopConnection,
                              workspaceNamespace: DesktopNamespace) -> Bool {
        guard !closed, self.connection == connection, namespace == workspaceNamespace,
              DesktopResourceSearchInventory.supportedKinds.contains(row.reference.kind),
              Self.validNamespace(row.namespace) else { return false }
        closeCommandHistory()
        dismissRelationInspection()
        if sessionPaneExpanded { sessionPaneExpanded = false }
        foundInspection = .init(target: row.reference, connection: connection, row: row, loadedRevision: revision)
        inspectorTab = .overview
        showResourceInspector()
        return true
    }

    func canLocateFoundResource(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        !closed && self.connection == connection && relationInspection == nil
            && foundInspection?.connection == connection && foundResource?.reference == row.reference
            && row.reference.uid?.isEmpty == false && showsResource(row.reference.kind)
    }

    func locateFoundResource(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard canLocateFoundResource(row, in: connection) else { return }
        navigate(to: row.reference, remember: true)
        compactInspectorOpen = false
    }

    func dismissFoundResource() {
        guard foundInspection != nil else { return }
        clearRelationInspection()
        foundInspection = nil
        inspectorTab = .overview
    }

    var relationBackTarget: DesktopResourceReference? { relationHistory.last?.source }

    var relationPath: [DesktopResourceReference] { relationHistory.map(\.source) }

    private var inspectedResource: DesktopResourceReference? {
        if let relationInspection { return relationInspection.row?.reference }
        if let foundInspection { return foundInspection.row?.reference }
        if xrayRequest != nil { return xrayRow?.reference }
        return hasResourceBrowser ? selectedRow?.reference : nil
    }

    func inspectRelation(_ target: DesktopResourceReference, from source: DesktopResourceReference, in connection: DesktopConnection) {
        guard !closed, connection == self.connection, source == inspectedResource, source != target,
              showsResource(target.kind), KubernetesResourceKind.validName(target.name),
              target.kind.clusterScoped ? target.namespace.isEmpty : Self.validNamespace(target.namespace) else { return }
        let filters = relationHistory.isEmpty && foundInspection == nil && hasResourceBrowser
            ? RelationFilters(search: search, mode: searchMode, inverted: invertSearch, warningsOnly: warningsOnly) : nil
        relationHistory.append(.init(source: source, inspection: relationInspection, tab: inspectorTab, filters: filters))
        relationInspection = .init(target: target, connection: connection)
        inspectorTab = .overview
        showResourceInspector()
    }

    func loadInspection(_ inspection: DesktopResourceInspection, from source: DesktopInspectionSource, revision: Int) async {
        let state = inspectionState(for: source)
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && connection == inspection.connection && self.revision == revision
                && self[keyPath: state]?.id == inspection.id
        }
        guard isCurrent(), var refreshed = self[keyPath: state], refreshed.loadedRevision != revision else { return }
        do {
            let row = try await DesktopResourceReader.row(refreshed.target, in: refreshed.connection)
            // A name-only relation becomes pinned to the object once its UID is known.
            refreshed.target = row.reference
            refreshed.row = row
            refreshed.issue = nil
        } catch is CancellationError {
            return
        } catch {
            refreshed.row = nil
            refreshed.issue = error.localizedDescription
        }
        guard isCurrent() else { return }
        refreshed.loadedRevision = revision
        self[keyPath: state] = refreshed
    }

    private func inspectionState(for source: DesktopInspectionSource) -> ReferenceWritableKeyPath<DesktopWorkspace, DesktopResourceInspection?> {
        switch source {
        case .finder: \.foundInspection
        case .relation: \.relationInspection
        }
    }

    func retryInspection(from source: DesktopInspectionSource) {
        let state = inspectionState(for: source)
        guard let inspection = self[keyPath: state], inspection.issue != nil else { return }
        self[keyPath: state] = .init(target: inspection.target, connection: inspection.connection)
    }

    func navigateBackInInspector() {
        guard let step = relationHistory.popLast() else { return }
        if let filters = step.filters, let selection, !filteredRows.contains(where: { $0.id == selection }) {
            search = filters.search
            searchMode = filters.mode
            invertSearch = filters.inverted
            warningsOnly = filters.warningsOnly
        }
        relationInspection = step.inspection
        inspectorTab = step.tab
    }

    func dismissRelationInspection() {
        guard let root = relationHistory.first else { return }
        clearRelationInspection()
        inspectorTab = root.tab
    }

    private func clearRelationInspection() {
        relationHistory.removeAll()
        if relationInspection != nil { relationInspection = nil }
    }

    var resourceSearch: DesktopResourceSearch { .init(search, mode: searchMode, inverted: invertSearch) }

    private var filteredRows: [DesktopResourceRow] {
        let search = resourceSearch
        return rows.filter { row in
            let abnormal = row.reference.kind.hasReplicaWorkbench ? row.workloadStatus.severity.rawValue >= StudioStatusSeverity.attention.rawValue
                : row.presentationStatus.needsAttention || row.warning || row.restarts > 0
            return (!warningsOnly || abnormal)
                && search.matches(kind == .events ? [row.name, row.summary] : [row.name])
        }
    }

    var visibleResourceCount: Int { isBatchPage ? matchingBatchRows.count : matchingWorkloadRows.count }

    private var workloadInventory: [DesktopResourceRow] {
        guard kind == .replicasets, let replicaOwnershipFilter else { return filteredRows }
        return filteredRows.filter { replicaOwnership(of: $0) == replicaOwnershipFilter }
    }

    private var matchingWorkloadRows: [DesktopResourceRow] {
        guard let workloadStatusFilter else { return workloadInventory }
        return workloadInventory.filter { $0.workloadStatus == workloadStatusFilter }
    }

    var workloadStatusCounts: [DesktopWorkloadStatus: Int] {
        workloadInventory.reduce(into: [:]) { $0[$1.workloadStatus, default: 0] += 1 }
    }

    var workloadResourceCount: String {
        let total = filteredRows.count.formatted()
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
        workloadStatusFilters[kind] = status == workloadStatusFilter ? nil : status
        reconcileWorkloadSelection(replacingInspection: true)
    }

    func filterReplicaOwnership(_ ownership: DesktopReplicaOwnership?) {
        guard kind == .replicasets else { return }
        replicaOwnershipFilter = ownership
        reconcileWorkloadSelection(replacingInspection: true)
    }

    private func reconcileWorkloadSelection(replacingInspection: Bool = false) {
        guard kind.hasReplicaWorkbench, !batchMode, pendingSelection == nil,
              replacingInspection || (relationInspection == nil && foundInspection == nil) else { return }
        let matches = visibleRows
        if !matches.contains(where: { $0.id == selection }) {
            dismissFoundResource()
            dismissRelationInspection()
            selection = matches.first?.id
        }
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
        return sortedRows(matchingWorkloadRows)
    }

    private func sortedRows(_ rows: [DesktopResourceRow]) -> [DesktopResourceRow] {
        rows.sorted { lhs, rhs in
            for comparator in sortOrder {
                let isMetric = comparator.column?.kind == .cpu || comparator.column?.kind == .memory
                let result = comparator.compare(lhs, rhs,
                    leftMetrics: isMetric ? metrics(for: lhs)?.total : nil,
                    rightMetrics: isMetric ? metrics(for: rhs)?.total : nil)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return false
        }
    }

    var batchStatusCounts: [DesktopBatchStatus: Int] {
        filteredRows.reduce(into: [:]) { counts, row in
            if let status = row.batchStatus { counts[status, default: 0] += 1 }
        }
    }

    private var matchingBatchRows: [DesktopResourceRow] {
        guard let batchStatusFilter else { return filteredRows }
        return filteredRows.filter { $0.batchStatus == batchStatusFilter }
    }

    var batchOutline: DesktopBatchOutline {
        .init(inventory: sortedRows(rows.filter { $0.reference.kind == .cronjobs }), matches: sortedRows(matchingBatchRows))
    }

    var batchResourceCount: String {
        let matches = matchingBatchRows
        let plans = matches.filter { $0.reference.kind == .cronjobs }.count
        let jobs = matches.count - plans
        if let batchStatusFilter {
            return DesktopBatchStatus.schedules.contains(batchStatusFilter)
                ? studioText("\(plans.formatted()) 个计划") : studioText("\(jobs.formatted()) 个 Job")
        }
        return [studioText("\(plans.formatted()) 个计划"), studioText("\(jobs.formatted()) 个 Job")].joined(separator: " · ")
    }

    private var expandsMatchingJobs: Bool {
        batchStatusFilter.map { !DesktopBatchStatus.schedules.contains($0) } ?? !search.trimmed.isEmpty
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
        batchStatusFilter = status == batchStatusFilter ? nil : status
        batchCollapsedMatches.removeAll()
        if let row = selectedRow, matchingBatchRows.contains(where: { $0.id == row.id }) { revealBatchOwner(of: row) }
        else { selectBatchRow(firstBatchMatch?.id) }
    }

    var firstBatchMatch: DesktopResourceRow? {
        let ids = Set(matchingBatchRows.map(\.id))
        return visibleRows.first { ids.contains($0.id) }
    }

    func selectBatchRow(_ id: DesktopResourceRow.ID?) {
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
                batchStatusFilter = nil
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

    private func filterHidesBatchRow(_ row: DesktopResourceRow) -> Bool {
        if batchStatusFilter == nil || row.batchStatus == batchStatusFilter { return false }
        return !batchOutline.plans.contains { $0.id == row.id }
    }

    private func revealBatchOwner(of row: DesktopResourceRow) {
        guard let owner = row.cronJobOwner, let uid = owner.uid else { return }
        batchExpandedPlans.insert(uid)
        batchCollapsedMatches.remove(uid)
    }

    func hasBatchRuns(for plan: DesktopResourceReference, in connection: DesktopConnection) -> Bool {
        isBatchPage && filledRequest == request && self.connection == connection && labelSelector.isEmpty
            && loadedBatchKinds.contains(.jobs) && plan.kind == .cronjobs && plan.uid != nil
            && (namespace == .all || namespace == .named(plan.namespace))
    }

    func batchRuns(for plan: DesktopResourceReference, in connection: DesktopConnection) -> [DesktopResourceRow]? {
        guard hasBatchRuns(for: plan, in: connection) else { return nil }
        return rows.filter { $0.cronJobOwner == plan }
    }

    func synchronize(with workbench: WorkbenchModel) {
        guard !closed else { return }
        aiAssistant.providerChanged(to: workbench.preferences.aiProvider)
        defer { synchronizeLocalTerminal() }
        let policy = workbench.isReadOnly(contextName)
        if readOnly != policy {
            readOnly = policy
            if policy {
                setBatchMode(false)
                for session in containerSessions where session.request.target.connection == connection {
                    session.stop(studioText("此 Context 已启用只读模式。"))
                }
            }
        }
        if contextName == nil, let initial = workbench.activeContext {
            setContext(initial, workbench: workbench)
        } else if let context = workbench.contexts.first(where: { $0.name == contextName }) {
            if workbench.contextScope(for: context) != namespaceScope {
                setContext(context, workbench: workbench)
                return
            }
            let updated = workbench.connection(for: context)
            if updated != connection { replaceConnection(with: updated) }
        } else if connection != nil {
            replaceConnection(with: nil)
        }
    }

    func setContext(_ context: KubernetesContext, workbench: WorkbenchModel) {
        let scope = workbench.contextScope(for: context)
        guard !closed, namespaceScope != scope else { return }
        let configured = workbench.preferences.workspaceNamespace(for: context, kubeconfig: scope.kubeconfig)
        namespaceScope = scope
        contextName = context.name
        readOnly = workbench.isReadOnly(context.name)
        if let remembered = namespacesByContext[scope] {
            namespace = remembered
            namespaceSource = .windowHistory
        } else {
            namespace = .named(configured.name)
            namespaceSource = configured.source
        }
        replaceConnection(with: workbench.connection(for: context))
        synchronizeLocalTerminal()
    }

    private func replaceConnection(with updated: DesktopConnection?) {
        // A connection can change without changing the Context's identity or chosen namespace.
        aiAssistant.expire()
        connectionGeneration = UUID()
        revision &+= 1
        connection = updated
        expandedDeployments = []
        resetDiscovery()
        setBatchMode(false)
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        namespaces = []
        namespaceError = nil
        batchRequest = nil
        nodeMaintenance = nil
        resourceMutation = nil
        configurationEdit = nil
        configurationFocus = nil
        maintenanceRequest = nil
        containerRequest = nil
        terminalAction = nil
        snapshotRequest = nil
        clearResult()
    }

    @discardableResult
    func setNamespace(_ value: DesktopNamespace, source: NamespaceSource = .manual) -> Bool {
        if case .named(let name) = value, !Self.validNamespace(name) { return false }
        if let namespaceScope { namespacesByContext[namespaceScope] = value }
        applyNamespace(value, source: source)
        return true
    }

    func useEnvironmentDefaultNamespace(workbench: WorkbenchModel) {
        guard let connection, let namespaceScope, workbench.contextScope(for: connection.context) == namespaceScope else { return }
        let configured = workbench.preferences.workspaceNamespace(for: connection.context, kubeconfig: namespaceScope.kubeconfig)
        namespacesByContext.removeValue(forKey: namespaceScope)
        applyNamespace(.named(configured.name), source: configured.source)
    }

    private func applyNamespace(_ value: DesktopNamespace, source: NamespaceSource) {
        if namespaceSource != source { namespaceSource = source }
        guard value != namespace else { return }
        aiAssistant.expire()
        setBatchMode(false)
        for log in logs where log.running { log.setInScope(false) }
        namespace = value
        configurationFocus = nil
        expandedDeployments = []
        navigationIssue = nil
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        clearResult()
        synchronizeLocalTerminal()
    }

    static func validNamespace(_ name: String) -> Bool { KubernetesResourceKind.validNamespace(name) }

    var namespaceChoices: [String] {
        let configured = connection?.context.context.namespace
        let current: String?
        if case .named(let value) = namespace { current = value } else { current = nil }
        return Set(namespaces + [configured, current, "default"].compactMap { $0 }).sorted()
    }

    func setKind(_ value: DesktopResourceKind) {
        guard showsResource(value) else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        if showingPulse { showingPulse = false }
        closeAuxiliary()
        closeXRay()
        closeRBACSubjects()
        changeKind(value)
    }

    private func changeKind(_ value: DesktopResourceKind, preservingPage: Bool = false) {
        let value: DesktopResourceKind = value == .jobs ? .cronjobs : value
        guard value != kind || relatedOwner != nil else { return }
        if value != kind, showsResource(kind) {
            previousKinds.removeAll { $0 == kind }
            previousKinds.append(kind)
        }
        setBatchMode(false)
        kind = value
        configurationFocus = nil
        navigationIssue = nil
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        labelSelector = ""
        search = ""
        searchMode = .contains
        invertSearch = false
        warningsOnly = false
        batchStatusFilter = nil
        sortOrder = [.init()]
        clearResult(preservingPage: preservingPage)
    }

    func applyLabels(_ value: String) {
        let selector = value.trimmed
        guard selector != labelSelector else { return }
        labelSelector = selector
        clearResult()
    }

    func refresh() { revision &+= 1 }

    func showSessions(_ tab: DesktopSessionTab) {
        sessionTab = tab
        sessionsVisible = true
    }

    var sessionIssues: [DesktopSessionIssue] {
        var issues: [DesktopSessionIssue] = []
        for log in logs.reversed() {
            for kind in DesktopLogSession.Issue.allCases {
                if let issue = log.issue(kind) {
                    let container = log.container.isEmpty ? studioText("所有容器") : log.container
                    let instance = log.previous ? studioText("上次") : studioText("当前")
                    let scope = [log.connection.context.name, log.target.namespace, container, instance].joined(separator: " / ")
                    issues.append(.init(target: .log(log.id, kind), title: log.target.name, scope: scope,
                                        reason: issue.status.title, severity: issue.status.severity))
                }
            }
        }
        for terminal in containerSessions.reversed() {
            let status = terminal.presentationStatus
            if let severity = status.issueSeverity {
                let target = terminal.request.target
                let scope = [target.connection.context.name, target.resource.namespace, terminal.request.action.title].joined(separator: " / ")
                issues.append(.init(target: .container(terminal.id), title: target.resource.name + " / " + terminal.container,
                                    scope: scope, reason: status.title, severity: severity, date: terminal.startedAt))
            }
        }
        if let terminal = localTerminal {
            let status = terminal.presentationStatus
            if let severity = status.issueSeverity {
                issues.append(.init(target: .localTerminal, title: studioText("本地终端"), reason: status.title, severity: severity))
            }
            if let warning = terminal.scopeWarning {
                issues.append(.init(target: .localScope, title: studioText("本地终端"), reason: warning.title, severity: .attention))
            }
        }
        for forward in maintenance.failedForwards {
            let target = forward.target
            let local = forward.address ?? forward.ports.local.map { "127.0.0.1:\($0)" } ?? studioText("自动端口")
            let scope = [target.connection.context.name, target.resource.namespace, local + " → " + forward.ports.remote].joined(separator: " / ")
            issues.append(.init(target: .forward(forward.id), title: target.argument, scope: scope,
                                reason: forward.statusText, severity: .failure, date: forward.startedAt))
        }
        for record in maintenance.records where record.failed || record.outcome == .attention {
            issues.append(.init(target: .activity(record.id), title: record.action, scope: record.target,
                                reason: record.detail, severity: record.failed ? .failure : .attention, date: record.date))
        }
        // Swift's stable sort preserves the newest-first order within each category and severity.
        return issues.sorted { $0.severity.rawValue > $1.severity.rawValue }
    }

    lazy var sessionIssueUpdates: AnyPublisher<[DesktopSessionIssue], Never> = {
        let sessionUpdates = $logs.combineLatest($containerSessions, $localTerminal)
            .map { logs, containers, local -> AnyPublisher<Void, Never> in
                var updates = logs.map(\.issueUpdates)
                updates += containers.map { terminal in
                    terminal.$status.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
                }
                if let local {
                    updates.append(local.$status.combineLatest(local.$scopeIssue).dropFirst().map { _ in () }.eraseToAnyPublisher())
                }
                return Publishers.MergeMany(updates).prepend(()).eraseToAnyPublisher()
            }
            .switchToLatest().eraseToAnyPublisher()
        return Publishers.MergeMany(
            sessionUpdates,
            maintenance.$forwards.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            maintenance.$records.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        // @Published emits before its property changes. Read the combined snapshot on the next run loop turn.
        .receive(on: DispatchQueue.main)
        .map { [weak self] _ in self?.sessionIssues ?? [] }
        .removeDuplicates()
        .eraseToAnyPublisher()
    }()

    @discardableResult
    func showSessionIssue(_ target: DesktopSessionIssueTarget) -> Bool {
        guard !closed, sessionIssues.contains(where: { $0.target == target }) else { return false }
        closeCommandHistory()
        switch target {
        case .log(let id, _): activeLog = id
        case .container(let id): activeContainerSession = id
        case .forward(let id): forwardDetailID = id
        default: break
        }
        sessionIssueDetail = target
        showSessions(target.tab)
        return true
    }

    func dismissSessionIssue() { sessionIssueDetail = nil }

    private func aiScope(for pod: DesktopResourceReference, connection: DesktopConnection) -> AIPodScope? {
        guard shows(.aiAssistant), !closed, connection == self.connection, pod.kind == .pods, pod.uid?.isEmpty == false,
              KubernetesResourceKind.validName(pod.name), Self.validNamespace(pod.namespace),
              namespace == .all || namespace == .named(pod.namespace) else { return nil }
        return .init(connection: connection, workspaceNamespace: namespace, pod: pod)
    }

    func canAnalyzePod(_ row: DesktopResourceRow, connection: DesktopConnection) -> Bool {
        row.pod != nil && inspectedResource == row.reference && aiScope(for: row.reference, connection: connection) != nil
    }

    func analyzePod(_ row: DesktopResourceRow, connection: DesktopConnection) {
        guard canAnalyzePod(row, connection: connection), let scope = aiScope(for: row.reference, connection: connection) else { return }
        aiAssistant.open(scope)
        showAssistant()
    }

    func analyzeLog(_ session: DesktopLogSession, text: String, selectedLines: [Int]?) {
        guard logs.contains(where: { $0 === session }), session.isInScope,
              let scope = aiScope(for: session.target, connection: session.connection),
              let log = session.aiEvidence(text: text, selectedLines: selectedLines) else { return }
        aiAssistant.open(scope, log: log)
        activeLog = session.id
        showSessions(.logs)
        showAssistant()
    }

    func showAssistant() {
        guard shows(.aiAssistant), !closed else { return }
        closeCommandHistory()
        sessionPaneExpanded = false
        showingAssistant = true
    }

    func analyzeInspectedPod() {
        guard let connection, let row = relationInspection?.row ?? foundInspection?.row ?? xrayRow ?? selectedRow else { return }
        analyzePod(row, connection: connection)
    }

    var canAnalyzeInspectedPod: Bool {
        guard let connection, let row = relationInspection?.row ?? foundInspection?.row ?? xrayRow ?? selectedRow else { return false }
        return canAnalyzePod(row, connection: connection)
    }

    func canRevealAIScope(_ scope: AIPodScope) -> Bool {
        !aiAssistant.expired && aiAssistant.scope == scope && aiScope(for: scope.pod, connection: scope.connection) == scope
    }

    func revealAIPod(_ scope: AIPodScope, tab: DesktopInspectorTab) async -> Bool {
        guard canRevealAIScope(scope), tab == .overview || tab == .events else { return false }
        let requestGeneration = connectionGeneration
        guard let row = try? await DesktopResourceReader.row(scope.pod, in: scope.connection),
              !Task.isCancelled, requestGeneration == connectionGeneration, canRevealAIScope(scope) else { return false }
        if inspectedResource != scope.pod {
            guard inspectFoundResource(row, in: scope.connection, workspaceNamespace: scope.workspaceNamespace) else { return false }
        }
        inspectorTab = tab
        showResourceInspector()
        return true
    }

    @discardableResult
    func revealAILog(_ log: AILogEvidence, scope: AIPodScope) -> Bool {
        guard canRevealAIScope(scope), let session = logs.first(where: {
            $0.id == log.sessionID && $0.connection == scope.connection && $0.target == scope.pod
                && $0.isInScope && $0.container == log.container && $0.previous == log.previous
        }), let anchor = log.anchor, session.reveal(anchor) else { return false }
        closeCommandHistory()
        sessionPaneExpanded = false
        activeLog = session.id
        showSessions(.logs)
        return true
    }

    func toggleSessions() {
        if sessionsVisible {
            hideSessions()
        } else {
            sessionsVisible = true
        }
    }

    func hideSessions() {
        sessionsVisible = false
        sessionPaneExpanded = false
        forwardDetailID = nil
        dismissSessionIssue()
    }

    func sessionLaunchIssue(for target: MaintenanceTarget? = nil) -> String? {
        if readOnly { return ConfigurationFailure.readOnly.localizedDescription }
        guard !closed, let connection else { return studioText("请先选择 Kubernetes Context。") }
        guard let target else { return nil }
        if target.connection != connection || (namespace != .all && namespace != .named(target.resource.namespace)) {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    func selectedSessionTarget(for launch: DesktopSessionLaunch) -> DesktopResourceRow? {
        guard hasResourceBrowser,
              filledRequest == request, let row = selectedRow, launch.supports(row) else { return nil }
        return row
    }

    @discardableResult
    func presentSession(_ launch: DesktopSessionLaunch, for row: DesktopResourceRow,
                        connection: DesktopConnection, namespace: DesktopNamespace) -> Bool {
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard namespace == self.namespace, sessionLaunchIssue(for: target) == nil, launch.supports(row) else { return false }
        switch launch {
        case .forward:
            maintenanceRequest = .init(action: .forward, target: target, workspaceNamespace: namespace)
        case .container(let operation):
            setContainerRequest(operation, target: target, pod: row.pod)
        }
        return true
    }

    func presentContainer(_ action: DesktopContainerOperation, for row: DesktopResourceRow, container: String? = nil) {
        guard let connection, filledRequest == request, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard sessionLaunchIssue(for: target) == nil else { return }
        setContainerRequest(action, target: target, pod: row.pod, container: container)
    }

    private func setContainerRequest(_ action: DesktopContainerOperation, target: MaintenanceTarget,
                                     pod: PodResult?, container: String? = nil) {
        guard let pod, let first = pod.containers.first else { return }
        let names = pod.containers.map(\.name)
        let running = pod.containers.filter(\.isRunning)
        let selected = container ?? running.first(where: { $0.name == pod.defaultContainer })?.name
            ?? running.first?.name ?? pod.defaultContainer ?? first.name
        guard names.contains(selected) else { return }
        containerRequest = .init(action: action, target: target, namespace: namespace,
                                 containers: names, initialContainer: selected)
    }

    func retryContainerSession(_ session: DesktopContainerSession) {
        let request = session.request
        guard session.failed, sessionLaunchIssue(for: request.target) == nil else { return }
        containerRequest = .init(action: request.action, target: request.target, namespace: namespace,
                                 containers: request.containers, initialContainer: session.container)
    }

    func retryForwardSession(_ session: ForwardSession) {
        guard session.state.failed, sessionLaunchIssue(for: session.target) == nil else { return }
        maintenanceRequest = .init(action: .forward, target: session.target,
                                   input: .forward(local: session.ports.local.map(String.init) ?? "", remote: session.ports.remote),
                                   workspaceNamespace: namespace)
    }

    func addContainerSession(_ session: DesktopContainerSession) {
        containerSessions.append(session)
        activeContainerSession = session.id
        showSessions(.terminal)
    }

    func removeContainerSession(_ session: DesktopContainerSession) {
        session.stop()
        containerSessions.removeAll { $0.id == session.id }
        if activeContainerSession == session.id { activeContainerSession = containerSessions.last?.id }
    }

    func presentConfiguration(_ row: DesktopResourceRow, startsInYAML: Bool = false) {
        presentConfiguration(row, action: .editResource(startsInYAML: startsInYAML))
    }

    func presentConfiguration(_ row: DesktopResourceRow, action: DesktopConfigurationEdit.Action) {
        guard !readOnly, let connection, filledRequest == request, row.reference.uid != nil,
              row.reference.kind.configurationKind != nil, Self.validNamespace(row.namespace),
              namespace == .all || namespace == .named(row.namespace),
              rows.contains(where: { $0.id == row.id }) else { return }
        configurationEdit = .init(connection: connection, reference: row.reference, workspaceNamespace: namespace,
                                  action: action)
    }

    func presentTLSSecretCreation() {
        guard !closed, !readOnly, let connection, kind == .secrets, hasResourceBrowser else { return }
        configurationEdit = .init(connection: connection, reference: nil, workspaceNamespace: namespace, action: .createTLS)
    }

    func configurationIsCurrent(_ edit: DesktopConfigurationEdit) -> Bool {
        !closed && connection == edit.connection && namespace == edit.workspaceNamespace
            && kind == (edit.reference?.kind ?? .secrets) && configurationEdit?.id == edit.id
    }

    func completeConfiguration(_ edit: DesktopConfigurationEdit, reference: DesktopResourceReference, key: ConfigurationKey?) {
        guard configurationIsCurrent(edit) else { return }
        configurationEdit = nil
        if edit.reference == nil { navigate(to: reference, awaitingRefresh: true) }
        if let key {
            inspectorTab = .data
            configurationFocus = .init(connection: edit.connection, reference: reference, key: key)
        }
        let target = MaintenanceTarget(connection: edit.connection, resource: reference)
        maintenance.record(studioText(edit.reference == nil ? "新建 TLS Secret" : "编辑配置"), target: target,
                           detail: studioText("已保存"), failed: false)
        maintenance.workloadChanged.send(target)
    }

    func takeConfigurationFocus(for reference: DesktopResourceReference, in connection: DesktopConnection) -> ConfigurationKey? {
        guard let focus = configurationFocus, reference == focus.reference, connection == focus.connection else { return nil }
        configurationFocus = nil
        return focus.key
    }

    func matches(_ target: DesktopConnection, workbench: WorkbenchModel) -> Bool {
        !closed && connection == target && workbench.contexts.contains(target.context)
            && workbench.connection(for: target.context) == target
    }

    func setBatchMode(_ enabled: Bool) {
        if enabled && !readOnly && !batchMode { dismissFoundResource() }
        batchMode = enabled && !readOnly
        if !batchMode { clearBatchMarks() }
    }

    func mark(_ row: DesktopResourceRow, enabled: Bool) {
        guard batchMode, !readOnly, filledRequest == request, row.reference.uid != nil else { return }
        batchAnchor = row.id
        if enabled { batchMarks.insert(row.id) } else { batchMarks.remove(row.id) }
    }

    func clearBatchMarks() {
        batchAnchor = nil
        if !batchMarks.isEmpty { batchMarks.removeAll() }
    }

    func markVisibleBatchRows() {
        guard batchMode, !readOnly, filledRequest == request else { return }
        batchMarks.formUnion(visibleRows.filter { $0.reference.uid != nil }.map(\.id))
    }

    func markBatchSelection(throughRange: Bool) -> Bool {
        guard batchMode, !readOnly, filledRequest == request, let selection else { return false }
        let visible = visibleRows
        guard let index = visible.firstIndex(where: { $0.id == selection }), visible[index].reference.uid != nil else { return false }
        if throughRange, let anchor = visible.firstIndex(where: { $0.id == batchAnchor }) {
            batchMarks.formUnion(visible[min(anchor, index)...max(anchor, index)].filter { $0.reference.uid != nil }.map(\.id))
        } else {
            mark(visible[index], enabled: throughRange || !batchMarks.contains(selection))
        }
        return true
    }

    var batchSelection: BatchResourceSelection {
        .init(marks: batchMarks, visibleRows: isBatchPage || kind.hasReplicaWorkbench ? visibleRows : filteredRows)
    }

    func presentBatch(_ action: BatchAction) {
        guard batchMode, !readOnly, let connection, filledRequest == request else { return }
        // Keep the target list fixed so changes in the live table cannot add unreviewed resources.
        let targets = batchSelection.targets(for: action, in: rows)
        guard !targets.isEmpty else { return }
        batchRequest = .init(action: action, connection: connection, namespace: namespace, resources: targets)
    }

    func presentNodeMaintenance(_ action: NodeMaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, filledRequest == request,
              row.reference.kind == .nodes, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        nodeMaintenance = .init(action: action, target: .init(connection: connection, resource: row.reference))
    }

    func presentResourceMutation(_ action: ResourceMutation, for row: DesktopResourceRow) {
        guard !readOnly, let connection, filledRequest == request, row.reference.uid != nil,
              action.applies(to: row), rows.contains(where: { $0.reference == row.reference }),
              row.reference.kind.clusterScoped || namespace == .all || namespace == .named(row.namespace) else { return }
        resourceMutation = .init(action: action, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace)
    }

    func isCurrent(_ mutation: ResourceMutationRequest) -> Bool {
        !closed && resourceMutation?.id == mutation.id && connection == mutation.target.connection
            && (mutation.target.resource.kind.clusterScoped || namespace == mutation.workspaceNamespace)
    }

    func presentMaintenance(_ action: MaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, filledRequest == request, row.reference.uid != nil,
              action.supports(row.reference.kind), rows.contains(where: { $0.id == row.id }) else { return }
        maintenanceRequest = MaintenanceRequest(action: action, target: .init(connection: connection, resource: row.reference),
                                                workspaceNamespace: namespace)
    }

    func presentForwardPreset(_ preset: DesktopForwardPreset, workbench: WorkbenchModel) async throws {
        guard let connection, preset.scope == DesktopContextKey(connection),
              !workbench.isReadOnly(connection), matches(connection, workbench: workbench),
              namespace == .all || namespace == .named(preset.namespace),
              let kind = DesktopResourceKind(rawValue: preset.kind), MaintenanceAction.forward.supports(kind) else {
            throw ResourceMutationFailure.changedScope
        }
        let originalNamespace = namespace
        let reference = DesktopResourceReference(kind: kind, name: preset.resource, namespace: preset.namespace, uid: nil)
        do {
            let row = try await DesktopResourceReader.row(reference, in: connection)
            guard !Task.isCancelled, matches(connection, workbench: workbench), namespace == originalNamespace,
                  !workbench.isReadOnly(connection), row.reference.uid != nil else {
                throw ResourceMutationFailure.changedScope
            }
            maintenanceRequest = .init(action: .forward, target: .init(connection: connection, resource: row.reference),
                                       input: .forward(local: preset.local, remote: preset.remote), workspaceNamespace: originalNamespace)
        } catch {
            if !Task.isCancelled {
                maintenance.record(MaintenanceAction.forward.title, target: .init(connection: connection, resource: reference),
                                   detail: error.localizedDescription, failed: true)
            }
            throw error
        }
    }

    func presentTerminal(_ preset: CommandPreset, for row: DesktopResourceRow) {
        guard !readOnly, let connection, filledRequest == request, let kind = row.reference.kind.presetKind,
              rows.contains(where: { $0.id == row.id }) else { return }
        terminalAction = DesktopTerminalAction(preset: preset, connection: connection,
                                               namespace: row.namespace, resource: .init(kind: kind, name: row.reference.name),
                                               containers: row.pod?.containers.map(\.name) ?? [])
    }

    func openLocalTerminal() {
        guard !closed else { return }
        showSessions(.localTerminal)
        startLocalTerminal()
    }

    func startLocalTerminal() {
        guard !closed else { return }
        if localTerminal == nil { localTerminal = DesktopLocalTerminalSession() }
        localTerminal?.start(connection: connection, namespace: namespace, readOnly: readOnly)
    }

    private func synchronizeLocalTerminal() {
        localTerminal?.synchronize(connection: connection, namespace: namespace, readOnly: readOnly)
    }

    func navigate(to resource: DesktopResourceReference, remember: Bool = false, awaitingRefresh: Bool = false) {
        guard showsResource(resource.kind) else { return }
        if remember, let request, let selected = selectedRow?.reference {
            history.append(.init(request: request, resource: selected, search: search, searchMode: searchMode, invertSearch: invertSearch,
                                 warningsOnly: warningsOnly, batchStatus: batchStatusFilter, workloadStatus: workloadStatusFilter,
                                 replicaOwnership: kind == .replicasets ? replicaOwnershipFilter : nil,
                                 sortOrder: sortOrder, tab: inspectorTab))
            canNavigateBack = true
        }
        restoringTab = nil
        navigationIssue = nil
        setKind(resource.kind)
        if !resource.namespace.isEmpty, namespace != .named(resource.namespace) {
            setNamespace(.named(resource.namespace), source: .resourceNavigation)
        }
        search = ""
        warningsOnly = false
        batchStatusFilter = nil
        workloadStatusFilters[kind] = nil
        if kind == .replicasets { replicaOwnershipFilter = nil }
        applyLabels("")
        pendingSelection = resource
        inspectSelection()
        selectPending(reportMissing: !awaitingRefresh && filledRequest == request)
    }

    func navigateBack() {
        guard let step = history.popLast(), connection == step.request.connection else { return }
        canNavigateBack = !history.isEmpty
        setKind(step.request.kind)
        if namespace != step.request.namespace { setNamespace(step.request.namespace, source: .resourceNavigation) }
        applyLabels(step.request.selector)
        if relatedOwner != step.request.owner {
            relatedOwner = step.request.owner
            clearResult()
        }
        search = step.search
        searchMode = step.searchMode
        invertSearch = step.invertSearch
        warningsOnly = step.warningsOnly
        batchStatusFilter = step.batchStatus
        workloadStatusFilters[kind] = step.workloadStatus
        if kind == .replicasets { replicaOwnershipFilter = step.replicaOwnership }
        sortOrder = step.sortOrder
        navigationIssue = nil
        restoringTab = step.tab
        pendingSelection = step.resource
        inspectSelection()
        selectPending(reportMissing: filledRequest == request)
    }

    func discover(for requested: DesktopConnection?) async {
        guard shows(.moreResources), let requested, requested == connection, !closed, !Task.isCancelled else { return }
        let generation = UUID()
        discoveryGeneration = generation
        discovering = true
        defer { if discoveryGeneration == generation { discovering = false } }
        do {
            let catalog = try await DesktopAPIResource.discover(in: requested)
            guard discoveryGeneration == generation, requested == connection, !Task.isCancelled, !closed else { return }
            discovered = catalog.resources
            discoveryIssue = catalog.warning
        } catch is CancellationError {
            return
        } catch {
            guard discoveryGeneration == generation, requested == connection, !closed else { return }
            discoveryIssue = error.localizedDescription
        }
    }

    func openResourceCatalog() {
        if shows(.moreResources) { showingResourceCatalog = true }
    }

    private func clearDiscovery() {
        discoveryGeneration = UUID()
        discovered = []
        discoveryIssue = nil
        discovering = false
    }

    private func resetDiscovery() {
        clearDiscovery()
        navigationIssue = nil
        history = []
        canNavigateBack = false
        restoringTab = nil
        if case .discovered = kind { setKind(.pods) }
        previousKinds = []
    }

    func showPods(for owner: DesktopResourceReference) {
        setKind(.pods)
        if namespace != .named(owner.namespace) { setNamespace(.named(owner.namespace), source: .resourceNavigation) }
        relatedOwner = owner
        clearResult()
    }

    func openXRay(_ row: DesktopResourceRow) {
        guard let connection, filledRequest == request, rows.contains(where: { $0.reference == row.reference }) else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeAuxiliary()
        let request = DesktopXRayRequest(connection: connection, namespace: namespace, root: row.reference)
        xrayRequest = request
        xraySelection = row.reference
        xrayRow = row
        xrayIssue = nil
        showingAssistant = false
        showingInspector = true
        compactInspectorOpen = false
        inspectorTab = .overview
    }

    func inspectXRay(_ resource: DesktopResourceReference, request: DesktopXRayRequest) {
        guard showsResource(resource.kind), xrayRequest == request, connection == request.connection else { return }
        dismissRelationInspection()
        dismissFoundResource()
        if compactResourceLayout { inspectSelection() }
        guard xraySelection != resource else { return }
        xraySelection = resource
        xrayRow = nil
        xrayIssue = nil
        inspectorTab = .overview
    }

    func loadXRaySelection(_ resource: DesktopResourceReference?, request: DesktopXRayRequest?) async {
        guard let resource, let request, xrayRow == nil else { return }
        do {
            let row = try await DesktopResourceReader.row(resource, in: request.connection)
            guard !Task.isCancelled, xrayRequest == request, xraySelection == resource else { return }
            xrayRow = row
        } catch {
            guard !Task.isCancelled, xrayRequest == request, xraySelection == resource else { return }
            xrayIssue = error.localizedDescription
        }
    }

    func closeXRay() {
        guard xrayRequest != nil else { return }
        dismissRelationInspection()
        xrayRequest = nil
        xraySelection = nil
        xrayRow = nil
        xrayIssue = nil
        compactInspectorOpen = false
    }

    func openRBACSubjects(_ subject: DesktopRBACSubject? = nil, checkResource: DesktopResourceReference? = nil) {
        guard shows(.rbac), let connection else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeAuxiliary()
        showingPulse = false
        rbacSubjectRequest = .init(connection: connection, namespace: namespace, selected: subject, checkResource: checkResource)
    }

    func closeRBACSubjects() {
        if rbacSubjectRequest != nil { rbacSubjectRequest = nil }
    }

    func openPulse() {
        guard shows(.tools) else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeRBACSubjects()
        closeAuxiliary()
        showingPulse = true
    }

    func openAuxiliary(_ page: DesktopAuxiliaryPage) {
        guard shows(.tools) else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeRBACSubjects()
        showingPulse = false
        auxiliaryRevision = UUID()
        auxiliaryPage = page
    }

    func closeAuxiliary() {
        if auxiliaryPage != nil { auxiliaryPage = nil }
    }

    func toggleCommandHistory() {
        showingCommandHistory.toggle()
    }

    func closeCommandHistory() {
        if showingCommandHistory { showingCommandHistory = false }
    }

    func presentSnapshot(_ row: DesktopResourceRow) {
        guard shows(.tools), showsResource(row.reference.kind), let connection, row.reference.uid != nil, filledRequest == request,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        snapshotRequest = .init(connection: connection, namespace: namespace, resource: row.reference)
    }

    func clearRelatedOwner() {
        relatedOwner = nil
        clearResult()
    }

    func loadNamespaces(for requested: DesktopConnection?) async {
        guard let requested, requested == connection, !closed else { return }
        let generation = connectionGeneration
        do {
            let values = try await DesktopResourceReader.namespaces(in: requested)
            guard generation == connectionGeneration, !Task.isCancelled, !closed else { return }
            namespaces = values
            namespaceError = nil
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled, !closed else { return }
            namespaceError = error.localizedDescription
        }
    }

    func load(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision) else { return }
        stopWatch()
        watching = false
        loading = true
        defer { if current(request, revision: revision) { loading = false } }
        if request.includesBatchResources {
            await loadBatchResources(request, revision: revision)
            return
        }
        do {
            let result = try await Self.fetch(request)
            guard current(request, revision: revision) else { return }
            apply(result, request: request)
        } catch {
            guard current(request, revision: revision) else { return }
            if filledRequest != request { rows = [] }
            listError = error.localizedDescription
        }
    }

    private func loadBatchResources(_ request: DesktopListRequest, revision: Int) async {
        async let planList = Self.readBatchResources(.cronjobs, request: request)
        async let jobList = Self.readBatchResources(.jobs, request: request)
        let (plans, jobs) = await (planList, jobList)
        guard current(request, revision: revision) else { return }
        let issue = [plans.issue, jobs.issue].compactMap { $0 }.joined(separator: "\n")
        loadedBatchKinds.removeAll()
        if plans.issue == nil { loadedBatchKinds.insert(.cronjobs) }
        if jobs.issue == nil { loadedBatchKinds.insert(.jobs) }
        if loadedBatchKinds.isEmpty {
            listError = issue
            return
        }
        let firstLoad = filledRequest != request
        let result = plans.rows + jobs.rows
        apply(result, request: request, issue: issue.isEmpty ? nil : issue)
        if firstLoad, batchExpandedPlans.isEmpty,
           let plan = batchOutline.plans.first(where: { !$0.runs.isEmpty }) {
            batchExpandedPlans.insert(plan.id)
        }
        if !batchMode, pendingSelection == nil {
            if let row = selectedRow, filterHidesBatchRow(row) {
                selectBatchRow(firstBatchMatch?.id)
            } else if selection == nil {
                selectBatchRow(firstBatchMatch?.id)
            }
        }
    }

    private nonisolated static func readBatchResources(_ kind: DesktopResourceKind, request: DesktopListRequest) async
        -> (rows: [DesktopResourceRow], issue: String?) {
        do {
            return (try await DesktopResourceReader.list(kind, in: request.connection, namespace: request.namespace,
                                                         selector: request.selector), nil)
        } catch {
            return ([], kind.title + " · " + error.localizedDescription)
        }
    }

    func loadMetrics(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        do {
            let values = try await DesktopPodMetric.list(in: request.connection, namespace: request.namespace)
            guard current(request, revision: revision) else { return }
            podMetrics = values
            metricsIssue = nil
        } catch {
            guard current(request, revision: revision) else { return }
            podMetrics = [:]
            metricsIssue = error.localizedDescription
        }
    }

    func loadPodDeploymentOwners(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        // Listing can be denied independently of Pods. Direct controller references still support grouping.
        let replicas = try? await DesktopResourceReader.list(.replicasets, in: request.connection, namespace: request.namespace)
        guard current(request, revision: revision) else { return }
        let owners = DesktopPodGroup.deploymentOwners(replicas ?? [])
        if podDeploymentOwners != owners { podDeploymentOwners = owners }
    }

    func loadWorkloadRelations(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind.hasReplicaWorkbench else { return }
        let counterpart: DesktopResourceKind = request.kind == .deployments ? .replicasets : .deployments
        do {
            let inventory = try await DesktopResourceReader.list(counterpart, in: request.connection, namespace: request.namespace)
            guard current(request, revision: revision) else { return }
            if request.kind == .deployments {
                var grouped: [DesktopResourceReference: [DesktopResourceRow]] = [:]
                for replica in inventory {
                    guard let owner = replica.deploymentController, owner.uid?.isEmpty == false,
                          owner.namespace == replica.namespace else { continue }
                    grouped[owner, default: []].append(replica)
                }
                replicasByDeployment = grouped
            } else {
                visibleDeploymentReferences = Set(inventory.map(\.reference).filter { $0.uid?.isEmpty == false })
                hasCheckedReplicaOwnership = true
                reconcileWorkloadSelection()
            }
            workloadRelationsIssue = nil
        } catch {
            guard current(request, revision: revision) else { return }
            if request.kind == .replicasets {
                visibleDeploymentReferences.removeAll()
                hasCheckedReplicaOwnership = true
                reconcileWorkloadSelection()
            }
            workloadRelationsIssue = error.localizedDescription
        }
    }

    func metrics(for row: DesktopResourceRow) -> DesktopPodMetric? {
        guard let metric = podMetrics[row.namespace + "/" + row.reference.name], metric.applies(to: row) else { return nil }
        return metric
    }

    func watch(_ source: DesktopWatchSource, revision: Int) async -> Bool {
        let request = source.request
        guard current(request, revision: revision), autoRefresh else { return false }
        stopWatch()
        loading = true
        defer {
            if current(request, revision: revision) {
                loading = false
                watching = false
            }
        }
        do {
            let snapshot = try await source.snapshot()
            guard current(request, revision: revision), autoRefresh else { return false }
            apply(snapshot.rows, request: request)
            loading = false
            let subscription = try source.subscribe(version: snapshot.version)
            watchSubscription = subscription
            defer {
                subscription.stop()
                if watchSubscription === subscription { watchSubscription = nil }
            }
            watching = true
            for try await line in subscription.events {
                guard current(request, revision: revision), autoRefresh else { return false }
                if watchIssue != nil { watchIssue = nil }
                switch try source.event(line) {
                case .upsert(let row):
                    var result = rows
                    if let index = result.firstIndex(where: { $0.namespace == row.namespace && $0.name == row.name }) {
                        result[index] = row
                    } else { result.append(row) }
                    apply(result, request: request)
                case .delete(let row):
                    apply(rows.filter { $0.id != row.id }, request: request)
                case .bookmark: break
                }
            }
            return current(request, revision: revision)
        } catch {
            guard current(request, revision: revision) else { return false }
            watchIssue = error.localizedDescription
            let error = error.localizedDescription.lowercased()
            return error.contains("expired") || error.contains("too old resource version")
        }
    }

    private func apply(_ result: [DesktopResourceRow], request: DesktopListRequest, issue: String? = nil) {
        let firstLoad = filledRequest != request
        let hadSelection = selection != nil
        rows = result
        if !batchMarks.isEmpty { batchMarks.formIntersection(result.map(\.id)) }
        filledRequest = request
        listError = issue
        updatedAt = Date()
        if let selection, !result.contains(where: { $0.id == selection }) { self.selection = nil }
        if pendingSelection != nil {
            selectPending(reportMissing: true, refreshedBatch: request.includesBatchResources)
        } else if kind.hasReplicaWorkbench, firstLoad || hadSelection || workloadStatusFilter != nil
            || (kind == .replicasets && replicaOwnershipFilter != nil) {
            reconcileWorkloadSelection()
        }
    }

    func canOpenLog(_ row: DesktopResourceRow) -> Bool {
        guard !closed, let connection, row.reference.kind == .pods, row.pod != nil else { return false }
        if filledRequest == request, rows.contains(where: { $0.reference == row.reference }) { return true }
        guard namespace == .all || namespace == .named(row.namespace) else { return false }
        return (relationInspection?.connection == connection && relationInspection?.row?.reference == row.reference)
            || (row.reference.uid != nil && canLocateFoundResource(row, in: connection))
    }

    func openLog(_ row: DesktopResourceRow, container: String? = nil, previous: Bool = false, range: PodLogRange? = nil) {
        guard let connection, let pod = row.pod, canOpenLog(row) else { return }
        let session: DesktopLogSession
        if let existing = logs.first(where: { $0.connection == connection && $0.target == row.reference }) {
            session = existing
            session.change(container: container ?? session.container, previous: previous, range: range)
            if !session.running { session.start(keepingOutput: true) }
        } else {
            session = DesktopLogSession(connection: connection, target: row.reference,
                                        containers: pod.containers.map(\.name), container: container, previous: previous, range: range ?? .tail)
            logs.append(session)
            session.start()
        }
        activeLog = session.id
        showSessions(.logs)
    }

    func openMenuLog(_ item: MenuDesktopLogSelection) {
        guard let connection, item.target.kind == .pod, connection == item.scope.connection,
              namespace == .named(item.scope.namespace) else { return }
        navigate(to: .init(kind: .pods, name: item.target.name, namespace: item.scope.namespace, uid: nil))
        pendingMenuLog = (item, connection)
        openPendingMenuLog()
    }

    func closeLog(_ session: DesktopLogSession) {
        session.stop()
        logs.removeAll { $0.id == session.id }
        if activeLog == session.id { activeLog = logs.last?.id }
    }

    func close() {
        closed = true
        aiAssistant.close()
        clearRelationInspection()
        localTerminal?.stop()
        localTerminal = nil
        betaUpdates?.cancel()
        stopWatch()
        connection = nil
        logs.forEach { $0.stop() }
        containerSessions.forEach { $0.stop() }
    }

    private func clearResult(preservingPage: Bool = false) {
        clearRelationInspection()
        dismissFoundResource()
        stopWatch()
        if !preservingPage {
            if auxiliaryPage != nil { auxiliaryRevision = UUID() }
            closeRBACSubjects()
        }
        closeXRay()
        updateLogScopes()
        clearBatchMarks()
        batchExpandedPlans.removeAll()
        batchCollapsedMatches.removeAll()
        loadedBatchKinds.removeAll()
        rows = []
        filledRequest = nil
        listError = nil
        updatedAt = nil
        watching = false
        watchIssue = nil
        podMetrics = [:]
        podDeploymentOwners = [:]
        replicasByDeployment = [:]
        visibleDeploymentReferences = []
        workloadRelationsIssue = nil
        hasCheckedReplicaOwnership = false
        metricsIssue = nil
        loading = false
        selection = nil
    }

    private func updateLogScopes() {
        for log in logs {
            log.setInScope(connection == log.connection && (namespace == .all || namespace == .named(log.target.namespace)))
        }
        for session in containerSessions where connection != session.request.target.connection || namespace != session.request.namespace {
            session.stop(studioText("环境已切换，终端会话已停止"))
        }
    }

    private func stopWatch() {
        watchSubscription?.stop()
        watchSubscription = nil
    }

    private func current(_ pending: DesktopListRequest, revision: Int) -> Bool {
        // Recheck after an await so a prior scope or refresh cannot publish over the current list.
        !closed && !Task.isCancelled && request == pending && self.revision == revision
    }

    private func selectPending(reportMissing: Bool, refreshedBatch: Bool = false) {
        guard let pendingSelection else { return }
        guard let row = rows.first(where: { row in
            row.reference.kind == pendingSelection.kind && row.reference.name == pendingSelection.name
                && row.namespace == pendingSelection.namespace
                && (pendingSelection.uid == nil || row.reference.uid == pendingSelection.uid)
        }) else {
            if reportMissing, !isBatchPage || loadedBatchKinds.contains(pendingSelection.kind) {
                navigationIssue = studioText("关联资源不存在、已被替换或当前不可见。")
                if refreshedBatch {
                    self.pendingSelection = nil
                    restoringTab = nil
                }
            }
            return
        }
        if isBatchPage { revealBatchOwner(of: row) }
        selection = row.id
        if let restoringTab { inspectorTab = restoringTab }
        restoringTab = nil
        navigationIssue = nil
        self.pendingSelection = nil
        openPendingMenuLog()
    }

    private func openPendingMenuLog() {
        guard let pending = pendingMenuLog, connection == pending.connection, let row = selectedRow,
              row.reference.name == pending.item.target.name, row.namespace == pending.item.scope.namespace else { return }
        let item = pending.item
        pendingMenuLog = nil
        let container = item.container.isEmpty ? row.pod?.defaultContainer : item.container
        openLog(row, container: container, previous: item.previous, range: item.range)
    }

    private nonisolated static func fetch(_ request: DesktopListRequest) async throws -> [DesktopResourceRow] {
        async let all = DesktopResourceReader.list(request.kind, in: request.connection,
                                                   namespace: request.namespace, selector: request.selector)
        guard let owner = request.owner, let ownerUID = owner.uid else { return try await all }
        let owners: Set<String>
        if owner.kind == .deployments {
            let replicas = try await DesktopResourceReader.list(.replicasets, in: request.connection,
                                                                  namespace: request.namespace)
            owners = Set(replicas.filter { $0.owner?.uid == ownerUID }.compactMap { $0.reference.uid })
        } else {
            owners = [ownerUID]
        }
        return try await all.filter { $0.owner?.uid.map(owners.contains) == true }
    }
}
