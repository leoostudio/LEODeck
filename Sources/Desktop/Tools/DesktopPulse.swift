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
}

struct DesktopPulse: View {
    static let topSection = "status"

    @ObservedObject var workspace: DesktopWorkspace
    @Binding var scrollSection: String?
    @Binding var commandFilter: CommandHistory.Filter

    @Environment(\.colorScheme) private var scheme
    @State private var results: [PulseSection: PulseResult] = [:]
    @State private var detail: Detail?
    @State private var commandEntries: [CommandHistory.Entry] = []
    @State private var commandHistoryIssue: String?

    private struct Plan: Equatable {
        let connection: DesktopConnection
        let namespace: DesktopNamespace
        let revision: Int
        let repeats: Bool
        let seconds: Int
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
                     repeats: workspace.autoRefresh, seconds: workspace.refreshIntervals[.pulse])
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
        .onChange(of: scope) {
            detail = nil
            if scope == nil { workspace.aiFocus.pulse = nil }
            if commandFilter.context != commandContext { commandFilter.context = nil }
        }
        .onChange(of: workspace.pulseHomeRevision) { detail = nil }
        .onDisappear { workspace.aiFocus.pulse = nil }
        .task(id: clusterPlan) { [plan = clusterPlan] in
            if let plan { await load(plan, sections: [.nodes, .nodeMetrics], concurrency: 2) }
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
            Text(studioText("概览")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let scope {
                Label(scope.connection.context.name + "  /  " + (scope.namespace ?? studioText("未选择单一命名空间")),
                      systemImage: "server.rack")
                    .font(.callout.monospaced()).foregroundStyle(palette.reference)
                    .lineLimit(2).textSelection(.enabled).accessibilityIdentifier("desktopPulseScope")
                Text(studioText("点击下方状态卡查看相关资源，或切换命名空间查看该范围内的工作负载。"))
                    .font(.caption).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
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
                if workspace.shows(.aiAssistant), detail == nil {
                    Button { scrollSection = "ai-conversations" } label: {
                        Label(studioText("AI 会话"), systemImage: "sparkles")
                    }
                    .accessibilityIdentifier("desktopPulseShowAI")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.pulseShowAI))
                    #endif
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

    private func dashboard(_ scope: DesktopPulseScope, now: Date) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                liveSections(scope, now: now)
                commandActivity(now: now).id("command-activity")
            }
            .scrollTargetLayout()
            .frame(maxWidth: 1440, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.bottom, 8)
        }
        .scrollPosition(id: $scrollSection, anchor: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func liveSections(_ scope: DesktopPulseScope, now: Date) -> some View {
        let issues = priorityIssues(in: scope, now: now)
        overviewStatus(scope, issues: issues, now: now).id(Self.topSection)
        accessSummary(scope)
        DesktopPulseGrid(minimumColumnWidth: 176, columnOptions: [1, 2, 4]) {
            ForEach(PulseSection.headlines.filter { $0 == .nodes || scope.namespace != nil }) {
                headline($0, in: scope, now: now)
            }
        }.id("headlines")
        DesktopPulseGrid(minimumColumnWidth: 300, columnOptions: [1, 2]) {
            nodeResources(scope, now: now)
            if scope.namespace != nil { podResources(scope, now: now) }
        }.id("resources")
        if scope.namespace == nil { namespacePrompt }
        DesktopPulseGrid(minimumColumnWidth: 320, columnOptions: [1, 2]) {
            resourceDistribution(scope, now: now)
            priorities(issues, in: scope)
        }.id("distribution")
        if workspace.shows(.aiAssistant) {
            DesktopPulseAI(workspace: workspace, assistant: workspace.aiAssistant,
                           suggestions: aiQuestions(in: scope, issues: issues, now: now))
                .id(workspace.namespace)
                .id(workspace.connectionGeneration)
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.pulseSessions))
                #endif
                .id("ai-conversations")
        }
        if scope.namespace != nil {
            DesktopPulseGrid(minimumColumnWidth: 320, columnOptions: [1, 2]) {
                workloads(scope, now: now)
                schedules(scope, now: now)
            }.id("workloads")
        }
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

