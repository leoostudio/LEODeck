import SwiftUI

private enum PulseSection: String, Identifiable {
    case nodes, pods, jobs, events, nodeMetrics, podMetrics, deployments, statefulsets, daemonsets, cronjobs

    static let headlines: [Self] = [.nodes, .pods, .jobs, .events]
    static let workloads: [Self] = [.deployments, .statefulsets, .daemonsets]
    var id: Self { self }
    var kind: DesktopResourceKind { DesktopResourceKind(rawValue: rawValue) ?? .nodes }

    var title: String {
        switch self {
        case .nodes: studioText("节点")
        case .events: studioText("告警事件")
        case .nodeMetrics: studioText("节点资源")
        case .podMetrics: studioText("Pod 资源")
        default: kind.title
        }
    }

    func access(in namespace: DesktopNamespace) -> DesktopInventoryAccess.Scope {
        switch self {
        case .nodeMetrics: .init(resource: .nodeMetrics, namespace: .all)
        case .podMetrics: .init(resource: .podMetrics, namespace: namespace)
        default: .list(kind, namespace: namespace)
        }
    }

    func rows(_ rows: [DesktopResourceRow], at now: Date) -> [DesktopResourceRow] {
        guard self == .events else { return rows }
        return rows.filter { Self.recentWarning($0, at: now) }
            .sorted { ($0.eventDetail?.lastObserved ?? .distantPast) > ($1.eventDetail?.lastObserved ?? .distantPast) }
    }

    static func recentWarning(_ row: DesktopResourceRow, at now: Date) -> Bool {
        guard row.warning, let time = row.eventDetail?.lastObserved else { return false }
        return (0...1800).contains(now.timeIntervalSince(time))
    }

    var buckets: [PulseBucket] {
        switch self {
        case .nodes: [.ready, .notReady, .unknown]
        case .pods: [.ready, .waiting, .unschedulable, .unready, .failure, .completed, .terminating, .unknown]
        case .jobs: [.running, .succeeded, .failed, .waiting, .suspended, .finishing, .unknown]
        default: []
        }
    }

    func bucket(_ row: DesktopResourceRow) -> PulseBucket {
        switch self {
        case .nodes:
            switch row.nodeStatus?.readiness {
            case .ready: .ready
            case .notReady: .notReady
            default: .unknown
            }
        case .pods:
            switch DesktopPodState(row) {
            case .ready: .ready
            case .waiting: row.podSchedulingBlocked ? .unschedulable : .waiting
            case .unready: .unready
            case .failure: .failure
            case .completed: .completed
            case .terminating: .terminating
            case .unknown: .unknown
            }
        case .jobs:
            switch row.batchStatus {
            case .running: .running
            case .succeeded: .succeeded
            case .failed: .failed
            case .waiting: .waiting
            case .suspended: .suspended
            case .finishing: .finishing
            default: .unknown
            }
        default: .unknown
        }
    }
}

private enum PulseBucket: Identifiable {
    case ready, notReady, waiting, unschedulable, unready, failure, completed, terminating, unknown
    case running, succeeded, failed, suspended, finishing

    var id: Self { self }

    var title: String {
        switch self {
        case .ready: studioText("就绪")
        case .notReady, .unready: studioText("未就绪")
        case .waiting: studioText("等待")
        case .unschedulable: studioText("无法调度")
        case .failure: studioText("故障")
        case .completed: studioText("已完成")
        case .terminating: studioText("终止中")
        case .unknown: studioText("未知")
        case .running: DesktopBatchStatus.running.title
        case .succeeded: DesktopBatchStatus.succeeded.title
        case .failed: DesktopBatchStatus.failed.title
        case .suspended: DesktopBatchStatus.suspended.title
        case .finishing: DesktopBatchStatus.finishing.title
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .ready, .succeeded: palette.positive
        case .waiting, .running: palette.reference
        case .notReady, .failure, .failed: palette.critical
        case .unready, .unschedulable: palette.warning
        case .completed, .finishing: palette.configuration
        case .unknown, .terminating, .suspended: palette.muted
        }
    }
}

private struct PulseResult: Sendable {
    let connection: DesktopConnection
    let access: DesktopInventoryAccess.Scope
    var ticket: DesktopInventoryAccess.Ticket
    var rows: [DesktopResourceRow] = []
    var samples: [DesktopNodeMetric] = []
    var podMetrics: [String: DesktopPodMetric] = [:]
    var updatedAt: Date?
    var error: String?
    var denial: DesktopAccessDenial?
}

private struct PulseIssue: Identifiable {
    let section: PulseSection
    let row: DesktopResourceRow
    let title: String
    let severity: StudioStatusSeverity
    var id: DesktopResourceReference { row.reference }

    var observedChange: Date? {
        guard let status = row.nodeStatus else { return row.jobRun?.finished }
        let condition = status.readiness == .ready ? status.conditions.first : "Ready"
        return status.changes.first { $0.type == condition }?.date
    }
}

struct DesktopPulse: View {
    static let topSection = "status"

    @ObservedObject var workspace: DesktopWorkspace
    @Binding var scrollSection: String?
    @Binding var commandFilter: CommandHistory.Filter

    @Environment(\.colorScheme) private var scheme
    @State private var results: [PulseSection: PulseResult] = [:]
    @State private var detail: Detail?
    private enum Tab: CaseIterable {
        case nodes, workloads, events, activity
        var label: String {
            switch self {
            case .nodes: studioText("节点")
            case .workloads: studioText("工作负载")
            case .events: studioText("警告事件")
            case .activity: studioText("本机活动")
            }
        }
    }

    @State private var tab = Tab.nodes
    @State private var order = PulseOrder.status
    @State private var listMode: Bool?
    @State private var selection: DesktopResourceReference?
    @State private var rackPage = 0
    @State private var nodeInfo = false
    @State private var aiDraft = ""
    @State private var expandedIssues = false
    @State private var history = PulseHistory()
    @State private var hostSource: PulseHostSource?
    @State private var nativeSamples: [DesktopResourceReference: PulseKubelet] = [:]
    @State private var editingSource = false
    @State private var hosts: [String: PulseHost] = [:]
    @State private var hostDate: Date?
    @State private var hostFailed = false

    @State private var commandEntries: [CommandHistory.Entry] = []
    @State private var commandHistoryIssue: String?

    private struct Plan: Equatable {
        let connection: DesktopConnection
        let namespace: DesktopNamespace
        let revision: Int
        let repeats: Bool
        let seconds: Int
        let source: PulseHostSource?
    }

    private struct KubeletPlan: Equatable {
        let refresh: Plan
        let ticket: DesktopInventoryAccess.Ticket
        let targets: [DesktopResourceReference]
    }

    private var kubeletPlan: KubeletPlan? {
        guard let plan = clusterPlan, plan.source == .kubelet, let scope,
              let nodes = result(.nodes, in: scope), nodes.denial == nil, nodes.error == nil else { return nil }
        let targets = nodes.rows.map(\.reference).filter { $0.uid?.isEmpty == false }
        return targets.isEmpty ? nil : .init(refresh: plan, ticket: nodes.ticket, targets: targets)
    }

    private struct Detail {
        let scope: DesktopPulseScope
        let section: PulseSection
        var selected: DesktopResourceReference?
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var scope: DesktopPulseScope? { workspace.pulseScope }
    private var commandContext: String? {
        scope.flatMap { CommandHistory.Metadata.recordableContext($0.connection.context.name) }
    }
    private var clusterPlan: Plan? { plan(for: scope.map { _ in .all }) }
    private var namespacePlan: Plan? { plan(for: scope?.namespace.map(DesktopNamespace.named)) }

