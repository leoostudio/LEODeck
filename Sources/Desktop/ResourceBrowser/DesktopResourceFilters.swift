import AppKit
import SwiftUI

extension DesktopWorkspaceView {
    func filters(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if workspace.canNavigateBack {
                    let backTitle = studioText(workspace.returnsToPulse ? "返回概览" : "返回上一个资源")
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
                if workspace.kind.configurationKind == nil && workspace.connection != nil && !workspace.batchMode {
                    DesktopResourceCreationMenu(workspace: workspace, compact: width < 460)
                }
                DesktopInspectorToggle(workspace: workspace)
            }
            if width < 420, let title = configurationCreateTitle {
                HStack {
                    Spacer(minLength: 0)
                    configurationCreateButton(title)
                }
            }
            if let message = workspace.dialogs.configurationCreationMessage {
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
                    listFilterMenu()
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
            if workspace.additionalFilterCount > 0 { activeListFilters }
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
                    if workspace.usesPVCWorkbench, let filter = workspace.pvcFilter {
                        filterBadge(filter.title, title: studioText("筛选"), icon: "line.3.horizontal.decrease") {
                            workspace.togglePVCFilter(filter)
                        }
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
            DesktopResetFilters(action: workspace.resetListFilters)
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

    var batchArchiveButton: some View {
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
            if let connection = workspace.connection {
                if workspace.isBatchPage {
                    batchStatusFilters
                    DesktopBatchTimeZonePicker(workbench: workbench, connection: connection)
                        .id(connection.environmentScope)
                } else if workspace.kind == .pods {
                    statusFilters(DesktopPodState.allCases, counts: workspace.podStatusCounts, selected: workspace.podStatusFilters,
                                  resetID: "desktopClearPodStatusFilters", prefix: "desktopPodStatusFilter-") { state in
                        if let state { workspace.togglePodStatusFilter(state) } else { workspace.clearPodStatusFilters() }
                    }
                } else {
                    statusFilters(DesktopWorkloadStatus.states(for: workspace.kind), counts: workspace.workloadStatusCounts,
                                  selected: workspace.workloadStatusFilters, resetID: "desktopWorkloadStatus-all",
                                  prefix: "desktopWorkloadStatus-", action: workspace.filterWorkloadStatus)
                        .accessibilityIdentifier("desktopWorkloadStatusFilters")
                }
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

    private func statusFilters<State: ResourceFilterStatus>(_ states: [State], counts: [State: Int], selected: Set<State>,
                                                            resetID: String, prefix: String, action: @escaping (State?) -> Void) -> some View {
        let hidden = states.filter { counts[$0, default: 0] == 0 && !selected.contains($0) }
        return WorkloadFilterLayout {
            DesktopStatusFilterButton(title: studioText("全部状态"), symbol: "list.bullet", tint: palette.reference,
                                      count: counts.values.reduce(0, +), selected: selected.isEmpty, identifier: resetID) { action(nil) }
            ForEach(states.filter { !hidden.contains($0) }, id: \.self) { state in
                DesktopStatusFilterButton(title: state.title, symbol: state.symbol, tint: state.color(palette),
                                          count: counts[state, default: 0], selected: selected.contains(state),
                                          identifier: prefix + state.rawValue) { action(state) }
            }
            if !hidden.isEmpty {
                Menu(studioText("更多状态")) {
                    ForEach(hidden, id: \.self) { state in Button(state.title + " (0)") { action(state) } }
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
                matchOptions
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
                columnLayoutButton
            } label: {
                Label(studioText("列表选项"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .accessibilityLabel(studioText("列表选项"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var matchOptions: some View {
        Picker(studioText("匹配方式"), selection: $workspace.searchMode) {
            ForEach(DesktopSearchMode.allCases) { mode in Text(mode.title).tag(mode) }
        }
        Toggle(studioText("反向筛选"), isOn: $workspace.invertSearch)
    }

    @ViewBuilder private var labelAndMatchOptions: some View {
        Button(studioText("标签…")) {
            labels = workspace.labelSelector
            editingLabels = true
        }
        matchOptions
    }

    func clusterFilterMenu(scopeOptions: some View, hasScopeFilter: Bool) -> some View {
        let hasAdvancedFilter = hasScopeFilter || workspace.warningsOnly && workspace.kind != .events
            || workspace.invertSearch || workspace.searchMode != .contains
        let icon = !workspace.labelSelector.isEmpty ? "tag.fill"
            : hasAdvancedFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        return Menu {
            scopeOptions
            labelAndMatchOptions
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

    private var columnLayoutButton: some View {
        Button(studioText("列布局…")) {
            if let connection = workspace.connection {
                columnEdit = .init(connection: connection, kind: workspace.kind, columns: columns)
            }
        }.disabled(workspace.connection == nil)
    }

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
            columnLayoutButton
        }
        Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh)
    }

    private func listFilterMenu(workload: Bool = false) -> some View {
        let title = studioText(workload ? "筛选" : "列表选项")
        let count = workspace.additionalFilterCount
        return Menu {
            labelAndMatchOptions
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
            let icon = count > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
            if workload { Label(count > 0 ? title + " " + count.formatted() : title, systemImage: icon) }
            else { Label(title, systemImage: icon).labelStyle(.iconOnly) }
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
        let hint = value == title ? studioText("移除“\(title)”筛选") : studioText("移除“\(title)”筛选项“\(value)”")
        return Button(action: clear) {
            HStack(spacing: 5) {
                Label(value, systemImage: icon).lineLimit(1)
                Image(systemName: "xmark")
            }
        }
        .controlSize(.mini)
        .help(hint)
        .accessibilityLabel(hint)
    }

    func inventoryGuide(compact: Bool, hasMatches: Bool) -> some View {
        DesktopInventoryGuide(workspace: workspace, compact: compact, hasMatches: hasMatches) {
            if let title = configurationCreateTitle { configurationCreateButton(title) }
        }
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
                listFilterMenu()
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
                listFilterMenu()
            }
            if !workspace.usesResourceList { batchControls(width: width) }
        }
        .controlSize(.small)
    }

    func pvcListFooter(_ count: Int) -> some View {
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
        return DesktopStatusFilterButton(title: title, symbol: status?.symbol ?? "list.bullet", tint: status?.color(palette) ?? palette.reference,
                                  count: count, selected: status.map(workspace.batchStatusFilters.contains) ?? workspace.batchStatusFilters.isEmpty,
                                  identifier: "desktopBatchStatus-" + (status?.rawValue ?? "all")) { workspace.filterBatchStatus(status) }
    }

    private func applyLabels() {
        workspace.applyLabels(labels)
        editingLabels = false
    }
}

struct DesktopResetFilters: View {
    let action: () -> Void

    var body: some View {
        Button(studioText("清除全部筛选"), action: action)
            .buttonStyle(.link).font(.caption).fixedSize()
            .accessibilityIdentifier("desktopResetListFilters")
    }
}

struct DesktopInspectorToggle: View {
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        if workspace.canShowInspector {
            if workspace.panes.compactResourceLayout {
                if workspace.selectedRow != nil {
                    Button(studioText("查看详情")) { workspace.inspectSelection() }
                        .controlSize(.small)
                        .accessibilityIdentifier("desktopOpenCompactInspector")
                }
            } else {
                let title = studioText(workspace.isInspectorVisible ? "隐藏详情" : "显示详情")
                Button(action: workspace.toggleInspector) {
                    Label(title, systemImage: "sidebar.right").labelStyle(.iconOnly)
                }
                .controlSize(.small)
                .help(title).accessibilityLabel(title)
                .accessibilityIdentifier("desktopInspectorToggle")
            }
        }
    }
}

struct DesktopInventoryGuide<CreateAction: View>: View {
    @ObservedObject var workspace: DesktopWorkspace
    let compact: Bool
    let hasMatches: Bool
    @ViewBuilder let create: () -> CreateAction

    var body: some View {
        let state = workspace.resourceGuidanceState(hasMatches: hasMatches)
        if compact {
            VStack(alignment: .leading, spacing: 4) {
                DesktopInspectorGuidanceView(guide: workspace.kind.inspectorGuidance, state: state, compact: true,
                                              stateDetail: workspace.kind.inspectorGuidanceDetail(for: state))
                actions(state).controlSize(.small).padding(.leading, 12)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        } else {
            switch state {
            case .loading: ProgressView(studioText("正在读取资源…"))
            case .permissionDenied(let error), .unavailable(let error):
                let parts = error.split(separator: "\n", maxSplits: 1)
                ContentUnavailableView {
                    Label(parts.first.map(String.init) ?? studioText("读取失败"), systemImage: "exclamationmark.triangle")
                } description: {
                    if let detail = parts.dropFirst().first { Text(String(detail)).textSelection(.enabled) }
                } actions: { actions(state) }
            case .empty:
                ContentUnavailableView {
                    Label(studioText("暂无资源"), systemImage: "tray")
                } actions: { actions(state) }
            case .filtered:
                ContentUnavailableView(studioText("没有符合筛选的资源"), systemImage: "line.3.horizontal.decrease.circle")
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private func actions(_ state: DesktopInspectorGuidanceState) -> some View {
        switch state {
        case .permissionDenied, .unavailable: Button(studioText("重试"), action: workspace.refresh)
        case .empty: create()
        default: EmptyView()
        }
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

private protocol ResourceFilterStatus: Hashable, RawRepresentable where RawValue == String {
    var title: String { get }
    var symbol: String { get }
    func color(_ palette: WorkbenchPalette) -> Color
}

extension DesktopPodState: ResourceFilterStatus {}
extension DesktopWorkloadStatus: ResourceFilterStatus {}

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
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width > width ? subview.sizeThatFits(.init(width: width, height: nil)) : ideal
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
            let height = row.map(\.height).max() ?? 0
            let frames = row.map { size in
                let frame = CGRect(origin: .init(x: x, y: y + (height - size.height) / 2), size: size)
                widest = max(widest, frame.maxX)
                x = frame.maxX + spacing
                return frame
            }
            y += height + spacing
            return frames
        }
        return (.init(width: widest, height: y - spacing), frames)
    }
}
