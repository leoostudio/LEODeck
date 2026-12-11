import SwiftUI

extension DesktopResourceKind {
    var clusterTitle: String {
        switch self {
        case .nodes: studioText("节点")
        case .namespaces: studioText("命名空间")
        case .events: studioText("事件")
        case .horizontalpodautoscalers: studioText("自动伸缩")
        default: title
        }
    }

    func clusterTint(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .nodes: palette.network
        case .namespaces: palette.reference
        case .events: palette.warning
        case .horizontalpodautoscalers: palette.configuration
        default: palette.muted
        }
    }
}

struct DesktopClusterWorkbench<FilterMenu: View>: View {
    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    let connection: DesktopConnection
    let searchFocus: FocusState<Bool>.Binding
    let filterMenu: () -> FilterMenu
    @Environment(\.colorScheme) private var scheme
    @State private var filter = Filter.all
    @State private var window = 60
    @State private var namespace = ""
    @State private var pool = ""
    @State private var creation = false
    @AppStorage("desktop.clusterEventTimeline") private var timeline = true

    private enum Filter: String, CaseIterable, Identifiable {
        case all, ready, notReady, cordoned, active, terminating, quota, warning, normal, healthy, limited, missing
        var id: Self { self }
        var title: String {
            switch self {
            case .all: studioText("所有状态")
            case .ready: studioText("就绪")
            case .notReady: studioText("未就绪")
            case .cordoned: studioText("禁止节点调度")
            case .active: "Active"
            case .terminating: "Terminating"
            case .quota: studioText("Pod 配额 ≥ 75%")
            case .warning: "Warning"
            case .normal: "Normal"
            case .healthy: studioText("正常")
            case .limited: studioText("副本受限")
            case .missing: studioText("指标缺失")
            }
        }
    }

