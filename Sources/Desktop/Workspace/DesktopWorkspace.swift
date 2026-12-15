import Combine
import Foundation
import Observation
import SwiftUI

/// A window owns at most one editing sheet. Keep only its identity here,
/// never the draft text or any material from a Secret.
final class StudioEditorSession: ObservableObject {
    @Published private(set) var pinnedLanguage: StudioLanguage?
    private(set) var draftID: UUID?

    var hasDraft: Bool { draftID != nil }

    func protect(_ id: UUID, active: Bool) {
        guard active else {
            guard draftID == id else { return }
            draftID = nil
            pinnedLanguage = nil
            return
        }
        guard draftID != id else { return }
        draftID = id
        pinnedLanguage = StudioLanguage.preference.resolved()
    }

    func protects(_ id: UUID?) -> Bool { id != nil && id == draftID }
}

struct DesktopConfigurationEdit: Identifiable {
    enum Action {
        case editResource(startsInYAML: Bool)
        case addKey
        case changeKey(ConfigurationKey)
        case removeKey(ConfigurationKey)
        case create(DesktopResourceKind)
    }

    let id = UUID()
    let connection: DesktopConnection
    let reference: DesktopResourceReference?
    let workspaceNamespace: DesktopNamespace
    let action: Action

    var creationKind: DesktopResourceKind? {
        if case .create(let kind) = action { return kind }
        return nil
    }

    var kind: DesktopResourceKind? { creationKind ?? reference?.kind }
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
    var reference: DesktopResourceReference? = nil
}

enum DesktopInspectorTab: String, CaseIterable, Identifiable {
    case overview = "概览"
    case data = "数据"
    case metadata = "元数据"
    case events = "事件"
    case yaml = "YAML"
    case describe = "Describe"
    case rollout = "发布"
    case relations = "关联资源"
    case ingressSettings = "Ingress 设置"
    case versions = "版本"
    case schema = "Schema"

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

@Observable
final class DesktopWorkloadInspectorState {
    enum Section { case replicas, history, parameters, events, troubleshooting, relations, metadata, raw }

    let resource: DesktopResourceReference
    var openSections: Set<Section> = []
    var output: DesktopInspectorTab = .yaml
    var warningsOnly = false
    var expandedEvents: Set<DesktopResourceRow.ID> = []
    @ObservationIgnored var scrollOffsets: [DesktopInspectorTab: Double] = [:]

