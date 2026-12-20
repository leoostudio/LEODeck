import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openToolsSettings: (ConnectionFocus) -> Void
    let openAISettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage("desktop.showResourceStatus") private var showStatus = true
    @AppStorage("desktop.showResourceDetails") private var showDetails = true
    @AppStorage("desktop.showResourceAge") private var showAge = true
    @AppStorage("desktop.resourceListSubtitleLabel") var subtitleLabel = ""
    @FocusState var resourceSearchFocused: Bool
    @FocusState private var resourceTableFocused: Bool
    @State var labels = ""
    @State var editingLabels = false
    @State var columnEdit: ColumnEdit?
    @State private var loadedInitialResourceRequest = false
    @State private var podDisclosure: [DesktopResourceReference: Bool] = [:]
    @State private var filteredPodDisclosure: [DesktopResourceReference: Bool] = [:]
    @State private var podHoverHelp = DesktopResourceTable.PodHoverHelpController()
    @State private var assistantResizeOrigin: CGFloat?
    @State private var pulseScrollSection: String?
    @State private var pulseCommandFilter = CommandHistory.Filter(includeBackground: false)
    @State private var reviewedMenuBarTarget: MaintenanceRequest?

    struct ColumnEdit: Identifiable {
        let id = UUID()
        let connection: DesktopConnection
        let kind: DesktopResourceKind
        let columns: [DesktopResourceColumn]
    }

    private var defaultColumns: [DesktopResourceColumn] {
        DesktopColumnLayout.defaults(workspace.kind, status: showStatus, details: showDetails, age: showAge)
    }

    var columns: [DesktopResourceColumn] {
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
        .init(request: workspace.activeListRequest,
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

    var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct SupplementPlan: Equatable {
        struct Claim: Hashable {
            let reference: DesktopResourceReference
            let volume: String?
            let bound: Bool
        }

        enum Target: Equatable {
            case cluster(DesktopNamespace), claims(Set<Claim>), services(Set<DesktopResourceReference>)
            case podOwners(Set<DesktopResourceReference>), workloads, metrics
        }

        let refresh: RefreshPlan
        let seconds: Int
        let target: Target
    }

    private var supplementPlan: SupplementPlan? {
        let refresh = refreshPlan
        guard let kind = refresh.request?.kind else { return nil }
        let seconds = workspace.refreshIntervals[.workloadRelations]
        switch kind {
        case .nodes, .namespaces:
            return .init(refresh: refresh, seconds: kind == .nodes ? workspace.refreshIntervals[.podMetrics] : seconds,
                         target: .cluster(workspace.clusterNamespaceScope))
        case .persistentvolumeclaims:
            guard workspace.usesPVCWorkbench, !workspace.rows.isEmpty else { return nil }
            let claims = Set(workspace.rows.lazy.map {
                SupplementPlan.Claim(reference: $0.reference, volume: $0.pvc?.volumeName, bound: $0.status == "Bound")
            })
            return .init(refresh: refresh, seconds: 30, target: .claims(claims))
        case .services:
            let services = Set(workspace.rows.lazy.filter { $0.service?.kind != .externalName }.map(\.reference))
            return services.isEmpty ? nil : .init(refresh: refresh, seconds: seconds, target: .services(services))
        case .pods:
            let replicas = Set(workspace.rows.lazy.compactMap(\.controllerOwner).filter {
                $0.kind == .replicasets && $0.uid?.isEmpty == false
            })
            return replicas.isEmpty ? nil : .init(refresh: refresh, seconds: seconds, target: .podOwners(replicas))
        default:
            return kind.hasReplicaWorkbench ? .init(refresh: refresh, seconds: seconds, target: .workloads) : nil
        }
    }

    // Metrics and ownership refresh independently on the Pod page.
    private var metricsPlan: SupplementPlan? {
        let refresh = refreshPlan
        guard refresh.request?.kind == .pods else { return nil }
        return .init(refresh: refresh, seconds: workspace.refreshIntervals[.podMetrics], target: .metrics)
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

    private struct XRaySelection: Equatable {
        let tree: UUID?
        let resource: DesktopResourceReference?
        let revision: Int
    }

    private var showingCompactDetails: Bool {
        workspace.panes.compactResourceLayout && workspace.isInspectorVisible
    }

    private var showingCompactCatalogDetails: Bool {
        workspace.panes.catalogInspectorCompactLayout && workspace.isCatalogInspectorVisible
    }

    var body: some View {
        @Bindable var dialogs = workspace.dialogs
        let list = listRefreshPlan
        let supplement = supplementPlan
        let metrics = metricsPlan
        ZStack(alignment: .topTrailing) {
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    resourceArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if workspace.showsAssistantSidebar {
                        let width = workspace.panes.assistantWidth(in: proxy.size.width)
                        DesktopAIAssistantPane(assistant: workspace.aiAssistant, workspace: workspace, workbench: workbench,
                                               openSettings: openAISettings, sidebar: true)
                            .frame(width: width)
                            .overlay(alignment: .leading) { assistantDivider(width: width, available: proxy.size.width) }
                            #if DESKTOP_GUI_REGRESSION
                            .background(DesktopGUIRegression.probe(.pulseAssistant))
                            #endif
                    }
                }
            }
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
        .onChange(of: workspace.findRequest) {
            if showingCompactDetails && workspace.hasResourceBrowser { workspace.closeRightPane() }
            resourceSearchFocused = true
        }
        .onChange(of: workspace.batchScheduleFocusRequest) {
            if showingCompactDetails { workspace.closeRightPane() }
            if workspace.visibleRows.isEmpty { resourceSearchFocused = true }
            else { resourceTableFocused = true }
        }
        .onChange(of: resourceSearchFocused) { workspace.resourceSearchActive = resourceSearchFocused }
        .task(id: list) { await refresh(list) }
        .task(id: supplement) { await refreshSupplement(supplement) }
        .task(id: metrics) { await refreshSupplement(metrics) }
        .task(id: XRaySelection(tree: workspace.xrayRequest?.id, resource: workspace.xraySelection, revision: workspace.revision)) {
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
        .sheet(item: $dialogs.groupLogs) { request in
            DesktopGroupLogReview(workspace: workspace, request: request)
        }
        .sheet(item: $dialogs.batchRequest) { request in
            DesktopBatchSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $dialogs.nodeMaintenance) { request in
            DesktopNodeMaintenanceSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $dialogs.podRebuild) { request in
            DesktopPodRebuildSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $dialogs.resourceMutation) { request in
            DesktopResourceMutationSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $dialogs.configurationEdit) { edit in configurationEditor(edit) }
        .sheet(item: $dialogs.menuBarMaintenanceChoice, onDismiss: openReviewedMenuBarTarget) { choice in
            DesktopMenuBarMaintenancePicker(choice: choice, workspace: workspace, workbench: workbench) { request in
                reviewedMenuBarTarget = request
                workspace.dialogs.menuBarMaintenanceChoice = nil
            }
        }
        .modifier(DesktopSessionSheets(workspace: workspace, workbench: workbench))
        .sheet(item: $dialogs.terminalAction) { action in
            DesktopTerminalSheet(action: action, readOnly: workbench.isReadOnly(action.connection)) { command in
                guard !workbench.isReadOnly(action.connection),
                      workspace.matches(action.connection, workbench: workbench),
                      workspace.namespace.contains(action.namespace) else { return }
                workbench.copy(command)
                workbench.openTerminal()
                workspace.dialogs.terminalAction = nil
            }
        }
        .sheet(item: $dialogs.snapshotRequest) { request in
            DesktopSnapshotSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .alert(studioText("无法复制 Pod YAML"), isPresented: Binding(get: { workspace.dialogs.podActionError != nil }, set: {
            if !$0 { workspace.dialogs.podActionError = nil }
        })) {
            Button(studioText("关闭"), role: .cancel) { workspace.dialogs.podActionError = nil }
        } message: {
            Text(workspace.dialogs.podActionError ?? "")
        }
    }

    private func openReviewedMenuBarTarget() {
        guard let request = reviewedMenuBarTarget else { return }
        reviewedMenuBarTarget = nil
        guard workspace.matches(request.target.connection, workbench: workbench),
              workspace.namespace == request.workspaceNamespace, !workbench.isReadOnly(request.target.connection) else { return }
        workspace.dialogs.maintenanceRequest = request
    }

    private struct DesktopGroupLogReview: View {
        @ObservedObject var workspace: DesktopWorkspace
        let request: DesktopGroupLogRequest
        @State private var count: Int?
        @State private var issue: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(studioText("合并查看组日志")).font(.headline)
                Text(request.connection.context.name + " / " + request.namespace).font(.callout.monospaced())
                Text(studioText("当前列表匹配的 \(request.owners.count.formatted()) 个 Deployment"))
                ScrollView {
                    Text(request.owners.map(\.name).joined(separator: ", "))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: 80)
                if let issue {
                    Text(issue).textSelection(.enabled)
                } else if let count {
                    Text(studioText("预计 \(count.formatted()) 个 Pod · \(count.formatted()) 路日志"))
                    Text(studioText("包含组内未显示的 Pod。每个 Pod 读取默认容器最近 200 行。"))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
                HStack {
                    Spacer()
                    Button(studioText("取消")) { workspace.dialogs.groupLogs = nil }.keyboardShortcut(.cancelAction)
                    Button(studioText("合并查看")) { workspace.confirmGroupLogs(request) }
                        .disabled((count ?? 0) == 0).keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(width: 430)
            .task {
                do {
                    count = try await DesktopGroupLogCollector.resolvePods(owners: request.owners, in: request.connection).count
                    if count == 0 { issue = studioText("暂无关联 Pod") }
                } catch { issue = error.localizedDescription }
            }
        }
    }

    private func assistantDivider(width: CGFloat, available: CGFloat) -> some View {
        let resize: (CGFloat) -> Void = { next in
            workspace.panes.preferredAssistantWidth = min(max(420, next), min(640, available - 440))
        }
        return Rectangle().fill(palette.border)
            .frame(width: 1).frame(width: 9).contentShape(Rectangle()).offset(x: -4)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    if assistantResizeOrigin == nil { assistantResizeOrigin = width }
                    resize((assistantResizeOrigin ?? width) - value.translation.width)
                }
                .onEnded { _ in assistantResizeOrigin = nil; workspace.panes.rememberAssistantWidth() })
            .onTapGesture(count: 2) {
                workspace.panes.preferredAssistantWidth = nil
                workspace.panes.rememberAssistantWidth()
            }
            .onDisappear { assistantResizeOrigin = nil }
            .accessibilityElement()
            .accessibilityLabel(studioText("调整助手宽度"))
            .accessibilityValue("\(Int(width)) pt")
            .accessibilityAdjustableAction { direction in
                resize(width + (direction == .increment ? 24 : -24))
                workspace.panes.rememberAssistantWidth()
            }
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
                    if workspace.panes.compactResourceLayout, !workspace.batchMode,
                       workspace.selectedRow == nil || visibleRows.isEmpty {
                        inventoryGuide(compact: true, hasMatches: !visibleRows.isEmpty)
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
        if workspace.showingPulse { return studioText("概览") }
        switch workspace.auxiliaryPage {
        case .helm: return "Helm"
        case .snapshots: return DesktopSnapshotHistory.title
        case .customResources: return studioText("自定义资源")
        case nil: return workspace.resourceTitle
        }
    }

    private func resourceList(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        DesktopResourceTable(workspace: workspace, workbench: workbench, rows: rows, width: width,
                             columns: columns, subtitleLabel: subtitleLabel, filteringPods: podFilters.isActive,
                             resourceTableFocused: $resourceTableFocused, podDisclosure: $podDisclosure,
                             filteredPodDisclosure: $filteredPodDisclosure, podHoverHelp: podHoverHelp)
        .id(workspace.request)
        .overlay {
            if rows.isEmpty && (!workspace.panes.compactResourceLayout || workspace.batchMode) {
                inventoryGuide(compact: false, hasMatches: false)
            }
        }
    }

    @ViewBuilder private func configurationEditor(_ edit: DesktopConfigurationEdit) -> some View {
        switch edit.action {
        case .editResource(let startsInYAML):
            existingConfigurationEditor(edit, startsInYAML: startsInYAML)
        case .addKey, .changeKey, .removeKey, .create:
            let editor = DesktopConfigurationEditor(model: workbench, edit: edit, namespaceChoices: workspace.namespaceChoices,
                isCurrent: { workspace.configurationIsCurrent(edit) },
                onCancel: { workspace.dialogs.configurationEdit = nil },
                onSaved: { workspace.completeConfiguration(edit, reference: $0, key: $1, createdTLS: $2) },
                draftChanged: { active in
                    guard workspace.dialogs.configurationEdit?.id == edit.id else { return }
                    workspace.dialogs.editorSession.protect(edit.id, active: active)
                })
            if case .changeKey(let key) = edit.action, key.syntax == .yaml, edit.kind == .configmaps {
                editor.modifier(YAMLSheetLayout(minimum: .init(width: 560, height: 455), preferred: .init(width: 830, height: 640)))
            } else {
                editor.frame(width: edit.creationKind == nil ? 490 : 530, height: edit.creationKind == nil ? 410 : 465)
            }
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
                back: { workspace.dialogs.configurationEdit = nil },
                onCompleted: { workspace.completeConfiguration(edit, reference: reference, key: nil) },
                activityChanged: { state in
                    guard workspace.dialogs.configurationEdit?.id == edit.id else { return }
                    workspace.dialogs.editorSession.protect(edit.id, active: state.hasChanges)
                }
            )
            .modifier(YAMLSheetLayout(minimum: .init(width: 560, height: 490), preferred: .init(width: 830, height: 640)))
        } else {
            VStack {
                Text(studioText("环境已切换，请重新选择资源。"))
                Button(studioText("取消")) { workspace.dialogs.configurationEdit = nil }
            }
            .padding(30)
        }
    }

    private func refreshSupplement(_ plan: SupplementPlan?) async {
        guard let plan, let request = plan.refresh.request else { return }
        let revision = plan.refresh.revision
        repeat {
            await CommandHistory.$source.withValue(.backgroundRefresh) {
                switch plan.target {
                case .cluster(let scope): await workspace.loadClusterSupplement(request, scope: scope, revision: revision)
                case .claims: await workspace.loadPVCInventory(request, revision: revision)
                case .services: await workspace.loadServiceEndpoints(request, revision: revision)
                case .workloads: await workspace.loadWorkloadRelations(request, revision: revision)
                case .podOwners: await workspace.loadPodReplicaSets(request, revision: revision)
                case .metrics: await workspace.loadMetrics(request, revision: revision)
                }
            }
            guard plan.refresh.repeats else { return }
            do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
        } while !Task.isCancelled && plan == (plan.target == .metrics ? metricsPlan : supplementPlan)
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