    private func plan(for namespace: DesktopNamespace?) -> Plan? {
        guard workspace.isShowingPulse, let scope, let namespace else { return nil }
        return .init(connection: scope.connection, namespace: namespace, revision: workspace.revision,
                     repeats: workspace.autoRefresh, seconds: workspace.refreshIntervals[.pulse], source: namespace == .all ? hostSource : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let scope {
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    let now = max(timeline.date, .now)
                    Group {
                        if let detail, detail.scope == scope {
                            detailView(detail, now: now)
                        } else {
                            dashboard(scope, now: now)
                        }
                    }
                    .onChange(of: pageGuidance(in: scope, now: now), initial: true) { _, value in workspace.aiFocus.pulse = value }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopPulse")
        .onChange(of: workspace.namespace) { aiDraft = "" }
        .onChange(of: scope) {
            rackPage = 0
            detail = nil
            selection = nil
            expandedIssues = false
            if scope == nil { workspace.aiFocus.pulse = nil }
            if commandFilter.context != commandContext { commandFilter.context = nil }
        }
        .onChange(of: workspace.pulseHomeRevision) {
            rackPage = 0
            detail = nil
            selection = nil
            tab = .nodes
            expandedIssues = false
        }
        .onChange(of: workspace.inventoryAccess.ticket(for: .list(.nodes, namespace: .all))) {
            history = PulseHistory()
            selection = nil
            hosts = [:]
            nativeSamples = [:]
            hostDate = nil
        }
        .onChange(of: workspace.inventoryAccess.ticket(for: .init(resource: .nodeMetrics, namespace: .all))) {
            history = PulseHistory()
        }
        .onChange(of: hostSource) {
            hosts = [:]
            nativeSamples = [:]
            hostDate = nil
            hostFailed = false
            history.clearIO()
        }
        .onDisappear { workspace.aiFocus.pulse = nil }
        .task(id: clusterPlan) { [plan = clusterPlan] in
            if let plan { await load(plan, sections: [.nodes, .nodeMetrics], concurrency: 2) }
        }
        .task(id: kubeletPlan) { [plan = kubeletPlan] in
            if let plan { await sampleKubelet(plan) }
        }
        .task(id: namespacePlan) { [plan = namespacePlan] in
            if let plan {
                await load(plan, sections: [.pods, .jobs, .events, .podMetrics] + PulseSection.workloads + [.cronjobs],
                           concurrency: 4)
            }
        }
        .task { await observeCommandHistory() }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top) {
                headerTitle
                Spacer(minLength: 12)
                headerControls
            }
            VStack(alignment: .leading, spacing: 8) {
                headerTitle
                headerControls
            }
        }
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(selection == nil ? studioText("概览") : studioText("对照排查"))
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let scope {
                Label(scope.connection.context.name + "  /  " + (scope.namespace ?? studioText("未选择单一命名空间")),
                      systemImage: "server.rack")
                    .font(.callout.monospaced()).foregroundStyle(palette.reference)
                    .lineLimit(2).textSelection(.enabled).accessibilityIdentifier("desktopPulseScope")
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: 10) {
            if scope != nil {
                if workspace.readOnly {
                    Image(systemName: "lock").foregroundStyle(.secondary).help(studioText("只读模式"))
                        .accessibilityLabel(studioText("只读模式"))
                }
                Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh).toggleStyle(.checkbox)
                Button(action: workspace.refresh) { Image(systemName: "arrow.clockwise") }
                    .help(studioText("刷新资源（⌘R）"))
                    .accessibilityLabel(studioText("刷新资源"))
                    .accessibilityIdentifier("desktopPulseRefresh")
            }
        }
    }

