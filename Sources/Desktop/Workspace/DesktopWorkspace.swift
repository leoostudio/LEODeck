import Combine
import Foundation
import Observation
import SwiftUI

@MainActor
final class DesktopWorkspace: ObservableObject {
    weak var healthFeed: HealthFeed?
    var healthCacheCutoff = ContinuousClock.Instant.now
    let dialogs = DesktopDialogs()
    @Published var panes = DesktopPaneState()
    let maintenance: MaintenanceSessions
    let aiAssistant: DesktopAIAssistant
    let aiFocus = DesktopAIFocus()
    final class AssistantKey {
        enum Command { case recall, back, search, focus, evidence }
        let command: Command
        var handled = false
        init(_ command: Command) { self.command = command }
    }
    let assistantKeys = PassthroughSubject<AssistantKey, Never>()
    let autoInspection = AIAutoInspection()
    @Published var crashLoop: CrashLoopCase?
    @Published var showingCrashLoop = false
    @Published private(set) var betaFeatures: Set<DesktopBetaFeature>
    @Published private(set) var connection: DesktopConnection?
    @Published private(set) var contextName: String?
    @Published private(set) var namespace: DesktopNamespace = .named("default")
    @Published private(set) var namespaceSource: NamespaceSource?
    @Published private(set) var kind: DesktopResourceKind = .pods
    @Published private(set) var configuredNamespaces: [String] = []
    @Published private(set) var namespaceGrouping = DesktopNamespaceGrouping()
    @Published private(set) var activeNamespaceGroup: DesktopNamespaceGroup?
    @Published private(set) var rows: [DesktopResourceRow] = [] {
        didSet {
            selectedIndex = nil
            listPresentation = nil
            cachedBatch = nil
        }
    }
    @Published private(set) var batchArchiveVisible = false
    @Published private(set) var batchArchiveSelection: UUID?
    @Published var batchArchiveSearch = ""
    @Published var batchStatusFilters: Set<DesktopBatchStatus> = []
    @Published var workloadStatusesByKind: [DesktopResourceKind: Set<DesktopWorkloadStatus>] = [:]
    @Published var replicaOwnershipFilter: DesktopReplicaOwnership?
    @Published var expandedDeployments: Set<DesktopResourceReference> = []
    @Published var workloadRelationsIssue: String?
    @Published var hasCheckedReplicaOwnership = false
    @Published var replicasByDeployment: [DesktopResourceReference: [DesktopResourceRow]] = [:]
    @Published var visibleDeploymentReferences: Set<DesktopResourceReference> = [] {
        didSet { listPresentation = nil }
    }
    @Published var batchExpandedPlans: Set<DesktopResourceRow.ID> = []
    @Published var batchCollapsedMatches: Set<DesktopResourceRow.ID> = []
    @Published var listError: String?
    @Published private(set) var updatedAt: Date?
    @Published var clusterSupplement: DesktopClusterSupplement?
    // Only the visible, authorized inspector's supplemental read may feed the quota preview.
    struct ScopedQuotas {
        let source: DesktopResourceReference
        let revision: Int
        let access: DesktopInventoryAccess.Stamp
        let rows: [DesktopResourceQuota]
    }
    @Published var scopedQuotas: ScopedQuotas?
    @Published var clusterListHasMatches: Bool?
    @Published var watching = false
    @Published var watchSubscriptions = 0
    @Published var watchLastSuccess: Date?
    @Published var watchIssue: String?
    @Published var watchFailureSince: ContinuousClock.Instant?
    @Published private(set) var inventoryAccess = DesktopInventoryAccess() {
        didSet { listPresentation = nil }
    }
    @Published var podMetrics: [String: DesktopPodMetric] = [:] {
        didSet {
            guard sortOrder.contains(where: \.usesMetrics) else { return }
            listPresentation = nil
        }
    }
    @Published var pvcInventory: PVCInventoryState? {
        didSet { listPresentation = nil }
    }
    @Published var pvcFilter: DesktopPVCFilter?
    @Published var pvcSort = DesktopPVCSort.attention
    @Published var serviceEndpointReadiness: [DesktopResourceReference: ServiceEndpointCount] = [:] {
        didSet { listPresentation = nil }
    }
    @Published var serviceTypeFilter: DesktopServiceDetails.Kind? {
        didSet { if oldValue != serviceTypeFilter { reconcileFilteredSelection() } }
    }
    @Published var podReplicaSets: [DesktopResourceReference: DesktopPodGroup.ReplicaSetInfo] = [:] {
        didSet {
            listPresentation?.sections = nil
            listPresentation?.podSuggestion = nil
        }
    }
    @Published var metricsIssue: String?
    @Published var loading = false
    @Published var logs: [DesktopLogSession] = []
    let groupWindowNumber: Int?
    @Published var labelSelector = ""
    @Published var relatedOwner: DesktopResourceReference?
    @Published var relatedPodTarget: DesktopResourceReference?
    @Published private(set) var revision = 0
    @Published private(set) var listScopeGeneration = UUID()
    @Published private(set) var refreshIntervals = DesktopRefreshIntervals()
    @Published var navigationIssue: String?
    @Published var canNavigateBack = false
    @Published var showingPulse: Bool
    @Published var pulseHomeRevision = 0
    @Published var changingContext = false
    @Published var showingCommandHistory = false
    var commandHistoryFilter: CommandHistory.Filter?
    @Published var auxiliaryPage: DesktopAuxiliaryPage?
    @Published var auxiliaryRevision = UUID()
    @Published var xrayRequest: DesktopXRayRequest?
    @Published var xraySelection: DesktopResourceReference?
    @Published var xrayRow: DesktopResourceRow?
    var xrayRowRevision: Int?
    var xrayPinnedTarget: DesktopResourceReference?
    @Published var xrayIssue: String?
    @Published var rbacSubjectRequest: DesktopRBACSubjectRequest?
    @Published var foundInspection: DesktopResourceInspection? {
        didSet { if oldValue?.id != foundInspection?.id { aiFocus.leaveDetail() } }
    }
    @Published var relationInspection: DesktopResourceInspection? {
        didSet { if oldValue?.id != relationInspection?.id { aiFocus.leaveDetail() } }
    }
    @Published var catalogInspection: DesktopCatalogInspection?
    @Published var catalogGuide: DesktopCatalogGuideState?
    @Published var catalogInspectorVisibilityOverride: Bool?
    @Published private(set) var readOnly = false
    @Published var windowMinimized = false
    var activeListRequest: DesktopListRequest? {
        guard !windowMinimized, hasResourceBrowser, !isShowingBatchArchive else { return nil }
        return request
    }
    @Published var autoRefresh = true
    @Published var search = "" {
        didSet { if oldValue != search { reconcileFilteredSelection() } }
    }
    @Published var searchMode = DesktopSearchMode.contains {
        didSet { if oldValue != searchMode { reconcileFilteredSelection() } }
    }
    @Published var invertSearch = false {
        didSet { if oldValue != invertSearch { reconcileFilteredSelection() } }
    }
    @Published var warningsOnly = false {
        didSet {
            if oldValue != warningsOnly {
                if kind == .pods, selection != nil { podListIdentity = UUID() }
                reconcileFilteredSelection()
            }
        }
    }
    @Published var podStatusFilters: Set<DesktopPodState> = [] {
        didSet { if oldValue != podStatusFilters { reconcileFilteredSelection() } }
    }
    // SwiftUI's macOS List can re-enter the NSTableView delegate when a selected
    // Pod is removed in the same pass that clears selection. Rebuild only then.
    var podListIdentity = UUID()
    @Published var groupPodsByWorkload = true {
        didSet { listPresentation?.podSuggestion = nil }
    }
    @Published var sortOrder: [DesktopTableSort] = [.init()]
    @Published var selection: DesktopResourceRow.ID? {
        didSet {
            if oldValue != selection {
                scopedQuotas = nil
                aiFocus.leaveDetail()
            }
            if oldValue != selection, foundInspection == nil, xrayRequest == nil {
                // The batch page selects a fallback row after reporting a replaced Job.
                if !isBatchPage, selection != nil, navigationIssue != nil { navigationIssue = nil }
                let resetsTab = [.pods, .persistentvolumeclaims, .services].contains(kind) || kind.hasReplicaWorkbench
                    || kind.hasClusterWorkbench
                    || oldValue == nil || selection == nil
                if isShowingCustomResources {
                    if resetsTab { inspectorTabBeforeCatalog = .overview }
                    workloadInspectorBeforeCatalog = nil
                } else {
                    dismissRelationInspection()
                    if resetsTab { inspectorTab = .overview }
                }
            }
            if selection == nil, foundInspection == nil, xrayRequest == nil { panes.compactInspectorOpen = false }
        }
    }
    @Published var inspectorTab = DesktopInspectorTab.overview {
        didSet {
            guard oldValue != inspectorTab else { return }
            aiFocus.log = nil
            // Inline inspectors translate a jump back to .overview after scrolling.
            if inspectorTab != .overview {
                aiFocus.section = nil
                aiFocus.raw = nil
            }
        }
    }
    @Published var activeLog: DesktopLogSession.ID? {
        didSet { if oldValue != activeLog { aiFocus.log = activeLog } }
    }
    var showsSidebarLabels: Bool { panes.sidebarHasRoom && panes.prefersSidebarLabels }
    @Published var resourceFinder: DesktopResourceFinderRequest?
    @Published var findRequest = 0
    @Published var logFindRequest = 0
    @Published var activityFindRequest = 0
    @Published var commandHistoryFindRequest = 0
    @Published var batchMode = false
    @Published var batchMarks: Set<DesktopResourceRow.ID> = []
    var batchAnchor: DesktopResourceRow.ID?
    @Published var batchJobHistoryIssue: String?
    @Published private(set) var batchScheduleFocusRequest = 0
    @Published private(set) var unverifiedCronSchedules: Set<DesktopResourceReference> = []
    @Published private var deniedCronScheduleChanges: Set<DesktopResourceReference> = []
    @Published var localTerminal: DesktopLocalTerminalSession?
    @Published var pendingPodTerminal: DesktopContainerRequest?
    @Published var podTerminalIssue: (request: DesktopContainerRequest, message: String)?
    @Published var containerSessions: [DesktopContainerSession] = []
    @Published var activeContainerSession: UUID?
    @Published var menuBarRouteRevision = 0
    @Published var sessionTab = DesktopSessionTab.logs {
        didSet {
            if oldValue != sessionTab { aiFocus.log = sessionTab == .logs ? activeLog : nil }
            if let sessionIssueDetail, sessionIssueDetail.tab != sessionTab { dismissSessionIssue() }
        }
    }
    @Published var forwardDetailID: ForwardSession.ID?
    @Published var sessionIssueDetail: DesktopSessionIssueTarget?
    @Published var activityDetailRequest: DesktopActivityDetailRequest?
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

