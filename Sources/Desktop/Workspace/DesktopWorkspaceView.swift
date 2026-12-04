import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    let openToolsSettings: () -> Void
    let openAISettings: () -> Void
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
    @State private var showingPodLegend = false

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
        let revision: Int
        let repeats: Bool
    }

    private var refreshPlan: RefreshPlan {
        .init(request: workspace.showingPulse || workspace.auxiliaryPage != nil ? nil : workspace.request,
              revision: workspace.revision, repeats: workspace.autoRefresh)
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
                DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench, openAISettings: openAISettings, backToResources: {
                    workspace.closeRightPane()
                    if workspace.xrayRequest == nil { resourceTableFocused = true }
                })
            } else if workspace.compactResourceLayout && workspace.isAssistantVisible {
                DesktopWorkspaceRightPane(workspace: workspace, workbench: workbench, openAISettings: openAISettings,
                                          backToResources: workspace.closeRightPane)
                    .frame(maxWidth: 420)
                    .overlay(alignment: .leading) { Divider().accessibilityHidden(true) }
            }
        }
        .onReceive(workbench.objectWillChange.receive(on: DispatchQueue.main)) { _ in
            workspace.synchronize(with: workbench)
        }
        .onAppear { workspace.synchronize(with: workbench) }
        .onReceive(workspace.maintenance.workloadChanged) { target in
            if workspace.connection == target.connection { workspace.refresh() }
        }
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
        .task(id: refreshPlan) { await refresh(refreshPlan) }
        .task(id: refreshPlan) {
            let plan = refreshPlan
            guard let request = plan.request, request.kind.hasReplicaWorkbench else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadWorkloadRelations(request, revision: plan.revision)
                }
                guard plan.repeats else { return }
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            } while !Task.isCancelled && plan == refreshPlan
        }
        .task(id: podOwnershipPlan) { [plan = podOwnershipPlan] in
            guard let plan else { return }
            await CommandHistory.$source.withValue(.backgroundRefresh) {
                await workspace.loadPodDeploymentOwners(plan.request, revision: plan.revision)
            }
        }
        .task(id: refreshPlan) {
            let plan = refreshPlan
            guard let request = plan.request, request.kind == .pods else { return }
            repeat {
                await CommandHistory.$source.withValue(.backgroundRefresh) {
                    await workspace.loadMetrics(request, revision: plan.revision)
                }
                guard plan.repeats else { return }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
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
                      workspace.matches(action.connection, workbench: workbench) else { return }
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
        let showInventoryInTitle = width >= 405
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
                if workspace.isBatchPage, workspace.updatedAt != nil {
                    Text(workspace.batchResourceCount).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).help(workspace.batchResourceCount)
                        .accessibilityIdentifier("desktopBatchResourceCount")
                }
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
                if workspace.kind.hasReplicaWorkbench, workspace.updatedAt != nil {
                    Text(workspace.workloadResourceCount).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).help(workspace.workloadResourceCount)
                        .accessibilityIdentifier("desktopWorkloadResourceCount")
                } else if !workspace.isBatchPage && (workspace.usesResourceList || workspace.usesPodGroups) && workspace.connection != nil {
                    let count = workspace.visibleResourceCount.formatted()
                    Text(count).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("资源数量：\(count)"))
                }
                if workspace.kind.hasReplicaWorkbench, showInventoryInTitle { workloadInventoryButton }
                if workspace.compactResourceLayout, workspace.selectedRow != nil {
                    Button(studioText("查看详情")) { workspace.inspectSelection() }
                        .controlSize(.small)
                        .accessibilityIdentifier("desktopOpenCompactInspector")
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
            if workspace.kind.hasReplicaWorkbench {
                workloadStatusFilters
                if workspace.kind == .replicasets || !showInventoryInTitle {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            if workspace.kind == .replicasets { replicaOwnershipPicker }
                            Spacer(minLength: 0)
                            if !showInventoryInTitle { workloadInventoryButton }
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            if workspace.kind == .replicasets { replicaOwnershipPicker }
                            if !showInventoryInTitle { workloadInventoryButton }
                        }
                    }
                }
                if let issue = workspace.workloadRelationsIssue {
                    Label(studioText(workspace.kind == .deployments ? "无法读取关联 ReplicaSets" : "无法验证 Deployment 归属"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(palette.warning).help(issue)
                }
            }
            if workspace.kind == .pods && !workspace.batchMode { podListOptions }
            if workspace.isBatchPage {
                batchStatusFilters
                HStack(spacing: 6) {
                    resourceSearchField
                    compactResourceFilterOptions
                }
                .controlSize(.small)
                if workspace.batchMode { batchControls(width: width) }
                if let issue = workspace.listError, !workspace.rows.isEmpty {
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

    private var podListOptions: some View {
        HStack(spacing: 8) {
            Picker(studioText("Pods 显示方式"), selection: $workspace.groupPodsByWorkload) {
                Text(studioText("按工作负载")).tag(true)
                Text(studioText("平铺")).tag(false)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("desktopPodListMode")
            Button { showingPodLegend.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
                .help(studioText("状态图例"))
                .accessibilityLabel(studioText("状态图例"))
                .popover(isPresented: $showingPodLegend, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(DesktopPodState.allCases, id: \.self) { state in
                            DesktopPodStatusMark(state: state, showsLabel: true)
                        }
                    }
                    .padding(12)
                }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private var resourceSearchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(workspace.usesResourceList && !workspace.isBatchPage ? studioText("筛选 \(workspace.kind.title)") : studioText("筛选名称"), text: $workspace.search)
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

    private var compactResourceFilterOptions: some View {
        Menu {
            Button(studioText("标签…")) {
                labels = workspace.labelSelector
                editingLabels = true
            }
            Picker(studioText("匹配方式"), selection: $workspace.searchMode) {
                ForEach(DesktopSearchMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            Toggle(studioText("反向筛选"), isOn: $workspace.invertSearch)
            Divider()
            if workspace.isBatchPage {
                Toggle(studioText("仅异常"), isOn: $workspace.warningsOnly)
            } else {
                Picker(studioText("列表副标题"), selection: $subtitleLabel) {
                    Text(studioText("状态摘要")).tag("")
                    ForEach(subtitleLabelKeys, id: \.self) { key in Text(key).tag(key) }
                }
            }
            Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
            if workspace.connection != nil && !workspace.readOnly {
                Divider()
                Button(studioText("批量选择")) { workspace.setBatchMode(true) }
            }
        } label: {
            Label(studioText("列表选项"), systemImage: "line.3.horizontal.decrease.circle").labelStyle(.iconOnly)
        }
        .fixedSize()
        .help(studioText("列表选项"))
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
                else if workspace.usesPodGroups { groupedPods(rows) }
                else { resourceTable(rows, width: width) }
            }
                .overlay {
                    if rows.isEmpty {
                        if workspace.loading {
                            ProgressView(studioText("正在读取资源…"))
                        } else if let error = workspace.listError {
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
                                    && workspace.batchStatusFilter == nil && workspace.workloadStatusFilter == nil
                                    && (workspace.kind != .replicasets || workspace.replicaOwnershipFilter == nil)
                                    ? studioText("暂无资源") : studioText("没有符合筛选的资源"),
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                        }
                    }
                }
        }
    }

    private func groupedPods(_ rows: [DesktopResourceRow]) -> some View {
        let sections = DesktopPodGroup.sections(visible: rows, all: workspace.rows, deployments: workspace.podDeploymentOwners)
        return ScrollViewReader { proxy in
            List(selection: resourceSelection(rows, preservingGroupedPod: true)) {
                ForEach(sections) { section in
                    switch section {
                    case .group(let group):
                        podGroupHeader(group).selectionDisabled()
                        if isPodGroupExpanded(group) {
                            ForEach(group.prioritizedPods) { row in groupedPodRow(row, under: group.owner) }
                        }
                    case .pod(let row):
                        groupedPodRow(row, under: nil)
                    }
                }
            }
            .listStyle(.inset)
            .focused($resourceTableFocused)
            .accessibilityIdentifier("desktopResourceTable")
            .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
                if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
            } primaryAction: { ids in
                if let row = rows.first(where: { ids.contains($0.id) }) { workspace.openLog(row) }
            }
            .onKeyPress(.return) {
                guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return .ignored }
                workspace.inspectSelection()
                return .handled
            }
            .onAppear { revealGroupedPod(sections, with: proxy, respectingDisclosure: true) }
            .onChange(of: workspace.selection) { revealGroupedPod(sections, with: proxy) }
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
        for section in sections {
            if case .group(let group) = section, !isPodGroupExpanded(group), group.pods.contains(where: { $0.id == selection }) {
                if respectingDisclosure, podDisclosure[group.id] == false { return }
                podDisclosure[group.id] = true
                Task { @MainActor in
                    guard workspace.selection == selection, workspace.usesPodGroups else { return }
                    proxy.scrollTo(selection)
                }
                return
            }
        }
        proxy.scrollTo(selection)
    }

    private func podGroupHeader(_ group: DesktopPodGroup) -> some View {
        let expanded = isPodGroupExpanded(group)
        let states = group.states
        let present = DesktopPodState.allCases.filter { states[$0] != nil }
        let ready = states[.ready, default: 0].formatted()
        let restarts = group.pods.reduce(0) { $0 + $1.restarts }
        let visible = group.pods.count.formatted()
        let total = group.totalCount.formatted()
        let count = group.pods.count == group.totalCount ? studioText("\(total) 个 Pod") : studioText("匹配 \(visible)/\(total)")
        return Button { podDisclosure[group.id] = !expanded } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.owner.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        Text([group.owner.kind.title, group.owner.namespace, count].joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    if states[.completed] != group.pods.count {
                        Text("\(ready)/\(visible)").monospacedDigit()
                            .help(studioText("已就绪 Pod / 当前显示 Pod"))
                            .accessibilityLabel(studioText("已就绪 Pod \(ready)/\(visible)"))
                    }
                    if restarts > 0 { podRestartMark(restarts) }
                }
                ViewThatFits(in: .horizontal) {
                    podGroupMarks(present, counts: states).fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        podGroupMarks(Array(present.prefix(4)), counts: states)
                        podGroupMarks(Array(present.dropFirst(4)), counts: states)
                    }
                }
                .padding(.leading, 19)
            }
            .padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(studioText(expanded ? "折叠 Pod 组" : "展开 Pod 组"))
        .help(group.owner.namespace + "/" + group.owner.name)
        .accessibilityIdentifier("desktopPodGroup-" + (group.owner.uid ?? group.owner.name))
    }

    private func podGroupMarks(_ states: [DesktopPodState], counts: [DesktopPodState: Int]) -> some View {
        HStack(spacing: 8) {
            ForEach(states, id: \.self) { state in DesktopPodStatusMark(state: state, count: counts[state]) }
        }
        .font(.caption)
    }

    private func groupedPodRow(_ row: DesktopResourceRow, under group: DesktopResourceReference?) -> some View {
        let state = DesktopPodState(row)
        return HStack(spacing: 8) {
            Image(systemName: "shippingbox").foregroundStyle(palette.muted).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                if group?.kind == .deployments, let replica = row.controllerOwner, replica.kind == .replicasets {
                    Text("ReplicaSet · " + replica.name).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(replica.name)
                } else if group == nil, workspace.namespace == .all {
                    Text(row.namespace).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            DesktopPodStatusMark(state: state, detail: row.presentationStatus.title)
            if !row.ready.isEmpty, state != .completed { podReadiness(row.ready) }
            if row.restarts > 0 { podRestartMark(row.restarts) }
        }
        .padding(.leading, group == nil ? 0 : 19).padding(.vertical, 3)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if workspace.compactResourceLayout, workspace.selection == row.id { workspace.inspectSelection() }
        })
        .tag(row.id).id(row.id)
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
        Binding(get: { workspace.selection }, set: { selection in
            guard workspace.selection != selection else { return }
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
                .onAppear {
                    if let selection = workspace.selection { proxy.scrollTo(selection) }
                }
                .onChange(of: workspace.selection) { _, selection in
                    if let selection { proxy.scrollTo(selection) }
                }
        }
    }

    private func workloadTableSelection(_ rows: [DesktopResourceRow], parents: [DesktopResourceReference: DesktopResourceRow])
        -> Binding<DesktopResourceRow.ID?> {
        Binding {
            if let target = workspace.relationInspection?.target, let replica = rows.first(where: { $0.reference == target }) {
                return replica.id
            }
            return workspace.selection
        } set: { id in
            guard let id, let row = rows.first(where: { $0.id == id }) else { return }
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
        if row.reference.kind.configurationKind != nil {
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
            Button(studioText("查看日志")) { workspace.openLog(row) }
            Button(studioText("查看上次日志")) { workspace.openLog(row, previous: true) }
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
        let secondaryStates: [DesktopBatchStatus] = [.suspended, .finishing]
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                batchFilterLabel("调度")
                ForEach(DesktopBatchStatus.schedules) { batchStatusButton($0, count: counts[$0, default: 0]) }
                Spacer(minLength: 0)
                batchStatusButton(nil)
            }
            HStack(alignment: .top, spacing: 5) {
                batchFilterLabel("执行").frame(minHeight: 25)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        ForEach(DesktopBatchStatus.primaryExecutions) { batchStatusButton($0, count: counts[$0, default: 0]) }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            ForEach(DesktopBatchStatus.primaryExecutions.prefix(2)) { batchStatusButton($0, count: counts[$0, default: 0]) }
                        }
                        HStack(spacing: 5) {
                            ForEach(DesktopBatchStatus.primaryExecutions.suffix(2)) { batchStatusButton($0, count: counts[$0, default: 0]) }
                        }
                    }
                }
            }
            if secondaryStates.contains(where: { counts[$0, default: 0] > 0 || workspace.batchStatusFilter == $0 }) {
                HStack(spacing: 5) {
                    Color.clear.frame(width: batchFilterLabelWidth, height: 1).accessibilityHidden(true)
                    ForEach(secondaryStates.filter { counts[$0, default: 0] > 0 || workspace.batchStatusFilter == $0 }) {
                        batchStatusButton($0, count: counts[$0, default: 0])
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
        let selected = workspace.workloadStatusFilter == status
        let tint = status?.color(palette) ?? palette.reference
        let title = status?.title ?? studioText("全部")
        return Button { workspace.filterWorkloadStatus(status) } label: {
            HStack(spacing: 4) {
                Image(systemName: status?.symbol ?? "list.bullet").foregroundStyle(tint)
                Text(title).foregroundStyle(selected ? tint : palette.ink)
                Text(count.formatted()).monospacedDigit().foregroundStyle(palette.muted)
            }
            .font(.caption.weight(.medium))
            .fixedSize()
            .padding(.horizontal, 6).frame(minHeight: 26)
            .background(selected ? tint.opacity(0.14) : palette.surface, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? tint : palette.border, lineWidth: 1))
            .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(count.formatted())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopWorkloadStatus-" + (status?.rawValue ?? "all"))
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
        Text(StudioTranslations.lookup(label)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .frame(width: batchFilterLabelWidth, alignment: .leading)
            .accessibilityHidden(true)
    }

    private var batchFilterLabelWidth: CGFloat { StudioLanguage.preference.resolved() == .english ? 52 : 30 }

    private func batchStatusButton(_ status: DesktopBatchStatus?, count: Int? = nil) -> some View {
        let selected = workspace.batchStatusFilter == status
        let tint = status?.color(palette) ?? (selected ? palette.reference : palette.muted)
        let title: String = switch status {
        case .enabled: studioText("启用")
        case .paused: studioText("暂停")
        default: status?.title ?? studioText("全部")
        }
        return Button { workspace.filterBatchStatus(status) } label: {
            HStack(spacing: 4) {
                Image(systemName: status?.symbol ?? "list.bullet").accessibilityHidden(true)
                Text(title).fixedSize()
                if let count { Text(count.formatted()).monospacedDigit() }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6).frame(minHeight: 25)
            .background(tint.opacity(selected ? 0.17 : 0.08), in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? tint : .clear, lineWidth: 1.5))
            .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(status?.title ?? studioText("全部"))
        .accessibilityIdentifier("desktopBatchStatus-" + (status?.rawValue ?? "all"))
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
        let timeWidth: CGFloat = width < 310 ? 56 : 73
        let statusWidth: CGFloat = 34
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
            .width(nameWidth)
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
            table.id(workspace.batchMode)
                .onAppear { if let id = workspace.selection { proxy.scrollTo(id) } }
                .onChange(of: workspace.selection) { _, id in if let id { proxy.scrollTo(id) } }
        }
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
            TextField(studioText("命名空间名称"), text: $namespaceEntry).textFieldStyle(.roundedBorder)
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

    private func applyLabels() {
        workspace.applyLabels(labels)
        editingLabels = false
    }

    private func refresh(_ plan: RefreshPlan) async {
        guard let request = plan.request else { return }
        var source: CommandHistory.Source = loadedInitialResourceRequest ? .resourceBrowser : .backgroundRefresh
        loadedInitialResourceRequest = true
        repeat {
            let activeSource = source
            source = .backgroundRefresh
            if plan.repeats, let watch = DesktopWatchSource(request),
               await CommandHistory.$source.withValue(activeSource, operation: {
                   await workspace.watch(watch, revision: plan.revision)
               }) {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            }
            guard !Task.isCancelled, plan == refreshPlan else { return }
            await CommandHistory.$source.withValue(activeSource) { await workspace.load(request, revision: plan.revision) }
            guard plan.repeats else { return }
            do { try await Task.sleep(for: .seconds(12)) }
            catch { return }
        } while !Task.isCancelled && plan == refreshPlan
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
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        let frames = subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: .init(x: x, y: y), size: size)
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, frame.maxX)
            x = frame.maxX + spacing
            return frame
        }
        return (.init(width: widest, height: y + rowHeight), frames)
    }
}

struct DesktopResourceSidebar: View {
    static let width: CGFloat = 52

    @ObservedObject var workspace: DesktopWorkspace
    let openQuickCommands: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var showingCatalog = false
    @State private var catalogSearch = ""

    private var pins = DesktopSidebarPins()

    init(workspace: DesktopWorkspace, openQuickCommands: @escaping () -> Void) {
        self.workspace = workspace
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

    private func railIcon(_ symbol: String, selected: Bool, showsSelectionBackground: Bool = true) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? palette.reference : palette.muted)
            .frame(width: 36, height: 30)
            .background(selected && showsSelectionBackground ? palette.reference.opacity(0.15) : .clear,
                        in: .rect(cornerRadius: 6))
            .contentShape(.rect(cornerRadius: 6))
    }

    private func catalogButton(_ sections: [NavigationSection], selected: Bool) -> some View {
        Button {
            catalogSearch = ""
            showingCatalog = true
        } label: {
            railIcon("ellipsis", selected: selected || showingCatalog, showsSelectionBackground: false)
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
                Label(item.title, systemImage: item.symbol)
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
        .background(item.isSelected ? palette.reference.opacity(0.12) : .clear, in: .rect(cornerRadius: 5))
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
            if busy {
                let title = workspace.updatedAt == nil ? studioText("正在读取资源…") : studioText("正在刷新…")
                return .init(title: title, icon: "circle.dotted", tint: palette.muted)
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
            if !workspace.sessionsVisible || workspace.showingCommandHistory {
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
        .background(Color(nsColor: .windowBackgroundColor))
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
                    if busy && !reduceMotion {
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
        .disabled(busy)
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
                    Text(studioText(workspace.watching ? "实时更新" : "定时刷新"))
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
                DesktopLogView(session: session, colorMode: $colorMode, findRequest: workspace.logFindRequest,
                               searchFocusChanged: { workspace.logSearchFocused = $0 },
                               analyzeLog: workspace.shows(.aiAssistant) ? { text, lines in
                                   workspace.analyzeLog(session, text: text, selectedLines: lines)
                               } : nil,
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
                .disabled(workspace.readOnly)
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
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("复制命令并打开终端")) { if let command { open(command) } }
                    .disabled(command == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 540)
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