    @ViewBuilder private func accessSummary(_ scope: DesktopPulseScope) -> some View {
        let denied = [PulseSection.nodes, .pods, .jobs, .events, .nodeMetrics, .podMetrics]
            .compactMap { result($0, in: scope) }
            .filter { $0.denial == .forbidden }
        if let issue = workspace.inventoryAccess.authenticationIssue {
            panel(fill: palette.warning.opacity(0.10)) {
                Label(studioText("集群认证失败"), systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.headline).foregroundStyle(palette.warning)
                Text(issue).font(.caption).textSelection(.enabled)
                Text(studioText("概览暂时无法刷新。本地命令统计仍然可用。"))
                    .font(.caption).foregroundStyle(palette.muted)
            }
        } else if !denied.isEmpty {
            let names = denied.map { accessTitle($0.access) }.joined(separator: "、")
            panel(fill: palette.warning.opacity(0.10)) {
                Label(studioText("概览部分可用"), systemImage: "exclamationmark.triangle")
                    .font(.headline).foregroundStyle(palette.warning)
                Text(studioText("当前身份无法读取 \(names)。其他可用模块仍会继续显示。"))
                    .font(.caption)
                Text(studioText("请检查当前 Context 和命名空间的 RBAC 权限。"))
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
    }

    private func accessTitle(_ access: DesktopInventoryAccess.Scope) -> String {
        let scope = access.namespace.name ?? studioText("整个 Context")
        switch access.resource {
        case .list(let kind): return "\(kind.title) · \(scope)"
        case .podMetrics: return studioText("Pod 指标") + " · " + scope
        case .nodeMetrics: return studioText("节点指标") + " · " + scope
        }
    }

    private func commandActivity(now: Date) -> some View {
        let context = commandContext
        let filter = CommandHistory.Filter(range: commandFilter.range,
            context: commandFilter.context == context ? context : nil, includeBackground: commandFilter.includeBackground)
        let entries = commandEntries.filter { filter.contains($0, ending: now) }
        let failures = entries.count { $0.status.isError }
        let successes = entries.filter { $0.status == .success }.map(\.duration)
        let grouped = Dictionary(grouping: entries, by: CommandHistory.Tool.init)
        let toolCounts = grouped.mapValues(\.count)
        let tools = toolCounts.keys.sorted { lhs, rhs in
            let left = toolCounts[lhs, default: 0], right = toolCounts[rhs, default: 0]
            return left == right ? lhs.title < rhs.title : left > right
        }
        return panel {
            HStack {
                Label(studioText("本地工具命令"), systemImage: "terminal")
                    .font(.headline).foregroundStyle(palette.configuration)
                Spacer(minLength: 4)
                DesktopLocalGuide(label: studioText("核对命令范围"), lines: [
                    filter.context.map { "Context · " + $0 } ?? studioText("统计包含本机各环境的命令。"),
                    studioText("共 \(entries.count) 条，失败或超时 \(failures) 条。本机命令耗时包含工具和连接开销。")
                ])
                Button(studioText("查看记录")) { workspace.openCommandHistory(filter: filter) }
                    .buttonStyle(.link).font(.caption)
            }
            Text(studioText("由 LEO Deck 在本机发起")).font(.caption).foregroundStyle(palette.muted)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { commandControls(context: context) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) { commandControls(context: context) }
            }
            if let commandHistoryIssue {
                Label(commandHistoryIssue, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(palette.warning)
            } else if entries.isEmpty {
                Text(studioText("当前筛选范围内没有命令记录。"))
                    .font(.caption).foregroundStyle(palette.muted)
            } else {
                DesktopPulseGrid(minimumColumnWidth: 118, columnOptions: [1, 3], spacing: 8) {
                    commandMetric(studioText("命令总数"), entries.count.formatted())
                    commandMetric(studioText("失败与超时"), failures.formatted(), tint: failures == 0 ? .primary : palette.critical)
                    commandMetric(studioText("P95 耗时"), CommandHistory.p95(successes).map(durationText) ?? "—")
                }
                Divider()
                ForEach(tools, id: \.self) { tool in
                    let records = grouped[tool] ?? []
                    Menu {
                        Button(studioText("查看记录")) {
                            var target = filter
                            target.tool = tool
                            workspace.openCommandHistory(filter: target)
                        }
                        ForEach(CommandHistory.Status.allCases) { status in
                            let count = records.count { $0.status == status }
                            if count > 0 {
                                Button(status.title + " · " + count.formatted()) {
                                    var target = filter
                                    target.tool = tool
                                    target.status = status
                                    workspace.openCommandHistory(filter: target)
                                }
                            }
                        }
                    } label: {
                        infoRow(tool.title, value: records.count.formatted())
                    }
                    .menuStyle(.borderlessButton)
                }
            }
        }
        .accessibilityIdentifier("pulseCommandActivity")
    }

    @ViewBuilder private func commandControls(context: String?) -> some View {
        if let context {
            Picker(studioText("命令范围"), selection: $commandFilter.context) {
                Text(studioText("本机全部")).tag(nil as String?)
                Text(studioText("当前 Context")).tag(Optional(context))
            }.labelsHidden().pickerStyle(.menu)
        }
        Picker(studioText("统计时间范围"), selection: $commandFilter.range) {
            ForEach([CommandHistory.Range.day, .sixHours]) { Text($0.title).tag($0) }
        }.labelsHidden().pickerStyle(.menu)
        Toggle(studioText("含后台"), isOn: $commandFilter.includeBackground).toggleStyle(.checkbox)
    }

    private func commandMetric(_ title: String, _ value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).foregroundStyle(tint).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(palette.well, in: .rect(cornerRadius: 6))
    }

    private func durationText(_ value: TimeInterval) -> String {
        if value < 1 { return "\((value * 1000).formatted(.number.precision(.fractionLength(0)))) ms" }
        return "\(value.formatted(.number.precision(.fractionLength(1)))) s"
    }

    private func fresh(_ section: PulseSection, _ scope: DesktopPulseScope, _ now: Date) -> PulseResult? {
        result(section, in: scope).flatMap { isFresh($0, now: now) ? $0 : nil }
    }

    private func inventory(_ scope: DesktopPulseScope, now: Date) -> PulseInventory {
        let measured = hostDate.map { now.timeIntervalSince($0) <= 120 } == true && hostSource != nil && hostSource != .kubelet
        return PulseInventory(rows: fresh(.nodes, scope, now)?.rows ?? [],
                              pods: fresh(.pods, scope, now)?.rows,
                              samples: fresh(.nodeMetrics, scope, now)?.samples ?? [],
                              hosts: measured ? hosts : [:], now: now, native: hostSource == .kubelet ? nativeSamples : [:])
    }

    private func dashboard(_ scope: DesktopPulseScope, now: Date) -> some View {
        let data = inventory(scope, now: now)
        let issues = priorityIssues(in: scope, now: now)
        let events = fresh(.events, scope, now).map { PulseSection.events.rows($0.rows, at: now) }
        return GeometryReader { geometry in
            let width = min(geometry.size.width, 1440)
            if let selection {
                comparison(data, selection: selection, scope: scope, events: events, now: now, width: width)
            } else {
                let showComposer = workspace.shows(.aiAssistant) && !workspace.isAssistantVisible
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        accessSummary(scope)
                        DesktopPulseGrid(minimumColumnWidth: 341, columnOptions: [1, 2], equalHeight: true) {
                            capacity(data, scope: scope, now: now)
                                #if DESKTOP_GUI_REGRESSION
                                .background(DesktopGUIRegression.probe(.pulseCapacity))
                                #endif
                            priorities(issues, data: data, scope: scope, now: now)
                        }.id(Self.topSection)
                        strip(data, scope: scope, now: now)
                        navigation(data, events: events, scope: scope, width: width)
                        switch tab {
                        case .nodes:
                            if scope.namespace == nil { namespacePrompt }
                            nodeList(data, scope: scope, now: now, width: width, comparing: false)
                        case .workloads:
                            if scope.namespace != nil {
                                DesktopPulseGrid(minimumColumnWidth: 240, columnOptions: [1, 2]) {
                                    headline(.pods, in: scope, now: now)
                                    headline(.jobs, in: scope, now: now)
                                    workloads(scope, now: now)
                                    schedules(scope, now: now)
                                    resourceDistribution(scope, now: now)
                                    podResources(scope, now: now)
                                }
                            } else { namespacePrompt }
                        case .events:
                            if scope.namespace != nil {
                                eventList(events, scope: scope, now: now)
                            } else { namespacePrompt }
                        case .activity: commandActivity(now: now).id("command-activity")
                        }
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: 1440, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    // Only the scroll tail clears the floating field. The viewport stays full height.
                    .padding(.bottom, showComposer ? PulseAIComposer.clearance : 8)
                }
                .scrollPosition(id: $scrollSection, anchor: .top)
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.pulseScroll))
                #endif
                .overlay(alignment: .bottom) {
                    if showComposer {
                        PulseAIComposer(workspace: workspace, assistant: workspace.aiAssistant,
                                        suggestions: aiQuestions(in: scope, issues: issues, now: now),
                                        palette: palette, question: $aiDraft)
                            .id(workspace.namespace)
                    }
                }
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.pulseViewport))
                #endif
            }
        }
    }

    @ViewBuilder private func strip(_ data: PulseInventory, scope: DesktopPulseScope, now: Date) -> some View {
        if !data.nodes.isEmpty {
            let monitor = workspace.healthFeed?.overviewSamples?(scope.connection) ?? []
            PulseHealthStrip(states: history.states(now: now, monitor: monitor), now: now, palette: palette)
        }
    }

    private func navigation(_ data: PulseInventory, events: [DesktopResourceRow]?, scope: DesktopPulseScope, width: CGFloat) -> some View {
        let layout = width >= 760 ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        return layout {
            Picker(studioText("概览"), selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { value in
                    let count = value == .events ? events?.count : value == .nodes && !data.nodes.isEmpty ? data.nodes.count : nil
                    Text(value.label + (count.map { "  " + $0.formatted() } ?? "")).tag(value)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(maxWidth: 440, alignment: .leading)
            if tab == .nodes {
                HStack {
                    if let pods = data.pods, let namespace = scope.namespace {
                        let ready = pods.count { DesktopPodState($0) == .ready }
                        Button { open(.pods, in: scope) } label: {
                            Text(namespace + " · Pods " + "\(ready)/\(pods.count)").lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.link).font(.callout).help(studioText("就绪 / 总数"))
                    }
                    Spacer(minLength: 0)
                    sortMenu
                    Picker(studioText("节点视图"), selection: Binding(get: { listMode ?? (data.nodes.count > 12) },
                                                                 set: { listMode = $0 })) {
                        Image(systemName: "square.grid.2x2").tag(false).help(studioText("卡片"))
                        Image(systemName: "list.bullet").tag(true).help(studioText("列表"))
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 70)
                }
            }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker(studioText("排序"), selection: $order) {
                ForEach(PulseOrder.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } label: {
            Label(order.title, systemImage: "arrow.up.arrow.down")
        }.menuStyle(.borderlessButton).fixedSize()
    }

    private func select(_ node: PulseNode) {
        selection = node.id
        nodeInfo = false
        tab = .nodes
    }

    @ViewBuilder private func nodeList(_ data: PulseInventory, scope: DesktopPulseScope, now: Date,
                                       width: CGFloat, comparing: Bool) -> some View {
        let compact = comparing || (listMode ?? (data.nodes.count > 12))
        if data.nodes.isEmpty {
            panel {
                if fresh(.nodes, scope, now) != nil { Text(studioText("暂无资源")) }
                freshness(result(.nodes, in: scope), now: now)
            }
        } else {
            if !comparing {
                HStack {
                    Text((compact ? "" : studioText("近 1 小时") + " · ") + (hostSource == nil ? "CPU / RAM" : "CPU / RAM / I/O (MiB/s)"))
                    Spacer()
                    Button(studioText("查看节点列表")) { open(.nodes, in: scope) }.buttonStyle(.link)
                }.font(.caption).foregroundStyle(palette.muted)
            }
            let spacing: CGFloat = 10
            let minimumTileWidth: CGFloat = hostSource == nil ? 320 : 350
            let fitting = Int((width + spacing) / (minimumTileWidth + spacing))
            let columns = compact ? 1 : max(1, min(3, fitting))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns), spacing: compact ? 4 : spacing) {
                ForEach(order.ordered(data.nodes)) { node in
                    PulseNodeTile(node: node, palette: palette, compact: compact, selected: selection == node.id,
                                  showsIO: hostSource != nil, showsZone: order == .zone,
                                  history: history, now: now) { select(node) }
                }
            }
        }
    }

    private func eventList(_ events: [DesktopResourceRow]?, scope: DesktopPulseScope, now: Date) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(studioText("近 30 分钟的可见告警")).font(.headline)
                Spacer()
                if workspace.showsResource(.events), events != nil {
                    Button(studioText("打开 Events")) { workspace.openPulseResources(.events, in: scope) }
                }
            }
            freshness(result(.events, in: scope), now: now)
            if let events {
                if events.isEmpty { Text(studioText("近 30 分钟无可见告警")).foregroundStyle(palette.muted) }
                ForEach(events) { row in
                    Button { workspace.openPulseResources(.events, in: scope, selecting: row.reference) } label: {
                        item(row, status: row.eventDetail?.reason ?? row.status, severity: .attention,
                             navigable: workspace.showsResource(.events))
                    }.buttonStyle(.plain).disabled(!workspace.showsResource(.events))
                    Divider()
                }
            }
        }.padding(12).background(palette.surface, in: .rect(cornerRadius: 10))
    }

    // Keep recommended prompts independent of resource names, log lines and event text.
    private func aiQuestions(in scope: DesktopPulseScope, issues: [PulseIssue], now: Date) -> [String] {
        var categories = Set(issues.map { $0.section.kind })
        if let events = result(.events, in: scope), isFresh(events, now: now),
           events.rows.contains(where: { PulseSection.recentWarning($0, at: now) }) {
            categories.insert(.events)
        }
        let metrics = result(.nodeMetrics, in: scope)
        let hasMetrics = metrics.map { isFresh($0, now: now) && !$0.samples.isEmpty } ?? false
        return AIClusterSummary.recommendedQuestions(categories: categories, hasMetrics: hasMetrics)
    }

    private var namespacePrompt: some View {
        panel {
            Label(studioText("选择一个命名空间"), systemImage: "folder")
                .font(.headline)
            Text(studioText("在工具栏选择单一命名空间以查看 Pods、Jobs、告警和 Pod 资源使用。"))
                .font(.caption).foregroundStyle(palette.muted)
        }.id("namespace")
    }

    private func headline(_ section: PulseSection, in scope: DesktopPulseScope, now: Date) -> some View {
        let value = result(section, in: scope)
        let tint = switch section {
        case .nodes: palette.reference
        case .pods: palette.positive
        case .jobs: palette.configuration
        default: palette.warning
        }
        let rows = value?.rows ?? []
        let counts = countsFor(section, rows: rows)
        let mainValue = switch section {
        case .nodes, .pods: "\((counts[.ready] ?? 0).formatted()) / \(rows.count.formatted())"
        case .jobs: (counts[.running] ?? 0).formatted()
        default: rows.count.formatted()
        }
        let note = switch section {
        case .nodes: studioText("就绪 / 总数") + " · " + studioText("未就绪") + " " + (counts[.notReady] ?? 0).formatted()
        case .pods: studioText("就绪 / 总数") + " · " + studioText("故障") + " " + (counts[.failure] ?? 0).formatted()
        case .jobs: studioText("运行中") + " · " + studioText("失败") + " " + (counts[.failed] ?? 0).formatted() +
            " · " + studioText("成功") + " " + (counts[.succeeded] ?? 0).formatted()
        default: studioText("近 30 分钟的可见告警")
        }
        let card = panel {
            HStack {
                Label(section.title, systemImage: section == .events ? "bell" : section.kind.symbol)
                    .font(.headline).foregroundStyle(tint)
                Spacer(minLength: 0)
                if value?.updatedAt != nil {
                    Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(palette.muted)
                        .accessibilityHidden(true)
                }
            }
            if value?.updatedAt != nil {
                Text(mainValue).font(.title2.weight(.semibold).monospacedDigit())
                Text(note).font(.caption)
            }
            Text(section == .nodes ? studioText("整个 Context") : scope.namespace ?? "—")
                .font(.caption).foregroundStyle(palette.muted)
            freshness(value, now: now)
        }
        return Group {
            if value?.updatedAt != nil {
                Button { open(section, in: scope) } label: { card.contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityHint(studioText("打开 \(section.title)"))
            } else {
                card.accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("pulseCard." + section.rawValue)
    }

    private func resourceDistribution(_ scope: DesktopPulseScope, now: Date) -> some View {
        panel {
            Text(studioText("资源状态分布")).font(.headline)
            distribution(.nodes, in: scope, now: now)
            if scope.namespace != nil {
                Divider()
                distribution(.pods, in: scope, now: now)
                Divider()
                distribution(.jobs, in: scope, now: now)
            }
        }
    }

    @ViewBuilder private func distribution(_ section: PulseSection, in scope: DesktopPulseScope, now: Date) -> some View {
        let value = result(section, in: scope)
        let rows = value?.rows ?? []
        let counts = countsFor(section, rows: rows)
        let buckets = section.buckets.filter { counts[$0, default: 0] > 0 }
        let secondaryCount = section == .nodes ? rows.count(where: { $0.nodeStatus?.schedulingDisabled == true })
            : section == .pods ? rows.count(where: { section.bucket($0) == .ready && $0.restarts > 0 }) : 0
        HStack {
            Text(section.title).font(.subheadline.weight(.medium))
            Spacer()
            Text(section == .nodes ? studioText("整个 Context") : scope.namespace ?? "—")
                .font(.caption).foregroundStyle(palette.muted)
        }
        if !buckets.isEmpty {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(buckets) { bucket in
                        Rectangle().fill(bucket.color(palette))
                            .frame(width: geometry.size.width * CGFloat(counts[bucket, default: 0]) / CGFloat(rows.count))
                    }
                }
                .clipShape(.capsule)
            }
            .frame(height: 8).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { legend(buckets, counts: counts) }
                    .fixedSize(horizontal: true, vertical: false)
                DesktopPulseGrid(minimumColumnWidth: 128, columnOptions: [1, 2, 3, 4], spacing: 6) {
                    legend(buckets, counts: counts)
                }
            }
        } else if value?.updatedAt != nil {
            Text(studioText("暂无资源")).font(.caption).foregroundStyle(palette.muted)
        }
        if secondaryCount > 0 {
            Text(section == .nodes ? studioText("\(secondaryCount) 个节点已封锁调度")
                 : studioText("\(secondaryCount) 个正常 Pod 有历史重启"))
                .font(.caption).foregroundStyle(palette.muted)
        }
        if value?.updatedAt == nil || value?.error != nil { freshness(value, now: now) }
    }

    private func legend(_ buckets: [PulseBucket], counts: [PulseBucket: Int]) -> some View {
        ForEach(buckets) { bucket in
            HStack(spacing: 4) {
                Capsule().fill(bucket.color(palette)).frame(width: 3, height: 12).accessibilityHidden(true)
                Text(bucket.title)
                Text(counts[bucket, default: 0].formatted()).monospacedDigit()
            }
            .font(.caption).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func priorities(_ issues: [PulseIssue], data: PulseInventory, scope: DesktopPulseScope, now: Date) -> some View {
        let core: [PulseSection] = scope.namespace == nil ? [.nodes] : [.nodes, .pods, .jobs]
        let missing = core.filter { section in
            guard let rows = fresh(section, scope, now)?.rows else { return true }
            return rows.isEmpty && section == .nodes || rows.contains { section.bucket($0) == .unknown }
        }
        let groups = issues.filter { issue in
            guard issue.section == .pods, let name = issue.row.node, let node = data.byName[name] else { return true }
            // Only fold Pods into an existing node issue. Unrelated failures on a healthy node remain actionable.
            return node.row.nodeStatus?.readiness == .ready && node.row.nodeStatus?.conditions.isEmpty == true
        }
        return DesktopPulsePanel(stretch: true) {
            HStack {
                Label(studioText("需关注"), systemImage: "bell.badge").font(.headline)
                Text(groups.count.formatted()).foregroundStyle(palette.muted)
                Spacer()
                if groups.count > 3 {
                    Button(expandedIssues ? studioText("收起") : studioText("查看全部")) { expandedIssues.toggle() }
                        .buttonStyle(.link)
                }
            }
            if !missing.isEmpty {
                Label(studioText("核心数据覆盖不完整") + " · " + missing.map(\.title).joined(separator: " / "),
                      systemImage: "questionmark.circle").foregroundStyle(palette.warning).font(.caption)
            }
            if groups.isEmpty {
                Label(missing.isEmpty ? studioText("未发现异常") : studioText("状态待确认"), systemImage: missing.isEmpty ? "checkmark.circle" : "questionmark.circle")
                    .foregroundStyle(missing.isEmpty ? palette.positive : palette.muted)
                    .frame(maxWidth: .infinity, minHeight: 85, maxHeight: .infinity)
            }
            ForEach(groups.prefix(expandedIssues ? groups.count : 3)) { issue in
                let node = issue.section == .nodes ? data.byName[issue.row.name] : issue.row.node.flatMap { data.byName[$0] }
                let count = issue.section == .nodes ? node?.problems.count ?? 0 : 0
                let extra = count == 0 ? "" : " · " + studioText("\(count) 个异常 Pod")
                Divider()
                HStack(spacing: 6) {
                    Button {
                        if let node { select(node) }
                        else { open(issue.section, in: scope, selecting: issue.row.reference) }
                    } label: {
                        HStack(spacing: 9) {
                            DesktopResourceIdentityIcon(symbol: issue.section.kind.symbol, tint: palette.color(for: issue.severity))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(issue.row.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                                let label = issue.section == .nodes ? "" : " · " + issue.row.namespace + (node.map { " · " + $0.row.name } ?? "")
                                Text(issue.title + extra + label).font(.caption).foregroundStyle(palette.color(for: issue.severity))
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 2)
                            if let date = issue.observedChange, date <= now {
                                Text(date, style: .relative).font(.caption).foregroundStyle(palette.muted)
                                    .help(date.formatted())
                            }
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(palette.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 35, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(issue.row.name)
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.pulseIssue(issue.row.name), message: String(count)))
                    #endif
                    if workspace.canDiagnose(issue.row) {
                        Button { workspace.diagnose(issue.row, in: scope.connection) } label: {
                            Label(studioText("AI 辅助诊断"), systemImage: "sparkles").labelStyle(.iconOnly)
                        }.buttonStyle(.borderless).help(studioText("AI 辅助诊断"))
                    }
                }
            }
        }
    }

    private func workloads(_ scope: DesktopPulseScope, now: Date) -> some View {
        panel {
            Text(studioText("工作负载")).font(.headline)
            ForEach(PulseSection.workloads) { section in
                let value = result(section, in: scope)
                HStack {
                    Button(section.title) { open(section, in: scope) }
                        .buttonStyle(.link).disabled(value?.updatedAt == nil)
                    Spacer(minLength: 4)
                    if let value, value.updatedAt != nil {
                        let healthy = value.rows.count(where: isHealthyWorkload)
                        Text("\(healthy.formatted()) / \(value.rows.count.formatted())").monospacedDigit()
                            .accessibilityLabel(studioText("健康 / 总数") + " \(healthy) / \(value.rows.count)")
                    }
                }
                freshness(value, now: now)
            }
        }
    }

    private func isHealthyWorkload(_ row: DesktopResourceRow) -> Bool {
        if row.reference.kind.hasReplicaWorkbench { return row.workloadStatus == .healthy }
        guard let progress = row.workloadProgress, progress.currentGeneration != false,
              let desired = progress.desired, desired > 0, let ready = progress.ready else { return false }
        return ready >= desired
    }

    private func schedules(_ scope: DesktopPulseScope, now: Date) -> some View {
        let value = result(.cronjobs, in: scope)
        return panel {
            HStack {
                Text(studioText("批处理计划")).font(.headline)
                Spacer()
                if value?.updatedAt != nil {
                    Button { open(.cronjobs, in: scope) } label: { Image(systemName: "arrow.up.right") }
                        .buttonStyle(.plain).accessibilityLabel(studioText("查看计划"))
                }
            }
            if let value, value.updatedAt != nil {
                infoRow(DesktopBatchStatus.enabled.title, value: value.rows.count(where: { $0.batchStatus == .enabled }).formatted())
                infoRow(DesktopBatchStatus.paused.title, value: value.rows.count(where: { $0.batchStatus == .paused }).formatted())
            }
            freshness(value, now: now)
        }
    }

    private func capacity(_ data: PulseInventory, scope: DesktopPulseScope, now: Date) -> some View {
        let rows = data.nodes.map(\.row)
        let metrics = result(.nodeMetrics, in: scope)
        return DesktopPulsePanel(stretch: true) {
            HStack {
                Text(studioText("集群资源")).font(.headline)
                Spacer()
                Text(studioText("用量 / 可分配")).font(.caption).foregroundStyle(palette.muted)
            }
            if !rows.isEmpty {
                HStack(spacing: 12) {
                    PulseNodeRack(nodes: PulseOrder.name.ordered(data.nodes), palette: palette, page: $rackPage, select: select)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("\(data.ready) / \(rows.count)").font(.title2.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(data.ready == rows.count ? palette.ink : palette.critical)
                            Text(studioText("节点就绪")).font(.caption)
                        }
                        nodeMeter("CPU", unit: studioText("核"), field: \.cpu, divisor: 1, color: palette.reference,
                                  nodes: rows, samples: data.metrics, now: now)
                        nodeMeter(studioText("内存"), unit: "GiB", field: \.memory, divisor: 1_073_741_824, color: palette.configuration,
                                  nodes: rows, samples: data.metrics, now: now)
                    }
                }
                let capacities = Set(rows.compactMap { row -> String? in
                    guard let cpu = row.nodeStatus?.allocatable.cpu, let memory = row.nodeStatus?.allocatable.memory.flatMap(DesktopCompute.quantity),
                          memory.isFinite else { return nil }
                    return cpu + " CPU · " + (memory / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1))) + " GiB"
                })
                HStack {
                    Text(studioText("控制平面") + " \(data.controls) · " + studioText("工作节点") + " \(rows.count - data.controls)")
                    Spacer()
                    if capacities.count == 1, let spec = capacities.first { Text(spec) }
                    else if capacities.count > 1 { Text(studioText("\(capacities.count) 种规格")) }
                }.font(.caption).foregroundStyle(palette.muted)
            } else { freshness(result(.nodes, in: scope), now: now) }
            Divider()
            HStack {
                if hostSource == nil { freshness(metrics, now: now, metrics: true) }
                let io = data.nodes.compactMap { $0.host?.throughput }
                if !io.isEmpty {
                    Text("I/O " + io.reduce(0, +).formatted(.number.precision(.fractionLength(0...1))) + " MiB/s · \(io.count)/\(rows.count)")
                } else if hostSource == .kubelet {
                    if nativeSamples.values.contains(where: { $0.counters != nil }) {
                        Text(studioText("I/O 等待第二次采样")).foregroundStyle(palette.muted)
                    } else if nativeSamples.values.contains(where: { $0.denied }) {
                        Text(studioText("权限不足") + " · nodes/proxy").foregroundStyle(palette.warning)
                    } else {
                        Text(nativeSamples.isEmpty ? studioText("读取中") : studioText("I/O 暂无计数器"))
                            .foregroundStyle(palette.muted)
                    }
                } else if hostSource != nil {
                    Text(hostFailed ? studioText("读取失败") : studioText("暂无有效样本")).foregroundStyle(palette.warning)
                }
                Spacer(minLength: 0)
                Button(hostSource?.title ?? studioText("接入主机指标")) { editingSource = true }
                    .buttonStyle(.link).popover(isPresented: $editingSource) { PulseSourceForm(source: $hostSource) }
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.pulseHostSource, action: {
                        hostSource = .kubelet
                    }))
                    .background(DesktopGUIRegression.probe(.pulseFallback, action: {
                        hostSource = PulsePrometheus(namespace: "qa", service: "fixture-metrics", port: "9090").map(PulseHostSource.prometheus)
                    }))
                    #endif
            }.font(.caption)
            if hostSource != nil { freshness(metrics, now: now, metrics: true) }
        }
    }

    private func podResources(_ scope: DesktopPulseScope, now: Date) -> some View {
        let value = result(.podMetrics, in: scope)
        let pods = result(.pods, in: scope).flatMap { isFresh($0, now: now) ? $0.rows : nil }
        return panel {
            Text(studioText("Pod 资源使用")).font(.headline)
            Text(scope.namespace ?? "—").font(.caption).foregroundStyle(palette.muted)
            if let value, isFresh(value, now: now) {
                if let pods {
                    let usage = DesktopPodMetric.summarize(value.podMetrics, for: pods, now: now)
                    if usage.samples > 0 {
                        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
                        infoRow("CPU", value: (usage.cpu * 1000).formatted(format) + " m")
                        infoRow(studioText("内存"), value: (usage.memory / 1_048_576).formatted(format) + " MiB")
                        Text(studioText("\(usage.samples) / \(pods.count) 个 Pod 有有效样本"))
                            .font(.caption).foregroundStyle(palette.muted)
                    } else {
                        Text(studioText("暂无有效 Pod 指标。")).font(.caption).foregroundStyle(palette.muted)
                    }
                } else {
                    Text(studioText("需要有效的 Pod 清单才能汇总用量。")).font(.caption).foregroundStyle(palette.muted)
                }
            }
            freshness(value, now: now, metrics: true)
        }
        .accessibilityIdentifier("pulsePodResources")
    }

    @ViewBuilder private func nodeMeter(_ title: String, unit: String, field: KeyPath<DesktopCompute, String?>,
                                         divisor: Double, color: Color, nodes: [DesktopResourceRow],
                                         samples: [String: DesktopNodeMetric], now: Date) -> some View {
        let pairs = nodes.compactMap { row -> (Double, Double)? in
            guard let sample = samples[row.reference.name],
                  sample.fraction(field, of: row, now: now) != nil,
                  let usage = sample.usage[keyPath: field].flatMap(DesktopCompute.quantity), usage.isFinite, usage >= 0,
                  let capacity = row.nodeStatus?.allocatable[keyPath: field].flatMap(DesktopCompute.quantity),
                  capacity.isFinite, capacity > 0 else { return nil }
            return (usage, capacity)
        }
        let used = pairs.reduce(0) { $0 + $1.0 }
        let allocatable = pairs.reduce(0) { $0 + $1.1 }
        if !pairs.isEmpty, allocatable.isFinite, used.isFinite {
            let ratio = used / allocatable
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
            let selection = "\((used / divisor).formatted(format)) / \((allocatable / divisor).formatted(format)) \(unit)"
            HStack {
                Text(title)
                Spacer(minLength: 2)
                Text(selection).lineLimit(1).minimumScaleFactor(0.8)
            }.font(.callout.monospacedDigit())
            PulseBar(value: ratio, color: color)
            Text(ratio.formatted(.percent.precision(.fractionLength(0))) + " · " +
                 studioText("采样 \(pairs.count)/\(nodes.count)"))
                .font(.caption).foregroundStyle(palette.muted)
        } else {
            infoRow(title, value: studioText("暂无有效样本"))
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).fixedSize()
                Spacer(minLength: 4)
                Text(value).monospacedDigit().fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(value).monospacedDigit()
            }
        }
        .font(.callout)
    }

    private func panel<Content: View>(fill: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        DesktopPulsePanel(fill: fill, content: content)
    }

    @ViewBuilder private func freshness(_ value: PulseResult?, now: Date, metrics: Bool = false) -> some View {
        if let error = value?.error {
            let label = value?.denial == .forbidden ? studioText("无读取权限")
                : metrics ? studioText("指标不可用")
                : value?.updatedAt != nil ? studioText("刷新失败 · 显示上次结果")
                : studioText("读取失败")
            Label(label, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(palette.warning).help(error)
                .accessibilityHint(error)
        }
        if let value, let updatedAt = value.updatedAt {
            let label = isFresh(value, now: now) || value.error != nil ? studioText("更新于 ") : studioText("数据已过期 · ")
            Text(label + updatedAt.formatted(date: .omitted, time: .standard))
                .font(.caption2).foregroundStyle(palette.muted)
        } else if value == nil, workspace.inventoryAccess.authenticationIssue == nil {
            ProgressView().controlSize(.small).accessibilityLabel(studioText("正在读取资源"))
        }
    }

    private func detailView(_ detail: Detail, now: Date) -> some View {
        let section = detail.section
        let value = result(section, in: detail.scope)
        let rows = section.rows(value?.rows ?? [], at: now)
        let selected = rows.first { $0.reference == detail.selected }
        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    detailActions(detail, isSelected: selected != nil, canOpenEvents: value?.updatedAt != nil)
                    Text(selected?.name ?? section.title).font(.headline).textSelection(.enabled).fixedSize()
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 6) {
                    detailActions(detail, isSelected: selected != nil, canOpenEvents: value?.updatedAt != nil)
                    Text(selected?.name ?? section.title).font(.headline).textSelection(.enabled)
                }
            }
            Text(section.kind.clusterScoped ? studioText("整个 Context") : detail.scope.namespace ?? "—")
                .font(.caption).foregroundStyle(palette.muted)
            if workspace.inventoryAccess.authenticationIssue != nil {
                accessSummary(detail.scope)
            }
            freshness(value, now: now)
            if let selected {
                ScrollView {
                    panel {
                        item(selected, status: rowStatus(selected, in: section).title,
                             severity: rowStatus(selected, in: section).severity, navigable: false)
                        if let node = selected.nodeStatus {
                            if node.schedulingDisabled { Text(studioText("已封锁调度")) }
                            if !node.conditions.isEmpty { Text(node.conditions.joined(separator: " · ")) }
                            if !node.allocatable.title.isEmpty { infoRow(studioText("可分配"), value: node.allocatable.title) }
                        }
                    }
                }
            } else {
                detailRows(rows, detail: detail, hasInventory: value?.updatedAt != nil)
            }
        }
    }

    private func detailActions(_ detail: Detail, isSelected: Bool, canOpenEvents: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                if isSelected { self.detail?.selected = nil }
                else { self.detail = nil }
            } label: {
                Label(isSelected ? detail.section.title : studioText("返回概览"), systemImage: "chevron.left")
            }
            if detail.section == .events, canOpenEvents, workspace.showsResource(.events) {
                Button(studioText("打开 Events")) {
                    workspace.openPulseResources(.events, in: detail.scope)
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func detailRows(_ rows: [DesktopResourceRow], detail: Detail, hasInventory: Bool) -> some View {
        let section = detail.section
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if rows.isEmpty, hasInventory {
                    Text(section == .events ? studioText("近 30 分钟无可见告警") : studioText("暂无资源"))
                        .foregroundStyle(palette.muted)
                }
                ForEach(rows) { row in
                    let status = rowStatus(row, in: section)
                    if section == .events, !workspace.showsResource(.events) {
                        item(row, status: status.title, severity: status.severity, navigable: false)
                    } else {
                        Button {
                            if section == .events {
                                workspace.openPulseResources(.events, in: detail.scope, selecting: row.reference)
                            } else {
                                self.detail?.selected = row.reference
                            }
                        } label: {
                            item(row, status: status.title, severity: status.severity, navigable: true)
                        }.buttonStyle(.plain)
                    }
                    Divider()
                }
            }
        }
    }

    private func item(_ row: DesktopResourceRow, status: String, severity: StudioStatusSeverity, navigable: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: severity == .failure ? "xmark.circle" : severity == .attention ? "exclamationmark.triangle" : "circle")
                .foregroundStyle(palette.color(for: severity)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                let target = row.eventDetail.flatMap { $0.targetName.isEmpty ? nil : $0.targetName }
                let time = (row.eventDetail?.lastObserved ?? row.jobRun?.finished)?.formatted(date: .omitted, time: .shortened)
                Text(([status, row.namespace.isEmpty ? studioText("整个 Context") : row.namespace] + [target, time].compactMap { $0 })
                    .joined(separator: " · "))
                    .font(.caption).foregroundStyle(palette.muted)
            }
            Spacer(minLength: 0)
            if navigable { Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted).accessibilityHidden(true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func open(_ section: PulseSection, in scope: DesktopPulseScope, selecting resource: DesktopResourceReference? = nil) {
        guard let value = result(section, in: scope), value.updatedAt != nil else { return }
        if !workspace.showsResource(section.kind) {
            detail = .init(scope: scope, section: section, selected: resource)
        } else {
            workspace.openPulseResources(section.kind, in: scope, selecting: resource)
        }
    }

    private func rowStatus(_ row: DesktopResourceRow, in section: PulseSection) -> StudioStatus {
        if section == .nodes {
            switch section.bucket(row) {
            case .notReady: return .init(title: studioText("未就绪"), severity: .failure)
            case .unknown: return .init(title: studioText("状态待确认"), severity: .neutral)
            default: return .init(title: studioText("就绪"), severity: .healthy)
            }
        }
        return row.presentationStatus
    }

    private func countsFor(_ section: PulseSection, rows: [DesktopResourceRow]) -> [PulseBucket: Int] {
        rows.reduce(into: [:]) { $0[section.bucket($1), default: 0] += 1 }
    }

    private func pageGuidance(in scope: DesktopPulseScope, now: Date) -> DesktopPulseGuidance? {
        guard workspace.shows(.aiAssistant) else { return nil }
        let focused = detail.flatMap { $0.scope == scope ? $0 : nil }
            ?? selection.map { Detail(scope: scope, section: .nodes, selected: $0) }
        var failures: [String] = [], gaps: [String] = []
        var stamps: [DesktopInventoryAccess.Stamp] = []
        let sections = PulseSection.headlines + PulseSection.workloads + [.cronjobs, .nodeMetrics, .podMetrics]
        for section in sections where focused == nil || focused?.section == section {
            guard let value = result(section, in: scope) else { continue }
            if value.denial != nil {
                failures.append(section.title + " · " + studioText("权限不足"))
                continue
            }
            stamps.append(workspace.inventoryAccess.stamp(for: value.access))
            if value.error != nil || (value.updatedAt != nil && !isFresh(value, now: now)) {
                let date = value.updatedAt.map { $0.formatted() } ?? studioText("无可用数据")
                failures.append(section.title + " · " + studioText("上次更新 \(date)"))
            }
        }
        if focused == nil, let pods = result(.pods, in: scope), isFresh(pods, now: now),
           let value = result(.podMetrics, in: scope), isFresh(value, now: now) {
            let count = DesktopPodMetric.summarize(value.podMetrics, for: pods.rows, now: now).samples
            if count < pods.rows.count { gaps.append(studioText("\(count) / \(pods.rows.count) 个 Pod 有有效样本")) }
        }
        if focused == nil, let nodes = result(.nodes, in: scope), isFresh(nodes, now: now),
           let value = result(.nodeMetrics, in: scope), isFresh(value, now: now) {
            let measured = Set(value.samples.compactMap { sample -> String? in
                guard let time = DesktopCronJobTiming.timestamp(sample.timestamp),
                      (-10...120).contains(now.timeIntervalSince(time)) else { return nil }
                return sample.metadata.name
            })
            let count = nodes.rows.filter { measured.contains($0.name) }.count
            if count < nodes.rows.count { gaps.append(studioText("\(count) / \(nodes.rows.count) 个节点有有效样本")) }
        }
        var candidates = priorityIssues(in: scope, now: now).map(\.row.reference)
        if let events = result(.events, in: scope), isFresh(events, now: now) {
            candidates += PulseSection.events.rows(events.rows, at: now).map(\.reference)
        }
        if let focused {
            candidates = candidates.filter { $0.kind == focused.section.kind && (focused.selected == nil || $0 == focused.selected) }
            if candidates.isEmpty && failures.isEmpty { return nil }
        }
        let targets = candidates.filter {
            workspace.showsResource($0.kind) && $0.uid?.isEmpty == false &&
                ($0.kind.clusterScoped || $0.namespace == scope.namespace)
        }
        return .init(identity: workspace.inventoryAccess.identity, namespace: workspace.namespace,
                     revision: workspace.revision, failures: failures, coverage: gaps, targets: Array(targets.prefix(1)), stamps: stamps)
    }

    private func priorityIssues(in scope: DesktopPulseScope, now: Date) -> [PulseIssue] {
        [PulseSection.nodes, .pods, .jobs].flatMap { section -> [PulseIssue] in
            guard let value = result(section, in: scope), isFresh(value, now: now) else { return [] }
            return value.rows.compactMap { row in
                let bucket = section.bucket(row)
                let status: StudioStatus
                switch section {
                case .nodes:
                    if bucket == .notReady || bucket == .unknown { status = rowStatus(row, in: section) }
                    else if let conditions = row.nodeStatus?.conditions, !conditions.isEmpty {
                        status = .init(title: conditions.joined(separator: ", "), severity: .attention)
                    } else { return nil }
                case .pods:
                    if bucket == .unschedulable { status = .init(title: bucket.title, severity: .attention) }
                    else if bucket == .failure || bucket == .unready { status = row.presentationStatus }
                    else { return nil }
                case .jobs:
                    guard bucket == .failed, let finished = row.jobRun?.finished,
                          (0...86_400).contains(now.timeIntervalSince(finished)) else { return nil }
                    status = .init(title: studioText("近期 Job 失败"), severity: .attention)
                default: return nil
                }
                return .init(section: section, row: row, title: status.title, severity: status.severity)
            }
        }.sorted {
            if $0.severity != $1.severity { return $0.severity.rawValue > $1.severity.rawValue }
            if $0.section != $1.section { return $0.section == .nodes || $1.section == .jobs }
            return $0.row.name.localizedStandardCompare($1.row.name) == .orderedAscending
        }
    }

    private func isFresh(_ result: PulseResult, now: Date) -> Bool {
        guard let updatedAt = result.updatedAt, result.error == nil else { return false }
        return now.timeIntervalSince(updatedAt) <= Double(max(30, workspace.refreshIntervals[.pulse] * 2))
    }

    private func result(_ section: PulseSection, in scope: DesktopPulseScope) -> PulseResult? {
        guard let namespace = namespace(for: section, in: scope), let result = results[section],
              result.connection == scope.connection, result.access == section.access(in: namespace),
              result.ticket == workspace.inventoryAccess.ticket(for: result.access),
              workspace.inventoryAccess.authenticationIssue == nil,
              result.denial == .forbidden || workspace.inventoryAccess.allows(result.access) else { return nil }
        return result
    }

    private func namespace(for section: PulseSection, in scope: DesktopPulseScope) -> DesktopNamespace? {
        switch section {
        case .nodeMetrics: .all
        case .podMetrics: scope.namespace.map(DesktopNamespace.named)
        default: scope.namespace(for: section.kind)
        }
    }

    private func isCurrent(_ plan: Plan) -> Bool {
        !Task.isCancelled && plan == (plan.namespace == .all ? clusterPlan : namespacePlan)
    }

    // Host probes run separately so an unreachable kubelet cannot stall the resource refresh.
    private func sampleKubelet(_ plan: KubeletPlan) async {
        let targets = Set(plan.targets)
        nativeSamples = nativeSamples.filter { targets.contains($0.key) }
        var first = true
        var pending = plan.targets
        while !pending.isEmpty && !Task.isCancelled {
            let source: CommandHistory.Source = first ? .pulse : .backgroundRefresh
            for start in stride(from: 0, to: pending.count, by: 4) {
                guard !Task.isCancelled, isCurrent(plan.refresh),
                      workspace.inventoryAccess.ticket(for: .list(.nodes, namespace: .all)) == plan.ticket else { return }
                let batch = pending[start..<min(start + 4, pending.count)]
                let readings = await withTaskGroup(of: (DesktopResourceReference, PulseKubelet).self) { group in
                    for id in batch {
                        let prior = nativeSamples[id]
                        group.addTask {
                            await CommandHistory.$source.withValue(source) {
                                (id, await PulseKubelet.read(id.name, in: plan.refresh.connection, previous: prior))
                            }
                        }
                    }
                    var result: [DesktopResourceReference: PulseKubelet] = [:]
                    for await (id, reading) in group { result[id] = reading }
                    return result
                }
                guard !Task.isCancelled, isCurrent(plan.refresh),
                      workspace.inventoryAccess.ticket(for: .list(.nodes, namespace: .all)) == plan.ticket else { return }
                nativeSamples.merge(readings) { _, new in new }
                for (id, sample) in readings {
                    if let io = sample.host.throughput { history.recordIO(io, for: id, at: sample.sampledAt) }
                }
            }
            // One follow-up establishes a rate even in manual mode. Do not poll denied nodes.
            let baseline = first ? pending.filter {
                nativeSamples[$0]?.counters != nil && nativeSamples[$0]?.host.throughput == nil
            } : []
            if !baseline.isEmpty {
                pending = baseline
            } else if plan.refresh.repeats {
                pending = plan.targets.filter { nativeSamples[$0]?.denied != true }
            } else { return }
            guard !pending.isEmpty else { return }
            first = false
            let interval = baseline.isEmpty ? max(15, plan.refresh.seconds) : 10
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
        }
    }

    private func load(_ plan: Plan, sections: [PulseSection], concurrency: Int) async {
        guard isCurrent(plan) else { return }
        for section in sections where section != .nodeMetrics && section != .podMetrics {
            let access = section.access(in: plan.namespace)
            guard let cached = workspace.cachedResources(section.kind, in: plan.connection, namespace: plan.namespace) else { continue }
            results[section] = .init(connection: plan.connection, access: access,
                                     ticket: workspace.inventoryAccess.ticket(for: access),
                                     rows: cached.value, updatedAt: cached.updatedAt)
        }
        var source = CommandHistory.Source.pulse
        repeat {
            await refresh(sections, plan: plan, source: source, concurrency: concurrency)
            guard isCurrent(plan) else { return }
            if plan.namespace == .all, let scope, let nodes = fresh(.nodes, scope, .now), let time = nodes.updatedAt {
                if case let .prometheus(target) = plan.source {
                    let next = try? await CommandHistory.$source.withValue(source) {
                        try await target.read(in: plan.connection)
                    }
                    guard isCurrent(plan) else { return }
                    if fresh(.nodes, scope, .now)?.ticket == nodes.ticket {
                        hosts = next ?? [:]
                        hostFailed = next == nil
                        hostDate = next == nil ? nil : .now
                    }
                }
                if fresh(.nodes, scope, .now)?.ticket == nodes.ticket {
                    history.record(inventory(scope, now: .now), at: time, now: .now, includeIO: plan.source != .kubelet)
                }
            }
            guard plan.repeats else { return }
            source = .backgroundRefresh
            do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
        } while isCurrent(plan)
    }

    private func refresh(_ sections: [PulseSection], plan: Plan, source: CommandHistory.Source, concurrency: Int) async {
        await withTaskGroup(of: (PulseSection, PulseResult?).self) { group in
            var remaining = sections.makeIterator()
            func enqueueNext() {
                guard let section = remaining.next() else { return }
                _ = group.addTaskUnlessCancelled {
                    await CommandHistory.$source.withValue(source) {
                        (section, await read(section, plan: plan))
                    }
                }
            }
            for _ in 0..<concurrency { enqueueNext() }
            for await (section, next) in group {
                guard isCurrent(plan) else { group.cancelAll(); return }
                enqueueNext()
                guard var next else { continue }
                if next.denial == nil, next.error != nil, let previous = results[section],
                   previous.connection == next.connection, previous.access == next.access, previous.ticket == next.ticket {
                    next.rows = previous.rows
                    next.updatedAt = previous.updatedAt
                }
                results[section] = next
            }
        }
    }

    private func read(_ section: PulseSection, plan: Plan) async -> PulseResult? {
        guard isCurrent(plan) else { return nil }
        let access = section.access(in: plan.namespace)
        let ticket = workspace.inventoryAccess.ticket(for: access)
        var value = PulseResult(connection: plan.connection, access: access, ticket: ticket)
        do {
            if section == .nodeMetrics {
                let samples = try await DesktopNodeMetric.list(in: plan.connection)
                guard isCurrent(plan), workspace.inventoryAccess.ticket(for: access) == ticket else { return nil }
                value.samples = samples
                workspace.confirmInventoryAccess(access, ticket: ticket, in: plan.connection)
                value.updatedAt = .now
            } else if section == .podMetrics {
                let snapshot = try await workspace.sharedPodMetrics(in: plan.connection, namespace: plan.namespace, revision: plan.revision)
                value.podMetrics = snapshot.value
                value.updatedAt = snapshot.updatedAt
            } else {
                let snapshot = try await workspace.sharedResources(section.kind, in: plan.connection,
                    namespace: plan.namespace, revision: plan.revision, freshFor: .seconds(min(8, plan.seconds - 1)))
                value.rows = snapshot.value
                value.updatedAt = snapshot.updatedAt
            }
        } catch is CancellationError {
            return nil
        } catch {
            guard isCurrent(plan) else { return nil }
            let denial = (error as? DesktopReadError)?.accessDenial
            if section == .nodeMetrics {
                workspace.recordInventoryError(error, scope: access, ticket: ticket, in: plan.connection)
            }
            value.denial = denial
            value.error = error.localizedDescription
            if denial != nil { value.ticket = workspace.inventoryAccess.ticket(for: access) }
        }
        return value
    }

    private func observeCommandHistory() async {
        guard let store = CommandHistory.store else {
            commandHistoryIssue = studioText("命令记录存储不可用")
            return
        }
        for await _ in await store.updates() {
            guard !Task.isCancelled else { return }
            do {
                commandEntries = try await store.entries()
                commandHistoryIssue = await store.writeFailed ? studioText("部分命令记录无法读取或保存。") : nil
            } catch {
                commandHistoryIssue = studioText("无法读取命令记录")
            }
        }
    }
}

