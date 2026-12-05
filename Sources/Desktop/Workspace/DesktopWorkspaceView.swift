import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    let openToolsSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @AppStorage("desktop.showResourceStatus") private var showStatus = true
    @AppStorage("desktop.showResourceDetails") private var showDetails = true
    @AppStorage("desktop.showResourceAge") private var showAge = true
    @AppStorage("desktop.resourceListSubtitleLabel") private var subtitleLabel = ""
    @FocusState private var resourceSearchFocused: Bool
    @FocusState private var resourceTableFocused: Bool
    @State private var labels = ""
    @State private var editingLabels = false
    @State private var namespaceEntry = ""
    @State private var columnEdit: ColumnEdit?
    @State private var loadedInitialResourceRequest = false
    @State private var podDisclosure: [DesktopResourceReference: Bool] = [:]
    @State private var podHoverHelp = PodHoverHelpController()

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
            $0.scope == DesktopContextKey(connection) && $0.resource == DesktopColumnLayout.resourceKey(workspace.kind)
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

    private struct TimedRefreshPlan: Equatable {
        let refresh: RefreshPlan
        let seconds: Int
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct PodOwnershipPlan: Equatable {
        let request: DesktopListRequest
        let revision: Int
        let replicas: Set<DesktopResourceReference>
    }

    private var podOwnershipPlan: PodOwnershipPlan? {
        guard let request = refreshPlan.request, request.kind == .pods else { return nil }
        let replicas = Set(workspace.rows.compactMap(\.controllerOwner).filter {
            $0.kind == .replicasets && $0.uid?.isEmpty == false
        })
        return replicas.isEmpty ? nil : .init(request: request, revision: workspace.revision, replicas: replicas)
    }

    private var showingCompactDetails: Bool {
        workspace.compactResourceLayout && workspace.isInspectorVisible
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            resourceArea
                .opacity(showingCompactDetails ? 0 : 1)
                .accessibilityHidden(showingCompactDetails)
                .allowsHitTesting(!showingCompactDetails)
            if showingCompactDetails {
                DesktopWorkspaceRightPane(workspace: workspace, backToResources: {
                    workspace.closeRightPane()
                    if workspace.xrayRequest == nil { resourceTableFocused = true }
                })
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
        .onChange(of: workspace.connection) { podDisclosure = [:] }
        .onChange(of: workspace.labelSelector) { labels = workspace.labelSelector }
        .onChange(of: workspace.findRequest) { resourceSearchFocused = true }
        .onChange(of: resourceSearchFocused) { workspace.resourceSearchActive = resourceSearchFocused }
        .task(id: workspace.connection) {
            await CommandHistory.$source.withValue(.backgroundRefresh) {
                await workspace.loadNamespaces(for: workspace.connection)
            }
        }
        .task(id: workspace.shows(.moreResources) ? workspace.connection : nil) { [connection = workspace.connection] in
            await CommandHistory.$source.withValue(.backgroundRefresh) { await workspace.discover(for: connection) }
        }
        .task(id: listRefreshPlan) { [plan = listRefreshPlan] in await refresh(plan) }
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
            guard let plan else { return }
            await CommandHistory.$source.withValue(.backgroundRefresh) {
                await workspace.loadPodDeploymentOwners(plan.request, revision: plan.revision)
            }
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
        .sheet(isPresented: $workspace.showingResourceCatalog) { DesktopResourceCatalog(workspace: workspace) }
        .sheet(item: $columnEdit) { edit in
            DesktopColumnEditor(kind: edit.kind, namespaceAvailable: !edit.kind.clusterScoped,
                defaults: DesktopColumnLayout.defaults(edit.kind), save: { columns in
                    guard workspace.matches(edit.connection, workbench: workbench), workspace.kind == edit.kind else {
                        return ResourceMutationFailure.changedScope.localizedDescription
                    }
                    let layout = DesktopColumnLayout(scope: DesktopContextKey(edit.connection),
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
        .sheet(item: $workspace.resourceMutation) { request in
            DesktopResourceMutationSheet(request: request, workspace: workspace, workbench: workbench)
        }
        .sheet(item: $workspace.configurationEdit) { edit in configurationEditor(edit) }
        .sheet(isPresented: $workspace.showingNamespaceEntry) { namespaceDialog }
        .modifier(DesktopSessionSheets(workspace: workspace, workbench: workbench))
        .sheet(item: $workspace.terminalAction) { action in
            DesktopTerminalSheet(action: action, readOnly: workbench.isReadOnly(action.connection)) { command in
                guard !workbench.isReadOnly(action.connection),
                      workspace.matches(action.connection, workbench: workbench),
                      workspace.namespace == .all || workspace.namespace == .named(action.namespace) else { return }
                workbench.copy(command)
                workbench.openTerminal()
                workspace.terminalAction = nil
            }
        }
        .sheet(item: $workspace.snapshotRequest) { request in
            DesktopSnapshotSheet(request: request, workspace: workspace, workbench: workbench)
        }
    }

    @ViewBuilder private var resourceArea: some View {
        if workspace.showingCommandHistory {
            DesktopCommandHistory(findRequest: workspace.commandHistoryFindRequest, close: workspace.closeCommandHistory)
        } else if workspace.showingPulse {
            DesktopPulse(workspace: workspace)
        } else if let page = workspace.auxiliaryPage {
            switch page {
            case .helm:
                DesktopHelmBrowser(workspace: workspace, executable: workbench.tools.helm)
                    .id(workspace.auxiliaryRevision)
            case .snapshots:
                DesktopSnapshotHistory(workspace: workspace, store: DesktopSnapshotStore(directory: workbench.files.directory))
                    .id(workspace.auxiliaryRevision)
            }
        } else if let request = workspace.xrayRequest {
            DesktopXRay(workspace: workspace, request: request)
        } else if let request = workspace.rbacSubjectRequest {
            DesktopRBACSubjects(workspace: workspace, request: request).id(request.id)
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
                    resourceList(visibleRows, width: width)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func filters(width: CGFloat) -> some View {
        let showsInspectorToggle = !workspace.compactResourceLayout && workspace.canShowInspector
        let showInventoryInTitle = width >= (showsInspectorToggle ? 440 : 405)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                if workspace.canNavigateBack {
                    Button { workspace.navigateBack() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel(studioText("返回上一个资源"))
                        .accessibilityIdentifier("desktopRelationBack")
                        .help(studioText("返回上一个资源"))
                }
                Text(workspace.resourceTitle)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(workspace.resourceTitle)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                workloadResourceCount
                DesktopResourcePinButton(kind: workspace.kind)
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
                if !workspace.usesWorkloadFilters && workspace.usesResourceList && workspace.connection != nil {
                    let count = workspace.visibleResourceCount.formatted()
                    Text(count).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("资源数量：\(count)"))
                }
                if workspace.kind.hasReplicaWorkbench, showInventoryInTitle { workloadInventoryButton }
                if workspace.compactResourceLayout, workspace.selectedRow != nil {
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
            if workspace.kind == .secrets && workspace.connection != nil && !workspace.batchMode {
                Button {
                    workspace.presentTLSSecretCreation()
                } label: {
                    Label(studioText("新建 TLS Secret…"), systemImage: "plus")
                }
                .controlSize(.small).disabled(workspace.readOnly)
                .accessibilityIdentifier("desktopCreateTLSSecret")
            }
            if workspace.usesWorkloadFilters {
                workloadFilters(width: width, showInventoryInTitle: showInventoryInTitle)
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
            } else if workspace.searchMode != .contains || workspace.invertSearch {
                let mode = [workspace.searchMode.title, workspace.invertSearch ? studioText("反向筛选") : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                Text(mode).font(.caption).foregroundStyle(.secondary)
            }
            if !workspace.labelSelector.isEmpty || workspace.relatedOwner != nil {
                HStack {
                    if !workspace.labelSelector.isEmpty {
                        filterBadge(workspace.labelSelector, title: studioText("标签"), icon: "tag") { workspace.applyLabels("") }
                    }
                    if let owner = workspace.relatedOwner {
                        filterBadge(owner.name, title: studioText("所属工作负载"), icon: "link") { workspace.clearRelatedOwner() }
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    @ViewBuilder private var workloadResourceCount: some View {
        if workspace.usesWorkloadFilters, workspace.updatedAt != nil {
            let title = workspace.isBatchPage ? workspace.batchResourceCount : workspace.workloadResourceCount
            Text(title).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).help(title)
                .accessibilityIdentifier(workspace.isBatchPage ? "desktopBatchResourceCount" : "desktopWorkloadResourceCount")
        }
    }

    private func workloadFilters(width: CGFloat, showInventoryInTitle: Bool) -> some View {
        let showsPodMode = workspace.usesPodList && width >= 460
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                resourceSearchField
                listFilterMenu(workload: true, showsPodMode: showsPodMode, showInventoryInTitle: showInventoryInTitle)
                if showsPodMode { podListMode.pickerStyle(.segmented).labelsHidden().fixedSize() }
            }
            if workspace.connection != nil {
                if workspace.isBatchPage { batchStatusFilters }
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
        return WorkloadFilterLayout {
            statusFilterButton(studioText("全部"), symbol: "list.bullet", tint: palette.reference,
                               count: counts.values.reduce(0, +), selected: workspace.podStatusFilters.isEmpty,
                               identifier: "desktopClearPodStatusFilters", action: workspace.clearPodStatusFilters)
            ForEach(DesktopPodState.allCases, id: \.self) { state in
                statusFilterButton(state.title, symbol: state.symbol, tint: state.color(palette),
                                   count: counts[state, default: 0], selected: workspace.podStatusFilters.contains(state),
                                   identifier: "desktopPodStatusFilter-" + state.rawValue) { workspace.togglePodStatusFilter(state) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
    }

    private var resourceSearchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField((workspace.usesWorkloadFilters || workspace.usesResourceList) && !workspace.isBatchPage
                      ? studioText("筛选 \(workspace.kind.title)") : studioText("筛选名称"), text: $workspace.search)
                .textFieldStyle(.plain)
                .focused($resourceSearchFocused)
                .onSubmit {
                    let first = workspace.isBatchPage ? workspace.firstBatchMatch : workspace.visibleRows.first
                    if let row = first {
                        if workspace.isBatchPage { workspace.selectBatchRow(row.id) }
                        else {
                            workspace.dismissRelationInspection()
                            workspace.selection = row.id
                        }
                        workspace.inspectSelection()
                    }
                }
                .accessibilityIdentifier("desktopResourceSearch")
            if !workspace.search.isEmpty {
                Button { workspace.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(studioText("清除名称筛选"))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
        .frame(minWidth: workspace.usesResourceList ? 85 : 110)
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

    private var compactResourceFilterOptions: some View { listFilterMenu() }

    private func listFilterMenu(workload: Bool = false, showsPodMode: Bool = false,
                                showInventoryInTitle: Bool = true) -> some View {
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
            if workload {
                Toggle(studioText("仅异常"), isOn: $workspace.warningsOnly)
            }
            if !workspace.isBatchPage && !workspace.kind.hasReplicaWorkbench {
                Picker(studioText("列表副标题"), selection: $subtitleLabel) {
                    Text(studioText("状态摘要")).tag("")
                    ForEach(subtitleLabelKeys, id: \.self) { key in Text(key).tag(key) }
                }
            }
            if workspace.usesPodList && !showsPodMode { podListMode }
            if workspace.kind == .replicasets { replicaOwnershipPicker }
            if workspace.kind.hasReplicaWorkbench && !showInventoryInTitle { workloadInventoryButton }
            if workspace.kind.hasReplicaWorkbench || workspace.kind == .pods && workspace.batchMode {
                Button(studioText("列布局…")) {
                    if let connection = workspace.connection {
                        columnEdit = .init(connection: connection, kind: workspace.kind, columns: columns)
                    }
                }.disabled(workspace.connection == nil)
            }
            Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
            if workspace.connection != nil && !workspace.readOnly && !workspace.batchMode {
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
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if width < 400 {
                    Menu(studioText("批量选项")) {
                        Button(studioText("标记可见资源"), action: workspace.markVisibleBatchRows)
                            .disabled(workspace.visibleRows.isEmpty)
                        Button(studioText("清除标记"), action: workspace.clearBatchMarks)
                            .disabled(workspace.batchMarks.isEmpty)
                    }
                } else {
                    Button(studioText("标记可见资源"), action: workspace.markVisibleBatchRows)
                        .disabled(workspace.visibleRows.isEmpty)
                    Button(studioText("清除标记"), action: workspace.clearBatchMarks)
                        .disabled(workspace.batchMarks.isEmpty)
                }
                Image(systemName: "keyboard")
                    .help(studioText("空格标记，⇧空格标记区间，⇧⌘A 标记可见项，Esc 清除。"))
                    .accessibilityLabel(studioText("空格标记，⇧空格标记区间，⇧⌘A 标记可见项，Esc 清除。"))
                Spacer(minLength: 0)
                Menu(studioText("批量操作")) {
                    ForEach(BatchAction.allCases.filter { $0.supports(workspace.kind) }) { action in
                        Button(action.title) { workspace.presentBatch(action) }
                            .disabled(action == .delete && selection.visibleCount == 0)
                    }
                }
                .disabled(workspace.batchMarks.isEmpty).accessibilityIdentifier("desktopBatchActions")
            }
            Text(studioText("已标记：\(selection.visibleCount.formatted()) 项可见，\(selection.hiddenCount.formatted()) 项隐藏"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("desktopBatchSelectionCount")
            if selection.hiddenCount > 0 {
                Text(studioText("批量删除仅针对当前筛选结果中已标记的资源。"))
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

    @ViewBuilder private func resourceList(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        if workspace.connection == nil {
            if workbench.refreshing {
                ProgressView(studioText("正在检测 Kubernetes 配置…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let missingKubectl = workbench.tools.kubectl == nil
                let needsTrust = workbench.kubeconfigTrustRequest(for: workspace.contextName) != nil
                    || (workspace.contextName == nil && !workbench.pendingKubeconfigTrust.isEmpty)
                ContentUnavailableView {
                    Label(needsTrust ? studioText("需要确认 kubeconfig 信任")
                        : missingKubectl ? studioText("未找到 kubectl") : studioText("未连接集群"), systemImage: "server.rack")
                } description: {
                    Text(needsTrust ? studioText("在工具设置中核对配置来源，再允许此 Context 连接。")
                        : workbench.kubeconfigIssue ?? studioText("在工具栏选择 Context，或在设置中指定 kubeconfig。"))
                } actions: {
                    if missingKubectl {
                        Button(studioText("配置 kubectl 路径…"), action: openToolsSettings)
                            .accessibilityIdentifier("desktopConfigureKubectl")
                    } else if needsTrust {
                        Button(studioText("检查 kubeconfig 信任…"), action: openToolsSettings)
                            .accessibilityIdentifier("desktopReviewKubeconfigTrust")
                    } else if workspace.contextName == nil && workbench.contexts.isEmpty {
                        Button(studioText("配置 kubeconfig…"), action: openToolsSettings)
                            .accessibilityIdentifier("desktopConfigureKubeconfig")
                    } else {
                        Button(studioText("打开设置…"), action: openSettings)
                    }
                }
            }
        } else {
            Group {
                if workspace.isBatchPage { batchResourceTable(width: width) }
                else if workspace.usesPodList { podList(rows, width: width) }
                else { resourceTable(rows, width: width) }
            }
                .id(workspace.request)
                .overlay {
                    if rows.isEmpty {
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
                            ContentUnavailableView(
                                workspace.labelSelector.isEmpty && workspace.search.isEmpty && !workspace.warningsOnly
                                    && workspace.batchStatusFilters.isEmpty && workspace.workloadStatusFilters.isEmpty
                                    && (workspace.kind != .pods || workspace.podStatusFilters.isEmpty)
                                    && (workspace.kind != .replicasets || workspace.replicaOwnershipFilter == nil)
                                    ? studioText("暂无资源") : studioText("没有符合筛选的资源"),
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                        }
                    }
                }
        }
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

    private func podList(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let sections: [DesktopPodGroup.Section] = workspace.groupPodsByWorkload
            ? DesktopPodGroup.sections(visible: rows, all: workspace.rows, deployments: workspace.podDeploymentOwners)
            : rows.map(DesktopPodGroup.Section.pod)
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
                    ForEach(sections) { section in
                        switch section {
                        case .group(let group):
                            podGroupHeader(group, widths: columnWidths)
                                .listRowInsets(podRowInsets).selectionDisabled()
                            if isPodGroupExpanded(group) {
                                ForEach(group.prioritizedPods) { row in
                                    podItem(row, under: group.owner, widths: columnWidths)
                                }
                            }
                        case .pod(let row):
                            podItem(row, under: nil, widths: columnWidths)
                        }
                    }
                }
                .listStyle(.plain)
                .background { resourceScrollTracker }
                // Grouping reparents rows. Recreate the native list so it doesn't mutate the selection during the move.
                .id(workspace.groupPodsByWorkload)
                .focused($resourceTableFocused)
                .accessibilityIdentifier("desktopResourceTable")
                .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
                } primaryAction: { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { inspectPod(row, tab: .logs) }
                }
                .onKeyPress(.return) {
                    guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return .ignored }
                    workspace.inspectSelection()
                    return .handled
                }
            }
            .onAppear { if savedResourceScrollOffset == nil { revealGroupedPod(sections, with: proxy, respectingDisclosure: true) } }
            .onChange(of: workspace.selection) { revealGroupedPod(sections, with: proxy) }
            .onChange(of: workspace.groupPodsByWorkload) { revealGroupedPod(sections, with: proxy, respectingDisclosure: true) }
            .onChange(of: workspace.podDeploymentOwners) { old, new in
                guard let row = workspace.selectedRow,
                      DesktopPodGroup.owner(for: row, deployments: old) != DesktopPodGroup.owner(for: row, deployments: new)
                else { return }
                revealGroupedPod(sections, with: proxy, respectingDisclosure: true)
            }
        }
    }

    private func isPodGroupExpanded(_ group: DesktopPodGroup) -> Bool {
        podDisclosure[group.id] ?? group.pods.contains { DesktopPodState($0) == .failure }
    }

    private func revealGroupedPod(_ sections: [DesktopPodGroup.Section], with proxy: ScrollViewProxy,
                                  respectingDisclosure: Bool = false) {
        guard let selection = workspace.selection else { return }
        let grouped = workspace.groupPodsByWorkload
        for section in sections {
            if case .group(let group) = section, !isPodGroupExpanded(group), group.pods.contains(where: { $0.id == selection }) {
                if respectingDisclosure, podDisclosure[group.id] == false { return }
                podDisclosure[group.id] = true
                break
            }
        }
        // Wait for the native list to finish reconciling selection and disclosure before scrolling.
        Task { @MainActor in
            guard workspace.selection == selection, workspace.usesPodList, workspace.groupPodsByWorkload == grouped else { return }
            proxy.scrollTo(selection)
        }
    }

    private var podRowInsets: EdgeInsets { .init(top: 2, leading: 12, bottom: 2, trailing: 12) }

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
        HStack(spacing: 6) {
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

    private func podGroupHeader(_ group: DesktopPodGroup, widths: PodListColumnWidths) -> some View {
        let expanded = isPodGroupExpanded(group)
        let states = group.states
        let present = DesktopPodState.allCases.filter { states[$0] != nil }
        let ready = states[.ready, default: 0].formatted()
        let restarts = group.pods.reduce(0) { $0 + $1.restarts }
        let visible = group.pods.count.formatted()
        let total = group.totalCount.formatted()
        let count = group.pods.count == group.totalCount ? studioText("\(total) 个 Pod") : studioText("匹配 \(visible)/\(total)")
        let ownerKind = group.owner.kind.presetKind?.title ?? (group.owner.kind == .jobs ? "Job" : group.owner.kind.title)
        let kindTint = podGroupTint(group.owner.kind)
        let compact = widths.status < 120
        let imageHelp = group.imageVersions.map { version in
            let tag = version.image.map { $0.tag ?? studioText("未指定镜像标签") }
            return PodHoverDetail(value: version.image?.fullName ?? version.label, label: tag ?? version.label,
                                  count: version.count, image: version.image)
        }
        let groupDetails = [ownerKind + " · " + group.owner.namespace, count]
        let heading = podItemTitle(group.owner.name, details: groupDetails).fontWeight(.semibold)
        return Button { podDisclosure[group.id] = !expanded } label: {
            podColumns(widths: widths) {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12).accessibilityHidden(true)
                    podNameIcon(podGroupSymbol(group.owner.kind), tint: kindTint, compact: compact)
                    VStack(alignment: .leading, spacing: 3) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                heading
                                podNameBadge(ownerKind, tint: kindTint)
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
                        podGroupImages(group.imageVersions, namespace: group.owner.namespace)
                            .background { PodHoverHelp(controller: podHoverHelp, kind: .versions, title: studioText("镜像版本"), details: imageHelp) }
                    }
                }
            } status: {
                let columns = widths.status >= 120 ? 3 : 2
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 4, alignment: .leading), count: columns), spacing: 3) {
                    ForEach(present, id: \.self) { state in DesktopPodStatusMark(state: state, count: states[state]) }
                }
                .font(.caption)
            } readiness: {
                if states[.completed] == group.pods.count { emptyPodValue(studioText("就绪不适用")) }
                else {
                    Text("\(ready)/\(visible)").monospacedDigit()
                        .help(studioText("已就绪 Pod / 当前显示 Pod"))
                        .accessibilityLabel(studioText("已就绪 Pod \(ready)/\(visible)"))
                }
            } restarts: {
                podItemRestarts(restarts)
            }
            .padding(.vertical, 5).frame(minHeight: 42).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(studioText(expanded ? "折叠 Pod 组" : "展开 Pod 组"))
        .accessibilityIdentifier("desktopPodGroup-" + (group.owner.uid ?? group.owner.name))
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
        Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(tint)
            .frame(width: compact ? 19 : 24, height: compact ? 19 : 24)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }

    private func podNameBadge(_ title: String, symbol: String? = nil, suffix: String? = nil,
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

    private func podNamespaceBadge(_ namespace: String) -> some View {
        let label = studioText("命名空间") + " · " + namespace
        return podNameBadge(namespace, symbol: "square.stack", tint: palette.network)
            .help(label).accessibilityLabel(label)
    }

    private func podGroupImages(_ versions: [DesktopPodGroup.ImageVersion], namespace: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                podVersionsLine(versions, limit: 2)
                if !namespace.isEmpty { podNamespaceBadge(namespace) }
            }
            .fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 2).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false, showsCount: false).fixedSize(horizontal: true, vertical: false)
            if let first = versions.first {
                let more = versions.count - 1
                podNameBadge(first.label, suffix: more > 0 ? "+\(more.formatted())" : nil,
                             tint: first.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(studioText("命名空间") + " · " + namespace + " · " + studioText("镜像版本") + " · "
                            + versions.map { "\($0.label) × \($0.count.formatted())" }.joined(separator: " · "))
        .accessibilityIdentifier("desktopPodGroupImageVersions")
    }

    private func podVersionsLine(_ versions: [DesktopPodGroup.ImageVersion], limit: Int,
                                 showsIcon: Bool = true, showsCount: Bool = true) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(versions.prefix(limit).enumerated()), id: \.offset) { index, version in
                let count = versions.count > 1 && showsCount ? "×\(version.count.formatted())" : nil
                podNameBadge(version.label, symbol: showsIcon && index == 0 ? "tag" : nil, suffix: count,
                             tint: version.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
            if versions.count > limit {
                podNameBadge("+\((versions.count - limit).formatted())", tint: palette.muted).fixedSize()
            }
        }
    }

    private func podItem(_ row: DesktopResourceRow, under group: DesktopResourceReference?, widths: PodListColumnWidths) -> some View {
        let state = DesktopPodState(row)
        let replica = group?.kind == .deployments && row.controllerOwner?.kind == .replicasets ? row.controllerOwner : nil
        let namespace = group == nil && workspace.namespace == .all ? row.namespace : nil
        let customLabel = row.labels[subtitleLabel].map { "\(subtitleLabel)=\($0)" }
        let revision = replica.map { owner in
            row.labels["pod-template-hash"].flatMap { owner.name.hasSuffix("-" + $0) ? $0 : nil } ?? owner.name
        }
        let owner = row.controllerOwner.map { ($0.kind.presetKind?.title ?? $0.kind.title) + "/" + $0.name }
        let context: [String] = [studioText("命名空间") + " · " + row.namespace, owner, customLabel].compactMap { $0 }
        return podColumns(widths: widths) {
            HStack(spacing: 7) {
                podNameIcon("shippingbox", tint: palette.reference, compact: widths.status < 120)
                VStack(alignment: .leading, spacing: 3) {
                    podItemTitle(row.name, details: context).fontWeight(.medium)
                    podImageSubtitle(row.pod, namespace: namespace, revision: revision, replica: replica?.name, customLabel: customLabel)
                }
            }
            .padding(.leading, group == nil ? 0 : widths.status < 120 ? 17 : 25)
        } status: {
            DesktopPodStatusMark(state: state, detail: row.presentationStatus.title).font(.callout.weight(.semibold))
        } readiness: {
            if !row.ready.isEmpty, state != .completed { podReadiness(row.ready) }
            else { emptyPodValue(studioText(state == .completed ? "就绪不适用" : "就绪数据不可用")) }
        } restarts: {
            podItemRestarts(row.restarts)
        }
        .padding(.vertical, 3).frame(minHeight: 31).contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if workspace.compactResourceLayout, workspace.selection == row.id { workspace.inspectSelection() }
        })
        .listRowInsets(podRowInsets).tag(row.id).id(row.id)
        .accessibilityIdentifier("desktopPodItem-" + row.id)
    }

    @ViewBuilder private func podImageSubtitle(_ pod: PodResult?, namespace: String? = nil, revision: String? = nil,
                                              replica: String? = nil, customLabel: String? = nil) -> some View {
        let applicationContainers = pod?.applicationContainers ?? []
        let image = pod?.primaryApplicationContainer?.declaredImage
        let replicaLabel = replica.map { "ReplicaSet · " + $0 }
        if let image {
            let context = [namespace, replicaLabel, customLabel].compactMap { $0 }.joined(separator: " · ")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers)
                    podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
                }
                .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers, context: context)
                    if let namespace { podNamespaceBadge(namespace).fixedSize() }
                }
                .fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context).fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context, compact: true)
            }
        } else {
            podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
        }
    }

    @ViewBuilder private func podItemContext(namespace: String?, revision: String?, replicaLabel: String?, customLabel: String?) -> some View {
        if namespace != nil || revision != nil || customLabel != nil {
            HStack(spacing: 4) {
                if let namespace { podNamespaceBadge(namespace) }
                if let revision, let replicaLabel {
                    podNameBadge(revision, symbol: "square.on.square", tint: palette.network, monospaced: true)
                        .help(replicaLabel).accessibilityLabel(replicaLabel)
                }
                if let customLabel {
                    podNameBadge(customLabel, tint: palette.muted, monospaced: true).help(customLabel)
                }
            }
        }
    }

    private func podImageTag(_ image: PodImageReference, containers: [PodResult.Container], context: String = "", compact: Bool = false) -> some View {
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
        return podNameBadge(title, symbol: compact ? nil : "tag", suffix: more > 0 ? "+\(more.formatted())" : nil,
                            tint: palette.configuration, monospaced: true)
            .background { PodHoverHelp(controller: podHoverHelp, kind: .containers, title: label, details: details) }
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

    private func inspectPod(_ row: DesktopResourceRow, tab: DesktopInspectorTab) {
        workspace.selection = row.id
        workspace.inspectSelection(tab: tab)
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
            if selection != nil, workspace.kind == .pods, workspace.compactResourceLayout, !workspace.batchMode {
                workspace.inspectSelection()
            }
        })
    }

    private func resourceTable(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let workload = workspace.kind.hasReplicaWorkbench
        let usesResourceList = workspace.usesResourceList && !workload
        let showNamespace = workspace.namespace == .all && !workspace.kind.clusterScoped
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
        .tableStyle(.inset(alternatesRowBackgrounds: !usesResourceList && !workload))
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
        if row.reference.kind.configurationKind != nil || row.pod != nil {
            Button(studioText("查看 YAML")) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .yaml)
            }
            .accessibilityIdentifier("desktopViewConfigurationYAML")
        }
        if row.reference.kind != .events {
            Button(studioText("查看事件")) {
                workspace.selection = row.id
                workspace.inspectSelection()
                workspace.inspectorTab = .events
            }
        }
        if row.reference.kind == .pods {
            Button(DesktopInspectorTab.describe.title()) {
                workspace.selection = row.id
                workspace.inspectSelection()
                workspace.inspectorTab = .describe
            }
        }
        if workspace.shows(.tools) {
            Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
        }
        Button(studioText("展开依赖树")) { workspace.openXRay(row) }
        if row.pod != nil {
            Button(studioText("查看日志")) {
                if workspace.usesPodList { inspectPod(row, tab: .logs) }
                else { workspace.openLog(row) }
            }
            Button(studioText("在会话窗格中打开上次日志")) { workspace.openLog(row, previous: true) }
        }
        DesktopResourceActions(workspace: workspace, row: row)
        Divider()
        Button(studioText("复制名称")) { workbench.copy(row.reference.name) }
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

    private var workloadInventoryButton: some View {
        let inventory = workspace.kind == .replicasets
        let title = studioText(inventory ? "返回 Deployments" : "全部 ReplicaSets")
        return Button {
            workspace.setKind(inventory ? .deployments : .replicasets)
        } label: {
            Label(title, systemImage: inventory ? "chevron.left" : "square.on.square").fixedSize()
        }
        .controlSize(.small)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("desktopAllReplicaSets")
    }

    private var workloadStatusFilters: some View {
        let counts = workspace.workloadStatusCounts
        return WorkloadFilterLayout {
            workloadStatusButton(nil, count: counts.values.reduce(0, +))
            ForEach(DesktopWorkloadStatus.states(for: workspace.kind)) { status in
                workloadStatusButton(status, count: counts[status, default: 0])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
        .accessibilityIdentifier("desktopWorkloadStatusFilters")
    }

    private func workloadStatusButton(_ status: DesktopWorkloadStatus?, count: Int) -> some View {
        statusFilterButton(status?.title ?? studioText("全部"), symbol: status?.symbol ?? "list.bullet",
                           tint: status?.color(palette) ?? palette.reference, count: count,
                           selected: status.map(workspace.workloadStatusFilters.contains) ?? workspace.workloadStatusFilters.isEmpty,
                           identifier: "desktopWorkloadStatus-" + (status?.rawValue ?? "all")) { workspace.filterWorkloadStatus(status) }
    }

    private func statusFilterButton(_ title: String, symbol: String, tint: Color, count: Int, selected: Bool,
                                    identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                Text(title).foregroundStyle(selected ? tint : palette.ink)
                Text(count.formatted()).monospacedDigit().foregroundStyle(palette.muted)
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
        .accessibilityValue(count.formatted())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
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
        default: status?.title ?? studioText("全部")
        }
        return statusFilterButton(title, symbol: status?.symbol ?? "list.bullet", tint: status?.color(palette) ?? palette.reference,
                                  count: count, selected: status.map(workspace.batchStatusFilters.contains) ?? workspace.batchStatusFilters.isEmpty,
                                  identifier: "desktopBatchStatus-" + (status?.rawValue ?? "all")) { workspace.filterBatchStatus(status) }
    }

    private func batchResourceTable(width: CGFloat) -> some View {
        let outline = workspace.batchOutline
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
        let timeWidth: CGFloat = width < 310 && StudioLanguage.preference.resolved() != .english ? 56 : 73
        let statusWidth: CGFloat = 48
        let nameWidth = max(56, width - DesktopColumnLayout.nativeHorizontalInset - 3 * spacing - marksWidth - timeWidth - statusWidth)
        let table = Table(of: DesktopResourceRow.self, selection: selection) {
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
            TableColumn(studioText("名称")) { row in
                batchNameCell(row, group: groups[row.id], indented: row.cronJobOwner.map(planReferences.contains) ?? false)
            }
            .width(min: 56, ideal: nameWidth)
            TableColumn(studioText("下次 / 完成"), content: batchTimeCell)
                .width(timeWidth)
            TableColumn(studioText("状态")) { row in
                if let status = row.batchStatus {
                    DesktopBatchStatusGlyph(status: status).frame(maxWidth: .infinity)
                }
            }
            .width(statusWidth)
        } rows: {
            if !outline.plans.isEmpty {
                Section(studioText("定时计划")) {
                    ForEach(outline.plans) { plan in
                        TableRow(plan.row)
                        if workspace.isBatchPlanExpanded(plan.id) {
                            ForEach(plan.runs) { TableRow($0) }
                        }
                    }
                }
            }
            if !outline.standalone.isEmpty {
                Section(studioText("独立 Job")) { ForEach(outline.standalone) { TableRow($0) } }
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

    private func batchNameCell(_ row: DesktopResourceRow, group: DesktopBatchOutline.Plan?, indented: Bool) -> some View {
        let plan = row.reference.kind == .cronjobs
        let tint = plan ? palette.configuration : palette.reference
        let descriptor = plan ? row.batchCadence : indented ? row.jobSource : row.cronJobOwner?.name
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
                Text(row.name).font(.callout.weight(.medium)).help(row.name)
                Text([row.namespace, descriptor ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, indented ? 4 : 6)
    }

    @ViewBuilder private func batchTimeCell(_ row: DesktopResourceRow) -> some View {
        if let timing = row.cronTiming {
            TimelineView(.periodic(from: .now, by: timing.refreshInterval)) { context in
                if let next = timing.nextScheduled(after: context.date) {
                    let zone = timing.timeZone ?? .gmt
                    VStack(alignment: .leading, spacing: 1) {
                        Text(next, format: Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone))
                            .font(.callout.weight(.medium)).foregroundStyle(palette.configuration)
                        Text(next, format: Date.FormatStyle(locale: locale, timeZone: zone).month(.twoDigits).day(.twoDigits))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .monospacedDigit().lineLimit(1)
                    .help(next.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: zone).timeZone()))
                    .accessibilityElement(children: .combine)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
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
        case .addKey, .changeKey, .createTLS:
            DesktopConfigurationEditor(model: workbench, edit: edit, namespaceChoices: workspace.namespaceChoices,
                isCurrent: { workspace.configurationIsCurrent(edit) },
                onCancel: { workspace.configurationEdit = nil },
                onSaved: { workspace.completeConfiguration(edit, reference: $0, key: $1) })
                .frame(width: 490, height: 410)
        }
    }

    @ViewBuilder private func existingConfigurationEditor(_ edit: DesktopConfigurationEdit, startsInYAML: Bool) -> some View {
        if let reference = edit.reference,
           let kind = reference.kind.configurationKind,
           let scope = workbench.lookupScope(for: edit.connection.context, namespace: reference.namespace),
           scope.connection == edit.connection {
            KubernetesConfigurationEditor(
                model: workbench, resource: .init(kind: kind, name: reference.name), scope: scope,
                expectedUID: reference.uid, startsInYAML: startsInYAML,
                validateScope: { workspace.configurationIsCurrent(edit) },
                back: { workspace.configurationEdit = nil },
                onCompleted: { workspace.completeConfiguration(edit, reference: reference, key: nil) }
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

    private var namespaceDialog: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("选择命名空间")).font(.headline)
            if workspace.namespaceError != nil {
                Text(studioText("当前无法列出命名空间。可输入已知名称。"))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField(studioText("命名空间名称"), text: $namespaceEntry).textFieldStyle(.roundedBorder)
                if let connection = workspace.connection {
                    let scope = DesktopContextKey(connection)
                    let appearance = workbench.preferences.namespaceAppearance(for: namespaceEntry.trimmed, in: scope)
                    NativeMenuButton(makeMenu: { namespaceEntryMenu(in: scope) },
                                     accessibilityLabel: studioText("已知命名空间"),
                                     accessibilityIdentifier: "desktopNamespaceEntryMenu") {
                        Image(systemName: (appearance.icon ?? .grid).rawValue)
                            .foregroundStyle(appearance.color?.foreground ?? .secondary)
                    }
                    .padding(.horizontal, 4)
                }
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { workspace.showingNamespaceEntry = false }.keyboardShortcut(.cancelAction)
                Button(studioText("切换")) {
                    if workspace.setNamespace(.named(namespaceEntry.trimmed)) {
                        workspace.showingNamespaceEntry = false
                    }
                }
                .disabled(!DesktopWorkspace.validNamespace(namespaceEntry.trimmed))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 370)
        .onAppear { namespaceEntry = "" }
    }

    private func namespaceEntryMenu(in scope: DesktopContextKey) -> NSMenu {
        let menu = NSMenu()
        let preferences = workbench.preferences
        let aliases = workbench.namespaceDisplayNames(in: scope)
        let names = Set(workspace.namespaceChoices).union(aliases.keys).union(preferences.styledNamespaceNames(in: scope))
        for name in names.sorted() {
            let title = NamespacePresentation(name: name, alias: aliases[name], source: nil).title
            let item = NativeMenuActionItem(title, checked: namespaceEntry.trimmed == name) { namespaceEntry = name }
            item.setScopeAppearance(preferences.namespaceAppearance(for: name, in: scope), defaultIcon: .grid)
            menu.addItem(item)
        }
        return menu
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

private struct DesktopResourceScrollTracker: NSViewRepresentable {
    let offset: Double?
    let ready: Bool
    let canClampOffset: Bool
    let save: (Double) -> Void

    func makeNSView(context: Context) -> Probe { Probe(offset: offset) }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.ready = ready
        probe.canClampOffset = canClampOffset
        probe.save = save
        probe.scheduleRestore()
    }

    final class Probe: NSView {
        var ready = false
        var canClampOffset = true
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
            guard !scheduled, ready else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                attachAndRestore()
            }
        }

        private func attachAndRestore() {
            guard window != nil, let target = enclosingScrollView ?? nearbyTableScrollView() else { return }
            if target !== scrollView {
                NotificationCenter.default.removeObserver(self)
                scrollView = target
                target.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                    name: NSView.boundsDidChangeNotification, object: target.contentView)
                NotificationCenter.default.addObserver(self, selector: #selector(userStartedScrolling),
                    name: NSScrollView.willStartLiveScrollNotification, object: target)
            }
            guard let offset = pendingOffset, let document = target.documentView, document.bounds.height > 0 else { return }
            let clip = target.contentView
            var bounds = clip.bounds
            bounds.origin.y = offset
            let available = clip.constrainBoundsRect(bounds).origin
            guard canClampOffset || available.y >= offset else { return }
            clip.scroll(to: available)
            target.reflectScrolledClipView(clip)
            pendingOffset = nil
        }

        @objc private func boundsChanged(_ notification: Notification) {
            if pendingOffset == nil, let scrollView { save?(scrollView.contentView.bounds.origin.y) }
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

private struct WorkloadFilterLayout: Layout {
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

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openQuickCommands: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var showingCatalog = false
    @State private var catalogSearch = ""

    private var pins = DesktopSidebarPins()

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, openQuickCommands: @escaping () -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.openQuickCommands = openQuickCommands
    }

    private struct NavigationItem: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var aliases: [String] = []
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
    private var selectedTint: Color {
        guard workspace.connection != nil else { return palette.reference }
        return workspace.environmentColor(in: workbench)?.foreground ?? palette.reference
    }
    private var selectionBackground: Color { selectedTint.opacity(scheme == .dark ? 0.12 : 0.08) }

    private var selectedKind: DesktopResourceKind? {
        workspace.showingCommandHistory || workspace.showingPulse || workspace.rbacSubjectRequest != nil ||
            workspace.auxiliaryPage != nil ? nil : workspace.kind
    }

    private var navigationSections: [NavigationSection] {
        var sections: [NavigationSection] = []
        for group in DesktopResourceGroup.allCases where workspace.showsResourceGroup(group) {
            var items = DesktopResourceKind.allCases.filter { $0.group == group && !DesktopSidebarPins.permanentKinds.contains($0) }
                .map(resourceItem)
            switch group {
            case .access:
                items.append(NavigationItem(id: "desktopOpenRBACSubjects", title: studioText("RBAC 主体"), symbol: "person.2",
                                            isSelected: workspace.rbacSubjectRequest != nil, isEnabled: workspace.connection != nil) {
                    workspace.openRBACSubjects()
                })
            case .discovered:
                items.append(NavigationItem(id: "desktopResourceCatalog", title: studioText("浏览 API 资源…"),
                                            symbol: "square.stack.3d.up", activate: workspace.openResourceCatalog))
                let savedPins = Set(pins.ids)
                var apiKinds = workspace.discovered.map(DesktopResourceKind.discovered)
                    .filter { savedPins.contains(DesktopSidebarPins.resourceID($0)) }
                if case .discovered = workspace.kind {
                    apiKinds.removeAll { DesktopSidebarPins.resourceID($0) == DesktopSidebarPins.resourceID(workspace.kind) }
                    apiKinds.append(workspace.kind)
                }
                items.append(contentsOf: apiKinds.map(resourceItem))
            default:
                break
            }
            if !items.isEmpty { sections.append(NavigationSection(id: group.rawValue, items: items)) }
        }
        if workspace.shows(.tools) {
            sections.append(NavigationSection(id: "工具", items: [
                NavigationItem(id: "desktopOpenPulse", title: studioText("Pulse 集群概览"), symbol: "waveform.path.ecg",
                               isSelected: workspace.showingPulse, activate: workspace.openPulse),
                NavigationItem(id: "desktopOpenSnapshots", title: studioText("资源快照"), symbol: "archivebox",
                               isSelected: workspace.auxiliaryPage == .snapshots) { workspace.openAuxiliary(.snapshots) },
                NavigationItem(id: "desktopOpenHelm", title: "Helm", symbol: "shippingbox",
                               isSelected: workspace.auxiliaryPage == .helm) { workspace.openAuxiliary(.helm) },
                NavigationItem(id: "desktopOpenQuickCommands", title: studioText("快操作"), symbol: "bolt.circle",
                               activate: openQuickCommands)
            ]))
        }
        return sections
    }

    private func resourceItem(_ kind: DesktopResourceKind) -> NavigationItem {
        let symbol = kind == .configmaps ? "doc.text" : kind == .secrets ? "key" : kind.symbol
        return NavigationItem(id: DesktopSidebarPins.resourceID(kind), title: kind.title, symbol: symbol,
                              aliases: kind.aliases + [kind.rawValue],
                              isSelected: selectedKind == kind || (kind == .deployments && selectedKind == .replicasets)) {
            workspace.setKind(kind)
        }
    }

    private var batchItem: NavigationItem {
        NavigationItem(id: "desktopResourceBatch", title: studioText("批处理"), symbol: "square.stack",
                       aliases: DesktopResourceKind.jobs.aliases + DesktopResourceKind.cronjobs.aliases,
                       isSelected: selectedKind == .cronjobs) { workspace.setKind(.cronjobs) }
    }

    var body: some View {
        let sections = navigationSections
        let items = sections.flatMap(\.items)
        let pinned = pins.ids.compactMap { id in items.first { $0.id == id } }
        let workloads = DesktopSidebarPins.workloads.map(resourceItem) + [batchItem]
        let configuration = DesktopSidebarPins.configuration.map(resourceItem)
        let activeInOverflow = !workspace.showingCommandHistory &&
            !(workloads + configuration + pinned).contains { $0.isSelected }

        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(workloads) { railButton($0) }
                        railDivider
                        ForEach(configuration) { railButton($0) }
                        if !pinned.isEmpty {
                            railDivider
                            ForEach(pinned) { railButton($0, canUnpin: true).id($0.id) }
                        }
                        railDivider
                        catalogButton(sections, selected: activeInOverflow).id("desktopSidebarMore")
                    }
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.automatic)
                .accessibilityIdentifier("desktopResourceSidebar")
                .onChange(of: pinned.map(\.id)) { previous, current in
                    if current.contains(where: { !previous.contains($0) }) {
                        proxy.scrollTo("desktopSidebarMore", anchor: .bottom)
                    }
                }
            }
            railButton(NavigationItem(id: "desktopCommandHistory", title: studioText("命令记录"),
                                      symbol: "clock.arrow.circlepath", isSelected: workspace.showingCommandHistory,
                                      activate: workspace.toggleCommandHistory))
                .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: workspace.resourceFinder?.id) { _, request in
            if request != nil { showingCatalog = false }
        }
    }

    private var railDivider: some View {
        Divider().frame(width: 24).padding(.vertical, 3)
    }

    private func railButton(_ item: NavigationItem, canUnpin: Bool = false) -> some View {
        Button(action: item.activate) {
            railIcon(item.symbol, selected: item.isSelected)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier(item.id)
        .help(item.title)
        .contextMenu {
            if canUnpin {
                Button(studioText("取消固定 \(item.title)")) { pins.toggle(item.id) }
            }
        }
    }

    private func railIcon(_ symbol: String, selected: Bool, highlighted: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected || highlighted ? selectedTint : palette.muted)
            .frame(width: 36, height: 30)
            .background(selected ? selectionBackground : .clear, in: .rect(cornerRadius: 6))
            .contentShape(.rect(cornerRadius: 6))
    }

    private func catalogButton(_ sections: [NavigationSection], selected: Bool) -> some View {
        Button {
            catalogSearch = ""
            showingCatalog = true
        } label: {
            railIcon("ellipsis", selected: selected, highlighted: showingCatalog)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(studioText("更多资源与功能"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopSidebarMore")
        .help(studioText("更多资源与功能"))
        .popover(isPresented: $showingCatalog, arrowEdge: .trailing) {
            navigationCatalog(sections)
        }
    }

    private func navigationCatalog(_ sections: [NavigationSection]) -> some View {
        let query = catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = sections.compactMap { section -> NavigationSection? in
            let items = section.items.filter { item in
                query.isEmpty || ([item.title, section.title] + item.aliases).contains { $0.localizedStandardContains(query) }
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
                                Text(section.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.leading, 6).padding(.bottom, 2)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(section.items) { catalogRow($0) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 350)
            }
        }
        .padding(12)
        .frame(width: 310)
        .accessibilityIdentifier("desktopNavigationCatalog")
    }

    private func catalogRow(_ item: NavigationItem) -> some View {
        let pinned = pins.ids.contains(item.id)
        let actionLabel = pinned ? studioText("取消固定 \(item.title)") : studioText("固定 \(item.title)")
        return HStack(spacing: 3) {
            Button { activate(item) } label: {
                Label {
                    Text(item.title)
                } icon: {
                    Image(systemName: item.symbol)
                        .foregroundStyle(item.isSelected ? selectedTint : .primary)
                }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!item.isEnabled)
            .accessibilityAddTraits(item.isSelected ? .isSelected : [])
            .accessibilityIdentifier("desktopCatalog-" + item.id)
            .help(item.title)

            Button { pins.toggle(item.id) } label: {
                Label(pinned ? studioText("取消固定") : studioText("固定"), systemImage: pinned ? "pin.slash" : "pin")
                    .font(.caption)
                    .foregroundStyle(pinned ? palette.reference : palette.muted)
                    .frame(minHeight: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(actionLabel)
            .accessibilityIdentifier("desktopPin-" + item.id)
            .help(actionLabel)
        }
        .padding(.horizontal, 6)
        .background(item.isSelected ? selectionBackground : .clear, in: .rect(cornerRadius: 5))
    }

    private func activate(_ item: NavigationItem) {
        showingCatalog = false
        item.activate()
    }

}

struct DesktopResourcePinButton: View {
    let kind: DesktopResourceKind
    @Environment(\.colorScheme) private var scheme
    private var pins = DesktopSidebarPins()

    init(kind: DesktopResourceKind) {
        self.kind = kind
    }

    var body: some View {
        if !DesktopSidebarPins.permanentKinds.contains(kind) {
            let id = DesktopSidebarPins.resourceID(kind)
            let pinned = pins.ids.contains(id)
            let actionLabel = pinned ? studioText("取消固定 \(kind.title)") : studioText("固定 \(kind.title)")
            let palette = WorkbenchPalette(scheme: scheme)
            Button { pins.toggle(id) } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? palette.reference : palette.muted)
            }
            .buttonStyle(.borderless)
            .help(actionLabel)
            .accessibilityLabel(actionLabel)
            .accessibilityIdentifier("desktopPinCurrentResource")
        }
    }
}

private struct DesktopSidebarPins: DynamicProperty {
    @AppStorage("desktop.sidebarPins") private var storedPins: String?
    @AppStorage("desktop.favoriteResourceTypes") private var legacyFavorites = ""

    static let workloads: [DesktopResourceKind] = [.pods, .deployments]
    static let configuration: [DesktopResourceKind] = [.configmaps, .secrets]
    static let permanentKinds = Set(workloads + configuration + [.jobs, .cronjobs])

    var ids: [String] {
        let entries: [String]
        if let storedPins {
            entries = storedPins.split(separator: ",").map(String.init)
        } else {
            entries = legacyFavorites.split(separator: ",").compactMap { value in
                guard let kind = DesktopResourceKind(rawValue: String(value)), !Self.permanentKinds.contains(kind) else {
                    return nil
                }
                return Self.resourceID(kind)
            }
        }
        var seen: Set<String> = []
        return entries.filter { seen.insert($0).inserted }
    }

    static func resourceID(_ kind: DesktopResourceKind) -> String {
        if case .discovered = kind { return "desktopAPIResource-" + kind.rawValue }
        return "desktopResource-" + kind.rawValue
    }

    func toggle(_ id: String) {
        var result = ids
        if result.contains(id) { result.removeAll { $0 == id } }
        else { result.append(id) }
        storedPins = result.joined(separator: ",")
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
            if workspace.watchIsDisconnected() {
                let title = workspace.updatedAt == nil ? studioText("连接已中断") : studioText("连接已中断 · 显示上次结果")
                return .init(title: title, icon: "wifi.slash", tint: palette.warning, issue: workspace.watchIssue)
            }
            if let issue = workspace.listError {
                let title = workspace.updatedAt == nil ? studioText("读取失败") : studioText("刷新失败 · 显示上次结果")
                return .init(title: title, icon: "exclamationmark.triangle", tint: palette.warning, issue: issue)
            }
            if busy && workspace.updatedAt == nil {
                return .init(title: studioText("正在读取资源…"), icon: "circle.dotted", tint: palette.muted)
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
                    if busy && workspace.updatedAt == nil && status.issue == nil && !reduceMotion {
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
        let visible = workspace.visibleResourceCount
        let total = workspace.rows.count
        let count = studioText("\(visible) / \(total) 个资源")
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
            Text("\(visible) / \(total)").monospacedDigit().fixedSize()
                .accessibilityLabel(count)
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private func resourceCount(_ count: String) -> some View {
        HStack(spacing: 6) {
            Text(workspace.resourceTitle).fontWeight(.medium)
            Text(count).monospacedDigit()
            if workspace.kind == .pods, let issue = workspace.metricsIssue {
                Image(systemName: "chart.bar.xaxis")
                    .foregroundStyle(palette.warning)
                    .help(studioText("指标不可用") + "\n" + issue)
                    .accessibilityLabel(studioText("指标不可用"))
            }
        }
        .accessibilityIdentifier("desktopStatusResourceCount")
    }
}

struct DesktopWorkspaceRightPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    var backToResources: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(studioText("检查器")).font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Button(action: backToResources ?? workspace.closeRightPane) {
                    Label(studioText("收起右栏"), systemImage: "xmark").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(studioText("收起右栏"))
                .accessibilityIdentifier("desktopCloseRightPane")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            DesktopInspectorPane(workspace: workspace, backToResources: backToResources)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("desktopWorkspaceRightPane")
    }
}

struct DesktopInspectorPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    var backToResources: (() -> Void)? = nil
    @FocusState private var backFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if workspace.isInspectorVisible && (backToResources != nil || !workspace.compactResourceLayout) {
                    if let source = workspace.relationBackTarget {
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
        if let inspection = workspace.relationInspection {
            inspectionContent(inspection, from: .relation, width: width)
        } else if let inspection = workspace.foundInspection {
            inspectionContent(inspection, from: .finder, width: width)
        } else if let request = workspace.xrayRequest {
            if let row = workspace.xrayRow {
                DesktopInspector(workspace: workspace, row: row, connection: request.connection, width: width, isListSelection: false)
                    .id(row.id)
            } else if let issue = workspace.xrayIssue {
                Text(issue).textSelection(.enabled).padding(12)
            } else {
                ProgressView().controlSize(.small)
            }
        } else if workspace.hasResourceBrowser, let row = workspace.selectedRow, let connection = workspace.connection {
            DesktopInspector(workspace: workspace, row: row, connection: connection, width: width)
                .id(row.id)
        } else {
            ContentUnavailableView(studioText("选择资源"), systemImage: "sidebar.right",
                                   description: Text(studioText("在列表中选中一条资源查看详情。")))
        }
    }

    private func inspectionContent(_ inspection: DesktopResourceInspection, from source: DesktopInspectionSource, width: CGFloat) -> some View {
        let key = inspection.loadKey(revision: workspace.revision)
        return Group {
            if let row = inspection.row {
                DesktopInspector(workspace: workspace, row: row, connection: inspection.connection, width: width,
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

struct DesktopLogPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    let aiBrand: AIProviderBrand?
    @Binding var colorMode: PodLogColorMode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker(studioText("日志会话"), selection: $workspace.activeLog) {
                    ForEach(workspace.logs) { session in
                        Text(session.target.name + " · " + session.connection.context.label)
                            .lineLimit(1)
                            .tag(Optional(session.id))
                    }
                }
                .controlSize(.small)
                Spacer(minLength: 0)
                if let session = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                    Button {
                        workspace.closeLog(session)
                        if workspace.logs.isEmpty { workspace.sessionPaneExpanded = false }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(studioText("关闭日志会话"))
                    .help(studioText("关闭日志会话"))
                }
            }
            if let session = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                let canAttach = workspace.canAttachLogToAssistant(session, scope: assistant.scope, expired: assistant.expired)
                DesktopLogView(session: session, colorMode: $colorMode, findRequest: workspace.logFindRequest,
                               searchFocusChanged: { workspace.logSearchFocused = $0 },
                               attachLog: canAttach ? { text, lines in
                                   workspace.attachLogToAssistant(session, text: text, selectedLines: lines)
                               } : nil,
                               aiBrand: aiBrand,
                               issueToReveal: revealedIssue(for: session), dismissIssue: workspace.dismissSessionIssue)
                    .id(session.id)
            }
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func revealedIssue(for session: DesktopLogSession) -> DesktopLogSession.Issue? {
        guard case .log(let id, let issue)? = workspace.sessionIssueDetail, id == session.id else { return nil }
        return issue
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
            Button(role: action == .delete ? .destructive : nil) { workspace.presentResourceMutation(action, for: row) } label: {
                Label(action.title + "…", systemImage: action.icon)
            }
            .disabled(workspace.readOnly || row.reference.uid == nil)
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


struct DesktopResourceCatalog: View {
    @ObservedObject var workspace: DesktopWorkspace
    @Environment(\.colorScheme) private var scheme
    @State private var search = ""

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var matches: [DesktopAPIResource] {
        let term = search.trimmed
        return workspace.discovered.filter { api in
            term.isEmpty || ([api.name, api.singularName, api.kind, api.groupVersion] + api.shortNames)
                .contains { $0.localizedStandardContains(term) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(studioText("API 资源目录")).font(.headline)
                Spacer()
                Label(workspace.contextName ?? studioText("未连接集群"), systemImage: "server.rack")
                    .font(.caption.monospaced()).lineLimit(1)
                    .foregroundStyle(workspace.contextName == nil ? palette.muted : palette.reference)
                Button {
                    Task { await workspace.discover(for: workspace.connection) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(workspace.connection == nil || workspace.discovering)
                .accessibilityLabel(studioText("刷新 API 资源目录"))
            }
            TextField(studioText("搜索 API 资源"), text: $search)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("desktopCatalogSearch")
            if let issue = workspace.discoveryIssue {
                StudioStatusLabel(.init(title: issue, severity: .attention))
                    .font(.caption).textSelection(.enabled).lineLimit(4).help(issue)
            }
            if workspace.discovering && matches.isEmpty {
                ProgressView(studioText("正在发现 API 资源…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if matches.isEmpty {
                if workspace.discoveryIssue == nil {
                    ContentUnavailableView(studioText("没有匹配的 API 资源"), systemImage: "square.stack.3d.up")
                } else { Spacer() }
            } else {
                List(matches, id: \.argument) { api in
                    Button {
                        workspace.setKind(.discovered(api))
                        workspace.showingResourceCatalog = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(api.kind).font(.body.weight(.medium))
                                Text(api.name + " · " + api.groupVersion)
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Label(api.namespaced ? studioText("命名空间级") : studioText("集群级"),
                                  systemImage: api.namespaced ? "square.stack.3d.up" : "server.rack")
                                .font(.caption).foregroundStyle(palette.reference)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .accessibilityIdentifier("desktopDiscoveredResources")
            }
            HStack {
                Spacer()
                Button(studioText("完成")) { workspace.showingResourceCatalog = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16).frame(minWidth: 500, minHeight: 380)
    }
}
