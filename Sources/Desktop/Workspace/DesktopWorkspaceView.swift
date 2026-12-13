import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openToolsSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale
    @AppStorage("desktop.showResourceStatus") private var showStatus = true
    @AppStorage("desktop.showResourceDetails") private var showDetails = true
    @AppStorage("desktop.showResourceAge") private var showAge = true
    @AppStorage("desktop.resourceListSubtitleLabel") private var subtitleLabel = ""
    @FocusState private var resourceSearchFocused: Bool
    @FocusState private var resourceTableFocused: Bool
    @State private var labels = ""
    @State private var editingLabels = false
    @State private var columnEdit: ColumnEdit?
    @State private var loadedInitialResourceRequest = false
    @State private var podDisclosure: [DesktopResourceReference: Bool] = [:]
    @State private var filteredPodDisclosure: [DesktopResourceReference: Bool] = [:]
    @State private var podHoverHelp = PodHoverHelpController()
    @State private var pulseScrollSection: String?
    @State private var pulseCommandFilter = CommandHistory.Filter(includeBackground: false)
    @State private var reviewedMenuBarTarget: MaintenanceRequest?

    private struct ColumnEdit: Identifiable {
        let id = UUID()
        let connection: DesktopConnection
        let kind: DesktopResourceKind
        let columns: [DesktopResourceColumn]
    }

    private var defaultColumns: [DesktopResourceColumn] {
        DesktopColumnLayout.defaults(workspace.kind, status: showStatus, details: showDetails, age: showAge)
    }

    private var columns: [DesktopResourceColumn] {
        guard let connection = workspace.connection else { return defaultColumns }
        guard let saved = workbench.preferences.resourceColumns?.first(where: {
            $0.scope == connection.environmentScope && $0.resource == DesktopColumnLayout.resourceKey(workspace.kind)
        })?.columns else { return defaultColumns }
        guard workspace.kind.hasReplicaWorkbench, !saved.contains(where: { $0.kind == .ready }) else { return saved }
        return saved.map { $0.kind == .summary ? .init(kind: .ready, visible: $0.visible) : $0 }
    }

    private struct RefreshPlan: Equatable {
        let request: DesktopListRequest?
        let scope: UUID
        let revision: Int
        let repeats: Bool
    }

    private var refreshPlan: RefreshPlan {
        .init(request: workspace.showingPulse || workspace.auxiliaryPage != nil ? nil : workspace.request,
              scope: workspace.listScopeGeneration, revision: workspace.revision, repeats: workspace.autoRefresh)
    }

    private struct ListRefreshPlan: Equatable {
        let refresh: RefreshPlan
        let pollSeconds: Int
        let reconnectSeconds: Int
    }

    private var listRefreshPlan: ListRefreshPlan {
        .init(refresh: refreshPlan, pollSeconds: workspace.refreshIntervals[.resourceList],
              reconnectSeconds: workspace.refreshIntervals[.watchReconnect])
    }

    private struct PVCRefreshPlan: Equatable {
        struct Claim: Hashable {
            let reference: DesktopResourceReference
            let volume: String?
            let bound: Bool
        }

        let refresh: RefreshPlan
        let claims: Set<Claim>
    }

    private var pvcRefreshPlan: PVCRefreshPlan? {
        guard workspace.hasResourceBrowser, workspace.usesPVCWorkbench, !workspace.rows.isEmpty else { return nil }
        return .init(refresh: refreshPlan, claims: Set(workspace.rows.map {
            .init(reference: $0.reference, volume: $0.pvc?.volumeName, bound: $0.status == "Bound")
        }))
    }

    private struct TimedRefreshPlan: Equatable {
        let refresh: RefreshPlan
        let seconds: Int
    }

    private struct ServiceEndpointRefreshPlan: Equatable {
        let refresh: RefreshPlan
        let seconds: Int
        let services: Set<DesktopResourceReference>
    }

    private var serviceEndpointRefreshPlan: ServiceEndpointRefreshPlan? {
        guard workspace.hasResourceBrowser, refreshPlan.request?.kind == .services else { return nil }
        let services = Set(workspace.rows.lazy.filter { $0.service?.kind != .externalName }.map(\.reference))
        return services.isEmpty ? nil : .init(refresh: refreshPlan, seconds: workspace.refreshIntervals[.workloadRelations],
                                             services: services)
    }

    private struct ClusterSupplementPlan: Equatable {
        let refresh: RefreshPlan
        let namespace: DesktopNamespace
        let seconds: Int
    }

    private var clusterSupplementPlan: ClusterSupplementPlan? {
        guard workspace.hasResourceBrowser, let kind = refreshPlan.request?.kind,
              kind == .nodes || kind == .namespaces else { return nil }
        return .init(refresh: refreshPlan, namespace: workspace.clusterNamespaceScope,
                     seconds: workspace.refreshIntervals[kind == .nodes ? .podMetrics : .workloadRelations])
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct PodOwnershipPlan: Equatable {
        let refresh: RefreshPlan
        let seconds: Int
        let replicas: Set<DesktopResourceReference>
    }

    private var podOwnershipPlan: PodOwnershipPlan? {
        guard let request = refreshPlan.request, request.kind == .pods else { return nil }
        let replicas = Set(workspace.rows.compactMap(\.controllerOwner).filter {
            $0.kind == .replicasets && $0.uid?.isEmpty == false
        })
        return replicas.isEmpty ? nil : .init(refresh: refreshPlan, seconds: workspace.refreshIntervals[.workloadRelations],
                                              replicas: replicas)
    }

    private struct PodFilters: Equatable {
        let search: String
        let mode: DesktopSearchMode
        let inverted: Bool
        let warningsOnly: Bool
        let statuses: Set<DesktopPodState>

        var isActive: Bool { !search.isEmpty || warningsOnly || !statuses.isEmpty }
    }

    private var podFilters: PodFilters {
        .init(search: workspace.search.trimmed, mode: workspace.searchMode, inverted: workspace.invertSearch,
              warningsOnly: workspace.warningsOnly, statuses: workspace.podStatusFilters)
    }

    private var showingCompactDetails: Bool {
        workspace.compactResourceLayout && workspace.isInspectorVisible
    }

    private var showingCompactCatalogDetails: Bool {
        workspace.catalogInspectorCompactLayout && workspace.isCatalogInspectorVisible
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            resourceArea
                .opacity(showingCompactDetails ? 0 : 1)
                .accessibilityHidden(showingCompactDetails)
                .allowsHitTesting(!showingCompactDetails)
            if showingCompactDetails {
                DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench, presentation: .legacyCompact({
                    workspace.closeRightPane()
                    if workspace.xrayRequest == nil { resourceTableFocused = true }
                }))
            } else if showingCompactCatalogDetails {
                GeometryReader { geometry in
                    DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench, presentation: .catalogCompact)
                        .frame(width: DesktopCatalogInspectorLayout.drawerWidth(in: geometry.size.width))
                        .overlay(alignment: .leading) { Rectangle().fill(palette.border).frame(width: 1) }
                        .shadow(color: .black.opacity(0.24), radius: 8, x: -3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                }
            }
        }
        .onChange(of: showingCompactDetails, initial: true) { _, showing in
            podHoverHelp.enabled = !showing
        }
        .onReceive(workbench.objectWillChange.receive(on: DispatchQueue.main)) { _ in
            workspace.synchronize(with: workbench)
        }
        .onAppear { workspace.synchronize(with: workbench) }
        .onReceive(workspace.maintenance.workloadChanged, perform: workspace.resourceDidChange)
        .onChange(of: workspace.kind) { labels = workspace.labelSelector }
        .onChange(of: workspace.connection) {
            podDisclosure = [:]
            filteredPodDisclosure = [:]
            pulseScrollSection = nil
        }
        .onChange(of: podFilters) { filteredPodDisclosure = [:] }
        .onChange(of: workspace.pulseHomeRevision) { pulseScrollSection = DesktopPulse.topSection }
        .onChange(of: workspace.labelSelector) { labels = workspace.labelSelector }
        .onChange(of: workspace.findRequest) { resourceSearchFocused = true }
        .onChange(of: workspace.batchScheduleFocusRequest) {
            if showingCompactDetails { workspace.closeRightPane() }
            if workspace.visibleRows.isEmpty { resourceSearchFocused = true }
            else { resourceTableFocused = true }
        }
        .onChange(of: resourceSearchFocused) { workspace.resourceSearchActive = resourceSearchFocused }
        .task(id: listRefreshPlan) { [plan = listRefreshPlan] in await refresh(plan) }
        .task(id: clusterSupplementPlan) { [plan = clusterSupplementPlan] in
            guard let plan, let request = plan.refresh.request else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadClusterSupplement(request, scope: plan.namespace, revision: plan.refresh.revision)
                }
                guard plan.refresh.repeats else { return }
                do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
            } while !Task.isCancelled && plan == clusterSupplementPlan
        }
        .task(id: pvcRefreshPlan) { [plan = pvcRefreshPlan] in
            guard let plan, let request = plan.refresh.request else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadPVCInventory(request, revision: plan.refresh.revision)
                }
                guard plan.refresh.repeats else { return }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            } while !Task.isCancelled && plan == pvcRefreshPlan
        }
        .task(id: serviceEndpointRefreshPlan) { [plan = serviceEndpointRefreshPlan] in
            guard let plan, let request = plan.refresh.request else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadServiceEndpoints(request, revision: plan.refresh.revision)
                }
                guard plan.refresh.repeats else { return }
                do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
            } while !Task.isCancelled && plan == serviceEndpointRefreshPlan
        }
        .task(id: TimedRefreshPlan(refresh: refreshPlan, seconds: workspace.refreshIntervals[.workloadRelations])) {
            [plan = refreshPlan, seconds = workspace.refreshIntervals[.workloadRelations]] in
            guard let request = plan.request, request.kind.hasReplicaWorkbench else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadWorkloadRelations(request, revision: plan.revision)
                }
                guard plan.repeats else { return }
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            } while !Task.isCancelled && plan == refreshPlan
        }
        .task(id: podOwnershipPlan) { [plan = podOwnershipPlan] in
            guard let plan, let request = plan.refresh.request else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadPodReplicaSets(request, revision: plan.refresh.revision)
                }
                guard plan.refresh.repeats else { return }
                do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
            } while !Task.isCancelled && plan == podOwnershipPlan
        }
        .task(id: TimedRefreshPlan(refresh: refreshPlan, seconds: workspace.refreshIntervals[.podMetrics])) {
            [plan = refreshPlan, seconds = workspace.refreshIntervals[.podMetrics]] in
            guard let request = plan.request, request.kind == .pods else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadMetrics(request, revision: plan.revision)
                }
                guard plan.repeats else { return }
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            } while !Task.isCancelled && plan == refreshPlan
        }
        .task(id: workspace.xraySelection) {
            await workspace.loadXRaySelection(workspace.xraySelection, request: workspace.xrayRequest)
        }
        .sheet(item: $columnEdit) { edit in
            DesktopColumnEditor(kind: edit.kind, namespaceAvailable: !edit.kind.clusterScoped,
                defaults: DesktopColumnLayout.defaults(edit.kind), save: { columns in
                    guard workspace.matches(edit.connection, workbench: workbench), workspace.kind == edit.kind else {
                        return ResourceMutationFailure.changedScope.localizedDescription
                    }
                    let layout = DesktopColumnLayout(scope: edit.connection.environmentScope,
                        resource: DesktopColumnLayout.resourceKey(edit.kind), columns: columns)
                    return workbench.saveDesktopColumns(layout) ? nil : workbench.storageIssue ?? studioText("保存失败")
                }, draft: edit.columns)
        }
        .sheet(item: $workspace.batchRequest) { request in
            DesktopBatchSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $workspace.nodeMaintenance) { request in
            DesktopNodeMaintenanceSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $workspace.podRebuild) { request in
            DesktopPodRebuildSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $workspace.resourceMutation) { request in
            DesktopResourceMutationSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $workspace.configurationEdit) { edit in configurationEditor(edit) }
        .sheet(item: $workspace.menuBarMaintenanceChoice, onDismiss: openReviewedMenuBarTarget) { choice in
            DesktopMenuBarMaintenancePicker(choice: choice, workspace: workspace, workbench: workbench) { request in
                reviewedMenuBarTarget = request
                workspace.menuBarMaintenanceChoice = nil
            }
        }
        .modifier(DesktopSessionSheets(workspace: workspace, workbench: workbench))
        .sheet(item: $workspace.terminalAction) { action in
            DesktopTerminalSheet(action: action, readOnly: workbench.isReadOnly(action.connection)) { command in
                guard !workbench.isReadOnly(action.connection),
                      workspace.matches(action.connection, workbench: workbench),
                      workspace.namespace.contains(action.namespace) else { return }
                workbench.copy(command)
                workbench.openTerminal()
                workspace.terminalAction = nil
            }
        }
        .sheet(item: $workspace.snapshotRequest) { request in
            DesktopSnapshotSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .alert(studioText("无法复制 Pod YAML"), isPresented: Binding(get: { workspace.podActionError != nil }, set: {
            if !$0 { workspace.podActionError = nil }
        })) {
            Button(studioText("关闭"), role: .cancel) { workspace.podActionError = nil }
        } message: {
            Text(workspace.podActionError ?? "")
        }
    }

    private func openReviewedMenuBarTarget() {
        guard let request = reviewedMenuBarTarget else { return }
        reviewedMenuBarTarget = nil
        guard workspace.matches(request.target.connection, workbench: workbench),
              workspace.namespace == request.workspaceNamespace, !workbench.isReadOnly(request.target.connection) else { return }
        workspace.maintenanceRequest = request
    }

    @ViewBuilder private var resourceArea: some View {
        if workspace.showingCommandHistory {
            DesktopCommandHistory(findRequest: workspace.commandHistoryFindRequest, filter: workspace.commandHistoryFilter,
                                  close: workspace.closeCommandHistory)
        } else if workspace.showingPulse && workspace.pulseScope != nil {
            DesktopPulse(workspace: workspace, scrollSection: $pulseScrollSection, commandFilter: $pulseCommandFilter)
        } else if workspace.isShowingBatchArchive, let scope = workspace.batchArchiveScope {
            DesktopBatchArchiveBrowser(workspace: workspace, archive: workbench.batchLogArchive, scope: scope)
                .id(scope)
        } else if let page = workspace.auxiliaryPage {
            switch page {
            case .customResources(let request):
                DesktopCustomResourceBrowser(workspace: workspace, initialScope: request.scope)
                    .id(request.id)
            case .helm where workspace.connection != nil:
                DesktopHelmBrowser(workspace: workspace, executable: workbench.tools.helm)
                    .id(workspace.auxiliaryRevision)
            case .snapshots(let selection) where workspace.connection != nil:
                DesktopSnapshotHistory(workspace: workspace, store: workbench.snapshotStore, selection: selection)
                    .id(workspace.connection?.environmentScope)
                    .id(workspace.namespace)
                    .id(workspace.auxiliaryRevision)
            case .helm, .snapshots:
                clusterSetupArea
            }
        } else if workspace.connection == nil || workspace.showingPulse {
            clusterSetupArea
        } else if let request = workspace.xrayRequest {
            DesktopXRay(workspace: workspace, request: request)
        } else if let request = workspace.rbacSubjectRequest {
            DesktopRBACSubjects(workspace: workspace, request: request).id(request.id)
        } else if workspace.kind.hasClusterWorkbench, !workspace.batchMode, let connection = workspace.connection {
            DesktopClusterWorkbench(workspace: workspace, workbench: workbench, connection: connection,
                                    searchFocus: $resourceSearchFocused, listFocus: $resourceTableFocused,
                                    filterMenu: { clusterFilterMenu(scopeOptions: $0, hasScopeFilter: $1) })
                .id(workspace.kind)
        } else {
            let visibleRows = workspace.visibleRows
            GeometryReader { geometry in
                let width = geometry.size.width
                VStack(spacing: 0) {
                    filters(width: width)
                    if let issue = workspace.navigationIssue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(palette.warning)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 8)
                    }
                    Divider()
                    if workspace.compactResourceLayout, !workspace.batchMode,
                       workspace.selectedRow == nil || visibleRows.isEmpty {
                        compactResourceGuidance(hasMatches: !visibleRows.isEmpty)
                    }
                    resourceList(visibleRows, width: width)
                    if workspace.usesPVCWorkbench, workspace.updatedAt != nil { pvcListFooter(visibleRows.count) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var clusterSetupArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if workspace.auxiliaryPage != nil {
                    Button { workspace.closeAuxiliary() } label: {
                        Label(studioText("返回资源列表"), systemImage: "chevron.left")
                    }
                }
                Text(clusterSetupTitle)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            if workspace.isBatchPage, workspace.hasResourceBrowser, workspace.batchArchiveScope != nil {
                batchArchiveButton
            }
            DesktopClusterSetup(workbench: workbench, currentContext: workspace.contextName, openToolsSettings: openToolsSettings) { contexts in
                DesktopSetupContextMenu(workbench: workbench, contexts: contexts) { context in
                    workspace.setContext(context, workbench: workbench)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(workspace.showingPulse ? "desktopPulse" : "desktopDisconnectedPage")
    }

    private var clusterSetupTitle: String {
        if workspace.showingPulse { return studioText("集群概览") }
        switch workspace.auxiliaryPage {
        case .helm: return "Helm"
        case .snapshots: return studioText("资源快照")
        case .customResources: return studioText("自定义资源")
        case nil: return workspace.resourceTitle
        }
    }

    private func filters(width: CGFloat) -> some View {
        let showsInspectorToggle = !workspace.compactResourceLayout && workspace.canShowInspector
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                if workspace.canNavigateBack {
                    let backTitle = studioText(workspace.returnsToPulse ? "返回集群概览" : "返回上一个资源")
                    Button { workspace.navigateBack() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel(backTitle)
                        .accessibilityIdentifier("desktopRelationBack")
                        .help(backTitle)
                }
                Text(workspace.resourceTitle)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(workspace.resourceTitle)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                workloadResourceCount
                if case .discovered(let api) = workspace.kind {
                    Text(api.groupVersion).font(.caption.monospaced()).foregroundStyle(palette.reference)
                        .lineLimit(1).help(api.groupVersion)
                }
                Spacer()
                if workspace.readOnly {
                    Label {
                        if !workspace.usesResourceList { Text(studioText("只读模式")) }
                    } icon: {
                        Image(systemName: "lock")
                    }
                        .font(.caption).foregroundStyle(.secondary)
                        .help(studioText("只读模式"))
                        .accessibilityLabel(studioText("只读模式"))
                        .accessibilityIdentifier("desktopReadOnlyStatus")
                }
                if workspace.kind.clusterScoped && !workspace.usesResourceList {
                    Text(studioText("集群级")).font(.caption).foregroundStyle(.secondary)
                }
                if !workspace.usesWorkloadFilters && !workspace.usesPVCWorkbench && workspace.usesResourceList && workspace.connection != nil {
                    let count = workspace.visibleResourceCount.formatted()
                    Text(count).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("资源数量：\(count)"))
                }
                if workspace.usesWorkloadFilters, workspace.connection != nil, !workspace.readOnly, !workspace.batchMode {
                    Button { workspace.setBatchMode(true) } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(studioText("批量选择"), systemImage: "checklist").fixedSize()
                            Image(systemName: "checklist")
                        }
                    }
                    .controlSize(.small)
                    .accessibilityLabel(studioText("批量选择")).help(studioText("批量选择"))
                    .accessibilityIdentifier("desktopEnterBatchMode")
                }
                if width >= 420, let title = configurationCreateTitle {
                    configurationCreateButton(title)
                }
                if workspace.compactResourceLayout, workspace.canShowInspector, workspace.selectedRow != nil {
                    Button(studioText("查看详情")) { workspace.inspectSelection() }
                        .controlSize(.small)
                        .accessibilityIdentifier("desktopOpenCompactInspector")
                } else if showsInspectorToggle {
                    let title = studioText(workspace.isInspectorVisible ? "隐藏详情" : "显示详情")
                    Button(action: workspace.toggleInspector) {
                        Label(title, systemImage: "sidebar.right").labelStyle(.iconOnly)
                    }
                    .controlSize(.small)
                    .help(title)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("desktopInspectorToggle")
                }
            }
            if width < 420, let title = configurationCreateTitle {
                HStack {
                    Spacer(minLength: 0)
                    configurationCreateButton(title)
                }
            }
            if let message = workspace.configurationCreationMessage {
                Label(message, systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(palette.positive)
                    .accessibilityIdentifier("desktopConfigurationCreated")
            }
            if workspace.usesWorkloadFilters {
                workloadFilters(width: width)
                if let issue = workspace.workloadRelationsIssue {
                    Label(studioText(workspace.kind == .deployments ? "无法读取关联 ReplicaSets" : "无法验证 Deployment 归属"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(palette.warning).help(issue)
                }
                if workspace.isBatchPage, let issue = workspace.listError, !workspace.rows.isEmpty {
                    Label(studioText("部分批处理资源读取失败"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(palette.warning).help(issue)
                        .accessibilityIdentifier("desktopBatchListIssue")
                }
            } else if workspace.usesPVCWorkbench {
                pvcFilters
            } else if workspace.kind == .services {
                serviceFilters(width: width)
            } else if workspace.usesResourceList {
                HStack(spacing: 6) {
                    resourceSearchField
                    Toggle(isOn: $workspace.warningsOnly) {
                        if width < 270 {
                            Label(studioText("仅异常"), systemImage: "exclamationmark.triangle").labelStyle(.iconOnly)
                        } else {
                            Text(studioText("仅异常"))
                        }
                    }
                    .toggleStyle(.button)
                    .fixedSize()
                    .help(studioText("仅异常"))
                    compactResourceFilterOptions
                }
                .controlSize(.small)
            } else {
                let filterLayout = width < 460
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                    : AnyLayout(HStackLayout(spacing: 8))
                filterLayout {
                    resourceSearchField
                    resourceFilterOptions
                }
                .controlSize(.small)
                batchControls(width: width)
            }
            if workspace.resourceSearch.isInvalid {
                Label(studioText("无效的正则表达式"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
                    .accessibilityIdentifier("desktopFilterError")
            }
            if workspace.hasActiveListFilters { activeListFilters }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private var activeListFilters: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if workspace.warningsOnly {
                        filterBadge(studioText("仅异常"), title: studioText("仅异常"), icon: "exclamationmark.triangle") { workspace.warningsOnly = false }
                        if workspace.warningsHideSearchResults {
                            Text(studioText("移除“仅异常”可查看匹配的 Pod"))
                                .font(.caption).foregroundStyle(palette.warning)
                        }
                    }
                    if workspace.searchMode != .contains {
                        filterBadge(workspace.searchMode.title, title: workspace.searchMode.title, icon: "text.magnifyingglass") { workspace.searchMode = .contains }
                    }
                    if workspace.invertSearch {
                        filterBadge(studioText("反向筛选"), title: studioText("反向筛选"), icon: "arrow.left.arrow.right") { workspace.invertSearch = false }
                    }
                    if !workspace.labelSelector.isEmpty {
                        filterBadge(workspace.labelSelector, title: studioText("标签"), icon: "tag") { workspace.applyLabels("") }
                    }
                    if let owner = workspace.relatedOwner {
                        filterBadge(owner.name, title: studioText("所属工作负载"), icon: "link") { workspace.clearRelatedOwner() }
                    }
                    if workspace.kind == .replicasets, let owner = workspace.replicaOwnershipFilter {
                        filterBadge(owner.title, title: studioText("归属"), icon: "link") { workspace.filterReplicaOwnership(nil) }
                    }
                }.padding(2)
            }
            .scrollIndicators(.hidden)
            .frame(height: 22)
            Button(studioText("清除全部筛选"), action: workspace.resetListFilters)
                .buttonStyle(.link).font(.caption).fixedSize()
                .accessibilityIdentifier("desktopResetListFilters")
        }
    }

    private var configurationCreateTitle: String? {
        guard workspace.connection != nil, !workspace.batchMode, let kind = workspace.kind.configurationKind else { return nil }
        return studioText("新建 ") + kind.title
    }

    private func configurationCreateButton(_ title: String) -> some View {
        let block = workspace.configurationCreationBlock
        return Button(action: workspace.presentConfigurationCreation) {
            Label(title, systemImage: "plus")
        }
        .buttonStyle(.borderedProminent).controlSize(.small)
        .disabled(block != nil).help(block ?? title)
        .accessibilityHint(block ?? "")
        .accessibilityIdentifier("desktopCreateConfiguration")
    }

    @ViewBuilder private var workloadResourceCount: some View {
        if workspace.usesWorkloadFilters, workspace.updatedAt != nil {
            let title = workspace.isBatchPage ? workspace.batchResourceCount : workspace.workloadResourceCount
            Text(title).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).help(title)
                .accessibilityIdentifier(workspace.isBatchPage ? "desktopBatchResourceCount" : "desktopWorkloadResourceCount")
        }
    }

    private var batchArchiveButton: some View {
        Button(action: workspace.openBatchArchive) {
            Label(studioText("本地归档"), systemImage: "archivebox")
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopOpenBatchArchive")
    }

    private func workloadFilters(width: CGFloat) -> some View {
        let showsPodMode = workspace.usesPodList && width >= 460
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                resourceSearchField
                if workspace.isBatchPage { batchArchiveButton }
                listFilterMenu(workload: true)
                Menu {
                    listDisplayOptions(showsPodMode: showsPodMode)
                } label: {
                    Label(studioText("列表选项"), systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
                }
                .fixedSize().help(studioText("列表选项")).accessibilityLabel(studioText("列表选项"))
                .accessibilityIdentifier("desktopListOptions")
                if showsPodMode { podListMode.pickerStyle(.segmented).labelsHidden().fixedSize() }
            }
            if workspace.connection != nil {
                if workspace.isBatchPage, let connection = workspace.connection {
                    batchStatusFilters
                    DesktopBatchTimeZonePicker(workbench: workbench, connection: connection)
                        .id(connection.environmentScope)
                }
                else if workspace.kind == .pods { podStatusFilters }
                else { workloadStatusFilters }
            }
            if workspace.batchMode { batchControls(width: width) }
        }
        .controlSize(.small)
    }

    private var podListMode: some View {
        Picker(studioText("Pods 显示方式"), selection: $workspace.groupPodsByWorkload) {
            Text(studioText("按工作负载")).tag(true)
            Text(studioText("平铺")).tag(false)
        }
        .accessibilityIdentifier("desktopPodListMode")
    }

    private var podStatusFilters: some View {
        let counts = workspace.podStatusCounts
        let hidden = DesktopPodState.allCases.filter { counts[$0, default: 0] == 0 && !workspace.podStatusFilters.contains($0) }
        return WorkloadFilterLayout {
            statusFilterButton(studioText("全部状态"), symbol: "list.bullet", tint: palette.reference,
                               count: counts.values.reduce(0, +), selected: workspace.podStatusFilters.isEmpty,
                               identifier: "desktopClearPodStatusFilters", action: workspace.clearPodStatusFilters)
            ForEach(DesktopPodState.allCases.filter { !hidden.contains($0) }, id: \.self) { state in
                statusFilterButton(state.title, symbol: state.symbol, tint: state.color(palette),
                                   count: counts[state, default: 0], selected: workspace.podStatusFilters.contains(state),
                                   identifier: "desktopPodStatusFilter-" + state.rawValue) { workspace.togglePodStatusFilter(state) }
            }
            if !hidden.isEmpty {
                Menu(studioText("更多状态")) {
                    ForEach(hidden, id: \.self) { state in
                        Button(state.title + " (0)") { workspace.togglePodStatusFilter(state) }
                    }
                }.fixedSize()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
    }

    private var resourceSearchPrompt: String {
        if workspace.isBatchPage { return studioText("按名称筛选") }
        if workspace.usesPVCWorkbench { return studioText("搜索名称、存储类或 PV") }
        if workspace.kind == .services { return studioText("搜索名称或地址") }
        if workspace.usesWorkloadFilters || workspace.usesResourceList { return studioText("筛选 \(workspace.kind.title)") }
        return studioText("筛选名称")
    }

    private var resourceSearchField: some View {
        DesktopResourceSearchField(prompt: resourceSearchPrompt, search: $workspace.search,
                                   focus: $resourceSearchFocused, minimumWidth: workspace.usesResourceList ? 85 : 110) {
            let first = workspace.isBatchPage ? workspace.firstBatchMatch : workspace.visibleRows.first
            if let row = first {
                if workspace.isBatchPage { workspace.selectBatchRow(row.id) }
                else {
                    workspace.dismissFoundResource()
                    workspace.dismissRelationInspection()
                    workspace.selection = row.id
                }
                workspace.inspectSelection()
            }
        }
    }

    private var resourceFilterOptions: some View {
        HStack(spacing: 8) {
            Button {
                labels = workspace.labelSelector
                editingLabels.toggle()
            } label: {
                Label(studioText("标签"), systemImage: workspace.labelSelector.isEmpty ? "tag" : "tag.fill")
            }
            .popover(isPresented: $editingLabels, arrowEdge: .bottom) {
                labelSelectorEditor
            }
            Menu {
                Picker(studioText("匹配方式"), selection: $workspace.searchMode) {
                    ForEach(DesktopSearchMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                Toggle(studioText("反向筛选"), isOn: $workspace.invertSearch)
            } label: {
                Label(studioText("高级筛选"), systemImage: "line.3.horizontal.decrease.circle").labelStyle(.iconOnly)
            }
            .accessibilityLabel(studioText("高级筛选"))
            .accessibilityIdentifier("desktopAdvancedFilter")
            Toggle(studioText("仅异常"), isOn: $workspace.warningsOnly)
                .toggleStyle(.button)
                .fixedSize()
            Menu {
                Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
                Button(studioText("列布局…")) {
                    if let connection = workspace.connection {
                        columnEdit = .init(connection: connection, kind: workspace.kind, columns: columns)
                    }
                }.disabled(workspace.connection == nil)
            } label: {
                Label(studioText("列表选项"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .accessibilityLabel(studioText("列表选项"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func clusterFilterMenu(scopeOptions: some View, hasScopeFilter: Bool) -> some View {
        let hasAdvancedFilter = hasScopeFilter || workspace.warningsOnly && workspace.kind != .events
            || workspace.invertSearch || workspace.searchMode != .contains
        let icon = !workspace.labelSelector.isEmpty ? "tag.fill"
            : hasAdvancedFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        return Menu {
            scopeOptions
            Button(studioText("标签…")) {
                labels = workspace.labelSelector
                editingLabels = true
            }
            Picker(studioText("匹配方式"), selection: $workspace.searchMode) {
                ForEach(DesktopSearchMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            Toggle(studioText("反向筛选"), isOn: $workspace.invertSearch)
            if workspace.kind != .events { Toggle(studioText("仅异常"), isOn: $workspace.warningsOnly) }
            Divider()
            Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
        } label: {
            Label(studioText("筛选"), systemImage: icon)
        }
        .fixedSize()
        .help(studioText("筛选"))
        .accessibilityLabel(studioText("筛选")).accessibilityIdentifier("desktopAdvancedFilter")
        .popover(isPresented: $editingLabels, arrowEdge: .bottom) { labelSelectorEditor }
    }

    private var compactResourceFilterOptions: some View { listFilterMenu() }

    @ViewBuilder private func listDisplayOptions(showsPodMode: Bool) -> some View {
        if !workspace.isBatchPage && !workspace.kind.hasReplicaWorkbench && !workspace.usesPVCWorkbench
            && workspace.kind != .services {
            Picker(studioText("列表副标题"), selection: $subtitleLabel) {
                Text(studioText("状态摘要")).tag("")
                ForEach(subtitleLabelKeys, id: \.self) { key in Text(key).tag(key) }
            }
        }
        if workspace.usesPodList && !showsPodMode { podListMode }
        if workspace.kind.hasReplicaWorkbench || workspace.kind == .pods && workspace.batchMode
            || workspace.kind == .services && !workspace.usesResourceList {
            Button(studioText("列布局…")) {
                if let connection = workspace.connection {
                    columnEdit = .init(connection: connection, kind: workspace.kind, columns: columns)
                }
            }.disabled(workspace.connection == nil)
        }
        Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
    }

    private func listFilterMenu(workload: Bool = false) -> some View {
        let title = studioText(workload ? "筛选" : "列表选项")
        return Menu {
            Button(studioText("标签…")) {
                labels = workspace.labelSelector
                editingLabels = true
            }
            Picker(studioText("匹配方式"), selection: $workspace.searchMode) {
                ForEach(DesktopSearchMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            Toggle(studioText("反向筛选"), isOn: $workspace.invertSearch)
            Divider()
            if workload || workspace.kind == .services {
                Toggle(studioText("仅异常"), isOn: $workspace.warningsOnly)
            }
            if workspace.kind == .replicasets { replicaOwnershipPicker }
            if !workload { listDisplayOptions(showsPodMode: false) }
            if !workload && workspace.connection != nil && !workspace.readOnly && !workspace.batchMode {
                Divider()
                Button(studioText("批量选择")) { workspace.setBatchMode(true) }
            }
        } label: {
            if workload { Label(title, systemImage: "line.3.horizontal.decrease.circle") }
            else { Label(title, systemImage: "line.3.horizontal.decrease.circle").labelStyle(.iconOnly) }
        }
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("desktopAdvancedFilter")
        .popover(isPresented: $editingLabels, arrowEdge: .bottom) { labelSelectorEditor }
    }

    private var subtitleLabelKeys: [String] {
        var keys = Set(workspace.rows.flatMap { $0.labels.keys })
        if !subtitleLabel.isEmpty { keys.insert(subtitleLabel) }
        return keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var labelSelectorEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(studioText("标签选择器")).font(.headline)
            TextField("app=api,env in (dev,stage)", text: $labels)
                .textFieldStyle(.roundedBorder)
                .onSubmit(applyLabels)
            HStack {
                Button(studioText("清除")) { labels = ""; applyLabels() }
                Spacer()
                Button(studioText("应用"), action: applyLabels).keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 300)
    }

    @ViewBuilder private func batchControls(width: CGFloat) -> some View {
        if workspace.connection != nil, !workspace.readOnly {
            let layout = width < 470
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Toggle(studioText("批量选择"), isOn: Binding(get: { workspace.batchMode }, set: workspace.setBatchMode))
                    .toggleStyle(.button).accessibilityIdentifier("desktopBatchMode")
                if workspace.batchMode { batchActions(width: width) }
            }
            .controlSize(.small)
        }
    }

    private func batchActions(width: CGFloat) -> some View {
        let selection = workspace.batchSelection
        let actions = BatchAction.allCases.filter { $0.supports(workspace.kind) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if width < 400 {
                    Menu(studioText("批量选项")) {
                        Button(studioText("标记可见资源"), action: workspace.markVisibleBatchRows)
                            .disabled(selection.selectableIDs.isEmpty)
                        Button(studioText("清除标记"), action: workspace.clearBatchMarks)
                            .disabled(workspace.batchMarks.isEmpty)
                    }
                } else {
                    Button(studioText("标记可见资源"), action: workspace.markVisibleBatchRows)
                        .disabled(selection.selectableIDs.isEmpty)
                    Button(studioText("清除标记"), action: workspace.clearBatchMarks)
                        .disabled(workspace.batchMarks.isEmpty)
                }
                Image(systemName: "keyboard")
                    .help(studioText("空格标记，⇧空格标记区间，⇧⌘A 标记可见项，Esc 清除。"))
                    .accessibilityLabel(studioText("空格标记，⇧空格标记区间，⇧⌘A 标记可见项，Esc 清除。"))
                Spacer(minLength: 0)
                Menu(studioText("批量操作")) {
                    ForEach(actions) { action in
                        let targets = selection.targets(for: action, in: workspace.rows)
                        Button(action.confirmationTitle(for: targets)) { workspace.presentBatch(action) }
                            .disabled(targets.isEmpty)
                    }
                    if selection.hiddenCandidateCount > 0 {
                        Divider()
                        Menu(studioText("同时纳入隐藏标记…")) {
                            ForEach(actions) { action in
                                let targets = selection.targets(for: action, in: workspace.rows, includingHidden: true)
                                let hiddenCount = targets.count - selection.targets(for: action, in: workspace.rows).count
                                if hiddenCount > 0 {
                                    Button(action.confirmationTitle(for: targets) + " · " + studioText("含 \(hiddenCount.formatted()) 项隐藏资源")) {
                                        workspace.presentBatch(action, includingHidden: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .disabled(selection.visibleCount + selection.hiddenCandidateCount == 0)
                .accessibilityIdentifier("desktopBatchActions")
            }
            Text(studioText("已标记：\(selection.visibleCount.formatted()) 项可见，\(selection.hiddenCount.formatted()) 项隐藏"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("desktopBatchSelectionCount")
            if selection.hiddenCount > 0 {
                Text(studioText("默认仅操作当前可见且符合筛选的标记。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selection.excludedParentCount > 0 {
                Text(studioText("不含 \(selection.excludedParentCount.formatted()) 个仅用于分组的父计划。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func filterBadge(_ value: String, title: String, icon: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: 5) {
                Label(value, systemImage: icon).lineLimit(1)
                Image(systemName: "xmark")
            }
        }
        .controlSize(.mini)
        .help(studioText("移除") + title + studioText("筛选"))
        .accessibilityLabel(studioText("移除") + title + studioText("筛选 ") + value)
    }

    private func resourceList(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        Group {
            if workspace.isBatchPage { batchResourceTable(width: width) }
            else if workspace.usesPodList { podList(rows, width: width) }
            else if workspace.usesPVCWorkbench { pvcResourceTable(rows, width: width) }
            else { resourceTable(rows, width: width) }
        }
        .id(workspace.request)
        .overlay {
            if rows.isEmpty && (!workspace.compactResourceLayout || workspace.batchMode) {
                if workspace.shouldShowListLoadingPlaceholder && workspace.listError == nil && workspace.inventoryAccess.authenticationIssue == nil {
                    ProgressView(studioText("正在读取资源…"))
                } else if let error = workspace.inventoryAccess.authenticationIssue ?? workspace.listError {
                    let parts = error.split(separator: "\n", maxSplits: 1)
                    ContentUnavailableView {
                        Label(parts.first.map(String.init) ?? studioText("读取失败"), systemImage: "exclamationmark.triangle")
                    } description: {
                        if let detail = parts.dropFirst().first { Text(String(detail)) }
                    } actions: {
                        Button(studioText("重试")) { workspace.refresh() }
                    }
                } else if workspace.updatedAt != nil {
                    let unfiltered = !workspace.hasActiveListFilters
                    if unfiltered, let title = configurationCreateTitle {
                        ContentUnavailableView {
                            Label(studioText("暂无资源"), systemImage: "tray")
                        } actions: {
                            configurationCreateButton(title)
                        }
                    } else {
                        ContentUnavailableView(unfiltered ? studioText("暂无资源") : studioText("没有符合筛选的资源"),
                                               systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
    }

    private func compactResourceGuidance(hasMatches: Bool) -> some View {
        let state = workspace.resourceGuidanceState(hasMatches: hasMatches)
        return VStack(alignment: .leading, spacing: 4) {
            DesktopInspectorGuidanceView(guide: workspace.kind.inspectorGuidance, state: state, compact: true,
                                          stateDetail: workspace.kind.inspectorGuidanceDetail(for: state))
            switch state {
            case .permissionDenied, .unavailable:
                Button(studioText("重试"), action: workspace.refresh).controlSize(.small)
                    .padding(.leading, 12)
            case .empty:
                if let title = configurationCreateTitle {
                    configurationCreateButton(title).padding(.leading, 12)
                }
            default: EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var pvcFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesktopPVCOverviewStrip(overview: workspace.pvcOverview, active: workspace.pvcFilter, toggle: workspace.togglePVCFilter)
            HStack(spacing: 6) {
                resourceSearchField
                Picker(studioText("列表排序"), selection: $workspace.pvcSort) {
                    ForEach(DesktopPVCSort.allCases) { sort in Text(sort.title).tag(sort) }
                }
                .labelsHidden().fixedSize()
                .accessibilityIdentifier("desktopPVCSorting")
                compactResourceFilterOptions
            }
            if let filter = workspace.pvcFilter {
                filterBadge(filter.title, title: studioText("筛选"), icon: "line.3.horizontal.decrease") {
                    workspace.togglePVCFilter(filter)
                }
            }
        }
        .controlSize(.small)
    }

    private func serviceFilters(width: CGFloat) -> some View {
        let stacksSearch = width < 330
        return VStack(alignment: .leading, spacing: 6) {
            if stacksSearch { resourceSearchField }
            HStack(spacing: 6) {
                if !stacksSearch { resourceSearchField }
                Picker(studioText("Service 类型"), selection: $workspace.serviceTypeFilter) {
                    Text(studioText("所有类型")).tag(nil as DesktopServiceDetails.Kind?)
                    ForEach(DesktopServiceDetails.Kind.allCases) { kind in Text(kind.rawValue).tag(Optional(kind)) }
                }
                .labelsHidden().fixedSize()
                .accessibilityIdentifier("desktopServiceTypeFilter")
                Spacer(minLength: 0)
                compactResourceFilterOptions
            }
            if !workspace.usesResourceList { batchControls(width: width) }
        }
        .controlSize(.small)
    }

    private func pvcListFooter(_ count: Int) -> some View {
        HStack {
            Text(studioText("显示 \(count.formatted()) / \(workspace.rows.count.formatted()) 个 PVC"))
            Spacer(minLength: 8)
            if let sample = workspace.pvcOverview.latestSample {
                let time = sample.formatted(date: .omitted, time: .standard)
                Text(studioText("最新用量采样 \(time)")).help(sample.formatted())
            }
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(alignment: .top) { Divider() }
    }

    private var savedResourceScrollOffset: Double? {
        workspace.request.flatMap { workspace.scrollOffset(for: $0) }
    }

    @ViewBuilder private var resourceScrollTracker: some View {
        if let request = workspace.request {
            DesktopResourceScrollTracker(offset: workspace.scrollOffset(for: request), ready: workspace.updatedAt != nil,
                                         canClampOffset: workspace.canClampListScrollOffset) { offset in
                workspace.saveScrollOffset(offset, for: request)
            }
            .id(request)
        }
    }

    private struct PodHoverNameColumn: NSViewRepresentable {
        let controller: PodHoverHelpController

        func makeNSView(context: Context) -> NSView {
            let view = PodHoverHelpAnchor()
            controller.nameColumn = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {}
    }

    private enum PodHoverKind {
        case identity, containers, versions

        var symbol: String {
            switch self {
            case .identity: "shippingbox"
            case .containers: "square.stack"
            case .versions: "tag"
            }
        }

        var preferredWidth: CGFloat { self == .identity ? 224 : 280 }
        var preferredHeight: CGFloat { self == .identity ? 158 : 220 }
    }

    private struct PodHoverDetail: Equatable {
        let value: String
        var label: String? = nil
        var count: Int? = nil
        var image: PodImageReference? = nil

        var accessibilityDescription: String {
            [label, value, count.map { "× \($0.formatted())" }].compactMap { $0 }.joined(separator: " · ")
        }

    }

    private struct PodHoverImageFields: View {
        let image: PodImageReference
        let showsTag: Bool
        let palette: WorkbenchPalette

        var body: some View {
            VStack(alignment: .leading, spacing: 7) {
                VStack(alignment: .leading, spacing: 3) {
                    fieldLabel(studioText("镜像地址"))
                    referenceText(image.repository)
                }
                if showsTag {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        fieldLabel(studioText("版本标签"))
                        if let tag = image.tag {
                            referenceText(tag)
                                .foregroundStyle(palette.configuration)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(palette.configuration.opacity(0.1), in: .rect(cornerRadius: 4))
                        } else {
                            Text(studioText("未指定镜像标签")).font(.caption).foregroundStyle(palette.muted)
                        }
                    }
                }
                if let digest = image.digest {
                    let parts = digest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    let hasAlgorithm = parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
                    let algorithm = hasAlgorithm ? parts[0].lowercased() : ""
                    let length = algorithm.dropFirst(3)
                    let label = if algorithm.hasPrefix("sha"), !length.isEmpty, length.allSatisfy(\.isNumber) { "SHA-\(length)" }
                        else if hasAlgorithm { algorithm.uppercased() }
                        else { studioText("镜像摘要") }
                    VStack(alignment: .leading, spacing: 3) {
                        fieldLabel(label)
                        referenceText(hasAlgorithm ? String(parts[1]) : digest, wrapEvery: 16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 7).padding(.vertical, 5)
                            .background(palette.well, in: .rect(cornerRadius: 5))
                    }
                }
            }
        }

        private func fieldLabel(_ value: String) -> some View {
            Text(verbatim: value).font(.caption2.weight(.semibold)).foregroundStyle(palette.muted)
        }

        private func referenceText(_ value: String, wrapEvery: Int = 18) -> some View {
            // Give long tags and digests a place to wrap without adding a visible hyphen.
            var result = ""
            var run = 0
            for character in value {
                if character.isLetter || character.isNumber {
                    if run == wrapEvery {
                        result.append("\u{200B}")
                        run = 0
                    }
                    run += 1
                } else {
                    run = 0
                }
                result.append(character)
            }
            return Text(verbatim: result)
                .font(.caption.monospaced())
                .foregroundStyle(palette.ink)
                .accessibilityLabel(Text(verbatim: value))
        }
    }

    private struct PodHoverHelp: NSViewRepresentable {
        let controller: PodHoverHelpController
        let kind: PodHoverKind
        let title: String
        let details: [PodHoverDetail]

        func makeNSView(context: Context) -> PodHoverHelpAnchor {
            let view = PodHoverHelpAnchor()
            view.controller = controller
            return view
        }

        func updateNSView(_ view: PodHoverHelpAnchor, context: Context) {
            if view.kind != kind || view.title != title || view.details != details {
                controller.anchorContentChanged(view)
                view.kind = kind
                view.title = title
                view.details = details
            }
        }

        static func dismantleNSView(_ view: PodHoverHelpAnchor, coordinator: ()) {
            view.controller?.unregister(view)
            view.controller = nil
        }
    }

    private final class PodHoverHelpAnchor: NSView {
        weak var controller: PodHoverHelpController?
        var kind: PodHoverKind = .identity
        var title = ""
        var details: [PodHoverDetail] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { controller?.register(self) }
            else { controller?.unregister(self) }
        }
    }

    @MainActor private final class PodHoverHelpController {
        private let anchors = NSHashTable<PodHoverHelpAnchor>.weakObjects()
        private weak var hovered: PodHoverHelpAnchor?
        private weak var panelAnchor: PodHoverHelpAnchor?
        weak var nameColumn: NSView?
        private var panel: NSView?
        private var monitor: Any?
        private var pendingShow: Task<Void, Never>?
        private var pendingClose: Task<Void, Never>?
        var enabled = true {
            didSet { if !enabled { dismiss() } }
        }

        func register(_ anchor: PodHoverHelpAnchor) {
            anchors.add(anchor)
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited,
                                                                    .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
                    guard let self else { return event }
                    return track(event)
                }
            }
        }

        func unregister(_ anchor: PodHoverHelpAnchor) {
            anchorContentChanged(anchor)
            anchors.remove(anchor)
            if anchors.count == 0, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        func anchorContentChanged(_ anchor: PodHoverHelpAnchor) {
            if hovered === anchor || panelAnchor === anchor { dismiss() }
        }

        private func track(_ event: NSEvent) -> NSEvent? {
            guard enabled, let window = event.window else { return event }
            if let panel, panel.window === window, panel.bounds.contains(panel.convert(event.locationInWindow, from: nil)) {
                if event.type != .mouseExited {
                    cancelShow()
                    cancelClose()
                    hovered = panelAnchor
                }
                if event.type == .scrollWheel, let scrollView = previewScrollView(in: panel) {
                    let clip = scrollView.contentView
                    let lineHeight = event.hasPreciseScrollingDeltas ? 1 : scrollView.verticalLineScroll
                    let delta = event.scrollingDeltaY * lineHeight
                    var visible = clip.bounds
                    visible.origin.y += clip.isFlipped ? -delta : delta
                    clip.scroll(to: clip.constrainBoundsRect(visible).origin)
                    scrollView.reflectScrolledClipView(clip)
                    return nil
                }
                return event
            }
            if event.type == .scrollWheel { dismiss(); return event }
            let anchor = anchors.allObjects.first {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor
                    && $0.bounds.intersection($0.visibleRect).contains($0.convert(event.locationInWindow, from: nil))
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                if hovered !== anchor { dismiss() }
                return event
            }
            guard let anchor else {
                cancelShow()
                hovered = nil
                if panel == nil { dismiss() }
                else if let panel, pendingClose == nil {
                    let cardBounds = panel.convert(panel.bounds, to: nil)
                    let path = panelAnchor.map { cardBounds.union($0.convert($0.bounds, to: nil)) }
                    let delay: Duration = path?.contains(event.locationInWindow) == true ? .milliseconds(400) : .milliseconds(180)
                    pendingClose = Task { [weak self] in
                        try? await Task.sleep(for: delay)
                        if !Task.isCancelled { self?.dismiss() }
                    }
                }
                return event
            }
            cancelClose()
            guard hovered !== anchor else { return event }
            cancelShow()
            hovered = anchor
            if panelAnchor === anchor { return event }
            pendingShow = Task { [weak self, weak anchor] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self, let anchor, anchor.window != nil else { return }
                show(anchor)
            }
            return event
        }

        private func previewScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view as? NSScrollView { return scrollView }
            for child in view.subviews {
                if let scrollView = previewScrollView(in: child) { return scrollView }
            }
            return nil
        }

        private func cancelShow() {
            pendingShow?.cancel()
            pendingShow = nil
        }

        private func cancelClose() {
            pendingClose?.cancel()
            pendingClose = nil
        }

        private func dismiss() {
            cancelShow()
            cancelClose()
            hovered = nil
            panel?.removeFromSuperview()
            panel = nil
            panelAnchor = nil
        }

        private func show(_ anchor: PodHoverHelpAnchor) {
            pendingShow = nil
            guard let windowContent = anchor.window?.contentView, let nameColumn,
                  nameColumn.window === anchor.window else { return }
            let attachment = anchor.convert(anchor.bounds, to: windowContent)
            let scrollView = anchor.enclosingScrollView
            let viewport = scrollView.map { $0.contentView.convert($0.contentView.bounds, to: windowContent) }
                ?? windowContent.bounds
            let column = nameColumn.convert(nameColumn.bounds, to: windowContent).insetBy(dx: 4, dy: 0)
            let panelArea = scrollView == nil ? column : viewport.intersection(windowContent.bounds).insetBy(dx: 8, dy: 0)
            // Leave room for the trailing restart column when the card expands into the list.
            let panelMaxX = max(column.maxX, panelArea.maxX - 40)
            let width = min(anchor.kind.preferredWidth, panelMaxX - panelArea.minX)
            guard width > 0 else { return }
            let row = if let table = scrollView?.documentView as? NSTableView,
                         case let index = table.row(at: anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: table)),
                         index >= 0 {
                table.convert(table.rect(ofRow: index), to: windowContent)
            } else {
                attachment.insetBy(dx: 0, dy: -18)
            }
            let dark = anchor.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let palette = WorkbenchPalette(scheme: dark ? .dark : .light)
            let isIdentity = anchor.kind == .identity
            let isContainerPreview = anchor.kind == .containers
            let tint = isIdentity ? palette.reference : palette.configuration
            let heading = HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: anchor.kind.symbol).accessibilityHidden(true)
                Text(verbatim: anchor.title).accessibilityAddTraits(.isHeader)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(tint.opacity(0.09))
            .fixedSize(horizontal: false, vertical: true)
            let detailSpacing: CGFloat = if isIdentity { 4 } else if isContainerPreview { 18 } else { 10 }
            let details = VStack(alignment: .leading, spacing: detailSpacing) {
                ForEach(Array(anchor.details.enumerated()), id: \.offset) { _, detail in
                    VStack(alignment: .leading, spacing: 5) {
                        if let label = detail.label {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: label)
                                    .font(.caption.weight(isContainerPreview ? .bold : .semibold))
                                    .foregroundStyle(tint)
                                if let count = detail.count {
                                    Spacer(minLength: 8)
                                    Text(verbatim: "× \(count.formatted())")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(tint)
                                        .fixedSize()
                                }
                            }
                        }
                        if let image = detail.image {
                            PodHoverImageFields(image: image, showsTag: detail.count == nil, palette: palette)
                        } else if detail.value != detail.label {
                            Text(verbatim: detail.value).font(.caption).foregroundStyle(palette.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .fixedSize(horizontal: false, vertical: true)
            let preview = VStack(spacing: 0) { heading; details }
            let idealHeight = NSHostingView(rootView: preview.frame(width: width)).fittingSize.height
            let preferredHeight = min(idealHeight, anchor.kind.preferredHeight)
            let gap: CGFloat = 4
            let flipped = windowContent.isFlipped
            let below = (flipped ? viewport.maxY - row.maxY : row.minY - viewport.minY) - 2 * gap
            let above = (flipped ? row.minY - viewport.minY : viewport.maxY - row.maxY) - 2 * gap
            let placeBelow = preferredHeight <= below || below >= above
            let height = min(preferredHeight, placeBelow ? below : above)
            guard height > 0 else { return }

            let shape = RoundedRectangle(cornerRadius: 8)
            let headingHeight = NSHostingView(rootView: heading.frame(width: width)).fittingSize.height
            let card = NSHostingView(rootView: Group {
                if idealHeight <= height {
                    preview
                } else if headingHeight <= height - 30 {
                    VStack(spacing: 0) {
                        heading
                        ScrollView { details }.scrollIndicators(.visible)
                    }
                } else {
                    ScrollView { preview }.scrollIndicators(.visible)
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .background(palette.surface)
            .clipShape(shape)
            .overlay { shape.strokeBorder(tint.opacity(0.26)) }
            .accessibilityElement(children: .contain))
            card.wantsLayer = true
            card.shadow = NSShadow()
            card.layer?.shadowOpacity = 0.14
            card.layer?.shadowRadius = 5
            card.layer?.shadowOffset = CGSize(width: 0, height: -2)

            let x = min(max(attachment.minX, panelArea.minX), panelMaxX - width)
            let y = if placeBelow { flipped ? row.maxY + gap : row.minY - height - gap }
                else { flipped ? row.minY - height - gap : row.maxY + gap }
            card.frame = CGRect(x: x, y: y, width: width, height: height)
            panel?.removeFromSuperview()
            windowContent.addSubview(card, positioned: .above, relativeTo: nil)
            panel = card
            panelAnchor = anchor
        }
    }

    private struct PodListColumnWidths {
        let status: CGFloat
        let number: CGFloat

        var hierarchyIndent: CGFloat { status >= 120 ? 14 : 10 }

        init(availableWidth: CGFloat) {
            if availableWidth >= 445 {
                status = 122
                number = 46
            } else if availableWidth >= 380 {
                status = 78
                number = 46
            } else {
                status = 60
                number = 34
            }
        }
    }

    private let podDisclosureWidth: CGFloat = 12
    private let podNameSpacing: CGFloat = 7
    private let podColumnSpacing: CGFloat = 6
    private let podRowVerticalPadding: CGFloat = 2
    private let podWorkloadSpacing: CGFloat = 8

    private func podList(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let grouped = workspace.groupPodsByWorkload
        let sections = grouped ? workspace.podListSections : []
        let path = podDisclosurePath(in: sections, visible: rows)
        let location = PodLocation(selection: workspace.selection, path: path?.map(\.id), grouped: grouped)
        let columnWidths = PodListColumnWidths(availableWidth: width)
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                podColumns(widths: columnWidths, measuresNameColumn: true) {
                    podColumnHeader(studioText("名称"), kind: nil)
                } status: {
                    podColumnHeader(studioText("状态"), kind: .status)
                } readiness: {
                    podColumnHeader(studioText("就绪"), kind: .ready)
                } restarts: {
                    podColumnHeader(studioText("重启"), kind: .restarts)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 20).padding(.vertical, 6)
                .background(palette.well)
                Divider()
                List(selection: resourceSelection(rows, preservingGroupedPod: true)) {
                    if grouped {
                        ForEach(sections) { section in
                            Section {
                                ForEach(section.items) { item in
                                    switch item {
                                    case .group(let group):
                                        podWorkloadRows(group, widths: columnWidths,
                                                        spacingBefore: item.id == section.items.first?.id ? 0 : podWorkloadSpacing)
                                    case .pod(let row): podItem(row, widths: columnWidths)
                                    }
                                }
                            } header: {
                                Text(section.id.title)
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .textCase(nil).accessibilityAddTraits(.isHeader)
                            }
                        }
                    } else {
                        ForEach(rows) { row in
                            podItem(row, widths: columnWidths)
                        }
                    }
                }
                .listStyle(.plain)
                .background { resourceScrollTracker }
                // Grouping reparents rows. Recreate the native list so it doesn't mutate the selection during the move.
                .id(workspace.groupPodsByWorkload)
                .id(workspace.podListIdentity)
                .focused($resourceTableFocused)
                .accessibilityIdentifier("desktopResourceTable")
                .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
                }
                .onKeyPress(.return) {
                    guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return .ignored }
                    workspace.inspectSelection()
                    return .handled
                }
            }
            .onAppear {
                let locating = workspace.relatedPodTarget != nil
                if locating || savedResourceScrollOffset == nil {
                    revealGroupedPod(path, with: proxy, respectingDisclosure: !locating)
                }
            }
            .onChange(of: workspace.relatedPodTarget) { _, target in
                if let target, workspace.selectedRow?.reference == target { revealGroupedPod(path, with: proxy) }
            }
            .onChange(of: location) { old, new in
                let locating = workspace.relatedPodTarget != nil && workspace.relatedPodTarget == workspace.selectedRow?.reference
                revealGroupedPod(path, with: proxy, respectingDisclosure: old.selection == new.selection && !locating)
            }
        }
    }

    @ViewBuilder private func podWorkloadRows(_ group: DesktopPodGroup, widths: PodListColumnWidths,
                                              spacingBefore: CGFloat) -> some View {
        let showsNamespace = group.members.totalCount == 1
        let expanded = isPodGroupExpanded(group.disclosure)
        podGroupHeader(group, widths: widths, expanded: expanded, spacingBefore: spacingBefore)
        if expanded {
            ForEach(group.revisions) { revision in
                let revisionExpanded = isPodGroupExpanded(revision.disclosure)
                podRevisionHeader(revision, widths: widths, expanded: revisionExpanded)
                if revisionExpanded {
                    ForEach(revision.members.prioritizedPods) { row in
                        podItem(row, widths: widths, group: group, revisionTitle: revision.title,
                                depth: 2, showsNamespace: showsNamespace)
                    }
                }
            }
            ForEach(group.directPods) { row in
                podItem(row, widths: widths, group: group, depth: 1, showsNamespace: showsNamespace)
            }
        }
    }

    private struct PodLocation: Equatable {
        let selection: DesktopResourceRow.ID?
        let path: [DesktopResourceReference]?
        let grouped: Bool
    }

    private func podDisclosurePath(in sections: [DesktopPodGroup.Section],
                                   visible rows: [DesktopResourceRow]) -> [DesktopPodGroup.Disclosure]? {
        guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return nil }
        for section in sections {
            for item in section.items {
                if case .group(let group) = item, let path = group.disclosurePath(to: selection) { return path }
            }
        }
        return []
    }

    private func podDisclosureOverride(for id: DesktopResourceReference) -> Bool? {
        podFilters.isActive ? filteredPodDisclosure[id] : podDisclosure[id]
    }

    private func isPodGroupExpanded(_ group: DesktopPodGroup.Disclosure) -> Bool {
        group.isExpanded(whenFiltering: podFilters.isActive, override: podDisclosureOverride(for: group.id))
    }

    private func setPodGroupExpanded(_ expanded: Bool, for id: DesktopResourceReference) {
        if podFilters.isActive { filteredPodDisclosure[id] = expanded }
        else { podDisclosure[id] = expanded }
    }

    private func revealGroupedPod(_ path: [DesktopPodGroup.Disclosure]?, with proxy: ScrollViewProxy,
                                  respectingDisclosure: Bool = false) {
        guard let path, let selection = workspace.selection else { return }
        if respectingDisclosure && path.contains(where: { podDisclosureOverride(for: $0.id) == false }) { return }
        for group in path where !isPodGroupExpanded(group) {
            setPodGroupExpanded(true, for: group.id)
        }
        // Wait for the native list to finish reconciling selection and disclosure before scrolling.
        let grouped = workspace.groupPodsByWorkload
        let scope = workspace.listScopeGeneration
        Task { @MainActor in
            guard workspace.selection == selection, workspace.listScopeGeneration == scope,
                  workspace.usesPodList, workspace.groupPodsByWorkload == grouped else { return }
            proxy.scrollTo(selection)
            workspace.didRevealRelatedPod(workspace.selectedRow?.reference)
        }
    }

    private var podRowInsets: EdgeInsets { .init(top: 0, leading: 12, bottom: 0, trailing: 12) }

    private func podColumnHeader(_ title: String, kind: DesktopResourceColumn.Kind?) -> some View {
        let active = workspace.sortOrder.first
        let selected = active?.column?.kind == kind
        let descending = selected && active?.order == .reverse
        return Button {
            let column = kind.map { DesktopResourceColumn(kind: $0) }
            workspace.sortOrder = [.init(column: column, order: selected && !descending ? .reverse : .forward)]
        } label: {
            HStack(spacing: 2) {
                Text(title)
                if selected {
                    Image(systemName: descending ? "chevron.down" : "chevron.up")
                        .font(.caption2).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(studioText("按\(title)排序"))
        .help(studioText("按\(title)排序"))
    }

    private func podColumns<Name: View, Status: View, Readiness: View, Restarts: View>(
        widths: PodListColumnWidths, measuresNameColumn: Bool = false,
        @ViewBuilder name: () -> Name, @ViewBuilder status: () -> Status,
        @ViewBuilder readiness: () -> Readiness, @ViewBuilder restarts: () -> Restarts
    ) -> some View {
        HStack(spacing: podColumnSpacing) {
            name().frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                .background {
                    if measuresNameColumn { PodHoverNameColumn(controller: podHoverHelp) }
                }
            status().frame(width: widths.status, alignment: .leading)
            readiness().lineLimit(1).minimumScaleFactor(0.7).frame(width: widths.number, alignment: .center)
            restarts().lineLimit(1).minimumScaleFactor(0.7).frame(width: widths.number, alignment: .center)
        }
        .frame(maxWidth: .infinity)
    }

    private func podGroupHeader(_ group: DesktopPodGroup, widths: PodListColumnWidths,
                                expanded: Bool, spacingBefore: CGFloat) -> some View {
        let count = podGroupCountTitle(group.members)
        let ownerKind = group.owner.kind.presetKind?.title ?? (group.owner.kind == .jobs ? "Job" : group.owner.kind.title)
        let kindTint = podGroupTint(group.owner.kind)
        let compact = widths.status < 120
        let groupDetails = [ownerKind + " · " + group.owner.namespace, count]
        let heading = podItemTitle(group.owner.name, details: groupDetails).fontWeight(.semibold)
        return podDisclosureHeader(group.disclosure, members: group.members, widths: widths,
                                   expanded: expanded, spacingBefore: spacingBefore, markerTint: expanded ? kindTint : nil) {
            HStack(spacing: podNameSpacing) {
                podNameIcon(podGroupSymbol(group.owner.kind), tint: kindTint, compact: compact)
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            heading
                            resourceMetadataBadge(ownerKind, tint: kindTint)
                            podGroupCount(count)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        HStack(spacing: 5) {
                            heading
                            podGroupCount(count)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        heading
                    }
                    podGroupImages(group.members.imageVersions, namespace: group.owner.namespace)
                    if group.deploymentOwnershipUnknown {
                        Text(studioText("Deployment 归属未知"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .accessibilityIdentifier("desktopPodGroup-" + (group.owner.uid ?? group.owner.name))
    }

    private func podRevisionHeader(_ revision: DesktopPodGroup.Revision, widths: PodListColumnWidths, expanded: Bool) -> some View {
        let count = podGroupCountTitle(revision.members)
        let heading = podItemTitle(revision.title, details: [revision.id.name, count])
            .fontWeight(.semibold)
            .accessibilityLabel(revision.title + " · " + count)
        return podDisclosureHeader(revision.disclosure, members: revision.members, widths: widths,
                                   expanded: expanded, isRevision: true) {
            HStack(spacing: podNameSpacing) {
                podNameIcon("square.on.square", tint: palette.network, compact: widths.status < 120)
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            heading
                            podGroupCount(count).accessibilityHidden(true)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        heading
                    }
                    podGroupImages(revision.members.imageVersions, namespace: "")
                }
            }
        }
        .accessibilityIdentifier("desktopPodRevision-" + (revision.id.uid ?? revision.id.name))
    }

    private func podGroupCountTitle(_ members: DesktopPodGroup.Members) -> String {
        let visible = members.pods.count.formatted()
        let total = members.totalCount.formatted()
        if podFilters.isActive || members.pods.count != members.totalCount { return studioText("匹配 \(visible)/\(total)") }
        return studioText("\(total) 个 Pod")
    }

    private func podDisclosureHeader<Name: View>(_ disclosure: DesktopPodGroup.Disclosure, members: DesktopPodGroup.Members,
                                                  widths: PodListColumnWidths, expanded: Bool, isRevision: Bool = false,
                                                  spacingBefore: CGFloat = 0, markerTint: Color? = nil,
                                                  @ViewBuilder name: () -> Name) -> some View {
        let states = members.states
        let ready = states[.ready, default: 0].formatted()
        let visible = members.pods.count.formatted()
        let restarts = members.pods.reduce(0) { $0 + $1.restarts }
        let indent = isRevision ? widths.hierarchyIndent : 0
        return Button { setPodGroupExpanded(!expanded, for: disclosure.id) } label: {
            podColumns(widths: widths) {
                HStack(spacing: podNameSpacing) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: podDisclosureWidth)
                        .background(alignment: .leading) {
                            if let markerTint {
                                Capsule()
                                    .fill(markerTint.opacity(contrast == .increased ? 1 : 0.76))
                                    .frame(width: 2, height: 12)
                                    .offset(x: -4)
                                    .allowsHitTesting(false)
                            }
                        }
                        .accessibilityHidden(true)
                    name()
                }
                .padding(.leading, indent)
            } status: {
                podStatusSummary(states, width: widths.status)
            } readiness: {
                if states[.completed] == members.pods.count { emptyPodValue(studioText("就绪不适用")) }
                else {
                    Text("\(ready)/\(visible)").monospacedDigit()
                        .help(studioText("已就绪 Pod / 当前显示 Pod"))
                        .accessibilityLabel(studioText("已就绪 Pod \(ready)/\(visible)"))
                }
            } restarts: {
                podItemRestarts(restarts)
            }
            .padding(.vertical, isRevision ? 3 : 5).frame(minHeight: isRevision ? 32 : 42).contentShape(Rectangle())
            .padding(.vertical, podRowVerticalPadding)
        }
        .buttonStyle(.plain)
        .padding(.top, spacingBefore)
        .listRowInsets(podRowInsets).selectionDisabled()
        .accessibilityValue(studioText(expanded ? "已展开" : "已折叠"))
        .accessibilityHint(studioText(expanded ? "折叠 Pod 组" : "展开 Pod 组"))
    }

    private func podStatusSummary(_ counts: [DesktopPodState: Int], width: CGFloat) -> some View {
        let states = DesktopPodState.allCases.filter { counts[$0] != nil }
        let columns = width >= 120 ? 3 : 2
        let spacing: CGFloat = 4
        let cellWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let rowCount = (states.count + columns - 1) / columns
        // Lay out all status marks with the native list row so scrolling cannot leave a lazy cell at the wrong origin.
        return Grid(alignment: .leading, horizontalSpacing: spacing, verticalSpacing: 3) {
            ForEach(0..<rowCount, id: \.self) { row in
                GridRow {
                    ForEach(states.dropFirst(row * columns).prefix(columns), id: \.self) { state in
                        DesktopPodStatusMark(state: state, count: counts[state])
                            .frame(width: cellWidth, alignment: .leading)
                    }
                }
            }
        }
        .font(.caption)
    }

    private func podGroupSymbol(_ kind: DesktopResourceKind) -> String {
        switch kind {
        case .statefulsets: "externaldrive"
        case .daemonsets: "point.3.connected.trianglepath.dotted"
        case .jobs: "checklist"
        default: kind.symbol
        }
    }

    private func podGroupTint(_ kind: DesktopResourceKind) -> Color {
        switch kind {
        case .deployments, .jobs: palette.configuration
        case .statefulsets, .daemonsets: palette.network
        default: palette.reference
        }
    }

    private func podItemTitle(_ value: String, details: [String]) -> some View {
        Text(value).font(.callout).lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
            .background {
                PodHoverHelp(controller: podHoverHelp, kind: .identity, title: value, details: details.map { PodHoverDetail(value: $0) })
            }
    }

    private func podGroupCount(_ value: String) -> some View {
        Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
    }

    private func podNameIcon(_ symbol: String, tint: Color, compact: Bool) -> some View {
        DesktopResourceIdentityIcon(symbol: symbol, tint: tint, compact: compact)
    }

    private func resourceMetadataBadge(_ title: String, symbol: String? = nil, suffix: String? = nil,
                                       tint: Color, monospaced: Bool = false) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.caption2).accessibilityHidden(true) }
            Text(title).fontDesign(monospaced ? .monospaced : .default).lineLimit(1).truncationMode(.middle)
            if let suffix { Text(suffix).monospacedDigit().fixedSize() }
        }
        .font(.caption.weight(.medium)).foregroundStyle(tint)
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    private func resourceNamespaceBadge(_ namespace: String) -> some View {
        let label = studioText("命名空间") + " · " + namespace
        return resourceMetadataBadge(namespace, symbol: "square.stack", tint: palette.network)
            .help(label).accessibilityLabel(label)
    }

    private func podGroupImages(_ versions: [DesktopPodGroup.ImageVersion], namespace: String) -> some View {
        let imageHelp = versions.map { version in
            let tag = version.image.map { $0.tag ?? studioText("未指定镜像标签") }
            return PodHoverDetail(value: version.image?.fullName ?? version.label, label: tag ?? version.label,
                                  count: version.count, image: version.image)
        }
        let scope = namespace.isEmpty ? "" : studioText("命名空间") + " · " + namespace + " · "
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                podVersionsLine(versions, limit: 2)
                if !namespace.isEmpty { resourceNamespaceBadge(namespace) }
            }
            .fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 2).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false, showsCount: false).fixedSize(horizontal: true, vertical: false)
            if let first = versions.first {
                let more = versions.count - 1
                resourceMetadataBadge(first.label, suffix: more > 0 ? "+\(more.formatted())" : nil,
                                      tint: first.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scope + studioText("镜像版本") + " · "
                            + versions.map { "\($0.label) × \($0.count.formatted())" }.joined(separator: " · "))
        .accessibilityIdentifier("desktopPodGroupImageVersions")
        .background { PodHoverHelp(controller: podHoverHelp, kind: .versions, title: studioText("镜像版本"), details: imageHelp) }
    }

    private func podVersionsLine(_ versions: [DesktopPodGroup.ImageVersion], limit: Int,
                                 showsIcon: Bool = true, showsCount: Bool = true) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(versions.prefix(limit).enumerated()), id: \.offset) { index, version in
                let count = versions.count > 1 && showsCount ? "×\(version.count.formatted())" : nil
                resourceMetadataBadge(version.label, symbol: showsIcon && index == 0 ? "tag" : nil, suffix: count,
                                      tint: version.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
            if versions.count > limit {
                resourceMetadataBadge("+\((versions.count - limit).formatted())", tint: palette.muted).fixedSize()
            }
        }
    }

    private func podItem(_ row: DesktopResourceRow, widths: PodListColumnWidths, group: DesktopPodGroup? = nil,
                         revisionTitle: String? = nil, depth: Int = 0, showsNamespace: Bool = true) -> some View {
        let state = DesktopPodState(row)
        let workload = group?.owner
        let replica = workload?.kind == .deployments && row.controllerOwner?.kind == .replicasets ? row.controllerOwner : nil
        let ownershipRevision = DesktopPodGroup.ownershipRevision(for: row, workload: workload, replicaSets: workspace.podReplicaSets)
        let confirmedRevision = ownershipRevision.number
        let confirmedRevisionTitle = confirmedRevision.map { studioText("修订 #\($0.formatted())") } ?? revisionTitle
        let indent = depth > 0 ? podDisclosureWidth + podNameSpacing + CGFloat(depth) * widths.hierarchyIndent : 0
        let namespace = showsNamespace && workspace.namespace.isAggregate ? row.namespace : nil
        let customLabel = row.labels[subtitleLabel].map { "\(subtitleLabel)=\($0)" }
        let revision = replica.map { owner in
            row.labels["pod-template-hash"].flatMap { owner.name.hasSuffix("-" + $0) ? $0 : nil } ?? owner.name
        }
        let owner = row.controllerOwner.map { ($0.kind.presetKind?.title ?? $0.kind.title) + "/" + $0.name }
        let namespaceDetail = studioText("命名空间") + " · " + row.namespace
        let workloadDetail = workload.map { studioText("所属工作负载") + " · " + $0.name }
        let displayedRevision = confirmedRevisionTitle ?? replica?.name
        let ancestry = [namespaceDetail, workloadDetail, confirmedRevisionTitle].compactMap { $0 }
        let context = ancestry + [owner, customLabel].compactMap { $0 }
        let showsOwnership = workload != nil && workspace.selection == row.id
        return podColumns(widths: widths) {
            HStack(spacing: podNameSpacing) {
                podNameIcon("shippingbox", tint: palette.reference, compact: widths.status < 120)
                VStack(alignment: .leading, spacing: 3) {
                    podItemTitle(row.name, details: context)
                        .fontWeight(.medium)
                        .accessibilityLabel(([row.name] + ancestry).joined(separator: " · "))
                    let imageSubtitle = podImageSubtitle(row.pod, namespace: namespace, revision: revision,
                                                         replica: replica?.name, customLabel: customLabel,
                                                         showsHoverHelp: !showsOwnership)
                    if let group {
                        ZStack(alignment: .leading) {
                            // Reserve the subtitle line when a grouped Pod has no image details.
                            Text(verbatim: " ").font(.caption.weight(.medium)).padding(.vertical, 1).hidden()
                            imageSubtitle.opacity(showsOwnership ? 0 : 1)
                                .allowsHitTesting(!showsOwnership)
                                .accessibilityHidden(showsOwnership)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) {
                            if showsOwnership {
                                podOwnershipSubtitle(group, namespace: workspace.namespace.isAggregate ? row.namespace : nil,
                                                     revisionTitle: displayedRevision,
                                                     revision: ownershipRevision)
                                    .background {
                                        let details = [namespaceDetail, workloadDetail, displayedRevision].compactMap { $0 }
                                        PodHoverHelp(controller: podHoverHelp, kind: .identity, title: row.name,
                                                     details: details.map { PodHoverDetail(value: $0) })
                                    }
                            }
                        }
                    } else {
                        imageSubtitle
                    }
                }
            }
            .padding(.leading, indent)
        } status: {
            DesktopPodStatusMark(state: state, detail: widths.status >= 120 ? row.presentationStatus.title : nil,
                                 showsLabel: widths.status >= 75)
                .font(.caption.weight(.medium)).minimumScaleFactor(0.82)
                .help(row.presentationStatus.title)
        } readiness: {
            if !row.ready.isEmpty, state != .completed { podReadiness(row.ready) }
            else { emptyPodValue(studioText(state == .completed ? "就绪不适用" : "就绪数据不可用")) }
        } restarts: {
            podItemRestarts(row.restarts)
        }
        .padding(.vertical, 3).frame(minHeight: 31).contentShape(Rectangle())
        .padding(.vertical, podRowVerticalPadding)
        .background { DesktopResourceRowIdentity(id: row.id) }
        .accessibilityHint(studioText("单击检查 Pod，双击查看日志"))
        .accessibilityAction(named: Text(studioText("检查资源"))) { inspectPod(row) }
        .accessibilityAction(named: Text(studioText("查看日志"))) { workspace.openPodRowLog(row) }
        .listRowInsets(podRowInsets).tag(row.id).id(row.id)
        .accessibilityIdentifier("desktopPodItem-" + row.id)
    }

    private func podOwnershipSubtitle(_ group: DesktopPodGroup, namespace: String?,
                                      revisionTitle: String?, revision: DesktopPodGroup.OwnershipRevision) -> some View {
        let qualifiedName = namespace.map { $0 + "/" + group.owner.name } ?? group.owner.name
        let fullPath = [qualifiedName, revisionTitle].compactMap { $0 }.joined(separator: " › ")
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: fullPath).fixedSize(horizontal: true, vertical: false)
            if let revisionTitle, revision.number == nil {
                HStack(spacing: 2) {
                    compactPodOwnershipName(group, showsNamespace: namespace != nil, revision: revision)
                    Text(verbatim: "› " + revisionTitle).truncationMode(.middle)
                }
            } else {
                compactPodOwnershipName(group, showsNamespace: namespace != nil, revision: revision)
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .padding(.vertical, 1)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func compactPodOwnershipName(_ group: DesktopPodGroup, showsNamespace: Bool,
                                         revision: DesktopPodGroup.OwnershipRevision) -> some View {
        let compact = group.compactOwnershipPaths(showsNamespace: showsNamespace, revision: revision)
        let suffix = revision.number.map { "›#" + $0.formatted() } ?? ""
        var seen: Set<String> = []
        let distinctPaths = compact.paths.filter { seen.insert($0).inserted }
        return ViewThatFits(in: .horizontal) {
            ForEach(distinctPaths, id: \.self) { path in
                Text(verbatim: path + suffix)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(verbatim: compact.fallback + suffix)
                .allowsTightening(true)
                .minimumScaleFactor(0.8)
                .truncationMode(.head)
        }
        .font(.caption2.weight(.medium))
    }

    @ViewBuilder private func podImageSubtitle(_ pod: PodResult?, namespace: String? = nil, revision: String? = nil,
                                              replica: String? = nil, customLabel: String? = nil,
                                              showsHoverHelp: Bool = true) -> some View {
        let applicationContainers = pod?.applicationContainers ?? []
        let image = pod?.primaryApplicationContainer?.declaredImage
        let replicaLabel = replica.map { "ReplicaSet · " + $0 }
        if let image {
            let context = [namespace, replicaLabel, customLabel].compactMap { $0 }.joined(separator: " · ")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers, showsHoverHelp: showsHoverHelp)
                    podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
                }
                .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers, context: context, showsHoverHelp: showsHoverHelp)
                    if let namespace { resourceNamespaceBadge(namespace).fixedSize() }
                }
                .fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context, showsHoverHelp: showsHoverHelp)
                    .fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context, compact: true, showsHoverHelp: showsHoverHelp)
            }
        } else {
            podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
        }
    }

    @ViewBuilder private func podItemContext(namespace: String?, revision: String?, replicaLabel: String?, customLabel: String?) -> some View {
        if namespace != nil || revision != nil || customLabel != nil {
            HStack(spacing: 4) {
                if let namespace { resourceNamespaceBadge(namespace) }
                if let revision, let replicaLabel {
                    resourceMetadataBadge(revision, symbol: "square.on.square", tint: palette.network, monospaced: true)
                        .help(replicaLabel).accessibilityLabel(replicaLabel)
                }
                if let customLabel {
                    resourceMetadataBadge(customLabel, tint: palette.muted, monospaced: true).help(customLabel)
                }
            }
        }
    }

    private func podImageTag(_ image: PodImageReference, containers: [PodResult.Container], context: String = "",
                             compact: Bool = false, showsHoverHelp: Bool) -> some View {
        let more = containers.count - 1
        var details = containers.map { container in
            let reference = container.declaredImage
            return PodHoverDetail(value: reference?.fullName ?? studioText("镜像未知"), label: container.name, image: reference)
        }
        if !context.isEmpty { details.append(PodHoverDetail(value: context)) }
        let label = studioText("容器镜像")
        let title = if compact, let tag = image.tag { tag }
            else if compact, image.digest != nil { image.compactVersion }
            else { image.compactName }
        return resourceMetadataBadge(title, symbol: compact ? nil : "tag", suffix: more > 0 ? "+\(more.formatted())" : nil,
                                     tint: palette.configuration, monospaced: true)
            .background {
                if showsHoverHelp { PodHoverHelp(controller: podHoverHelp, kind: .containers, title: label, details: details) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label + " · " + details.map(\.accessibilityDescription).joined(separator: "\n"))
            .accessibilityIdentifier("desktopPodItemImage")
    }

    private func emptyPodValue(_ label: String) -> some View {
        Text("—").foregroundStyle(.tertiary).accessibilityLabel(label).help(label)
    }

    @ViewBuilder private func podItemRestarts(_ count: Int) -> some View {
        if count > 0 {
            let value = count.formatted()
            let label = studioText("重启 \(value)")
            Label(value, systemImage: "arrow.counterclockwise")
                .font(.caption.monospacedDigit()).foregroundStyle(palette.warning)
                .help(label).accessibilityLabel(label)
        } else { emptyPodValue(studioText("重启 \(count.formatted())")) }
    }

    private func inspectPod(_ row: DesktopResourceRow) {
        workspace.selection = row.id
        workspace.inspectSelection(tab: .overview)
    }

    private func podReadiness(_ value: String) -> some View {
        Text(value).monospacedDigit().foregroundStyle(.secondary)
            .help(studioText("就绪容器 / 应用容器"))
            .accessibilityLabel(studioText("容器就绪 \(value)"))
    }

    private func podRestartMark(_ count: Int) -> some View {
        let value = count.formatted()
        let label = studioText("重启 \(value)")
        return Label(value, systemImage: "arrow.counterclockwise")
            .font(.caption.monospacedDigit()).foregroundStyle(palette.warning).fixedSize()
            .help(label).accessibilityLabel(label)
    }

    private func resourceSelection(_ rows: [DesktopResourceRow], preservingGroupedPod: Bool = false)
        -> Binding<DesktopResourceRow.ID?> {
        let request = workspace.request
        return Binding(get: { workspace.selection }, set: { selection in
            guard workspace.request == request, workspace.selection != selection else { return }
            if selection == nil, let current = workspace.selection {
                let isVisible = rows.contains { $0.id == current }
                if (preservingGroupedPod && isVisible) || (workspace.relationInspection != nil && !isVisible) { return }
            }
            workspace.dismissRelationInspection()
            workspace.dismissFoundResource()
            workspace.selection = selection
            if selection != nil {
                if workspace.kind.configurationKind != nil { workspace.inspectSelection(tab: .data) }
                else if workspace.usesPVCWorkbench { workspace.inspectSelection(tab: .overview) }
            }
        })
    }

    private func pvcResourceTable(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let showBinding = width >= 365
        let showAllocation = width >= 465
        let showPods = width >= 535
        let now = Date.now
        let table = Table(rows, selection: resourceSelection(rows)) {
            TableColumn(studioText("PVC / 命名空间")) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                    let metadata = [row.namespace, row.pvc?.storageClass].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(metadata)
                    if !showBinding || !showAllocation {
                        HStack(spacing: 5) {
                            if !showBinding { pvcBinding(workspace.pvcEntry(for: row, at: now), compact: true) }
                            if !showAllocation { pvcAllocation(row, compact: true) }
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .width(min: 112, ideal: 167)
            if showBinding {
                TableColumn(studioText("绑定")) { row in pvcBinding(workspace.pvcEntry(for: row, at: now)) }
                    .width(min: 62, ideal: 74, max: 94)
            }
            if showAllocation {
                TableColumn(studioText("已分配")) { row in pvcAllocation(row) }
                    .width(min: 65, ideal: 82, max: 110)
            }
            TableColumn(studioText("使用率 / 可用")) { row in
                DesktopPVCUsageView(entry: workspace.pvcEntry(for: row, at: now))
            }
            .width(min: 98, ideal: 140)
            if showPods {
                TableColumn("Pod") { row in
                    let count = workspace.pvcEntry(for: row, at: now).inventory?.consumers.count
                    Text(count?.formatted() ?? "—").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary).help(studioText("引用此 PVC 的 Pod"))
                }
                .width(min: 31, ideal: 36, max: 48)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .transformEnvironment(\.defaultMinListRowHeight) { $0 = max($0, showAllocation ? 44 : 50) }
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
        }
        .onKeyPress(.return) {
            guard workspace.selectedRow != nil else { return .ignored }
            workspace.inspectSelection(tab: .overview)
            return .handled
        }
        .focused($resourceTableFocused)
        .accessibilityIdentifier("desktopResourceTable")
        return ScrollViewReader { proxy in
            table.id([showBinding, showAllocation, showPods])
                .background { resourceScrollTracker }
                .onAppear {
                    if savedResourceScrollOffset == nil, let selection = workspace.selection { proxy.scrollTo(selection) }
                }
                .onChange(of: workspace.selection) { _, selection in
                    if let selection { proxy.scrollTo(selection) }
                }
        }
    }

    private func pvcBinding(_ entry: DesktopPVCEntry, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            StudioStatusLabel(entry.row.presentationStatus, icon: "circle.fill").lineLimit(1)
            if let detail = entry.bindingDetail {
                Text(detail).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(compact ? 1 : 2).help(detail)
            }
        }
    }

    private func pvcAllocation(_ row: DesktopResourceRow, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(DesktopPVCStorage.format(row.pvc?.allocated)).font(.caption)
                .lineLimit(1).minimumScaleFactor(0.8)
            if let request = row.pvc?.requested, request != row.pvc?.allocated {
                let value = DesktopPVCStorage.format(request)
                Text(studioText("申请 \(value)")).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .monospacedDigit()
        .foregroundStyle(compact ? .secondary : .primary)
    }

    private func resourceTable(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let workload = workspace.kind.hasReplicaWorkbench
        let configuration = workspace.kind.configurationKind != nil
        let usesResourceList = workspace.usesResourceList && !workload
        let showNamespace = workspace.namespace.isAggregate && !workspace.kind.clusterScoped
        let available = columns.filter { $0.visible && ($0.kind != .namespace || showNamespace) }
        let layout = DesktopColumnLayout.fitting(usesResourceList ? [] : available, width: width, batchMode: workspace.batchMode,
                                                  resource: workspace.kind)
        let fallbackStatus = available.contains { $0.kind == .status } && !layout.columns.contains { $0.kind == .status }
        let fallbackReadiness = available.contains { $0.kind == .ready } && !layout.columns.contains { $0.kind == .ready }
        let fallbackAge = available.contains { $0.kind == .created } && !layout.columns.contains { $0.kind == .created }
        let parents = workload && workspace.kind == .deployments && !workspace.batchMode
            ? Dictionary(uniqueKeysWithValues: rows.map { ($0.reference, $0) }) : [:]
        let groups = parents.mapValues { workspace.revisions(for: $0).active }
        let displayRows = rows.flatMap { row in
            workspace.expandedDeployments.contains(row.reference) ? [row] + (groups[row.reference] ?? []) : [row]
        }
        let selectedID = workloadTableSelection(displayRows, parents: parents)
        let columnIdentity = [usesResourceList ? "list" : "table", workspace.batchMode ? "batch" : "single"]
            + layout.columns.map(\.id)
        let table = Table(displayRows, selection: workload ? selectedID : resourceSelection(rows), sortOrder: $workspace.sortOrder) {
            if workspace.batchMode {
                TableColumn(studioText("标记")) { row in
                    Toggle(studioText("标记") + " " + row.name, isOn: Binding(
                        get: { workspace.batchMarks.contains(row.id) },
                        set: { workspace.mark(row, enabled: $0) }
                    ))
                    .labelsHidden().disabled(row.reference.uid == nil)
                }
                .width(DesktopColumnLayout.batchColumnWidth)
            }
            TableColumn(Text(studioText("名称")), sortUsing: DesktopTableSort()) { row in
                if workload {
                    let parent = row.deploymentController.flatMap { parents[$0] }
                    workloadNameCell(row, parent: parent, expandable: !(groups[row.reference] ?? []).isEmpty,
                                     fallbackStatus: fallbackStatus, fallbackReadiness: fallbackReadiness, fallbackAge: fallbackAge)
                } else if row.reference.kind.configurationKind != nil {
                    configurationResourceCell(row)
                } else if row.reference.kind == .ingresses {
                    ingressResourceCell(row)
                } else if row.reference.kind == .services && !workspace.batchMode {
                    serviceResourceCell(row)
                } else if usesResourceList {
                    resourceListCell(row, showNamespace: showNamespace)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                        if let pod = row.pod { podImageSubtitle(pod) }
                        if fallbackStatus, !row.status.isEmpty {
                            resourceStatus(row, lineLimit: 2)
                        }
                    }
                }
            }
            .width(min: max(DesktopColumnLayout.minimumNameWidth, layout.nameWidth - 24),
                   ideal: layout.nameWidth, max: layout.nameWidth)
            TableColumnForEach(layout.columns) { item in
                resourceColumn(item)
            }
        }
        .tableColumnHeaders(usesResourceList ? .hidden : .visible)
        .tableStyle(.inset(alternatesRowBackgrounds: !displayRows.isEmpty && !usesResourceList && !workload))
        .transformEnvironment(\.defaultMinListRowHeight) { height in
            if configuration { height = max(height, 52) }
            if workspace.kind == .services && !workspace.batchMode { height = max(height, 47) }
        }
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) {
                resourceContextActions(row)
            } else if let replica = displayRows.first(where: { ids.contains($0.id) }),
                      let parent = replica.deploymentController.flatMap({ parents[$0] }) {
                Button(studioText("检查资源")) { workspace.inspectReplica(replica, in: parent) }
                Button(studioText("复制名称")) { workbench.copy(replica.name) }
            }
        }
        .onKeyPress(.return) {
            if workload, workspace.relationInspection != nil {
                workspace.showResourceInspector()
                return .handled
            }
            guard let row = workspace.selectedRow else { return .ignored }
            workspace.inspectSelection(tab: row.reference.kind.configurationKind == nil ? nil : .yaml)
            return .handled
        }
        .focused($resourceTableFocused)
        .accessibilityIdentifier("desktopResourceTable")

        return ScrollViewReader { proxy in
            // Rebuild the native header when columns change so reused headers cannot drift from their cells.
            table.id(columnIdentity)
                .background { resourceScrollTracker }
                .onAppear {
                    if savedResourceScrollOffset == nil, let selection = workspace.selection { proxy.scrollTo(selection) }
                }
                .onChange(of: workspace.selection) { _, selection in
                    if let selection { proxy.scrollTo(selection) }
                }
        }
    }

    private func workloadTableSelection(_ rows: [DesktopResourceRow], parents: [DesktopResourceReference: DesktopResourceRow])
        -> Binding<DesktopResourceRow.ID?> {
        let request = workspace.request
        return Binding {
            if let target = workspace.relationInspection?.target, let replica = rows.first(where: { $0.reference == target }) {
                return replica.id
            }
            return workspace.selection
        } set: { id in
            guard workspace.request == request, let id, let row = rows.first(where: { $0.id == id }) else { return }
            if let parent = row.deploymentController.flatMap({ parents[$0] }) {
                workspace.inspectReplica(row, in: parent)
            } else if id != workspace.selection || workspace.relationInspection != nil || workspace.foundInspection != nil {
                workspace.dismissRelationInspection()
                workspace.dismissFoundResource()
                workspace.selection = id
                if !workspace.batchMode { workspace.inspectSelection(tab: .overview) }
            } else if workspace.compactResourceLayout && !workspace.batchMode {
                workspace.showResourceInspector()
            }
        }
    }

    private func workloadNameCell(_ row: DesktopResourceRow, parent: DesktopResourceRow?, expandable: Bool,
                                  fallbackStatus: Bool, fallbackReadiness: Bool, fallbackAge: Bool) -> some View {
        let kind = row.reference.kind
        let tint = kind == .deployments ? palette.configuration : palette.network
        let revision = row.workloadRevision.map { "#" + String($0) }
        let ownership: String? = if let parent { DesktopDeploymentRevisions.role(of: row, in: parent) }
        else if kind == .replicasets {
            workspace.replicaOwnership(of: row) == .managed ? row.deploymentController?.name : workspace.replicaOwnership(of: row).title
        } else { nil }
        return HStack(spacing: 6) {
            if expandable {
                let expanded = workspace.expandedDeployments.contains(row.reference)
                Button { workspace.toggleDeployment(row.reference) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(palette.muted)
                        .frame(width: 16, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(studioText(expanded ? "收起 ReplicaSets" : "展开 ReplicaSets"))
                .accessibilityLabel(studioText(expanded ? "收起 ReplicaSets" : "展开 ReplicaSets") + " · " + row.name)
                .accessibilityIdentifier("desktopDeploymentDisclosure-" + row.id)
            } else if workspace.kind == .deployments && !workspace.batchMode {
                if parent != nil {
                    Rectangle().fill(palette.border).frame(width: 1, height: 24)
                        .frame(width: 23).accessibilityHidden(true)
                } else {
                    Color.clear.frame(width: 16, height: 1).accessibilityHidden(true)
                }
            }
            Image(systemName: kind.symbol).font(.system(size: parent == nil ? 13 : 11, weight: .medium))
                .foregroundStyle(tint).frame(width: parent == nil ? 27 : 21, height: parent == nil ? 27 : 21)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 6)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
                HStack(spacing: 5) {
                    if fallbackStatus { DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason) }
                    if fallbackReadiness { workloadReadiness(row).frame(width: 38) }
                    let metadata = [parent == nil ? row.namespace : nil, ownership, revision].compactMap { $0 }.joined(separator: " · ")
                    Text(metadata).lineLimit(1).truncationMode(.middle).help(metadata)
                    if fallbackAge { workloadAge(row) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, parent == nil ? 5 : 3)
    }

    @ViewBuilder private func resourceContextActions(_ row: DesktopResourceRow) -> some View {
        Button(studioText("检查资源")) { workspace.selection = row.id; workspace.inspectSelection() }
        if row.reference.kind.configurationKind != nil || row.pod != nil || row.reference.kind == .persistentvolumeclaims {
            Button(studioText("查看 YAML")) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .yaml)
            }
            .accessibilityIdentifier("desktopViewConfigurationYAML")
        }
        if row.reference.kind != .events {
            Button(studioText("查看事件")) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .events)
            }
        }
        if row.reference.kind == .pods {
            Button(DesktopInspectorTab.describe.title()) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .describe)
            }
        }
        if row.pod == nil, workspace.shows(.tools) {
            Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
        }
        Button(studioText("展开依赖树")) { workspace.openXRay(row) }
        if let pod = row.pod, let connection = workspace.connection {
            Button(studioText("查看日志")) { workspace.openPodRowLog(row) }
            Button(studioText("在会话窗格中打开上次日志")) { workspace.openLog(row, previous: true) }
            Menu(studioText("Pod 操作")) {
                DesktopPodActions(workspace: workspace, row: row, pod: pod, connection: connection, copy: workbench.copy)
            }
        } else {
            DesktopResourceActions(workspace: workspace, row: row)
            Divider()
            Button(studioText("复制名称")) { workbench.copy(row.reference.name) }
        }
        if !row.namespace.isEmpty {
            Button(studioText("使用此命名空间")) { workspace.setNamespace(.named(row.namespace)) }
        }
    }

    private var batchStatusFilters: some View {
        let counts = workspace.batchStatusCounts
        let executionStates = DesktopBatchStatus.primaryExecutions + [.suspended, .finishing].filter {
            counts[$0, default: 0] > 0 || workspace.batchStatusFilters.contains($0)
        }
        return HStack(alignment: .top, spacing: 8) {
            batchStatusButton(nil, count: counts.values.reduce(0, +))
            Grid(alignment: .topLeading, horizontalSpacing: 6, verticalSpacing: 5) {
                GridRow {
                    batchFilterLabel(studioText("调度"))
                    WorkloadFilterLayout {
                        ForEach(DesktopBatchStatus.schedules) { batchStatusButton($0, count: counts[$0, default: 0]) }
                    }
                }
                GridRow {
                    batchFilterLabel(studioText("执行"))
                    WorkloadFilterLayout {
                        ForEach(executionStates) { batchStatusButton($0, count: counts[$0, default: 0]) }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
    }

    private var workloadStatusFilters: some View {
        let counts = workspace.workloadStatusCounts
        let states = DesktopWorkloadStatus.states(for: workspace.kind)
        let hidden = states.filter { counts[$0, default: 0] == 0 && !workspace.workloadStatusFilters.contains($0) }
        return WorkloadFilterLayout {
            workloadStatusButton(nil, count: counts.values.reduce(0, +))
            ForEach(states.filter { !hidden.contains($0) }) { status in
                workloadStatusButton(status, count: counts[status, default: 0])
            }
            if !hidden.isEmpty {
                Menu(studioText("更多状态")) {
                    ForEach(hidden) { status in
                        Button(status.title + " (0)") { workspace.filterWorkloadStatus(status) }
                    }
                }.fixedSize()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
        .accessibilityIdentifier("desktopWorkloadStatusFilters")
    }

    private func workloadStatusButton(_ status: DesktopWorkloadStatus?, count: Int) -> some View {
        statusFilterButton(status?.title ?? studioText("全部状态"), symbol: status?.symbol ?? "list.bullet",
                           tint: status?.color(palette) ?? palette.reference, count: count,
                           selected: status.map(workspace.workloadStatusFilters.contains) ?? workspace.workloadStatusFilters.isEmpty,
                           identifier: "desktopWorkloadStatus-" + (status?.rawValue ?? "all")) { workspace.filterWorkloadStatus(status) }
    }

    private func statusFilterButton(_ title: String, symbol: String, tint: Color, count: Int, selected: Bool,
                                    identifier: String, action: @escaping () -> Void) -> some View {
        DesktopStatusFilterButton(title: title, symbol: symbol, tint: tint, count: count,
                                  selected: selected, identifier: identifier, action: action)
    }

    private var replicaOwnershipPicker: some View {
        Picker(studioText("归属"), selection: Binding(get: { workspace.replicaOwnershipFilter }, set: workspace.filterReplicaOwnership)) {
            Text(studioText("全部归属")).tag(nil as DesktopReplicaOwnership?)
            ForEach(DesktopReplicaOwnership.allCases) { ownership in
                Text(ownership.title).tag(Optional(ownership))
            }
        }
        .controlSize(.small)
        .fixedSize()
        .accessibilityIdentifier("desktopReplicaOwnership")
    }

    private func batchFilterLabel(_ label: String) -> some View {
        Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .fixedSize().frame(minHeight: 26)
    }

    private func batchStatusButton(_ status: DesktopBatchStatus?, count: Int) -> some View {
        let title: String = switch status {
        case .enabled: studioText("启用")
        case .paused: studioText("暂停")
        default: status?.title ?? studioText("全部状态")
        }
        return statusFilterButton(title, symbol: status?.symbol ?? "list.bullet", tint: status?.color(palette) ?? palette.reference,
                                  count: count, selected: status.map(workspace.batchStatusFilters.contains) ?? workspace.batchStatusFilters.isEmpty,
                                  identifier: "desktopBatchStatus-" + (status?.rawValue ?? "all")) { workspace.filterBatchStatus(status) }
    }

    private func batchResourceTable(width: CGFloat) -> some View {
        let outline = workspace.batchOutline
        let selectable = workspace.batchMode ? workspace.batchSelection.selectableIDs : []
        let groups = Dictionary(uniqueKeysWithValues: outline.plans.map { ($0.id, $0) })
        let planReferences = Set(outline.plans.map(\.row.reference))
        let selection = Binding(get: { workspace.selection }, set: { id in
            if id != nil {
                workspace.selectBatchRow(id)
                if workspace.compactResourceLayout && !workspace.batchMode { workspace.inspectSelection() }
            }
        })
        let spacing = DesktopColumnLayout.nativeColumnSpacing
        let marksWidth = workspace.batchMode ? DesktopColumnLayout.batchColumnWidth + spacing : 0
        let inlineTimes = width < (workspace.batchMode ? 390 : 370)
        let timeWidth: CGFloat = inlineTimes ? 0 : (width >= 500 ? 196 : 152)
        let statusWidth: CGFloat = workspace.batchMode ? 48 : 87
        let nameWidth = max(56, width - DesktopColumnLayout.nativeHorizontalInset - 3 * spacing - marksWidth - timeWidth - statusWidth)
        let table = Table(of: DesktopResourceRow.self, selection: selection) {
            if workspace.batchMode {
                TableColumn(studioText("标记")) { row in
                    if selectable.contains(row.id) {
                        Toggle(studioText("标记") + " " + row.namespace + " / " + row.reference.kind.objectKind + " / " + row.name,
                               isOn: Binding(get: { workspace.batchMarks.contains(row.id) },
                                             set: { workspace.mark(row, enabled: $0) }))
                            .labelsHidden()
                    } else {
                        Text("—").foregroundStyle(.secondary)
                            .accessibilityLabel(studioText("此行不参与批量操作"))
                            .help(studioText("此行不参与批量操作"))
                    }
                }
                .width(DesktopColumnLayout.batchColumnWidth)
            }
            TableColumn(studioText("名称")) { row in
                batchNameCell(row, group: groups[row.id], indented: row.cronJobOwner.map(planReferences.contains) ?? false,
                              inlineTimes: inlineTimes)
            }
            .width(min: 56, ideal: nameWidth)
            if !inlineTimes {
                TableColumn(studioText("执行时间 / 完成数"), content: batchTimeCell)
                    .width(timeWidth)
            }
            TableColumn(studioText("状态")) { row in
                if row.cronTiming != nil, !workspace.batchMode, let connection = workspace.connection {
                    DesktopCronScheduleSwitch(workspace: workspace, row: row, connection: connection, compact: true)
                } else if let status = row.batchStatus {
                    DesktopBatchStatusGlyph(status: status).frame(maxWidth: .infinity)
                }
            }
            .width(statusWidth)
        } rows: {
            if !outline.plans.isEmpty {
                Section(DesktopResourceKind.cronjobs.title) {
                    ForEach(outline.plans) { plan in
                        TableRow(plan.row)
                        if workspace.isBatchPlanExpanded(plan.id) {
                            ForEach(plan.runs) { TableRow($0) }
                        }
                    }
                }
            }
            if !outline.standalone.isEmpty {
                Section(studioText("独立任务")) { ForEach(outline.standalone) { TableRow($0) } }
            }
            if !outline.ungrouped.isEmpty {
                Section(studioText("未分组 Job")) { ForEach(outline.ungrouped) { TableRow($0) } }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = workspace.rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
        }
        .onKeyPress(.return) {
            guard workspace.selectedRow != nil else { return .ignored }
            workspace.inspectSelection()
            return .handled
        }
        .focused($resourceTableFocused)
        .accessibilityIdentifier("desktopResourceTable")
        return ScrollViewReader { proxy in
            table.id(BatchTableLayout(marking: workspace.batchMode, timeWidth: timeWidth))
                .background { resourceScrollTracker }
                .onAppear { if savedResourceScrollOffset == nil, let id = workspace.selection { proxy.scrollTo(id) } }
                .onChange(of: workspace.selection) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    private struct BatchTableLayout: Hashable {
        let marking: Bool
        let timeWidth: CGFloat
    }

    private func batchNameCell(_ row: DesktopResourceRow, group: DesktopBatchOutline.Plan?, indented: Bool,
                               inlineTimes: Bool) -> some View {
        let plan = row.reference.kind == .cronjobs
        let tint = plan ? palette.configuration : palette.reference
        let descriptor = plan ? row.cronTiming?.cadenceDescription(language: .preference) : indented ? row.jobSource : row.cronJobOwner?.name
        return HStack(spacing: 6) {
            if let group, !group.runs.isEmpty {
                let expanded = workspace.isBatchPlanExpanded(row.id)
                Button { workspace.toggleBatchPlan(row.id) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(palette.muted)
                        .frame(width: 17, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(studioText(expanded ? "折叠执行记录" : "展开执行记录"))
                .accessibilityLabel(studioText(expanded ? "折叠执行记录" : "展开执行记录") + " · " + row.name)
                .accessibilityIdentifier("desktopBatchDisclosure-" + row.id)
            } else {
                Color.clear.frame(width: indented ? 27 : 17, height: 1).accessibilityHidden(true)
            }
            Image(systemName: plan ? "calendar" : "checklist")
                .font(.system(size: indented ? 11 : 13, weight: .medium)).foregroundStyle(tint)
                .frame(width: indented ? 22 : 26, height: indented ? 22 : 26)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
                    if !plan, let connection = workspace.connection {
                        DesktopBatchArchiveIndicator(archive: workbench.batchLogArchive, job: row.reference, connection: connection)
                    }
                }
                Text([row.namespace, descriptor ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if inlineTimes { batchTimeCell(row) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, indented ? 4 : 6)
    }

    @ViewBuilder private func batchTimeCell(_ row: DesktopResourceRow) -> some View {
        if let timing = row.cronTiming, let connection = workspace.connection {
            let time = DesktopBatchDisplayTime(timeZone: workbench.batchDisplayTimeZone(for: connection), locale: locale)
            let latest = workspace.batchRunHistory(for: row.reference, in: connection)?.latest(for: timing)
            VStack(alignment: .leading, spacing: 2) {
                DesktopCronNextTime(timing: timing, time: time, compact: true,
                                    unverified: workspace.unverifiedCronSchedules.contains(row.reference))
                DesktopCronRecentTime(latest: latest, time: time, compact: true, issue: workspace.batchJobHistoryIssue)
            }
            .padding(.vertical, 3)
        } else if let run = row.jobRun {
            Text(run.completion).font(.callout.monospacedDigit())
                .accessibilityLabel(studioText("完成数") + " " + run.completion)
        }
    }

    private func resourceListCell(_ row: DesktopResourceRow, showNamespace: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
            HStack(spacing: 5) {
                if row.pod != nil {
                    resourceStatus(row)
                    if !row.ready.isEmpty, DesktopPodState(row) != .completed { podReadiness(row.ready) }
                    if row.restarts > 0 { podRestartMark(row.restarts) }
                }
                if let value = row.labels[subtitleLabel] {
                    Text("\(subtitleLabel)=\(value)").fontDesign(.monospaced)
                        .lineLimit(1).help("\(subtitleLabel)=\(value)")
                } else if row.pod == nil {
                    if !row.status.isEmpty { resourceStatus(row) }
                    if row.status.isEmpty && !row.summary.isEmpty {
                        Text(row.summary).lineLimit(1).help(row.summary)
                    }
                }
                if showNamespace && !row.namespace.isEmpty {
                    Text(row.namespace).lineLimit(1).truncationMode(.middle).help(row.namespace)
                        .layoutPriority(1)
                }
            }
            .font(.caption).foregroundStyle(palette.muted)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func ingressResourceCell(_ row: DesktopResourceRow) -> some View {
        let routes = row.ingress?.rules ?? []
        let hostCount = Set(routes.map(\.host).filter { !$0.isEmpty }).count
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: DesktopResourceKind.ingresses.symbol)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.network)
                .frame(width: 30, height: 30)
                .background(palette.surface.mix(with: palette.network, by: 0.13), in: .rect(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(row.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(row.name)
                HStack(spacing: 5) {
                    ingressListBadge(row.ingress?.className ?? studioText("未指定 Class"), symbol: "square.stack.3d.up", color: palette.configuration)
                    ingressListBadge(studioText("\(routes.count) 条路由"), symbol: "arrow.triangle.branch", color: palette.network)
                    if row.ingress?.tls.isEmpty == false {
                        ingressListBadge("TLS", symbol: "lock.fill", color: palette.positive)
                    }
                    if row.ingressAddresses.isEmpty {
                        ingressListBadge(studioText("待分配"), symbol: "clock", color: palette.warning)
                    }
                }
                HStack(spacing: 7) {
                    Text(row.namespace).lineLimit(1).truncationMode(.middle).help(row.namespace)
                    if hostCount > 0 { Label("\(hostCount) Host", systemImage: "globe") }
                    else if !routes.isEmpty { Text(studioText("任意 Host")) }
                    if let address = row.ingressAddresses.first {
                        Label(address, systemImage: "circle.fill").font(.caption2.monospaced())
                            .lineLimit(1).truncationMode(.middle).help(address)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopIngressResourceItem")
    }

    private func serviceResourceCell(_ row: DesktopResourceRow) -> some View {
        let type = row.service?.displayType ?? row.status
        return VStack(alignment: .leading, spacing: 4) {
            Text(row.name).font(.callout.weight(.semibold).monospaced())
                .lineLimit(1).truncationMode(.middle).help(row.name)
            HStack(spacing: 4) {
                resourceMetadataBadge(type, tint: palette.muted)
                    .help(type)
                    .accessibilityLabel(studioText("Service 类型") + " · " + type)
                    .layoutPriority(1)
                if workspace.namespace.isAggregate, !row.namespace.isEmpty {
                    resourceNamespaceBadge(row.namespace)
                }
                Spacer(minLength: 0)
                DesktopServiceEndpointStatus(readiness: workspace.serviceReadiness(for: row),
                                             alias: row.service?.kind == .externalName)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopServiceResourceItem")
    }

    private func ingressListBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium)).foregroundStyle(color)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(palette.surface.mix(with: color, by: 0.11), in: .rect(cornerRadius: 5))
            .help(title)
    }

    private func configurationResourceCell(_ row: DesktopResourceRow) -> some View {
        let kind = row.reference.kind
        let kindColor = kind == .secrets ? palette.configuration : palette.reference
        let namespaceBadge = configurationBadge("NS " + row.namespace, symbol: "square.stack.3d.up", color: palette.reference)
            .accessibilityLabel(studioText("命名空间") + " " + row.namespace)
        let countBadge = configurationBadge(
            row.configurationKeyCount.map { studioText("\($0.formatted()) 个键") } ?? studioText("Key 数量未知"),
            symbol: "list.bullet", color: row.configurationKeyCount == nil ? palette.muted : palette.network
        )
        let secretType = switch row.status {
        case ConfigurationTLSMaterial.type: "TLS"
        case "kubernetes.io/dockerconfigjson", "kubernetes.io/dockercfg": studioText("镜像凭据")
        default: row.status
        }
        let typeBadge = configurationBadge(secretType, symbol: "lock", color: palette.configuration).help(row.status)

        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: kind.symbol).foregroundStyle(kindColor)
                .frame(width: 26, height: 26)
                .background(kindColor.opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        namespaceBadge
                        countBadge
                        if kind == .secrets && !secretType.isEmpty { typeBadge }
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) { namespaceBadge; countBadge }.fixedSize()
                            VStack(alignment: .leading, spacing: 4) { namespaceBadge; countBadge }
                        }
                        if kind == .secrets && !secretType.isEmpty { typeBadge }
                    }
                }
                if workspace.usesResourceList, let value = row.labels[subtitleLabel] {
                    Text("\(subtitleLabel)=\(value)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help("\(subtitleLabel)=\(value)")
                }
            }
        }
        .padding(.vertical, 5)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopConfigurationResourceItem")
    }

    private func configurationBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).monospacedDigit()
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 4))
            .background(palette.surface, in: .rect(cornerRadius: 4))
            .help(title)
    }

    private func resourceColumn(_ item: DesktopResourceColumn)
        -> some TableColumnContent<DesktopResourceRow, DesktopTableSort> {
        let width = item.preferredWidth(for: workspace.kind)
        let minimumWidth = item.kind == .status ? width : 50
        let title: String = if workspace.kind.hasReplicaWorkbench && item.kind == .ready { studioText("就绪 / 目标") }
        else if workspace.kind.hasReplicaWorkbench && item.kind == .created { studioText("存续时间") }
        else { item.title }
        return TableColumn(Text(title), sortUsing: DesktopTableSort(column: item)) { (row: DesktopResourceRow) in
            columnCell(item, row: row)
        }
        .width(min: minimumWidth, ideal: width, max: width)
    }

    @ViewBuilder private func columnCell(_ item: DesktopResourceColumn, row: DesktopResourceRow) -> some View {
        switch item.kind {
        case .namespace: columnText(row.namespace).foregroundStyle(palette.reference)
        case .status:
            if row.reference.kind.hasReplicaWorkbench {
                DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason)
                    .frame(maxWidth: .infinity)
            } else if row.status.isEmpty { columnText(nil) }
            else { resourceStatus(row) }
        case .ready:
            if row.reference.kind.hasReplicaWorkbench { workloadReadiness(row) }
            else if row.pod != nil, !row.ready.isEmpty, DesktopPodState(row) != .completed { podReadiness(row.ready) }
            else { columnText(row.pod == nil ? row.ready : nil) }
        case .restarts:
            if row.pod != nil, row.restarts > 0 { podRestartMark(row.restarts) }
            else { columnText(row.pod == nil ? row.restarts.formatted() : nil) }
        case .node: columnText(row.node).foregroundStyle(palette.reference)
        case .cpu: columnText(workspace.metrics(for: row)?.total.cpu)
        case .memory: columnText(workspace.metrics(for: row)?.total.memory)
        case .summary: columnText(row.summary)
        case .created:
            if row.reference.kind.hasReplicaWorkbench { workloadAge(row) }
            else { columnText(row.created) }
        case .field: columnText(item.path.flatMap(row.tableField))
        }
    }

    @ViewBuilder private func workloadReadiness(_ row: DesktopResourceRow) -> some View {
        if let progress = row.workloadProgress {
            VStack(alignment: .leading, spacing: 3) {
                Text(progress.readiness).monospacedDigit().lineLimit(1)
                DesktopWorkloadReadinessTrack(progress: progress)
            }
            .frame(maxWidth: 61, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(studioText("就绪 / 目标") + " " + progress.readiness)
            .help(studioText("可用副本") + " " + (progress.available?.formatted() ?? "—"))
        } else {
            columnText(nil)
        }
    }

    @ViewBuilder private func workloadAge(_ row: DesktopResourceRow) -> some View {
        if let created = DesktopCronJobTiming.timestamp(row.created) {
            Text(created, format: .relative(presentation: .numeric, unitsStyle: .narrow).locale(locale))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).help(created.formatted())
        } else {
            columnText(nil)
        }
    }

    @ViewBuilder private func resourceStatus(_ row: DesktopResourceRow, lineLimit: Int = 1) -> some View {
        if row.reference.kind == .pods {
            DesktopPodStatusMark(state: .init(row), detail: row.presentationStatus.title)
        } else {
            StudioStatusLabel(row.presentationStatus)
                .lineLimit(lineLimit)
                .help(row.presentationStatus.title)
        }
    }

    private func columnText(_ raw: String?) -> some View {
        let text = raw.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        return Text(text).lineLimit(1).help(text)
    }

    @ViewBuilder private func configurationEditor(_ edit: DesktopConfigurationEdit) -> some View {
        switch edit.action {
        case .editResource(let startsInYAML):
            existingConfigurationEditor(edit, startsInYAML: startsInYAML)
        case .addKey, .changeKey, .removeKey, .create:
            DesktopConfigurationEditor(model: workbench, edit: edit, namespaceChoices: workspace.namespaceChoices,
                isCurrent: { workspace.configurationIsCurrent(edit) },
                onCancel: { workspace.configurationEdit = nil },
                onSaved: { workspace.completeConfiguration(edit, reference: $0, key: $1, createdTLS: $2) },
                draftChanged: { active in
                    guard workspace.configurationEdit?.id == edit.id else { return }
                    workspace.editorSession.protect(edit.id, active: active)
                })
                .frame(width: edit.creationKind == nil ? 490 : 530, height: edit.creationKind == nil ? 410 : 465)
        }
    }

    @ViewBuilder private func existingConfigurationEditor(_ edit: DesktopConfigurationEdit, startsInYAML: Bool) -> some View {
        if let reference = edit.reference,
           let kind = reference.kind.configurationKind {
            // Build from the captured scope. Replacing this branch on a connection change
            // would throw away the editor's draft before it could show its locked state.
            let scope = KubernetesLookupScope(connection: edit.connection, namespace: reference.namespace)
            KubernetesConfigurationEditor(
                model: workbench, resource: .init(kind: kind, name: reference.name), scope: scope,
                expectedUID: reference.uid, startsInYAML: startsInYAML,
                validateScope: {
                    workspace.configurationIsCurrent(edit) && workbench.connection(for: scope.context) == scope.connection
                },
                back: { workspace.configurationEdit = nil },
                onCompleted: { workspace.completeConfiguration(edit, reference: reference, key: nil) },
                activityChanged: { state in
                    guard workspace.configurationEdit?.id == edit.id else { return }
                    workspace.editorSession.protect(edit.id, active: state.hasChanges)
                }
            )
            .frame(minWidth: 560, idealWidth: 680, minHeight: 450, idealHeight: 560)
        } else {
            VStack {
                Text(studioText("环境已切换，请重新选择资源。"))
                Button(studioText("取消")) { workspace.configurationEdit = nil }
            }
            .padding(30)
        }
    }

    private func applyLabels() {
        workspace.applyLabels(labels)
        editingLabels = false
    }

    private func refresh(_ task: ListRefreshPlan) async {
        let plan = task.refresh
        guard let request = plan.request else { return }
        guard !Task.isCancelled, task == listRefreshPlan else { return }
        var source: CommandHistory.Source = loadedInitialResourceRequest ? .resourceBrowser : .backgroundRefresh
        loadedInitialResourceRequest = true
        repeat {
            let activeSource = source
            source = .backgroundRefresh
            if plan.repeats, let watch = DesktopWatchSource(request),
               await CommandHistory.$source.withValue(activeSource, operation: {
                   await workspace.watch(watch, revision: plan.revision)
               }) {
                do { try await Task.sleep(for: .seconds(task.reconnectSeconds)) } catch { return }
                continue
            }
            guard !Task.isCancelled, task == listRefreshPlan else { return }
            await CommandHistory.$source.withValue(activeSource) { await workspace.load(request, revision: plan.revision) }
            guard plan.repeats else { return }
            do { try await Task.sleep(for: .seconds(task.pollSeconds)) }
            catch { return }
        } while !Task.isCancelled && task == listRefreshPlan
    }

}

struct DesktopResourceRowIdentity: NSViewRepresentable {
    let id: DesktopResourceRow.ID

    final class Marker: NSView {
        var rowID: DesktopResourceRow.ID?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) { view.rowID = id }

    static func rowID(in view: NSView) -> DesktopResourceRow.ID? {
        if let marker = view as? Marker { return marker.rowID }
        for child in view.subviews {
            if let id = rowID(in: child) { return id }
        }
        return nil
    }
}

struct DesktopResourceScrollTracker: NSViewRepresentable {
    let offset: Double?
    let ready: Bool
    let canClampOffset: Bool
    var findsNearbyTable = true
    let save: (Double) -> Void

    func makeNSView(context: Context) -> Probe { Probe(offset: offset) }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.ready = ready
        probe.canClampOffset = canClampOffset
        probe.findsNearbyTable = findsNearbyTable
        probe.save = save
        probe.scheduleRestore()
    }

    final class Probe: NSView {
        var ready = false
        var canClampOffset = true
        var findsNearbyTable = true
        var save: ((Double) -> Void)?
        private var pendingOffset: Double?
        private weak var scrollView: NSScrollView?
        private var scheduled = false

        init(offset: Double?) {
            pendingOffset = offset
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                NotificationCenter.default.removeObserver(self)
                scrollView = nil
            } else { scheduleRestore() }
        }

        override func layout() {
            super.layout()
            if scrollView == nil || pendingOffset != nil { scheduleRestore() }
        }

        func scheduleRestore() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                attachAndRestore()
            }
        }

        private func attachAndRestore() {
            guard window != nil,
                  let target = enclosingScrollView ?? (findsNearbyTable ? nearbyTableScrollView() : nil) else { return }
            if target !== scrollView {
                NotificationCenter.default.removeObserver(self)
                scrollView = target
                target.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                    name: NSView.boundsDidChangeNotification, object: target.contentView)
                NotificationCenter.default.addObserver(self, selector: #selector(userStartedScrolling),
                    name: NSScrollView.willStartLiveScrollNotification, object: target)
            }
            guard ready, let offset = pendingOffset, let document = target.documentView, document.bounds.height > 0 else { return }
            let clip = target.contentView
            var bounds = clip.bounds
            bounds.origin.y = offset
            let available = clip.constrainBoundsRect(bounds).origin
            guard canClampOffset || available.y >= offset else { return }
            clip.scroll(to: available)
            target.reflectScrolledClipView(clip)
            pendingOffset = nil
            save?(clip.bounds.origin.y)
        }

        @objc private func boundsChanged(_ notification: Notification) {
            if ready, pendingOffset == nil, let scrollView { save?(scrollView.contentView.bounds.origin.y) }
        }

        @objc private func userStartedScrolling(_ notification: Notification) { pendingOffset = nil }

        private func nearbyTableScrollView() -> NSScrollView? {
            func find(in view: NSView) -> NSScrollView? {
                if let candidate = view as? NSScrollView, candidate.documentView is NSTableView { return candidate }
                for child in view.subviews {
                    if let candidate = find(in: child) { return candidate }
                }
                return nil
            }
            var ancestor = superview
            for _ in 0..<5 {
                guard let view = ancestor else { break }
                if let candidate = find(in: view) { return candidate }
                ancestor = view.superview
            }
            return nil
        }
    }
}

struct DesktopBatchTimeZonePicker: View {
    @ObservedObject var workbench: WorkbenchModel
    let connection: DesktopConnection
    @State private var open = false
    @State private var search = ""
    @State private var saveFailed = false
    @FocusState private var searching: Bool

    private static let zones = TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" && $0 != "Etc/UTC" }.sorted()
    private var selected: String? { workbench.batchDisplayTimeZoneID(for: connection) }
    private var label: String { selected ?? studioText("本机时区") }

    var body: some View {
        Button {
            search = ""
            saveFailed = false
            open = true
        } label: {
            Label(studioText("显示时区") + " · " + label, systemImage: "globe")
                .lineLimit(1).truncationMode(.middle)
        }
        .help(studioText("显示时区") + " · " + label)
        .accessibilityIdentifier("desktopBatchDisplayTimeZone")
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(studioText("搜索时区"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .accessibilityIdentifier("desktopBatchSearchTimeZone")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if search.trimmed.isEmpty {
                            choice(studioText("本机时区"), identifier: nil)
                            choice("UTC", identifier: "UTC")
                            Divider()
                        } else if "UTC".localizedCaseInsensitiveContains(search.trimmed) {
                            choice("UTC", identifier: "UTC")
                        }
                        ForEach(Self.zones.filter { search.trimmed.isEmpty || $0.localizedCaseInsensitiveContains(search.trimmed) },
                                id: \.self) { identifier in
                            choice(identifier, identifier: identifier)
                        }
                    }
                }
                if saveFailed { Text(studioText("无法保存显示时区。")).foregroundStyle(.secondary) }
            }
            .padding(12)
            .frame(width: 290, height: 300, alignment: .topLeading)
            .onAppear { searching = true }
        }
    }

    private func choice(_ title: String, identifier: String?) -> some View {
        Button {
            if workbench.saveBatchDisplayTimeZone(identifier, for: connection) { open = false }
            else { saveFailed = true }
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selected == identifier { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 5).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == identifier ? .isSelected : [])
    }
}

struct DesktopCronScheduleSwitch: View {
    @ObservedObject var workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let connection: DesktopConnection
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let blocked = workspace.cronScheduleChangeBlock(for: row, in: connection)
        let unverified = workspace.unverifiedCronSchedules.contains(row.reference)
        let status = studioText(unverified ? "待核实" : row.cronSuspended ? "已暂停" : "已启用")
        HStack(spacing: 4) {
            Toggle(isOn: Binding(get: { !row.cronSuspended }, set: {
                workspace.presentCronScheduleChange(row, enabled: $0, in: connection)
            })) {
                Text(row.name + " · " + studioText("自动调度"))
            }
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(compact ? .mini : .small)
            .tint(palette.configuration)
            .disabled(blocked != nil)
            .accessibilityHint(blocked ?? studioText("打开暂停或恢复调度确认"))
            .accessibilityIdentifier(compact ? "desktopCronScheduleSwitch-" + row.id : "desktopCronInspectorScheduleSwitch")
            Text(status).font(.caption)
                .foregroundStyle(row.cronSuspended || unverified ? palette.warning : palette.configuration)
                .fixedSize()
        }
        .help(blocked ?? studioText("自动调度") + " · " + status)
    }
}

struct DesktopCronNextTime: View {
    let timing: DesktopCronJobTiming
    let time: DesktopBatchDisplayTime
    let compact: Bool
    var unverified = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let interval = timing.refreshInterval
        let tick = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / interval) * interval)
        TimelineView(.periodic(from: tick, by: interval)) { context in
            let prediction = timing.prediction(after: context.date)
            let title = studioText(compact ? "下次" : "下次预计调度")
            let date = unverified ? nil : prediction.date
            let text = date.map { compact ? time.compact($0) : time.full($0) }
                ?? (unverified ? studioText("调度状态待确认") : prediction.unavailableTitle)
            let palette = WorkbenchPalette(scheme: scheme)
            DesktopCronTimeValue(title: title, text: text, detail: !compact ? timing.timeZoneName : nil,
                                 fullTime: date.map(time.full), color: palette.configuration, compact: compact)
                .accessibilityIdentifier(compact ? "desktopCronListNextSchedule" : "desktopCronJobNextSchedule")
        }
    }
}

struct DesktopCronRecentTime: View {
    let latest: DesktopResourceRelations.CronJobRunHistory.Latest?
    let time: DesktopBatchDisplayTime
    let compact: Bool
    let issue: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        switch latest {
        case .job(let row):
            let started = row.jobRun?.started
            let date = started ?? DesktopCronJobTiming.timestamp(row.created)
            let title = if started == nil && date != nil { studioText(compact ? "创建" : "最近 Job 创建于") }
                        else { studioText(compact ? "最近" : "最近执行") }
            DesktopCronTimeValue(title: title, text: formatted(date, fallback: studioText("启动时间未记录")),
                                 detail: !compact && started == nil && date != nil ? studioText("启动时间未记录") : nil,
                                 fullTime: date.map(time.full), color: row.batchStatus?.color(palette) ?? palette.muted,
                                 compact: compact, status: row.batchStatus)
        case .unavailable(let scheduled):
            DesktopCronTimeValue(title: studioText(scheduled == nil ? "最近执行" : compact ? "调度" : "最近调度"),
                                 text: formatted(scheduled, fallback: studioText("Job 记录不可用")),
                                 detail: scheduled != nil ? studioText("Job 记录不可用") : nil,
                                 fullTime: scheduled.map(time.full), color: palette.muted, compact: compact)
        case .empty:
            unavailable(studioText("暂无保留的执行记录"), palette: palette)
        case nil:
            unavailable(issue.map { _ in studioText("Job 记录不可用") } ?? studioText("正在读取…"), palette: palette)
        }
    }

    private func formatted(_ date: Date?, fallback: String) -> String {
        date.map { compact ? time.compact($0) : time.full($0) } ?? fallback
    }

    private func unavailable(_ text: String, palette: WorkbenchPalette) -> some View {
        DesktopCronTimeValue(title: studioText(compact ? "最近" : "最近执行"), text: text,
                             detail: !compact ? issue : nil, fullTime: nil, color: palette.muted, compact: compact)
            .help(issue ?? text)
    }
}

private struct DesktopCronTimeValue: View {
    let title: String
    let text: String
    let detail: String?
    let fullTime: String?
    let color: Color
    let compact: Bool
    var status: DesktopBatchStatus? = nil

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 4) {
                    Text(title).foregroundStyle(.secondary).fixedSize()
                    Text(text).foregroundStyle(color).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                    if let status { Image(systemName: status.symbol).foregroundStyle(color) }
                    else if detail != nil { Image(systemName: "info.circle").foregroundStyle(color) }
                }
                .font(.caption2)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
                    Text(text).font(.callout.weight(.semibold)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    if let status { DesktopBatchStatusGlyph(status: status, showsTitle: true) }
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(9)
                .background(color.opacity(0.10), in: .rect(cornerRadius: 8))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, fullTime ?? text, status?.title, detail].compactMap { $0 }.joined(separator: " · "))
        .help([fullTime ?? text, status?.title, detail].compactMap { $0 }.joined(separator: " · "))
    }
}

struct DesktopResourceSearchField: View {
    let prompt: String
    @Binding var search: String
    let focus: FocusState<Bool>.Binding
    let minimumWidth: CGFloat
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $search)
                .textFieldStyle(.plain)
                .focused(focus)
                .onSubmit(onSubmit)
                .accessibilityIdentifier("desktopResourceSearch")
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(studioText("清除名称筛选"))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
        .frame(minWidth: minimumWidth)
    }
}

struct DesktopStatusFilterButton: View {
    let title: String
    let symbol: String
    let tint: Color
    let count: Int?
    let selected: Bool
    let identifier: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let value = count?.formatted() ?? "—"
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                Text(title).foregroundStyle(selected ? tint : palette.ink)
                Text(value).monospacedDigit().foregroundStyle(palette.muted)
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6).frame(minHeight: 26)
            .fixedSize(horizontal: true, vertical: false)
            .background(selected ? tint.opacity(0.14) : palette.surface, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? tint : palette.border, lineWidth: 1))
            .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

struct WorkloadFilterLayout: Layout {
    private let spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(subviews, width: bounds.width)
        for (subview, frame) in zip(subviews, layout.frames) {
            subview.place(at: .init(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: .init(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        var rows: [[CGSize]] = [[]]
        var rowWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + spacing + size.width > width {
                rows.append([])
                rowWidth = 0
            }
            rows[rows.count - 1].append(size)
            rowWidth += rowWidth == 0 ? size.width : spacing + size.width
        }
        // Keep two items on the last line when that fits without leaving the previous line sparse.
        let last = rows.count - 1
        if last > 0, rows[last].count == 1, rows[last - 1].count > 2,
           let previous = rows[last - 1].last, previous.width + spacing + rows[last][0].width <= width {
            rows[last - 1].removeLast()
            rows[last].insert(previous, at: 0)
        }

        var y: CGFloat = 0
        var widest: CGFloat = 0
        let frames = rows.flatMap { row in
            var x: CGFloat = 0
            let frames = row.map { size in
                let frame = CGRect(origin: .init(x: x, y: y), size: size)
                widest = max(widest, frame.maxX)
                x = frame.maxX + spacing
                return frame
            }
            y += (row.map(\.height).max() ?? 0) + spacing
            return frames
        }
        return (.init(width: widest, height: y - spacing), frames)
    }
}

struct DesktopResourceSidebar: View {
    static let width: CGFloat = 52
    static let expandedWidth: CGFloat = 166
    fileprivate static let rowSpacing: CGFloat = 4
    private static let iconHeight: CGFloat = 30

    @ObservedObject var workspace: DesktopWorkspace
    let openQuickCommands: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingCatalog = false
    @State private var catalogSearch = ""
    @State private var managingSidebar = false
    @State private var managedSelection: String?
    @AppStorage("desktop.sidebarOrder") private var savedOrder: String?
    @AppStorage("desktop.sidebarHiddenItems") private var savedHidden = ""
    @AppStorage("desktop.sidebarPins") private var legacyPins: String?
    @AppStorage("desktop.favoriteResourceTypes") private var legacyFavorites: String?

    private struct NavigationItem: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var aliases: [String] = []
        var betaFeature: DesktopBetaFeature?
        var isSelected = false
        var isEnabled = true
        let activate: () -> Void
    }

    private struct NavigationSection: Identifiable {
        let id: String
        let items: [NavigationItem]

        var title: String { StudioTranslations.lookup(id) }
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var selectedTint: Color { palette.reference }
    private var selectionBackground: Color { palette.reference.opacity(scheme == .dark ? 0.20 : 0.11) }

    private var selectedKind: DesktopResourceKind? {
        workspace.showingCommandHistory || workspace.showingPulse || workspace.rbacSubjectRequest != nil ||
            workspace.auxiliaryPage != nil ? nil : workspace.kind
    }

    private var navigationSections: [NavigationSection] {
        [
            NavigationSection(id: "概览", items: [
                NavigationItem(id: DesktopSidebarLayout.homeID, title: studioText("集群概览"), symbol: "house",
                               aliases: ["Home", "集群概览"], isSelected: workspace.isShowingPulse,
                               activate: workspace.openPulse)
            ]),
            NavigationSection(id: "工作负载", items: [
                resourceItem(.pods), resourceItem(.deployments), resourceItem(.statefulsets),
                resourceItem(.daemonsets), resourceItem(.replicasets), batchItem
            ]),
            NavigationSection(id: "网络", items: [.services, .ingresses].map(resourceItem)),
            NavigationSection(id: "配置与存储", items: [.configmaps, .secrets, .persistentvolumeclaims].map(resourceItem)),
            NavigationSection(id: "集群", items: [.nodes, .namespaces, .events, .horizontalpodautoscalers].map(resourceItem)),
            NavigationSection(id: "权限", items: [
                NavigationItem(id: "desktopOpenRBACSubjects", title: studioText("RBAC 主体"),
                               symbol: "person.2", aliases: ["RBAC Subjects", "RBAC 主体"], betaFeature: .rbac,
                               isSelected: !workspace.showingCommandHistory && workspace.rbacSubjectRequest != nil,
                               isEnabled: workspace.connection != nil) { workspace.openRBACSubjects() }
            ] + [.serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings].map(resourceItem)),
            NavigationSection(id: "工具与扩展", items: [
                NavigationItem(id: "desktopCommandHistory", title: studioText("命令记录"),
                               symbol: "clock.arrow.circlepath", aliases: ["Command History", "命令记录", "命令执行记录"],
                               isSelected: workspace.showingCommandHistory, activate: workspace.toggleCommandHistory),
                NavigationItem(id: "desktopOpenQuickCommands", title: studioText("快操作"), symbol: "bolt.circle",
                               aliases: ["Quick Commands", "快操作"], betaFeature: .tools, activate: openQuickCommands),
                NavigationItem(id: "desktopOpenHelm", title: "Helm", symbol: "sailboat", betaFeature: .tools,
                               isSelected: !workspace.showingCommandHistory && workspace.auxiliaryPage == .helm) {
                    workspace.openAuxiliary(.helm)
                },
                NavigationItem(id: "desktopOpenSnapshots", title: studioText("资源快照"), symbol: "archivebox",
                               aliases: ["Resource Snapshots", "资源快照"], betaFeature: .tools,
                               isSelected: !workspace.showingCommandHistory && workspace.auxiliaryPage?.isSnapshotHistory == true) {
                    workspace.openAuxiliary(.snapshots())
                },
                NavigationItem(id: "desktopResourceCatalog", title: studioText("自定义资源"), symbol: "list.bullet.rectangle",
                               aliases: ["Custom Resources", "CRD", "CRDs", "Browse API Resources", "浏览 API 资源", "API 资源目录"],
                               isSelected: !workspace.showingCommandHistory
                                   && (workspace.isShowingCustomResources || selectedKind?.group == .discovered),
                               activate: workspace.openCustomResources)
            ])
        ]
    }

    private func resourceItem(_ kind: DesktopResourceKind) -> NavigationItem {
        let symbol: String
        switch kind {
        case .configmaps: symbol = "doc.text"
        case .secrets: symbol = "key"
        case .events: symbol = "bell"
        case .clusterroles: symbol = "lock.shield.fill"
        case .clusterrolebindings: symbol = "link.circle"
        default: symbol = kind.symbol
        }
        return NavigationItem(id: DesktopSidebarLayout.resourceID(kind), title: kind.hasClusterWorkbench ? kind.clusterTitle : kind.title, symbol: symbol,
                              aliases: kind.aliases + [kind.rawValue], betaFeature: kind.group.betaFeature,
                              isSelected: selectedKind == kind) {
            workspace.setKind(kind)
        }
    }

    private var batchItem: NavigationItem {
        NavigationItem(id: DesktopSidebarLayout.resourceID(.cronjobs), title: studioText("批处理"), symbol: "calendar",
                       aliases: ["批处理", "Batch", "jobs", "cronjobs"] + DesktopResourceKind.jobs.aliases + DesktopResourceKind.cronjobs.aliases,
                       isSelected: selectedKind == .cronjobs) { workspace.setKind(.cronjobs) }
    }

    var body: some View {
        let sections = navigationSections
        let layout = DesktopSidebarLayout(
            defaults: sections.map { .init(title: $0.id, ids: $0.items.map(\.id)) },
            savedOrder: savedOrder, legacyPins: legacyPins, legacyFavorites: legacyFavorites, savedHidden: savedHidden
        )
        let availableSections = sections.compactMap { section -> NavigationSection? in
            let items = section.items.filter { $0.betaFeature.map(workspace.shows) ?? true }
            return items.isEmpty ? nil : .init(id: section.id, items: items)
        }
        let items = Dictionary(uniqueKeysWithValues: availableSections.flatMap(\.items).map { ($0.id, $0) })
        let visible = layout.visibleRows(available: Set(items.keys))
        let activeInCatalog = !visible.contains { items[$0]?.isSelected == true }

        VStack(spacing: 0) {
            if workspace.sidebarHasRoom {
                let label = studioText(workspace.showsSidebarLabels ? "收起侧栏文字" : "显示侧栏文字")
                Button { workspace.prefersSidebarLabels.toggle() } label: {
                    HStack {
                        if workspace.showsSidebarLabels {
                            Text(studioText("资源导航")).font(.caption.weight(.semibold))
                            Spacer(minLength: 4)
                        }
                        Image(systemName: workspace.showsSidebarLabels ? "sidebar.leading" : "sidebar.left")
                            .frame(width: 24, height: 24)
                    }
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.top, 7)
                .help(label).accessibilityLabel(label).accessibilityIdentifier("desktopToggleSidebarLabels")
            }
            if !visible.isEmpty {
                DesktopSidebarOrderList(ids: visible, tint: selectedTint, canMove: layout.canMove(_:onto:),
                                        move: { moveEntry($0, to: $1, in: visible, layout: layout) }) { id, index in
                    if let item = items[id] {
                        sidebarItem(item, at: index, in: visible, layout: layout)
                    } else {
                        sidebarDivider.frame(height: 9).accessibilityHidden(true)
                    }
                }
                .padding(.top, 6)
                sidebarDivider.padding(.vertical, 5)
            }
            catalogButton(availableSections, items: items, layout: layout, selected: activeInCatalog)
                .padding(.top, visible.isEmpty ? 8 : 0).padding(.bottom, 8)
            Spacer(minLength: 0).layoutPriority(-1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopResourceSidebar")
        .onChange(of: workspace.resourceFinder?.id) { _, request in
            if request != nil { showingCatalog = false }
        }
    }

    private var sidebarDivider: some View {
        Divider().frame(width: workspace.showsSidebarLabels ? Self.expandedWidth - 32 : 24).accessibilityHidden(true)
    }

    private func sidebarItem(_ item: NavigationItem, at index: Int, in ids: [String], layout: DesktopSidebarLayout) -> some View {
        let canMoveUp = index > 0 && layout.canMove(item.id, onto: ids[index - 1])
        let canMoveDown = index + 1 < ids.count && layout.canMove(item.id, onto: ids[index + 1])
        let hideTitle = studioText("在侧栏隐藏")
        return Button(action: item.activate) {
            railIcon(item.symbol, selected: item.isSelected, title: item.title)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier(item.id)
        .help(item.title)
        .contextMenu {
            Button(studioText("上移")) { moveEntry(item.id, to: index - 1, in: ids, layout: layout) }.disabled(!canMoveUp)
            Button(studioText("下移")) { moveEntry(item.id, to: index + 1, in: ids, layout: layout) }.disabled(!canMoveDown)
            Divider()
            Button(hideTitle) { setVisibility(of: item.id, to: false) }
        }
        .accessibilityActions {
            if canMoveUp { Button(studioText("上移")) { moveEntry(item.id, to: index - 1, in: ids, layout: layout) } }
            if canMoveDown { Button(studioText("下移")) { moveEntry(item.id, to: index + 1, in: ids, layout: layout) } }
            Button(hideTitle) { setVisibility(of: item.id, to: false) }
        }
    }

    private func moveEntry(_ id: String, to index: Int, in displayed: [String], layout: DesktopSidebarLayout) {
        guard displayed.indices.contains(index),
              let reordered = layout.moving(id, onto: displayed[index], among: Set(displayed)) else { return }
        withAnimation(PanelMotion.feedback(reduceMotion)) {
            savedOrder = reordered.joined(separator: ",")
        }
    }

    private func setVisibility(of id: String, to isVisible: Bool) {
        var hidden = Set(DesktopSidebarLayout.decode(savedHidden))
        if isVisible { hidden.remove(id) }
        else { hidden.insert(id) }
        savedHidden = hidden.sorted().joined(separator: ",")
    }

    private func railIcon(_ symbol: String, selected: Bool, highlighted: Bool = false, title: String? = nil) -> some View {
        let expanded = workspace.showsSidebarLabels && title != nil
        return HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "house" ? 14 : 15, weight: .regular))
                .foregroundStyle(selected || highlighted ? selectedTint : palette.muted)
                .frame(width: 32)
            if expanded, let title {
                Text(title).font(.callout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? selectedTint : palette.ink)
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.trailing, 5)
            }
        }
        .frame(width: expanded ? Self.expandedWidth - 16 : 36, height: Self.iconHeight,
               alignment: expanded ? .leading : .center)
        .background(selected ? selectionBackground : .clear, in: .rect(cornerRadius: 7))
        .contentShape(.rect(cornerRadius: 7))
    }

    private func catalogButton(_ sections: [NavigationSection], items: [String: NavigationItem],
                               layout: DesktopSidebarLayout, selected: Bool) -> some View {
        Button {
            catalogSearch = ""
            managingSidebar = false
            showingCatalog = true
        } label: {
            railIcon("ellipsis", selected: selected, highlighted: showingCatalog, title: studioText("更多资源"))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(studioText("更多资源与功能"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopSidebarMore")
        .help(studioText("更多资源与功能"))
        .popover(isPresented: $showingCatalog, arrowEdge: .trailing) {
            if managingSidebar { sidebarManager(items, layout: layout) }
            else { navigationCatalog(sections) }
        }
    }

    private func navigationCatalog(_ sections: [NavigationSection]) -> some View {
        let query = catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = sections.compactMap { section -> NavigationSection? in
            let items = section.items.filter { item in
                query.isEmpty || ([item.title, section.title, section.id] + item.aliases).contains { $0.localizedStandardContains(query) }
            }
            return items.isEmpty ? nil : .init(id: section.id, items: items)
        }

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("更多资源与功能")).font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showingCatalog = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(studioText("关闭"))
            }
            TextField(studioText("在导航中搜索"), text: $catalogSearch)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopNavigationSearch")
                .onSubmit {
                    let matches = filtered.flatMap(\.items)
                    guard !query.isEmpty, matches.count == 1, let item = matches.first, item.isEnabled else { return }
                    activate(item)
                }

            if filtered.isEmpty {
                Text(studioText("没有符合筛选条件的结果"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(filtered) { section in
                            VStack(alignment: .leading, spacing: 1) {
                                sectionHeading(section.title)
                                ForEach(section.items) { catalogRow($0) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 350)
            }
            Divider()
            Button {
                managedSelection = nil
                managingSidebar = true
            } label: {
                Label(studioText("管理侧栏"), systemImage: "sidebar.left")
            }
            .accessibilityIdentifier("desktopManageSidebar")
        }
        .padding(12)
        .frame(width: 310)
        .accessibilityIdentifier("desktopNavigationCatalog")
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func catalogRow(_ item: NavigationItem) -> some View {
        Button { activate(item) } label: {
            Label {
                Text(item.title)
            } icon: {
                Image(systemName: item.symbol)
                    .foregroundStyle(item.isSelected ? selectedTint : .primary)
            }
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(item.isSelected ? selectionBackground : .clear, in: .rect(cornerRadius: 5))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier("desktopCatalog-" + item.id)
        .help(item.title)
    }

    private func sidebarManager(_ items: [String: NavigationItem], layout: DesktopSidebarLayout) -> some View {
        let groups = layout.groups.filter { group in group.ids.contains { items[$0] != nil } }
        let headings = Dictionary(uniqueKeysWithValues: groups.compactMap { group in
            group.ids.first.map { ("heading-" + $0, group.title) }
        })
        let entries = groups.flatMap { group in
            ["heading-" + group.ids[0]] + group.ids.filter { items[$0] != nil || DesktopSidebarLayout.isSeparator($0) }
        }

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("管理侧栏")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(studioText("完成")) { managingSidebar = false }
                    .accessibilityIdentifier("desktopSidebarManagementDone")
            }
            DesktopSidebarOrderList(ids: entries, tint: selectedTint, canMove: layout.canMove(_:onto:),
                                    move: { moveEntry($0, to: $1, in: entries, layout: layout) }) { id, index in
                if let heading = headings[id] {
                    sectionHeading(StudioTranslations.lookup(heading)).padding(.top, 4)
                } else {
                    managedRow(id, at: index, in: entries, item: items[id], layout: layout)
                }
            }
            .frame(maxHeight: 350)
            Divider()
            HStack {
                Button {
                    guard let id = managedSelection, let index = layout.order.firstIndex(of: id) else { return }
                    var order = layout.order
                    let separator = DesktopSidebarLayout.newSeparator()
                    order.insert(separator, at: index + 1)
                    savedOrder = order.joined(separator: ",")
                    managedSelection = separator
                } label: {
                    Label(studioText("添加分隔线"), systemImage: "plus")
                }
                .disabled(managedSelection.flatMap { items[$0] } == nil)
                .accessibilityIdentifier("desktopAddSidebarSeparator")
                Spacer()
                Button(studioText("恢复默认布局")) {
                    savedOrder = ""
                    savedHidden = ""
                    managedSelection = nil
                }
                .accessibilityIdentifier("desktopResetSidebar")
            }
        }
        .padding(12)
        .frame(width: 310)
        .accessibilityIdentifier("desktopSidebarManagement")
    }

    private func managedRow(_ id: String, at index: Int, in entries: [String], item: NavigationItem?,
                            layout: DesktopSidebarLayout) -> some View {
        let title = item?.title ?? studioText("分隔线")
        let canMoveUp = index > 0 && layout.canMove(id, onto: entries[index - 1])
        let canMoveDown = index + 1 < entries.count && layout.canMove(id, onto: entries[index + 1])
        let removeTitle = studioText("删除分隔线")
        let remove = {
            savedOrder = layout.order.filter { $0 != id }.joined(separator: ",")
            if managedSelection == id { managedSelection = nil }
        }
        let visibilityTitle = studioText("在侧栏显示 \(title)")
        return HStack(spacing: 6) {
            Button { managedSelection = id } label: {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if let item { Image(systemName: item.symbol).accessibilityHidden(true) }
                    Text(title).lineLimit(1)
                    if item == nil { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1) }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(managedSelection == id ? .isSelected : [])
            .accessibilityIdentifier("desktopSidebarManaged-" + id)
            .help(studioText("拖动以排序"))

            if item != nil {
                Toggle(visibilityTitle, isOn: Binding(get: { !layout.hidden.contains(id) }, set: {
                    setVisibility(of: id, to: $0)
                }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(visibilityTitle)
                .accessibilityIdentifier("desktopSidebarVisibility-" + id)
                .help(visibilityTitle)
            } else {
                Button(action: remove) {
                    Label(removeTitle, systemImage: "minus.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("desktopRemoveSidebarSeparator")
                .help(removeTitle)
            }
        }
        .padding(.horizontal, 6)
        .background(managedSelection == id ? selectionBackground : .clear, in: .rect(cornerRadius: 5))
        .contextMenu {
            Button(studioText("上移")) { moveEntry(id, to: index - 1, in: entries, layout: layout) }.disabled(!canMoveUp)
            Button(studioText("下移")) { moveEntry(id, to: index + 1, in: entries, layout: layout) }.disabled(!canMoveDown)
            if item == nil {
                Divider()
                Button(removeTitle, action: remove)
            }
        }
        .accessibilityActions {
            if canMoveUp { Button(studioText("上移")) { moveEntry(id, to: index - 1, in: entries, layout: layout) } }
            if canMoveDown { Button(studioText("下移")) { moveEntry(id, to: index + 1, in: entries, layout: layout) } }
            if item == nil { Button(removeTitle, action: remove) }
        }
    }

    private func activate(_ item: NavigationItem) {
        showingCatalog = false
        item.activate()
    }
}

private struct DesktopSidebarOrderList<Row: View>: View {
    let ids: [String]
    let tint: Color
    let canMove: (String, String) -> Bool
    let move: (String, Int) -> Void
    @ViewBuilder let row: (String, Int) -> Row

    @Namespace private var viewportSpace
    @Namespace private var contentSpace
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollGeometry = ScrollMetrics()
    @State private var rowCenters: [String: CGFloat] = [:]
    @GestureState private var drag: RowDrag?

    private struct RowDrag {
        let id: String
        let location: CGPoint
    }

    private struct ScrollMetrics: Equatable {
        var viewport: CGSize = .zero
        var offset: CGFloat = 0
        var maxOffset: CGFloat = 0
        var contentHeight: CGFloat?

        func contains(_ point: CGPoint) -> Bool { CGRect(origin: .zero, size: viewport).contains(point) }
    }

    var body: some View {
        let insertion = drag.flatMap(insertionIndex)
        let scrollDirection = dragScrollDirection
        ScrollView {
            VStack(spacing: DesktopResourceSidebar.rowSpacing) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    let insertingAtEnd = insertion == ids.count && index == ids.count - 1
                    row(id, index)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(contentSpace)).midY } action: {
                            rowCenters[id] = $0
                        }
                        .opacity(drag?.id == id ? 0.55 : 1)
                        .highPriorityGesture(reorderGesture(id, at: index), including: ids.count > 1 ? .all : .none)
                        .overlay(alignment: insertingAtEnd ? .bottom : .top) {
                            if insertion == index || insertingAtEnd {
                                Capsule().fill(tint).frame(height: 2).offset(y: insertingAtEnd ? 2 : -2)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesktopResourceSidebar.rowSpacing / 2)
            .coordinateSpace(name: contentSpace)
        }
        .coordinateSpace(name: viewportSpace)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(viewport: geometry.containerSize, offset: geometry.contentOffset.y,
                          maxOffset: max(0, geometry.contentSize.height - geometry.containerSize.height),
                          contentHeight: geometry.contentSize.height)
        } action: { _, geometry in
            scrollGeometry = geometry
        }
        .onChange(of: ids) { _, current in
            let active = Set(current)
            rowCenters = rowCenters.filter { active.contains($0.key) }
        }
        .task(id: scrollDirection) {
            guard scrollDirection != 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, dragScrollDirection == scrollDirection else { return }
                let offset = scrollGeometry.offset + CGFloat(scrollDirection) * 10
                scrollPosition.scrollTo(y: min(max(0, offset), scrollGeometry.maxOffset))
            }
        }
        .frame(maxHeight: scrollGeometry.contentHeight)
    }

    private var dragScrollDirection: Int {
        guard let point = drag?.location, scrollGeometry.contains(point) else { return 0 }
        let edge = min(30, scrollGeometry.viewport.height / 3)
        if point.y < edge, scrollGeometry.offset > 0 { return -1 }
        if point.y > scrollGeometry.viewport.height - edge, scrollGeometry.offset < scrollGeometry.maxOffset { return 1 }
        return 0
    }

    private func insertionIndex(for drag: RowDrag) -> Int? {
        guard scrollGeometry.contains(drag.location), let source = ids.firstIndex(of: drag.id),
              ids.allSatisfy({ rowCenters[$0] != nil }) else { return nil }
        let contentY = drag.location.y + scrollGeometry.offset
        let insertion = ids.firstIndex { rowCenters[$0].map { contentY < $0 } ?? false } ?? ids.count
        let destination = insertion > source ? insertion - 1 : insertion
        return canMove(drag.id, ids[destination]) ? insertion : nil
    }

    private func reorderGesture(_ id: String, at index: Int) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(viewportSpace))
            .updating($drag) { value, state, _ in state = RowDrag(id: id, location: value.location) }
            .onEnded { value in
                if let insertion = insertionIndex(for: RowDrag(id: id, location: value.location)) {
                    move(id, insertion > index ? insertion - 1 : insertion)
                }
            }
    }
}

private struct DesktopSidebarLayout {
    struct Group {
        let title: String
        var ids: [String]
    }

    static let homeID = "desktopOpenPulse"
    private static let separatorPrefix = "desktopSidebarDivider-"

    let order: [String]
    let hidden: Set<String>
    let groups: [Group]

    init(defaults: [Group], savedOrder: String?, legacyPins: String?, legacyFavorites: String?, savedHidden: String) {
        let groupIndices = Dictionary(uniqueKeysWithValues: defaults.enumerated().flatMap { index, group in
            group.ids.map { ($0, index) }
        })
        let previousOrder: [String]
        if let savedOrder {
            previousOrder = Self.decode(savedOrder)
        } else if let legacyPins {
            previousOrder = Self.decode(legacyPins).map { id in
                switch id {
                case "desktopResource-jobs", "desktopResource-cronjobs": Self.resourceID(.cronjobs)
                default: id
                }
            }
        } else {
            previousOrder = Self.decode(legacyFavorites ?? "").compactMap { DesktopResourceKind(rawValue: $0).map(Self.resourceID) }
        }

        var seen: Set<String> = []
        var ordered = previousOrder.filter { id in
            (groupIndices[id] != nil || Self.isSeparator(id)) && seen.insert(id).inserted
        }
        if savedOrder == nil, !ordered.isEmpty {
            // These two entries lived above the customizable list in the legacy layout.
            let leading = [Self.homeID, Self.resourceID(.pods)].filter { groupIndices[$0] != nil }
            ordered.removeAll { leading.contains($0) }
            ordered.insert(contentsOf: leading, at: 0)
        }

        for (groupIndex, group) in defaults.enumerated() {
            let ranks = Dictionary(uniqueKeysWithValues: group.ids.enumerated().map { ($0.element, $0.offset) })
            // Fill gaps without sorting entries that the user has already arranged.
            for (rank, id) in group.ids.enumerated() where !ordered.contains(id) {
                let laterInGroup = ordered.firstIndex { existing in ranks[existing].map { $0 > rank } ?? false }
                let endOfGroup = ordered.lastIndex { ranks[$0] != nil }.map { $0 + 1 }
                let nextGroup = ordered.firstIndex { existing in groupIndices[existing].map { $0 > groupIndex } ?? false }
                ordered.insert(id, at: laterInGroup ?? endOfGroup ?? nextGroup ?? ordered.count)
            }
        }

        order = ordered
        hidden = Set(Self.decode(savedHidden))
        var sections: [Group] = []
        var leadingSeparators: [String] = []
        var lastGroupIndex: Int?
        for id in ordered {
            if let groupIndex = groupIndices[id] {
                if groupIndex != lastGroupIndex {
                    sections.append(Group(title: defaults[groupIndex].title, ids: leadingSeparators))
                    leadingSeparators.removeAll()
                    lastGroupIndex = groupIndex
                }
                sections[sections.count - 1].ids.append(id)
            } else if sections.isEmpty {
                leadingSeparators.append(id)
            } else {
                sections[sections.count - 1].ids.append(id)
            }
        }
        groups = sections
    }

    static func isSeparator(_ id: String) -> Bool { id.hasPrefix(separatorPrefix) }
    static func newSeparator() -> String { separatorPrefix + UUID().uuidString }

    static func resourceID(_ kind: DesktopResourceKind) -> String {
        if kind == .jobs || kind == .cronjobs { return "desktopResourceBatch" }
        return "desktopResource-" + kind.rawValue
    }

    static func decode(_ value: String) -> [String] {
        value.split(separator: ",").map(String.init)
    }

    func visibleRows(available: Set<String>) -> [String] {
        var rows: [String] = []
        for group in groups {
            var needsDivider = !rows.isEmpty
            for id in group.ids {
                if Self.isSeparator(id) {
                    needsDivider = !rows.isEmpty
                } else if available.contains(id), !hidden.contains(id) {
                    if needsDivider { rows.append("divider-before-" + id) }
                    rows.append(id)
                    needsDivider = false
                }
            }
        }
        return rows
    }

    func canMove(_ id: String, onto target: String) -> Bool {
        id != target && groups.contains { $0.ids.contains(id) && $0.ids.contains(target) }
    }

    func moving(_ id: String, onto target: String, among displayed: Set<String>) -> [String]? {
        guard canMove(id, onto: target) else { return nil }
        let slots = order.indices.filter { displayed.contains(order[$0]) }
        var visible = slots.map { order[$0] }
        guard let source = visible.firstIndex(of: id), let destination = visible.firstIndex(of: target) else { return nil }
        visible.remove(at: source)
        visible.insert(id, at: destination)
        var reordered = order
        for (slot, entry) in zip(slots, visible) { reordered[slot] = entry }
        return reordered
    }
}

struct DesktopWindowStatusBar: View {
    static let height: CGFloat = 30

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let refresh: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringStatus = false
    @State private var showsIssue = false

    private struct Status {
        let title: String
        let icon: String
        let tint: Color
        var issue: String? = nil
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var showingResourceList: Bool {
        workspace.hasResourceBrowser && !workspace.sessionPaneExpanded &&
            !(workspace.compactResourceLayout && workspace.isInspectorVisible)
    }

    private var busy: Bool {
        workspace.connection == nil ? workbench.refreshing : showingResourceList && workspace.loading
    }

    private var status: Status {
        guard workspace.connection != nil else {
            if busy {
                return .init(title: studioText("正在检测配置…"), icon: "circle.dotted", tint: palette.muted)
            }
            if let issue = workbench.kubeconfigIssue {
                let title = workbench.tools.kubectl == nil ? studioText("未找到 kubectl") : studioText("未连接集群")
                return .init(title: title, icon: "exclamationmark.triangle", tint: palette.warning, issue: issue)
            }
            let title = workspace.contextName == nil ? studioText("未选择 Context") : studioText("未连接集群")
            return .init(title: title, icon: "circle", tint: palette.muted)
        }
        if showingResourceList {
            if let issue = workspace.inventoryAccess.authenticationIssue {
                return .init(title: studioText("身份验证失败"), icon: "lock.shield", tint: palette.warning, issue: issue)
            }
            if busy {
                let title = workspace.updatedAt == nil ? studioText("正在读取资源…") : studioText("正在刷新…")
                return .init(title: title, icon: "circle.dotted", tint: palette.muted)
            }
            if workspace.watchIsDisconnected() {
                let title = workspace.updatedAt == nil ? studioText("连接已中断") : studioText("连接已中断 · 显示上次结果")
                return .init(title: title, icon: "wifi.slash", tint: palette.warning, issue: workspace.watchIssue)
            }
            if let issue = workspace.listError {
                let title = workspace.updatedAt == nil ? studioText("读取失败") : studioText("刷新失败 · 显示上次结果")
                return .init(title: title, icon: "exclamationmark.triangle", tint: palette.warning, issue: issue)
            }
            if workspace.updatedAt != nil {
                return .init(title: studioText("读取正常"), icon: "circle.fill", tint: palette.positive)
            }
        }
        return .init(title: studioText("已选择 Context"), icon: "circle", tint: palette.muted)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: workspace.watchFailureSince == nil)) { _ in
            statusBar
        }
    }

    @ViewBuilder private var statusBar: some View {
        let status = status
        HStack(spacing: 10) {
            statusButton(status).fixedSize()

            if showingResourceList, let updatedAt = workspace.updatedAt {
                Divider().frame(height: 12).accessibilityHidden(true)
                resourceStats(updatedAt)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            if !workspace.isSessionContentVisible {
                DesktopCollapsedSessionIssues(workspace: workspace)
            }
            if !workspace.showingSidebar {
                commandHistoryButton
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color(nsColor: .windowBackgroundColor)
                .overlay((workspace.environmentColor(in: workbench)?.foreground ?? .clear).opacity(scheme == .dark ? 0.08 : 0.05))
        }
        .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopWindowStatusBar")
        .onChange(of: status.issue) { showsIssue = false }
    }

    private var commandHistoryButton: some View {
        Button(action: workspace.toggleCommandHistory) {
            Label(studioText("命令记录"), systemImage: "clock.arrow.circlepath")
                .foregroundStyle(workspace.showingCommandHistory ? palette.reference : palette.muted)
                .padding(.horizontal, 5)
                .frame(height: 24)
                .background(workspace.showingCommandHistory ? palette.reference.opacity(0.15) : .clear,
                            in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(studioText("命令执行记录"))
        .accessibilityAddTraits(workspace.showingCommandHistory ? .isSelected : [])
        .accessibilityIdentifier("desktopCommandHistory")
    }

    private func statusButton(_ status: Status) -> some View {
        let hovered = hoveringStatus && !busy
        let showsRefresh = hovered && status.issue == nil
        let icon = showsRefresh ? "arrow.clockwise" : status.icon
        let actionHint = studioText(status.issue == nil ? "刷新资源（⌘R）" : "查看错误详情")

        return Button {
            if status.issue == nil { refresh() }
            else { showsIssue.toggle() }
        } label: {
            Label {
                Text(status.title)
                    .foregroundStyle(status.issue == nil ? palette.muted : status.tint)
            } icon: {
                Group {
                    if busy && status.issue == nil && !reduceMotion {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: icon == "circle.fill" ? 7 : 11))
                            .foregroundStyle(status.tint)
                    }
                }
                .frame(width: 15)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 5)
            .frame(height: 24)
            .background(hovered ? palette.well : .clear, in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(busy && workspace.connection == nil)
        .onHover { hoveringStatus = $0 }
        .help(busy ? status.title : actionHint)
        .accessibilityIdentifier("desktopConnectionStatus")
        .popover(isPresented: $showsIssue, arrowEdge: .top) {
            if let issue = status.issue { issueDetails(issue) }
        }
    }

    private func issueDetails(_ issue: String) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            ViewThatFits(in: .vertical) {
                Text(issue).fixedSize(horizontal: false, vertical: true)
                ScrollView { Text(issue).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .font(.callout)
            .lineLimit(nil)
            .textSelection(.enabled)
            .frame(width: 350, alignment: .leading)
            .frame(maxHeight: 190)

            Button(studioText("重试")) {
                showsIssue = false
                refresh()
            }
            .accessibilityIdentifier("desktopStatusRetry")
        }
        .padding(14)
    }

    private func resourceStats(_ updatedAt: Date) -> some View {
        let cluster = workspace.kind.hasClusterWorkbench && !workspace.batchMode
        let total = workspace.rows.count
        let visible = workspace.visibleResourceCount
        let count = cluster ? studioText("\(total.formatted()) 个资源") : studioText("\(visible) / \(total) 个资源")
        let time = updatedAt.formatted(.dateTime.hour().minute().second().locale(locale))
        let lastUpdate = Text(studioText("更新于 ") + time)
            .monospacedDigit()
            .accessibilityIdentifier("desktopStatusUpdatedAt")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                resourceCount(count)
                Text("·").accessibilityHidden(true)
                if workspace.autoRefresh {
                    Text(workspace.watchIsDisconnected() ? studioText("连接已中断")
                         : workspace.watching ? studioText("实时更新")
                         : workspace.hasWatchCheckpoint ? studioText("正在连接实时更新…") : studioText("定时刷新"))
                        .help(workspace.watchIssue ?? "")
                        .accessibilityIdentifier("desktopWatchMode")
                } else {
                    Text(studioText("手动更新"))
                }
                Text("·").accessibilityHidden(true)
                lastUpdate
            }
            .fixedSize()
            HStack(spacing: 8) {
                resourceCount(count)
                Text("·").accessibilityHidden(true)
                lastUpdate
            }
            .fixedSize()
            resourceCount(count).fixedSize()
            Text(cluster ? total.formatted() : "\(visible) / \(total)").monospacedDigit().fixedSize()
                .accessibilityLabel(count)
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private func resourceCount(_ count: String) -> some View {
        HStack(spacing: 6) {
            Text(workspace.kind.hasClusterWorkbench ? workspace.kind.clusterTitle : workspace.resourceTitle).fontWeight(.medium)
            Text(count).monospacedDigit()
            if workspace.kind == .pods, let issue = workspace.metricsIssue {
                Image(systemName: "chart.bar.xaxis")
                    .foregroundStyle(palette.warning)
                    .help(studioText("指标不可用") + "\n" + issue)
                    .accessibilityLabel(studioText("指标不可用"))
            }
            if workspace.kind.hasClusterWorkbench && !workspace.batchMode {
                clusterStatusDetails
            }
        }
        .accessibilityIdentifier("desktopStatusResourceCount")
    }

    @ViewBuilder private var clusterStatusDetails: some View {
        let kind = workspace.kind
        let configured = workspace.clusterNamespaceScope.configuredNames != nil
        if kind.clusterScoped {
            let scope = studioText("集群级")
            let note = configured && kind == .nodes ? studioText("Pod 仅含已配置的命名空间")
                : configured && kind == .namespaces ? studioText("配额仅含已配置的命名空间") : scope
            Label(scope, systemImage: "square.stack.3d.up").labelStyle(.iconOnly)
                .help(note).accessibilityLabel(note)
        }
        if let issue = workspace.clusterData?.metricsIssue ?? workspace.clusterData?.inventoryIssue {
            let title = studioText("部分指标不可用")
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .help(title + "\n" + issue)
                .accessibilityLabel(title)
        }
    }
}

enum DesktopCatalogInspectorLayout {
    static let dockMinimum: CGFloat = 857
    static let browserMinimum: CGFloat = 548
    static let minimumWidth: CGFloat = 270
    static let dockMaximum: CGFloat = 560

    static func defaultDockWidth(in available: CGFloat) -> CGFloat {
        min(440, max(minimumWidth, floor(available * 0.32)))
    }

    static func drawerWidth(in available: CGFloat) -> CGFloat {
        min(available, min(320, max(minimumWidth, floor(available * 0.36))))
    }
}

struct DesktopWorkspaceRightPane: View {
    enum Presentation {
        case docked
        case legacyCompact(() -> Void)
        case catalogCompact
    }

    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    var presentation: Presentation = .docked
    @Environment(\.colorScheme) private var scheme
    @FocusState private var clusterBackFocused: Bool

    private var backToResources: (() -> Void)? {
        if case .legacyCompact(let back) = presentation { return back }
        return nil
    }

    private var clusterBack: (() -> Void)? {
        guard workspace.hasResourceBrowser, workspace.kind.hasClusterWorkbench, !workspace.batchMode,
              workspace.xrayRequest == nil, workspace.relationBackTarget == nil,
              workspace.relationInspection == nil, workspace.foundInspection == nil else { return nil }
        return backToResources
    }

    private var isVisible: Bool {
        switch presentation {
        case .docked:
            let compact = workspace.isShowingCustomResources ? workspace.catalogInspectorCompactLayout : workspace.compactResourceLayout
            return workspace.isWorkspaceInspectorVisible && !compact
        case .legacyCompact:
            return workspace.isInspectorVisible && workspace.compactResourceLayout
        case .catalogCompact:
            return workspace.isCatalogInspectorVisible && workspace.catalogInspectorCompactLayout
        }
    }

    var body: some View {
        if isVisible {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if let clusterBack {
                        Button(action: clusterBack) {
                            Label(studioText("返回资源列表"), systemImage: "chevron.left")
                        }
                        .buttonStyle(.plain)
                        .focused($clusterBackFocused)
                        .onAppear { clusterBackFocused = true }
                        .accessibilityIdentifier("desktopBackToResources")
                    } else {
                        Text(studioText("检查器"))
                    }
                    Spacer(minLength: 0)
                    if workspace.isShowingCustomResources {
                        closeButton(title: studioText("关闭检查器"))
                            .keyboardShortcut(.cancelAction)
                    } else {
                        closeButton(title: studioText("收起右栏"))
                    }
                }
                .font(.callout.weight(.semibold))
                .foregroundStyle(WorkbenchPalette(scheme: scheme).ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                DesktopInspectorPane(workspace: workspace, workbench: workbench,
                                     backToResources: clusterBack == nil ? backToResources : nil)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("desktopWorkspaceRightPane")
        }
    }

    private func closeButton(title: String) -> some View {
        Button(action: backToResources ?? workspace.closeRightPane) {
            Label(title, systemImage: "xmark").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityIdentifier("desktopCloseRightPane")
    }
}

struct DesktopInspectorPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    var backToResources: (() -> Void)? = nil
    @FocusState private var backFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if !workspace.isShowingBatchArchive, let source = workspace.relationBackTarget {
                    relationBackBar(source)
                } else if let backToResources {
                    Button(action: backToResources) {
                        Label(studioText(workspace.xrayRequest == nil ? "返回资源列表" : "返回依赖树"), systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    .focused($backFocused)
                    .onAppear { backFocused = true }
                    .accessibilityIdentifier("desktopBackToResources")
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    Divider()
                }
                content(width: max(0, geometry.size.width))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: max(0, geometry.size.width), height: max(0, geometry.size.height), alignment: .topLeading)
            .clipped()
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func relationBackBar(_ source: DesktopResourceReference) -> some View {
        let path = workspace.relationPath.map(\.name).joined(separator: " › ")
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: workspace.navigateBackInInspector) {
                    Label(studioText("返回上一级"), systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .help(studioText("返回 \(source.name)"))
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel(studioText("返回 \(source.name)"))
                .accessibilityIdentifier("desktopRelationDetailBack")
                Text(path)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(path)
                    .accessibilityIdentifier("desktopRelationDetailPath")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
        }
    }

    @ViewBuilder private func content(width: CGFloat) -> some View {
        if workspace.isShowingBatchArchive {
            DesktopBatchArchiveInspector(workspace: workspace, archive: workbench.batchLogArchive)
        } else if let inspection = workspace.relationInspection {
            inspectionContent(inspection, from: .relation, width: width)
        } else if let inspection = workspace.foundInspection {
            inspectionContent(inspection, from: .finder, width: width)
        } else if let request = workspace.xrayRequest {
            if let row = workspace.xrayRow {
                DesktopInspector(workspace: workspace, workbench: workbench, row: row,
                                 connection: request.connection, width: width, isListSelection: false)
                    .id(row.id)
            } else if let issue = workspace.xrayIssue {
                Text(issue).textSelection(.enabled).padding(12)
            } else {
                ProgressView().controlSize(.small)
            }
        } else if workspace.isShowingCustomResources {
            if let inspection = workspace.catalogInspection {
                catalogContent(inspection, width: width)
                    .id(inspection.id)
            } else {
                DesktopCatalogInspectorGuide(workspace: workspace)
            }
        } else if workspace.hasResourceBrowser, workspace.resourceGuideHasMatches,
                  let row = workspace.selectedRow, let connection = workspace.connection {
            if row.reference.kind.hasClusterWorkbench, !workspace.batchMode,
               [.overview, .yaml, .describe, .events].contains(workspace.inspectorTab) {
                DesktopClusterInspector(workspace: workspace, workbench: workbench, row: row, connection: connection,
                                        width: width)
                    .id(row.reference)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if row.reference.kind.hasClusterWorkbench, !workspace.batchMode {
                        Button(studioText("返回资源详情"), systemImage: "chevron.left") {
                            workspace.inspectSelection(tab: .overview)
                        }
                        .buttonStyle(.link).padding(8)
                    }
                    DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: connection, width: width)
                        .id(row.id)
                }
            }
        } else if workspace.hasResourceBrowser {
            let state = workspace.resourceGuidanceState(hasMatches: workspace.resourceGuideHasMatches)
            guideCard(workspace.kind.inspectorGuidance, state: state,
                      detail: workspace.kind.inspectorGuidanceDetail(for: state))
        } else {
            ContentUnavailableView(studioText("选择资源"), systemImage: "sidebar.right",
                                   description: Text(studioText("在列表中选中一条资源查看详情。")))
        }
    }

    private func guideCard(_ guide: DesktopInspectorGuidance, state: DesktopInspectorGuidanceState,
                           detail: String? = nil) -> some View {
        DesktopInspectorGuidanceView(guide: guide, state: state, stateDetail: detail)
            .inspectorGuidancePlacement(for: state)
    }

    @ViewBuilder private func catalogContent(_ inspection: DesktopCatalogInspection, width: CGFloat) -> some View {
        if let row = inspection.specializedRow {
            DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: inspection.connection,
                             width: width, isListSelection: false)
        } else {
            DesktopCustomResourceInspector(target: inspection.target, connection: inspection.connection,
                                           eventNamespace: inspection.namespace, workbench: workbench,
                                           allowEditing: inspection.allowEditing, selectedTab: $workspace.inspectorTab,
                                           onEdit: { row, mode in workspace.presentCustomResourceMutation(for: row, mode: mode) })
        }
    }

    private func inspectionContent(_ inspection: DesktopResourceInspection, from source: DesktopInspectionSource, width: CGFloat) -> some View {
        let key = inspection.loadKey(revision: workspace.revision)
        return Group {
            if let row = inspection.row {
                DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: inspection.connection, width: width,
                                 isListSelection: false, inspectionRevision: inspection.loadedRevision)
                    .id(inspection.id)
            } else if let issue = inspection.issue {
                ContentUnavailableView {
                    Label(studioText(source == .relation ? "无法打开关联资源" : "读取失败"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue).textSelection(.enabled)
                } actions: {
                    Button(studioText("重试")) { workspace.retryInspection(from: source) }
                }
            } else {
                ProgressView(studioText("正在读取资源…"))
            }
        }
        .task(id: key) { await workspace.loadInspection(inspection, from: source, revision: key.revision) }
    }
}

extension DesktopWorkspace {
    fileprivate var resourceGuideHasMatches: Bool {
        if kind.hasClusterWorkbench, !batchMode, let clusterListHasMatches { return clusterListHasMatches }
        return !visibleRows.isEmpty
    }

    func resourceGuidanceState(hasMatches: Bool) -> DesktopInspectorGuidanceState {
        guard connection != nil else { return .noContext }
        if let issue = inventoryAccess.authenticationIssue { return .unavailable(issue) }
        if !hasMatches, resourceListAccessDenied {
            return .permissionDenied(listError ?? studioText("权限不足"))
        }
        if !hasMatches, let issue = listError {
            if DesktopAccessDenial(diagnostic: issue) == .forbidden { return .permissionDenied(issue) }
            return .unavailable(issue)
        }
        if hasMatches { return .ready }
        if shouldShowListLoadingPlaceholder || updatedAt == nil { return .loading }
        return rows.isEmpty && labelSelector.isEmpty ? .empty : .filtered
    }
}

struct DesktopLogPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    let aiBrand: AIProviderBrand?
    @Binding var colorMode: PodLogColorMode
    let launchIssue: String?
    let launchError: String?
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let session = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                let canAttach = workspace.canAttachLogToAssistant(session, scope: assistant.scope, expired: assistant.expired)
                DesktopLogView(session: session, colorMode: $colorMode, findRequest: workspace.logFindRequest,
                               searchFocusChanged: { workspace.logSearchFocused = $0 },
                               attachLog: canAttach ? { text, lines in
                                   workspace.attachLogToAssistant(session, text: text, selectedLines: lines)
                               } : nil,
                               aiBrand: aiBrand,
                               issueToReveal: revealedIssue(for: session), dismissIssue: workspace.dismissSessionIssue) {
                    sessionBar
                }
                    .id(session.id)
            } else {
                sessionBar
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(WorkbenchPalette(scheme: scheme).surface)
                Divider()
                ContentUnavailableView(studioText("暂无容器日志"), systemImage: "text.alignleft")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let launchIssue { launchNotice(launchIssue) }
            }
            if let launchError { launchNotice(launchError) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sessionBar: some View {
        HStack(spacing: 6) {
            if !workspace.logs.isEmpty {
                ViewThatFits(in: .horizontal) {
                    podTabs.fixedSize(horizontal: true, vertical: false)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) { podTabs }
                            .scrollIndicators(.hidden)
                            .onChange(of: workspace.activeLog, initial: true) { _, id in
                                if let id { proxy.scrollTo(id) }
                            }
                    }
                }
            }
            Button(action: open) {
                Label(studioText("打开日志会话"), systemImage: "plus").labelStyle(.iconOnly)
                    .frame(minWidth: 20, minHeight: 20)
            }
            .buttonStyle(.borderless)
            .disabled(launchIssue != nil)
            .help(launchIssue ?? studioText("打开日志会话"))
            .accessibilityIdentifier("desktopLogSessionAdd")
            Spacer(minLength: 0)
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("日志会话"))
    }

    private var podTabs: some View {
        HStack(spacing: 4) {
            ForEach(workspace.logs) { session in
                DesktopLogSessionTab(session: session, selected: workspace.activeLog == session.id,
                                     select: { workspace.activeLog = session.id }, close: {
                    workspace.closeLog(session)
                    if workspace.logs.isEmpty { workspace.sessionPaneExpanded = false }
                })
                .id(session.id)
            }
        }
    }

    private func launchNotice(_ message: String) -> some View {
        Text(message).font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).warning)
            .textSelection(.enabled).padding(8)
    }

    private func revealedIssue(for session: DesktopLogSession) -> DesktopLogSession.Issue? {
        guard case .log(let id, let issue)? = workspace.sessionIssueDetail, id == session.id else { return nil }
        return issue
    }
}

struct DesktopPodActions: View {
    let workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let pod: PodResult
    let connection: DesktopConnection
    let copy: (String) -> Void

    var body: some View {
        let operationIssue = workspace.podOperationIssue(for: row, in: connection)
        let terminalIssue = workspace.podTerminalLaunchIssue(for: row, in: connection)
        let inList = workspace.hasListedPodIdentity(row, in: connection)
        Button(studioText("进入容器"), systemImage: "terminal") { workspace.enterPod(row, in: connection) }
            .disabled(terminalIssue != nil || workspace.pendingPodTerminal != nil)
            .help(terminalIssue ?? studioText("进入容器"))
        Button(studioText("手动转发…"), systemImage: "arrow.left.arrow.right") { workspace.presentPodForward(row, in: connection) }
            .disabled(operationIssue != nil)
            .help(operationIssue ?? studioText("手动转发…"))
        Divider()
        Button(studioText("复制 Pod 名称")) { copy(row.name) }
        Button(studioText("复制命名空间")) { copy(row.namespace) }
        Button(studioText("复制 Pod IP")) { copy(pod.addresses.joined(separator: "\n")) }
            .disabled(pod.addresses.isEmpty)
        Button(studioText("复制 YAML")) { workspace.copyPodManifest(row, in: connection, copy: copy) }
            .disabled(!workspace.hasCurrentPodIdentity(row, in: connection))
            .accessibilityIdentifier("desktopPodCopyYAML")
        Button(ResourceMutation.editYAML.title + "…") { workspace.presentResourceMutation(.editYAML, for: row) }
            .disabled(!inList || operationIssue != nil)
            .accessibilityIdentifier("resourceMutation.editYAML")
        if workspace.shows(.tools) {
            Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }
                .disabled(!inList)
        }
        if workspace.shows(.rbac) {
            Button(studioText("检查权限")) { workspace.openRBACSubjects(checkResource: row.reference) }
        }
        Divider()
        Button(studioText("重建此 Pod") + "…", systemImage: "arrow.clockwise", role: .destructive) {
            workspace.presentPodRebuild(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("重建此 Pod"))
        .accessibilityIdentifier("podMaintenance.rebuild")
        Button(studioText("重启所属工作负载") + "…", systemImage: "arrow.trianglehead.clockwise.rotate.90", role: .destructive) {
            workspace.presentPodWorkloadRestart(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("重启所属工作负载"))
        .accessibilityIdentifier("podMaintenance.restartWorkload")
        Button(studioText("删除 Pod…"), systemImage: "trash", role: .destructive) {
            workspace.presentPodDeletion(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("删除 Pod…"))
        .accessibilityIdentifier("resourceMutation.delete")
    }
}

struct DesktopResourceActions: View {
    let workspace: DesktopWorkspace
    let row: DesktopResourceRow

    var body: some View {
        if row.reference.kind.configurationKind != nil {
            Button(studioText("编辑配置…")) { workspace.presentConfiguration(row) }
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("desktopEditConfiguration")
        }
        if row.reference.kind == .nodes {
            ForEach(NodeMaintenanceAction.allCases) { action in
                Button { workspace.presentNodeMaintenance(action, for: row) } label: {
                    Label(action.title + "…", systemImage: action.icon)
                }
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("nodeMaintenance." + action.rawValue)
            }
        }
        ForEach(ResourceMutation.allCases.filter { $0.applies(to: row) }) { action in
            let scheduleBlock = action.changesCronSchedule ? workspace.connection.flatMap {
                workspace.cronScheduleChangeBlock(for: row, in: $0)
            } : nil
            Button(role: action == .delete ? .destructive : nil) { workspace.presentResourceMutation(action, for: row) } label: {
                Label(action.title + "…", systemImage: action.icon)
            }
            .disabled(workspace.readOnly || row.reference.uid == nil || scheduleBlock != nil)
            .help(scheduleBlock ?? action.title)
            .accessibilityIdentifier("resourceMutation." + action.rawValue)
        }
        let actions = MaintenanceAction.allCases.filter { $0.supports(row.reference.kind) }
        ForEach(actions) { action in
            Button(action.title + "…") { workspace.presentMaintenance(action, for: row) }
                .disabled(workspace.readOnly || row.reference.uid == nil)
        }
        if let kind = row.reference.kind.presetKind {
            let presets = ([CommandPreset.shell] + actions.map(\.preset)).filter { $0.resourceKinds.contains(kind) }
            if !presets.isEmpty {
                Menu(studioText("在终端中")) {
                    ForEach(presets) { preset in
                        Button(studioText("在终端执行 \(preset.title)…")) { workspace.presentTerminal(preset, for: row) }
                    }
                }
                .disabled(workspace.readOnly || row.reference.uid == nil)
            }
        }
    }
}

private struct DesktopTerminalSheet: View {
    let action: DesktopTerminalAction
    let readOnly: Bool
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var container = ""
    @State private var number = ""
    @State private var verified = false
    @State private var verificationIssue: String?

    private var command: String? {
        guard !readOnly else { return nil }
        return action.preset.kubectlArguments(resource: action.resource.argument, container: container, number: number)
            .map { action.connection.terminalCommand($0, namespace: action.namespace) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.preset.title).font(.headline)
            Text([action.connection.context.name, action.namespace, action.resource.argument].joined(separator: " / "))
                .font(.callout.monospaced()).textSelection(.enabled)
            if action.preset.acceptsContainer {
                if action.containers.isEmpty {
                    TextField(studioText("容器名称（可选）"), text: $container).textFieldStyle(.roundedBorder)
                } else {
                    Picker(studioText("容器"), selection: $container) {
                        Text(studioText("默认容器")).tag("")
                        ForEach(action.containers, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            if let label = action.preset.numberPrompt {
                TextField(label, text: $number).textFieldStyle(.roundedBorder)
            }
            if let command {
                Text(command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(6)
            }
            if let verificationIssue {
                Text(verificationIssue).foregroundStyle(.secondary).font(.caption)
            } else if !verified {
                ProgressView(studioText("正在确认资源状态")).controlSize(.small)
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("复制命令并打开终端")) { if let command { open(command) } }
                    .disabled(command == nil || !verified)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 540)
        .task(id: action.id) {
            verified = false
            verificationIssue = nil
            do {
                if let reference = action.reference { _ = try await DesktopResourceReader.row(reference, in: action.connection) }
                guard !Task.isCancelled else { return }
                verified = true
            } catch {
                guard !Task.isCancelled else { return }
                verificationIssue = error.localizedDescription
            }
        }
    }
}

extension DesktopResourceKind {
    func inspectorGuidanceDetail(for state: DesktopInspectorGuidanceState) -> String? {
        guard self == .events, state == .filtered else { return nil }
        return studioText("扩大时间范围，或调整筛选后再选择事件。")
    }

    var inspectorGuidance: DesktopInspectorGuidance {
        switch self {
        case .pods:
            guide("选择一个 Pod",
                  what: "Pod 是 Kubernetes 中运行一个或多个容器的基本单元。",
                  can: "查看容器状态、重启原因、事件和日志，定位启动或运行问题。",
                  start: "点选列表中的 Pod。")
        case .deployments:
            guide("选择一个 Deployment",
                  what: "Deployment 管理无状态应用的副本和发布。",
                  can: "检查就绪副本、发布进度和修订，追踪关联的 ReplicaSet 与 Pod。",
                  start: "点选应用，先查看概览和发布状态。")
        case .replicasets:
            guide("选择一个 ReplicaSet",
                  what: "ReplicaSet 维持一组 Pod 的目标副本数，通常由 Deployment 管理。",
                  can: "查看副本状态、控制器归属和关联 Pod。",
                  start: "点选一条 ReplicaSet，查看它管理的 Pod。")
        case .statefulsets:
            guide("选择一个 StatefulSet",
                  what: "StatefulSet 为有状态应用的 Pod 提供稳定的身份和有序更新。",
                  can: "查看副本状态、关联 Pod 和事件，定位实例或存储问题。",
                  start: "点选应用，先核对期望与实际副本数。")
        case .daemonsets:
            guide("选择一个 DaemonSet",
                  what: "DaemonSet 在符合条件的节点上各运行一个 Pod。",
                  can: "检查调度覆盖、就绪数量和相关事件。",
                  start: "点选一条 DaemonSet，从覆盖范围和就绪状态开始。")
        case .jobs, .cronjobs:
            guide("选择一个计划或 Job",
                  what: "CronJob 定义定期计划，Job 记录一次或一批任务的运行。",
                  can: "核对计划、调度时间和 Job 结果，打开关联 Pod 或本地归档排查失败。",
                  start: "点选 CronJob 查看计划，或展开计划后点选一次运行。")
        case .services:
            guide("选择一个 Service",
                  what: "Service 为一组后端提供稳定的网络访问入口。",
                  can: "核对端口、选择器和后端就绪情况，定位连接问题。",
                  start: "点选一个 Service，先核对端口和后端。")
        case .ingresses:
            guide("选择一个 Ingress",
                  what: "Ingress 按域名与路径把 HTTP 和 HTTPS 流量转发到 Service。",
                  can: "查看路由规则、TLS 引用和后端 Service。",
                  start: "点选一个 Ingress，从要检查的域名或路径开始。")
        case .persistentvolumeclaims:
            guide("选择一个 PVC",
                  what: "PVC 是应用向集群申请持久存储的请求。",
                  can: "查看绑定状态、容量、存储类和使用方。",
                  start: "点选一个 PVC，先确认绑定状态和卷名称。")
        case .configmaps:
            guide("选择一个 ConfigMap",
                  what: "ConfigMap 为应用提供非敏感配置。",
                  can: "查看配置键、数据和引用该配置的工作负载。",
                  start: "点选一个 ConfigMap，查看数据或引用。")
        case .secrets:
            guide("选择一个 Secret",
                  what: "Secret 保存应用需要的凭据、证书等敏感配置。",
                  can: "查看类型、键名和引用关系。",
                  start: "点选一个 Secret，先核对类型和键名。")
        case .nodes:
            guide("选择一个节点",
                  what: "节点是运行 Kubernetes 工作负载的机器。",
                  can: "查看就绪和调度状态、资源用量、Pod 和标签。",
                  start: "点选列表中的节点，先查看资源用量和调度状态。")
        case .namespaces:
            guide("选择一个命名空间",
                  what: "命名空间为一组 Kubernetes 资源划分逻辑范围。",
                  can: "检查命名空间状态、标签、配额用量与相关事件。",
                  start: "点选命名空间，进入「配额」查看限额和当前用量。")
        case .events:
            guide("选择一条事件",
                  what: "事件记录控制器、调度器等组件报告的变化和异常。",
                  can: "查看消息、发生时间、重复次数和关联对象。",
                  start: "点选时间线或表格中的事件，先看消息和关联对象。")
        case .horizontalpodautoscalers:
            guide("选择一个 HPA",
                  what: "HPA 按指标自动调整目标工作负载的副本数。",
                  can: "比较当前与目标指标，检查副本范围、控制器条件和伸缩记录。",
                  start: "点选一个 HPA，先核对指标与目标工作负载。")
        case .serviceaccounts:
            guide("选择一个 ServiceAccount",
                  what: "ServiceAccount 是命名空间中供工作负载使用的身份。",
                  can: "查看关联绑定和角色，追踪权限来源。",
                  start: "点选一个 ServiceAccount，查看关联的权限资源。")
        case .roles:
            guide("选择一个 Role",
                  what: "Role 定义命名空间内允许执行的操作。",
                  can: "查看规则包含的 API 组、资源和操作，追踪关联绑定。",
                  start: "点选一个 Role，先核对规则及生效范围。")
        case .rolebindings:
            guide("选择一个 RoleBinding",
                  what: "RoleBinding 将 Role 或 ClusterRole 授予某个命名空间内的主体。",
                  can: "查看绑定的主体和角色引用，核对授权来源。",
                  start: "点选一个 RoleBinding，核对主体与引用的角色。")
        case .clusterroles:
            guide("选择一个 ClusterRole",
                  what: "ClusterRole 定义可在集群范围使用或由命名空间绑定引用的权限规则。",
                  can: "查看规则与关联绑定，判断权限可能在哪些范围被授予。",
                  start: "点选一个 ClusterRole，从规则和关联绑定开始。")
        case .clusterrolebindings:
            guide("选择一个 ClusterRoleBinding",
                  what: "ClusterRoleBinding 将 ClusterRole 的权限授予集群范围内的主体。",
                  can: "查看绑定的主体和所引用的 ClusterRole。",
                  start: "点选一个 ClusterRoleBinding，核对授权的主体与角色。")
        case .discovered:
            guide("选择一个 API 资源实例",
                  what: "这里列出此 API 类型在当前范围内的 Kubernetes 资源。",
                  can: "查看实例的状态、元数据和原始 YAML。",
                  start: "点选列表中的一个实例。")
        }
    }

    private func guide(_ title: StudioMessage, what: StudioMessage, can: StudioMessage, start: StudioMessage) -> DesktopInspectorGuidance {
        .init(title: studioText(title), icon: symbol, what: studioText(what), can: studioText(can), start: studioText(start))
    }
}