private extension DesktopPulse {
    func comparison(_ data: PulseInventory, selection: DesktopResourceReference, scope: DesktopPulseScope,
                    events: [DesktopResourceRow]?, now: Date, width: CGFloat) -> some View {
        let node = data.nodes.first { $0.id == selection }
        let wide = width >= 810
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { self.selection = nil; scrollSection = Self.topSection } label: {
                    Label(studioText("返回概览"), systemImage: "chevron.left")
                }.accessibilityIdentifier("pulseReturn")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.pulseBack))
                #endif
                Spacer()
                if !data.nodes.isEmpty {
                    Text(studioText("节点就绪") + " \(data.ready)/\(data.nodes.count)").monospacedDigit()
                }
                sortMenu
            }
            accessSummary(scope)
            if wide {
                comparisonSummary(data, scope: scope, events: events, now: now)
            }
            strip(data, scope: scope, now: now)
            if wide {
                HStack(alignment: .top, spacing: 12) {
                    ScrollViewReader { reader in
                        ScrollView {
                            nodeList(data, scope: scope, now: now, width: width, comparing: true)
                        }
                        .onChange(of: selection, initial: true) { _, id in reader.scrollTo(id, anchor: .center) }
                    }
                    .frame(maxWidth: .infinity)
                    ScrollView {
                        inspector(node, scope: scope, events: events, now: now)
                    }.frame(width: min(470, width * 0.4)).id(selection)
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            inspector(node, scope: scope, events: events, now: now).id("inspection")
                            nodeList(data, scope: scope, now: now, width: width, comparing: true)
                        }
                    }.onChange(of: selection) { reader.scrollTo("inspection", anchor: .top) }
                }
            }
        }.frame(maxWidth: 1440, alignment: .topLeading)
    }

    func comparisonSummary(_ data: PulseInventory, scope: DesktopPulseScope,
                           events: [DesktopResourceRow]?, now: Date) -> some View {
        let rows = data.nodes.map(\.row)
        return DesktopPulsePanel {
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    nodeMeter("CPU", unit: studioText("核"), field: \.cpu, divisor: 1, color: palette.reference,
                              nodes: rows, samples: data.metrics, now: now)
                }
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    nodeMeter(studioText("内存"), unit: "GiB", field: \.memory, divisor: 1_073_741_824,
                              color: palette.configuration, nodes: rows, samples: data.metrics, now: now)
                }
                if let namespace = scope.namespace {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pods · " + namespace).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                        Text(data.pods.map { "\($0.count { DesktopPodState($0) == .ready }) / \($0.count)" } ?? "—")
                            .font(.title3.weight(.semibold)).monospacedDigit()
                    }.frame(width: 125, alignment: .leading)
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(studioText("警告事件") + " · " + studioText("近 30 分钟")).font(.caption).foregroundStyle(palette.muted)
                        Text(events?.count.formatted() ?? "—").font(.title3.weight(.semibold))
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder func inspector(_ node: PulseNode?, scope: DesktopPulseScope,
                                events: [DesktopResourceRow]?, now: Date) -> some View {
        if let node {
            panel {
                HStack {
                    DesktopResourceIdentityIcon(symbol: "server.rack", tint: palette.color(for: node.state.severity))
                    Text(node.row.name).font(.headline).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    if workspace.canDiagnose(node.row) {
                        Button { workspace.diagnose(node.row, in: scope.connection) } label: {
                            Label(studioText("AI 辅助诊断"), systemImage: "sparkles").labelStyle(.iconOnly)
                        }.buttonStyle(.borderless)
                    }
                    if workspace.showsResource(.nodes) {
                        Button { open(.nodes, in: scope, selecting: node.id) } label: {
                            Label(studioText("打开节点"), systemImage: "arrow.up.right.square").labelStyle(.iconOnly)
                        }.buttonStyle(.borderless).help(studioText("打开节点"))
                    }
                }
                Text(node.state.title).foregroundStyle(palette.color(for: node.state.severity))
                Picker(studioText("节点"), selection: $nodeInfo) {
                    Text(studioText("排查线索")).tag(false)
                    Text(studioText("节点信息")).tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                if nodeInfo {
                    metadata(node)
                } else {
                    clues(node, scope: scope, events: events, now: now)
                }
            }.accessibilityIdentifier("pulseInspector")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.pulseInspector, message: node.row.name))
            #endif
        } else {
            panel {
                Text(studioText("当前清单中找不到原节点，请重新选择。"))
                freshness(result(.nodes, in: scope), now: now)
            }
        }
    }

    @ViewBuilder func metadata(_ node: PulseNode) -> some View {
        let status = node.row.nodeStatus
        infoRow("IP", value: status?.internalIP ?? "—")
        infoRow(studioText("角色"), value: node.roleTitle)
        if let zone = node.zone { infoRow(studioText("可用区"), value: zone) }
        infoRow("OS Image", value: status?.osImage ?? "—")
        infoRow("Kubelet", value: status?.kubeletVersion ?? "—")
        infoRow(studioText("可分配"), value: status?.allocatable.title ?? "—")
        infoRow(studioText("节点对象创建时间"), value: DesktopCronJobTiming.timestamp(node.row.created)?.formatted() ?? "—")
        infoRow(studioText("主机启动时间"), value: node.host?.boot?.formatted() ?? "—")
        if let read = node.host?.read, let write = node.host?.write {
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
            infoRow(studioText("磁盘读取 / 写入"), value: read.formatted(format) + " / " + write.formatted(format) + " MiB/s")
        } else {
            Text(hostSource == nil ? studioText("未接入主机指标") : studioText("暂无有效样本"))
                .font(.caption).foregroundStyle(palette.muted)
        }
        if status?.schedulingDisabled == true { Text(studioText("已封锁调度")).foregroundStyle(palette.warning) }
        if let status, !status.taints.isEmpty { infoRow("Taints", value: status.taints.joined(separator: ", ")) }
    }

    @ViewBuilder func clues(_ node: PulseNode, scope: DesktopPulseScope, events: [DesktopResourceRow]?, now: Date) -> some View {
        let status = node.row.nodeStatus
        if status?.readiness != .ready {
            Text(studioText("先检查 Ready 条件、Kubelet 和容器运行时状态。")).foregroundStyle(palette.warning)
        } else if status?.conditions.contains("DiskPressure") == true {
            Text(studioText("检查节点磁盘剩余空间和可用 inode。")).foregroundStyle(palette.warning)
        } else if !node.problems.isEmpty {
            Text(studioText("节点已就绪，请结合关联 Pod 的事件和日志排查。"))
        }
        if status?.schedulingDisabled == true { Text(studioText("已封锁调度")).foregroundStyle(palette.warning) }
        if let status, !status.conditions.isEmpty { Text(status.conditions.joined(separator: ", ")).foregroundStyle(palette.warning) }
        Divider()
        Text(studioText("节点条件变化")).font(.headline)
        if let changes = status?.changes, !changes.isEmpty {
            ForEach(changes.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Text(changes[i].date.formatted()).monospacedDigit().foregroundStyle(palette.muted)
                    Text(changes[i].condition)
                }.font(.callout)
            }
        } else { Text(studioText("暂无记录")).foregroundStyle(palette.muted) }
        if let namespace = scope.namespace {
            Divider()
            Text(studioText("关联 Pod") + " · " + namespace).font(.headline)
            if let pods = node.pods {
                if pods.isEmpty { Text(studioText("暂无资源")).foregroundStyle(palette.muted) }
                let problems = Set(node.problems.map(\.reference))
                let sorted = node.problems + pods.filter { !problems.contains($0.reference) }
                ForEach(sorted.prefix(6)) { pod in
                    HStack {
                        Button { open(.pods, in: scope, selecting: pod.reference) } label: {
                            item(pod, status: pod.presentationStatus.title,
                                 severity: pod.presentationStatus.severity, navigable: true)
                        }.buttonStyle(.plain)
                        if workspace.canDiagnose(pod) {
                            Button { workspace.diagnose(pod, in: scope.connection) } label: {
                                Label(studioText("AI 辅助诊断"), systemImage: "sparkles").labelStyle(.iconOnly)
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                if pods.count > 6 {
                    DisclosureGroup(studioText("其余 \(pods.count - 6) 个 Pod")) {
                        ForEach(sorted.dropFirst(6)) { pod in
                            Button { open(.pods, in: scope, selecting: pod.reference) } label: {
                                item(pod, status: pod.presentationStatus.title, severity: pod.presentationStatus.severity, navigable: true)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else { freshness(result(.pods, in: scope), now: now) }
            Divider()
            Text(studioText("相关警告事件") + " · " + studioText("近 30 分钟")).font(.headline)
            if let events {
                let related = events.filter { $0.eventDetail.map(node.matches) == true }
                if related.isEmpty { Text(studioText("暂无记录")).foregroundStyle(palette.muted) }
                ForEach(related.prefix(6)) { event in
                    Button { workspace.openPulseResources(.events, in: scope, selecting: event.reference) } label: {
                        item(event, status: event.eventDetail?.reason ?? event.status, severity: .attention,
                             navigable: workspace.showsResource(.events))
                    }.buttonStyle(.plain).disabled(!workspace.showsResource(.events))
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.pulseEvent(event.reference.name)))
                    #endif
                }
                if related.count > 6 {
                    Button(studioText("查看全部")) { selection = nil; tab = .events }.buttonStyle(.link)
                }
            } else { freshness(result(.events, in: scope), now: now) }
        } else { Text(studioText("选择一个命名空间")).foregroundStyle(palette.muted) }
    }
}