    private func overviewStatus(_ scope: DesktopPulseScope, issues: [PulseIssue], now: Date) -> some View {
        let sections: [PulseSection] = scope.namespace == nil ? [.nodes] : [.nodes, .pods, .jobs]
        let limited = sections.filter { section in
            guard let result = result(section, in: scope), isFresh(result, now: now) else { return true }
            return result.rows.contains { section.bucket($0) == .unknown }
        }
        let metrics = result(.nodeMetrics, in: scope)
        let hasUsage = metrics.map { value in
            isFresh(value, now: now) && value.samples.contains { sample in
                guard let date = DesktopCronJobTiming.timestamp(sample.timestamp),
                      (-10...120).contains(now.timeIntervalSince(date)) else { return false }
                return sample.usage.cpu != nil && sample.usage.memory != nil
            }
        } ?? false
        let severity: StudioStatusSeverity = issues.first?.severity ?? (limited.isEmpty && hasUsage ? .healthy : .neutral)
        let (title, icon) = switch severity {
        case .failure: (studioText("发现故障"), "xmark.octagon.fill")
        case .attention: (studioText("需关注"), "exclamationmark.triangle.fill")
        case .healthy: (studioText("未发现异常"), "checkmark.circle.fill")
        case .neutral: (limited.isEmpty && !hasUsage ? studioText("已检查项未见异常，节点用量未知") : studioText("状态待确认"), "questionmark.circle")
        }
        let color = severity == .neutral ? palette.warning : palette.color(for: severity)
        return panel(fill: color.opacity(0.075)) {
            Label(scope.namespace == nil ? studioText("节点 · \(title)") : title, systemImage: icon)
                .font(.headline).foregroundStyle(color)
            if !issues.isEmpty {
                let summaries = [PulseSection.nodes, .pods, .jobs].compactMap { section -> String? in
                    let count = issues.count(where: { $0.section == section })
                    guard count > 0 else { return nil }
                    let name = section == .nodes ? studioText("集群节点") : section.title + " · " + (scope.namespace ?? "—")
                    return name + " " + count.formatted()
                }
                Text(summaries.joined(separator: " · ")).font(.callout)
            }
            if !limited.isEmpty {
                Label(studioText("核心数据覆盖不完整") + " · " + limited.map(\.title).joined(separator: " / "),
                      systemImage: "shield.lefthalf.filled")
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
    }

    private func headline(_ section: PulseSection, in scope: DesktopPulseScope, now: Date) -> some View {
        let value = result(section, in: scope)
        let tint = switch section {
        case .nodes: palette.reference
        case .pods: palette.positive
        case .jobs: palette.configuration
        default: palette.warning
        }
        let rows = section.rows(value?.rows ?? [], at: now)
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

    private func priorities(_ issues: [PulseIssue], in scope: DesktopPulseScope) -> some View {
        panel {
            Text(studioText("优先处理")).font(.headline)
            if issues.isEmpty {
                Text(studioText("当前无可列出的异常")).font(.caption).foregroundStyle(palette.muted)
            }
            ForEach(issues.prefix(6)) { issue in
                Divider()
                HStack {
                    Button { open(issue.section, in: scope, selecting: issue.row.reference) } label: {
                        item(issue.row, status: issue.title, severity: issue.severity, navigable: true)
                    }.buttonStyle(.plain)
                    if workspace.canDiagnose(issue.row) {
                        Button { workspace.diagnose(issue.row, in: scope.connection) } label: {
                            Label(studioText("AI 辅助诊断"), systemImage: "sparkles").labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .help(studioText("AI 辅助诊断"))
                    }
                }
            }
            if issues.count > 6 {
                Text(studioText("显示前 6 项，请打开资源卡片查看其余对象。"))
                    .font(.caption).foregroundStyle(palette.muted)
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

    private func nodeResources(_ scope: DesktopPulseScope, now: Date) -> some View {
        let metrics = result(.nodeMetrics, in: scope)
        let nodes = result(.nodes, in: scope)
        let samples = Dictionary((metrics?.samples ?? []).compactMap { sample -> (String, (date: Date, usage: DesktopCompute))? in
            guard let date = DesktopCronJobTiming.timestamp(sample.timestamp),
                  now.timeIntervalSince(date) <= 120, date.timeIntervalSince(now) <= 10 else { return nil }
            return (sample.metadata.name, (date, sample.usage))
        }, uniquingKeysWith: { $0.date >= $1.date ? $0 : $1 })
        return panel {
            Text(studioText("节点资源")).font(.headline)
            Text(studioText("整个 Context") + " · " + studioText("用量 / 可分配"))
                .font(.caption).foregroundStyle(palette.muted)
            if let nodes, isFresh(nodes, now: now), let metrics, isFresh(metrics, now: now) {
                nodeMeter("CPU", unit: studioText("核"), field: \.cpu, divisor: 1, color: palette.reference,
                          nodes: nodes.rows, samples: samples)
                nodeMeter(studioText("内存"), unit: "GiB", field: \.memory, divisor: 1_073_741_824, color: palette.configuration,
                          nodes: nodes.rows, samples: samples)
            } else if nodes.map({ isFresh($0, now: now) }) != true {
                Text(studioText("等待有效的节点清单以计算用量。")).font(.caption).foregroundStyle(palette.muted)
            }
            freshness(metrics, now: now, metrics: true)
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
                                         samples: [String: (date: Date, usage: DesktopCompute)]) -> some View {
        let pairs = nodes.compactMap { row -> (Double, Double)? in
            guard let sample = samples[row.reference.name],
                  DesktopCronJobTiming.timestamp(row.created).map({ sample.date >= $0 }) != false,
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
            infoRow(title, value: selection)
            ProgressView(value: min(1, ratio)).tint(color).accessibilityLabel(Text(title))
            Text(ratio.formatted(.percent.precision(.fractionLength(0))) + " · " +
                 studioText("\(pairs.count) / \(nodes.count) 个节点有有效样本"))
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
        if section == .events || !workspace.showsResource(section.kind) {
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
                    if bucket == .notReady { status = rowStatus(row, in: section) }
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
            guard isCurrent(plan), plan.repeats else { return }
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
