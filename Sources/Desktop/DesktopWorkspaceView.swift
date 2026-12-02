import AppKit
import SwiftUI

struct DesktopWorkspaceView: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    let configureKubectl: () -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage("desktop.favoriteResourceTypes") private var storedFavorites = ""
    @AppStorage("desktop.showResourceStatus") private var showStatus = true
    @AppStorage("desktop.showResourceDetails") private var showDetails = true
    @AppStorage("desktop.showResourceAge") private var showAge = true
    @FocusState private var resourceSearchFocused: Bool
    @FocusState private var resourceTableFocused: Bool
    @State private var labels = ""
    @State private var editingLabels = false
    @State private var namespaceEntry = ""
    @State private var columnEdit: ColumnEdit?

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

    private var favorites: DesktopResourceFavorites { .init(storedFavorites) }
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
                    workspace.hideInspector()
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
            await workspace.loadNamespaces(for: workspace.connection)
        }
        .task(id: workspace.shows(.moreResources) ? workspace.connection : nil) { [connection = workspace.connection] in
            await workspace.discover(for: connection)
        }
        .task(id: refreshPlan) { await refresh(refreshPlan) }
        .task(id: refreshPlan) {
            let plan = refreshPlan
            guard let request = plan.request, request.kind == .pods else { return }
            repeat {
                await workspace.loadMetrics(request, revision: plan.revision)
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
                guard !workbench.isReadOnly(action.connection), workspace.connection == action.connection else { return }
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
        if workspace.showingPulse {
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
                if workspace.kind.group != .discovered {
                    Button { toggleFavorite(workspace.kind) } label: {
                        Image(systemName: favorites.contains(workspace.kind) ? "star.fill" : "star")
                    }
                    .buttonStyle(.borderless)
                    .help(studioText("切换资源收藏"))
                    .accessibilityLabel(favorites.contains(workspace.kind) ? studioText("移出收藏") : studioText("添加到收藏"))
                } else if case .discovered(let api) = workspace.kind {
                    Text(api.groupVersion).font(.caption.monospaced()).foregroundStyle(palette.reference)
                        .lineLimit(1).help(api.groupVersion)
                }
                Spacer()
                if workspace.readOnly {
                    Label(studioText("只读模式"), systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("desktopReadOnlyStatus")
                }
                if workspace.kind.clusterScoped {
                    Text(studioText("集群级")).font(.caption).foregroundStyle(.secondary)
                }
                if workspace.compactResourceLayout, workspace.selectedRow != nil {
                    Button(studioText("查看详情")) { workspace.inspectSelection() }
                        .controlSize(.small)
                        .accessibilityIdentifier("desktopOpenCompactInspector")
                }
            }
            let filterLayout = width < 460
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            filterLayout {
                resourceSearchField
                resourceFilterOptions
            }
            .controlSize(.small)
            batchControls(width: width)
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
            TextField(studioText("筛选名称"), text: $workspace.search)
                .textFieldStyle(.plain)
                .focused($resourceSearchFocused)
                .onSubmit {
                    if let row = workspace.visibleRows.first {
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
        .frame(minWidth: 110)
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
            Menu(studioText("批量操作") + " (" + workspace.batchMarks.count.formatted() + ")") {
                ForEach(BatchAction.allCases.filter { $0.supports(workspace.kind) }) { action in
                    Button(action.title) { workspace.presentBatch(action) }
                }
            }
            .disabled(workspace.batchMarks.isEmpty).accessibilityIdentifier("desktopBatchActions")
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
                ContentUnavailableView {
                    Label(missingKubectl ? studioText("未找到 kubectl") : studioText("未连接集群"), systemImage: "server.rack")
                } description: {
                    Text(workbench.kubeconfigIssue ?? studioText("在工具栏选择 Context，或在设置中指定 kubeconfig。"))
                } actions: {
                    if missingKubectl {
                        Button(studioText("配置 kubectl 路径…"), action: configureKubectl)
                            .accessibilityIdentifier("desktopConfigureKubectl")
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
        let showNamespace = workspace.namespace == .all && !workspace.kind.clusterScoped
        let available = columns.filter { $0.visible && ($0.kind != .namespace || showNamespace) }
        let layout = DesktopColumnLayout.fitting(available, width: width, batchMode: workspace.batchMode)
        let fallbackStatus = available.contains { $0.kind == .status } && !layout.columns.contains { $0.kind == .status }
        return Table(rows, selection: Binding(get: { workspace.selection }, set: { selection in
            guard workspace.selection != selection else { return }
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
                    .accessibilityLabel(studioText("标记") + " " + row.name)
                }
                .width(DesktopColumnLayout.batchColumnWidth)
            }
            TableColumn(Text(studioText("名称")), sortUsing: DesktopTableSort()) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                    if fallbackStatus, !row.status.isEmpty {
                        resourceStatus(row, lineLimit: 2)
                    }
                }
            }
            .width(min: max(DesktopColumnLayout.minimumNameWidth, layout.nameWidth - 24),
                   ideal: layout.nameWidth, max: layout.nameWidth)
            TableColumnForEach(layout.columns) { item in
                resourceColumn(item)
            }
        }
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
                    Button("Describe") {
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

    private func toggleFavorite(_ kind: DesktopResourceKind) {
        storedFavorites = favorites.toggling(kind)
    }

    private func applyLabels() {
        workspace.applyLabels(labels)
        editingLabels = false
    }

    private func refresh(_ plan: RefreshPlan) async {
        guard let request = plan.request else { return }
        repeat {
            if plan.repeats, let source = DesktopWatchSource(request),
               await workspace.watch(source, revision: plan.revision) {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            }
            guard !Task.isCancelled, plan == refreshPlan else { return }
            await workspace.load(request, revision: plan.revision)
            guard plan.repeats else { return }
            do { try await Task.sleep(for: .seconds(12)) }
            catch { return }
        } while !Task.isCancelled && plan == refreshPlan
    }

}

struct DesktopResourceSidebar: View {
    @ObservedObject var workspace: DesktopWorkspace
    let openQuickCommands: () -> Void
    let openResourceFinder: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("desktop.favoriteResourceTypes") private var storedFavorites = ""
    @AppStorage(DesktopResourceSearchHistory.storageKey) private var resourceSearchHistory = Data()
    @State private var pendingSearch: DesktopResourceSearchHistory.Entry?

    private struct NavigationItem: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var resource: DesktopResourceKind? = nil
        var isSelected: Bool? = nil
        var isEnabled = true
        let activate: () -> Void
    }

    private struct NavigationSection: Identifiable {
        let id: String
        let items: [NavigationItem]

        var title: String { StudioTranslations.lookup(id) }
    }

    private var favorites: DesktopResourceFavorites { .init(storedFavorites) }
    private var visibleFavorites: [DesktopResourceKind] { favorites.kinds.filter { workspace.showsResource($0) } }
    private var visibleGroups: [DesktopResourceGroup] {
        DesktopResourceGroup.allCases.filter { workspace.showsResourceGroup($0) }
    }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var compact: Bool { workspace.sidebarMode == .icons }
    private var shortcuts: [DesktopResourceKind] {
        [.pods, .deployments, .services, .nodes, .events].filter { workspace.showsResource($0) && !favorites.contains($0) }
    }
    private var selectedKind: DesktopResourceKind? {
        workspace.showingPulse || workspace.rbacSubjectRequest != nil || workspace.auxiliaryPage != nil ? nil : workspace.kind
    }

    private var navigationSections: [NavigationSection] {
        let favorites = self.favorites
        let visibleFavorites = self.visibleFavorites
        var sections: [NavigationSection] = []
        if !visibleFavorites.isEmpty {
            sections.append(NavigationSection(id: "收藏", items: visibleFavorites.map(resourceItem)))
        }
        for group in visibleGroups {
            var items = DesktopResourceKind.allCases.filter { $0.group == group && !favorites.contains($0) }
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
                if case .discovered = workspace.kind { items.append(resourceItem(workspace.kind)) }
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
        NavigationItem(id: "desktopResource-" + kind.rawValue, title: kind.title, symbol: kind.symbol,
                       resource: kind, isSelected: selectedKind == kind) { workspace.setKind(kind) }
    }

    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if compact {
                        iconSidebar.frame(width: 52).transition(.opacity)
                    } else {
                        expandedSidebar.frame(minWidth: 165).transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                resourceFinderButton
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
            .animation(PanelMotion.feedback(reduceMotion), value: compact)
        }
        .accessibilityIdentifier("desktopResourceSidebar")
        .onChange(of: workspace.connection) { workspace.resourceFinder = nil }
        .onChange(of: workspace.namespace) { workspace.resourceFinder = nil }
        .onChange(of: workspace.resourceFinder?.id) { previous, _ in
            guard previous != nil, let pendingSearch else { return }
            if let data = DesktopResourceSearchHistory.dataByRecording(pendingSearch.query, in: pendingSearch.context,
                                                                       from: resourceSearchHistory) {
                resourceSearchHistory = data
            }
            self.pendingSearch = nil
        }
    }

    private var resourceFinderButton: some View {
        Button(action: openResourceFinder) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
                if !compact { Text(studioText("查找资源…")) }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: compact ? .center : .leading)
            .padding(.horizontal, compact ? 0 : 8)
            .glassEffect(.regular.interactive(), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(workspace.connection == nil)
        .accessibilityLabel(studioText("查找资源"))
        .accessibilityIdentifier("desktopResourceFinderButton")
        .help(studioText("查找资源"))
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .popover(item: $workspace.resourceFinder, arrowEdge: .trailing) { scope in
            DesktopResourceFinder(connection: scope.connection, workspaceNamespace: scope.namespace,
                                  namespaces: workspace.connection == scope.connection ? workspace.namespaces : [],
                                  historyData: $resourceSearchHistory, updateSearch: { query in
                pendingSearch = .init(context: DesktopContextKey(scope.connection), query: query)
            }) { row in
                workspace.inspectFoundResource(row, in: scope.connection, workspaceNamespace: scope.namespace)
            }
        }
    }

    private var expandedSidebar: some View {
        List(selection: Binding<DesktopResourceKind?>(get: { selectedKind }, set: {
            if let kind = $0, kind != selectedKind { workspace.setKind(kind) }
        })) {
            ForEach(navigationSections) { section in
                Section(section.title) { ForEach(section.items) { sidebarRow($0) } }
            }
        }
        .listStyle(.sidebar)
    }

    private var iconSidebar: some View {
        let visibleFavorites = self.visibleFavorites
        let shortcuts = self.shortcuts
        let firstThreeKinds = (visibleFavorites + shortcuts).prefix(3)

        return ScrollView {
            VStack(spacing: 3) {
                ForEach(visibleFavorites) { compactRow($0, usesLargerIcon: firstThreeKinds.contains($0)) }
                if !visibleFavorites.isEmpty && !shortcuts.isEmpty { Divider().padding(.vertical, 3) }
                ForEach(shortcuts) { compactRow($0, usesLargerIcon: firstThreeKinds.contains($0)) }
                Divider().padding(.vertical, 3)
                moreNavigation
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
    }

    private var moreNavigation: some View {
        let directlyAvailable = shortcuts + visibleFavorites
        let active = selectedKind.map { !directlyAvailable.contains($0) } ?? true
        return Menu {
            ForEach(navigationSections) { section in
                Section(section.title) { ForEach(section.items) { navigationMenuItem($0) } }
            }
        } label: {
            DesktopSidebarIcon(symbol: "ellipsis", selected: active)
                .frame(width: 34, height: 30)
                .background(active ? palette.reference.opacity(0.15) : .clear, in: .rect(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .fixedSize()
        .accessibilityLabel(studioText("全部导航"))
        .accessibilityIdentifier("desktopSidebarMore")
        .help(studioText("全部导航"))
    }

    private func navigationMenuItem(_ item: NavigationItem) -> some View {
        Group {
            if let isSelected = item.isSelected {
                Toggle(isOn: Binding(get: { isSelected }, set: { _ in item.activate() })) {
                    Label(item.title, systemImage: item.symbol)
                }
            } else {
                Button(action: item.activate) { Label(item.title, systemImage: item.symbol) }
            }
        }
        .disabled(!item.isEnabled)
        .accessibilityIdentifier(item.id)
    }

    private func sidebarRow(_ item: NavigationItem) -> some View {
        let selected = item.isSelected == true
        let label = Label {
            Text(item.title).lineLimit(1)
        } icon: {
            DesktopSidebarIcon(symbol: item.symbol, selected: selected)
        }
        return Group {
            if let resource = item.resource {
                label.tag(resource).contextMenu { favoriteAction(resource) }
            } else {
                Button(action: item.activate) { label }
                    .buttonStyle(.plain)
            }
        }
        .disabled(!item.isEnabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(item.id)
    }

    private func compactRow(_ kind: DesktopResourceKind, usesLargerIcon: Bool) -> some View {
        let active = selectedKind == kind
        let unselectedTint = usesLargerIcon ? Color(white: scheme == .dark ? 0.74 : 0.40) : nil
        return Button { workspace.setKind(kind) } label: {
            DesktopSidebarIcon(symbol: kind.symbol, selected: active, unselectedTint: unselectedTint)
                .font(.system(size: usesLargerIcon ? 18 : 15, weight: active ? .semibold : .regular))
                .frame(width: 34, height: 30)
                .background(active ? palette.reference.opacity(0.15) : .clear, in: .rect(cornerRadius: 6))
                .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("desktopResource-" + kind.rawValue)
        .help(kind.title)
        .contextMenu { favoriteAction(kind) }
    }

    @ViewBuilder private func favoriteAction(_ kind: DesktopResourceKind) -> some View {
        if kind.group != .discovered {
            Button(favorites.contains(kind) ? studioText("移出收藏") : studioText("添加到收藏")) {
                storedFavorites = favorites.toggling(kind)
            }
        }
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
        !workspace.showingPulse && workspace.auxiliaryPage == nil && workspace.xrayRequest == nil &&
            workspace.rbacSubjectRequest == nil && !workspace.sessionPaneExpanded &&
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

private struct DesktopSidebarIcon: View {
    let symbol: String
    let selected: Bool
    var unselectedTint: Color? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        // The focused macOS list selection has a stronger background than an icon-only selection.
        let selectedTint = prominence == .increased ? Color(red: 0.90, green: 0.95, blue: 1) : palette.reference
        Image(systemName: symbol).foregroundStyle(selected ? selectedTint : (unselectedTint ?? palette.muted))
    }
}

private struct DesktopResourceFavorites {
    let kinds: [DesktopResourceKind]

    init(_ stored: String) {
        kinds = stored.split(separator: ",").compactMap { DesktopResourceKind(rawValue: String($0)) }
    }

    func contains(_ kind: DesktopResourceKind) -> Bool { kinds.contains(kind) }

    func toggling(_ kind: DesktopResourceKind) -> String {
        let updated = contains(kind) ? kinds.filter { $0 != kind } : kinds + [kind]
        return updated.map(\.rawValue).joined(separator: ",")
    }
}

struct DesktopInspectorPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    var backToResources: (() -> Void)? = nil
    @FocusState private var backFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if let backToResources {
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

    @ViewBuilder private func content(width: CGFloat) -> some View {
        if backToResources != nil || !workspace.compactResourceLayout {
            if let row = workspace.foundResource, let connection = workspace.connection {
                DesktopInspector(workspace: workspace, row: row, connection: connection, width: width, isListSelection: false)
                    .id("found:" + row.id)
            } else if let request = workspace.xrayRequest {
                if let row = workspace.xrayRow {
                    DesktopInspector(workspace: workspace, row: row, connection: request.connection, width: width, isListSelection: false)
                        .id(row.id)
                } else if let issue = workspace.xrayIssue {
                    Text(issue).textSelection(.enabled).padding(12)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else if !workspace.showingPulse, workspace.rbacSubjectRequest == nil, workspace.auxiliaryPage == nil,
                      let row = workspace.selectedRow, let connection = workspace.connection {
                DesktopInspector(workspace: workspace, row: row, connection: connection, width: width)
                    .id(row.id)
            } else {
                ContentUnavailableView(studioText("选择资源"), systemImage: "sidebar.right",
                                       description: Text(studioText("在列表中选中一条资源查看详情。")))
            }
        }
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
                               searchFocusChanged: { workspace.logSearchFocused = $0 })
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
