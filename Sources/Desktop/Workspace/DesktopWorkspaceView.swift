import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    let openToolsSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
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
        return workbench.preferences.resourceColumns?.first {
            $0.scope == DesktopContextKey(connection) && $0.resource == DesktopColumnLayout.resourceKey(workspace.kind)
        }?.columns ?? defaultColumns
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

    private var showingCompactDetails: Bool {
        workspace.compactResourceLayout && workspace.isInspectorVisible
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            resourceArea
                .opacity(showingCompactDetails ? 0 : 1)
                .accessibilityHidden(showingCompactDetails)
                .allowsHitTesting(!showingCompactDetails)
            if showingCompactDetails {
                DesktopInspectorPane(workspace: workspace, backToResources: {
                    workspace.compactInspectorOpen = false
                    if workspace.xrayRequest == nil { resourceTableFocused = true }
                })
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if workspace.canNavigateBack {
                    Button { workspace.navigateBack() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel(studioText("返回上一个资源"))
                        .accessibilityIdentifier("desktopRelationBack")
                        .help(studioText("返回上一个资源"))
                }
                Text(workspace.kind.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(workspace.kind.title)
                    .accessibilityAddTraits(.isHeader)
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
                if workspace.usesResourceList && workspace.connection != nil {
                    let count = workspace.visibleResourceCount.formatted()
                    Text(count).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("资源数量：\(count)"))
                }
                if workspace.compactResourceLayout, workspace.selectedRow != nil {
                    Button(studioText("查看详情")) { workspace.inspectSelection() }
                        .controlSize(.small)
                        .accessibilityIdentifier("desktopOpenCompactInspector")
                }
            }
            if workspace.usesResourceList {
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

    private var resourceSearchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(workspace.usesResourceList ? studioText("筛选 \(workspace.kind.title)") : studioText("筛选名称"), text: $workspace.search)
                .textFieldStyle(.plain)
                .focused($resourceSearchFocused)
                .onSubmit {
                    if let row = workspace.visibleRows.first {
                        workspace.dismissRelationInspection()
                        workspace.selection = row.id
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
            Picker(studioText("列表副标题"), selection: $subtitleLabel) {
                Text(studioText("状态摘要")).tag("")
                ForEach(subtitleLabelKeys, id: \.self) { key in Text(key).tag(key) }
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
            resourceTable(rows, width: width)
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
                                    ? studioText("暂无资源") : studioText("没有符合筛选的资源"),
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                        }
                    }
                }
        }
    }

    private func resourceTable(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        let usesResourceList = workspace.usesResourceList
        let showNamespace = workspace.namespace == .all && !workspace.kind.clusterScoped
        let available = columns.filter { $0.visible && ($0.kind != .namespace || showNamespace) }
        let layout = DesktopColumnLayout.fitting(usesResourceList ? [] : available, width: width, batchMode: workspace.batchMode)
        let fallbackStatus = available.contains { $0.kind == .status } && !layout.columns.contains { $0.kind == .status }
        let columnIdentity = [usesResourceList ? "list" : "table", workspace.batchMode ? "batch" : "single"]
            + layout.columns.map(\.id)
        let table = Table(rows, selection: Binding(get: { workspace.selection }, set: { selection in
            guard workspace.selection != selection else { return }
            if selection == nil, workspace.relationInspection != nil, let current = workspace.selection,
               !rows.contains(where: { $0.id == current }) { return }
            workspace.dismissRelationInspection()
            workspace.dismissFoundResource()
            workspace.selection = selection
        }), sortOrder: $workspace.sortOrder) {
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
                if usesResourceList {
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
        .tableStyle(.inset(alternatesRowBackgrounds: !usesResourceList))
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) {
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
        }
        .onKeyPress(.return) {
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

    private func resourceListCell(_ row: DesktopResourceRow, showNamespace: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
            HStack(spacing: 5) {
                if let value = row.labels[subtitleLabel] {
                    Text("\(subtitleLabel)=\(value)").fontDesign(.monospaced)
                        .lineLimit(1).help("\(subtitleLabel)=\(value)")
                } else {
                    if !row.status.isEmpty { resourceStatus(row) }
                    if row.pod != nil {
                        Text(studioText("重启 \(row.restarts.formatted())")).fixedSize()
                    } else if row.status.isEmpty && !row.summary.isEmpty {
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
        let minimumWidth = item.kind == .status ? item.preferredWidth : 50
        return TableColumn(Text(item.title), sortUsing: DesktopTableSort(column: item)) { (row: DesktopResourceRow) in
            columnCell(item, row: row)
        }
        .width(min: minimumWidth, ideal: item.preferredWidth, max: item.preferredWidth)
    }

    @ViewBuilder private func columnCell(_ item: DesktopResourceColumn, row: DesktopResourceRow) -> some View {
        switch item.kind {
        case .namespace: columnText(row.namespace).foregroundStyle(palette.reference)
        case .status:
            if row.status.isEmpty { columnText(nil) }
            else { resourceStatus(row) }
        case .ready: columnText(row.ready)
        case .restarts: columnText(row.restarts.formatted())
        case .node: columnText(row.node).foregroundStyle(palette.reference)
        case .cpu: columnText(workspace.metrics(for: row)?.total.cpu)
        case .memory: columnText(workspace.metrics(for: row)?.total.memory)
        case .summary: columnText(row.summary)
        case .created: columnText(row.created)
        case .field: columnText(item.path.flatMap(row.tableField))
        }
    }

    private func resourceStatus(_ row: DesktopResourceRow, lineLimit: Int = 1) -> some View {
        StudioStatusLabel(row.presentationStatus)
            .lineLimit(lineLimit)
            .help(row.presentationStatus.title)
    }

    private func columnText(_ raw: String?) -> some View {
        let text = raw.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        return Text(text).lineLimit(1).help(text)
    }

    @ViewBuilder private func configurationEditor(_ edit: DesktopConfigurationEdit) -> some View {
        if let scope = workbench.lookupScope(for: edit.connection.context, namespace: edit.reference.namespace) {
            KubernetesConfigurationEditor(model: workbench, resource: edit.resource, scope: scope,
                expectedUID: edit.reference.uid, startsInYAML: edit.startsInYAML, validateScope: {
                    workspace.configurationIsCurrent(edit) && scope.connection == edit.connection
                },
                back: { workspace.configurationEdit = nil },
                onCompleted: {
                    let target = MaintenanceTarget(connection: edit.connection, resource: edit.reference)
                    workspace.maintenance.record(studioText("编辑配置"), target: target, detail: studioText("已保存"), failed: false)
                    workspace.maintenance.workloadChanged.send(target)
                    workspace.configurationEdit = nil
                })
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
                              aliases: kind.aliases + [kind.rawValue], isSelected: selectedKind == kind) {
            workspace.setKind(kind)
        }
    }

    var body: some View {
        let sections = navigationSections
        let items = sections.flatMap(\.items)
        let pinned = pins.ids.compactMap { id in items.first { $0.id == id } }
        let workloads = DesktopSidebarPins.workloads.map(resourceItem)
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
                .onChange(of: pinned.map(\.id)) { previous, current in
                    if current.contains(where: { !previous.contains($0) }) {
                        proxy.scrollTo("desktopSidebarMore", anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("desktopResourceSidebar")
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

    static let workloads: [DesktopResourceKind] = [.pods, .deployments, .replicasets, .jobs, .cronjobs]
    static let configuration: [DesktopResourceKind] = [.configmaps, .secrets]
    static let permanentKinds = Set(workloads + configuration)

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
            commandHistoryButton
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
            Text(workspace.kind.title).fontWeight(.medium)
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
                            .tag(Optional(session.id))
                    }
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                Spacer()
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
                               analyzeLog: { text, selected in workspace.analyzeLog(session, text: text, selected: selected) })
                    .id(session.id)
            }
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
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
