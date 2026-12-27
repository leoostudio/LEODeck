import SwiftUI

extension DesktopResourceKind {
    func clusterTint(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .nodes: palette.network
        case .namespaces: palette.reference
        case .events: palette.reference
        case .horizontalpodautoscalers: palette.configuration
        default: palette.muted
        }
    }
}

private enum DesktopClusterFilter: String, CaseIterable, Identifiable {
    case all, ready, notReady, cordoned, active, terminating, quota, warning, normal, repeated, healthy, limited, missing
    var id: Self { self }
    var title: String {
        switch self {
        case .all: studioText("全部")
        case .ready: studioText("就绪")
        case .notReady: studioText("未就绪")
        case .cordoned: studioText("禁止调度")
        case .active: studioText("活跃")
        case .terminating: studioText("终止中")
        case .quota: studioText("配额临界")
        case .warning: "Warning"
        case .normal: "Normal"
        case .repeated: studioText("重复告警")
        case .healthy: studioText("正常")
        case .limited: studioText("副本受限")
        case .missing: studioText("指标缺失")
        }
    }

    var symbol: String {
        switch self {
        case .all: "list.bullet"
        case .ready, .active, .healthy: DesktopPodState.ready.symbol
        case .notReady, .missing: DesktopPodState.failure.symbol
        case .cordoned: "pause.circle"
        case .terminating: DesktopPodState.terminating.symbol
        case .quota: "gauge.with.dots.needle.67percent"
        case .warning, .limited: DesktopPodState.unready.symbol
        case .normal: "info.circle"
        case .repeated: "repeat.circle"
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .all, .normal: palette.reference
        case .ready, .active, .healthy: palette.positive
        case .notReady, .missing: palette.critical
        case .terminating: palette.muted
        case .cordoned, .quota, .warning, .repeated, .limited: palette.warning
        }
    }
}

struct DesktopClusterWorkbench<FilterMenu: View>: View {
    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    let connection: DesktopConnection
    let searchFocus: FocusState<Bool>.Binding
    let listFocus: FocusState<Bool>.Binding
    let filterMenu: (AnyView, Bool) -> FilterMenu
    @Environment(\.colorScheme) private var scheme
    @State private var filter = Filter.all
    @State private var window = 60
    @State private var namespace = ""
    @State private var pool = ""
    @State private var creation = false
    @AppStorage("desktop.clusterEventTimeline") private var timeline = true

    private typealias Filter = DesktopClusterFilter

