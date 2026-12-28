import Combine
import SwiftUI

extension DesktopWorkspace {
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
        if isShowingBatchArchive { return !panes.compactResourceLayout || batchArchiveSelection != nil }
        guard connection != nil, !showingCommandHistory, !isShowingCustomResources else { return false }
        if hasResourceBrowser && batchMode && foundInspection == nil { return false }
        return panes.compactResourceLayout ? hasInspectorContent || (hasResourceBrowser && crashLoop != nil) : hasResourceBrowser || hasInspectorContent
    }

    var isInspectorVisible: Bool {
        panes.showingInspector && !panes.sessionPaneExpanded && canShowInspector
            && (!panes.compactResourceLayout || panes.compactInspectorOpen)
    }

    var isCatalogInspectorVisible: Bool {
        guard !closed, isShowingCustomResources, !showingCommandHistory, !changingContext, !panes.sessionPaneExpanded else { return false }
        return catalogInspectorVisibilityOverride ?? !panes.catalogInspectorCompactLayout
    }

    var isWorkspaceInspectorVisible: Bool { isCatalogInspectorVisible || isInspectorVisible }

    var isAssistantVisible: Bool { panes.assistantPresentation != .hidden && shows(.aiAssistant) && !closed }
    var showsAIWorkbench: Bool { isAssistantVisible && panes.assistantPresentation == .workbench }
    var showsAssistantSidebar: Bool { isAssistantVisible && !showsAIWorkbench && !panes.compactAssistantLayout }
    var assistantCoversWorkspace: Bool { isAssistantVisible && !showsAssistantSidebar }
    var showsPulseAssistant: Bool { isShowingPulse && showsAssistantSidebar }

    // The console remains mounted behind the AI page. Hidden terminals must
    // never take keyboard input, including during a compact window resize.
    var isConsoleVisible: Bool { !showingCommandHistory && panes.sessionsVisible && !assistantCoversWorkspace }
    var isSessionContentVisible: Bool { isConsoleVisible }
    var visibleSessionTab: DesktopSessionTab? { isSessionContentVisible ? sessionTab : nil }

    func updateAssistantLayout(width: CGFloat) {
        let compact = width < (panes.compactAssistantLayout ? 900 : 860)
        if panes.compactAssistantLayout != compact { panes.compactAssistantLayout = compact }
    }

    var usesResourceList: Bool {
        hasResourceBrowser && !batchMode && !panes.compactResourceLayout && isInspectorVisible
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
        revealAIOrigin()
        panes.sessionPaneExpanded = false
        guard !isShowingCustomResources else { return }
        panes.showingInspector = true
        panes.compactInspectorOpen = panes.compactResourceLayout
    }

    func closeRightPane() {
        if isShowingCustomResources {
            catalogInspectorVisibilityOverride = false
            dismissRelationInspection()
            dismissCustomResourceMutation()
            return
        }
        panes.compactInspectorOpen = false
        if !panes.compactResourceLayout { panes.showingInspector = false }
    }

    func showCatalogInspector() {
        leaveAIPage()
        guard isShowingCustomResources, !showingCommandHistory else { return }
        panes.sessionPaneExpanded = false
        catalogInspectorVisibilityOverride = true
    }

    func inspectCatalogResource(_ target: DesktopCustomResourceInspectorTarget, specializedRow: DesktopResourceRow? = nil,
                                in connection: DesktopConnection, namespace: DesktopNamespace, allowEditing: Bool) {
        guard catalogInspectionScopeIsCurrent(connection, namespace: namespace),
              catalogTargetIsInScope(target, namespace: namespace) else { return }
        panes.sessionPaneExpanded = false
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

    func catalogAllowsEditing(_ target: DesktopCustomResourceInspectorTarget, requested: Bool) -> Bool {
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
              showsResource(row.reference.kind),
              row.reference.kind.clusterScoped ? row.namespace.isEmpty : Self.validNamespace(row.namespace) else { return false }
        closeCommandHistory()
        if isShowingBatchArchive { closeBatchArchive() }
        if isShowingCustomResources { closeAuxiliary() }
        dismissRelationInspection()
        if panes.sessionPaneExpanded { panes.sessionPaneExpanded = false }
        foundInspection = .init(target: row.reference, connection: connection, row: row, loadedRevision: revision)
        inspectorTab = .overview
        showResourceInspector()
        return true
    }

    func finderResources(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                         namespace: DesktopNamespace, revision: Int) async throws -> DesktopInventorySnapshot<[DesktopResourceRow]> {
        guard showsResource(kind) else { throw CancellationError() }
        if kind.supportsSharedSnapshot {
            return try await sharedResources(kind, in: connection, namespace: namespace, revision: revision, freshFor: .seconds(12))
        }
        let request = resourceQuery(kind, in: connection, namespace: namespace)
        let response = try await readInventory(request, revision: revision)
        return response.map { $0.rows.map(\.sharedSummary) }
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
        let revision = self.revision
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && inventoryAccess.identity == identity
                && self.revision == revision && remainsRelevant()
        }
        guard isCurrent(), inventoryAccess.authenticationIssue == nil else { throw CancellationError() }
        let scope = DesktopInventoryAccess.Scope.list(resource.kind, namespace: .named(resource.namespace))
        let ticket = inventoryAccess.ticket(for: scope)
        do {
            let query = InspectionQuery(connection: connection, target: resource, namespace: scope.namespace)
            let result = try await detailReads.read(query, revision: revision, ticket: ticket) {
                try await DesktopResourceReader.row(resource, in: connection)
            }
            // Each caller checks its own navigation state and source authorization after joining.
            guard isCurrent() else { throw CancellationError() }
            // A scoped LIST denial may leave the detail open. Finish its loading state
            // without publishing an older GET or changing the independent GET permission.
            guard inventoryAccess.ticket(for: scope) == ticket else {
                throw DesktopReadError(studioText("权限不足"))
            }
            return result.value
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
        panes.compactInspectorOpen = false
    }

    func dismissFoundResource() {
        guard foundInspection != nil else { return }
        clearRelationInspection()
        foundInspection = nil
        inspectorTab = .overview
        reconcileFilteredSelection()
    }

    var relationBackTarget: DesktopResourceReference? { relationHistory.last?.source }

    var relationPath: [DesktopResourceReference] { relationHistory.map(\.source) }

    var relationBreadcrumb: String {
        relationHistory.map { $0.source.aiDisplayTarget + " · " + $0.tab.title() }.joined(separator: " › ")
    }

    var inspectedResource: DesktopResourceReference? { inspectedRow?.reference }

    var inspectedRow: DesktopResourceRow? {
        if let relationInspection { return relationInspection.row }
        if let foundInspection { return foundInspection.row }
        if xrayRequest != nil { return xrayRow }
        if isCatalogInspectorVisible { return catalogInspection?.specializedRow }
        return hasResourceBrowser ? selectedRow : nil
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
              showsResource(target.kind), KubernetesResourceName.valid(target.name, kind: target.kind),
              target.kind.clusterScoped ? target.namespace.isEmpty : Self.validNamespace(target.namespace) else { return }
        let filters = relationHistory.isEmpty && foundInspection == nil && hasResourceBrowser
            ? RelationFilters(search: search, mode: searchMode, inverted: invertSearch, warningsOnly: warningsOnly,
                              podStatuses: podStatusFilters) : nil
        let state = activeWorkloadInspector.flatMap { $0.resource == source ? $0 : nil }
        let section = aiFocus.section.flatMap { $0.source == source ? $0.value : nil }
        let raw = aiFocus.raw.flatMap { $0.source == source ? $0.format : nil }
        relationHistory.append(.init(source: source, inspection: relationInspection, tab: inspectorTab, filters: filters,
                                     workloadInspector: state, section: section, raw: raw, version: inspectedRow?.resourceVersion))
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
        reconcileFilteredSelection()
        guard shows(.aiAssistant), inspectedResource == step.source, step.source.uid?.isEmpty == false,
              inspectedRow?.resourceVersion == step.version else { return }
        if let raw = step.raw {
            aiFocus.focusOutput(raw, in: step.source)
        } else if let section = step.section {
            switch section {
            case .addresses, .ports, .endpoints, .selectors, .conditions, .resources, .references, .schedule, .jobSource:
                aiFocus.focus(section, in: step.source)
                if step.tab == .overview { aiFocus.jump = .init(source: step.source, section: section) }
            default: break
            }
        }
    }

    func dismissRelationInspection() {
        guard let root = relationHistory.first else { return }
        clearRelationInspection()
        activeWorkloadInspector = root.workloadInspector
        inspectorTab = root.tab
    }

    func clearRelationInspection() {
        relationHistory.removeAll()
        if relationInspection != nil { relationInspection = nil }
    }

    func navigate(to resource: DesktopResourceReference, remember: Bool = false, awaitingRefresh: Bool = false,
                  tab: DesktopInspectorTab? = nil) {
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
            focusNamespace(resource.namespace, source: .resourceNavigation)
        }
        clearNavigationFilters()
        pendingSelection = resource
        pendingSelectionTab = tab
        inspectSelection()
        selectPending(reportMissing: !awaitingRefresh && filledRequest == request)
    }

    func openNamespaceEvents(_ name: String) {
        guard kind == .namespaces, showsResource(.events), canSelectNamespace(name) else { return }
        rememberNavigation()
        restoringNavigation = nil
        setKind(.events)
        focusNamespace(name, source: .resourceNavigation)
        clearNavigationFilters()
    }

    @discardableResult
    func openMenuBarResources(_ route: MenuBarResourceRoute, scope: KubernetesLookupScope) -> Bool {
        guard connection == scope.connection, namespace == .named(scope.namespace), showsResource(route.kind) else { return false }
        guard route.isValid(in: scope.namespace) else { return false }
        if let target = route.selecting {
            setBatchMode(false)
            navigate(to: target, remember: true, tab: route.showEvents ? .events : route.showYAML ? .yaml : .overview)
            menuBarRouteRevision &+= 1
            return true
        }
        if kind != route.kind || warningsOnly != route.warningsOnly { rememberNavigation() }
        restoringNavigation = nil
        setKind(route.kind)
        setBatchMode(false)
        clearNavigationFilters()
        warningsOnly = route.warningsOnly && route.kind == .events
        menuBarRouteRevision &+= 1
        return true
    }

    private func rememberNavigation(preservingRelation: Bool = false) {
        guard let request, let selected = selectedRow?.reference else { return }
        let inspection = preservingRelation ? relationInspection : nil
        let focus = inspection?.target ?? selected
        let state = activeWorkloadInspector.flatMap { $0.resource == focus ? $0 : nil }
        history.append(.resource(.init(request: request, namespaceGroupID: activeNamespaceGroup?.id, namespaceSource: namespaceSource,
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
        if let id = step.namespaceGroupID {
            guard selectNamespaceGroup(id, member: step.request.namespace.name, source: source) else {
                navigationIssue = studioText("此命名空间不在当前 Context 的配置中。")
                return
            }
        } else if (namespace != step.request.namespace || activeNamespaceGroup != nil),
                  !setNamespace(step.request.namespace, source: source) {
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

    func resetResourceNavigation() {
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
        if namespace != .named(owner.namespace) { focusNamespace(owner.namespace, source: .resourceNavigation) }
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
        leaveAIPage()
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeAuxiliary()
        let request = DesktopXRayRequest(connection: connection, namespace: namespace, root: row.reference)
        xrayRequest = request
        xraySelection = row.reference
        xrayRowRevision = nil
        xrayPinnedTarget = row.reference
        xrayRow = row
        xrayIssue = nil
        panes.showingInspector = true
        panes.compactInspectorOpen = false
        inspectorTab = .overview
    }

    func inspectXRay(_ resource: DesktopResourceReference, request: DesktopXRayRequest) {
        guard showsResource(resource.kind), xrayRequest == request, connection == request.connection else { return }
        dismissRelationInspection()
        dismissFoundResource()
        if panes.compactResourceLayout { inspectSelection() }
        guard xraySelection != resource else { return }
        xraySelection = resource
        xrayPinnedTarget = resource
        xrayRowRevision = nil
        xrayRow = nil
        xrayIssue = nil
        inspectorTab = .overview
    }

    func readXRayBranch(_ target: DesktopResourceReference, request: DesktopXRayRequest, revision: Int) async throws -> DesktopResourceRow {
        try await readResourceDetail(target, in: request.connection) {
            xrayRequest == request && self.revision == revision
        }
    }

    func loadXRaySelection(_ resource: DesktopResourceReference?, request: DesktopXRayRequest?) async {
        guard let resource, let request, xrayRow == nil || xrayRowRevision != revision else { return }
        let revision = self.revision
        func isCurrent() -> Bool {
            !Task.isCancelled && xrayRequest == request && xraySelection == resource && self.revision == revision
        }
        guard isCurrent() else { return }
        // A name-only link must not silently move to a replacement during a refresh.
        let target = xrayPinnedTarget ?? resource
        do {
            let row = try await readResourceDetail(target, in: request.connection, remainsRelevant: isCurrent)
            guard isCurrent() else { return }
            xrayRowRevision = revision
            xrayPinnedTarget = row.reference
            xrayIssue = nil
            xrayRow = row
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            xrayRow = nil
            xrayIssue = error.localizedDescription
        }
    }

    func closeXRay() {
        guard xrayRequest != nil else { return }
        dismissRelationInspection()
        xrayRequest = nil
        xraySelection = nil
        xrayPinnedTarget = nil
        xrayRowRevision = nil
        xrayRow = nil
        xrayIssue = nil
        panes.compactInspectorOpen = false
    }

    func openRBACSubjects(_ subject: DesktopRBACSubject? = nil, checkResource: DesktopResourceReference? = nil) {
        guard shows(.rbac), let connection else { return }
        leaveAIPage()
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
        leaveAIPage()
        closeCommandHistory()
        dismissRelationInspection()
        dismissFoundResource()
        closeXRay()
        closeRBACSubjects()
        closeAuxiliary()
        showingPulse = true
    }

    func discardPulseReturn() {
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
        leaveAIPage()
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

    func resetSavedCatalogOrigin() {
        if inspectorTabBeforeCatalog != nil { inspectorTabBeforeCatalog = .overview }
        workloadInspectorBeforeCatalog = nil
    }

    func toggleCommandHistory() {
        if showingCommandHistory && assistantCoversWorkspace { leaveAIPage() }
        else if showingCommandHistory { closeCommandHistory() }
        else { openCommandHistory() }
    }

    func openCommandHistory(filter: CommandHistory.Filter? = nil) {
        leaveAIPage()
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
        dialogs.snapshotRequest = .init(connection: connection, namespace: namespace, resource: row.reference)
    }

    func clearRelatedOwner() {
        if relatedOwner != nil { changeKind(kind) }
    }

    func didRevealRelatedPod(_ target: DesktopResourceReference?) {
        if relatedPodTarget == target { relatedPodTarget = nil }
    }

    func selectPending(reportMissing: Bool, refreshedBatch: Bool = false) {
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
}