    init(resource: DesktopResourceReference) { self.resource = resource }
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

struct DesktopActivityDetailRequest: Equatable {
    let recordID: MaintenanceRecord.ID
    private let token = UUID()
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
    @Published private(set) var configuredNamespaces: [String] = []
    @Published private(set) var rows: [DesktopResourceRow] = [] {
        didSet {
            selectedIndex = nil
            podListPresentation = nil
            cachedBatch = nil
        }
    }
    @Published private(set) var batchArchiveVisible = false
    @Published private(set) var batchArchiveSelection: UUID?
    @Published var batchArchiveSearch = ""
    @Published private(set) var batchStatusFilters: Set<DesktopBatchStatus> = []
    @Published private var workloadStatusesByKind: [DesktopResourceKind: Set<DesktopWorkloadStatus>] = [:]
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
    @Published private var clusterSupplement: DesktopClusterSupplement?
    @Published private(set) var clusterListHasMatches: Bool?
    @Published private(set) var watching = false
    @Published private(set) var watchIssue: String?
    @Published private(set) var watchFailureSince: ContinuousClock.Instant?
    @Published private(set) var inventoryAccess = DesktopInventoryAccess()
    @Published private(set) var podMetrics: [String: DesktopPodMetric] = [:] {
        didSet {
            guard sortOrder.contains(where: \.usesMetrics) else { return }
            podListPresentation?.sortedRows = nil
            podListPresentation?.sections = nil
        }
    }
    @Published private var pvcInventory: PVCInventoryState?
    @Published private(set) var pvcFilter: DesktopPVCFilter?
    @Published var pvcSort = DesktopPVCSort.attention
    @Published private var serviceEndpointReadiness: [DesktopResourceReference: ServiceEndpointCount] = [:]
    @Published var serviceTypeFilter: DesktopServiceDetails.Kind? {
        didSet { if oldValue != serviceTypeFilter { reconcileFilteredSelection() } }
    }
    @Published private(set) var podReplicaSets: [DesktopResourceReference: DesktopPodGroup.ReplicaSetInfo] = [:] {
        didSet { podListPresentation?.sections = nil }
    }
    @Published private(set) var metricsIssue: String?
    @Published private(set) var loading = false
    @Published private(set) var logs: [DesktopLogSession] = []
    @Published private(set) var labelSelector = ""
    @Published private(set) var relatedOwner: DesktopResourceReference?
    @Published private(set) var relatedPodTarget: DesktopResourceReference?
    @Published private(set) var revision = 0
    @Published private(set) var listScopeGeneration = UUID()
    @Published private(set) var refreshIntervals = DesktopRefreshIntervals()
    @Published private(set) var navigationIssue: String?
    @Published private(set) var canNavigateBack = false
    @Published private(set) var showingPulse: Bool
    @Published private(set) var pulseHomeRevision = 0
    @Published private var changingContext = false
    @Published private(set) var showingCommandHistory = false
    private(set) var commandHistoryFilter: CommandHistory.Filter?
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
    @Published private(set) var catalogInspection: DesktopCatalogInspection?
    @Published var catalogGuide: DesktopCatalogGuideState?
    @Published private(set) var catalogInspectorVisibilityOverride: Bool?
    @Published private(set) var readOnly = false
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
    @Published private(set) var podStatusFilters: Set<DesktopPodState> = [] {
        didSet { if oldValue != podStatusFilters { reconcileFilteredSelection() } }
    }
    // SwiftUI's macOS List can re-enter the NSTableView delegate when a selected
    // Pod is removed in the same pass that clears selection. Rebuild only then.
    private(set) var podListIdentity = UUID()
    @Published var groupPodsByWorkload = true
    @Published var sortOrder: [DesktopTableSort] = [.init()]
    @Published var selection: DesktopResourceRow.ID? {
        didSet {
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
            if selection == nil, foundInspection == nil, xrayRequest == nil { compactInspectorOpen = false }
        }
    }
    @Published var inspectorTab = DesktopInspectorTab.overview
    @Published var activeLog: DesktopLogSession.ID?
    @Published var sessionsVisible = false
    @Published var showingInspector = true
    @Published private(set) var showingAssistant = false
    @Published private(set) var assistantTabSelected = false
    @Published private(set) var compactSessionLayout = false
    @Published var compactResourceLayout = false
    @Published var compactInspectorOpen = false
    @Published var catalogInspectorCompactLayout = false
    @Published var showingSidebar = true
    @Published var sidebarHasRoom = false
    @Published var prefersSidebarLabels = UserDefaults.standard.object(forKey: "desktop.sidebarLabels") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prefersSidebarLabels, forKey: "desktop.sidebarLabels") }
    }
    var showsSidebarLabels: Bool { sidebarHasRoom && prefersSidebarLabels }
    @Published var resourceFinder: DesktopResourceFinderRequest?
    @Published var findRequest = 0
    @Published var logFindRequest = 0
    @Published var activityFindRequest = 0
    @Published var commandHistoryFindRequest = 0
    @Published var sessionPaneExpanded = false
    @Published var batchMode = false
    @Published var batchMarks: Set<DesktopResourceRow.ID> = []
    private var batchAnchor: DesktopResourceRow.ID?
    @Published var batchRequest: BatchResourceRequest?
    @Published private(set) var batchJobHistoryIssue: String?
    @Published private(set) var batchScheduleFocusRequest = 0
    @Published private(set) var unverifiedCronSchedules: Set<DesktopResourceReference> = []
    @Published private var deniedCronScheduleChanges: Set<DesktopResourceReference> = []
    @Published var nodeMaintenance: NodeMaintenanceRequest?
    @Published var podRebuild: PodRebuildRequest?
    let editorSession = StudioEditorSession()
    @Published var resourceMutation: ResourceMutationRequest? {
        didSet {
            if let id = oldValue?.id, resourceMutation?.id != id { editorSession.protect(id, active: false) }
        }
    }
    @Published var configurationEdit: DesktopConfigurationEdit? {
        didSet {
            if let id = oldValue?.id, configurationEdit?.id != id { editorSession.protect(id, active: false) }
        }
    }
    @Published private(set) var configurationFocus: DesktopConfigurationFocus?
    @Published private(set) var configurationCreationMessage: String?
    @Published var preferredConfigurationKeyWidth: CGFloat?
    @Published var terminalAction: DesktopTerminalAction?
    @Published private(set) var localTerminal: DesktopLocalTerminalSession?
    @Published var containerRequest: DesktopContainerRequest?
    @Published private(set) var pendingPodTerminal: DesktopContainerRequest?
    @Published private(set) var podTerminalIssue: (request: DesktopContainerRequest, message: String)?
    @Published var podActionError: String?
    @Published private(set) var containerSessions: [DesktopContainerSession] = []
    @Published var activeContainerSession: UUID?
    @Published var maintenanceRequest: MaintenanceRequest?
    @Published var menuBarMaintenanceChoice: MenuBarMaintenanceChoice?
    @Published private(set) var menuBarRouteRevision = 0
    @Published var sessionTab = DesktopSessionTab.logs {
        didSet {
            if assistantTabSelected { assistantTabSelected = false }
            if let sessionIssueDetail, sessionIssueDetail.tab != sessionTab { dismissSessionIssue() }
        }
    }
    @Published var forwardDetailID: ForwardSession.ID?
    @Published private(set) var sessionIssueDetail: DesktopSessionIssueTarget?
    @Published private(set) var activityDetailRequest: DesktopActivityDetailRequest?
    var logSearchFocused = false
    var activitySearchFocused = false
    var resourceSearchActive = false

    private var namespaceScope: DesktopContextKey?
    private var namespacesByContext: [DesktopContextKey: DesktopNamespace] = [:]
    private var filledRequest: DesktopListRequest?
    private var displayedRequest: DesktopListRequest?
    private let listReads = DesktopResourceReads<DesktopListRequest, DesktopResourceList>()
    private let metricReads = DesktopResourceReads<MetricScope, [String: DesktopPodMetric]>()
    private(set) var inspectorCacheObservation = DesktopInspectorCacheObservation()
    private var listSnapshots: [DesktopListRequest: ListSnapshot] = [:]
    private var sharedLists = DesktopInventoryCache<DesktopListRequest, [DesktopResourceRow]>(
        maxAge: .seconds(60), maxEntries: 24, maxCost: 6_000)
    private var sharedMetrics = DesktopInventoryCache<MetricScope, [String: DesktopPodMetric]>(
        maxAge: .seconds(45), maxEntries: 8, maxCost: 2_000)
    private var loadedBatchKinds: Set<DesktopResourceKind> = []
    @Published private var batchRunInventory: [DesktopResourceReference: DesktopResourceRelations.CronJobRunHistory]?
    private var batchValidatedAt: [DesktopResourceKind: ContinuousClock.Instant] = [:]
    private var pendingSelection: DesktopResourceReference? {
        didSet { pendingSelectionTab = nil }
    }
    private var pendingSelectionTab: DesktopInspectorTab?
    private var pendingMenuLog: (item: MenuDesktopLogSelection, connection: DesktopConnection)?
    private var podTerminalTask: Task<Void, Never>?
    private var closed = false
    private var connectionGeneration = UUID()
    private var inspectorTabBeforeCatalog: DesktopInspectorTab?
    private var workloadInspectorBeforeCatalog: DesktopWorkloadInspectorState?
    private var watchSubscription: DesktopWatchSubscription?
    private var watchAttempt: UUID?
    private var watchBaseline = UUID()
    private var watchVersion: String?
    private var watchSummaryTime: ContinuousClock.Instant?
    private var watchConfirmedAt: ContinuousClock.Instant?
    private var watchUnavailableUntil: [DesktopInventoryAccess.Scope: ContinuousClock.Instant] = [:]
    private var pagePositions: [DesktopListRequest: PagePosition] = [:]
    private var pendingBatchPosition: PagePosition?
    private let inventoryNow: () -> ContinuousClock.Instant
    private var betaUpdates: AnyCancellable?
    private var previousKinds: [DesktopResourceKind] = []
    private var history: [NavigationDestination] = []
    private var restoringNavigation: NavigationStep?
    private var relationHistory: [RelationStep] = []
    private var activeWorkloadInspector: DesktopWorkloadInspectorState?
    private var workloadPageFilters: [DesktopResourceKind: WorkloadPageFilters] = [:]
    private var podListPresentation: PodListPresentation?

    private var cachedBatch: (filters: ListFilters<DesktopBatchStatus>, outline: DesktopBatchOutline)?

    private struct ListFilters<Status: Hashable>: Equatable {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let statuses: Set<Status>
        let sortOrder: [DesktopTableSort]
        let language: StudioLanguage
    }

    private func listFilters<Status>(_ statuses: Set<Status>) -> ListFilters<Status> {
        .init(search: search, mode: searchMode, inverted: invertSearch, warningsOnly: warningsOnly,
              statuses: statuses, sortOrder: sortOrder, language: .preference)
    }

    private struct PodListPresentation {
        let filters: ListFilters<DesktopPodState>
        let matches: [DesktopResourceRow]
        let counts: [DesktopPodState: Int]
        var sortedRows: [DesktopResourceRow]?
        var sections: [DesktopPodGroup.Section]?
    }

    private struct ListSnapshot {
        var rows: [DesktopResourceRow]
        let updatedAt: Date
        var storedAt: ContinuousClock.Instant
        var watchVersion: String?
        var watchRevision: Int?
        var batchValidatedAt: [DesktopResourceKind: ContinuousClock.Instant] = [:]
        var issue: String?
        func isExpired(at now: ContinuousClock.Instant) -> Bool { storedAt.duration(to: now) >= .seconds(60) }
    }

    private struct PagePosition {
        var selection: DesktopResourceRow.ID?
        var selectionKind: DesktopResourceKind?
        var scrollOffset: Double?
        var touchedAt = ContinuousClock.now
    }

    private struct MetricScope: Hashable, Sendable {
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

    private struct RelationStep {
        let source: DesktopResourceReference
        let inspection: DesktopResourceInspection?
        let tab: DesktopInspectorTab
        let filters: RelationFilters?
        let workloadInspector: DesktopWorkloadInspectorState?
    }

    private struct RelationFilters {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let podStatuses: Set<DesktopPodState>
    }

    private enum NavigationDestination {
        case resource(NavigationStep)
        case pulse
    }

    private struct NavigationStep {
        let request: DesktopListRequest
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
         inventoryNow: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.inventoryNow = inventoryNow
        self.maintenance = maintenance
        showingPulse = startsOnPulse
        betaFeatures = betaPreferences.enabled
        aiAssistant = DesktopAIAssistant(isEnabled: betaPreferences.enabled.contains(.aiAssistant))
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

        aiAssistant.setEnabled(enabled.contains(.aiAssistant))
        if disabled.contains(.aiAssistant) { hideAssistant() }
        if let target = aiAssistant.scope?.pod, !showsResource(target.kind) { aiAssistant.expire() }
        if disabled.contains(.tools), !isShowingCustomResources {
            closeAuxiliary()
        }
        if disabled.contains(.rbac) { closeRBACSubjects() }
        if let snapshotRequest, !shows(.tools) || !showsResource(snapshotRequest.resource.kind) {
            self.snapshotRequest = nil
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
            nodeMaintenance = nil
            podRebuild = nil
            if !editorSession.protects(resourceMutation?.id) { resourceMutation = nil }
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
    private var hasVisibleInventory: Bool { request != nil && displayedRequest == request }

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
        else { compactInspectorOpen = false }
    }

    var isBatchPage: Bool { kind == .cronjobs }

    var workloadStatusFilters: Set<DesktopWorkloadStatus> { workloadStatusesByKind[kind] ?? [] }

    var usesWorkloadFilters: Bool { kind == .pods || kind.hasReplicaWorkbench || isBatchPage }

    var resourceTitle: String { isBatchPage ? studioText("批处理") : kind.title }

    private var selectedIndex: Int?

    var selectedRow: DesktopResourceRow? {
        guard let selection else { return nil }
        if let selectedIndex, rows[selectedIndex].id == selection { return rows[selectedIndex] }
        selectedIndex = rows.firstIndex { $0.id == selection }
        return selectedIndex.map { rows[$0] }
    }

    var foundResource: DesktopResourceRow? { foundInspection?.row }

    var hasResourceBrowser: Bool {
        !showingCommandHistory && !showingPulse && auxiliaryPage == nil && xrayRequest == nil && rbacSubjectRequest == nil
    }

    var isShowingCustomResources: Bool {
        if case .customResources? = auxiliaryPage { return true }
        return false
    }

    var isShowingPulse: Bool { showingPulse && !showingCommandHistory }

    var pulseScope: DesktopPulseScope? {
        guard !changingContext, let connection, connection.context.name == contextName else { return nil }
        return .init(connection: connection, namespace: namespace.name)
    }

    var returnsToPulse: Bool {
        if case .pulse? = history.last { return true }
        return false
    }

    var hasInspectorContent: Bool {
        if isShowingBatchArchive { return batchArchiveSelection != nil }
        return relationInspection != nil || foundInspection != nil || xrayRequest != nil
            || (hasResourceBrowser && selectedRow != nil && connection != nil)
    }

    var canShowInspector: Bool {
        if isShowingBatchArchive { return !compactResourceLayout || batchArchiveSelection != nil }
        guard connection != nil, !showingCommandHistory, !isShowingCustomResources else { return false }
        if hasResourceBrowser && batchMode && foundInspection == nil { return false }
        return compactResourceLayout ? hasInspectorContent : hasResourceBrowser || hasInspectorContent
    }

    var isInspectorVisible: Bool {
        showingInspector && !sessionPaneExpanded && canShowInspector
            && (!compactResourceLayout || compactInspectorOpen)
    }

    var isCatalogInspectorVisible: Bool {
        guard !closed, isShowingCustomResources, !showingCommandHistory, !changingContext, !sessionPaneExpanded else { return false }
        return catalogInspectorVisibilityOverride ?? !catalogInspectorCompactLayout
    }

    var isWorkspaceInspectorVisible: Bool { isCatalogInspectorVisible || isInspectorVisible }

    var isAssistantOpen: Bool { showingAssistant && shows(.aiAssistant) && !sessionPaneExpanded && !showingCommandHistory }

    var isAssistantVisible: Bool { isAssistantOpen && (!compactSessionLayout || assistantTabSelected) }

    var isConsoleVisible: Bool { !showingCommandHistory && (sessionsVisible || isAssistantOpen) }

    var isSessionContentVisible: Bool { isConsoleVisible && !(isAssistantVisible && compactSessionLayout) }

    func updateSessionLayout(width: CGFloat) {
        let compact = width < 760
        if compactSessionLayout != compact { compactSessionLayout = compact }
    }

    var usesResourceList: Bool {
        hasResourceBrowser && !batchMode && !compactResourceLayout && isInspectorVisible
    }

    var usesPodList: Bool { kind == .pods && !batchMode }

    var usesPVCWorkbench: Bool { kind == .persistentvolumeclaims && !batchMode }

    func toggleInspector() {
        guard canShowInspector else { return }
        if isInspectorVisible { closeRightPane() }
        else { showResourceInspector() }
    }

    func inspectSelection(tab: DesktopInspectorTab? = nil) {
        dismissRelationInspection()
        dismissFoundResource()
        if let tab { inspectorTab = tab }
        showResourceInspector()
    }

    func showResourceInspector() {
        sessionPaneExpanded = false
        guard !isShowingCustomResources else { return }
        showingInspector = true
        compactInspectorOpen = compactResourceLayout
    }

    func closeRightPane() {
        if isShowingCustomResources {
            catalogInspectorVisibilityOverride = false
            dismissRelationInspection()
            dismissCustomResourceMutation()
            return
        }
        compactInspectorOpen = false
        if !compactResourceLayout { showingInspector = false }
    }

    func showCatalogInspector() {
        guard isShowingCustomResources, !showingCommandHistory else { return }
        sessionPaneExpanded = false
        catalogInspectorVisibilityOverride = true
    }

    func inspectCatalogResource(_ target: DesktopCustomResourceInspectorTarget, specializedRow: DesktopResourceRow? = nil,
                                in connection: DesktopConnection, namespace: DesktopNamespace, allowEditing: Bool) {
        guard catalogInspectionScopeIsCurrent(connection, namespace: namespace),
              catalogTargetIsInScope(target, namespace: namespace) else { return }
        sessionPaneExpanded = false
        if !isCatalogInspectorVisible { showCatalogInspector() }
        if catalogInspection?.target.identity == target.identity {
            dismissRelationInspection()
            updateCatalogInspection(target, specializedRow: specializedRow, in: connection,
                                    namespace: namespace, allowEditing: allowEditing)
            return
        }
        clearRelationInspection()
        activeWorkloadInspector = nil
        dismissCustomResourceMutation()
        inspectorTab = .overview
        catalogInspection = .init(connection: connection, namespace: namespace, target: target,
                                  specializedRow: catalogSpecializedRow(specializedRow, for: target),
                                  allowEditing: catalogAllowsEditing(target, requested: allowEditing))
    }

    func updateCatalogInspection(_ target: DesktopCustomResourceInspectorTarget, specializedRow: DesktopResourceRow? = nil,
                                 in connection: DesktopConnection, namespace: DesktopNamespace, allowEditing: Bool) {
        guard catalogInspectionScopeIsCurrent(connection, namespace: namespace),
              catalogTargetIsInScope(target, namespace: namespace),
              var inspection = catalogInspection, inspection.connection == connection, inspection.namespace == namespace,
              inspection.target.identity == target.identity else { return }
        inspection.target = target
        inspection.specializedRow = catalogSpecializedRow(specializedRow, for: target)
        inspection.allowEditing = catalogAllowsEditing(target, requested: allowEditing)
        if !inspection.allowEditing { dismissCustomResourceMutation() }
        catalogInspection = inspection
    }

    func clearCatalogInspection() {
        guard catalogInspection != nil else { return }
        clearRelationInspection()
        activeWorkloadInspector = nil
        dismissCustomResourceMutation()
        catalogInspection = nil
    }

    private func catalogInspectionScopeIsCurrent(_ connection: DesktopConnection, namespace: DesktopNamespace) -> Bool {
        !closed && isShowingCustomResources && !showingCommandHistory && !changingContext
            && self.connection == connection && self.namespace == namespace
    }

    private func catalogTargetIsInScope(_ target: DesktopCustomResourceInspectorTarget, namespace: DesktopNamespace) -> Bool {
        guard let row = target.row else { return true }
        return row.reference.kind.clusterScoped ? row.namespace.isEmpty : namespace.contains(row.namespace)
    }

    private func catalogSpecializedRow(_ row: DesktopResourceRow?, for target: DesktopCustomResourceInspectorTarget) -> DesktopResourceRow? {
        guard target.entry.source == .builtIn, let row, let reference = target.row?.reference,
              reference.uid?.isEmpty == false, row.reference == reference,
              row.reference.kind.apiGroup == target.entry.group, row.reference.kind.resourcePlural == target.entry.plural,
              target.entry.versions.contains(where: { $0.specializedKind == reference.kind }) else { return nil }
        return row
    }

    private func catalogAllowsEditing(_ target: DesktopCustomResourceInspectorTarget, requested: Bool) -> Bool {
        guard requested, !readOnly, inventoryAccess.authenticationIssue == nil,
              target.entry.source == .customDefinition, let reference = target.row?.reference,
              case .discovered = reference.kind else { return false }
        return reference.uid?.isEmpty == false
    }

    @discardableResult
    func inspectFoundResource(_ row: DesktopResourceRow, in connection: DesktopConnection,
                              workspaceNamespace: DesktopNamespace, source: DesktopInventoryAccess.Stamp? = nil) -> Bool {
        guard !closed, self.connection == connection, namespace == workspaceNamespace,
              inventoryAccess.authenticationIssue == nil, source?.isVisible(in: inventoryAccess) ?? true,
              DesktopResourceSearchInventory.supportedKinds.contains(row.reference.kind),
              Self.validNamespace(row.namespace) else { return false }
        closeCommandHistory()
        if isShowingBatchArchive { closeBatchArchive() }
        if isShowingCustomResources { closeAuxiliary() }
        dismissRelationInspection()
        if sessionPaneExpanded { sessionPaneExpanded = false }
        foundInspection = .init(target: row.reference, connection: connection, row: row, loadedRevision: revision)
        inspectorTab = .overview
        showResourceInspector()
        return true
    }

    func readFinderResource(_ resource: DesktopResourceReference, in connection: DesktopConnection,
                            source: DesktopInventoryAccess.Stamp) async throws -> DesktopResourceRow {
        try await readResourceDetail(resource, in: connection) {
            source.isVisible(in: inventoryAccess)
        }
    }

    private func readResourceDetail(_ resource: DesktopResourceReference, in connection: DesktopConnection,
                                    remainsRelevant: () -> Bool) async throws -> DesktopResourceRow {
        let identity = inventoryAccess.identity
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && inventoryAccess.identity == identity && remainsRelevant()
        }
        guard isCurrent(), inventoryAccess.authenticationIssue == nil else { throw CancellationError() }
        let scope = DesktopInventoryAccess.Scope.list(resource.kind, namespace: .named(resource.namespace))
        let ticket = inventoryAccess.ticket(for: scope)
        do {
            let row = try await DesktopResourceReader.row(resource, in: connection)
            guard isCurrent() else { throw CancellationError() }
            return row
        } catch {
            if isCurrent() {
                recordInventoryError(error, scope: scope, ticket: ticket, in: connection, includeForbidden: false)
            }
            throw error
        }
    }

    func canLocateFoundResource(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        !closed && self.connection == connection && relationInspection == nil
            && foundInspection?.connection == connection && foundResource?.reference == row.reference
            && row.reference.uid?.isEmpty == false && showsResource(row.reference.kind)
            && canNavigate(toNamespace: row.namespace)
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
        if isCatalogInspectorVisible { return catalogInspection?.specializedRow?.reference }
        return hasResourceBrowser ? selectedRow?.reference : nil
    }

    func workloadInspector(for resource: DesktopResourceReference) -> DesktopWorkloadInspectorState {
        if let activeWorkloadInspector, activeWorkloadInspector.resource == resource { return activeWorkloadInspector }
        let state = DesktopWorkloadInspectorState(resource: resource)
        if resource == inspectedResource { activeWorkloadInspector = state }
        return state
    }

    func saveWorkloadInspectorScroll(_ offset: Double, tab: DesktopInspectorTab, state: DesktopWorkloadInspectorState) {
        guard activeWorkloadInspector === state, inspectedResource == state.resource else { return }
        state.scrollOffsets[tab] = offset
    }

    func inspectRelation(_ target: DesktopResourceReference, from source: DesktopResourceReference, in connection: DesktopConnection) {
        guard !closed, connection == self.connection, source == inspectedResource, source != target,
              showsResource(target.kind), KubernetesResourceKind.validName(target.name),
              target.kind.clusterScoped ? target.namespace.isEmpty : Self.validNamespace(target.namespace) else { return }
        let filters = relationHistory.isEmpty && foundInspection == nil && hasResourceBrowser
            ? RelationFilters(search: search, mode: searchMode, inverted: invertSearch, warningsOnly: warningsOnly,
                              podStatuses: podStatusFilters) : nil
        let state = activeWorkloadInspector.flatMap { $0.resource == source ? $0 : nil }
        relationHistory.append(.init(source: source, inspection: relationInspection, tab: inspectorTab, filters: filters,
                                     workloadInspector: state))
        activeWorkloadInspector = nil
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
            let row = try await readResourceDetail(refreshed.target, in: refreshed.connection, remainsRelevant: isCurrent)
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
        if let row = refreshed.row, unverifiedCronSchedules.contains(row.reference) {
            applyVerifiedCronSchedule(row, in: inspection.connection)
        }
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
        if let filters = step.filters, let selection,
           !(kind == .pods ? matchingPodRows : filteredRows).contains(where: { $0.id == selection }) {
            search = filters.search
            searchMode = filters.mode
            invertSearch = filters.inverted
            warningsOnly = filters.warningsOnly
            podStatusFilters = filters.podStatuses
        }
        activeWorkloadInspector = step.workloadInspector
        relationInspection = step.inspection
        inspectorTab = step.tab
    }

    func dismissRelationInspection() {
        guard let root = relationHistory.first else { return }
        clearRelationInspection()
        activeWorkloadInspector = root.workloadInspector
        inspectorTab = root.tab
    }

    private func clearRelationInspection() {
        relationHistory.removeAll()
        if relationInspection != nil { relationInspection = nil }
    }

    var resourceSearch: DesktopResourceSearch { .init(search, mode: searchMode, inverted: invertSearch) }

    func togglePodStatusFilter(_ status: DesktopPodState) {
        guard kind == .pods else { return }
        if podStatusFilters.contains(status) { podStatusFilters.remove(status) }
        else { podStatusFilters.insert(status) }
    }

    func clearPodStatusFilters() {
        if !podStatusFilters.isEmpty { podStatusFilters.removeAll() }
    }

    private var filteredRows: [DesktopResourceRow] {
        let search = resourceSearch
        if search.text.isEmpty && !warningsOnly && (kind != .services || serviceTypeFilter == nil) { return rows }
        return rows.filter { matchesResourceFilters($0, search: search) }
    }

    var clusterStatusCandidates: [DesktopResourceRow] {
        guard kind == .events, warningsOnly else { return visibleRows }
        let search = resourceSearch
        return rows.filter { matchesResourceFilters($0, search: search, includesWarningsFilter: false) }
    }

    private func matchesResourceFilters(_ row: DesktopResourceRow, search: DesktopResourceSearch,
                                        includesWarningsFilter: Bool = true) -> Bool {
        if kind == .services {
            if let type = serviceTypeFilter, row.service?.kind != type { return false }
            if warningsOnly {
                let endpointWarning = serviceReadiness(for: row).map { $0.total == 0 || $0.ready < $0.total } ?? false
                guard endpointWarning || row.service?.waitsForLoadBalancer == true || row.warning else { return false }
            }
            return search.text.isEmpty || search.matches([row.name] + (row.service?.searchableAddresses ?? []))
        }
        if warningsOnly && includesWarningsFilter {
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
            return search.matches([row.name])
        }
    }

    private struct ServiceEndpointCount {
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

    func reconcileServiceSelection(selectFirst: Bool = true) {
        guard kind == .services, !batchMode, pendingSelection == nil, relationInspection == nil, foundInspection == nil else { return }
        guard selectFirst || selection != nil else { return }
        let matches = visibleRows
        if !matches.contains(where: { $0.id == selection }) { selection = matches.first?.id }
    }

    fileprivate enum PVCPodRead {
        case available(DesktopInventoryAccess.Stamp)
        case failed(DesktopPVCMetricIssue)
    }

    private struct PVCInventoryState {
        let inventory: DesktopPVCInventory
        let podReads: [String: PVCPodRead]
    }

    struct PVCInspection {
        fileprivate let reference: DesktopResourceReference
        fileprivate let claim: DesktopPVCInventory.Claim?
        fileprivate let podRead: PVCPodRead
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

    var pvcOverview: DesktopPVCOverview {
        let now = Date.now
        return .init(rows.map { pvcEntry(for: $0, at: now) })
    }

    private var visiblePVCs: [DesktopPVCEntry] {
        let now = Date.now
        let search = resourceSearch
        return rows.map { pvcEntry(for: $0, at: now) }.filter { entry in
            let row = entry.row
            guard search.matches([row.name, row.namespace, row.pvc?.storageClass, row.pvc?.volumeName].compactMap { $0 }),
                  !warningsOnly || entry.needsAttention else { return false }
            switch pvcFilter {
            case .attention: return entry.needsAttention
            case .missingMetrics: return row.status == "Bound" && entry.metric == nil
            case nil: return true
            }
        }.sorted { DesktopPVCEntry.ordered($0, $1, by: pvcSort) }
    }

    func togglePVCFilter(_ filter: DesktopPVCFilter) {
        guard usesPVCWorkbench else { return }
        pvcFilter = pvcFilter == filter ? nil : filter
        reconcilePVCSelection()
    }

    func reconcilePVCSelection(selectFirst: Bool = true) {
        guard usesPVCWorkbench, pendingSelection == nil, relationInspection == nil, foundInspection == nil else { return }
        guard selectFirst || selection != nil else { return }
        let matches = visibleRows
        if !matches.contains(where: { $0.id == selection }) { selection = matches.first?.id }
    }

    private func podList() -> PodListPresentation {
        let filters = listFilters(podStatusFilters)
        if let cached = podListPresentation, cached.filters == filters { return cached }
        let query = resourceSearch
        var matches: [DesktopResourceRow] = []
        var counts: [DesktopPodState: Int] = [:]
        for row in rows where matchesResourceFilters(row, search: query) {
            let state = DesktopPodState(row)
            counts[state, default: 0] += 1
            if filters.statuses.isEmpty || filters.statuses.contains(state) { matches.append(row) }
        }
        let presentation = PodListPresentation(filters: filters, matches: matches, counts: counts)
        podListPresentation = presentation
        return presentation
    }

    private var matchingPodRows: [DesktopResourceRow] { podList().matches }
    var podStatusCounts: [DesktopPodState: Int] { podList().counts }

    private var sortedPodRows: [DesktopResourceRow] {
        let presentation = podList()
        if let sorted = presentation.sortedRows { return sorted }
        let sorted = sortedRows(presentation.matches)
        podListPresentation?.sortedRows = sorted
        return sorted
    }

    var podListSections: [DesktopPodGroup.Section] {
        let visible = sortedPodRows
        if let sections = podListPresentation?.sections { return sections }
        let sections = DesktopPodGroup.sections(visible: visible, all: rows, replicaSets: podReplicaSets)
        podListPresentation?.sections = sections
        return sections
    }

    var visibleResourceCount: Int {
        if usesPVCWorkbench { return visiblePVCs.count }
        if isBatchPage { return batchOutline.matchCount }
        if kind == .pods { return matchingPodRows.count }
        return matchingWorkloadRows.count
    }

    private var workloadInventory: [DesktopResourceRow] {
        guard kind == .replicasets, let replicaOwnershipFilter else { return filteredRows }
        return filteredRows.filter { replicaOwnership(of: $0) == replicaOwnershipFilter }
    }

    private var matchingWorkloadRows: [DesktopResourceRow] {
        let statuses = workloadStatusFilters
        guard !statuses.isEmpty else { return workloadInventory }
        return workloadInventory.filter { statuses.contains($0.workloadStatus) }
    }

    var workloadStatusCounts: [DesktopWorkloadStatus: Int] {
        workloadInventory.reduce(into: [:]) { $0[$1.workloadStatus, default: 0] += 1 }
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
        reconcileWorkloadSelection(replacingInspection: true, selectFirst: true)
    }

    func filterReplicaOwnership(_ ownership: DesktopReplicaOwnership?) {
        guard kind == .replicasets else { return }
        replicaOwnershipFilter = ownership
        reconcileWorkloadSelection(replacingInspection: true, selectFirst: true)
    }

    private func reconcileWorkloadSelection(replacingInspection: Bool = false, selectFirst: Bool = false) {
        guard kind.hasReplicaWorkbench, !batchMode, pendingSelection == nil,
              replacingInspection || (relationInspection == nil && foundInspection == nil) else { return }
        guard selectFirst || selection != nil else { return }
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
        if usesPVCWorkbench { return visiblePVCs.map(\.row) }
        if isBatchPage {
            let outline = batchOutline
            return outline.plans.flatMap { [$0.row] + (isBatchPlanExpanded($0.id) ? $0.runs : []) }
                + outline.standalone + outline.ungrouped
        }
        return kind == .pods ? sortedPodRows : sortedRows(matchingWorkloadRows)
    }

    private func sortedRows(_ rows: [DesktopResourceRow]) -> [DesktopResourceRow] {
        DesktopTableSort.sorted(rows, by: sortOrder) { metrics(for: $0)?.total }
    }

    var batchOutline: DesktopBatchOutline {
        let filters = listFilters(batchStatusFilters)
        if let cachedBatch, cachedBatch.filters == filters { return cachedBatch.outline }
        let outline = DesktopBatchOutline(plans: sortedRows(rows.filter { $0.reference.kind == .cronjobs }),
                                          candidates: filteredRows, statuses: filters.statuses, sort: sortedRows)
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
        if let row = selectedRow, batchOutline.matchingIDs.contains(row.id) { revealBatchOwner(of: row) }
        else { selectBatchRow(firstBatchMatch?.id) }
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

    private func filterHidesBatchRow(_ row: DesktopResourceRow) -> Bool {
        if batchStatusFilters.isEmpty || row.batchStatus.map(batchStatusFilters.contains) == true { return false }
        return !batchOutline.plans.contains { $0.id == row.id }
    }

    private func revealBatchOwner(of row: DesktopResourceRow) {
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

    func selectedContext(in workbench: WorkbenchModel) -> KubernetesContext? {
        guard let namespaceScope,
              let context = workbench.contexts.first(where: { $0.name == namespaceScope.context }),
              workbench.contextScope(for: context) == namespaceScope else { return nil }
        return context
    }

    func environmentColor(in workbench: WorkbenchModel) -> DesktopScopeColor? {
        if let connection {
            return workbench.preferences.namespaceAppearance(for: namespace.name, in: connection.environmentScope).color
        }
        guard let context = selectedContext(in: workbench) else { return nil }
        return workbench.preferences.contextAppearance(in: workbench.contextScope(for: context)).color
    }

    func synchronize(with workbench: WorkbenchModel) {
        guard !closed else { return }
        aiAssistant.providerForScope = { [weak workbench] scope in workbench?.preferences.aiProvider(for: scope.connection) }
        aiAssistant.providerChanged(to: workbench.preferences.aiProvider(for: connection))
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
        if configuredNamespaces != configured {
            configuredNamespaces = configured
            revision &+= 1
            listReads.cancelAll()
            metricReads.cancelAll()
            if namespace.isAggregate || namespace.name.map({ !configured.contains($0) }) == true {
                if namespace.name != nil { namespacesByContext.removeValue(forKey: scope) }
                applySavedNamespace(for: context, workbench: workbench)
            }
        }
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
        // Preserve a window's own selection when its kubeconfig definition changes endpoints.
        if namespacesByContext[scope] == nil, let windowChoice, windowChoice == namespace,
           namespace.name.map(canSelectNamespace) ?? (namespace.configuredNames == configuredNamespaces) {
            namespacesByContext[scope] = windowChoice
        } else {
            applySavedNamespace(for: context, workbench: workbench)
        }
        synchronizeLocalTerminal()
    }

    private func applySavedNamespace(for context: KubernetesContext, workbench: WorkbenchModel) {
        guard let namespaceScope else { return }
        let remembered = namespacesByContext[namespaceScope]
        if remembered?.isAggregate == true, !configuredNamespaces.isEmpty {
            applyNamespace(.configured(configuredNamespaces), source: .windowHistory)
        } else if let remembered, let name = remembered.name, configuredNamespaces.isEmpty || configuredNamespaces.contains(name) {
            applyNamespace(remembered, source: .windowHistory)
        } else {
            namespacesByContext.removeValue(forKey: namespaceScope)
            let preferred = preferredNamespace(for: context, workbench: workbench)
            applyNamespace(.named(preferred.name), source: preferred.source)
        }
    }

    private func preferredNamespace(for context: KubernetesContext, workbench: WorkbenchModel) -> NamespaceDefault {
        workbench.preferences.workspaceNamespace(for: context, scope: workbench.contextScope(for: context),
                                                 configuredNamespaces: configuredNamespaces)
    }

    private func replaceConnection(with updated: DesktopConnection?) {
        // A connection can change without changing the Context's identity or chosen namespace.
        clearCatalogInspection()
        catalogGuide = nil
        resetSavedCatalogOrigin()
        aiAssistant.expire()
        connectionGeneration = UUID()
        revision &+= 1
        listReads.cancelAll()
        metricReads.cancelAll()
        listSnapshots.removeAll()
        sharedLists.removeAll()
        sharedMetrics.removeAll()
        inventoryAccess = .init()
        watchUnavailableUntil.removeAll()
        pagePositions.removeAll()
        connection = updated
        unverifiedCronSchedules.removeAll()
        deniedCronScheduleChanges.removeAll()
        workloadPageFilters.removeAll()
        expandedDeployments = []
        resetResourceNavigation()
        setBatchMode(false)
        relatedOwner = nil
        pendingSelection = nil
        pendingMenuLog = nil
        batchRequest = nil
        nodeMaintenance = nil
        podRebuild = nil
        // Keep modified editors visible with their original targets. Their scope checks lock writes.
        if !editorSession.protects(resourceMutation?.id) { resourceMutation = nil }
        if !editorSession.protects(configurationEdit?.id) { configurationEdit = nil }
        configurationFocus = nil
        maintenanceRequest = nil
        containerRequest = nil
        cancelPendingPodTerminal()
        podActionError = nil
        terminalAction = nil
        snapshotRequest = nil
        serviceTypeFilter = nil
        clearResult()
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
        if let namespaceScope, selected.name.map(canSelectNamespace) ?? true { namespacesByContext[namespaceScope] = selected }
        applyNamespace(selected, source: source)
        return true
    }

    func canSelectNamespace(_ name: String) -> Bool {
        Self.validNamespace(name) && (configuredNamespaces.isEmpty || configuredNamespaces.contains(name))
    }

    private func canNavigate(toNamespace name: String) -> Bool {
        name.isEmpty || namespace == .named(name) || canSelectNamespace(name)
    }

    func useEnvironmentDefaultNamespace(workbench: WorkbenchModel) {
        guard !configuredNamespaces.isEmpty, let connection, let namespaceScope,
              workbench.contextScope(for: connection.context) == namespaceScope else { return }
        let configured = preferredNamespace(for: connection.context, workbench: workbench)
        namespacesByContext.removeValue(forKey: namespaceScope)
        applyNamespace(.named(configured.name), source: configured.source)
    }

    private func applyNamespace(_ value: DesktopNamespace, source: NamespaceSource) {
        if namespaceSource != source { namespaceSource = source }
        guard value != namespace else { return }
        clearCatalogInspection()
        resetSavedCatalogOrigin()
        discardPulseReturn()
        aiAssistant.expire()
        setBatchMode(false)
        for log in logs where log.running { log.setInScope(false) }
        namespace = value
        cancelPendingPodTerminal()
        podActionError = nil
        workloadPageFilters.removeAll()
        serviceTypeFilter = nil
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
        if !configuredNamespaces.isEmpty { return configuredNamespaces }
        return Set([connection?.context.context.namespace, namespace.name, "default"].compactMap { $0 }).sorted()
    }

    var crossNamespaceScope: DesktopNamespace { namespace.configuredNames == nil ? .all : namespace }

    var clusterNamespaceScope: DesktopNamespace {
        configuredNamespaces.isEmpty ? .all : .configured(configuredNamespaces)
    }

    var clusterData: DesktopClusterSupplement? {
        guard var result = clusterSupplement, result.request == request, result.namespaceScope == clusterNamespaceScope,
              hasResourceBrowser else { return nil }
        if result.metricsAccess?.isVisible(in: inventoryAccess) != true { result.metrics.removeAll() }
        if result.inventoryAccess?.isVisible(in: inventoryAccess) != true {
            result.podsByNode = nil
            result.quotasByNamespace = nil
        }
        return result
    }

    func reconcileClusterSelection(_ visible: [DesktopResourceRow.ID]) {
        guard hasResourceBrowser, kind.hasClusterWorkbench, !batchMode else { return }
        if clusterListHasMatches != !visible.isEmpty { clusterListHasMatches = !visible.isEmpty }
        guard hasVisibleInventory, pendingSelection == nil, relationInspection == nil, foundInspection == nil else { return }
        if let selection, visible.contains(selection) { return }
        if selection != nil { selection = visible.first }
    }

    func loadClusterSupplement(_ request: DesktopListRequest, scope: DesktopNamespace, revision: Int) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && !closed && hasResourceBrowser && request == self.request
                && scope == clusterNamespaceScope && revision == self.revision
        }
        guard isCurrent(), request.kind == .nodes || request.kind == .namespaces else { return }
        var loaded = DesktopClusterSupplement(request: request, namespaceScope: scope)
        if request.kind == .nodes {
            let metricsScope = DesktopInventoryAccess.Scope(resource: .nodeMetrics, namespace: .all)
            let podScope = DesktopInventoryAccess.Scope.list(.pods, namespace: scope)
            let podStamp = inventoryAccess.stamp(for: podScope)
            async let latestMetrics = readClusterData(in: request.connection, scope: metricsScope, revision: revision) {
                try await DesktopNodeMetric.list(in: request.connection)
            }
            do {
                let pods = try await sharedResources(.pods, in: request.connection, namespace: scope, revision: revision)
                loaded.podsByNode = Dictionary(grouping: pods.value.filter { $0.node != nil }, by: { $0.node ?? "" })
                loaded.inventoryAccess = podStamp
            } catch is CancellationError { return }
            catch { loaded.inventoryIssue = error.localizedDescription }
            do {
                let (metrics, stamp) = try await latestMetrics
                loaded.metrics = Dictionary(metrics.map { ($0.metadata.name, $0) },
                                            uniquingKeysWith: { a, b in a.timestamp >= b.timestamp ? a : b })
                loaded.metricsAccess = stamp
            } catch is CancellationError { return }
            catch { loaded.metricsIssue = error.localizedDescription }
        } else {
            do {
                let (quotas, stamp) = try await readClusterData(in: request.connection,
                    scope: .list(.resourceQuota, namespace: scope), revision: revision) {
                    try await DesktopResourceQuota.list(in: request.connection, namespace: scope)
                }
                loaded.quotasByNamespace = Dictionary(grouping: quotas, by: { $0.metadata.namespace })
                loaded.inventoryAccess = stamp
            } catch is CancellationError { return }
            catch { loaded.inventoryIssue = error.localizedDescription }
        }
        guard isCurrent() else { return }
        clusterSupplement = loaded
    }

    private func readClusterData<Value: Sendable>(in connection: DesktopConnection,
                                                 scope: DesktopInventoryAccess.Scope, revision: Int,
                                                 read: @Sendable () async throws -> Value)
        async throws -> (Value, DesktopInventoryAccess.Stamp) {
        guard !Task.isCancelled, !closed, self.connection == connection, self.revision == revision else {
            throw CancellationError()
        }
        let stamp = inventoryAccess.stamp(for: scope)
        do {
            let result = try await read()
            guard !Task.isCancelled, !closed, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: scope) == stamp.ticket else { throw CancellationError() }
            confirmInventoryAccess(scope)
            return (result, stamp)
        } catch {
            if !Task.isCancelled, self.revision == revision {
                recordInventoryError(error, scope: scope, ticket: stamp.ticket, in: connection)
            }
            throw error
        }
    }

    func readClusterQuotas(in namespace: String, connection: DesktopConnection, revision: Int)
        async throws -> (rows: [DesktopResourceQuota], access: DesktopInventoryAccess.Stamp) {
        guard self.connection == connection, canSelectNamespace(namespace) else { throw CancellationError() }
        return try await readClusterData(in: connection, scope: .list(.resourceQuota, namespace: .named(namespace)), revision: revision) {
            try await DesktopResourceQuota.list(in: connection, namespace: .named(namespace))
        }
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
        configurationFocus = nil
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

    private func rememberWorkloadPageFilters() {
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

    func cronScheduleChangeBlock(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if readOnly { return studioText("此 Context 已启用只读模式。") }
        if batchMode { return studioText("请在批量操作菜单中修改调度。") }
        if deniedCronScheduleChanges.contains(row.reference) { return studioText("缺少修改 CronJob 的权限。") }
        if unverifiedCronSchedules.contains(row.reference) { return studioText("调度状态待确认") }
        if resourceMutation != nil { return studioText("正在核对调度变更…") }
        if !canChangeCronSchedule(row, in: connection) { return studioText("请刷新并核对资源。") }
        return nil
    }

    func presentCronScheduleChange(_ row: DesktopResourceRow, enabled: Bool, in connection: DesktopConnection) {
        presentCronScheduleMutation(enabled ? .resumeCronJob : .suspendCronJob, for: row, in: connection)
    }

    private func presentCronScheduleMutation(_ action: ResourceMutation, for row: DesktopResourceRow, in connection: DesktopConnection) {
        guard action.applies(to: row), cronScheduleChangeBlock(for: row, in: connection) == nil else { return }
        resourceMutation = .init(action: action, target: .init(connection: connection, resource: row.reference),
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
        case .activity(let id): activityDetailRequest = .init(recordID: id)
        default: break
        }
        sessionIssueDetail = target
        showSessions(target.tab)
        return true
    }

    func showLatestActivityFailure() {
        guard let latest = maintenance.records.filter(\.failed).max(by: { $0.date < $1.date }) else { return }
        showSessionIssue(.activity(latest.id))
    }

    func dismissSessionIssue() {
        sessionIssueDetail = nil
        activityDetailRequest = nil
    }

    private func aiScope(for pod: DesktopResourceReference, connection: DesktopConnection) -> AIPodScope? {
        guard shows(.aiAssistant), !closed, connection == self.connection, inventoryAccess.authenticationIssue == nil,
              pod.kind.aiResourceTitle != nil, showsResource(pod.kind), pod.uid?.isEmpty == false,
              KubernetesResourceKind.validName(pod.name) else { return nil }
        if pod.kind.clusterScoped {
            guard pod.namespace.isEmpty, pod.kind != .namespaces || namespace.contains(pod.name) else { return nil }
        } else {
            guard Self.validNamespace(pod.namespace), namespace.contains(pod.namespace) else { return nil }
        }
        return .init(connection: connection, workspaceNamespace: namespace, pod: pod)
    }

    func canDiagnose(_ row: DesktopResourceRow) -> Bool {
        guard let connection else { return false }
        let target = row.eventDetail?.target ?? row.reference
        return aiScope(for: target, connection: connection) != nil
    }

    func diagnose(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        let target = row.eventDetail?.target ?? row.reference
        guard let scope = aiScope(for: target, connection: connection) else { return }
        aiAssistant.open(scope)
        showAssistant()
        aiAssistant.page = .overview
    }

    private var inspectedAIPodScope: AIPodScope? {
        guard let pod = inspectedResource, let connection else { return nil }
        return aiScope(for: pod, connection: connection)
    }

    var canAnalyzeInspectedPod: Bool {
        guard isAssistantOpen, let scope = inspectedAIPodScope else { return false }
        return scope != aiAssistant.scope || aiAssistant.expired || aiAssistant.log != nil
    }

    func analyzeInspectedPod() {
        guard canAnalyzeInspectedPod, let scope = inspectedAIPodScope else { return }
        aiAssistant.open(scope)
    }

    func canAttachLogToAssistant(_ session: DesktopLogSession) -> Bool {
        canAttachLogToAssistant(session, scope: aiAssistant.scope, expired: aiAssistant.expired)
    }

    func canAttachLogToAssistant(_ session: DesktopLogSession, scope assistantScope: AIPodScope?, expired: Bool) -> Bool {
        guard isAssistantOpen, let scope = aiScope(for: session.target, connection: session.connection) else { return false }
        return !expired && (assistantScope == nil || assistantScope == scope)
    }

    func attachLogToAssistant(_ session: DesktopLogSession, text: String, selectedLines: [Int]?) {
        guard canAttachLogToAssistant(session), logs.contains(where: { $0 === session }), session.isInScope,
              let log = session.aiEvidence(text: text, selectedLines: selectedLines) else { return }
        attachLogToAssistant(session, log: log)
    }

    func canStartLogDiagnosis(_ session: DesktopLogSession) -> Bool {
        session.isInScope && session.target.kind == .pods && aiScope(for: session.target, connection: session.connection) != nil
    }

    func attachLogToAssistant(_ session: DesktopLogSession, log: AILogEvidence) {
        guard canStartLogDiagnosis(session), logs.contains(where: { $0 === session }),
              log.sessionID == session.id, log.container == session.container, log.previous == session.previous,
              let scope = aiScope(for: session.target, connection: session.connection) else { return }
        aiAssistant.open(scope, log: log)
        showAssistant()
    }

    func showAssistant() {
        guard shows(.aiAssistant), !closed else { return }
        closeCommandHistory()
        sessionPaneExpanded = false
        if !showingAssistant {
            sessionTab = .logs
            showingAssistant = true
        }
        selectAssistantTab()
        if aiAssistant.scope == nil { analyzeInspectedPod() }
    }

    func selectAssistantTab() {
        guard isAssistantOpen, !assistantTabSelected else { return }
        assistantTabSelected = true
    }

    func hideAssistant() {
        if showingAssistant { showingAssistant = false }
        if assistantTabSelected { assistantTabSelected = false }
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

    func revealAIPreviousLog(_ scope: AIPodScope, container: String) async -> Bool {
        guard scope.isPod, canRevealAIScope(scope),
              let row = try? await DesktopResourceReader.row(scope.pod, in: scope.connection),
              !Task.isCancelled, canRevealAIScope(scope),
              let pod = row.pod, pod.containers.contains(where: { $0.name == container && $0.restarts > 0 }) else { return false }
        startLog(connection: scope.connection, row: row, pod: pod, container: container, previous: true, range: nil)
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
        if sessionsVisible || isAssistantOpen {
            hideSessions()
        } else {
            sessionsVisible = true
        }
    }

    func hideSessions() {
        hideAssistant()
        sessionsVisible = false
        sessionPaneExpanded = false
        forwardDetailID = nil
        dismissSessionIssue()
    }

    func sessionLaunchIssue(for target: MaintenanceTarget? = nil, requiresWritableContext: Bool = true) -> String? {
        if requiresWritableContext, readOnly { return ConfigurationFailure.readOnly.localizedDescription }
        guard !closed, let connection else { return studioText("请先选择 Kubernetes Context。") }
        guard let target else { return nil }
        if target.connection != connection || !namespace.contains(target.resource.namespace) {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    func selectedSessionTarget(for launch: DesktopSessionLaunch) -> DesktopResourceRow? {
        guard hasResourceBrowser, foundInspection == nil, relationInspection == nil, !isShowingBatchArchive,
              hasVisibleInventory, let row = selectedRow, launch.supports(row) else { return nil }
        return row
    }

    @discardableResult
    func presentSession(_ launch: DesktopSessionLaunch, for row: DesktopResourceRow,
                        connection: DesktopConnection, namespace: DesktopNamespace) -> Bool {
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard namespace == self.namespace, sessionLaunchIssue(for: target, requiresWritableContext: launch.requiresWritableContext) == nil,
              launch.supports(row) else { return false }
        switch launch {
        case .logs(let container, let previous):
            guard inventoryAccess.authenticationIssue == nil, let pod = row.pod,
                  container == nil || container == "" || pod.containers.contains(where: { $0.name == container }) else { return false }
            startLog(connection: connection, row: row, pod: pod, container: container, previous: previous, range: nil)
        case .forward:
            maintenanceRequest = .init(action: .forward, target: target, workspaceNamespace: namespace)
        case .container(let operation):
            setContainerRequest(operation, target: target, pod: row.pod)
        }
        return true
    }

    func presentContainer(_ action: DesktopContainerOperation, for row: DesktopResourceRow, container: String? = nil) {
        guard let connection, hasVisibleInventory, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard sessionLaunchIssue(for: target) == nil else { return }
        setContainerRequest(action, target: target, pod: row.pod, container: container)
    }

    func hasCurrentPodIdentity(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        guard !closed, self.connection == connection, inventoryAccess.authenticationIssue == nil,
              row.reference.kind == .pods, row.pod != nil, row.reference.uid?.isEmpty == false else { return false }
        let target = row.reference
        if hasListedPodIdentity(row, in: connection) { return true }
        return (foundInspection?.connection == connection && foundInspection?.row?.reference == target)
            || (relationInspection?.connection == connection && relationInspection?.row?.reference == target)
            || (xrayRequest?.connection == connection && xrayRow?.reference == target)
            || (isCatalogInspectorVisible && relationInspection == nil && catalogInspection?.specializedRow?.reference == target)
    }

    func hasListedPodIdentity(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        self.connection == connection && hasVisibleInventory && row.reference.uid?.isEmpty == false
            && rows.contains { $0.reference == row.reference }
    }

    func podOperationIssue(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if let issue = sessionLaunchIssue(for: .init(connection: connection, resource: row.reference)) { return issue }
        if !hasCurrentPodIdentity(row, in: connection) { return ResourceMutationFailure.targetChanged.localizedDescription }
        return nil
    }

    func podTerminalLaunchIssue(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if let issue = podOperationIssue(for: row, in: connection) { return issue }
        if row.pod?.containers.contains(where: \.isRunning) != true { return studioText("Pod 中没有运行的容器。") }
        return nil
    }

    func copyPodManifest(_ row: DesktopResourceRow, in connection: DesktopConnection, copy: @escaping (String) -> Void) {
        guard hasCurrentPodIdentity(row, in: connection) else { return }
        let access = inventoryAccess.identity
        Task {
            do {
                let yaml = try await DesktopResourceReader.podYAML(row.reference, in: connection)
                guard inventoryAccess.identity == access, hasCurrentPodIdentity(row, in: connection) else { return }
                copy(yaml)
            } catch {
                if inventoryAccess.identity == access, hasCurrentPodIdentity(row, in: connection) {
                    podActionError = error.localizedDescription
                }
            }
        }
    }

    func presentPodForward(_ row: DesktopResourceRow, in connection: DesktopConnection, port: PodResult.DeclaredPort? = nil) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        if let port, !port.canForward || row.pod?.declaredPorts.contains(port) != true { return }
        maintenanceRequest = .init(action: .forward, target: .init(connection: connection, resource: row.reference),
                                   input: .forward(local: "", remote: port.map { String($0.number) } ?? ""), workspaceNamespace: namespace)
    }

    func presentPodDeletion(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        resourceMutation = .init(action: .delete, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace)
    }

    func presentPodRebuild(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        podRebuild = .init(target: .init(connection: connection, resource: row.reference), workspaceNamespace: namespace)
    }

    func presentPodWorkloadRestart(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        maintenanceRequest = .init(action: .restart, target: .init(connection: connection, resource: row.reference),
                                   workspaceNamespace: namespace)
    }

    func enterPod(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard pendingPodTerminal == nil, podOperationIssue(for: row, in: connection) == nil, let pod = row.pod else { return }
        let running = pod.containers.filter(\.isRunning).map(\.name)
        guard let first = running.first else { return }
        let chosen = pod.defaultContainer.flatMap { running.contains($0) ? $0 : nil } ?? first
        let request = DesktopContainerRequest(action: .shell, target: .init(connection: connection, resource: row.reference),
                                              namespace: namespace, containers: running, initialContainer: chosen,
                                              choosesRunningContainers: true)
        podTerminalIssue = nil
        if pod.containers.count > 1 {
            containerRequest = request
            return
        }
        pendingPodTerminal = request
        showSessions(.terminal)
        podTerminalTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if pendingPodTerminal?.id == request.id {
                    pendingPodTerminal = nil
                    podTerminalTask = nil
                }
            }
            do {
                try await startContainerSession(request, container: chosen, activatePane: false) {
                    guard self.pendingPodTerminal?.id == request.id, request.namespace == self.namespace,
                          self.podOperationIssue(for: row, in: connection) == nil else { throw CancellationError() }
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, pendingPodTerminal?.id == request.id else { return }
                podTerminalIssue = (request, error.localizedDescription)
                maintenance.record(request.action.title, target: request.target, detail: error.localizedDescription, failed: true)
            }
        }
    }

    func startContainerSession(_ request: DesktopContainerRequest, container: String, activatePane: Bool = true,
                               validate: () throws -> Void) async throws {
        try validate()
        let row = try await request.readAuthorizedPod()
        try Task.checkCancellation()
        try validate()
        guard let current = row.pod?.containers.first(where: { $0.name == container }), current.isRunning else {
            throw DesktopReadError(studioText("目标容器未运行或已被替换。"))
        }
        let useDefaultPrompt = try await request.action.canUseDefaultPrompt(for: request.target, container: current)
        try Task.checkCancellation()
        try validate()
        let session = DesktopContainerSession(request: request, container: container, maintenance: maintenance)
        try session.start(in: current, useDefaultPrompt: useDefaultPrompt)
        if podTerminalIssue?.request.id == request.id { dismissPodTerminalIssue() }
        addContainerSession(session, activatePane: activatePane)
    }

    private func cancelPendingPodTerminal() {
        podTerminalTask?.cancel()
        podTerminalTask = nil
        pendingPodTerminal = nil
        podTerminalIssue = nil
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
                                 containers: request.containers, initialContainer: session.container,
                                 choosesRunningContainers: request.choosesRunningContainers)
    }

    func retryFailedPodTerminal() {
        guard let request = podTerminalIssue?.request, request.namespace == namespace,
              sessionLaunchIssue(for: request.target) == nil else { return }
        containerRequest = request
    }

    func dismissPodTerminalIssue() {
        podTerminalIssue = nil
    }

    func retryForwardSession(_ session: ForwardSession) {
        guard session.state.failed, sessionLaunchIssue(for: session.target) == nil else { return }
        maintenanceRequest = .init(action: .forward, target: session.target,
                                   input: .forward(local: session.ports.local.map(String.init) ?? "", remote: session.ports.remote,
                                                   browserScheme: session.ports.browserScheme),
                                   workspaceNamespace: namespace, replacingFailedForward: session.id)
    }

    func addContainerSession(_ session: DesktopContainerSession, activatePane: Bool = true) {
        containerSessions.append(session)
        activeContainerSession = session.id
        if activatePane { showSessions(.terminal) }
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
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              row.reference.kind.configurationKind != nil, Self.validNamespace(row.namespace),
              namespace.contains(row.namespace),
              rows.contains(where: { $0.id == row.id }) else { return }
        configurationEdit = .init(connection: connection, reference: row.reference, workspaceNamespace: namespace,
                                  action: action)
    }

    var configurationCreationBlock: String? {
        if readOnly { return studioText("此 Context 已启用只读模式。") }
        return inventoryAccess.authenticationIssue
    }

    func presentConfigurationCreation() {
        guard !closed, let connection, hasResourceBrowser, !batchMode, configurationEdit == nil,
              kind.configurationKind != nil, configurationCreationBlock == nil else { return }
        configurationCreationMessage = nil
        configurationEdit = .init(connection: connection, reference: nil, workspaceNamespace: namespace, action: .create(kind))
    }

    func configurationIsCurrent(_ edit: DesktopConfigurationEdit) -> Bool {
        !closed && connection == edit.connection && namespace == edit.workspaceNamespace
            && kind == edit.kind && configurationEdit?.id == edit.id
    }

    func canEditSelectedConfiguration(_ reference: DesktopResourceReference, in connection: DesktopConnection,
                                      namespace: DesktopNamespace) -> Bool {
        !closed && !readOnly && hasVisibleInventory && isInspectorVisible && !sessionPaneExpanded
            && configurationEdit == nil && self.connection == connection && self.namespace == namespace
            && namespace.contains(reference.namespace) && Self.validNamespace(reference.namespace)
            && kind == reference.kind && reference.kind.configurationKind != nil && reference.uid != nil
            && (inspectorTab == .data || inspectorTab == .overview)
            && selectedRow?.reference == reference && relationInspection == nil && foundInspection == nil && xrayRequest == nil
    }

    func completeConfiguration(_ edit: DesktopConfigurationEdit, reference: DesktopResourceReference,
                               key: ConfigurationKey?, createdTLS: Bool = false) {
        guard configurationIsCurrent(edit), reference.kind == edit.kind, namespace.contains(reference.namespace) else { return }
        configurationEdit = nil
        let action: String
        if let creationKind = edit.creationKind?.configurationKind {
            let searchWasCleared = !resourceSearch.matches([reference.name])
            if searchWasCleared {
                search = ""
                searchMode = .contains
                invertSearch = false
            }
            warningsOnly = false
            applyLabels("")
            restoringNavigation = nil
            navigationIssue = nil
            pendingSelection = reference
            pendingSelectionTab = .data
            if !compactResourceLayout { inspectSelection() }
            let target = "\(reference.namespace) / \(reference.name)"
            configurationCreationMessage = studioText("已创建 \(target)。")
                + (searchWasCleared ? " " + studioText("已清除搜索以显示新资源。") : "")
            action = createdTLS ? studioText("新建 TLS Secret") : studioText("新建 ") + creationKind.title
        } else if case .removeKey = edit.action {
            action = studioText("删除键")
        } else {
            action = studioText("编辑配置")
        }
        configurationDidSave(reference, in: edit.connection, key: key, action: action)
    }

    func configurationDidSave(_ reference: DesktopResourceReference, in connection: DesktopConnection,
                              key: ConfigurationKey?, action: String = studioText("编辑配置")) {
        if let key {
            inspectorTab = .data
            configurationFocus = .init(connection: connection, reference: reference, key: key)
        }
        let target = MaintenanceTarget(connection: connection, resource: reference)
        maintenance.record(action, target: target, detail: studioText("已保存"), failed: false)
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
        guard batchMode, !readOnly, hasVisibleInventory, row.reference.uid?.isEmpty == false,
              batchSelection.selectableIDs.contains(row.id),
              rows.contains(where: { $0.reference == row.reference }) else { return }
        batchAnchor = row.id
        if enabled { batchMarks.insert(row.id) } else { batchMarks.remove(row.id) }
    }

    func clearBatchMarks() {
        batchAnchor = nil
        if !batchMarks.isEmpty { batchMarks.removeAll() }
    }

    func markVisibleBatchRows() {
        guard batchMode, !readOnly, hasVisibleInventory else { return }
        batchMarks.formUnion(batchSelection.selectableIDs)
    }

    func markBatchSelection(throughRange: Bool) -> Bool {
        guard batchMode, !readOnly, hasVisibleInventory, let selection else { return false }
        let selectable = batchSelection.selectableIDs
        let visible = visibleRows.filter { selectable.contains($0.id) }
        guard let index = visible.firstIndex(where: { $0.id == selection }) else { return false }
        if throughRange, let anchor = visible.firstIndex(where: { $0.id == batchAnchor }) {
            batchMarks.formUnion(visible[min(anchor, index)...max(anchor, index)].map(\.id))
        } else {
            mark(visible[index], enabled: throughRange || !batchMarks.contains(selection))
        }
        return true
    }

    var batchSelection: BatchResourceSelection {
        .init(marks: batchMarks, visibleRows: visibleRows,
              matchingIDs: isBatchPage ? batchOutline.matchingIDs : nil)
    }

    func presentBatch(_ action: BatchAction, includingHidden: Bool = false) {
        guard batchMode, !readOnly, batchRequest == nil, let connection, hasVisibleInventory else { return }
        // Keep the target list fixed so changes in the live table cannot add unreviewed resources.
        let selection = batchSelection
        let targets = selection.targets(for: action, in: rows, includingHidden: includingHidden)
        guard !targets.isEmpty else { return }
        let hidden = targets.filter { target in
            guard let uid = target.uid else { return false }
            return !selection.selectableIDs.contains(uid)
        }
        batchRequest = .init(action: action, connection: connection, namespace: namespace, resources: targets,
                             hiddenResources: Set(hidden), excludedParentCount: selection.excludedParentCount)
    }

    func presentNodeMaintenance(_ action: NodeMaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory,
              row.reference.kind == .nodes, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        nodeMaintenance = .init(action: action, target: .init(connection: connection, resource: row.reference))
    }

    var canCreateClusterNamespace: Bool {
        !closed && !changingContext && !readOnly && hasResourceBrowser && kind == .namespaces
            && configuredNamespaces.isEmpty && connection != nil
    }

    func canEditClusterResource(_ mode: ClusterResourceEditMode, row: DesktopResourceRow,
                                quota: DesktopResourceQuota? = nil) -> Bool {
        let target = quota?.reference ?? row.reference
        return !closed && !changingContext && !readOnly && hasResourceBrowser && hasVisibleInventory
            && !batchMode && row.reference.kind == kind && selectedRow?.reference == row.reference
            && target.uid?.isEmpty == false && mode.allows(target) && !row.namespaceTerminating
            && (target.namespace.isEmpty || canSelectNamespace(target.namespace))
            && (quota == nil || (kind == .namespaces && row.reference.name == target.namespace))
    }

    func presentClusterEdit(_ mode: ClusterResourceEditMode, row: DesktopResourceRow, quota: DesktopResourceQuota? = nil) {
        guard let connection, canEditClusterResource(mode, row: row, quota: quota) else { return }
        resourceMutation = .init(action: .editYAML, target: .init(connection: connection, resource: quota?.reference ?? row.reference),
                                 workspaceNamespace: namespace, clusterEditMode: mode)
    }

    func presentResourceMutation(_ action: ResourceMutation, for row: DesktopResourceRow,
                                 ingressFocus: IngressEditFocus? = nil) {
        if action.changesCronSchedule, let connection {
            presentCronScheduleMutation(action, for: row, in: connection)
            return
        }
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              action.applies(to: row), rows.contains(where: { $0.reference == row.reference }),
              row.reference.kind.clusterScoped || namespace.contains(row.namespace) else { return }
        resourceMutation = .init(action: action, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace, ingressFocus: ingressFocus)
    }

    func isCurrent(_ mutation: ResourceMutationRequest) -> Bool {
        guard !closed, resourceMutation?.id == mutation.id, connection == mutation.target.connection else { return false }
        if mutation.customResourceEditMode != nil {
            return canEditInspectedCustomResource(mutation.target.resource) && namespace == mutation.workspaceNamespace
        }
        if let mode = mutation.clusterEditMode, let row = selectedRow, namespace == mutation.workspaceNamespace {
            let resource = mutation.target.resource
            switch mode {
            case .quota:
                return hasResourceBrowser && hasVisibleInventory && !changingContext && !readOnly
                    && kind == .namespaces && !row.namespaceTerminating && row.reference.name == resource.namespace
                    && canSelectNamespace(resource.namespace) && mode.allows(resource)
            case .labels, .autoscaler:
                return row.reference == resource && canEditClusterResource(mode, row: row)
            }
        } else if mutation.clusterEditMode != nil { return false }
        return mutation.target.resource.kind.clusterScoped || namespace == mutation.workspaceNamespace
    }

    private func dismissCustomResourceMutation() {
        if resourceMutation?.customResourceEditMode != nil, !editorSession.protects(resourceMutation?.id) { resourceMutation = nil }
    }

    private func canEditInspectedCustomResource(_ reference: DesktopResourceReference) -> Bool {
        guard isCatalogInspectorVisible, let catalogInspection, catalogInspection.target.row?.reference == reference else {
            return false
        }
        return catalogAllowsEditing(catalogInspection.target, requested: catalogInspection.allowEditing)
    }

    func presentCustomResourceMutation(for row: DesktopResourceRow, mode: CustomResourceEditMode) {
        guard let connection, canEditInspectedCustomResource(row.reference) else { return }
        resourceMutation = .init(action: .editYAML, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace, customResourceEditMode: mode)
    }

    func presentMaintenance(_ action: MaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              action.supports(row.reference.kind), rows.contains(where: { $0.id == row.id }) else { return }
        maintenanceRequest = MaintenanceRequest(action: action, target: .init(connection: connection, resource: row.reference),
                                                workspaceNamespace: namespace)
    }

    func presentForwardPreset(_ preset: DesktopForwardPreset, workbench: WorkbenchModel) async throws {
        guard let connection, preset.scope == connection.environmentScope,
              !workbench.isReadOnly(connection), matches(connection, workbench: workbench),
              namespace.contains(preset.namespace),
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
                                       input: .forward(local: preset.local, remote: preset.remote, browserScheme: preset.browserScheme),
                                       workspaceNamespace: originalNamespace)
        } catch {
            if !Task.isCancelled {
                maintenance.record(MaintenanceAction.forward.title, target: .init(connection: connection, resource: reference),
                                   detail: error.localizedDescription, failed: true)
            }
            throw error
        }
    }

    func presentTerminal(_ preset: CommandPreset, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory, let kind = row.reference.kind.presetKind,
              row.reference.uid != nil, rows.contains(where: { $0.reference == row.reference }) else { return }
        terminalAction = DesktopTerminalAction(preset: preset, connection: connection,
                                               namespace: row.namespace, resource: .init(kind: kind, name: row.reference.name),
                                               containers: row.pod?.containers.map(\.name) ?? [], reference: row.reference)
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

    func restartLocalTerminal() {
        guard !closed else { return }
        localTerminal?.restart { [weak self] in self?.startLocalTerminal() }
    }

    private func synchronizeLocalTerminal() {
        localTerminal?.synchronize(connection: connection, namespace: namespace, readOnly: readOnly)
    }

    func navigate(to resource: DesktopResourceReference, remember: Bool = false, awaitingRefresh: Bool = false) {
        guard showsResource(resource.kind) else { return }
        guard canNavigate(toNamespace: resource.namespace) else {
            navigationIssue = studioText("此命名空间不在当前 Context 的配置中。")
            return
        }
        if remember { rememberNavigation() }
        restoringNavigation = nil
        navigationIssue = nil
        setKind(resource.kind)
        if !resource.namespace.isEmpty, namespace != .named(resource.namespace) {
            setNamespace(.named(resource.namespace), source: .resourceNavigation)
        }
        clearNavigationFilters()
        pendingSelection = resource
        inspectSelection()
        selectPending(reportMissing: !awaitingRefresh && filledRequest == request)
    }

    func openNamespaceEvents(_ name: String) {
        guard kind == .namespaces, showsResource(.events), canSelectNamespace(name) else { return }
        rememberNavigation()
        restoringNavigation = nil
        setKind(.events)
        setNamespace(.named(name), source: .resourceNavigation)
        clearNavigationFilters()
    }

    @discardableResult
    func openMenuBarResources(_ route: MenuBarResourceRoute, scope: KubernetesLookupScope) -> Bool {
        guard connection == scope.connection, namespace == .named(scope.namespace), showsResource(route.kind) else { return false }
        if kind != route.kind || warningsOnly != route.warningsOnly { rememberNavigation() }
        restoringNavigation = nil
        setKind(route.kind)
        setBatchMode(false)
        clearNavigationFilters()
        warningsOnly = route.warningsOnly && route.kind == .events
        menuBarRouteRevision &+= 1
        return true
    }

    var hasActiveListFilters: Bool {
        !search.isEmpty || searchMode != .contains || invertSearch || warningsOnly || !labelSelector.isEmpty
            || relatedOwner != nil || !podStatusFilters.isEmpty || !workloadStatusFilters.isEmpty
            || !batchStatusFilters.isEmpty || serviceTypeFilter != nil || (kind == .replicasets && replicaOwnershipFilter != nil)
            || (usesPVCWorkbench && pvcFilter != nil)
    }

    var warningsHideSearchResults: Bool {
        guard warningsOnly, !search.trimmed.isEmpty, !resourceSearch.isInvalid, kind == .pods,
              matchingPodRows.isEmpty else { return false }
        let query = resourceSearch
        return rows.contains {
            matchesResourceFilters($0, search: query, includesWarningsFilter: false)
                && (podStatusFilters.isEmpty || podStatusFilters.contains(DesktopPodState($0)))
        }
    }

    func resetListFilters() {
        clearRelatedOwner()
        clearNavigationFilters()
        if usesPVCWorkbench { pvcFilter = nil }
    }

    // Local filters do not cause a list read. Invalidate an ordinary selection immediately,
    // without moving actions to the first match or disturbing a separate Finder preview.
    private func reconcileFilteredSelection() {
        guard hasResourceBrowser, hasVisibleInventory, !kind.hasClusterWorkbench,
              foundInspection == nil, relationInspection == nil, pendingSelection == nil,
              let row = selectedRow else { return }
        if usesPVCWorkbench {
            if !visiblePVCs.contains(where: { $0.row.id == row.id }) { selection = nil }
        } else if !matchesResourceFilters(row, search: resourceSearch)
            || (kind == .pods && !podStatusFilters.isEmpty && !podStatusFilters.contains(DesktopPodState(row))) {
            if kind == .pods { podListIdentity = UUID() }
            selection = nil
        }
    }

    private func clearNavigationFilters() {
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

    private func rememberNavigation(preservingRelation: Bool = false) {
        guard let request, let selected = selectedRow?.reference else { return }
        let inspection = preservingRelation ? relationInspection : nil
        let focus = inspection?.target ?? selected
        let state = activeWorkloadInspector.flatMap { $0.resource == focus ? $0 : nil }
        history.append(.resource(.init(request: request, namespaceSource: namespaceSource,
                             resource: selected, search: search, searchMode: searchMode, invertSearch: invertSearch,
                             warningsOnly: warningsOnly, podStatuses: podStatusFilters,
                             batchStatuses: batchStatusFilters, workloadStatuses: workloadStatusFilters,
                             serviceType: serviceTypeFilter,
                             replicaOwnership: kind == .replicasets ? replicaOwnershipFilter : nil,
                             sortOrder: sortOrder, tab: inspectorTab, workloadInspector: state,
                             expandedDeployments: expandedDeployments, relationInspection: inspection,
                             relationHistory: inspection == nil ? [] : relationHistory)))
        canNavigateBack = true
    }

    func navigateBack() {
        guard let destination = history.popLast() else { return }
        canNavigateBack = !history.isEmpty
        if case .pulse = destination {
            showPulse()
            return
        }
        guard case .resource(let step) = destination, connection == step.request.connection else { return }
        let source: NamespaceSource = step.namespaceSource == .fromMenuBar ? .fromMenuBar : .resourceNavigation
        if namespace != step.request.namespace, !setNamespace(step.request.namespace, source: source) {
            navigationIssue = studioText("此命名空间不在当前 Context 的配置中。")
            return
        }
        setKind(step.request.kind)
        applyLabels(step.request.selector)
        if relatedOwner != step.request.owner {
            relatedOwner = step.request.owner
            clearResult()
        }
        search = step.search
        searchMode = step.searchMode
        invertSearch = step.invertSearch
        warningsOnly = step.warningsOnly
        podStatusFilters = step.podStatuses
        batchStatusFilters = step.batchStatuses
        workloadStatusesByKind[kind] = step.workloadStatuses
        serviceTypeFilter = step.serviceType
        if kind == .replicasets { replicaOwnershipFilter = step.replicaOwnership }
        if kind == .deployments { expandedDeployments = step.expandedDeployments }
        sortOrder = step.sortOrder
        navigationIssue = nil
        inspectSelection()
        restoringNavigation = step
        pendingSelection = step.resource
        selectPending(reportMissing: filledRequest == request)
    }

    func openCustomResources() {
        openAuxiliary(.customResources(.init(scope: .custom)))
    }

    private func resetResourceNavigation() {
        navigationIssue = nil
        history = []
        canNavigateBack = false
        restoringNavigation = nil
        if case .discovered = kind {
            if isShowingCustomResources { changeKind(.pods, preservingPage: true) }
            else { setKind(.pods) }
        }
        previousKinds = []
    }

    func showPods(for owner: DesktopResourceReference, selecting pod: DesktopResourceReference? = nil,
                  from source: DesktopResourceReference? = nil) {
        guard showsResource(.pods), owner.uid?.isEmpty == false,
              source == nil || inspectedResource == source,
              pod.map({ $0.kind == .pods && $0.namespace == owner.namespace && $0.uid?.isEmpty == false }) ?? true
        else { return }
        guard canNavigate(toNamespace: owner.namespace) else {
            navigationIssue = studioText("此命名空间不在当前 Context 的配置中。")
            return
        }
        if owner == selectedRow?.reference || kind.hasReplicaWorkbench || kind == .pods {
            rememberNavigation(preservingRelation: true)
        }
        if kind == .pods { rememberWorkloadPageFilters() }
        setKind(.pods)
        if namespace != .named(owner.namespace) { setNamespace(.named(owner.namespace), source: .resourceNavigation) }
        relatedOwner = owner
        labelSelector = ""
        search = ""
        searchMode = .contains
        invertSearch = false
        warningsOnly = false
        clearPodStatusFilters()
        clearResult()
        restoringNavigation = nil
        navigationIssue = nil
        pendingSelection = pod
        if pod != nil {
            relatedPodTarget = pod
            inspectSelection(tab: .overview)
            selectPending(reportMissing: filledRequest == request)
        }
    }

    func openXRay(_ row: DesktopResourceRow) {
        guard let connection, hasVisibleInventory, rows.contains(where: { $0.reference == row.reference }) else { return }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeAuxiliary()
        let request = DesktopXRayRequest(connection: connection, namespace: namespace, root: row.reference)
        xrayRequest = request
        xraySelection = row.reference
        xrayRow = row
        xrayIssue = nil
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
        func isCurrent() -> Bool {
            !Task.isCancelled && xrayRequest == request && xraySelection == resource
        }
        do {
            let row = try await readResourceDetail(resource, in: request.connection, remainsRelevant: isCurrent)
            guard isCurrent() else { return }
            xrayRow = row
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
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
        discardPulseReturn()
        pulseHomeRevision &+= 1
        showPulse()
    }

    private func showPulse() {
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeRBACSubjects()
        closeAuxiliary()
        showingPulse = true
    }

    private func discardPulseReturn() {
        history.removeAll {
            if case .pulse = $0 { return true }
            return false
        }
        let canReturn = !history.isEmpty
        if canNavigateBack != canReturn { canNavigateBack = canReturn }
    }

    func openPulseResources(_ kind: DesktopResourceKind, in scope: DesktopPulseScope,
                            selecting resource: DesktopResourceReference? = nil) {
        guard isShowingPulse, scope == pulseScope, showsResource(kind), let namespace = scope.namespace(for: kind),
              inventoryAccess.allows(.list(kind, namespace: namespace)) else { return }
        if let resource {
            guard resource.kind == kind, kind.clusterScoped || resource.namespace == scope.namespace else { return }
        }
        setBatchMode(false)
        if let resource {
            navigate(to: resource)
        } else {
            setKind(kind)
            clearNavigationFilters()
            if kind == .jobs { batchStatusFilters = Set(DesktopBatchStatus.allCases).subtracting(DesktopBatchStatus.schedules) }
            if kind == .cronjobs { batchStatusFilters = Set(DesktopBatchStatus.schedules) }
            if kind == .events { warningsOnly = true }
        }
        history.append(.pulse)
        canNavigateBack = true
    }

    func openAuxiliary(_ page: DesktopAuxiliaryPage) {
        switch page {
        case .customResources:
            break
        case .helm, .snapshots:
            guard shows(.tools) else { return }
        }
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeRBACSubjects()
        if isShowingCustomResources { closeAuxiliary() }
        if case .customResources = page {
            catalogInspectorVisibilityOverride = nil
            inspectorTabBeforeCatalog = inspectorTab
            workloadInspectorBeforeCatalog = activeWorkloadInspector
            activeWorkloadInspector = nil
        }
        showingPulse = false
        auxiliaryRevision = UUID()
        auxiliaryPage = page
    }

    func closeAuxiliary() {
        if isShowingCustomResources {
            clearCatalogInspection()
            catalogGuide = nil
            if let inspectorTabBeforeCatalog {
                inspectorTab = inspectorTabBeforeCatalog
                self.inspectorTabBeforeCatalog = nil
            }
            activeWorkloadInspector = workloadInspectorBeforeCatalog
            workloadInspectorBeforeCatalog = nil
        }
        if auxiliaryPage != nil { auxiliaryPage = nil }
    }

    private func resetSavedCatalogOrigin() {
        if inspectorTabBeforeCatalog != nil { inspectorTabBeforeCatalog = .overview }
        workloadInspectorBeforeCatalog = nil
    }

    func toggleCommandHistory() {
        if showingCommandHistory { closeCommandHistory() } else { openCommandHistory() }
    }

    func openCommandHistory(filter: CommandHistory.Filter? = nil) {
        dismissCustomResourceMutation()
        if isShowingCustomResources {
            clearCatalogInspection()
            catalogGuide = nil
        }
        commandHistoryFilter = filter
        showingCommandHistory = true
    }

    func closeCommandHistory() {
        guard showingCommandHistory else { return }
        commandHistoryFilter = nil
        showingCommandHistory = false
    }

    func presentSnapshot(_ row: DesktopResourceRow) {
        guard shows(.tools), showsResource(row.reference.kind), let connection, row.reference.uid != nil, hasVisibleInventory,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        snapshotRequest = .init(connection: connection, namespace: namespace, resource: row.reference)
    }

    func clearRelatedOwner() {
        if relatedOwner != nil { changeKind(kind) }
    }

    func didRevealRelatedPod(_ target: DesktopResourceReference?) {
        if relatedPodTarget == target { relatedPodTarget = nil }
    }

    private func restoreListSnapshot(_ request: DesktopListRequest) {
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

    private func listDependencies(for request: DesktopListRequest) -> [DesktopInventoryAccess.Scope] {
        var scopes: [DesktopInventoryAccess.Scope] = [.list(request.kind, namespace: request.namespace)]
        if request.includesBatchResources { scopes.append(.list(.jobs, namespace: request.namespace)) }
        if request.owner?.kind == .deployments { scopes.append(.list(.replicasets, namespace: request.namespace)) }
        return scopes
    }

    func load(_ request: DesktopListRequest, revision: Int) async {
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope) else { return }
        restoreListSnapshot(request)
        watchVersion = nil
        stopWatch()
        loading = true
        defer { if current(request, revision: revision, scope: scope) { loading = false } }
        if request.includesBatchResources {
            await loadBatchResources(request, revision: revision, scope: scope)
            return
        }
        let dependencies = listDependencies(for: request).map(inventoryAccess.stamp)
        do {
            if request.owner == nil {
                _ = try await readInventory(resourceQuery(request), revision: revision)
            } else {
                let result = try await fetch(request, revision: revision)
                guard current(request, revision: revision, scope: scope),
                      dependencies.allSatisfy({ $0.isVisible(in: inventoryAccess) }) else { return }
                apply(result, request: request)
            }
            guard current(request, revision: revision, scope: scope) else { return }
            watchFailureSince = nil
            watchIssue = nil
        } catch {
            guard current(request, revision: revision, scope: scope) else { return }
            listError = error.localizedDescription
        }
    }

    private func loadBatchResources(_ request: DesktopListRequest, revision: Int, scope: UUID) async {
        let kinds: [DesktopResourceKind] = [.cronjobs, .jobs]
        let identity = inventoryAccess.identity
        let firstLoad = filledRequest != request
        var confirmed: Set<DesktopResourceKind> = []
        var issues: [DesktopResourceKind: String] = [:]
        let reads = kinds.map { ($0, false) } + (request.selector.isEmpty ? [] : [(.jobs, true)])
        await withTaskGroup(of: (DesktopResourceKind, Bool, DesktopInventoryAccess.Stamp, Result<[DesktopResourceRow], Error>).self) { group in
            for (kind, historyOnly) in reads {
                let stamp = inventoryAccess.stamp(for: .list(kind, namespace: request.namespace))
                group.addTask { @MainActor in
                    do {
                        let rows = try await self.readResourceRows(kind, in: request.connection, namespace: request.namespace,
                                                                   selector: historyOnly ? "" : request.selector, revision: revision)
                        return (kind, historyOnly, stamp, .success(rows))
                    } catch {
                        return (kind, historyOnly, stamp, .failure(error))
                    }
                }
            }
            for await (kind, historyOnly, stamp, result) in group {
                guard current(request, revision: revision, scope: scope), inventoryAccess.identity == identity else {
                    group.cancelAll()
                    return
                }
                switch result {
                case .success(let updated) where stamp.isVisible(in: inventoryAccess):
                    if kind == .jobs && (historyOnly || request.selector.isEmpty) {
                        batchJobHistoryIssue = nil
                        let runs = updated.reduce(into: [DesktopResourceReference: [DesktopResourceRow]]()) { inventory, job in
                            if let owner = job.cronJobOwner, owner.uid?.isEmpty == false, owner.namespace == job.namespace {
                                inventory[owner, default: []].append(job.sharedSummary)
                            }
                        }
                        batchRunInventory = runs.mapValues(DesktopResourceRelations.CronJobRunHistory.init(runs:))
                    }
                    if historyOnly { continue }
                    if kind == .cronjobs {
                        unverifiedCronSchedules.subtract(updated.map(\.reference))
                    }
                    confirmed.insert(kind)
                    loadedBatchKinds.insert(kind)
                    batchValidatedAt[kind] = inventoryNow()
                    let combined = rows.filter { $0.reference.kind != kind } + updated
                    let issue = kinds.compactMap { issues[$0] }.joined(separator: "\n")
                    let resolvingNavigation = pendingSelection != nil
                    apply(combined, request: request, issue: issue.isEmpty ? nil : issue, confirmedBatchKinds: confirmed)
                    if firstLoad, batchExpandedPlans.isEmpty,
                       let plan = batchOutline.plans.first(where: { !$0.runs.isEmpty }) {
                        batchExpandedPlans.insert(plan.id)
                    }
                    if !batchMode, pendingSelection == nil, pendingBatchPosition == nil,
                       (resolvingNavigation && selection == nil) || selectedRow.map(filterHidesBatchRow) == true {
                        selectBatchRow(firstBatchMatch?.id)
                    }
                case .failure(let error) where !(error is CancellationError):
                    if kind == .jobs && (historyOnly || request.selector.isEmpty) {
                        batchJobHistoryIssue = error.localizedDescription
                        batchRunInventory = nil
                    }
                    if historyOnly { continue }
                    issues[kind] = kind.title + " · " + error.localizedDescription
                    listError = kinds.compactMap { issues[$0] }.joined(separator: "\n")
                    listSnapshots[request]?.issue = listError
                default: break
                }
            }
        }
    }

    func readResourceRows(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                          selector: String = "", revision: Int? = nil) async throws -> [DesktopResourceRow] {
        let query = resourceQuery(kind, in: connection, namespace: namespace, selector: selector)
        return try await readInventory(query, revision: revision ?? self.revision).value.rows
    }

    func cachedResources(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace)
        -> DesktopInventorySnapshot<[DesktopResourceRow]>? {
        guard !closed, self.connection == connection, inventoryAccess.allows(.list(kind, namespace: namespace)) else { return nil }
        return sharedLists[resourceQuery(kind, in: connection, namespace: namespace)]
    }

    func sharedResources(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                         revision: Int, freshFor: Duration = .seconds(5), observeInspectorCache: Bool = false)
        async throws -> DesktopInventorySnapshot<[DesktopResourceRow]> {
        guard !closed, self.connection == connection, self.revision == revision else { throw CancellationError() }
        guard kind.supportsSharedSnapshot else { throw DesktopReadError(studioText("读取失败")) }
        let query = resourceQuery(kind, in: connection, namespace: namespace)
        let access = DesktopInventoryAccess.Scope.list(kind, namespace: namespace)
        let ticket = inventoryAccess.ticket(for: access)
        let maxAge = kind == .events ? min(.seconds(3), freshFor) : freshFor
        let cached = cachedResources(kind, in: connection, namespace: namespace)
        if let cached, cached.revision == revision, cached.isRecent(within: maxAge) { return cached }

        let recordObservation: (() -> Void)?
        if observeInspectorCache && kind != .events && freshFor == .seconds(5) {
            let startedAt = inventoryNow()
            let candidateAge = inspectorCacheObservation.candidateAge(for: query, ticket: ticket, at: startedAt)
            let candidateHit = cached?.revision == revision && cached?.isRecent(within: candidateAge) == true
            recordObservation = { [weak self] in
                guard let self else { return }
                inspectorCacheObservation.record(query, ticket: ticket, startedAt: startedAt, completedAt: inventoryNow(),
                                                 candidateHit: candidateHit)
            }
        } else {
            recordObservation = nil
        }
        let response = try await readInventory(query, revision: revision, onSuccessfulRead: recordObservation)
        guard connection == self.connection, revision == self.revision, inventoryAccess.ticket(for: access) == ticket else { throw CancellationError() }
        if let current = sharedLists[query], current.revision == revision, current.receivedAt >= response.receivedAt { return current }
        return response.map { $0.rows.map(\.sharedSummary) }
    }

    private func resourceQuery(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                               selector: String = "") -> DesktopListRequest {
        .init(connection: connection, namespace: kind.inventoryNamespace(namespace), kind: kind, selector: selector, owner: nil)
    }

    private func resourceQuery(_ request: DesktopListRequest) -> DesktopListRequest {
        resourceQuery(request.kind, in: request.connection, namespace: request.namespace, selector: request.selector)
    }

    private func readInventory(_ query: DesktopListRequest, revision: Int, watchSource: DesktopWatchSource? = nil,
                               onSuccessfulRead: (() -> Void)? = nil)
        async throws -> DesktopInventorySnapshot<DesktopResourceList> {
        guard !closed, connection == query.connection, self.revision == revision else { throw CancellationError() }
        let scope = DesktopInventoryAccess.Scope.list(query.kind, namespace: query.namespace)
        let ticket = inventoryAccess.ticket(for: scope)
        func isCurrentRead() -> Bool {
            !closed && !Task.isCancelled && connection == query.connection && self.revision == revision
                && inventoryAccess.ticket(for: scope) == ticket
        }
        func read() async throws -> DesktopInventorySnapshot<DesktopResourceList> {
            try await listReads.read(query, revision: revision, ticket: ticket, publish: { [weak self] snapshot in
                guard let self, isCurrentRead() else { return }
                onSuccessfulRead?()
                confirmInventoryAccess(scope)
                publishInventory(snapshot, for: query)
            }) { [weak self] in
                guard let self else { throw CancellationError() }
                try await prepareInventoryRead(query, revision: revision, scope: scope, ticket: ticket)
                if let watchSource {
                    let snapshot = try await watchSource.snapshot()
                    return .init(rows: snapshot.rows, version: snapshot.version)
                }
                return try await DesktopResourceReader.listSnapshot(query.kind, in: query.connection, namespace: query.namespace,
                                                                    selector: query.selector)
            }
        }
        do {
            var snapshot = try await read()
            guard isCurrentRead() else { throw CancellationError() }
            // A normal kubectl LIST may have joined first and returned a synthesized list without a cursor.
            if watchSource != nil && snapshot.value.version == nil { snapshot = try await read() }
            guard isCurrentRead() else { throw CancellationError() }
            return snapshot
        } catch {
            if self.revision == revision {
                recordInventoryError(error, scope: scope, ticket: ticket, in: query.connection)
            }
            throw error
        }
    }

    private func prepareInventoryRead(_ query: DesktopListRequest, revision: Int, scope: DesktopInventoryAccess.Scope,
                                      ticket: DesktopInventoryAccess.Ticket) throws {
        guard !closed, !Task.isCancelled, connection == query.connection, self.revision == revision,
              inventoryAccess.ticket(for: scope) == ticket else { throw CancellationError() }
        guard let active = request, active.owner == nil, !active.includesBatchResources,
              resourceQuery(active) == query, watchVersion != nil || watchSubscription != nil else { return }
        // Fence the stream before starting the new LIST. Delivery time cannot order Watch replay against a LIST response.
        invalidateWatchBaseline(for: active)
    }

    private func publishInventory(_ snapshot: DesktopInventorySnapshot<DesktopResourceList>, for query: DesktopListRequest) {
        func matches(_ page: DesktopListRequest) -> Bool {
            page.owner == nil && !page.includesBatchResources && resourceQuery(page) == query
        }
        let result = snapshot.map(\.rows)
        let shared: DesktopInventorySnapshot<[DesktopResourceRow]>?
        if result.value.count <= sharedLists.maxCost {
            shared = shareInventory(result, for: query)
        } else {
            sharedLists.remove(query)
            shared = nil
        }
        if let active = request, matches(active) {
            apply(result.value, request: active)
            if autoRefresh, watchAttempt != nil, let version = snapshot.value.version {
                watchSummaryTime = shared?.receivedAt
                confirmWatch(version, request: active)
            }
        }
        for page in Array(listSnapshots.keys) where page != displayedRequest && matches(page) {
            rememberList(result.value, for: page, updatedAt: snapshot.updatedAt, complete: true)
        }
    }

    func recordInventoryError(_ error: Error, scope: DesktopInventoryAccess.Scope, ticket: DesktopInventoryAccess.Ticket,
                              in connection: DesktopConnection, includeForbidden: Bool = true) {
        guard !closed, self.connection == connection, let failure = error as? DesktopReadError,
              let denial = failure.accessDenial, includeForbidden || denial == .unauthorized else { return }
        let members = scope.namespaceMembers
        if let namespace = failure.forbiddenNamespace,
           let index = members.firstIndex(where: { $0.namespace.name == namespace }) {
            let member = members[index]
            let current = inventoryAccess.ticket(for: member)
            // A change in another member invalidates an aggregate result but does not supersede this member's denial.
            guard current.identity == ticket.identity, current.scope == ticket.memberVersions[index] else { return }
            rejectInventory(member, denial: denial, issue: failure.localizedDescription)
        } else {
            guard inventoryAccess.ticket(for: scope) == ticket else { return }
            rejectInventory(scope, denial: denial, issue: failure.localizedDescription)
        }
    }

    private func confirmInventoryAccess(_ scope: DesktopInventoryAccess.Scope) {
        if !inventoryAccess.allows(scope) { inventoryAccess.confirm(scope) }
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
            let result = try await DesktopResourceReader.eventOutput(for: resource, in: connection,
                                                                     crossNamespaceScope: crossNamespaceScope)
            guard !closed, !Task.isCancelled, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: scope) == ticket else { throw CancellationError() }
            confirmInventoryAccess(scope)
            return result
        } catch {
            if !Task.isCancelled, self.revision == revision { recordInventoryError(error, scope: scope, ticket: ticket, in: connection) }
            throw error
        }
    }

    func confirmInventoryAccess(_ scope: DesktopInventoryAccess.Scope, ticket: DesktopInventoryAccess.Ticket, in connection: DesktopConnection) {
        guard !closed, self.connection == connection, inventoryAccess.ticket(for: scope) == ticket else { return }
        confirmInventoryAccess(scope)
    }

    private func rejectInventory(_ scope: DesktopInventoryAccess.Scope, denial: DesktopAccessDenial, issue: String) {
        if denial == .unauthorized && inventoryAccess.authenticationIssue != nil { return }
        inventoryAccess.reject(scope, denial: denial, issue: issue)
        if denial == .unauthorized {
            clearCatalogInspection()
            catalogGuide = nil
            resetSavedCatalogOrigin()
            listReads.cancelAll()
            metricReads.cancelAll()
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
                reconcileWorkloadSelection()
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

    private func shareInventory(_ response: DesktopInventorySnapshot<[DesktopResourceRow]>, for query: DesktopListRequest)
        -> DesktopInventorySnapshot<[DesktopResourceRow]>? {
        guard query.kind.supportsSharedSnapshot else { return nil }
        let snapshot = response.map { $0.map(\.sharedSummary) }
        sharedLists.store(snapshot, for: query, cost: snapshot.value.count)
        return snapshot
    }

    func cachedPodMetrics(in connection: DesktopConnection, namespace: DesktopNamespace)
        -> DesktopInventorySnapshot<[String: DesktopPodMetric]>? {
        guard !closed, self.connection == connection, inventoryAccess.allows(.init(resource: .podMetrics, namespace: namespace)) else { return nil }
        return sharedMetrics[.init(connection: connection, namespace: namespace)]
    }

    func sharedPodMetrics(in connection: DesktopConnection, namespace: DesktopNamespace, revision: Int)
        async throws -> DesktopInventorySnapshot<[String: DesktopPodMetric]> {
        guard !closed, self.connection == connection, self.revision == revision else { throw CancellationError() }
        let scope = MetricScope(connection: connection, namespace: namespace)
        let accessScope = DesktopInventoryAccess.Scope(resource: .podMetrics, namespace: namespace)
        let ticket = inventoryAccess.ticket(for: accessScope)
        if let cached = cachedPodMetrics(in: connection, namespace: namespace), cached.revision == revision,
           cached.isRecent(within: .seconds(5)) { return cached }
        do {
            let snapshot = try await metricReads.read(scope, revision: revision, ticket: ticket, publish: { [weak self] snapshot in
                guard let self, !closed, self.connection == connection, self.revision == revision,
                      inventoryAccess.ticket(for: accessScope) == ticket else { return }
                confirmInventoryAccess(accessScope)
                sharedMetrics.store(snapshot, for: scope, cost: snapshot.value.count)
            }) {
                try await DesktopPodMetric.list(in: connection, namespace: namespace)
            }
            guard !closed, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: accessScope) == ticket else { throw CancellationError() }
            if let current = sharedMetrics[scope], current.revision == revision, current.receivedAt >= snapshot.receivedAt { return current }
            return snapshot
        } catch {
            if self.revision == revision { recordInventoryError(error, scope: accessScope, ticket: ticket, in: connection) }
            throw error
        }
    }

    func loadMetrics(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        let access = DesktopInventoryAccess.Scope(resource: .podMetrics, namespace: request.namespace)
        let ticket = inventoryAccess.ticket(for: access)
        do {
            let values = try await sharedPodMetrics(in: request.connection, namespace: request.namespace, revision: revision).value
            guard current(request, revision: revision), inventoryAccess.ticket(for: access) == ticket else { return }
            podMetrics = values
            metricsIssue = nil
        } catch {
            guard current(request, revision: revision) else { return }
            if (error as? DesktopReadError)?.isAccessDenied == true { podMetrics = [:] }
            metricsIssue = error.localizedDescription
        }
    }

    func loadPVCInventory(_ request: DesktopListRequest, revision: Int) async {
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope), displayedRequest == request, usesPVCWorkbench else { return }
        let claims = rows
        let namespaces = Set(claims.map(\.namespace))
        // In configured aggregate scopes, a denied namespace must not hide data for the other namespaces.
        let podScopes: [DesktopNamespace] = request.namespace.configuredNames == nil
            ? [request.namespace] : namespaces.sorted().map(DesktopNamespace.named)
        var pods: [DesktopResourceRow] = []
        var podReads: [String: PVCPodRead] = [:]
        for namespace in podScopes where !claims.isEmpty {
            guard current(request, revision: revision, scope: scope) else { return }
            let access = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
            let read: PVCPodRead
            do {
                let inventory = try await readResourceRows(.pods, in: request.connection, namespace: namespace, revision: revision)
                read = .available(inventoryAccess.stamp(for: access))
                pods += inventory.filter { namespaces.contains($0.namespace) }
            } catch is CancellationError { return }
            catch {
                read = .failed((error as? DesktopReadError)?.accessDenial == .forbidden ? .podAccessDenied : .podReadFailed)
            }
            for name in namespaces where namespace.contains(name) { podReads[name] = read }
        }
        guard current(request, revision: revision, scope: scope) else { return }
        let inventory = await DesktopPVCInventory.read(claims: claims, pods: pods, in: request.connection)
        guard current(request, revision: revision, scope: scope), displayedRequest == request, usesPVCWorkbench else { return }
        pvcInventory = .init(inventory: inventory, podReads: podReads)
        reconcilePVCSelection(selectFirst: false)
    }

    func readPVCInspection(for row: DesktopResourceRow, in connection: DesktopConnection, revision: Int)
        async throws -> PVCInspection {
        let reference = row.reference
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && self.revision == revision
                && inspectedResource == reference
        }
        guard reference.kind == .persistentvolumeclaims, isCurrent() else { throw CancellationError() }
        let namespace = DesktopNamespace.named(reference.namespace)
        let access = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
        let stamp = inventoryAccess.stamp(for: access)
        let pods: [DesktopResourceRow]
        do {
            pods = try await sharedResources(.pods, in: connection, namespace: namespace, revision: revision).value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard isCurrent() else { throw CancellationError() }
            let issue: DesktopPVCMetricIssue = (error as? DesktopReadError)?.accessDenial == .forbidden
                ? .podAccessDenied : .podReadFailed
            return .init(reference: reference, claim: nil, podRead: .failed(issue))
        }
        guard isCurrent(), stamp.isVisible(in: inventoryAccess) else { throw CancellationError() }
        let inventory = await DesktopPVCInventory.read(claims: [row], pods: pods, in: connection)
        guard isCurrent() else { throw CancellationError() }
        return .init(reference: reference, claim: inventory.claims[reference], podRead: .available(stamp))
    }

    func loadServiceEndpoints(_ request: DesktopListRequest, revision: Int) async {
        let generation = listScopeGeneration
        guard request.kind == .services, current(request, revision: revision, scope: generation),
              displayedRequest == request else { return }
        let groups = Dictionary(grouping: rows.filter { $0.service?.kind != .externalName && !$0.namespace.isEmpty },
                                by: \.namespace)
        let scopes = request.namespace.configuredNames == nil ? [request.namespace]
            : groups.keys.sorted().map(DesktopNamespace.named)
        let kind = DesktopResourceRelations.endpointSlice
        var counts: [DesktopResourceReference: ServiceEndpointCount] = [:]
        for namespace in scopes {
            let members = groups.keys.filter(namespace.contains).sorted()
            guard !members.isEmpty else { continue }
            let access = DesktopInventoryAccess.Scope.list(kind, namespace: namespace)
            let stamp = inventoryAccess.stamp(for: access)
            let memberStamps = members.map { inventoryAccess.stamp(for: .list(kind, namespace: .named($0))) }
            do {
                let inventory = try await DesktopResourceRelations.readServiceEndpointInventory(in: request.connection,
                                                                                                  namespace: namespace)
                guard current(request, revision: revision, scope: generation) else { return }
                confirmInventoryAccess(access, ticket: stamp.ticket, in: request.connection)
                for (name, member) in zip(members, memberStamps) where member.isVisible(in: inventoryAccess) {
                    for row in groups[name] ?? [] {
                        counts[row.reference] = .init(readiness: inventory.readiness(for: row.reference),
                                                      scope: stamp, namespace: member)
                    }
                }
            } catch {
                guard current(request, revision: revision, scope: generation) else { return }
                recordInventoryError(error, scope: access, ticket: stamp.ticket, in: request.connection)
                if inventoryAccess.authenticationIssue != nil { break }
            }
        }
        guard current(request, revision: revision, scope: generation) else { return }
        serviceEndpointReadiness = counts
        if warningsOnly { reconcileServiceSelection(selectFirst: false) }
    }

    func loadPodReplicaSets(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        // Listing can be denied independently of Pods. Direct controller references still support grouping.
        let access = inventoryAccess.stamp(for: .list(.replicasets, namespace: request.namespace))
        guard let replicas = try? await readResourceRows(.replicasets, in: request.connection, namespace: request.namespace, revision: revision),
              current(request, revision: revision), access.isVisible(in: inventoryAccess) else { return }
        let info = DesktopPodGroup.replicaSetInfo(replicas)
        if podReplicaSets != info { podReplicaSets = info }
    }

    func loadWorkloadRelations(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind.hasReplicaWorkbench else { return }
        let counterpart: DesktopResourceKind = request.kind == .deployments ? .replicasets : .deployments
        let access = inventoryAccess.stamp(for: .list(counterpart, namespace: request.namespace))
        do {
            let inventory = try await readResourceRows(counterpart, in: request.connection, namespace: request.namespace, revision: revision)
            guard current(request, revision: revision), access.isVisible(in: inventoryAccess) else { return }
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
            if request.kind == .replicasets, (error as? DesktopReadError)?.isAccessDenied == true {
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
        let sharedQuery = resourceQuery(request.kind, in: request.connection, namespace: request.namespace, selector: request.selector)
        let access = DesktopInventoryAccess.Scope.list(request.kind, namespace: request.namespace)
        let ticket = inventoryAccess.ticket(for: access)
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope), autoRefresh,
              watchUnavailableUntil[access].map({ $0 <= inventoryNow() }) ?? true else { return false }
        restoreListSnapshot(request)
        stopWatch(keepingHealth: true)
        if watchConfirmedAt.map({ $0.duration(to: inventoryNow()) >= .seconds(60) }) == true
            || watchFailureSince.map({ $0.duration(to: inventoryNow()) >= .seconds(15) }) == true {
            invalidateWatchBaseline(for: request)
        }
        let attempt = UUID()
        watchAttempt = attempt
        func isCurrentAttempt() -> Bool {
            watchAttempt == attempt && autoRefresh && current(request, revision: revision, scope: scope)
                && inventoryAccess.ticket(for: access) == ticket
        }
        defer {
            if watchAttempt == attempt {
                loading = false
                stopWatch(keepingHealth: isCurrentAttempt())
            }
        }
        do {
            if watchVersion == nil || displayedRequest != request {
                loading = true
                _ = try await readInventory(sharedQuery, revision: revision, watchSource: source)
                guard isCurrentAttempt() else { return false }
            }
            guard let version = watchVersion else { return false }
            loading = false
            let subscription = try source.subscribe(version: version)
            let subscribedAt = inventoryNow()
            let baseline = watchBaseline
            watchSubscription = subscription
            let recoveryDeadline = watchFailureSince.map { failure in
                Task {
                    let remaining = failure.advanced(by: .seconds(15))
                    do { try await Task.sleep(for: max(.zero, inventoryNow().duration(to: remaining))) }
                    catch { return }
                    guard !Task.isCancelled, isCurrentAttempt(), baseline == watchBaseline else { return }
                    invalidateWatchBaseline(for: request)
                }
            }
            defer { recoveryDeadline?.cancel() }
            var changes: [DesktopWatchSource.Event.Change] = []
            var pendingVersion: String?
            var publishDeadline: ContinuousClock.Instant?
            var publication: Task<Void, Never>?
            defer { publication?.cancel() }

            func publishPending() {
                publication?.cancel()
                publication = nil
                publishDeadline = nil
                guard isCurrentAttempt(), baseline == watchBaseline, !subscription.isStopped,
                      subscription.invalidatingFailure == nil, let version = pendingVersion else { return }
                pendingVersion = nil
                if changes.isEmpty {
                    watchSummaryTime = sharedLists.confirm(sharedQuery, receivedAt: watchSummaryTime)
                } else {
                    let result = updatingInventory(rows, with: changes)
                    apply(result, request: request)
                    updateSharedWatchInventory(result, changes: changes, query: sharedQuery, revision: revision)
                    changes.removeAll(keepingCapacity: true)
                }
                if !watching { watching = true }
                // Only retain a cursor after the matching list and shared snapshot have been published.
                confirmWatch(version, request: request)
            }

            var receivedEvent = false
            do {
                try await withTaskCancellationHandler {
                    for try await event in subscription.events {
                        guard isCurrentAttempt(), baseline == watchBaseline else { return }
                        if let failure = subscription.invalidatingFailure { throw failure }
                        if !receivedEvent { recoveryDeadline?.cancel() }
                        receivedEvent = true
                        switch event.change {
                        case .bookmark: break
                        default: changes.append(event.change)
                        }
                        pendingVersion = event.version
                        if let deadline = publishDeadline {
                            // The timer also needs a chance to run when the stream already has buffered values.
                            if changes.count >= 128 || ContinuousClock.now >= deadline {
                                publishPending()
                                await Task.yield()
                            }
                        } else {
                            let deadline = ContinuousClock.now + .milliseconds(75)
                            publishDeadline = deadline
                            publication = Task {
                                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                                guard !Task.isCancelled else { return }
                                publication = nil
                                publishPending()
                            }
                        }
                    }
                } onCancel: {
                    subscription.stop()
                }
            } catch {
                if baseline != watchBaseline { return isCurrentAttempt() }
                if let failure = subscription.invalidatingFailure { throw failure }
                switch error as? DesktopWatchFailure {
                case .accessDenied, .overflow: break
                default: publishPending()
                }
                throw error
            }
            guard isCurrentAttempt() else { return false }
            guard baseline == watchBaseline else { return true }
            if let failure = subscription.invalidatingFailure { throw failure }
            publishPending()
            if let version = watchVersion, subscribedAt.duration(to: inventoryNow()) >= .seconds(40) {
                watching = true
                confirmWatch(version, request: request)
            } else if !receivedEvent {
                markWatchInterrupted(studioText("Watch 连接已中断。"))
            }
            return true
        } catch {
            guard isCurrentAttempt() else { return false }
            let issue = error.localizedDescription
            switch error as? DesktopWatchFailure {
            case .expired:
                invalidateWatchBaseline(for: request)
                listSnapshots[request] = nil
                sharedLists.remove(sharedQuery)
                filledRequest = nil
                return true
            case .disconnected:
                markWatchInterrupted(issue)
                return true
            case .accessDenied(.unauthorized, let issue):
                rejectInventory(access, denial: .unauthorized, issue: issue)
                return false
            case .accessDenied(.forbidden, _):
                watchUnavailableUntil = watchUnavailableUntil.filter { $0.value > inventoryNow() }
                watchUnavailableUntil[access] = inventoryNow().advanced(by: .seconds(60))
                fallthrough
            default:
                invalidateWatchBaseline(for: request)
                watchIssue = issue
                return false
            }
        }
    }

    private func markWatchInterrupted(_ issue: String) {
        watching = false
        watchIssue = issue
        if watchFailureSince == nil { watchFailureSince = inventoryNow() }
    }

    private func invalidateWatchBaseline(for request: DesktopListRequest) {
        watchBaseline = UUID()
        watchVersion = nil
        watchConfirmedAt = nil
        watchSummaryTime = nil
        watching = false
        watchSubscription?.stop()
        listSnapshots[request]?.watchVersion = nil
        listSnapshots[request]?.watchRevision = nil
    }

    private func confirmWatch(_ version: String, request: DesktopListRequest) {
        watchVersion = version
        watchConfirmedAt = inventoryNow()
        if filledRequest != request {
            filledRequest = request
            if pendingSelection != nil { selectPending(reportMissing: true) }
        }
        if watchIssue != nil { watchIssue = nil }
        if watchFailureSince != nil { watchFailureSince = nil }
        retainWatchCheckpoint(for: request)
    }

    private func retainWatchCheckpoint(for request: DesktopListRequest) {
        guard let version = watchVersion, let confirmedAt = watchConfirmedAt, request.connection == connection,
              inventoryAccess.allows(.list(request.kind, namespace: request.namespace)),
              var snapshot = listSnapshots[request] else { return }
        snapshot.storedAt = confirmedAt
        snapshot.watchVersion = version
        snapshot.watchRevision = revision
        listSnapshots[request] = snapshot
    }

    private func updatingInventory(_ rows: [DesktopResourceRow], with changes: [DesktopWatchSource.Event.Change],
                                   sharing: Bool = false) -> [DesktopResourceRow] {
        var result = rows
        if changes.count == 1, let change = changes.first {
            switch change {
            case .upsert(let row):
                let updated = sharing ? row.sharedSummary : row
                if let index = result.firstIndex(where: { $0.namespace == row.namespace && $0.name == row.name }) {
                    result[index] = updated
                } else { result.append(updated) }
            case .delete(let row): result.removeAll { $0.id == row.id }
            case .bookmark: break
            }
            return result
        }

        // Names identify a position in this resource list. A delete must also match the UID
        // so that a delayed delete for a replaced object cannot remove the new object.
        func key(_ row: DesktopResourceRow) -> String { row.namespace + "/" + row.reference.name }
        var indices = Dictionary(rows.enumerated().map { (key($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        var removed: Set<Int> = []
        for change in changes {
            switch change {
            case .upsert(let row):
                let name = key(row)
                let updated = sharing ? row.sharedSummary : row
                if let index = indices[name] {
                    result[index] = updated
                } else {
                    indices[name] = result.count
                    result.append(updated)
                }
            case .delete(let row):
                let name = key(row)
                if let index = indices[name], result[index].id == row.id {
                    indices.removeValue(forKey: name)
                    removed.insert(index)
                }
            case .bookmark: break
            }
        }
        return removed.isEmpty ? result : result.enumerated().compactMap { removed.contains($0.offset) ? nil : $0.element }
    }

    private func updateSharedWatchInventory(_ rows: [DesktopResourceRow], changes: [DesktopWatchSource.Event.Change],
                                            query: DesktopListRequest, revision: Int) {
        guard query.kind.supportsSharedSnapshot else { return }
        guard rows.count <= sharedLists.maxCost else {
            sharedLists.remove(query)
            watchSummaryTime = nil
            return
        }
        if let cached = sharedLists[query], cached.receivedAt == watchSummaryTime {
            let updated = updatingInventory(cached.value, with: changes, sharing: true)
            let snapshot = DesktopInventorySnapshot(updated, revision: revision)
            sharedLists.store(snapshot, for: query, cost: updated.count)
            watchSummaryTime = snapshot.receivedAt
        } else {
            watchSummaryTime = shareInventory(.init(rows, revision: revision), for: query)?.receivedAt
        }
    }

    private func apply(_ result: [DesktopResourceRow], request: DesktopListRequest, issue: String? = nil,
                       confirmedBatchKinds: Set<DesktopResourceKind> = []) {
        let firstLoad = filledRequest != request
        let hadSelection = selection != nil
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
        } else if usesPVCWorkbench {
            reconcilePVCSelection(selectFirst: hadSelection)
        } else if kind == .services {
            reconcileServiceSelection(selectFirst: hadSelection)
        } else if kind.hasReplicaWorkbench, firstLoad || hadSelection || !workloadStatusFilters.isEmpty
            || (kind == .replicasets && replicaOwnershipFilter != nil) {
            reconcileWorkloadSelection(selectFirst: hadSelection)
        } else if !isBatchPage {
            reconcileFilteredSelection()
        }
    }

    private func rememberList(_ rows: [DesktopResourceRow], for request: DesktopListRequest, updatedAt: Date, complete: Bool) {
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

    func canOpenLog(_ row: DesktopResourceRow) -> Bool {
        guard let connection, row.pod?.containers.isEmpty == false,
              namespace.contains(row.namespace) else { return false }
        return hasCurrentPodIdentity(row, in: connection)
    }

    func openPodRowLog(_ row: DesktopResourceRow) {
        guard let current = rows.first(where: { $0.reference == row.reference }), canOpenLog(current) else { return }
        openLog(current, container: current.pod?.defaultContainer ?? current.pod?.containers.first?.name)
    }

    func openWorkloadPodLog(_ target: DesktopResourceReference, from source: DesktopResourceReference,
                            in connection: DesktopConnection) async throws {
        let scope = DesktopInventoryAccess.Scope.list(.pods, namespace: .named(target.namespace))
        let stamp = inventoryAccess.stamp(for: scope)
        let revision = self.revision
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && self.revision == revision
                && inspectedResource == source && namespace.contains(target.namespace) && stamp.isVisible(in: inventoryAccess)
        }
        guard isCurrent(), source.kind.hasReplicaWorkbench, target.kind == .pods, target.namespace == source.namespace,
              target.uid?.isEmpty == false else { throw CancellationError() }
        let row = try await DesktopResourceReader.row(target, in: connection)
        guard isCurrent() else { throw CancellationError() }
        guard let pod = row.pod, let container = pod.defaultContainer ?? pod.containers.first?.name else {
            throw DesktopReadError(studioText("没有可选容器"))
        }
        startLog(connection: connection, row: row, pod: pod, container: container, previous: false, range: nil)
    }

    func openLog(_ row: DesktopResourceRow, container: String? = nil, previous: Bool = false, range: PodLogRange? = nil) {
        guard let connection, let pod = row.pod, canOpenLog(row) else { return }
        startLog(connection: connection, row: row, pod: pod, container: container, previous: previous, range: range)
    }

    private func startLog(connection: DesktopConnection, row: DesktopResourceRow, pod: PodResult,
                          container: String?, previous: Bool, range: PodLogRange?) {
        let session: DesktopLogSession
        if let existing = logs.first(where: { $0.connection == connection && $0.target == row.reference }) {
            session = existing
            session.change(container: container ?? session.container, previous: previous, range: range)
            if !session.running { session.start(keepingOutput: true) }
        } else {
            session = DesktopLogSession(connection: connection, target: row.reference,
                                        containers: pod.containers.map(\.name), container: container, previous: previous,
                                        range: range ?? .tail, isJobLog: row.controllerOwner?.kind == .jobs)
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
        cancelPendingPodTerminal()
        aiAssistant.close()
        clearCatalogInspection()
        clearRelationInspection()
        localTerminal?.stop()
        localTerminal = nil
        betaUpdates?.cancel()
        watchVersion = nil
        stopWatch()
        listReads.cancelAll()
        metricReads.cancelAll()
        listSnapshots.removeAll()
        sharedLists.removeAll()
        sharedMetrics.removeAll()
        connection = nil
        logs.forEach { $0.stop() }
        containerSessions.forEach { $0.stop() }
    }

    private func clearResult(preservingPage: Bool = false) {
        if let previous = displayedRequest, previous.connection == connection, selection != nil || pendingBatchPosition == nil {
            savePagePosition(for: previous) {
                $0.selection = selection
                $0.selectionKind = selectedRow?.reference.kind
            }
        }
        displayedRequest = nil
        configurationCreationMessage = nil
        relatedPodTarget = nil
        listScopeGeneration = UUID()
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

    private func updateLogScopes() {
        for log in logs {
            log.setInScope(connection == log.connection && namespace.contains(log.target.namespace))
        }
        for session in containerSessions where connection != session.request.target.connection || namespace != session.request.namespace {
            session.stop(studioText("环境已切换，终端会话已停止"))
        }
    }

    private func stopWatch(keepingHealth: Bool = false) {
        watchAttempt = nil
        watchSubscription?.stop()
        watchSubscription = nil
        if !keepingHealth && watching { watching = false }
    }

    private func current(_ pending: DesktopListRequest, revision: Int, scope: UUID? = nil) -> Bool {
        // Recheck after an await so a prior scope or refresh cannot publish over the current list.
        !closed && !Task.isCancelled && request == pending && self.revision == revision
            && (scope == nil || scope == listScopeGeneration)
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
                if !isBatchPage || refreshedBatch {
                    if !isBatchPage { selection = nil }
                    self.pendingSelection = nil
                    pendingMenuLog = nil
                    restoringNavigation = nil
                }
            }
            return
        }
        if isBatchPage { revealBatchOwner(of: row) }
        selection = row.id
        if let step = restoringNavigation {
            inspectorTab = step.tab
            if let inspection = step.relationInspection, showsResource(inspection.target.kind) {
                relationHistory = step.relationHistory
                relationInspection = inspection
            }
            activeWorkloadInspector = step.workloadInspector
        } else if let pendingSelectionTab {
            inspectorTab = pendingSelectionTab
        }
        restoringNavigation = nil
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

    private func fetch(_ request: DesktopListRequest, revision: Int) async throws -> [DesktopResourceRow] {
        async let all = readResourceRows(request.kind, in: request.connection, namespace: request.namespace,
                                         selector: request.selector, revision: revision)
        guard let owner = request.owner, let ownerUID = owner.uid else { return try await all }
        if owner.kind == .deployments {
            let replicas = try await readResourceRows(.replicasets, in: request.connection,
                                                      namespace: request.namespace, revision: revision)
            return try await DesktopResourceRelations.deploymentPods(of: owner, replicas: replicas, pods: all)
        }
        if owner.kind == .replicasets { return try await DesktopResourceRelations.workloadChildren(of: owner, among: all) }
        return try await all.filter { $0.owner?.uid == ownerUID }
    }
}