    var logSearchFocused = false
    var activitySearchFocused = false
    var resourceSearchActive = false

    var namespaceScope: DesktopContextKey?
    // A group's identity is independent of its current members and of the resolved list request.
    private enum NamespaceChoice {
        case namespace(DesktopNamespace)
        case group(UUID, member: String?)
    }
    private var namespacesByContext: [DesktopContextKey: NamespaceChoice] = [:]
    var filledRequest: DesktopListRequest?
    var displayedRequest: DesktopListRequest?
    let listReads = DesktopResourceReads<DesktopListRequest, DesktopResourceList>()
    let metricReads = DesktopResourceReads<MetricScope, [String: DesktopPodMetric]>()
    // Share only active commands. Raw event messages and details never enter the list cache.
    struct InspectionQuery: Hashable, Sendable {
        let connection: DesktopConnection
        let target: DesktopResourceReference
        let namespace: DesktopNamespace
    }
    let detailReads = DesktopResourceReads<InspectionQuery, DesktopResourceRow>()
    let eventReads = DesktopResourceReads<InspectionQuery, (rows: [DesktopResourceRow], raw: String)>()
    var inspectorCacheObservation = DesktopInspectorCacheObservation()
    var listSnapshots: [DesktopListRequest: ListSnapshot] = [:]
    var sharedLists = DesktopInventoryCache<DesktopListRequest, [DesktopResourceRow]>(
        maxAge: .seconds(60), maxEntries: 24, maxCost: 6_000)
    var sharedMetrics = DesktopInventoryCache<MetricScope, [String: DesktopPodMetric]>(
        maxAge: .seconds(45), maxEntries: 8, maxCost: 2_000)
    var loadedBatchKinds: Set<DesktopResourceKind> = []
    @Published var batchRunInventory: [DesktopResourceReference: DesktopResourceRelations.CronJobRunHistory]?
    var batchValidatedAt: [DesktopResourceKind: ContinuousClock.Instant] = [:]
    var pendingSelection: DesktopResourceReference? {
        didSet { pendingSelectionTab = nil }
    }
    var pendingSelectionTab: DesktopInspectorTab?
    var pendingMenuLog: (item: MenuDesktopLogSelection, connection: DesktopConnection)?
    var podTerminalTask: Task<Void, Never>?
    var closed = false
    var connectionGeneration = UUID()
    var inspectorTabBeforeCatalog: DesktopInspectorTab?
    var workloadInspectorBeforeCatalog: DesktopWorkloadInspectorState?
    var watchSubscription: DesktopWatchSubscription?
    var watchAttempt: UUID?
    var watchBaseline = UUID()
    var watchVersion: String?
    var watchSummaryTime: ContinuousClock.Instant?
    var watchConfirmedAt: ContinuousClock.Instant?
    var watchUnavailableUntil: [DesktopInventoryAccess.Scope: ContinuousClock.Instant] = [:]
    private var pagePositions: [DesktopListRequest: PagePosition] = [:]
    var pendingBatchPosition: PagePosition?
    let inventoryNow: () -> ContinuousClock.Instant
    private var betaUpdates: AnyCancellable?
    var previousKinds: [DesktopResourceKind] = []
    var history: [NavigationDestination] = []
    var restoringNavigation: NavigationStep?
    var relationHistory: [RelationStep] = []
    var activeWorkloadInspector: DesktopWorkloadInspectorState?
    private var workloadPageFilters: [DesktopResourceKind: WorkloadPageFilters] = [:]
    var listPresentation: ListPresentation?
    var cachedSearch: DesktopResourceSearch?