    private var kind: DesktopResourceKind { workspace.kind }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var tint: Color { kind.clusterTint(palette) }
    private var data: DesktopClusterSupplement? { workspace.clusterData }

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.periodic(from: .now, by: 15)) { clock in
                let width = geometry.size.width
                let candidates = scopedRows(now: clock.date)
                let selected = statusFilter.wrappedValue
                let rows = candidates.filter { matches($0, filter: selected) }
                let page = workspace.shows(.aiAssistant) ? DesktopClusterPage(
                    identity: workspace.inventoryAccess.identity, kind: kind, namespace: workspace.namespace,
                    revision: workspace.revision, ids: rows.map(\.id), status: selected.rawValue,
                    eventWindow: kind == .events ? window : 0, scope: kind == .nodes ? pool : namespace,
                    filtered: selected != .all || !namespace.isEmpty || !pool.isEmpty || (kind == .events && window != 0),
                    allStatuses: selected == .all, poolSelected: !pool.isEmpty) : nil
                VStack(spacing: 0) {
                    header(rows, candidates: candidates, width: width)
                    Divider()
                    if workspace.panes.compactResourceLayout, workspace.selectedRow == nil || rows.isEmpty {
                        DesktopInventoryGuide(workspace: workspace, compact: true, hasMatches: !rows.isEmpty) { EmptyView() }
                    }
                    inventory(rows, width: width, now: clock.date)
                }
                .onChange(of: workspace.request) { workspace.reconcileClusterSelection(rows.map(\.id)) }
                .onChange(of: page, initial: true) { _, value in workspace.aiFocus.clusterList = value }
                .onChange(of: workspace.aiFocus.filterRequest) { _, request in
                    guard let request else { return }
                    workspace.aiFocus.filterRequest = nil
                    guard request.page == page else { return }
                    switch request.filter {
                    case .reset:
                        resetFilters()
                        if kind == .events { window = 0 }
                        workspace.resetListFilters()
                    case .pool(let name): pool = name
                    case .notReady: statusFilter.wrappedValue = .notReady
                    case .quota: statusFilter.wrappedValue = .quota
                    case .terminating: statusFilter.wrappedValue = .terminating
                    case .limited: statusFilter.wrappedValue = .limited
                    case .missing: statusFilter.wrappedValue = .missing
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopClusterWorkbench-" + kind.rawValue)
        .onChange(of: connection) { resetFilters(); creation = false }
        .onChange(of: workspace.namespace) { resetFilters() }
        .onChange(of: workspace.menuBarRouteRevision) { resetFilters(); window = 60 }
        .sheet(isPresented: $creation) {
            DesktopClusterNamespaceCreationSheet(connection: connection, workspace: workspace, workbench: workbench,
                                                 created: resetFilters)
        }
    }

    private func resetFilters() {
        filter = .all
        namespace = ""
        pool = ""
    }

    private var backTitle: String {
        studioText(workspace.returnsToPulse ? "返回概览" : "返回上一个资源")
    }

    private func header(_ rows: [DesktopResourceRow], candidates: [DesktopResourceRow], width: CGFloat) -> some View {
        let inlineCreation = width >= 420
        let inlineEventMode = width >= 460
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                if workspace.canNavigateBack {
                    Button(action: workspace.navigateBack) { Image(systemName: "chevron.left") }
                        .accessibilityLabel(backTitle).help(backTitle)
                        .accessibilityIdentifier("desktopRelationBack")
                }

                Text(kind.navigationTitle)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(kind.navigationTitle)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                if workspace.updatedAt != nil {
                    let count = rows.count.formatted()
                    let total = workspace.rows.count.formatted()
                    let title = count == total ? studioText("\(total) 个资源") : studioText("显示 \(count) / \(total) 个资源")
                    Text(title).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).help(title)
                        .accessibilityLabel(studioText("资源数量：\(count)"))
                }

                Spacer(minLength: 5)
                if workspace.readOnly {
                    Image(systemName: "lock").font(.caption).foregroundStyle(.secondary)
                        .help(studioText("只读模式")).accessibilityLabel(studioText("只读模式"))
                        .accessibilityIdentifier("desktopReadOnlyStatus")
                }
                if inlineCreation && workspace.canCreateClusterNamespace {
                    createNamespaceButton
                }
                if kind == .horizontalpodautoscalers {
                    DesktopResourceCreationMenu(workspace: workspace, compact: width < 460)
                }
                DesktopInspectorToggle(workspace: workspace)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("desktopClusterTitleBar")

            if !inlineCreation && workspace.canCreateClusterNamespace {
                createNamespaceButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    DesktopResourceSearchField(prompt: studioText("筛选 \(kind.navigationTitle)"),
                                               search: $workspace.search, focus: searchFocus, minimumWidth: 85) {
                        if let first = rows.first { select(first, show: true) }
                    }
                    filterMenu(AnyView(scopeOptions), !namespace.isEmpty || !pool.isEmpty)
                    if kind == .events && inlineEventMode { eventMode }
                }
                if kind == .events {
                    HStack(spacing: 6) {
                        eventWindow
                        if !inlineEventMode { eventMode }
                    }
                }
                statusFilters(candidates)
                if isClusterFiltered(noMatches: rows.isEmpty) {
                    HStack(spacing: 6) {
                        Text(filterSummary)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        DesktopResetFilters {
                            resetFilters()
                            if kind == .events { window = 0 }
                            workspace.resetListFilters()
                        }
                    }
                }
            }
            .controlSize(.small)

            if workspace.resourceSearch.isInvalid {
                Label(studioText("无效的正则表达式"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
                    .accessibilityIdentifier("desktopFilterError")
            } else if let issue = workspace.navigationIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(palette.warning)
                    .lineLimit(2).help(issue)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private var createNamespaceButton: some View {
        let title = studioText("新建命名空间")
        return Button {
            creation = true
        } label: {
            Label(title, systemImage: "plus").fixedSize()
        }
        .buttonStyle(.borderedProminent).controlSize(.small)
        .help(title)
        .accessibilityIdentifier("desktopClusterCreateNamespace")
    }

    private var eventMode: some View {
        Picker(studioText("事件视图"), selection: $timeline) {
            Text(studioText("时间线")).tag(true)
            Text(studioText("表格")).tag(false)
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
        .accessibilityIdentifier("desktopClusterEventView")
    }

    private var eventWindow: some View {
        Picker(studioText("事件时间"), selection: $window) {
            Text(studioText("最近 15 分钟")).tag(15)
            Text(studioText("最近 1 小时")).tag(60)
            Text(studioText("全部时间")).tag(0)
        }
        .labelsHidden().pickerStyle(.menu).fixedSize()
        .accessibilityIdentifier("desktopClusterEventWindow")
    }

    private func statusFilters(_ rows: [DesktopResourceRow]) -> some View {
        let selection = statusFilter
        return WorkloadFilterLayout {
            ForEach(filterChoices) { choice in
                DesktopStatusFilterButton(title: choice.title, symbol: choice.symbol,
                                          tint: choice.color(palette),
                                          count: choice == .quota && data?.quotasByNamespace == nil
                                            ? nil : rows.count { matches($0, filter: choice) },
                                          selected: selection.wrappedValue == choice,
                                          identifier: "desktopClusterStatusFilter-" + choice.rawValue) {
                    selection.wrappedValue = selection.wrappedValue == choice ? .all : choice
                }
                .help(choice == .quota ? studioText("Pod 配额 ≥ 75%") : choice.title)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
        .accessibilityIdentifier("desktopClusterStatusFilter")
    }

    private var filterChoices: [Filter] {
        switch kind {
        case .nodes: [.all, .ready, .notReady, .cordoned]
        case .namespaces: [.all, .active, .terminating, .quota]
        case .events: [.all, .warning, .normal, .repeated]
        default: [.all, .healthy, .limited, .missing]
        }
    }

    private func eventInRange(_ row: DesktopResourceRow, now: Date) -> Bool {
        if namespace == "@cluster" {
            guard row.eventDetail?.target?.kind.clusterScoped == true else { return false }
        } else if !namespace.isEmpty && namespace != row.namespace { return false }
        if window == 0 { return true }
        guard let date = row.eventDetail?.lastObserved else { return true }
        return now.timeIntervalSince(date) <= Double(window) * 60
    }

    private func nodePool(_ row: DesktopResourceRow) -> String {
        row.guidanceNodePool
    }

    private func nearQuota(_ row: DesktopResourceRow) -> Bool {
        data?.quotasByNamespace?[row.reference.name]?.contains { ($0.utilization("pods") ?? 0) >= 0.75 } == true
    }

    private func scopedRows(now: Date) -> [DesktopResourceRow] {
        let rows = workspace.clusterStatusCandidates.filter { row in
            if kind == .events { return eventInRange(row, now: now) }
            if kind == .horizontalpodautoscalers && !namespace.isEmpty { return namespace == row.namespace }
            if kind == .nodes && !pool.isEmpty { return pool == nodePool(row) }
            return true
        }
        if kind == .events {
            return rows.sorted {
                ($0.eventDetail?.lastObserved ?? .distantPast, $0.id) >
                    ($1.eventDetail?.lastObserved ?? .distantPast, $1.id)
            }
        }
        return rows
    }

    private func matches(_ row: DesktopResourceRow, filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .ready: row.nodeStatus?.readiness == .ready
        case .notReady: row.nodeStatus?.readiness == .notReady
        case .cordoned: row.nodeStatus?.schedulingDisabled == true
        case .active: row.status == "Active"
        case .terminating: row.namespaceTerminating
        case .quota: nearQuota(row)
        case .warning: row.warning
        case .normal: row.status == "Normal"
        case .repeated: row.warning && (row.eventDetail?.count ?? 1) > 1
        case .healthy: row.autoscaler?.metricsUnavailable == false && row.autoscaler?.limited == false
            && row.autoscaler?.conditions.contains { $0.type == "ScalingActive" && $0.status == "True" } == true
        case .limited: row.autoscaler?.limited == true
        case .missing: row.autoscaler?.metricsUnavailable == true
        }
    }

    private var filterSummary: String {
        let scope = namespace == "@cluster" ? studioText("仅集群级") : namespace
        let searchMode = workspace.searchMode == .contains ? "" : workspace.searchMode.title
        let inverted = workspace.invertSearch ? studioText("反向筛选") : ""
        let warnings = kind != .events && workspace.warningsOnly ? studioText("仅异常") : ""
        return [scope, pool, workspace.labelSelector, searchMode, inverted, warnings]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func isClusterFiltered(noMatches: Bool) -> Bool {
        workspace.additionalFilterCount > 0 || statusFilter.wrappedValue != .all || !namespace.isEmpty || !pool.isEmpty
            || (kind == .events && window != 0 && (window != 60 || !workspace.rows.isEmpty && noMatches))
    }

    private func select(_ row: DesktopResourceRow, show: Bool) {
        workspace.dismissFoundResource()
        if workspace.selection != row.id { workspace.selection = row.id }
        else { workspace.dismissRelationInspection() }
        if show { workspace.inspectSelection(tab: .overview) }
    }

    private func inventory(_ rows: [DesktopResourceRow], width: CGFloat, now: Date) -> some View {
        let eventTimeline = kind == .events && timeline
        let visibleColumns = columns(width: width)
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !eventTimeline {
                    columnHeader(visibleColumns, width: width, now: now)
                    Divider()
                }
                List(selection: inventorySelection(rows)) {
                    ForEach(rows) { row in
                        resourceRow(row, columns: visibleColumns, width: width, now: now, timeline: eventTimeline)
                            .background { DesktopResourceRowIdentity(id: row.id) }
                            .accessibilityAction(named: Text(studioText("检查资源"))) { select(row, show: true) }
                            .accessibilityIdentifier("desktopClusterRow-" + row.reference.name)
                            .listRowInsets(.init(top: 0, leading: 12, bottom: 0, trailing: 12))
                            .tag(row.id).id(row.id)
                    }
                }
                .listStyle(.plain)
                .id(workspace.request)
                .focused(listFocus)
                .accessibilityIdentifier("desktopResourceTable")
                .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { rowActions(row) }
                }
                .onKeyPress(.return) {
                    guard let selection = workspace.selection,
                          let row = rows.first(where: { $0.id == selection }) else { return .ignored }
                    select(row, show: true)
                    return .handled
                }
                .overlay {
                    if rows.isEmpty && !workspace.panes.compactResourceLayout {
                        DesktopInventoryGuide(workspace: workspace, compact: false, hasMatches: false) { EmptyView() }
                    }
                }
            }
            .onChange(of: workspace.selection, initial: true) { _, selection in
                if let selection, rows.contains(where: { $0.id == selection }) {
                    proxy.scrollTo(selection)
                }
            }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in workspace.reconcileClusterSelection(ids) }
        .frame(maxHeight: .infinity)
    }

    private func inventorySelection(_ rows: [DesktopResourceRow]) -> Binding<DesktopResourceRow.ID?> {
        let request = workspace.request
        return Binding(get: { workspace.selection }, set: { selection in
            guard workspace.request == request, workspace.selection != selection,
                  let selection, let row = rows.first(where: { $0.id == selection }) else { return }
            select(row, show: false)
        })
    }

    @ViewBuilder private var scopeOptions: some View {
        if (kind == .events || kind == .horizontalpodautoscalers) && workspace.namespace.isAggregate {
            let names = Set(workspace.rows.map(\.namespace)).union([namespace]).subtracting(["", "@cluster"]).sorted()
            if !namespace.isEmpty || names.count > 1 || kind == .events && !names.isEmpty {
                Picker(studioText("命名空间"), selection: $namespace) {
                    Text(studioText("全部命名空间")).tag("")
                    if kind == .events { Text(studioText("仅集群级")).tag("@cluster") }
                    ForEach(names, id: \.self) { Text($0).tag($0) }
                }
                .accessibilityIdentifier("desktopClusterNamespaceFilter")
                Divider()
            }
        }
        if kind == .nodes {
            let pools = Set(workspace.rows.map(nodePool)).union([pool]).subtracting([""]).sorted()
            if !pools.isEmpty {
                Picker(studioText("节点池"), selection: $pool) {
                    Text(studioText("所有节点池")).tag("")
                    ForEach(pools, id: \.self) { Text($0).tag($0) }
                }
                Divider()
            }
        }
    }

    private var statusFilter: Binding<Filter> {
        Binding(get: { kind == .events && workspace.warningsOnly ? .warning : filter }, set: { next in
            if kind == .events {
                workspace.warningsOnly = next == .warning
                filter = next == .warning ? .all : next
            } else { filter = next }
        })
    }

    private enum Column: Hashable {
        case status, cpu, memory, pods, quota, age, lastSeen, count, replicas, metric

        var title: String {
            switch self {
            case .status: studioText("状态")
            case .cpu: "CPU"
            case .memory: studioText("内存")
            case .pods: "Pods"
            case .quota: studioText("Pod 配额")
            case .age: studioText("存续")
            case .lastSeen: studioText("末次")
            case .count: studioText("次数")
            case .replicas: studioText("副本")
            case .metric: studioText("当前 / 目标")
            }
        }

        var width: CGFloat {
            switch self {
            case .status: 108
            case .cpu, .memory, .quota: 84
            case .pods, .age, .lastSeen, .replicas: 68
            case .count: 48
            case .metric: 105
            }
        }
    }

    private func columns(width: CGFloat) -> [Column] {
        switch kind {
        case .nodes:
            if width >= 560 { return [.status, .cpu, .memory, .pods] }
            if width >= 480 { return [.status, .cpu, .memory] }
            return [.status, .cpu]
        case .namespaces: return width >= 460 ? [.status, .quota, .age] : [.status, .quota]
        case .events: return width >= 440 ? [.status, .lastSeen, .count] : [.status, .lastSeen]
        default: return width >= 490 ? [.status, .replicas, .metric] : [.status, .replicas]
        }
    }

    private func columnHeader(_ columns: [Column], width: CGFloat, now: Date) -> some View {
        let averageCPU = kind == .nodes ? averageReadyCPU(now: now) : nil
        return rowColumns(columns, compact: width < 390) {
            Text(kind == .events ? studioText("原因") : studioText("名称"))
        } cell: { column in
            if column == .cpu, let averageCPU {
                Text(column.title).help(studioText("平均 CPU") + " · " + clusterPercent(averageCPU))
            } else {
                Text(kind == .events && column == .status ? studioText("级别") : column.title)
            }
        }
        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(palette.well)
    }

    private func averageReadyCPU(now: Date) -> Double? {
        guard let metrics = data?.metrics else { return nil }
        let samples = workspace.rows.compactMap { row in
            row.nodeStatus?.readiness == .ready ? metrics[row.reference.name]?.fraction(\.cpu, of: row, now: now) : nil
        }
        return samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
    }

    private func resourceRow(_ row: DesktopResourceRow, columns: [Column], width: CGFloat, now: Date, timeline: Bool) -> some View {
        let compact = width < 390
        return Group {
            if timeline {
                eventTimelineRow(row, compact: compact)
            } else {
                rowColumns(columns, compact: compact) {
                    rowIdentity(row, compact: compact, showsEventCount: !columns.contains(.count))
                } cell: { column in
                    cell(row, column: column, now: now, compact: compact)
                }
            }
        }
        .padding(.vertical, 5).frame(minHeight: 35)
        .contentShape(Rectangle())
    }

    private func eventTimelineRow(_ row: DesktopResourceRow, compact: Bool) -> some View {
        let event = row.eventDetail
        let time = clusterTime(event?.lastObserved)
        let fullDate = event?.lastObserved?.formatted(.dateTime.year().month().day().hour().minute().second()
            .locale(StudioLanguage.preference.locale)) ?? time
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                DesktopClusterStatus(row: row, showsLabel: !compact)
                Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
                Spacer(minLength: 0)
                numeric(time).fixedSize().help(fullDate).accessibilityLabel(fullDate)
            }
            let subtitle = rowSubtitle(row, showsEventCount: true)
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(subtitle)
            }
            if let message = event?.message, !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowColumns<Name: View, Cell: View>(_ columns: [Column], compact: Bool, @ViewBuilder name: () -> Name,
                                                   @ViewBuilder cell: @escaping (Column) -> Cell) -> some View {
        HStack(spacing: 6) {
            name().frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            ForEach(columns, id: \.self) { column in
                cell(column).lineLimit(1)
                    .frame(width: column == .status && compact ? 42 : column.width, alignment: column == .status ? .leading : .center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func rowIdentity(_ row: DesktopResourceRow, compact: Bool, showsEventCount: Bool) -> some View {
        let event = row.eventDetail
        let name = event?.reason.flatMap { $0.isEmpty ? nil : $0 } ?? row.name
        let subtitle = rowSubtitle(row, showsEventCount: showsEventCount)
        return HStack(spacing: 7) {
            DesktopResourceIdentityIcon(symbol: kind.symbol, tint: tint, compact: compact)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(name)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(subtitle)
                }
            }
        }
    }

    private func rowSubtitle(_ row: DesktopResourceRow, showsEventCount: Bool) -> String {
        let details: [String?] = switch kind {
        case .nodes: [nodePool(row), row.labels["topology.kubernetes.io/zone"]]
        case .namespaces: [row.labels["team"]]
        case .events: [row.eventDetail?.targetName, workspace.namespace.isAggregate ? row.namespace : nil,
                       showsEventCount ? row.eventDetail?.count.flatMap { $0 > 1 ? "×" + $0.formatted() : nil } : nil]
        default: [row.autoscaler?.targetDisplay, workspace.namespace.isAggregate ? row.namespace : nil]
        }
        return details.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func cell(_ row: DesktopResourceRow, column: Column, now: Date, compact: Bool) -> some View {
        let sample = data?.metrics[row.reference.name]
        let hpa = row.autoscaler
        switch column {
        case .status: DesktopClusterStatus(row: row, showsLabel: !compact)
        case .cpu: fractionCell(sample?.fraction(\.cpu, of: row, now: now), color: palette.network)
        case .memory: fractionCell(sample?.fraction(\.memory, of: row, now: now), color: palette.reference)
        case .pods: nodePodCell(row)
        case .quota: namespaceQuotaCell(row)
        case .age: numeric(clusterAge(row.created))
        case .lastSeen: numeric(clusterTime(row.eventDetail?.lastObserved))
        case .count: numeric(clusterInt(row.eventDetail?.count))
        case .replicas:
            VStack(spacing: 3) {
                numeric(clusterInt(hpa?.current) + " → " + clusterInt(hpa?.desired))
                if let maximum = hpa?.maximum {
                    numeric(clusterInt(hpa?.minimum ?? 1) + "–" + clusterInt(maximum))
                }
            }
        case .metric:
            if let metric = hpa?.metrics.first {
                let extra = (hpa?.metrics.count ?? 1) - 1
                VStack(spacing: 3) {
                    numeric(metric.currentDisplay + " / " + metric.goalDisplay)
                    numeric(metric.name + (extra > 0 ? " +\(extra.formatted())" : ""))
                }
            } else { numeric("—") }
        }
    }

    private func numeric(_ value: String, color: Color? = nil) -> some View {
        Text(value).font(.caption.monospacedDigit()).lineLimit(1).foregroundStyle(color ?? palette.muted)
    }

    private func nodePodCell(_ row: DesktopResourceRow) -> some View {
        let count = data?.podsByNode.map { ($0[row.reference.name]?.count ?? 0).formatted() } ?? "—"
        let value = count + " / " + (row.nodeStatus?.podCapacity ?? "—")
        let help = if let issue = data?.inventoryIssue { issue }
            else if workspace.clusterNamespaceScope.configuredNames != nil { studioText("Pod 仅含已配置的命名空间") }
            else { value }
        return numeric(value).help(help).accessibilityHint(help)
    }

    @ViewBuilder private func fractionCell(_ fraction: Double?, color: Color, label: String? = nil,
                                          warningThreshold: Double = 0.8) -> some View {
        if let fraction {
            let warns = fraction >= warningThreshold
            HStack(spacing: 4) {
                DesktopClusterMeter(fraction: fraction, color: warns ? palette.warning : color)
                    .frame(maxWidth: 27)
                numeric(label ?? clusterPercent(fraction), color: warns ? palette.warning : nil)
            }
        } else { numeric(label ?? "—") }
    }

    private func namespaceQuotaCell(_ row: DesktopResourceRow) -> some View {
        let relevant = data?.quotasByNamespace?[row.reference.name]?.filter { $0.hardLimits["pods"] != nil } ?? []
        let measured = relevant.max { ($0.utilization("pods") ?? -1) < ($1.utilization("pods") ?? -1) }
        let wasRead = data?.quotasByNamespace != nil && workspace.clusterNamespaceScope.contains(row.reference.name)
        let help = measured.map { [$0.metadata.name, $0.scopeDescription].filter { !$0.isEmpty }.joined(separator: " · ") }
            ?? data?.inventoryIssue ?? (wasRead ? studioText("此命名空间没有 Pod 配额。") : studioText("未读取到 Pod 配额"))
        return fractionCell(measured?.utilization("pods"), color: palette.reference, label: measured.map {
            ($0.status?.used?["pods"] ?? "—") + "/" + ($0.status?.hard?["pods"] ?? $0.hardLimits["pods"] ?? "—")
        }, warningThreshold: 0.75)
        .help(help).accessibilityHint(help)
    }

    @ViewBuilder private func rowActions(_ row: DesktopResourceRow) -> some View {
        Button(studioText("检查资源")) { select(row, show: true) }
        Button(studioText("查看 YAML")) { workspace.selection = row.id; workspace.inspectSelection(tab: .yaml) }
        if kind != .events {
            Button(studioText("查看事件")) { workspace.selection = row.id; workspace.inspectSelection(tab: .events) }
            Button(studioText("展开依赖树")) { workspace.openXRay(row) }
            if workspace.shows(.tools) {
                Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
            }
            Divider()
            DesktopResourceActions(workspace: workspace, row: row)
        }
        Button(studioText("复制名称")) { workbench.copy(row.reference.name) }
    }
}

private struct DesktopClusterStatus: View {
    let row: DesktopResourceRow
    var showsLabel = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 2) {
            if let primaryState {
                mark(primaryState, palette: palette)
            } else {
                let reported = row.reference.kind == .namespaces || row.reference.kind == .events ? row.status : ""
                mark(reported.isEmpty ? studioText("未知") : reported,
                     symbol: DesktopPodState.unknown.symbol, color: palette.muted)
            }
            if row.reference.kind == .nodes && row.nodeStatus?.schedulingDisabled == true {
                mark(.cordoned, palette: palette)
            }
            if row.reference.kind == .horizontalpodautoscalers,
               row.autoscaler?.metricsUnavailable == true, row.autoscaler?.limited == true {
                mark(.limited, palette: palette)
            }
        }
    }

    private func mark(_ state: DesktopClusterFilter, palette: WorkbenchPalette) -> some View {
        mark(state.title, symbol: state.symbol, color: state.color(palette))
    }

    private func mark(_ label: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).accessibilityHidden(true)
            if showsLabel { Text(label).lineLimit(1).truncationMode(.middle) }
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(color)
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var primaryState: DesktopClusterFilter? {
        switch row.reference.kind {
        case .nodes:
            switch row.nodeStatus?.readiness {
            case .ready: .ready
            case .notReady: .notReady
            default: nil
            }
        case .namespaces:
            switch row.status {
            case "Active": .active
            case "Terminating": .terminating
            default: nil
            }
        case .events:
            row.warning ? .warning : row.status == "Normal" ? .normal : nil
        default:
            if row.autoscaler?.metricsUnavailable == true { .missing }
            else if row.autoscaler?.limited == true { .limited }
            else if row.autoscaler?.conditions.contains(where: { $0.type == "ScalingActive" && $0.status == "True" }) == true { .healthy }
            else { nil }
        }
    }
}

private struct DesktopClusterMeter: View {
    let fraction: Double
    let color: Color
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(color.opacity(0.16)).overlay(alignment: .leading) {
                Capsule().fill(color).frame(width: geometry.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

private func clusterInt(_ value: Int?) -> String { value?.formatted() ?? "—" }
private func clusterPercent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }
private func clusterTime(_ date: Date?) -> String {
    date?.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                              locale: StudioLanguage.preference.locale, timeZone: .current, calendar: .current)) ?? "—"
}
private func clusterAge(_ value: String) -> String {
    guard let date = DesktopCronJobTiming.timestamp(value) else { return "—" }
    return date.formatted(.relative(presentation: .numeric, unitsStyle: .narrow).locale(StudioLanguage.preference.locale))
}

struct DesktopClusterInspector: View {
    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    let row: DesktopResourceRow
    let connection: DesktopConnection
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme
    @State private var tab = Tab.overview
    @State private var copied = false
    @State private var history: (rows: [DesktopResourceRow], access: DesktopInventoryAccess.Stamp)?
    @State private var issue: String?

    private typealias Tab = DesktopClusterPage.Tab

    private struct DetailLoad: Equatable {
        let row: DesktopResourceReference
        let connection: DesktopConnection
        let revision: Int
        let tab: Tab
        let needsScopedQuota: Bool
        let namespace: DesktopNamespace
    }

    private var kind: DesktopResourceKind { row.reference.kind }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var activeTab: Tab {
        switch workspace.inspectorTab {
        case .yaml, .describe: .raw
        case .events: .events
        default: tab
        }
    }

    private var tabs: [Tab] {
        switch kind {
        case .nodes: [.overview,.pods,.labels]
        case .namespaces: [.overview,.quota,.labels]
        case .events: [.overview,.fields]
        default: [.overview,.conditions,.history]
        }
    }

    private var extraTabs: [Tab] { kind == .events ? [.raw] : [.events, .raw] }

    private var namespaceLabelsProtected: Bool {
        kind == .namespaces && (row.namespaceTerminating || row.reference.name.hasPrefix("kube-"))
    }

    private var quotaInventory: [DesktopResourceQuota]? { workspace.visibleQuotas(for: row.reference) }

    private var hpaHistoryIsScoped: Bool {
        workspace.namespace.contains(row.namespace) && workspace.canSelectNamespace(row.namespace) && row.reference.uid != nil
    }
    private var detailLoad: DetailLoad {
        .init(row: row.reference, connection: connection, revision: workspace.revision, tab: activeTab,
              needsScopedQuota: workspace.clusterData?.quotasByNamespace == nil || !workspace.clusterNamespaceScope.contains(row.reference.name),
              namespace: workspace.namespace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                header
                tabBar
            }
            .padding(12)
            Divider()
            if activeTab == .raw || activeTab == .events {
                DesktopInspector(workspace: workspace, workbench: workbench, row: row,
                                 connection: connection, width: width, showsHeader: false)
                    .id(activeTab)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            details
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: workspace.aiFocus.quotaPreview?.id) { _, id in
                        if activeTab == .quota, let id { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .foregroundStyle(palette.ink)
        .accessibilityIdentifier("desktopClusterInspector")
        .onChange(of: activeTab, initial: true) { previous, next in
            workspace.aiFocus.clusterTab = (row.reference, next)
            if next != .history { workspace.aiFocus.scaleHistory = nil }
            if next != .quota { workspace.aiFocus.quotaPreview = nil }
            if previous != next { workspace.aiFocus.log = nil }
        }
        .onChange(of: workspace.aiFocus.clusterJump?.tab, initial: true) { _, requested in
            guard let requested, workspace.aiFocus.clusterJump?.source == row.reference, tabs.contains(requested) else { return }
            workspace.aiFocus.clusterJump = nil
            selectTab(requested)
        }
        .task(id: detailLoad) { [load = detailLoad] in await loadSupplement(load) }
    }

    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(tabs, content: tabButton)
                tabMenu(extraTabs)
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                ForEach(tabs.prefix(1), content: tabButton)
                tabMenu(Array(tabs.dropFirst()) + extraTabs)
            }
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("资源详情"))
        .accessibilityIdentifier("desktopClusterInspectorTabs")
    }

    private func tabButton(_ item: Tab) -> some View {
        let selected = activeTab == item
        return Button { selectTab(item) } label: {
            Text(tabTitle(item))
                .font(.callout.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .foregroundStyle(selected ? palette.reference : palette.ink)
                .background(selected ? palette.reference.opacity(0.14) : .clear, in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        #if DESKTOP_GUI_REGRESSION
        .background {
            if item == .quota {
                DesktopGUIRegression.probe(.clusterQuotaTab, message: selected ? "selected" : nil,
                                           action: { selectTab(item) })
            }
        }
        #endif
    }

    private func tabMenu(_ items: [Tab]) -> some View {
        let selected = items.first { $0 == activeTab }
        let title = selected.map(tabTitle) ?? studioText("更多详情页签")
        return Menu {
            ForEach(items) { item in
                Button { selectTab(item) } label: {
                    if activeTab == item { Label(tabTitle(item), systemImage: "checkmark") }
                    else { Text(tabTitle(item)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                if let selected { Text(tabTitle(selected)).lineLimit(1) }
                Image(systemName: "ellipsis.circle")
            }
            .font(.callout.weight(selected == nil ? .regular : .semibold))
            .foregroundStyle(selected == nil ? palette.ink : palette.reference)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(title)
        .accessibilityLabel(title)
    }

    private func selectTab(_ item: Tab) {
        workspace.aiFocus.log = nil
        switch item {
        case .raw:
            if activeTab != .raw { workspace.inspectSelection(tab: .yaml) }
        case .events:
            workspace.inspectSelection(tab: .events)
        default:
            tab = item
            if workspace.inspectorTab != .overview { workspace.inspectSelection(tab: .overview) }
        }
    }

    private func tabTitle(_ item: Tab) -> String {
        switch item {
        case .overview:
            switch kind {
            case .events: studioText("详情")
            case .horizontalpodautoscalers: studioText("指标")
            default: studioText("概览")
            }
        case .pods: "Pods"
        case .labels: studioText("标签")
        case .quota: studioText("配额")
        case .fields: studioText("原始字段")
        case .conditions: studioText("条件")
        case .history: studioText("伸缩历史")
        case .events: studioText("事件")
        case .raw: studioText("原始输出")
        }
    }

    private var header: some View {
        let tint = kind.clusterTint(palette)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: kind.symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.headline).lineLimit(2).truncationMode(.middle).help(row.name)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("desktopInspectedResource")
                    .accessibilityAddTraits(.isHeader)
                Text(metadata).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(metadata)
                HStack(spacing: 8) {
                    DesktopClusterStatus(row: row)
                    if namespaceLabelsProtected {
                        Label(studioText("只读"), systemImage: "lock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actionMenu
        }
        .controlSize(.small)
    }

    private var actionMenu: some View {
        let title = studioText("资源操作")
        return Menu {
            inspectorActions
            Button(studioText("查看 YAML"), systemImage: "doc.text") {
                workspace.inspectSelection(tab: .yaml)
            }
            .accessibilityIdentifier("desktopClusterViewYAML")
        } label: {
            Label(title, systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("desktopInspectorActions")
    }

    private var metadata: String {
        let resource = kind == .horizontalpodautoscalers ? "HPA" : kind.objectKind
        let scope = kind.clusterScoped ? studioText("集群级") : row.namespace
        return [resource, scope, connection.context.name].filter { !$0.isEmpty }.joined(separator: " / ")
    }

    @ViewBuilder private var inspectorActions: some View {
        switch kind {
        case .nodes:
            Menu {
                ForEach(NodeMaintenanceAction.allCases) { action in
                    Button(action.title, systemImage: action.icon) { workspace.presentNodeMaintenance(action, for: row) }
                        .disabled((action == .cordon && row.nodeStatus?.schedulingDisabled == true)
                            || (action == .uncordon && row.nodeStatus?.schedulingDisabled != true))
                        .accessibilityIdentifier("nodeMaintenance." + action.rawValue)
                }
            } label: { Label(studioText("调度维护"), systemImage: "wrench.and.screwdriver") }
            .disabled(workspace.readOnly || row.reference.uid?.isEmpty != false)
            .accessibilityIdentifier("desktopClusterNodeMaintenance")
            editButton(.labels, symbol: "tag")
        case .namespaces:
            if !namespaceLabelsProtected {
                editButton(.labels, symbol: "tag")
            }
        case .events:
            Button {
                guard let event = row.eventDetail else { return }
                workbench.copy([row.name, row.status, row.namespace, event.targetName,
                               clusterTime(event.lastObserved), event.message].filter { !$0.isEmpty }.joined(separator: "\n"))
                copied = true
            } label: { Label(studioText(copied ? "已复制" : "复制事件"), systemImage: copied ? "checkmark" : "doc.on.doc") }
            .disabled(row.eventDetail == nil)
            .accessibilityIdentifier("desktopClusterCopyEvent")
        default: editButton(.autoscaler, symbol: "slider.horizontal.3")
        }
    }

    private func editButton(_ mode: ClusterResourceEditMode, symbol: String, quota: DesktopResourceQuota? = nil) -> some View {
        Button(mode.title, systemImage: symbol) {
            workspace.presentClusterEdit(mode, row: row, quota: quota)
        }
        .buttonStyle(InspectorActionStyle())
        .disabled(!workspace.canEditClusterResource(mode, row: row, quota: quota))
        .accessibilityIdentifier("desktopClusterEdit-" + symbol)
        #if DESKTOP_GUI_REGRESSION
        .background {
            if mode == .quota {
                DesktopGUIRegression.probe(.clusterQuotaEdit, action: { workspace.presentClusterEdit(mode, row: row, quota: quota) })
            }
        }
        #endif
    }

    @ViewBuilder private var details: some View {
        switch kind {
        case .nodes: nodeDetails
        case .namespaces: namespaceDetails
        case .events: eventDetails
        default: autoscalerDetails
        }
    }

    @ViewBuilder private var nodeDetails: some View {
        let date = Date.now
        switch tab {
        case .pods:
            panel(studioText("节点上的 Pod"), icon: "shippingbox") {
                if let groups = workspace.clusterData?.podsByNode {
                    let pods = groups[row.reference.name] ?? []
                    ForEach(pods.sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }) { pod in
                        VStack(alignment: .leading, spacing: 2) {
                            objectLink(pod.reference, title: pod.name)
                            Text(pod.namespace + " · " + pod.status).font(.caption2).foregroundStyle(palette.muted)
                        }
                    }
                    if pods.isEmpty { note(studioText("此范围内没有 Pod。")) }
                } else if let issue = workspace.clusterData?.inventoryIssue {
                    note(issue)
                } else { ProgressView().controlSize(.small) }
            }
        case .labels: labelPanel
        default:
            let sample = workspace.clusterData?.metrics[row.reference.name]
            if let status = row.nodeStatus {
                panel(studioText("资源用量"), icon: "gauge.with.dots.needle.67percent") {
                    meter("CPU", amount: sample?.usage.cpu, limit: status.allocatable.cpu,
                          fraction: sample?.fraction(\.cpu, of: row, now: date), warningAt: 0.8)
                    meter(studioText("内存"), amount: sample?.usage.memory, limit: status.allocatable.memory,
                          fraction: sample?.fraction(\.memory, of: row, now: date), warningAt: 0.8)
                    let pods = workspace.clusterData?.podsByNode.map { $0[row.reference.name]?.count ?? 0 }
                    let capacity = status.podCapacity.flatMap(Int.init)
                    let usage = pods.flatMap { count in capacity.flatMap { $0 > 0 ? Double(count) / Double($0) : nil } }
                    meter("Pods", amount: pods?.formatted(), limit: status.podCapacity, fraction: usage, warningAt: 1)
                    if workspace.clusterNamespaceScope.configuredNames != nil {
                        note(studioText("Pod 仅含已配置的命名空间"))
                    }
                    if let issue = workspace.clusterData?.metricsIssue {
                        note(issue)
                    }
                }
                panel(studioText("节点属性"), icon: "server.rack") {
                    fact("IP", status.internalIP ?? "—")
                    fact(studioText("可用区"), row.labels["topology.kubernetes.io/zone"] ?? "—")
                    fact(studioText("调度"), studioText(status.schedulingDisabled ? "禁止节点调度" : "允许调度"))
                }
                DesktopLocalGuide(label: studioText("核对节点条件"), lines: status.transitions)
                if !status.conditions.isEmpty {
                    panel(studioText("条件"), icon: "checklist") {
                        ForEach(status.conditions, id: \.self) { condition in
                            Label(condition, systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(palette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var namespaceDetails: some View {
        switch tab {
        case .labels: labelPanel
        case .quota: quotaPanel(detailed: true)
        default:
            quotaPanel(detailed: false)
            panel(studioText("资源信息"), icon: "info.circle") {
                fact(studioText("团队"), row.labels["team"] ?? "—")
                fact(studioText("环境"), row.labels["environment"] ?? "—")
                fact(studioText("存续"), clusterAge(row.created))
                fact(studioText("标签"), row.labels.count.formatted())
                Button(studioText("查看此命名空间的事件"), systemImage: "arrow.up.right") {
                    workspace.openNamespaceEvents(row.reference.name)
                }
                .buttonStyle(.link)
                .tint(palette.reference)
                .disabled(!workspace.canSelectNamespace(row.reference.name) || !workspace.showsResource(.events))
            }
        }
    }

    private func quotaPanel(detailed: Bool) -> some View {
        panel(studioText(detailed ? "资源配额" : "Pod 配额"), icon: "gauge.with.dots.needle.67percent") {
            if let quotas = quotaInventory {
                let matching = detailed ? quotas : quotas.filter { $0.hardLimits["pods"] != nil }
                if matching.isEmpty { note(studioText(detailed ? "此命名空间没有资源配额。" : "此命名空间没有 Pod 配额。")) }
                ForEach(matching) { quota in
                    let canPreview = detailed && workspace.shows(.aiAssistant) && !row.namespaceTerminating
                        && quota.hardLimits["pods"] != nil && !quota.id.isEmpty
                    let previewing = canPreview && workspace.aiFocus.quotaPreview?.id == quota.id
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text(quota.metadata.name).font(.caption.monospaced().weight(.semibold))
                                .lineLimit(1).truncationMode(.middle).help(quota.metadata.name)
                            Spacer(minLength: 0)
                            if detailed && !quota.hardLimits.isEmpty && !row.reference.name.hasPrefix("kube-") {
                                editButton(.quota, symbol: "slider.horizontal.3", quota: quota).controlSize(.small)
                            }
                        }
                        if !quota.scopeDescription.isEmpty { note(quota.scopeDescription) }
                        ForEach(detailed ? quota.hardLimits.keys.sorted() : ["pods"], id: \.self) { key in
                            meter(key, amount: quota.status?.used?[key], limit: quota.hardLimits[key],
                                  fraction: quota.utilization(key), warningAt: 0.75)
                        }
                        if canPreview {
                            Button {
                                workspace.aiFocus.quotaPreview = previewing ? nil : .init(id: quota.id)
                            } label: {
                                Label(studioText("预演新增副本"), systemImage: previewing ? "chevron.down" : "chevron.right")
                            }.buttonStyle(.link).foregroundStyle(palette.reference).font(.caption.weight(.medium))
                            if previewing { DesktopQuotaPreview(quota: quota, focus: workspace.aiFocus) }
                        }
                    }
                    .id(quota.id)
                }
            } else if let issue = issue ?? workspace.clusterData?.inventoryIssue {
                note(issue)
            } else if !workspace.canSelectNamespace(row.reference.name) {
                note(studioText("权限不足"))
            } else { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder private var eventDetails: some View {
        if let event = row.eventDetail {
            if !event.message.isEmpty {
                panel(studioText("事件消息"), icon: "text.bubble") {
                    Text(event.message).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if tab == .fields {
                panel(studioText("事件字段"), icon: "list.bullet.rectangle") {
                    fact("metadata.name", row.reference.name)
                    fact("metadata.namespace", row.namespace)
                    fact("type", row.status)
                    fact("reason", event.reason ?? "—")
                    fact("source", event.source ?? "—")
                    fact("count", clusterInt(event.count))
                    fact("firstTimestamp", timestamp(event.firstObserved))
                    fact("lastTimestamp", timestamp(event.lastObserved))
                    fact("involvedObject", event.targetName)
                    fact("UID", event.involvedUID ?? "—")
                    if let field = event.containerField { fact("fieldPath", field) }
                }
            } else {
                panel(studioText("发生记录"), icon: "clock") {
                    fact(studioText("首次"), timestamp(event.firstObserved))
                    fact(studioText("末次"), timestamp(event.lastObserved))
                    fact(studioText("累计"), clusterInt(event.count))
                    fact(studioText("来源"), event.source ?? "—")
                }
                panel(studioText("关联对象"), icon: "link") {
                    if let target = event.target {
                        if target.uid?.isEmpty == false, target.kind.clusterScoped || target.namespace == row.namespace {
                            // Navigation rechecks UID. A historic Event must never start a diagnosis on its own.
                            objectLink(target, title: event.targetName)
                        } else { note(event.targetName) }
                        if workspace.shows(.aiAssistant), let issue = workspace.eventTargetIssue(row) { note(issue) }
                        fact(studioText("命名空间"), target.namespace.isEmpty ? studioText("集群级") : target.namespace)
                    } else { note(event.targetName.isEmpty ? "—" : event.targetName) }
                }
            }
        }
    }

    @ViewBuilder private var autoscalerDetails: some View {
        if let hpa = row.autoscaler {
            switch tab {
            case .conditions:
                panel(studioText("控制器条件"), icon: "checklist") {
                    if hpa.conditions.isEmpty { note(studioText("控制器尚未报告条件。")) }
                    ForEach(Array(hpa.conditions.enumerated()), id: \.offset) { _, condition in
                        fact(condition.type, condition.status)
                        let detail = [condition.reason, condition.message].filter { !$0.isEmpty }.joined(separator: " · ")
                        if !detail.isEmpty { note(detail) }
                    }
                }
            case .history:
                panel(studioText("伸缩记录"), icon: "clock.arrow.circlepath") {
                    if let lastScale = hpa.lastScale { fact(studioText("上次伸缩"), timestamp(lastScale)) }
                    if workspace.shows(.aiAssistant), hpaHistoryIsScoped {
                        DesktopHPAHistoryImport(workspace: workspace, row: row, connection: connection, hpa: hpa)
                            .id(row.reference).id(row.resourceVersion).id(workspace.revision).id(workspace.inventoryAccess.identity)
                    }
                    if let history, history.access.isVisible(in: workspace.inventoryAccess) {
                        if let trace = DesktopScaleTrace(target: row.reference, events: history.rows) {
                            DesktopScaleHistoryView(trace: trace, stabilization: hpa.stabilization)
                        }
                        if history.rows.isEmpty { note(studioText("未保留伸缩事件。")) }
                        ForEach(history.rows) { item in
                            fact(item.name, clusterTime(item.eventDetail?.lastObserved))
                            if let message = item.eventDetail?.message, !message.isEmpty { note(message) }
                        }
                    } else if let issue { note(issue) }
                    else if !hpaHistoryIsScoped || history != nil { note(studioText("无法读取此范围内的伸缩事件。")) }
                    else { ProgressView().controlSize(.small) }
                }
            default:
                panel(studioText("当前 / 目标"), icon: "chart.bar.xaxis") {
                    DesktopLocalGuide(label: studioText("核对伸缩指标"), lines: hpa.metricGuidance)
                    if hpa.metrics.isEmpty { note(studioText("暂无指标数据。")) }
                    ForEach(hpa.metrics) { metric in
                        let observed = metric.current.flatMap(DesktopCompute.quantity)
                        let target = metric.goal.flatMap(DesktopCompute.quantity)
                        let fraction = observed.flatMap { current in target.flatMap { $0 > 0 ? current / $0 : nil } }
                        meter(metric.name + " · " + metric.type, amount: metric.current.map { $0 + metric.suffix },
                              limit: metric.goal.map { $0 + metric.suffix }, fraction: fraction)
                    }
                }
                panel(studioText("副本策略"), icon: "arrow.up.arrow.down") {
                    fact(studioText("当前 / 建议副本"), clusterInt(hpa.current) + " → " + clusterInt(hpa.desired))
                    fact(studioText("最少 / 最多副本"), clusterInt(hpa.minimum ?? 1) + " / " + clusterInt(hpa.maximum))
                    fact(studioText("缩容稳定窗口（秒）"), hpa.stabilization?.formatted() ?? studioText("控制器默认"))
                    if let target = hpa.target(in: row.namespace) {
                        objectLink(target, title: hpa.targetDisplay)
                    } else if !hpa.targetDisplay.isEmpty { note(hpa.targetDisplay) }
                }
            }
        }
    }

    private var labelPanel: some View {
        panel(studioText("标签"), icon: "tag") {
            if kind == .namespaces {
                DesktopLocalGuide(label: studioText("查看标签作用范围"), lines: [
                    studioText("team 通常标记团队，environment 通常标记环境。请以团队规范为准。"),
                    studioText("检查网络策略的 namespaceSelector 和准入规则。修改标签可能影响整个命名空间的匹配结果。")
                ])
            }
            if row.labels.isEmpty { note(studioText("暂无标签")) }
            ForEach(row.labels.keys.sorted(), id: \.self) { key in
                Text(key + "=" + (row.labels[key] ?? ""))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func panel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func objectLink(_ resource: DesktopResourceReference, title: String) -> some View {
        Button(title, systemImage: "arrow.up.right") { workspace.navigate(to: resource, remember: true) }
            .buttonStyle(.link).tint(palette.reference).font(.callout).lineLimit(2).help(title)
            .disabled(!workspace.showsResource(resource.kind) || (!resource.namespace.isEmpty && !workspace.canSelectNamespace(resource.namespace)))
    }

    private func fact(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).frame(width: 118, alignment: .leading)
            Text(value).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }

    @ViewBuilder private func meter(_ title: String, amount: String?, limit: String?, fraction: Double?,
                                    warningAt: Double = .infinity) -> some View {
        fact(title, (amount ?? "—") + " / " + (limit ?? "—"))
        if let fraction, fraction.isFinite {
            DesktopClusterMeter(fraction: fraction, color: fraction >= warningAt ? palette.warning : palette.reference)
        }
    }

    private func timestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.month(.abbreviated).day().locale(StudioLanguage.preference.locale))
            + " " + clusterTime(date)
    }

    private func loadSupplement(_ load: DetailLoad) async {
        guard load == detailLoad, workspace.connection == load.connection else { return }
        issue = nil
        do {
            if kind == .namespaces, load.needsScopedQuota, load.tab == .overview || load.tab == .quota,
               workspace.canSelectNamespace(row.reference.name) {
                workspace.scopedQuotas = nil
                let result = try await workspace.readClusterQuotas(in: row.reference.name, connection: connection, revision: load.revision)
                guard !Task.isCancelled, load == detailLoad else { return }
                guard workspace.inspectedResource == row.reference else { return }
                workspace.scopedQuotas = .init(source: row.reference, revision: load.revision,
                                                       access: result.access, rows: result.rows)
            } else if kind == .horizontalpodautoscalers, load.tab == .history, hpaHistoryIsScoped, let uid = row.reference.uid {
                history = nil
                workspace.aiFocus.scaleHistory = nil
                let scope = DesktopInventoryAccess.Scope.list(.events, namespace: .named(row.namespace))
                let access = workspace.inventoryAccess.stamp(for: scope)
                let events = try await workspace.readInspectionEvents(for: row.reference, in: connection, revision: load.revision)
                guard !Task.isCancelled, load == detailLoad else { return }
                let rows = events.rows.filter { $0.eventDetail?.target?.uid == uid && $0.namespace == row.namespace
                    && ["SuccessfulRescale", "FailedRescale"].contains($0.eventDetail?.reason ?? "") }
                    .sorted { ($0.eventDetail?.lastObserved ?? .distantPast) > ($1.eventDetail?.lastObserved ?? .distantPast) }
                history = (rows, access)
                if let trace = DesktopScaleTrace(target: row.reference, events: rows), trace.reversals > 0 {
                    workspace.aiFocus.scaleHistory = .init(source: row.reference, revision: load.revision,
                                                           access: access, reversals: trace.reversals)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, load == detailLoad else { return }
            issue = error.localizedDescription
        }
    }
}

private struct DesktopClusterNamespaceCreationSheet: View {
    let connection: DesktopConnection
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let created: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var team = ""
    @State private var reviewed: ClusterNamespaceCreation?
    @State private var riskInput = ""
    private var policy: ResourceOperationPolicy { workbench.operationPolicy(for: connection) }
    private var requiresName: Bool {
        guard let reviewed else { return false }
        return policy.requiresConfirmation(for: reviewed.target(in: connection).resource)
    }
    private var approved: Bool { !requiresName || riskInput == reviewed?.name }
    @State private var returnedLabels: [String: String] = [:]
    @State private var issue: String?
    @State private var working = false

    private var allowed: Bool {
        workspace.canCreateClusterNamespace && workspace.matches(connection, workbench: workbench)
            && !workbench.isReadOnly(connection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(studioText("新建命名空间"), systemImage: "folder.badge.plus").font(.headline)
            LabeledContent("Context", value: connection.context.name)
            Divider()
            if let reviewed {
                Label(studioText("服务端校验通过"), systemImage: "checkmark.circle").foregroundStyle(.green)
                LabeledContent(studioText("名称"), value: reviewed.name)
                if requiresName { DesktopRiskConfirmation(expected: reviewed.name, input: $riskInput) }
                if !returnedLabels.isEmpty {
                    ScrollView {
                        Text(returnedLabels.keys.sorted().map { $0 + "=" + (returnedLabels[$0] ?? "") }.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 100)
                }
            } else {
                TextField(studioText("名称"), text: $name).accessibilityIdentifier("desktopClusterNamespaceName")
                TextField(studioText("团队标签（可选）"), text: $team).accessibilityIdentifier("desktopClusterNamespaceTeam")
            }
            if let issue {
                Text(issue).foregroundStyle(.red).font(.caption).textSelection(.enabled)
            } else if !allowed {
                Text(ResourceMutationFailure.changedScope.localizedDescription).foregroundStyle(.secondary)
            }
            HStack {
                if reviewed != nil {
                    Button(studioText("继续编辑")) { reviewed = nil; issue = nil }
                        .disabled(working)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(studioText("取消"), role: .cancel) { dismiss() }.disabled(working)
                Button(studioText(reviewed == nil ? "预览变更" : "应用到集群")) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!approved || working || !allowed || name.trimmed.isEmpty)
                    .accessibilityIdentifier(reviewed == nil ? "desktopClusterNamespacePreview" : "desktopClusterNamespaceConfirm")
            }
        }
        .padding(16).frame(width: 440)
        .onChange(of: reviewed?.name) { riskInput = "" }
        .onChange(of: policy) { riskInput = "" }
        .disabled(working)
        .interactiveDismissDisabled(working)
    }

    private func submit() {
        guard approved, allowed, !working else { return }
        let dryRun = reviewed == nil
        let proposed: ClusterNamespaceCreation
        do { proposed = try (reviewed ?? ClusterNamespaceCreation(name: name, team: team)) }
        catch { issue = error.localizedDescription; return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                let row = try await proposed.submit(in: connection, dryRun: dryRun) {
                    guard approved, allowed else { throw ResourceMutationFailure.changedScope }
                }
                if dryRun {
                    guard allowed else { throw ResourceMutationFailure.changedScope }
                    returnedLabels = row.labels
                    reviewed = proposed
                } else {
                    let target = proposed.target(in: connection)
                    workspace.maintenance.record(studioText("新建命名空间"), target: target,
                                                 detail: studioText("已创建并核对命名空间"), outcome: .succeeded)
                    if allowed {
                        created()
                        workspace.resourceDidChange(target)
                        workspace.navigate(to: row.reference, awaitingRefresh: true)
                    }
                    dismiss()
                }
            } catch {
                issue = error.localizedDescription
                if !dryRun {
                    let target = proposed.target(in: connection)
                    workspace.maintenance.record(studioText("新建命名空间"), target: target, detail: error.localizedDescription,
                        outcome: error is WorkloadMaintenance.WriteUnverified ? .attention : .failed)
                    workspace.resourceDidChange(target)
                    reviewed = nil
                }
            }
        }
    }
}