    private var kind: DesktopResourceKind { workspace.kind }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var tint: Color { kind.clusterTint(palette) }
    private var data: DesktopClusterSupplement? { workspace.clusterData }

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.periodic(from: .now, by: 15)) { clock in
                let width = max(0, geometry.size.width - 24)
                let rows = matches(now: clock.date)
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 3) {
                        titleBar(width: width)
                        summary(now: clock.date)
                    }
                    inventory(rows, width: width, now: clock.date)
                    footer
                }
                .padding(12)
            }
        }
        .background(palette.background)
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
        studioText(workspace.returnsToPulse ? "返回集群概览" : "返回上一个资源")
    }

    private var inspectorTitle: String {
        studioText(workspace.isInspectorVisible ? "隐藏详情" : "显示详情")
    }

    private func toggleInspector() {
        if workspace.compactResourceLayout { workspace.inspectSelection() }
        else { workspace.toggleInspector() }
    }

    private func titleBar(width: CGFloat) -> some View {
        ViewThatFits(in: .horizontal) {
            if width >= 400 { titleRow(useMenu: false) }
            titleRow(useMenu: true)
            titleRow(useMenu: true, createIconOnly: true)
        }
        .controlSize(.small)
        .padding(.bottom, 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopClusterTitleBar")
    }

    private func titleRow(useMenu: Bool, createIconOnly: Bool = false) -> some View {
        HStack(spacing: 7) {
            if workspace.canNavigateBack {
                Button(action: workspace.navigateBack) { Image(systemName: "chevron.left") }
                    .accessibilityLabel(backTitle).help(backTitle)
                    .accessibilityIdentifier("desktopRelationBack")
            }

            Text(kind.clusterTitle)
                .font(.title2.weight(.semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityAddTraits(.isHeader)

            if workspace.readOnly {
                Image(systemName: "lock").font(.caption).foregroundStyle(palette.muted)
                    .help(studioText("只读模式")).accessibilityLabel(studioText("只读模式"))
                    .accessibilityIdentifier("desktopReadOnlyStatus")
            }

            Spacer(minLength: 5)

            if workspace.canCreateClusterNamespace {
                createNamespaceButton(iconOnly: createIconOnly)
            }

            if useMenu {
                Menu {
                    Button(studioText("刷新"), systemImage: "arrow.clockwise", action: workspace.refresh)
                        .accessibilityIdentifier("desktopClusterRefresh")
                    if workspace.canShowInspector {
                        Button(inspectorTitle, systemImage: "sidebar.right", action: toggleInspector)
                            .accessibilityIdentifier(inspectorIdentifier)
                    }
                } label: {
                    Label(studioText("更多操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                .help(studioText("更多操作"))
                .accessibilityIdentifier("desktopClusterTitleActions")
            } else {
                Button(action: workspace.refresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(studioText("刷新")).help(studioText("刷新"))
                .accessibilityIdentifier("desktopClusterRefresh")

                if workspace.canShowInspector {
                    Button(action: toggleInspector) {
                        Image(systemName: "sidebar.right")
                    }
                    .accessibilityLabel(inspectorTitle).help(inspectorTitle)
                    .accessibilityIdentifier(inspectorIdentifier)
                }
            }
        }
    }

    private var inspectorIdentifier: String {
        workspace.compactResourceLayout ? "desktopOpenCompactInspector" : "desktopInspectorToggle"
    }

    private func createNamespaceButton(iconOnly: Bool) -> some View {
        let title = studioText("新建命名空间")
        return Button {
            creation = true
        } label: {
            if iconOnly {
                Label(title, systemImage: "plus").labelStyle(.iconOnly)
            } else {
                Label(title, systemImage: "plus").fixedSize()
            }
        }
        .buttonStyle(.borderedProminent)
        .help(title)
        .accessibilityIdentifier("desktopClusterCreateNamespace")
    }

    private struct Stat: Identifiable {
        let title: String
        let value: String
        var shortTitle: String? = nil
        var color: Color? = nil
        var id: String { title }
    }

    private func stats(now: Date) -> [Stat] {
        let rows = workspace.rows
        switch kind {
        case .nodes:
            let ready = rows.filter { $0.nodeStatus?.readiness == .ready }
            let samples = ready.compactMap { data?.metrics[$0.reference.name]?.fraction(\.cpu, of: $0, now: now) }
            let cpu = samples.isEmpty ? "—" : clusterPercent(samples.reduce(0, +) / Double(samples.count))
            let disabled = rows.count { $0.nodeStatus?.schedulingDisabled == true }
            return [
                .init(title: studioText("就绪"), value: "\(ready.count) / \(rows.count)", color: palette.positive),
                .init(title: studioText("禁止调度"), value: disabled.formatted(), color: alertColor(disabled, palette.warning)),
                .init(title: studioText("CPU 平均用量"), value: cpu, shortTitle: studioText("平均 CPU"))
            ]
        case .namespaces:
            let near = rows.count { nearQuota($0) }
            let terminating = rows.count(where: \.namespaceTerminating)
            return [
                .init(title: studioText("总计"), value: rows.count.formatted()),
                .init(title: studioText("配额接近上限"), value: data?.quotasByNamespace == nil ? "—" : near.formatted(),
                      shortTitle: studioText("配额临界"), color: alertColor(near, palette.warning)),
                .init(title: studioText("终止中"), value: terminating.formatted(), color: alertColor(terminating, palette.critical))
            ]
        case .events:
            let recent = rows.filter { eventInRange($0, now: now) }
            let warnings = recent.filter(\.warning)
            let repeated = warnings.count { ($0.eventDetail?.count ?? 1) > 1 }
            return [
                .init(title: studioText("事件"), value: recent.count.formatted()),
                .init(title: "Warning", value: warnings.count.formatted(), color: alertColor(warnings.count, palette.warning)),
                .init(title: studioText("重复告警"), value: repeated.formatted(), color: alertColor(repeated, palette.critical))
            ]
        default:
            let limited = rows.count { $0.autoscaler?.limited == true }
            let missing = rows.count { $0.autoscaler?.metricsUnavailable == true }
            return [
                .init(title: studioText("伸缩策略"), value: rows.count.formatted(), shortTitle: studioText("策略")),
                .init(title: studioText("副本受限"), value: limited.formatted(), shortTitle: studioText("受限"),
                      color: alertColor(limited, palette.warning)),
                .init(title: studioText("指标缺失"), value: missing.formatted(), color: alertColor(missing, palette.critical))
            ]
        }
    }

    private func alertColor(_ count: Int, _ color: Color) -> Color? {
        count > 0 ? color : nil
    }

    private func summary(now: Date) -> some View {
        let stats = stats(now: now)
        return ViewThatFits(in: .horizontal) {
            summaryRow(stats).fixedSize(horizontal: true, vertical: false)
            summaryRow(stats, compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(palette.surface)
        .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("资源摘要"))
        .accessibilityIdentifier("desktopClusterSummary")
    }

    private func summaryRow(_ stats: [Stat], compact: Bool = false) -> some View {
        HStack(spacing: compact ? 6 : 9) {
            ForEach(stats) { stat in
                if stat.id != stats.first?.id {
                    Rectangle().fill(palette.border).frame(width: 1, height: 10).accessibilityHidden(true)
                }
                HStack(spacing: 4) {
                    Text(compact ? stat.shortTitle ?? stat.title : stat.title)
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(workspace.updatedAt == nil ? "—" : stat.value)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .foregroundStyle(stat.color ?? palette.ink)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.caption)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stat.title)
                .accessibilityValue(workspace.updatedAt == nil ? "—" : stat.value)
                .help(stat.title)
            }
        }
    }

    private var filterChoices: [Filter] {
        switch kind {
        case .nodes: [.all,.ready,.notReady,.cordoned]
        case .namespaces: [.all,.active,.terminating,.quota]
        case .events: [.all,.warning,.normal]
        default: [.all,.healthy,.limited,.missing]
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
        row.labels["nodepool"] ?? row.labels["eks.amazonaws.com/nodegroup"] ?? row.labels["karpenter.sh/nodepool"]
            ?? row.labels["cloud.google.com/gke-nodepool"] ?? row.labels["agentpool"] ?? ""
    }

    private func nearQuota(_ row: DesktopResourceRow) -> Bool {
        data?.quotasByNamespace?[row.reference.name]?.contains { ($0.utilization("pods") ?? 0) >= 0.75 } == true
    }

    private func matches(now: Date) -> [DesktopResourceRow] {
        let rows = workspace.visibleRows.filter { row in
            if kind == .events && !eventInRange(row, now: now) { return false }
            if kind == .horizontalpodautoscalers && !namespace.isEmpty && namespace != row.namespace { return false }
            if kind == .nodes && !pool.isEmpty && pool != nodePool(row) { return false }
            return switch filter {
            case .all: true
            case .ready: row.nodeStatus?.readiness == .ready
            case .notReady: row.nodeStatus?.readiness == .notReady
            case .cordoned: row.nodeStatus?.schedulingDisabled == true
            case .active: row.status == "Active"
            case .terminating: row.namespaceTerminating
            case .quota: nearQuota(row)
            case .warning: row.warning
            case .normal: row.status == "Normal"
            case .healthy: row.autoscaler?.metricsUnavailable == false && row.autoscaler?.limited == false
                && row.autoscaler?.conditions.contains { $0.type == "ScalingActive" && $0.status == "True" } == true
            case .limited: row.autoscaler?.limited == true
            case .missing: row.autoscaler?.metricsUnavailable == true
            }
        }
        if kind == .events {
            return rows.sorted {
                ($0.eventDetail?.lastObserved ?? .distantPast, $0.id) >
                    ($1.eventDetail?.lastObserved ?? .distantPast, $1.id)
            }
        }
        return rows
    }

    private func select(_ row: DesktopResourceRow, show: Bool) {
        workspace.dismissFoundResource()
        if workspace.selection != row.id { workspace.selection = row.id }
        else { workspace.dismissRelationInspection() }
        if show { workspace.inspectSelection(tab: .overview) }
    }

    private func inventory(_ rows: [DesktopResourceRow], width: CGFloat, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            inventoryToolbar(rows, width: width)
            if let issue = workspace.navigationIssue ?? workspace.listError {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning).lineLimit(2)
                    .help(issue).padding(.horizontal, 8).padding(.bottom, 6)
            }
            if workspace.resourceSearch.isInvalid {
                Label(studioText("无效的正则表达式"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning).padding(8)
                    .accessibilityIdentifier("desktopFilterError")
            }
            Divider()
            if rows.isEmpty {
                if workspace.loading && workspace.updatedAt == nil {
                    ProgressView(studioText("正在读取资源…")).controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(studioText("没有匹配的资源"), systemImage: kind.symbol)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                let eventTimeline = kind == .events && timeline
                if !eventTimeline { columnHeader(width: width) }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                Button { select(row, show: true) } label: {
                                    resourceRow(row, width: width, now: now, timeline: eventTimeline)
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(workspace.selection == row.id ? .isSelected : [])
                                .accessibilityIdentifier("desktopClusterRow-" + row.reference.name)
                                .contextMenu { rowActions(row) }
                                .id(row.id)
                                Divider()
                            }
                        }
                    }
                    .accessibilityIdentifier("desktopResourceTable")
                    .onChange(of: workspace.selection) { _, selection in
                        if let selection, rows.contains(where: { $0.id == selection }) {
                            proxy.scrollTo(selection)
                        }
                    }
                    .onKeyPress(.upArrow) { move(-1, rows: rows) }
                    .onKeyPress(.downArrow) { move(1, rows: rows) }
                }
            }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in workspace.reconcileClusterSelection(ids) }
        .frame(maxHeight: .infinity)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .clipShape(.rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border).allowsHitTesting(false))
    }

    private func move(_ step: Int, rows: [DesktopResourceRow]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let current = rows.firstIndex { $0.id == workspace.selection } ?? (step > 0 ? -1 : rows.count)
        let index = min(max(0, current + step), rows.count - 1)
        select(rows[index], show: false)
        return .handled
    }

    private func inventoryToolbar(_ rows: [DesktopResourceRow], width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text(kind == .events ? studioText("事件记录") : studioText("资源清单")).font(.callout.weight(.semibold))
                Text(rows.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
                    .padding(.horizontal, 5).padding(.vertical, 2).background(palette.well, in: .rect(cornerRadius: 4))
                    .accessibilityLabel(studioText("资源数量：\(rows.count.formatted())"))
                Spacer(minLength: 4)
                if kind == .events {
                    Picker(studioText("事件视图"), selection: $timeline) {
                        Text(studioText("时间线")).tag(true)
                        Text(studioText("表格")).tag(false)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .accessibilityIdentifier("desktopClusterEventView")
                }
            }
            if width >= 560 {
                HStack(spacing: 6) {
                    search(rows).frame(minWidth: 95)
                    pickers
                    filterMenu()
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) { search(rows); filterMenu() }
                    pickers
                }
            }
        }
        .controlSize(.small).padding(8)
    }

    private func search(_ rows: [DesktopResourceRow]) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
            TextField(studioText("筛选 \(kind.title)"), text: $workspace.search)
                .textFieldStyle(.plain).focused(searchFocus)
                .accessibilityIdentifier("desktopResourceSearch")
                .onSubmit {
                    if let first = rows.first { select(first, show: true) }
                }
            if !workspace.search.isEmpty {
                Button { workspace.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(studioText("清除名称筛选"))
            }
        }
        .padding(5).background(palette.well, in: .rect(cornerRadius: 5))
    }

    private var pickers: some View {
        HStack(spacing: 5) {
            Picker(studioText("按状态筛选"), selection: statusFilter) {
                ForEach(filterChoices) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("desktopClusterStatusFilter")
            if kind == .events {
                Picker(studioText("事件时间"), selection: $window) {
                    Text(studioText("最近 15 分钟")).tag(15)
                    Text(studioText("最近 1 小时")).tag(60)
                    Text(studioText("全部时间")).tag(0)
                }
                .accessibilityIdentifier("desktopClusterEventWindow")
            }
            if (kind == .events || kind == .horizontalpodautoscalers) && workspace.namespace.isAggregate {
                let names = Set(workspace.rows.map(\.namespace)).filter { !$0.isEmpty }.sorted()
                if names.count > 1 || kind == .events && !names.isEmpty {
                    Picker(studioText("命名空间"), selection: $namespace) {
                        Text(studioText("全部命名空间")).tag("")
                        if kind == .events { Text(studioText("仅集群级")).tag("@cluster") }
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }
                    .accessibilityIdentifier("desktopClusterNamespaceFilter")
                }
            }
            if kind == .nodes {
                let pools = Set(workspace.rows.map(nodePool)).filter { !$0.isEmpty }.sorted()
                if !pools.isEmpty {
                    Picker(studioText("节点池"), selection: $pool) {
                        Text(studioText("所有节点池")).tag("")
                        ForEach(pools, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
    }

    private var statusFilter: Binding<Filter> {
        Binding(get: { kind == .events && workspace.warningsOnly ? .warning : filter }, set: { next in
            if kind == .events {
                workspace.warningsOnly = next == .warning
                filter = next == .warning ? .all : next
            } else { filter = next }
        })
    }

    private func columns(width: CGFloat) -> [(String, Double)] {
        let compact = width < 480
        switch kind {
        case .nodes:
            if compact { return [(studioText("名称"),0.40),(studioText("状态"),0.24),("CPU",0.17),(studioText("内存"),0.19)] }
            return [(studioText("名称"),0.34),(studioText("状态"),0.23),("CPU",0.15),(studioText("内存"),0.15),("Pod",0.13)]
        case .namespaces:
            return [(studioText("命名空间"),0.39),(studioText("状态"),0.24),(studioText("Pod 配额"),0.22),(studioText("存续"),0.15)]
        case .events:
            return [(studioText("原因"),0.42),(studioText("级别"),0.23),(studioText("末次"),0.21),(studioText("次数"),0.14)]
        default:
            return [(studioText("名称"),0.38),(studioText("当前 / 目标"),0.23),(studioText("副本"),0.18),(studioText("状态"),0.21)]
        }
    }

    private func columnHeader(width: CGFloat) -> some View {
        let columns = columns(width: width)
        return HStack(spacing: 0) {
            ForEach(columns.indices, id: \.self) { index in
                Text(columns[index].0).font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                    .lineLimit(1).frame(width: max(0, width - 19) * columns[index].1, alignment: .leading)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.well)
    }

    private func resourceRow(_ row: DesktopResourceRow, width: CGFloat, now: Date, timeline: Bool) -> some View {
        let columns = columns(width: width)
        let chosen = workspace.selection == row.id
        return Group {
            if timeline {
                timelineRow(row)
            } else {
                HStack(spacing: 0) {
                    ForEach(columns.indices, id: \.self) { index in
                        cell(row, index: index, now: now, compact: width < 480)
                            .frame(width: max(0, width - 19) * columns[index].1, alignment: .leading)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(chosen ? tint.opacity(0.11) : .clear)
        .overlay(alignment: .leading) {
            if chosen { Rectangle().fill(tint).frame(width: 2) }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func cell(_ row: DesktopResourceRow, index: Int, now: Date, compact: Bool) -> some View {
        switch kind {
        case .nodes:
            switch index {
            case 0:
                let meta = [nodePool(row), row.labels["topology.kubernetes.io/zone"] ?? "",
                            compact ? nodePods(row) : ""].filter { !$0.isEmpty }.joined(separator: " · ")
                rowName(row.name, subtitle: meta)
            case 1:
                VStack(alignment: .leading, spacing: 2) {
                    DesktopClusterStatus(row: row)
                    if row.nodeStatus?.schedulingDisabled == true {
                        Text("Cordon").font(.caption2).foregroundStyle(palette.warning)
                    }
                }
            case 2: fractionCell(data?.metrics[row.reference.name]?.fraction(\.cpu, of: row, now: now), color: tint)
            case 3: fractionCell(data?.metrics[row.reference.name]?.fraction(\.memory, of: row, now: now), color: palette.reference)
            default: numeric(nodePods(row))
            }
        case .namespaces:
            switch index {
            case 0: rowName(row.name, subtitle: row.labels["team"] ?? "")
            case 1: DesktopClusterStatus(row: row)
            case 2: namespaceQuotaCell(row)
            default: numeric(clusterAge(row.created))
            }
        case .events:
            switch index {
            case 0: rowName(row.name, subtitle: row.eventDetail?.targetName ?? "")
            case 1: DesktopClusterStatus(row: row)
            case 2: numeric(clusterTime(row.eventDetail?.lastObserved))
            default: numeric(eventCount(row))
            }
        default:
            let hpa = row.autoscaler
            switch index {
            case 0: rowName(row.name, subtitle: row.namespace)
            case 1:
                if let metric = hpa?.metrics.first {
                    rowName(metric.currentDisplay + " / " + metric.goalDisplay,
                            subtitle: metric.name + ((hpa?.metrics.count ?? 0) > 1 ? " +\((hpa?.metrics.count ?? 1) - 1)" : ""))
                } else { numeric("—") }
            case 2:
                rowName(clusterInt(hpa?.current) + " → " + clusterInt(hpa?.desired),
                        subtitle: clusterInt(hpa?.minimum ?? 1) + "–" + clusterInt(hpa?.maximum))
            default: DesktopClusterStatus(row: row)
            }
        }
    }

    private func timelineRow(_ row: DesktopResourceRow) -> some View {
        let event = row.eventDetail
        let color = row.warning ? palette.warning : palette.reference
        return HStack(alignment: .top, spacing: 7) {
            Text(clusterTime(event?.lastObserved)).font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
                .frame(width: 56, alignment: .leading)
            Circle().fill(color).frame(width: 6, height: 6).padding(.top, 5).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    DesktopClusterStatus(row: row)
                    if let count = event?.count, count > 1 { numeric("×" + count.formatted()) }
                }
                Text([row.namespace, event?.targetName ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(color).lineLimit(1).truncationMode(.middle)
                if let message = event?.message, !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(palette.muted).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, workspace.compactResourceLayout ? 4 : 6)
    }

    private func rowName(_ name: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(name)
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption2).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle).help(subtitle)
            }
        }
        .padding(.trailing, 5)
    }

    private func numeric(_ value: String) -> some View {
        Text(value).font(.caption.monospacedDigit()).lineLimit(1).foregroundStyle(palette.muted)
    }

    private func nodePods(_ row: DesktopResourceRow) -> String {
        guard let assigned = data?.podsByNode else { return "—" }
        return (assigned[row.reference.name]?.count ?? 0).formatted() + " / " + (row.nodeStatus?.podCapacity ?? "—")
    }

    private func eventCount(_ row: DesktopResourceRow) -> String { row.eventDetail?.count?.formatted() ?? "—" }

    @ViewBuilder private func fractionCell(_ fraction: Double?, color: Color, label: String? = nil) -> some View {
        if let fraction {
            HStack(spacing: 4) {
                DesktopClusterMeter(fraction: fraction, color: fraction >= 0.8 ? palette.warning : color)
                    .frame(maxWidth: 27)
                numeric(label ?? clusterPercent(fraction))
            }
            .padding(.trailing, 3)
        } else { numeric(label ?? "—") }
    }

    private func namespaceQuotaCell(_ row: DesktopResourceRow) -> some View {
        let quotas = data?.quotasByNamespace?[row.reference.name] ?? []
        let relevant = quotas.filter { $0.hardLimits["pods"] != nil }
        let measured = relevant.max { ($0.utilization("pods") ?? -1) < ($1.utilization("pods") ?? -1) }
        return fractionCell(measured?.utilization("pods"), color: tint,
                            label: measured.map { ($0.status?.used?["pods"] ?? "—") + "/" + ($0.hardLimits["pods"] ?? "—") })
            .help(measured.map { $0.metadata.name + ($0.scopeDescription.isEmpty ? "" : " · " + $0.scopeDescription) } ?? studioText("未读取到 Pod 配额"))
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

    private var footer: some View {
        HStack(spacing: 5) {
            Label(kind.clusterScoped ? studioText("集群级") : workspace.namespace.title, systemImage: "square.stack.3d.up")
            if kind == .nodes && workspace.clusterNamespaceScope.configuredNames != nil {
                Text(studioText("Pod 仅含已配置的命名空间"))
            }
            if kind == .namespaces && workspace.clusterNamespaceScope.configuredNames != nil {
                Text(studioText("配额仅含已配置的命名空间"))
            }
            Spacer(minLength: 0)
            if let issue = data?.metricsIssue ?? data?.inventoryIssue {
                Label(studioText("部分指标不可用"), systemImage: "exclamationmark.circle").foregroundStyle(palette.warning).help(issue)
            }
        }
        .font(.caption2).foregroundStyle(palette.muted).lineLimit(1)
    }
}

private struct DesktopClusterStatus: View {
    let row: DesktopResourceRow
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let (label, color) = appearance(palette)
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(label).lineLimit(1).minimumScaleFactor(0.78)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(color.opacity(0.12), in: .rect(cornerRadius: 4))
        .help(label)
    }

    private func appearance(_ palette: WorkbenchPalette) -> (String, Color) {
        switch row.reference.kind {
        case .nodes:
            switch row.nodeStatus?.readiness {
            case .ready: (studioText("就绪"), palette.positive)
            case .notReady: (studioText("未就绪"), palette.critical)
            default: (studioText("未知"), palette.muted)
            }
        case .namespaces: (row.status.isEmpty ? "—" : row.status, row.namespaceTerminating ? palette.warning : palette.positive)
        case .events: (row.status.isEmpty ? "—" : row.status, row.warning ? palette.warning : palette.reference)
        case .horizontalpodautoscalers:
            if row.autoscaler?.metricsUnavailable == true { (studioText("指标缺失"), palette.critical) }
            else if row.autoscaler?.limited == true { (studioText("副本受限"), palette.warning) }
            else if row.autoscaler?.conditions.contains(where: { $0.type == "ScalingActive" && $0.status == "True" }) == true {
                (studioText("正常"), palette.positive)
            } else { (studioText("未知"), palette.muted) }
        default: (row.status, palette.muted)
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
    @Environment(\.colorScheme) private var scheme
    @State private var tab = Tab.overview
    @State private var copied = false
    @State private var localQuotas: [DesktopResourceQuota]?
    @State private var localQuotaAccess: DesktopInventoryAccess.Stamp?
    @State private var history: (rows: [DesktopResourceRow], access: DesktopInventoryAccess.Stamp)?
    @State private var issue: String?

    private enum Tab: String, Identifiable {
        case overview, pods, labels, quota, fields, conditions, history
        var id: Self { self }
    }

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
    private var tint: Color { kind.clusterTint(palette) }
    private var tabs: [Tab] {
        switch kind {
        case .nodes: [.overview,.pods,.labels]
        case .namespaces: [.overview,.quota,.labels]
        case .events: [.overview,.fields]
        default: [.overview,.conditions,.history]
        }
    }
    private var quotaInventory: [DesktopResourceQuota]? {
        if let quotas = workspace.clusterData?.quotasByNamespace, workspace.clusterNamespaceScope.contains(row.reference.name) {
            return quotas[row.reference.name] ?? []
        }
        return localQuotaAccess?.isVisible(in: workspace.inventoryAccess) == true ? localQuotas : nil
    }

    private var hpaHistoryIsScoped: Bool {
        workspace.namespace.contains(row.namespace) && workspace.canSelectNamespace(row.namespace) && row.reference.uid != nil
    }
    private var detailLoad: DetailLoad {
        .init(row: row.reference, connection: connection, revision: workspace.revision, tab: tab,
              needsScopedQuota: workspace.clusterData?.quotasByNamespace == nil || !workspace.clusterNamespaceScope.contains(row.reference.name),
              namespace: workspace.namespace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Picker(studioText("检查器视图"), selection: $tab) {
                ForEach(tabs) { item in Text(tabTitle(item)).tag(item) }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.small)
            .padding(.horizontal, 12).padding(.bottom, 8)
            .accessibilityIdentifier("desktopClusterInspectorTabs")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    details
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(palette.background)
        }
        .background(palette.surface)
        .foregroundStyle(palette.ink)
        .tint(tint)
        .accessibilityIdentifier("desktopClusterInspector")
        .task(id: detailLoad) { [load = detailLoad] in await loadSupplement(load) }
    }

    private func tabTitle(_ item: Tab) -> String {
        switch item {
        case .overview:
            switch kind {
            case .events: studioText("详情")
            case .horizontalpodautoscalers: studioText("指标")
            default: studioText("概览")
            }
        case .pods: "Pod"
        case .labels: studioText("标签")
        case .quota: studioText("配额")
        case .fields: studioText("原始字段")
        case .conditions: studioText("条件")
        case .history: studioText("伸缩历史")
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                identity.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                actionBar
            }
            VStack(alignment: .leading, spacing: 7) {
                identity.frame(maxWidth: .infinity, alignment: .leading)
                actionBar
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var identity: some View {
        HStack(spacing: 8) {
            Image(systemName: kind.symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 27, height: 27)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.headline.monospaced()).lineLimit(1).truncationMode(.middle).help(row.name)
                    .accessibilityAddTraits(.isHeader)
                Text(metadata).font(.caption2.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle).help(metadata)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 6) {
            DesktopClusterStatus(row: row)
            inspectorActions
            Button(studioText("查看 YAML"), systemImage: "doc.text") {
                workspace.inspectSelection(tab: .yaml)
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(palette.muted)
            .help(studioText("查看 YAML"))
            .accessibilityIdentifier("desktopClusterViewYAML")
        }
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var metadata: String {
        switch kind {
        case .nodes:
            return [row.labels["topology.kubernetes.io/zone"], row.summary.isEmpty ? nil : row.summary].compactMap { $0 }.joined(separator: " · ")
        case .namespaces: return "Namespace"
        case .events: return row.namespace
        default: return row.namespace + " · autoscaling"
        }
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
            } label: {
                inspectorActionLabel(studioText("调度维护"), symbol: "wrench.and.screwdriver")
            }
            .menuStyle(.borderlessButton)
            .foregroundStyle(tint)
            .fixedSize()
            .disabled(workspace.readOnly || row.reference.uid?.isEmpty != false)
            .accessibilityIdentifier("desktopClusterNodeMaintenance")
            editButton(.labels, symbol: "tag")
        case .namespaces:
            if row.namespaceTerminating || row.reference.name.hasPrefix("kube-") {
                Label(studioText("只读"), systemImage: "lock").font(.caption).foregroundStyle(palette.muted)
            } else {
                editButton(.labels, symbol: "tag")
            }
        case .events:
            Button {
                guard let event = row.eventDetail else { return }
                workbench.copy([row.name, row.status, row.namespace, event.targetName,
                               clusterTime(event.lastObserved), event.message].filter { !$0.isEmpty }.joined(separator: "\n"))
                copied = true
            } label: {
                inspectorActionLabel(studioText(copied ? "已复制" : "复制事件"), symbol: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.plain)
            .disabled(row.eventDetail == nil)
            .accessibilityIdentifier("desktopClusterCopyEvent")
        default: editButton(.autoscaler, symbol: "slider.horizontal.3")
        }
    }

    private func editButton(_ mode: ClusterResourceEditMode, symbol: String, quota: DesktopResourceQuota? = nil) -> some View {
        Button {
            workspace.presentClusterEdit(mode, row: row, quota: quota)
        } label: {
            inspectorActionLabel(mode.title, symbol: symbol)
        }
        .buttonStyle(.plain)
        .disabled(!workspace.canEditClusterResource(mode, row: row, quota: quota))
        .accessibilityIdentifier("desktopClusterEdit-" + symbol)
    }

    private func inspectorActionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(tint.opacity(0.13), in: .rect(cornerRadius: 4))
            .contentShape(.rect(cornerRadius: 4))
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
                if !status.conditions.isEmpty {
                    Label(status.conditions.joined(separator: " · "), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(palette.warning)
                }
                panel(studioText("资源用量"), icon: "gauge.with.dots.needle.67percent") {
                    meter("CPU", amount: sample?.usage.cpu, limit: status.allocatable.cpu,
                          fraction: sample?.fraction(\.cpu, of: row, now: date), color: tint)
                    meter(studioText("内存"), amount: sample?.usage.memory, limit: status.allocatable.memory,
                          fraction: sample?.fraction(\.memory, of: row, now: date), color: palette.reference)
                    let pods = workspace.clusterData?.podsByNode.map { $0[row.reference.name]?.count ?? 0 }
                    let capacity = status.podCapacity.flatMap(Int.init)
                    let usage = pods.flatMap { count in capacity.flatMap { $0 > 0 ? Double(count) / Double($0) : nil } }
                    meter("Pod", amount: pods?.formatted(), limit: status.podCapacity, fraction: usage, color: palette.configuration)
                    if workspace.clusterNamespaceScope.configuredNames != nil {
                        note(studioText("Pod 仅含已配置的命名空间"))
                    }
                }
                panel(studioText("节点属性"), icon: "server.rack") {
                    fact("IP", status.internalIP ?? "—")
                    fact(studioText("可用区"), row.labels["topology.kubernetes.io/zone"] ?? "—")
                    fact(studioText("调度"), studioText(status.schedulingDisabled ? "禁止节点调度" : "允许调度"))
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
                .foregroundStyle(tint)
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
                                  fraction: quota.utilization(key), color: palette.reference)
                        }
                    }
                }
            } else if let issue {
                note(issue)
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
                        objectLink(target, title: event.targetName)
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
                    if let history, history.access.isVisible(in: workspace.inventoryAccess) {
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
                    if hpa.metrics.isEmpty { note(studioText("暂无指标数据。")) }
                    ForEach(hpa.metrics) { metric in
                        let observed = metric.current.flatMap(DesktopCompute.quantity)
                        let target = metric.goal.flatMap(DesktopCompute.quantity)
                        let fraction = observed.flatMap { current in target.flatMap { $0 > 0 ? current / $0 : nil } }
                        meter(metric.name + " · " + metric.type, amount: metric.current.map { $0 + metric.suffix },
                              limit: metric.goal.map { $0 + metric.suffix }, fraction: fraction, color: tint)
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
            if row.labels.isEmpty { note(studioText("暂无标签")) }
            ForEach(row.labels.keys.sorted(), id: \.self) { key in
                Text(key + "=" + (row.labels[key] ?? ""))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .padding(4).background(palette.well, in: .rect(cornerRadius: 4))
            }
        }
    }

    private func panel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption.weight(.semibold)).foregroundStyle(tint)
            content()
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border).allowsHitTesting(false) }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func objectLink(_ resource: DesktopResourceReference, title: String) -> some View {
        Button(title, systemImage: "arrow.up.right") { workspace.navigate(to: resource, remember: true) }
            .buttonStyle(.link).foregroundStyle(tint).font(.caption.monospaced()).lineLimit(2).help(title)
            .disabled(!workspace.showsResource(resource.kind) || (!resource.namespace.isEmpty && !workspace.canSelectNamespace(resource.namespace)))
    }

    private func fact(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 5)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.caption)
    }

    @ViewBuilder private func meter(_ title: String, amount: String?, limit: String?, fraction: Double?, color: Color) -> some View {
        fact(title, (amount ?? "—") + " / " + (limit ?? "—"))
        if let fraction, fraction.isFinite {
            DesktopClusterMeter(fraction: fraction, color: fraction >= 1 ? palette.warning : color)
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
            if kind == .namespaces, load.needsScopedQuota, tab == .overview || tab == .quota,
               workspace.canSelectNamespace(row.reference.name) {
                localQuotas = nil
                let result = try await workspace.readClusterQuotas(in: row.reference.name, connection: connection, revision: load.revision)
                guard !Task.isCancelled, load == detailLoad else { return }
                localQuotas = result.rows
                localQuotaAccess = result.access
            } else if kind == .horizontalpodautoscalers, tab == .history, hpaHistoryIsScoped, let uid = row.reference.uid {
                history = nil
                let scope = DesktopInventoryAccess.Scope.list(.events, namespace: .named(row.namespace))
                let access = workspace.inventoryAccess.stamp(for: scope)
                let events = try await workspace.readInspectionEvents(for: row.reference, in: connection, revision: load.revision)
                guard !Task.isCancelled, load == detailLoad else { return }
                let rows = events.rows.filter { $0.eventDetail?.target?.uid == uid && $0.namespace == row.namespace
                    && ["SuccessfulRescale", "FailedRescale"].contains($0.eventDetail?.reason ?? "") }
                    .sorted { ($0.eventDetail?.lastObserved ?? .distantPast) > ($1.eventDetail?.lastObserved ?? .distantPast) }
                history = (rows, access)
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
                    .disabled(working || !allowed || name.trimmed.isEmpty)
                    .accessibilityIdentifier(reviewed == nil ? "desktopClusterNamespacePreview" : "desktopClusterNamespaceConfirm")
            }
        }
        .padding(16).frame(width: 440)
        .disabled(working)
        .interactiveDismissDisabled(working)
    }

    private func submit() {
        guard allowed, !working else { return }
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
                    guard allowed else { throw ResourceMutationFailure.changedScope }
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