    var cachedBatch: (filters: ListFilters, outline: DesktopBatchOutline)?

    struct ListFilters: Equatable {
        let kind: DesktopResourceKind
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let pods: Set<DesktopPodState>
        let workloads: Set<DesktopWorkloadStatus>
        let batch: Set<DesktopBatchStatus>
        let owner: DesktopReplicaOwnership?
        let serviceType: DesktopServiceDetails.Kind?
        let usesPVC: Bool
        let pvcFilter: DesktopPVCFilter?
        let pvcSort: DesktopPVCSort
        let sortOrder: [DesktopTableSort]
        let language: StudioLanguage
    }

    var listFilters: ListFilters {
        .init(kind: kind, search: search, mode: searchMode, inverted: invertSearch, warningsOnly: warningsOnly,
              pods: podStatusFilters, workloads: workloadStatusFilters, batch: batchStatusFilters,
              owner: replicaOwnershipFilter, serviceType: serviceTypeFilter, usesPVC: usesPVCWorkbench,
              pvcFilter: pvcFilter, pvcSort: pvcSort, sortOrder: sortOrder, language: .preference)
    }

    struct ListPresentation {
        let filters: ListFilters
        var matches: [DesktopResourceRow] = []
        var sorted = false
        var podCounts: [DesktopPodState: Int] = [:]
        var podSuggestion: DesktopAIGuidance.Payload?
        var workloadCounts: [DesktopWorkloadStatus: Int] = [:]
        var sections: [DesktopPodGroup.Section]?
        var pvc: DesktopPVCOverview?
    }

    struct ListSnapshot {
        var rows: [DesktopResourceRow]
        let updatedAt: Date
        var storedAt: ContinuousClock.Instant
        var watchVersion: String?
        var watchRevision: Int?
        var batchValidatedAt: [DesktopResourceKind: ContinuousClock.Instant] = [:]
        var issue: String?
        func isExpired(at now: ContinuousClock.Instant) -> Bool { storedAt.duration(to: now) >= .seconds(60) }
    }

    struct PagePosition {
        var selection: DesktopResourceRow.ID?
        var selectionKind: DesktopResourceKind?
        var scrollOffset: Double?
        var touchedAt = ContinuousClock.now
    }

    struct MetricScope: Hashable, Sendable {
        let connection: DesktopConnection
        let namespace: DesktopNamespace
    }

    private struct WorkloadPageFilters {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let selector: String
        let podStatuses: Set<DesktopPodState>
        let batchStatuses: Set<DesktopBatchStatus>
        let batchPlans: Set<DesktopResourceRow.ID>
        let collapsedBatchMatches: Set<DesktopResourceRow.ID>
    }

    struct RelationStep {
        let source: DesktopResourceReference
        let inspection: DesktopResourceInspection?
        let tab: DesktopInspectorTab
        let filters: RelationFilters?
        let workloadInspector: DesktopWorkloadInspectorState?
        var section: DesktopAIFocus.Section?
        var raw: DesktopInspectorTab?
        var version: String?
    }

    struct RelationFilters {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let podStatuses: Set<DesktopPodState>
    }

    enum NavigationDestination {
        case resource(NavigationStep)
        case pulse
    }

    struct NavigationStep {
        let request: DesktopListRequest
        let namespaceGroupID: UUID?
        let namespaceSource: NamespaceSource?
        let resource: DesktopResourceReference
        let search: String
        let searchMode: DesktopSearchMode
        let invertSearch: Bool
        let warningsOnly: Bool
        let podStatuses: Set<DesktopPodState>
        let batchStatuses: Set<DesktopBatchStatus>
        let workloadStatuses: Set<DesktopWorkloadStatus>
        let serviceType: DesktopServiceDetails.Kind?
        let replicaOwnership: DesktopReplicaOwnership?
        let sortOrder: [DesktopTableSort]
        let tab: DesktopInspectorTab
        let workloadInspector: DesktopWorkloadInspectorState?
        let expandedDeployments: Set<DesktopResourceReference>
        let relationInspection: DesktopResourceInspection?
        let relationHistory: [RelationStep]
    }

    init(maintenance: MaintenanceSessions, betaPreferences: DesktopBetaPreferences, startsOnPulse: Bool = false,
         groupWindowNumber: Int? = nil,
         inventoryNow: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.groupWindowNumber = groupWindowNumber
        self.inventoryNow = inventoryNow
        self.maintenance = maintenance
        showingPulse = startsOnPulse
        betaFeatures = betaPreferences.enabled
        aiAssistant = DesktopAIAssistant(isEnabled: betaPreferences.enabled.contains(.aiAssistant))
        if let width = UserDefaults.standard.object(forKey: DesktopPaneState.assistantWidthKey) as? Double,
           (420...640).contains(width) { panes.preferredAssistantWidth = width }
        aiAssistant.readSummary = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.aiClusterSummary()
        }
        aiAssistant.validSummary = { [weak self] in self?.validAISummary($0) == true }
        aiAssistant.visibleFocus = { [weak self] in self?.aiPageFocus(for: $0) }
        aiAssistant.conversationVisible = { [weak self] in
            guard let self, isAssistantVisible, !windowMinimized else { return false }
            return currentAIHandoff?.previewsPage != true
        }
        aiAssistant.activeInvestigation = { [weak self] in self?.crashLoop }
        aiAssistant.didDiagnose = { [weak self] turn, state, investigation in
            guard let self, let session = self.crashLoop,
                  session === investigation,
                  let check = session.crossCheck(turn, assistant: self.aiAssistant, in: state) else { return }
            session.recordCrossCheck(check, turn: turn)
        }
        aiAssistant.cachedStatus = { [weak self] scope in
            guard let self, !self.changingContext, self.listError == nil, let date = self.updatedAt,
                  !self.resourceListAccessDenied, !self.showingListSnapshot,
                  self.aiScope(for: scope.pod, connection: scope.connection) == scope,
                  let row = self.rows.first(where: { $0.reference == scope.pod }) else { return nil }
            // A drill-down can have newer data for the same UID than the inventory behind it.
            if let inspected = self.inspectedRow, inspected.reference == scope.pod,
               (inspected.resourceVersion != row.resourceVersion || CrashExit(inspected) != CrashExit(row)) { return nil }
            if scope.isPod {
                return try? AIPodSnapshot.pod(row: row, warnings: nil,
                    metric: self.aiAssistant.metricForScope?(scope), capturedAt: date)
            }
            return AIResourceDiagnosis.statusSnapshot(row, capturedAt: date)
        }
        aiAssistant.metricForScope = { [weak self] scope in
            guard let self, self.connection == scope.connection, scope.isPod else { return nil }
            return self.podMetrics[scope.pod.namespace + "/" + scope.pod.name]
        }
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
        updateGroupLogAccess()

