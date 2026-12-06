import SwiftUI

private enum PulseSection: String, Identifiable {
    case nodes, pods, jobs, events, nodeMetrics, deployments, statefulsets, daemonsets, cronjobs

    static let headlines: [Self] = [.nodes, .pods, .jobs, .events]
    static let workloads: [Self] = [.deployments, .statefulsets, .daemonsets]
    var id: Self { self }
    var kind: DesktopResourceKind { DesktopResourceKind(rawValue: rawValue) ?? .nodes }

    var title: String {
        switch self {
        case .nodes: studioText("节点")
        case .events: studioText("告警事件")
        case .nodeMetrics: studioText("节点资源")
        default: kind.title
        }
    }

    func access(in namespace: DesktopNamespace) -> DesktopInventoryAccess.Scope {
        self == .nodeMetrics ? .init(resource: .nodeMetrics, namespace: .all) : .list(kind, namespace: namespace)
    }

    func rows(_ rows: [DesktopResourceRow], at now: Date) -> [DesktopResourceRow] {
        guard self == .events else { return rows }
        let cutoff = now.addingTimeInterval(-30 * 60)
        return rows.filter {
            guard $0.warning, let time = $0.eventDetail?.lastObserved else { return false }
            return time >= cutoff && time <= now
        }.sorted { ($0.eventDetail?.lastObserved ?? .distantPast) > ($1.eventDetail?.lastObserved ?? .distantPast) }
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

private struct PulseNodeMetric: Decodable, Sendable {
    struct Metadata: Decodable, Sendable { let name: String }
    struct List: Decodable { let items: [PulseNodeMetric] }
    let metadata: Metadata
    let timestamp: String
    let usage: DesktopCompute
}

private struct PulseResult: Sendable {
    let connection: DesktopConnection
    let access: DesktopInventoryAccess.Scope
    var ticket: DesktopInventoryAccess.Ticket
    var rows: [DesktopResourceRow] = []
    var samples: [PulseNodeMetric] = []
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

    @Environment(\.colorScheme) private var scheme
    @State private var results: [PulseSection: PulseResult] = [:]
    @State private var detail: Detail?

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
                if let issue = workspace.inventoryAccess.authenticationIssue {
                    Label(issue, systemImage: "lock.trianglebadge.exclamationmark")
                        .font(.callout).foregroundStyle(palette.warning).textSelection(.enabled)
                }
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    let now = max(timeline.date, .now)
                    if let detail, detail.scope == scope {
                        detailView(detail, now: now)
                    } else {
                        dashboard(scope, now: now)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopPulse")
        .onChange(of: scope) { detail = nil }
        .onChange(of: workspace.pulseHomeRevision) { detail = nil }
        .task(id: clusterPlan) { [plan = clusterPlan] in
            if let plan { await load(plan, primary: [.nodes], secondary: [.nodeMetrics]) }
        }
        .task(id: namespacePlan) { [plan = namespacePlan] in
            if let plan { await load(plan, primary: [.pods, .jobs, .events], secondary: PulseSection.workloads + [.cronjobs]) }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("集群概览")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let scope {
                    Label(scope.connection.context.name + "  /  " + (scope.namespace ?? studioText("未选择单一命名空间")),
                          systemImage: "server.rack")
                        .font(.callout.monospaced()).foregroundStyle(palette.reference)
                        .textSelection(.enabled).accessibilityIdentifier("desktopPulseScope")
                }
            }
            Spacer()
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

    private func dashboard(_ scope: DesktopPulseScope, now: Date) -> some View {
        let issues = priorityIssues(in: scope, now: now)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                overviewStatus(scope, issues: issues, now: now).id(Self.topSection)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 157), spacing: 10)], spacing: 10) {
                    ForEach(PulseSection.headlines.filter { $0 == .nodes || scope.namespace != nil }) {
                        headline($0, in: scope, now: now)
                    }
                }.id("headlines")
                if scope.namespace == nil {
                    panel {
                        Label(studioText("选择一个命名空间"), systemImage: "square.grid.2x2")
                            .font(.headline)
                        Text(studioText("在工具栏选择单一命名空间以查看 Pods、Jobs 和告警。"))
                            .font(.caption).foregroundStyle(palette.muted)
                    }.id("namespace")
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        resourceDistribution(scope, now: now).frame(minWidth: 340)
                        priorities(issues, in: scope).frame(minWidth: 240)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        resourceDistribution(scope, now: now)
                        priorities(issues, in: scope)
                    }
                }.id("distribution")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10, alignment: .top)], spacing: 10) {
                    nodeResources(scope, now: now)
                    if scope.namespace != nil {
                        workloads(scope, now: now)
                        schedules(scope, now: now)
                    }
                }.id("supporting")
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $scrollSection, anchor: .top)
    }

    private func overviewStatus(_ scope: DesktopPulseScope, issues: [PulseIssue], now: Date) -> some View {
        let limited = [PulseSection.nodes, .pods, .jobs].filter { section in
            guard let result = result(section, in: scope), isFresh(result, now: now) else { return true }
            return result.rows.contains { section.bucket($0) == .unknown }
        }
        let severity: StudioStatusSeverity = issues.first?.severity ?? (limited.isEmpty ? .healthy : .neutral)
        let (title, icon) = switch severity {
        case .failure: (studioText("发现故障"), "xmark.octagon.fill")
        case .attention: (studioText("需关注"), "exclamationmark.triangle.fill")
        case .healthy: (studioText("未发现异常"), "checkmark.circle.fill")
        case .neutral: (studioText("状态待确认"), "questionmark.circle")
        }
        let color = palette.color(for: severity)
        return panel(fill: color.opacity(0.075)) {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(color)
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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 79), alignment: .leading)], alignment: .leading) {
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
            }.font(.caption).fixedSize()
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
                Button { open(issue.section, in: scope, selecting: issue.row.reference) } label: {
                    item(issue.row, status: issue.title, severity: issue.severity, navigable: true)
                }.buttonStyle(.plain)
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
        HStack {
            Text(title)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }.font(.callout)
    }

    private func panel<Content: View>(fill: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(fill ?? palette.surface, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border).allowsHitTesting(false) }
    }

    @ViewBuilder private func freshness(_ value: PulseResult?, now: Date, metrics: Bool = false) -> some View {
        if let error = value?.error {
            let label = value?.denial == .forbidden ? studioText("无读取权限")
                : value?.updatedAt != nil ? studioText("刷新失败 · 显示上次结果")
                : metrics ? studioText("指标不可用") : studioText("读取失败")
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
            HStack {
                Button {
                    if self.detail?.selected != nil { self.detail?.selected = nil }
                    else { self.detail = nil }
                } label: {
                    Label(selected != nil ? section.title : studioText("返回集群概览"), systemImage: "chevron.left")
                }
                Text(selected?.name ?? section.title).font(.headline).textSelection(.enabled)
                Spacer()
                if section == .events, value?.updatedAt != nil, workspace.showsResource(.events) {
                    Button(studioText("打开 Events")) {
                        workspace.openPulseResources(.events, in: detail.scope)
                    }
                }
            }
            Text(section.kind.clusterScoped ? studioText("整个 Context") : detail.scope.namespace ?? "—")
                .font(.caption).foregroundStyle(palette.muted)
            freshness(value, now: now)
            if let selected {
                panel {
                    item(selected, status: rowStatus(selected, in: section).title,
                         severity: rowStatus(selected, in: section).severity, navigable: false)
                    if let node = selected.nodeStatus {
                        if node.schedulingDisabled { Text(studioText("已封锁调度")) }
                        if !node.conditions.isEmpty { Text(node.conditions.joined(separator: " · ")) }
                        if !node.allocatable.title.isEmpty { infoRow(studioText("可分配"), value: node.allocatable.title) }
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if rows.isEmpty, value?.updatedAt != nil {
                            Text(section == .events ? studioText("近 30 分钟无可见告警") : studioText("暂无资源"))
                                .foregroundStyle(palette.muted)
                        }
                        ForEach(rows) { row in
                            let status = rowStatus(row, in: section)
                            if section == .events, workspace.showsResource(.events) {
                                Button {
                                    workspace.openPulseResources(.events, in: detail.scope, selecting: row.reference)
                                } label: {
                                    item(row, status: status.title, severity: status.severity, navigable: true)
                                }.buttonStyle(.plain)
                            } else if section == .events {
                                item(row, status: status.title, severity: status.severity, navigable: false)
                            } else {
                                Button { self.detail?.selected = row.reference } label: {
                                    item(row, status: status.title, severity: status.severity, navigable: true)
                                }.buttonStyle(.plain)
                            }
                            Divider()
                        }
                    }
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
        guard let namespace = scope.namespace(for: section.kind), let result = results[section],
              result.connection == scope.connection, result.access == section.access(in: namespace),
              result.ticket == workspace.inventoryAccess.ticket(for: result.access),
              workspace.inventoryAccess.authenticationIssue == nil,
              result.denial == .forbidden || workspace.inventoryAccess.allows(result.access) else { return nil }
        return result
    }

    private func isCurrent(_ plan: Plan) -> Bool {
        !Task.isCancelled && plan == (plan.namespace == .all ? clusterPlan : namespacePlan)
    }

    private func load(_ plan: Plan, primary: [PulseSection], secondary: [PulseSection]) async {
        guard isCurrent(plan) else { return }
        for section in primary + secondary where section != .nodeMetrics {
            let access = section.access(in: plan.namespace)
            guard let cached = workspace.cachedResources(section.kind, in: plan.connection, namespace: plan.namespace) else { continue }
            results[section] = .init(connection: plan.connection, access: access,
                                     ticket: workspace.inventoryAccess.ticket(for: access),
                                     rows: cached.value, updatedAt: cached.updatedAt)
        }
        var source = CommandHistory.Source.pulse
        repeat {
            await refresh(primary, plan: plan, source: source)
            guard isCurrent(plan) else { return }
            await refresh(secondary, plan: plan, source: source)
            guard isCurrent(plan), plan.repeats else { return }
            source = .backgroundRefresh
            do { try await Task.sleep(for: .seconds(plan.seconds)) } catch { return }
        } while isCurrent(plan)
    }

    private func refresh(_ sections: [PulseSection], plan: Plan, source: CommandHistory.Source) async {
        await withTaskGroup(of: (PulseSection, PulseResult?).self) { group in
            for section in sections {
                group.addTask {
                    await CommandHistory.$source.withValue(source) {
                        (section, await read(section, plan: plan))
                    }
                }
            }
            for await (section, next) in group {
                guard isCurrent(plan), var next else { continue }
                if next.denial == nil, next.error != nil, let previous = results[section],
                   previous.connection == next.connection, previous.access == next.access, previous.ticket == next.ticket {
                    next.rows = previous.rows
                    next.samples = previous.samples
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
                let command = plan.connection.command(["get", "--raw", "/apis/metrics.k8s.io/v1beta1/nodes"],
                    historyScope: .cluster, historyResource: "nodes.metrics.k8s.io", historyCategory: .diagnostics)
                let data = try await DesktopResourceReader.read(command)
                guard isCurrent(plan), workspace.inventoryAccess.ticket(for: access) == ticket else { return nil }
                workspace.confirmInventoryAccess(access, ticket: ticket, in: plan.connection)
                value.samples = try JSONDecoder().decode(PulseNodeMetric.List.self, from: data).items
                value.updatedAt = .now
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
}