        aiAssistant.setEnabled(enabled.contains(.aiAssistant))
        if enabled.contains(.aiAssistant), connection != nil { autoInspection.start(self) }
        else { autoInspection.stop() }
        if disabled.contains(.aiAssistant) { aiFocus.reset(); hideAssistant() }
        if aiAssistant.sessions.contains(where: { session in
            guard session.mode == .resource, let target = session.scope?.pod else { return false }
            return !showsResource(target.kind)
        }) { aiAssistant.expire() }
        if disabled.contains(.tools), !isShowingCustomResources {
            closeAuxiliary()
        }
        if disabled.contains(.rbac) { closeRBACSubjects() }
        if let foundInspection, !showsResource(foundInspection.target.kind) { dismissFoundResource() }
        if let request = dialogs.snapshotRequest, !shows(.tools) || !showsResource(request.resource.kind) {
            dialogs.snapshotRequest = nil
        }
        if !disabled.isEmpty {
            history.removeAll {
                if case .resource(let step) = $0 { return !showsResource(step.request.kind) }
                return false
            }
            canNavigateBack = !history.isEmpty
            if let relationInspection, !showsResource(relationInspection.target.kind)
                || relationHistory.contains(where: { !showsResource($0.source.kind) }) {
                dismissRelationInspection()
            }
        }
        if !showsResource(kind) {
            dialogs.nodeMaintenance = nil
            dialogs.podRebuild = nil
            if !dialogs.editorSession.protects(dialogs.resourceMutation?.id) { dialogs.resourceMutation = nil }
            dialogs.batchRequest = nil
            changeKind(previousKinds.last(where: { showsResource($0) }) ?? .pods, preservingPage: true)
        } else if let xraySelection, !showsResource(xraySelection.kind) {
            self.xraySelection = nil
            xrayRow = nil
            xrayIssue = nil
            panes.compactInspectorOpen = false
        }
    }

    var request: DesktopListRequest? {
        connection.map {
            .init(connection: $0, namespace: namespace, kind: kind, selector: labelSelector, owner: relatedOwner,
                  includesBatchResources: isBatchPage)
        }
    }

    var showingListSnapshot: Bool { filledRequest == nil && updatedAt != nil }
    var hasWatchCheckpoint: Bool { watching || watchVersion != nil }
    var shouldShowListLoadingPlaceholder: Bool {
        loading && (updatedAt == nil || showingListSnapshot || (isBatchPage && loadedBatchKinds.count < 2))
    }
    var resourceListAccessDenied: Bool {
        guard let request else { return false }
        return listDependencies(for: request).contains { !inventoryAccess.allows($0) }
    }
    var canClampListScrollOffset: Bool { !isBatchPage || loadedBatchKinds.count == 2 }
    var hasVisibleInventory: Bool { request != nil && displayedRequest == request }

    func watchIsDisconnected() -> Bool {
        watchFailureSince.map { $0.duration(to: inventoryNow()) >= .seconds(5) } ?? false
    }

    func scrollOffset(for request: DesktopListRequest) -> Double? { pagePositions[request]?.scrollOffset }

    func saveScrollOffset(_ offset: Double, for request: DesktopListRequest) {
        guard request.connection == connection, request == displayedRequest, !rows.isEmpty else { return }
        savePagePosition(for: request) { $0.scrollOffset = offset }
    }

    private func savePagePosition(for request: DesktopListRequest, change: (inout PagePosition) -> Void) {
        var position = pagePositions[request] ?? .init()
        change(&position)
        position.touchedAt = .now
        pagePositions[request] = position
        if pagePositions.count > 32, let oldest = pagePositions.min(by: { $0.value.touchedAt < $1.value.touchedAt }) {
            pagePositions[oldest.key] = nil
        }
    }

    var batchArchiveScope: DesktopContextKey? { namespaceScope }

    var isShowingBatchArchive: Bool { batchArchiveVisible && isBatchPage && hasResourceBrowser }

    func openBatchArchive() {
        guard isBatchPage, batchArchiveScope != nil else { return }
        batchArchiveSearch = ""
        batchArchiveVisible = true
        setBatchMode(false)
    }

    func closeBatchArchive() {
        batchArchiveVisible = false
        batchArchiveSelection = nil
        batchArchiveSearch = ""
    }

    func selectBatchArchive(_ id: UUID?) {
        guard isShowingBatchArchive, id != nil || batchArchiveSelection != nil else { return }
        if id != batchArchiveSelection { batchArchiveSelection = id }
        if id != nil { showResourceInspector() }
        else { panes.compactInspectorOpen = false }
    }

    var isBatchPage: Bool { kind == .cronjobs }

    var workloadStatusFilters: Set<DesktopWorkloadStatus> { workloadStatusesByKind[kind] ?? [] }

    var usesWorkloadFilters: Bool { kind == .pods || kind.hasReplicaWorkbench || isBatchPage }

    var resourceTitle: String { kind.navigationTitle }

    private var selectedIndex: Int?

    var selectedRow: DesktopResourceRow? {
        guard let selection else { return nil }
        if let selectedIndex, rows[selectedIndex].id == selection { return rows[selectedIndex] }
        selectedIndex = rows.firstIndex { $0.id == selection }
        return selectedIndex.map { rows[$0] }
    }

    func selectedContext(in workbench: WorkbenchModel) -> KubernetesContext? {
        guard let namespaceScope,
              let context = workbench.contexts.first(where: { $0.name == namespaceScope.context }),
              workbench.contextScope(for: context) == namespaceScope else { return nil }
        return context
    }

    func environmentColor(in workbench: WorkbenchModel) -> DesktopScopeColor? {
        if let activeNamespaceGroup { return activeNamespaceGroup.color }
        if let connection {
            return workbench.preferences.namespaceAppearance(for: namespace.name, in: connection.environmentScope).color
        }
        guard let context = selectedContext(in: workbench) else { return nil }
        return workbench.preferences.contextAppearance(in: workbench.contextScope(for: context)).color
    }

    func synchronize(with workbench: WorkbenchModel) {
        guard !closed else { return }
        aiAssistant.providerForScope = { [weak workbench] scope in
            workbench?.preferences.aiProvider(for: scope.connection == Self.standaloneAI ? nil : scope.connection)
        }
        aiAssistant.savedProviders = { [weak workbench] in workbench?.preferences.aiChoices ?? [] }
        aiAssistant.providersChanged()
        let intervals = workbench.preferences.desktopRefreshIntervals ?? .init()
        if refreshIntervals != intervals { refreshIntervals = intervals }
        defer { synchronizeLocalTerminal() }
        if namespaceScope == nil, let initial = workbench.activeContext {
            setContext(initial, workbench: workbench)
            return
        }
        guard let previous = namespaceScope,
              let context = workbench.contexts.first(where: { $0.name == previous.context }) else {
            if connection != nil { replaceConnection(with: nil) }
            return
        }
        let scope = workbench.contextScope(for: context)
        if scope != previous {
            if previous.usesSameDefinitions(as: scope) {
                setContext(context, workbench: workbench, preservingWindowNamespace: true)
            } else if connection != nil {
                replaceConnection(with: nil)
            }
            return
        }
        let policy = workbench.isReadOnly(scope)
        if readOnly != policy {
            readOnly = policy
            if policy {
                dismissCustomResourceMutation()
                cancelPendingPodTerminal()
                setBatchMode(false)
                for session in containerSessions where session.request.target.connection == connection {
                    session.stop(studioText("此 Context 已启用只读模式。"))
                }
            }
        }
        let updated = workbench.connection(for: context)
        if updated != connection { replaceConnection(with: updated) }
        let configured = workbench.preferences.configuredNamespaces(in: scope).sorted()
        let configurationChanged = configuredNamespaces != configured
        if configurationChanged {
            configuredNamespaces = configured
            revision &+= 1
            cancelInventoryReads()
        }
        updateNamespaceGroups(in: scope, workbench: workbench)
        if let current = activeNamespaceGroup {
            guard namespaceGrouping.group(current.id) != current else { return }
            if !selectNamespaceGroup(current.id, member: namespace.name, source: namespaceSource ?? .manual),
               !selectNamespaceGroup(current.id, source: namespaceSource ?? .manual) {
                namespacesByContext.removeValue(forKey: scope)
                applySavedNamespace(for: context, workbench: workbench)
            }
        } else if configurationChanged && (namespace.isAggregate || namespace.name.map({ !configured.contains($0) }) == true) {
            if namespace.name != nil { namespacesByContext.removeValue(forKey: scope) }
            applySavedNamespace(for: context, workbench: workbench)
        }
    }

    private func updateNamespaceGroups(in scope: DesktopContextKey, workbench: WorkbenchModel) {
        var grouping = workbench.preferences.contextSettings?[scope]?.namespaceGrouping ?? .init()
        grouping.restrict(to: Set(configuredNamespaces))
        if namespaceGrouping != grouping { namespaceGrouping = grouping }
    }

    func setContext(_ context: KubernetesContext, workbench: WorkbenchModel, preservingWindowNamespace: Bool = false) {
        let scope = workbench.contextScope(for: context)
        guard !closed, namespaceScope != scope else { return }
        let windowChoice = namespaceScope.flatMap { previous in
            preservingWindowNamespace && previous.usesSameDefinitions(as: scope) ? namespacesByContext[previous] : nil
        }
        changingContext = true
        defer { changingContext = false }
        closeBatchArchive()
        namespaceScope = scope
        contextName = context.name
        readOnly = workbench.isReadOnly(scope)
        replaceConnection(with: workbench.connection(for: context))
        configuredNamespaces = workbench.preferences.configuredNamespaces(in: scope).sorted()
        updateNamespaceGroups(in: scope, workbench: workbench)
        // Preserve a window's own selection when its kubeconfig definition changes endpoints.
        if namespacesByContext[scope] == nil, case .namespace(let old) = windowChoice, old == namespace,
           namespace.name.map(canSelectNamespace) ?? (namespace.configuredNames == configuredNamespaces) {
            namespacesByContext[scope] = windowChoice
            activeNamespaceGroup = nil
        } else {
            applySavedNamespace(for: context, workbench: workbench)
        }
        synchronizeLocalTerminal()
    }

    private func applySavedNamespace(for context: KubernetesContext, workbench: WorkbenchModel) {
        guard let namespaceScope else { return }
        switch namespacesByContext[namespaceScope] {
        case .group(let id, let member):
            if selectNamespaceGroup(id, member: member, source: .windowHistory)
                || selectNamespaceGroup(id, source: .windowHistory) { return }
        case .namespace(let remembered) where remembered.isAggregate && !configuredNamespaces.isEmpty:
            applyNamespace(.configured(configuredNamespaces), source: .windowHistory)
            return
        case .namespace(let remembered) where remembered.name.map(canSelectNamespace) == true:
            applyNamespace(remembered, source: .windowHistory)
            return
        default: break
        }
        namespacesByContext.removeValue(forKey: namespaceScope)
        switch namespaceGrouping.defaultScope {
        case .group(let id):
            if selectNamespaceGroup(id, source: .environment) { return }
        case .configured where !configuredNamespaces.isEmpty:
            namespacesByContext[namespaceScope] = .namespace(.all)
            applyNamespace(.configured(configuredNamespaces), source: .environment)
            return
        default: break
        }
        let preferred = preferredNamespace(for: context, workbench: workbench)
        applyNamespace(.named(preferred.name), source: preferred.source)
    }

    @discardableResult
    func selectNamespaceGroup(_ id: UUID, member: String? = nil, source: NamespaceSource = .manual) -> Bool {
        guard let namespaceScope, let group = namespaceGrouping.group(id), !group.members.isEmpty,
              member.map(group.members.contains) ?? true else { return false }
        namespacesByContext[namespaceScope] = .group(id, member: member)
        applyNamespace(member.map(DesktopNamespace.named) ?? .configured(group.members.sorted()), source: source, group: group)
        return true
    }

    private func preferredNamespace(for context: KubernetesContext, workbench: WorkbenchModel) -> NamespaceDefault {
        workbench.preferences.workspaceNamespace(for: context, scope: workbench.contextScope(for: context),
                                                 configuredNamespaces: configuredNamespaces)
    }

    private func cancelInventoryReads() {
        listReads.cancelAll()
        metricReads.cancelAll()
        detailReads.cancelAll()
        eventReads.cancelAll()
    }

    private func replaceConnection(with updated: DesktopConnection?) {
        // A connection can change without changing the Context's identity or chosen namespace.
        clearCatalogInspection()
        catalogGuide = nil
        resetSavedCatalogOrigin()
        endCrashLoop()
        aiFocus.reset()
        aiAssistant.expire()
        connectionGeneration = UUID()
        revision &+= 1
        cancelInventoryReads()
        listSnapshots.removeAll()
        sharedLists.removeAll()
        sharedMetrics.removeAll()
        inventoryAccess = .init()
        watchUnavailableUntil.removeAll()
        pagePositions.removeAll()
        connection = updated
        resetAIInspection()
        unverifiedCronSchedules.removeAll()
        deniedCronScheduleChanges.removeAll()
        workloadPageFilters.removeAll()
        expandedDeployments = []
        resetResourceNavigation()
        setBatchMode(false)
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        dialogs.batchRequest = nil
        dialogs.nodeMaintenance = nil
        dialogs.podRebuild = nil
        // Keep modified editors visible with their original targets. Their scope checks lock writes.
        if !dialogs.editorSession.protects(dialogs.resourceMutation?.id) { dialogs.resourceMutation = nil }
        if !dialogs.editorSession.protects(dialogs.resourceCreation?.id) { dialogs.resourceCreation = nil }
        if !dialogs.editorSession.protects(dialogs.configurationEdit?.id) { dialogs.configurationEdit = nil }
        dialogs.configurationFocus = nil
        dialogs.maintenanceRequest = nil
        dialogs.containerRequest = nil
        cancelPendingPodTerminal()
        dialogs.podActionError = nil
        dialogs.terminalAction = nil
        dialogs.snapshotRequest = nil
        serviceTypeFilter = nil
        clearResult()
    }

    /// Follow a resource without forgetting the group the user was browsing.
    @discardableResult
    func focusNamespace(_ name: String, source: NamespaceSource = .manual) -> Bool {
        if let group = activeNamespaceGroup, group.members.contains(name) {
            return selectNamespaceGroup(group.id, member: name, source: source)
        }
        return setNamespace(.named(name), source: source)
    }

    @discardableResult
    func setNamespace(_ value: DesktopNamespace, source: NamespaceSource = .manual) -> Bool {
        let selected: DesktopNamespace
        switch value {
        case .all, .configured:
            guard !configuredNamespaces.isEmpty else { return false }
            selected = .configured(configuredNamespaces)
        case .named(let name):
            guard source == .fromMenuBar ? Self.validNamespace(name) : canSelectNamespace(name) else { return false }
            selected = value
        }
        if let namespaceScope, selected.name.map(canSelectNamespace) ?? true { namespacesByContext[namespaceScope] = .namespace(selected) }
        applyNamespace(selected, source: source)
        return true
    }

    func canSelectNamespace(_ name: String) -> Bool {
        Self.validNamespace(name) && (configuredNamespaces.isEmpty || configuredNamespaces.contains(name))
    }

    func canNavigate(toNamespace name: String) -> Bool {
        name.isEmpty || namespace == .named(name) || canSelectNamespace(name)
    }

    func useEnvironmentDefaultNamespace(workbench: WorkbenchModel) {
        guard !configuredNamespaces.isEmpty, let connection, let namespaceScope,
              workbench.contextScope(for: connection.context) == namespaceScope else { return }
        namespacesByContext.removeValue(forKey: namespaceScope)
        applySavedNamespace(for: connection.context, workbench: workbench)
    }

    private func applyNamespace(_ value: DesktopNamespace, source: NamespaceSource, group: DesktopNamespaceGroup? = nil) {
        if value.isAggregate && isShowingPulse { setKind(.pods) }
        if activeNamespaceGroup != group { activeNamespaceGroup = group }
        if namespaceSource != source { namespaceSource = source }
        guard value != namespace else { return }
        clearCatalogInspection()
        resetSavedCatalogOrigin()
        discardPulseReturn()
        endCrashLoop()
        aiFocus.reset()
        aiAssistant.expire()
        setBatchMode(false)
        for log in logs where log.running { log.setInScope(false) }
        namespace = value
        resetAIInspection()
        cancelPendingPodTerminal()
        dialogs.podActionError = nil
        workloadPageFilters.removeAll()
        serviceTypeFilter = nil
        dialogs.configurationFocus = nil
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
        if let group = activeNamespaceGroup { return group.members.sorted() }
        if !configuredNamespaces.isEmpty { return configuredNamespaces }
        return Set([connection?.context.context.namespace, namespace.name, "default"].compactMap { $0 }).sorted()
    }

    var crossNamespaceScope: DesktopNamespace { namespace.configuredNames == nil ? .all : namespace }

    var clusterNamespaceScope: DesktopNamespace {
        if let group = activeNamespaceGroup { return .configured(group.members.sorted()) }
        return configuredNamespaces.isEmpty ? .all : .configured(configuredNamespaces)
    }

    func setKind(_ value: DesktopResourceKind) {
        guard showsResource(value) else { return }
        leaveAIPage()
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        if showingPulse { showingPulse = false }
        closeAuxiliary()
        closeXRay()
        closeRBACSubjects()
        changeKind(value)
    }

    func changeKind(_ value: DesktopResourceKind, preservingPage: Bool = false) {
        let value: DesktopResourceKind = value == .jobs ? .cronjobs : value
        guard value != kind || relatedOwner != nil else { return }
        if value != kind { rememberWorkloadPageFilters() }
        let saved = workloadPageFilters[value]
        if value != kind, showsResource(kind) {
            previousKinds.removeAll { $0 == kind }
            previousKinds.append(kind)
        }
        setBatchMode(false)
        closeBatchArchive()
        kind = value
        serviceTypeFilter = nil
        dialogs.configurationFocus = nil
        navigationIssue = nil
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        labelSelector = saved?.selector ?? ""
        search = saved?.search ?? ""
        searchMode = saved?.mode ?? .contains
        invertSearch = saved?.inverted ?? false
        warningsOnly = saved?.warningsOnly ?? false
        podStatusFilters = saved?.podStatuses ?? []
        batchStatusFilters = saved?.batchStatuses ?? []
        sortOrder = [.init()]
        clearResult(preservingPage: preservingPage)
        batchExpandedPlans = saved?.batchPlans ?? []
        batchCollapsedMatches = saved?.collapsedBatchMatches ?? []
    }

    func rememberWorkloadPageFilters() {
        guard usesWorkloadFilters, relatedOwner == nil else { return }
        workloadPageFilters[kind] = .init(search: search, mode: searchMode, inverted: invertSearch,
                                          warningsOnly: warningsOnly, selector: labelSelector,
                                          podStatuses: podStatusFilters, batchStatuses: batchStatusFilters,
                                          batchPlans: batchExpandedPlans, collapsedBatchMatches: batchCollapsedMatches)
    }

    func applyLabels(_ value: String) {
        let selector = value.trimmed
        guard selector != labelSelector else { return }
        labelSelector = selector
        clearResult()
    }

    func refresh() {
        healthCacheCutoff = .now
        deniedCronScheduleChanges.removeAll()
        watchVersion = nil
        watchConfirmedAt = nil
        watchUnavailableUntil.removeAll()
        stopWatch()
        revision &+= 1
    }

    func resourceDidChange(_ target: MaintenanceTarget) {
        guard connection == target.connection else { return }
        listSnapshots.removeAll()
        sharedLists.removeAll()
        sharedMetrics.removeAll()
        refresh()
    }

    func confirmCronSchedules(_ confirmed: [DesktopResourceRow]) {
        unverifiedCronSchedules.subtract(confirmed.map(\.reference))
    }

    func cronScheduleChangeBlock(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if readOnly { return studioText("此 Context 已启用只读模式。") }
        if batchMode { return studioText("请在批量操作菜单中修改调度。") }
        if deniedCronScheduleChanges.contains(row.reference) { return studioText("缺少修改 CronJob 的权限。") }
        if unverifiedCronSchedules.contains(row.reference) { return studioText("调度状态待确认") }
        if dialogs.resourceMutation != nil { return studioText("正在核对调度变更…") }
        if !canChangeCronSchedule(row, in: connection) { return studioText("请刷新并核对资源。") }
        return nil
    }

    func presentCronScheduleChange(_ row: DesktopResourceRow, enabled: Bool, in connection: DesktopConnection) {
        presentCronScheduleMutation(enabled ? .resumeCronJob : .suspendCronJob, for: row, in: connection)
    }

    func presentCronScheduleMutation(_ action: ResourceMutation, for row: DesktopResourceRow, in connection: DesktopConnection) {
        guard action.applies(to: row), cronScheduleChangeBlock(for: row, in: connection) == nil else { return }
        dialogs.resourceMutation = .init(action: action, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace)
    }

    private func canChangeCronSchedule(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        guard !closed, self.connection == connection, inventoryAccess.authenticationIssue == nil,
              row.reference.kind == .cronjobs, row.reference.uid?.isEmpty == false, namespace.contains(row.namespace) else { return false }
        return (hasVisibleInventory && rows.contains { $0.reference == row.reference })
            || (inspectedResource == row.reference && (foundInspection != nil || relationInspection != nil))
    }

    func cronScheduleChangeUnverified(_ target: MaintenanceTarget) {
        guard target.connection == connection else { return }
        unverifiedCronSchedules.insert(target.resource)
        resourceDidChange(target)
    }

    func denyCronScheduleChange(_ target: MaintenanceTarget) {
        guard target.connection == connection else { return }
        deniedCronScheduleChanges.insert(target.resource)
    }

    func applyVerifiedCronSchedule(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard self.connection == connection, row.reference.kind == .cronjobs else { return }
        unverifiedCronSchedules.remove(row.reference)
        deniedCronScheduleChanges.remove(row.reference)
        if let index = rows.firstIndex(where: { $0.reference == row.reference }) {
            let oldIndex = visibleRows.firstIndex { $0.id == row.id }
            rows[index] = row
            if let oldIndex, filterHidesBatchRow(row) {
                let remaining = visibleRows
                if selection == row.id {
                    selectBatchRow(remaining.isEmpty ? nil : remaining[min(oldIndex, remaining.count - 1)].id)
                }
                batchScheduleFocusRequest &+= 1
            }
        }
        if relationInspection?.row?.reference == row.reference { relationInspection?.row = row }
        if foundInspection?.row?.reference == row.reference { foundInspection?.row = row }
    }

    func restoreListSnapshot(_ request: DesktopListRequest) {
        let now = inventoryNow()
        guard updatedAt == nil, let snapshot = listSnapshots[request], !snapshot.isExpired(at: now) else { return }
        if request.includesBatchResources {
            batchValidatedAt = snapshot.batchValidatedAt.filter { kind, verified in
                verified.duration(to: now) < .seconds(60) && inventoryAccess.allows(.list(kind, namespace: request.namespace))
            }
            guard !batchValidatedAt.isEmpty else { return }
            loadedBatchKinds = Set(batchValidatedAt.keys)
            rows = snapshot.rows.filter { loadedBatchKinds.contains($0.reference.kind) }
            listError = snapshot.issue
        } else {
            guard listDependencies(for: request).allSatisfy(inventoryAccess.allows) else { return }
            rows = snapshot.rows
        }
        displayedRequest = request
        updatedAt = snapshot.updatedAt
        if let remembered = pagePositions[request]?.selection, rows.contains(where: { $0.id == remembered }) {
            selection = remembered
            pendingBatchPosition = nil
            reconcileFilteredSelection()
        }
        if let version = snapshot.watchVersion, snapshot.watchRevision == revision, autoRefresh {
            watchVersion = version
            watchConfirmedAt = snapshot.storedAt
        }
    }

    func confirmInventoryAccess(_ scope: DesktopInventoryAccess.Scope) {
        if !inventoryAccess.allows(scope) {
            inventoryAccess.confirm(scope)
            updateGroupLogAccess()
        }
    }

    func readInspectionEvents(for resource: DesktopResourceReference, in connection: DesktopConnection, revision: Int)
        async throws -> (rows: [DesktopResourceRow], raw: String) {
        guard !closed, self.connection == connection, self.revision == revision else { throw CancellationError() }
        guard resource.uid?.isEmpty == false else { return ([], "") }
        let crossNamespaceScope = self.crossNamespaceScope
        let namespace = resource.namespace.isEmpty ? crossNamespaceScope : .named(resource.namespace)
        let scope = DesktopInventoryAccess.Scope.list(.events, namespace: namespace)
        let ticket = inventoryAccess.ticket(for: scope)
        do {
            let query = InspectionQuery(connection: connection, target: resource, namespace: namespace)
            let result = try await eventReads.read(query, revision: revision, ticket: ticket) {
                try await DesktopResourceReader.eventOutput(for: resource, in: connection, crossNamespaceScope: crossNamespaceScope)
            }
            guard !closed, !Task.isCancelled, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: scope) == ticket else { throw CancellationError() }
            confirmInventoryAccess(scope)
            return result.value
        } catch {
            if !Task.isCancelled, self.revision == revision { recordInventoryError(error, scope: scope, ticket: ticket, in: connection) }
            throw error
        }
    }

    func confirmInventoryAccess(_ scope: DesktopInventoryAccess.Scope, ticket: DesktopInventoryAccess.Ticket, in connection: DesktopConnection) {
        guard !closed, self.connection == connection, inventoryAccess.ticket(for: scope) == ticket else { return }
        confirmInventoryAccess(scope)
    }

    func rejectInventory(_ scope: DesktopInventoryAccess.Scope, denial: DesktopAccessDenial, issue: String) {
        if denial == .unauthorized && inventoryAccess.authenticationIssue != nil { return }
        inventoryAccess.reject(scope, denial: denial, issue: issue)
        updateGroupLogAccess()
        if let connection { healthFeed?.denied(scope, in: connection, denial: denial, issue: issue) }
        if denial == .unauthorized {
            clearCatalogInspection()
            catalogGuide = nil
            resetSavedCatalogOrigin()
            cancelInventoryReads()
            watchVersion = nil
            stopWatch()
            listSnapshots.removeAll()
            sharedLists.removeAll()
            sharedMetrics.removeAll()
            watchUnavailableUntil.removeAll()
            pagePositions.removeAll()
            podMetrics = [:]
            podReplicaSets.removeAll()
            replicasByDeployment.removeAll()
            visibleDeploymentReferences.removeAll()
            hasCheckedReplicaOwnership = false
            dismissFoundResource()
            clearRelationInspection()
            closeXRay()
            closeRBACSubjects()
            discardRestrictedList()
            listError = issue
            return
        }
        switch scope.resource {
        case .list(let kind):
            func matches(_ key: DesktopListRequest) -> Bool {
                DesktopInventoryAccess.Scope.list(key.kind, namespace: key.namespace).depends(on: scope)
            }
            func affects(_ page: DesktopListRequest) -> Bool {
                listDependencies(for: page).contains { $0.depends(on: scope) }
            }
            sharedLists.remove(where: matches)
            for page in Array(listSnapshots.keys) where affects(page) {
                if page.includesBatchResources, var snapshot = listSnapshots[page] {
                    snapshot.rows.removeAll { $0.reference.kind == kind }
                    snapshot.batchValidatedAt[kind] = nil
                    snapshot.issue = issue
                    listSnapshots[page] = snapshot.batchValidatedAt.isEmpty ? nil : snapshot
                    if pagePositions[page]?.selectionKind == kind {
                        pagePositions[page]?.selection = nil
                        pagePositions[page]?.selectionKind = nil
                    }
                } else {
                    listSnapshots[page] = nil
                    pagePositions[page] = nil
                }
            }
            if let active = displayedRequest ?? request, active.includesBatchResources && affects(active),
               kind == .jobs || kind == .cronjobs {
                rows.removeAll { $0.reference.kind == kind }
                loadedBatchKinds.remove(kind)
                batchValidatedAt[kind] = nil
                if kind == .jobs {
                    batchRunInventory = nil
                    batchJobHistoryIssue = issue
                }
                if pendingBatchPosition?.selectionKind == kind { pendingBatchPosition = nil }
                batchMarks.formIntersection(rows.map(\.id))
                if selection != nil && selectedRow == nil { selection = nil }
                listError = issue
            } else if let active = displayedRequest ?? request, affects(active) {
                watchVersion = nil
                stopWatch()
                discardRestrictedList()
                listError = issue
            }
            if kind == .replicasets, DesktopInventoryAccess.Scope.list(kind, namespace: namespace).depends(on: scope) {
                replicasByDeployment.removeAll()
                podReplicaSets.removeAll()
            }
            if kind == .deployments, DesktopInventoryAccess.Scope.list(kind, namespace: namespace).depends(on: scope) {
                visibleDeploymentReferences.removeAll()
                hasCheckedReplicaOwnership = true
                reconcileFilteredSelection()
            }
        case .podMetrics:
            func affects(_ namespace: DesktopNamespace) -> Bool {
                DesktopInventoryAccess.Scope(resource: .podMetrics, namespace: namespace).depends(on: scope)
            }
            sharedMetrics.remove { affects($0.namespace) }
            if affects(namespace) { podMetrics = [:] }
        case .nodeMetrics: break
        }
    }

    func apply(_ result: [DesktopResourceRow], request: DesktopListRequest, issue: String? = nil,
                       confirmedBatchKinds: Set<DesktopResourceKind> = []) {
        let firstLoad = filledRequest != request
        displayedRequest = request
        rows = result
        if !batchMarks.isEmpty { batchMarks.formIntersection(result.map(\.id)) }
        filledRequest = request
        listError = issue
        let date = Date.now
        updatedAt = date
        rememberList(result, for: request, updatedAt: date, complete: issue == nil)
        if request.includesBatchResources { listSnapshots[request]?.issue = issue }
        if request.includesBatchResources {
            if let saved = pendingBatchPosition, let kind = saved.selectionKind, confirmedBatchKinds.contains(kind) {
                pendingBatchPosition = nil
                if selection == nil, pendingSelection == nil, let id = saved.selection, result.contains(where: { $0.id == id }) {
                    selection = id
                }
            }
        } else if firstLoad, selection == nil, pendingSelection == nil, let restored = pagePositions[request]?.selection,
                  result.contains(where: { $0.id == restored }) { selection = restored }
        if let selection, !result.contains(where: { $0.id == selection }) { self.selection = nil }
        if let pendingSelection {
            if !request.includesBatchResources || confirmedBatchKinds.contains(pendingSelection.kind) {
                selectPending(reportMissing: true, refreshedBatch: request.includesBatchResources)
            }
        } else {
            reconcileFilteredSelection()
        }
    }

    func rememberList(_ rows: [DesktopResourceRow], for request: DesktopListRequest, updatedAt: Date, complete: Bool) {
        let rowLimit = 4_000
        listSnapshots[request] = nil
        guard (complete || request.includesBatchResources), rows.count <= rowLimit else { return }
        let now = inventoryNow()
        listSnapshots = listSnapshots.filter { !$0.value.isExpired(at: now) }
        var cachedRows = listSnapshots.values.reduce(0) { $0 + $1.rows.count }
        while listSnapshots.count >= 8 || cachedRows + rows.count > rowLimit {
            guard let oldest = listSnapshots.min(by: { $0.value.storedAt < $1.value.storedAt }) else { break }
            listSnapshots[oldest.key] = nil
            cachedRows -= oldest.value.rows.count
        }
        listSnapshots[request] = ListSnapshot(rows: rows, updatedAt: updatedAt, storedAt: now,
                                             batchValidatedAt: request.includesBatchResources ? batchValidatedAt : [:])
    }

    private func discardRestrictedList() {
        clearBatchMarks()
        batchRunInventory = nil
        batchJobHistoryIssue = inventoryAccess.authenticationIssue
        loadedBatchKinds.removeAll()
        batchValidatedAt.removeAll()
        pendingBatchPosition = nil
        filledRequest = nil
        displayedRequest = nil
        rows = []
        selection = nil
        updatedAt = nil
        loading = false
    }

    func close() {
        closed = true
        cancelPendingPodTerminal()
        endCrashLoop()
        autoInspection.stop()
        aiAssistant.close()
        clearCatalogInspection()
        clearRelationInspection()
        localTerminal?.stop()
        localTerminal = nil
        betaUpdates?.cancel()
        watchVersion = nil
        stopWatch()
        cancelInventoryReads()
        listSnapshots.removeAll()
        sharedLists.removeAll()
        sharedMetrics.removeAll()
        connection = nil
        logs.forEach { $0.stop() }
        containerSessions.forEach { $0.stop() }
    }

    func clearResult(preservingPage: Bool = false) {
        if let previous = displayedRequest, previous.connection == connection, selection != nil || pendingBatchPosition == nil {
            savePagePosition(for: previous) {
                $0.selection = selection
                $0.selectionKind = selectedRow?.reference.kind
            }
        }
        displayedRequest = nil
        dialogs.configurationCreationMessage = nil
        dialogs.groupLogs = nil
        relatedPodTarget = nil
        listScopeGeneration = UUID()
        watchSubscriptions = 0
        watchLastSuccess = nil
        activeWorkloadInspector = nil
        clearRelationInspection()
        dismissFoundResource()
        watchVersion = nil
        watchConfirmedAt = nil
        watchSummaryTime = nil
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
        batchValidatedAt.removeAll()
        rows = []
        batchRunInventory = nil
        batchJobHistoryIssue = nil
        filledRequest = nil
        listError = nil
        clusterListHasMatches = nil
        updatedAt = nil
        watchIssue = nil
        watchFailureSince = nil
        podMetrics = [:]
        pvcInventory = nil
        pvcFilter = nil
        serviceEndpointReadiness = [:]
        podReplicaSets = [:]
        replicasByDeployment = [:]
        visibleDeploymentReferences = []
        workloadRelationsIssue = nil
        hasCheckedReplicaOwnership = false
        metricsIssue = nil
        loading = false
        selection = nil
        pendingBatchPosition = request.flatMap { $0.includesBatchResources && pagePositions[$0]?.selectionKind != nil ? pagePositions[$0] : nil }
        if let request { restoreListSnapshot(request) }
    }

    func current(_ pending: DesktopListRequest, revision: Int, scope: UUID? = nil) -> Bool {
        // Recheck after an await so a prior scope or refresh cannot publish over the current list.
        !closed && !Task.isCancelled && request == pending && self.revision == revision
            && (scope == nil || scope == listScopeGeneration)
    }


}
