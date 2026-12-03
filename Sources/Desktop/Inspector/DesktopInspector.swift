import SwiftUI

struct DesktopInspector: View {
    @ObservedObject var workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let connection: DesktopConnection
    let width: CGFloat
    var isListSelection = true
    var inspectionRevision: Int? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @State private var loaded: Content?
    @State private var expanded = false
    @State private var wrapsText = true
    @State private var outputMode = OutputMode.structured
    @State private var configurationKey: ConfigurationKey?
    @State private var secretReveal: SecretReveal?
    @State private var secretValue: ConfigurationEntry?
    @State private var secretError: String?
    @State private var warningsOnly = false
    @State private var expandedEvents: Set<DesktopResourceRow.ID> = []

    private enum OutputMode: Hashable { case structured, raw }

    private struct InspectorSection: Identifiable {
        let tabs: [DesktopInspectorTab]
        let title: String
        let icon: String

        var id: DesktopInspectorTab { tabs[0] }
    }

    private struct ConfigurationKey: Hashable, Identifiable {
        let section: ConfigurationSection
        let name: String

        var id: Self { self }
    }

    private struct SecretReveal: Equatable {
        let request: Request
        let key: String
    }

    private struct RolloutCommand: Sendable {
        let text: String
        let succeeded: Bool
    }

    private struct RolloutOutput {
        let status: RolloutCommand
        let history: RolloutCommand

        var raw: String {
            [studioText("发布状态") + "\n" + status.text,
             studioText("发布历史") + "\n" + history.text].joined(separator: "\n\n")
        }
    }

    private struct Request: Equatable {
        let tab: DesktopInspectorTab
        let resource: DesktopResourceReference
        let connection: DesktopConnection
        let revision: Int
        let configurationVersion: String?
        let overviewWarning: Bool
        let lastCronSchedule: Date?
    }

    private struct Content {
        let request: Request
        var text = ""
        var events: [DesktopResourceRow] = []
        var relations = DesktopResourceRelations()
        var error: String?
        var podMetric: DesktopPodMetric?
        var podDescribe: PodDescribe?
        var rollout: RolloutOutput?
        var endpointReadiness: DesktopResourceRelations.EndpointReadiness?
        var cronJobRunHistory: DesktopResourceRelations.CronJobRunHistory?
        var configurationEntries: [ConfigurationEntry] = []
        var secretKeys: [String] = []
    }

    private var request: Request {
        Request(tab: tab, resource: row.reference, connection: connection, revision: inspectionRevision ?? workspace.revision,
                configurationVersion: tab.configurationVersion(for: row),
                overviewWarning: tab == .overview && row.pod != nil && row.presentationStatus.needsAttention,
                lastCronSchedule: tab == .overview ? row.cronTiming?.lastScheduled : nil)
    }

    private var tab: DesktopInspectorTab {
        let selected = workspace.inspectorTab
        if row.reference.kind.configurationKind != nil { return selected == .overview ? .data : selected }
        return [.data, .metadata].contains(selected) ? .overview : selected
    }
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                header
                tabBar
            }
            .padding(12)
            Divider()
            switch tab {
            case .overview: overview
            case .events: events
            case .relations: relations
            case .describe, .yaml: formattedOutput
            case .rollout: rolloutPanel
            case .data: configurationData
            case .metadata: configurationMetadata
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: request) {
            await CommandHistory.$source.withValue(.inspector) { await load(request) }
        }
        .task(id: secretReveal) {
            if let secretReveal { await loadSecretValue(secretReveal) }
        }
        .onDisappear { hideSecretValue() }
        .onChange(of: workspace.showingInspector) { _, showing in
            if !showing { hideSecretValue() }
        }
        .onChange(of: workspace.sessionPaneExpanded) { _, expanded in
            if expanded { hideSecretValue() }
        }
        .onChange(of: workspace.revision) { hideSecretValue() }
        .onChange(of: request) { previous, current in
            hideSecretValue()
            if previous.tab != current.tab || previous.resource != current.resource || previous.connection != current.connection {
                outputMode = .structured
                expanded = false
            }
            if previous.resource != current.resource || previous.connection != current.connection {
                warningsOnly = false
                expandedEvents = []
                configurationKey = nil
            }
        }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .leading) {
                HStack {
                    Text(row.reference.name + " · " + tab.title())
                        .font(.headline).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button(studioText("完成")) { expanded = false }.keyboardShortcut(.cancelAction)
                }
                inspectorText(activeContent?.text ?? "")
            }
            .padding()
            .frame(minWidth: 600, idealWidth: 820, minHeight: 420, idealHeight: 580)
        }
    }

    private var header: some View {
        let kind = row.reference.kind
        let color = kind.configurationKind == nil ? palette.reference : palette.configuration
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: kind.symbol)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(color)
                .frame(width: 33, height: 33)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { resourceTitle; headerStatus }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { resourceTitle; headerStatus }
                }
                let scope = row.namespace.isEmpty ? studioText("集群级") : row.namespace
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(kind.presetKind?.title ?? kind.title)
                        Label(scope, systemImage: "square.stack.3d.up")
                        if let node = row.node { Label(node, systemImage: "server.rack") }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(kind.presetKind?.title ?? kind.title)
                        Label(scope, systemImage: "square.stack.3d.up")
                        if let node = row.node { Label(node, systemImage: "server.rack") }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(scope)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if workspace.canLocateFoundResource(row, in: connection) {
                Button { workspace.locateFoundResource(row, in: connection) } label: {
                    if width >= 600 { Label(studioText("在资源列表中打开"), systemImage: "list.bullet.rectangle") }
                    else { Label(studioText("在资源列表中打开"), systemImage: "list.bullet.rectangle").labelStyle(.iconOnly) }
                }
                .controlSize(.small)
                .help(studioText("在资源列表中打开"))
                .accessibilityLabel(studioText("在资源列表中打开"))
                .accessibilityIdentifier("desktopInspectorLocateFoundResource")
            }
            if canOpenLog {
                Button { openLog() } label: {
                    if width >= 520 { Label(studioText("查看日志"), systemImage: "terminal") }
                    else { Label(studioText("查看日志"), systemImage: "terminal").labelStyle(.iconOnly) }
                }
                .controlSize(.small)
                .help(studioText("查看日志"))
                .accessibilityIdentifier("desktopInspectorOpenLog")
            }
            if workspace.canAnalyzePod(row, connection: connection) {
                Button {
                    workspace.analyzePod(row, connection: connection)
                } label: {
                    if width >= 520 { Label(studioText("AI 排查…"), systemImage: "sparkles") }
                    else { Image(systemName: "sparkles") }
                }
                .controlSize(.small)
                .help(studioText("AI 排查…"))
                .accessibilityLabel(studioText("AI 排查…"))
                .accessibilityIdentifier("desktopInspectorAnalyzePod")
            }
            if isListSelection { resourceActions }
        }
    }

    private var canOpenLog: Bool { workspace.connection == connection && workspace.canOpenLog(row) }

    private func openLog(container: String? = nil, previous: Bool = false) {
        guard workspace.connection == connection else { return }
        workspace.openLog(row, container: container, previous: previous)
    }

    private var resourceTitle: some View {
        Text(row.reference.name)
            .font(.headline).lineLimit(2).truncationMode(.middle)
            .textSelection(.enabled).help(row.reference.name)
            .accessibilityIdentifier("desktopInspectedResource")
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var headerStatus: some View {
        if row.reference.kind == .secrets, !row.status.isEmpty {
            Text(row.status).font(.caption).foregroundStyle(palette.configuration)
                .lineLimit(1).truncationMode(.middle).help(row.status)
        } else if row.reference.kind.configurationKind == nil && (!row.status.isEmpty || row.pod != nil) {
            StudioStatusLabel(row.presentationStatus)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        }
    }

    private var resourceActions: some View {
        Menu {
            Button(studioText("复制资源名称")) { copy(row.reference.name) }
            if workspace.shows(.tools) {
                Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
            }
            if workspace.shows(.rbac) {
                Button(studioText("检查权限")) { workspace.openRBACSubjects(checkResource: row.reference) }
            }
            if !row.namespace.isEmpty { Button(studioText("复制命名空间")) { copy(row.namespace) } }
            if canOpenLog {
                Button(studioText("查看日志")) { openLog() }
                Button(studioText("查看上次日志")) { openLog(previous: true) }
            }
            DesktopResourceActions(workspace: workspace, row: row)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(studioText("资源操作"))
        .accessibilityLabel(studioText("资源操作"))
        .accessibilityIdentifier("desktopInspectorActions")
    }

    private var tabBar: some View {
        let configuration = row.reference.kind.configurationKind != nil
        let overview = InspectorSection(tabs: [.overview], title: studioText("概览"), icon: "square.grid.2x2")
        let events = InspectorSection(tabs: [.events], title: studioText("事件"), icon: "clock.arrow.circlepath")
        let related = InspectorSection(tabs: [.relations], title: studioText(configuration ? "引用" : "关联资源"),
                                       icon: "point.3.connected.trianglepath.dotted")
        let raw = InspectorSection(tabs: [.yaml, .describe], title: studioText("原始输出"), icon: "doc.text.magnifyingglass")
        let primary: [InspectorSection]
        let extra: [InspectorSection]
        if configuration {
            primary = [InspectorSection(tabs: [.data], title: studioText(row.reference.kind == .secrets ? "键与值" : "数据"),
                                        icon: row.reference.kind == .secrets ? "key" : "list.bullet.rectangle"),
                       related, InspectorSection(tabs: [.metadata, .yaml], title: studioText("元数据"), icon: "info.circle")]
            extra = [events, InspectorSection(tabs: [.describe], title: DesktopInspectorTab.describe.title(), icon: "doc.text")]
        } else {
            primary = row.reference.kind == .pods ? [overview, events, related, raw] : [overview, related, events, raw]
            extra = row.reference.kind == .deployments
                ? [InspectorSection(tabs: [.rollout], title: studioText("发布"), icon: "arrow.up.right.circle")]
                : []
        }
        let available = primary + extra
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(primary, content: tabButton)
                if !extra.isEmpty { tabMenu(extra) }
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                ForEach(primary.prefix(3), content: tabButton)
                tabMenu(Array(available.dropFirst(3)))
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                ForEach(primary.prefix(2), content: tabButton)
                tabMenu(Array(available.dropFirst(2)))
            }
            HStack(spacing: 4) {
                ForEach(primary.prefix(1), content: tabButton)
                tabMenu(Array(available.dropFirst(1)))
            }
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("资源详情"))
    }

    private func tabMenu(_ sections: [InspectorSection]) -> some View {
        let selected = sections.first { $0.tabs.contains(tab) }
        return Menu {
            ForEach(sections) { section in
                Button { selectSection(section) } label: {
                    Label(section.title, systemImage: section.tabs.contains(tab) ? "checkmark" : section.icon)
                }
            }
        } label: {
            Image(systemName: selected?.icon ?? "ellipsis.circle")
                .foregroundStyle(selected == nil ? Color.primary : palette.reference)
        }
        .menuIndicator(.hidden)
        .help(selected?.title ?? studioText("更多详情页签"))
        .accessibilityLabel(selected?.title ?? studioText("更多详情页签"))
        .accessibilityIdentifier("desktopInspectorMoreTabs")
    }

    private func tabButton(_ section: InspectorSection) -> some View {
        let selected = section.tabs.contains(tab)
        return Button { selectSection(section) } label: {
            Label(section.title, systemImage: section.icon)
                .fontWeight(selected ? .semibold : .regular)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 5).fill(palette.reference.opacity(0.14))
                    }
                }
                .foregroundStyle(selected ? palette.reference : Color.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopInspectorTab-" + section.id.rawValue)
    }

    private func selectSection(_ section: InspectorSection) {
        if !section.tabs.contains(tab) { workspace.inspectorTab = section.id }
    }

    private var activeContent: Content? { loaded.flatMap { $0.request == request ? $0 : nil } }

    private var formattedOutput: some View {
        VStack(alignment: .leading, spacing: 0) {
            if row.reference.kind.configurationKind == nil {
                formatPicker(tabs: [.yaml, .describe], identifier: "desktopInspectorOutputFormat")
            } else if tab == .yaml {
                formatPicker(tabs: [.metadata, .yaml], identifier: "desktopConfigurationFormat")
            }
            if tab == .describe, let content = activeContent, let describe = content.podDescribe {
                structuredPanel(raw: content.text, identifier: "desktopPodDescribe") {
                    DesktopPodDescribeView(describe: describe)
                }
            } else {
                textPanel
            }
        }
    }

    private func formatPicker(tabs: [DesktopInspectorTab], identifier: String) -> some View {
        Picker(studioText("输出格式"), selection: $workspace.inspectorTab) {
            ForEach(tabs) { item in Text(item.title()).tag(item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .accessibilityIdentifier(identifier)
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if request.overviewWarning, let event = activeContent?.events.first(where: \.warning) {
                    podAttention(event)
                }
                if let timing = row.cronTiming {
                    cronJobOverview(timing)
                } else if let details = row.workloadDetails {
                    workloadOverview(details)
                } else {
                    overviewSummary
                }
                if row.reference.kind == .events {
                    eventTimelineItem(row, allowNavigation: true)
                }
                if let pod = row.pod, !pod.containers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle(studioText("容器"), symbol: "shippingbox")
                        ForEach(pod.containers) { container in
                            containerOverview(container)
                        }
                    }
                }
                if row.owner != nil || row.node != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle(studioText("运行位置"), symbol: "point.3.connected.trianglepath.dotted")
                        if let owner = row.owner { resourceLink(studioText("上级资源"), target: owner) }
                        if let node = row.node {
                            resourceLink(studioText("节点"), target: .init(kind: .nodes, name: node, namespace: "", uid: nil))
                        }
                    }
                }
                overviewInformation
                if let access = row.access {
                    subjectLinks(access.subjects)
                    if row.reference.kind == .serviceaccounts {
                        subjectLinks([.init(kind: .serviceAccount, name: row.reference.name, namespace: row.namespace)])
                    }
                    if !access.rules.isEmpty { accessValues(studioText("授权规则"), access.rules) }
                }
                metadata("Labels", row.labels)
                metadata("Annotations", row.annotations)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func podAttention(_ warning: DesktopResourceRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(warning.name, systemImage: "exclamationmark.triangle")
                .font(.callout.weight(.semibold)).foregroundStyle(palette.warning)
            let message = warning.eventDetail?.message ?? warning.summary
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            HStack(spacing: 8) {
                if let observed = warning.eventDetail?.lastObserved {
                    Text(observed, style: .relative).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { workspace.inspectorTab = .events } label: {
                    Label(studioText("查看事件"), systemImage: "arrow.right").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("desktopPodRecentWarning")
    }

    private func cronJobOverview(_ timing: DesktopCronJobTiming) -> some View {
        let cadence = timing.refreshInterval
        let now = Date.now.timeIntervalSince1970
        let tick = Date(timeIntervalSince1970: floor(now / cadence) * cadence)
        let format = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, timeZone: timing.timeZone ?? .gmt)
            .timeZone(.specificName(.short))
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(studioText("调度计划"), symbol: "clock.arrow.circlepath")
            if !row.summary.isEmpty { field(studioText("调度表达式"), row.summary).monospaced() }
            if let timeZone = timing.timeZoneName { field(studioText("时区"), timeZone) }
            if case .cronJob(let schedule) = row.workloadDetails {
                if let active = schedule.active { field(studioText("运行中 Job"), active.formatted()).monospacedDigit() }
                if let policy = schedule.concurrencyPolicy { field(studioText("并发策略"), policy) }
                if let successful = schedule.lastSuccessful {
                    field(studioText("最近一次成功"), successful.formatted(format)).monospacedDigit()
                }
            }
            if let started = activeContent?.cronJobRunHistory?.lastStarted {
                field(studioText("最近一次 Job 启动"), started.formatted(format))
                    .monospacedDigit()
                    .accessibilityIdentifier("desktopCronJobLastStart")
            }
            field(studioText("最近一次调度"), timing.lastScheduled?.formatted(format) ?? studioText("暂无调度记录"))
                .monospacedDigit()
                .accessibilityIdentifier("desktopCronJobLastSchedule")
            if let manual = activeContent?.cronJobRunHistory?.lastManuallyTriggered {
                field(studioText("最近一次手动触发"), manual.formatted(format)).monospacedDigit()
            }
            TimelineView(.periodic(from: tick, by: cadence)) { _ in
                let next = timing.nextScheduled(after: .now)
                VStack(alignment: .leading, spacing: 4) {
                    field(studioText("下次计划执行"), next?.formatted(format)
                          ?? studioText(timing.suspended ? "已挂起" : "无法计算下次执行时间"))
                        .monospacedDigit()
                        .accessibilityIdentifier("desktopCronJobNextSchedule")
                    if next != nil && timing.estimatesInUTC {
                        Text(studioText("未设置调度时区，按 UTC 估算。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if isListSelection {
                Button { workspace.presentResourceMutation(.triggerCronJob, for: row) } label: {
                    Label(studioText("立即执行…"), systemImage: ResourceMutation.triggerCronJob.icon)
                }
                .buttonStyle(.borderedProminent)
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("desktopCronJobRunNow")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private var overviewSummary: some View {
        if row.pod != nil || !row.status.isEmpty || !row.summary.isEmpty
            || row.reference.kind == .namespaces || row.reference.kind == .deployments {
            VStack(alignment: .leading, spacing: 8) {
                if row.pod != nil {
                    sectionTitle(studioText("运行状态"), symbol: "waveform.path")
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 20) { podSummary }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) { podSummary }
                    }
                } else {
                    if let progress = row.workloadProgress {
                        workloadCounts(progress)
                    } else if !row.summary.isEmpty, row.reference.kind != .events {
                        field(studioText("摘要"), row.summary)
                    }
                    if row.reference.kind == .services, let content = activeContent {
                        let available = content.endpointReadiness.map { "\($0.ready.formatted())/\($0.total.formatted())" }
                        field(studioText("可用端点"), available ?? "—", color: available == nil ? palette.muted : palette.network)
                            .monospacedDigit()
                    }
                }
                if row.reference.kind == .deployments, row.reference.uid != nil {
                    Button(studioText("查看关联 Pods")) { workspace.showPods(for: row.reference) }.buttonStyle(.link)
                }
                if row.reference.kind == .namespaces {
                    Button(studioText("使用此命名空间")) {
                        workspace.setNamespace(.named(row.reference.name))
                        workspace.setKind(.pods)
                    }
                    .buttonStyle(.link)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        }
    }

    @ViewBuilder private var podSummary: some View {
        field(studioText("容器就绪"), row.ready.isEmpty ? "—" : row.ready)
            .monospacedDigit()
        field(studioText("重启次数"), row.restarts.formatted())
            .monospacedDigit()
        if let created = DesktopCronJobTiming.timestamp(row.created) {
            VStack(alignment: .leading, spacing: 3) {
                Text(studioText("存续时间")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(created, style: .relative).font(.callout.monospacedDigit())
            }
        }
    }

    private func workloadCounts(_ progress: DesktopWorkloadProgress) -> some View {
        var fields: [(String, Int?)] = [
            (studioText("目标副本"), progress.desired),
            (studioText("就绪副本"), progress.ready),
            (studioText("可用副本"), progress.available)
        ]
        if row.reference.kind == .replicasets { fields.insert((studioText("当前副本"), progress.current), at: 1) }
        else { fields.insert((studioText("已更新副本"), progress.updated), at: 1) }
        return metricGrid(fields.map { ($0.0, $0.1?.formatted() ?? "—") })
    }

    @ViewBuilder private func workloadOverview(_ details: DesktopWorkloadDetails) -> some View {
        switch details {
        case .deployment(let rollout):
            if let progress = row.workloadProgress {
                sectionTitle(studioText("发布状态"), symbol: "waveform.path")
                workloadCounts(progress)
            }
            workloadFacts(studioText("发布配置"), symbol: "slider.horizontal.3", fields: [
                (studioText("更新策略"), rollout.strategy),
                (studioText("最大额外副本"), rollout.maxSurge),
                (studioText("最大不可用副本"), rollout.maxUnavailable),
                (studioText("发布修订"), rollout.revision),
                (studioText("容器镜像"), nonemptyList(rollout.images))
            ])
            if isListSelection, row.reference.uid != nil {
                Button(studioText("查看关联 Pods")) { workspace.showPods(for: row.reference) }.buttonStyle(.link)
            }
        case .replicaSet(let template):
            if let progress = row.workloadProgress {
                sectionTitle(studioText("副本状态"), symbol: "waveform.path")
                workloadCounts(progress)
            }
            workloadFacts(studioText("Pod 模板"), symbol: "square.on.square", fields: [
                (studioText("标签选择器"), nonemptyList(template.selectors)),
                (studioText("容器镜像"), nonemptyList(template.images))
            ])
        case .job(let job):
            let succeeded = (job.succeeded ?? 0).formatted()
            let completion = job.completions.map { succeeded + "/" + $0.formatted() } ?? succeeded
            sectionTitle(studioText("执行结果"), symbol: "checklist")
            metricGrid([(studioText("完成数"), completion), (studioText("运行中"), (job.active ?? 0).formatted()),
                        (studioText("失败 Pod"), (job.failed ?? 0).formatted())])
            let format = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)
            let elapsed = job.started.flatMap { start in job.finished.map { $0.timeIntervalSince(start) } }
            let duration = elapsed.flatMap { interval in
                interval >= 0 ? Duration.seconds(interval).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale)) : nil
            }
            workloadFacts(studioText("执行时间"), symbol: "clock", fields: [
                (studioText("开始时间"), job.started?.formatted(format)), (studioText("完成时间"), job.finished?.formatted(format)),
                (studioText("持续时间"), duration), (studioText("容器镜像"), nonemptyList(job.images))
            ])
        case .cronJob:
            EmptyView()
        }
    }

    private func metricGrid(_ metrics: [(String, String)]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .topLeading)], alignment: .leading, spacing: 10) {
            ForEach(metrics.indices, id: \.self) { index in
                field(metrics[index].0, metrics[index].1).monospacedDigit()
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private func workloadFacts(_ title: String, symbol: String, fields: [(String, String?)]) -> some View {
        let facts = fields.compactMap { name, value in value.flatMap { $0.isEmpty ? nil : (name, $0) } }
        if !facts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(title, symbol: symbol)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), alignment: .topLeading)], alignment: .leading, spacing: 8) {
                    ForEach(facts.indices, id: \.self) { index in field(facts[index].0, facts[index].1) }
                }
            }
        }
    }

    private func nonemptyList(_ values: [String]) -> String? {
        values.isEmpty ? nil : values.joined(separator: "\n")
    }

    private var podMetric: DesktopPodMetric? { workspace.metrics(for: row) ?? activeContent?.podMetric }

    @ViewBuilder private var overviewInformation: some View {
        if !row.created.isEmpty || row.pod != nil || row.reference.kind == .nodes {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(studioText("基本信息"))
                let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .topLeading),
                                    count: width >= 400 ? 2 : 1)
                LazyVGrid(columns: columns,
                          alignment: .leading, spacing: 8) {
                    if !row.created.isEmpty { field(studioText("创建时间"), row.created) }
                    if let pod = row.pod {
                        if let podMetric {
                            field(studioText("Pod CPU／内存"), podMetric.total.title)
                        } else if let issue = workspace.metricsIssue ?? activeContent?.error {
                            field(studioText("Pod CPU／内存"), studioText("指标不可用")).help(issue)
                        }
                        ForEach(pod.fields.filter {
                            $0.name != "Labels" && ($0.name != studioText("节点") || row.node == nil)
                                && ($0.name != studioText("控制器") || row.owner == nil)
                        }) { value in
                            field(value.name, value.value, color: value.name == "Pod IP" ? palette.network : .primary)
                        }
                    }
                    if row.reference.kind == .nodes {
                        if let content = activeContent {
                            field(studioText("CPU／内存"), content.error == nil && !content.text.isEmpty
                                  ? content.text : studioText("不可用")).help(content.error ?? "")
                        } else {
                            field(studioText("CPU／内存"), studioText("正在读取…"))
                        }
                    }
                }
            }
        }
    }

    private func resourceLink(_ title: String, target: DesktopResourceReference) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            let name = Text(target.name).lineLimit(2).truncationMode(.middle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .help(target.name)
            if workspace.showsResource(target.kind) {
                Button { workspace.inspectRelation(target, from: row.reference, in: connection) } label: { name }
                    .buttonStyle(.link)
                    .tint(target.kind.group == .network ? palette.network : palette.reference)
            } else {
                name.textSelection(.enabled)
            }
        }
    }

    private func sectionTitle(_ title: String, symbol: String? = nil) -> some View {
        Group {
            if let symbol { Label(title, systemImage: symbol) }
            else { Text(title) }
        }
        .font(.subheadline.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
    }

    private func containerOverview(_ container: PodResult.Container) -> some View {
        let usage = podMetric?.containers.first { $0.name == container.name }?.usage
        return VStack(alignment: .leading, spacing: 6) {
            Text(container.name).font(.callout.weight(.semibold))
                .lineLimit(2).truncationMode(.middle).help(container.name)
            StudioStatusLabel(container.presentationStatus)
                .fixedSize(horizontal: false, vertical: true)
            Text(container.role + studioText(" · 重启 \(container.restarts)"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let termination = container.termination {
                Text(termination).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if canOpenLog { containerActions(container) }
            DisclosureGroup(studioText("容器详情")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(container.image).foregroundStyle(palette.configuration)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let usage { Text(usage.title).monospacedDigit() }
                    if let resources = row.containerResources[container.name] {
                        containerBudget(studioText("资源请求"), budget: resources.requests, usage: usage)
                        containerBudget(studioText("资源限制"), budget: resources.limits, usage: usage)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 5)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }

    private func containerActions(_ container: PodResult.Container) -> some View {
        HStack(spacing: 10) {
            Button(studioText("查看日志")) { openLog(container: container.name) }
                .buttonStyle(.link)
            Menu {
                Button(studioText("上次日志")) { openLog(container: container.name, previous: true) }
                if isListSelection && !workspace.readOnly {
                    Divider()
                    ForEach(DesktopContainerOperation.allCases, id: \.self) { operation in
                        Button(operation.title) { workspace.presentContainer(operation, for: row, container: container.name) }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help(studioText("容器操作"))
            .accessibilityLabel(studioText("容器操作") + " · " + container.name)
        }
    }

    @ViewBuilder private func containerBudget(_ label: String, budget: DesktopCompute, usage: DesktopCompute?) -> some View {
        let budgetTitle = budget.title
        if !budgetTitle.isEmpty {
            let ratio = usage?.percentages(of: budget) ?? ""
            let summary = "\(label) · \(budgetTitle)"
            let text = ratio.isEmpty ? summary : "\(summary) (\(ratio))"
            Text(verbatim: text)
                .foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private var relations: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isListSelection {
                    Button { workspace.openXRay(row) } label: {
                        Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("desktopOpenXRay")
                }
                if let content = activeContent {
                    if let issue = content.relations.issue ?? content.error { errorLabel(issue) }
                    if let subjects = row.access?.subjects {
                        subjectLinks(subjects)
                    }
                    if content.relations.links.isEmpty && content.relations.issue == nil && content.error == nil
                        && (row.access?.principals.isEmpty ?? true) {
                        Text(studioText("没有关联资源")).foregroundStyle(.secondary)
                    }
                    let groups = Dictionary(grouping: content.relations.links, by: \.label)
                    ForEach(groups.keys.sorted {
                        relationOrder($0) == relationOrder($1) ? $0 < $1 : relationOrder($0) < relationOrder($1)
                    }, id: \.self) { label in
                        let category = DesktopRelationCategory(label: label)
                        VStack(alignment: .leading, spacing: 6) {
                            Label(relationGroupTitle(label), systemImage: category.symbol)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(category.color(in: palette))
                                .accessibilityAddTraits(.isHeader)
                            ForEach(groups[label] ?? []) { link in
                                relationRow(link.target, color: category.color(in: palette))
                            }
                        }
                    }
                } else {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopRelations")
    }

    private func relationOrder(_ label: String) -> Int {
        switch label {
        case "上级资源": 0
        case "下级资源": 1
        default: 2
        }
    }

    private func relationGroupTitle(_ label: String) -> String {
        guard label == "下级资源" else { return StudioTranslations.lookup(label) }
        switch row.reference.kind {
        case .deployments: return studioText("管理的 ReplicaSet")
        case .replicasets, .jobs: return studioText("管理的 Pod")
        case .cronjobs: return studioText("关联 Job")
        default: return StudioTranslations.lookup(label)
        }
    }

    @ViewBuilder private func relationRow(_ target: DesktopResourceReference, color: Color) -> some View {
        let linksEnabled = workspace.showsResource(target.kind)
        let details = HStack(alignment: .center, spacing: 8) {
            Image(systemName: target.kind.symbol).foregroundStyle(color).frame(width: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).font(.callout.weight(.medium))
                    .lineLimit(2).truncationMode(.middle).help(target.name)
                Text([target.kind.title, target.namespace].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if linksEnabled {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(color)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.40), in: RoundedRectangle(cornerRadius: 6))
        if linksEnabled {
            Button { workspace.inspectRelation(target, from: row.reference, in: connection) } label: {
                details.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("desktopInspectRelation-\(target.kind.rawValue)-\(target.name)")
        } else {
            details.textSelection(.enabled)
        }
    }

    @ViewBuilder private var events: some View {
        if let content = activeContent {
            if !content.text.isEmpty {
                structuredPanel(raw: content.text, identifier: "desktopEvents") {
                    eventTimeline(content)
                }
            } else {
                eventTimeline(content)
            }
        } else {
            ProgressView(studioText("正在读取事件…")).controlSize(.small).padding(12)
        }
    }

    private func eventTimeline(_ content: Content) -> some View {
        let visibleEvents = warningsOnly ? content.events.filter(\.warning) : content.events
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error = content.error {
                    errorLabel(error)
                } else if content.events.isEmpty {
                    Text(studioText("没有相关事件")).foregroundStyle(.secondary)
                } else {
                    Toggle(studioText("仅 Warning"), isOn: $warningsOnly)
                        .toggleStyle(.button).controlSize(.small)
                        .accessibilityIdentifier("desktopEventWarningsOnly")
                    if visibleEvents.isEmpty {
                        Text(studioText("没有 Warning 事件")).foregroundStyle(.secondary)
                    }
                    ForEach(visibleEvents) { event in
                        Divider()
                        eventTimelineItem(event, allowNavigation: false)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopEventTimeline")
    }

    private func eventTimelineItem(_ event: DesktopResourceRow, allowNavigation: Bool) -> some View {
        let detail = event.eventDetail
        let message = detail?.message ?? event.summary
        let time = detail?.lastObserved?.formatted(date: .abbreviated, time: .standard) ?? event.created
        let metadata = [
            time,
            detail?.count.map { studioText("发生 \($0.formatted()) 次") } ?? "",
            detail?.source ?? ""
        ].filter { !$0.isEmpty }.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 6) {
            StudioStatusLabel(event.presentationStatus, prominent: true)
                .font(.caption.weight(.medium))
            Text(event.name).font(.callout.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let detail, !detail.targetName.isEmpty {
                if allowNavigation, let target = detail.target {
                    resourceLink(studioText("关联资源"), target: target)
                } else {
                    Label(detail.targetName, systemImage: "link").foregroundStyle(palette.reference)
                        .font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !metadata.isEmpty {
                Label(metadata, systemImage: "clock").font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !message.isEmpty {
                DisclosureGroup(isExpanded: Binding(get: { expandedEvents.contains(event.id) }, set: {
                    if $0 { expandedEvents.insert(event.id) }
                    else { expandedEvents.remove(event.id) }
                })) {
                    Text(message).font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                } label: {
                    if expandedEvents.contains(event.id) {
                        Text(studioText("事件消息")).font(.caption)
                    } else {
                        Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var textPanel: some View {
        if let content = activeContent {
            if let error = content.error {
                ScrollView { errorLabel(error).padding(12) }
            } else if content.text.allSatisfy(\.isWhitespace) {
                ContentUnavailableView(studioText("暂无输出"), systemImage: "doc")
            } else {
                VStack(spacing: 4) {
                    if tab == .describe && row.reference.kind == .pods {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                copyRawButton(content.text, identifier: "desktopPodDescribe")
                                textControls
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 4) {
                                copyRawButton(content.text, identifier: "desktopPodDescribe")
                                HStack { textControls }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .controlSize(.small)
                    } else if tab == .yaml && row.reference.kind.configurationKind != nil {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Button(studioText("复制")) { copy(content.text) }
                                configurationEditButton(startsInYAML: true)
                                textControls
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Button(studioText("复制")) { copy(content.text) }
                                    configurationEditButton(startsInYAML: true)
                                }
                                HStack { textControls }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .controlSize(.small)
                    } else {
                        HStack {
                            Button(studioText("复制")) { copy(content.text) }
                            textControls
                        }
                        .controlSize(.small)
                    }
                    inspectorText(content.text)
                }
                .padding(10)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
    }

    @ViewBuilder private var configurationData: some View {
        if let content = activeContent {
            let isSecret = row.reference.kind == .secrets
            let keys = isSecret ? content.secretKeys.map { ConfigurationKey(section: .data, name: $0) }
                : content.configurationEntries.map { ConfigurationKey(section: $0.section, name: $0.key) }
            if let error = content.error {
                ScrollView { errorLabel(error).padding(12) }
            } else if let current = keys.first(where: { $0 == configurationKey }) ?? keys.first {
                Group {
                    if width >= 530 {
                        HStack(alignment: .top, spacing: 12) {
                            configurationKeyList(keys, selected: current, isSecret: isSecret)
                                .frame(width: min(200, width * 0.30))
                            Divider()
                            configurationValue(current, content: content, isSecret: isSecret)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker(studioText("键名"), selection: Binding(get: { current }, set: selectConfigurationKey)) {
                                ForEach(keys) { key in
                                    Text(key.name).lineLimit(1).tag(key)
                                }
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("desktopConfigurationKey")
                            configurationValue(current, content: content, isSecret: isSecret)
                        }
                    }
                }
                .padding(12)
            } else {
                VStack(spacing: 8) {
                    ContentUnavailableView(studioText("没有数据键。"), systemImage: isSecret ? "key" : "doc")
                    configurationEditButton(startsInYAML: false)
                }
                .padding(12)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
    }

    private func configurationKeyList(_ keys: [ConfigurationKey], selected: ConfigurationKey, isSecret: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(studioText("键名"), symbol: isSecret ? "key" : "list.bullet")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(keys) { key in
                        Button { selectConfigurationKey(key) } label: {
                            Label(key.name, systemImage: isSecret ? "key" : "doc.text")
                                .lineLimit(2).truncationMode(.middle).help(key.name)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                                .padding(6)
                                .background {
                                    if key == selected { RoundedRectangle(cornerRadius: 5).fill(palette.reference.opacity(0.14)) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == selected ? .isSelected : [])
                    }
                }
            }
            .accessibilityIdentifier("desktopConfigurationKey")
        }
    }

    private func selectConfigurationKey(_ key: ConfigurationKey) {
        configurationKey = key
        hideSecretValue()
    }

    @ViewBuilder private func configurationValue(_ key: ConfigurationKey, content: Content, isSecret: Bool) -> some View {
        if isSecret {
            secretValuePanel(key)
        } else if let entry = content.configurationEntries.first(where: { $0.key == key.name && $0.section == key.section }) {
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle(entry.key, symbol: "doc.text")
                HStack {
                    Button(studioText("复制")) { copy(entry.value) }
                    configurationEditButton(startsInYAML: false)
                    Spacer(minLength: 0)
                    Text(configurationFormat(entry)).font(.caption).foregroundStyle(.secondary)
                }
                .controlSize(.small)
                configurationPreview(entry)
            }
        }
    }

    private func configurationFormat(_ entry: ConfigurationEntry) -> String {
        if entry.format == .base64 { return "Base64" }
        switch (entry.key as NSString).pathExtension.lowercased() {
        case "yaml", "yml": return "YAML"
        case "json": return "JSON"
        default: return studioText("文本")
        }
    }

    private func configurationPreview(_ entry: ConfigurationEntry) -> some View {
        Group {
            if entry.value.isEmpty {
                Text(studioText("空值")).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            } else if configurationFormat(entry) == "YAML" {
                YAMLDocumentView(text: entry.value, wraps: wrapsText)
            } else {
                ConsoleTextView(text: entry.value, search: "", wraps: wrapsText)
            }
        }
        .id(entry.id)
        .background(Color(nsColor: .textBackgroundColor))
        .accessibilityIdentifier("desktopConfigurationKeyValue")
    }

    private func secretValuePanel(_ key: ConfigurationKey) -> some View {
        let currentReveal = SecretReveal(request: request, key: key.name)
        let revealing = secretReveal == currentReveal
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle(key.name, symbol: "key")
            HStack {
                Button {
                    if revealing { hideSecretValue() }
                    else {
                        hideSecretValue()
                        secretReveal = currentReveal
                    }
                } label: {
                    Label(studioText(revealing ? "隐藏值" : "显示值"), systemImage: revealing ? "eye.slash" : "eye")
                }
                .disabled(request.resource.uid == nil)
                .accessibilityIdentifier("desktopRevealSecretValue")
                configurationEditButton(startsInYAML: false)
            }
            .controlSize(.small)
            if revealing, let secretValue {
                if secretValue.format == .base64 { Text("Base64").font(.caption).foregroundStyle(.secondary) }
                configurationPreview(secretValue)
            } else if revealing, let secretError {
                errorLabel(secretError)
            } else if revealing {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            } else {
                Label(studioText("值已隐藏"), systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(.secondary)
                Text("••••••••").font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
            }
        }
    }

    private var configurationMetadata: some View {
        VStack(alignment: .leading, spacing: 0) {
            formatPicker(tabs: [.metadata, .yaml], identifier: "desktopConfigurationFormat")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !row.created.isEmpty { field(studioText("创建时间"), row.created) }
                    if let uid = row.reference.uid { field("UID", uid) }
                    if row.reference.kind == .secrets {
                        Text(studioText("敏感字段已隐藏。")).font(.caption).foregroundStyle(.secondary)
                    }
                    configurationEditButton(startsInYAML: false)
                    metadata("Labels", row.labels)
                    metadata("Annotations", row.annotations)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
    }

    private func hideSecretValue() {
        secretReveal = nil
        secretValue = nil
        secretError = nil
    }

    @ViewBuilder private func configurationEditButton(startsInYAML: Bool) -> some View {
        if isListSelection {
            Button(studioText("编辑配置…")) { workspace.presentConfiguration(row, startsInYAML: startsInYAML) }
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("desktopInspectorEditConfiguration")
        }
    }

    private func structuredPanel<StructuredContent: View>(raw: String, identifier: String,
                                                            @ViewBuilder content: () -> StructuredContent) -> some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    outputPicker(identifier)
                    Spacer(minLength: 0)
                    copyRawButton(raw, identifier: identifier)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) {
                    outputPicker(identifier)
                    copyRawButton(raw, identifier: identifier)
                }
            }
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
            if outputMode == .structured {
                content()
            } else {
                VStack(spacing: 4) {
                    HStack { textControls }.controlSize(.small)
                    inspectorText(raw)
                        .accessibilityIdentifier(identifier + "Raw")
                }
                .padding(10)
            }
        }
    }

    private func outputPicker(_ identifier: String) -> some View {
        Picker(studioText("显示方式"), selection: $outputMode) {
            Text(studioText("结构化")).tag(OutputMode.structured)
            Text(studioText("原始输出")).tag(OutputMode.raw)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier(identifier + "Mode")
    }

    private func copyRawButton(_ text: String, identifier: String) -> some View {
        Button(studioText("复制原始输出")) { copy(text) }
            .accessibilityIdentifier(identifier + "CopyRaw")
    }

    @ViewBuilder private var rolloutPanel: some View {
        if let rollout = activeContent?.rollout {
            structuredPanel(raw: rollout.raw, identifier: "desktopRollout") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let progress = row.workloadProgress {
                            workloadCounts(progress)
                            if progress.currentGeneration == false {
                                StudioStatusLabel(.init(title: studioText("等待控制器同步"), severity: .attention))
                                    .font(.caption)
                            } else if let desired = progress.desired, let available = progress.available, desired > 0 {
                                ProgressView(value: Double(min(available, desired)), total: Double(desired))
                                    .tint(palette.color(for: row.presentationStatus.severity))
                                    .accessibilityLabel(studioText("可用副本"))
                            }
                        }
                        Divider()
                        sectionTitle(studioText("发布状态"))
                        rolloutText(rollout.status)
                        Divider()
                        sectionTitle(studioText("发布历史"))
                        if rollout.history.succeeded, let revisions = RenderedCommandResult.rolloutRevisions(rollout.history.text) {
                            ForEach(revisions) { revision in
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(revision.name).font(.callout.weight(.medium)).monospacedDigit()
                                        if revision.value != "<none>", revision.value != "–" {
                                            Text(revision.value).font(.caption).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .textSelection(.enabled)
                                } icon: {
                                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(palette.configuration)
                                }
                            }
                        } else {
                            rolloutText(rollout.history)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("desktopRolloutStructured")
            }
        } else {
            textPanel
        }
    }

    @ViewBuilder private func rolloutText(_ output: RolloutCommand) -> some View {
        if output.succeeded {
            Text(output.text.trimmed.isEmpty ? studioText("暂无输出") : output.text.trimmed)
                .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else {
            errorLabel(output.text)
        }
    }

    @ViewBuilder private var textControls: some View {
        Button(studioText("展开")) { expanded = true }
        Spacer(minLength: 0)
        Toggle(studioText("自动换行"), isOn: $wrapsText).toggleStyle(.button)
    }

    @ViewBuilder private func inspectorText(_ text: String) -> some View {
        Group {
            if tab == .yaml {
                YAMLDocumentView(text: text, wraps: wrapsText)
            } else {
                ConsoleTextView(text: text, search: "", wraps: wrapsText)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder private func subjectLinks(_ subjects: [DesktopRBACSubject]) -> some View {
        if workspace.shows(.rbac), !subjects.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("授权主体")).font(.subheadline.bold())
                ForEach(Array(Set(subjects)).sorted { $0.title < $1.title }) { subject in
                    Button(subject.title) { workspace.openRBACSubjects(subject) }.buttonStyle(.link)
                }
            }
        }
    }

    private func accessValues(_ title: String, _ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.bold())
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(value).font(.caption.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func metadata(_ title: String, _ values: [String: String]) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(values.keys.sorted(), id: \.self) { key in
                    let value = values[key] ?? ""
                    field(key, value)
                        .contextMenu {
                            Button(studioText("复制")) { copy(key + "=" + value) }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            Label(title + " (" + values.count.formatted() + ")", systemImage: title == "Labels" ? "tag" : "note.text")
                .font(.subheadline.weight(.medium))
        }
        .disabled(values.isEmpty)
    }

    private func field(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).font(.callout).foregroundStyle(color).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func errorLabel(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(palette.warning)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func load(_ request: Request) async {
        let resource = request.resource
        let namespace = resource.namespace.isEmpty ? [] : DesktopNamespace.named(resource.namespace).listArguments
        let resourceName = resource.kind.group == .access && !resource.kind.apiGroup.isEmpty
            ? resource.kind.rawValue + "." + resource.kind.apiGroup : resource.kind.rawValue
        let argument = resourceName + "/" + resource.name
        var value = Content(request: request)
        do {
            switch request.tab {
            case .overview:
                if request.overviewWarning {
                    value.events = (try? await DesktopResourceReader.events(for: resource, in: request.connection)) ?? []
                }
                if resource.kind == .pods, !isListSelection {
                    let metrics = try await DesktopPodMetric.list(in: request.connection, namespace: .named(resource.namespace))
                    value.podMetric = metrics[resource.namespace + "/" + resource.name].flatMap { $0.applies(to: row) ? $0 : nil }
                } else if resource.kind == .nodes {
                    value.text = try await DesktopResourceReader.text(
                        ["top", "node", resource.name, "--no-headers"], in: request.connection, namespace: namespace
                    ).split(whereSeparator: \.isWhitespace).dropFirst().joined(separator: " · ")
                } else if resource.kind == .services {
                    value.endpointReadiness = await DesktopResourceRelations.endpointReadiness(for: resource, in: request.connection)
                } else if resource.kind == .cronjobs {
                    value.cronJobRunHistory = try await DesktopResourceRelations.cronJobRunHistory(for: resource, in: request.connection)
                }
            case .relations:
                value.relations = try await DesktopResourceRelations.load(for: row, in: request.connection)
            case .events:
                let events = try await DesktopResourceReader.eventOutput(for: resource, in: request.connection)
                value.events = events.rows
                value.text = events.raw
            case .yaml:
                if resource.kind == .secrets { value.text = row.redactedSecretYAML }
                else {
                    value.text = try await DesktopResourceReader.text(
                        ["get", argument, "-o", "yaml"], in: request.connection, namespace: namespace
                    )
                }
            case .data:
                if resource.kind == .secrets {
                    value.secretKeys = try await DesktopResourceReader.secretKeys(for: resource, in: request.connection)
                } else if resource.kind == .configmaps {
                    let data = try await DesktopResourceReader.read(request.connection.command(
                        ["get", argument, "-o", "json"], namespace: namespace
                    ))
                    let document = try JSONDecoder().decode(KubernetesConfiguration.self, from: data)
                    guard document.kind == KubernetesResourceKind.configMap.title,
                          document.metadata.name == resource.name, document.metadata.namespace == resource.namespace,
                          resource.uid == nil || document.metadata.uid == resource.uid else {
                        throw ResourceMutationFailure.targetChanged
                    }
                    value.configurationEntries = document.entries
                }
            case .metadata:
                break
            case .describe:
                if resource.kind == .secrets {
                    value.text = row.redactedSecretYAML
                } else if resource.kind == .pods {
                    let command = request.connection.command(["describe", argument], namespace: namespace)
                    let data = try await DesktopResourceReader.read(command)
                    let raw = String(decoding: data, as: UTF8.self)
                    value.text = raw
                    value.podDescribe = await Task.detached {
                        PodDescribe(raw, pod: resource.name, namespace: resource.namespace)
                    }.value
                } else {
                    value.text = try await DesktopResourceReader.text(
                        ["describe", argument], in: request.connection, namespace: namespace
                    )
                }
            case .rollout:
                async let status = rollout(["rollout", "status", argument, "--watch=false"], in: request.connection, namespace: namespace)
                async let history = rollout(["rollout", "history", argument], in: request.connection, namespace: namespace)
                let output = await RolloutOutput(status: status, history: history)
                value.rollout = output
                value.text = output.raw
            }
        } catch {
            value.error = error.localizedDescription
        }
        if !Task.isCancelled { loaded = value }
    }

    private func loadSecretValue(_ reveal: SecretReveal) async {
        do {
            guard workspace.connection == reveal.request.connection else { throw ConfigurationFailure.environmentChanged }
            let value = try await DesktopResourceReader.secretValue(for: reveal.key, resource: reveal.request.resource,
                                                                    in: reveal.request.connection)
            guard isCurrentSecretReveal(reveal) else { return }
            secretValue = value
        } catch {
            guard isCurrentSecretReveal(reveal) else { return }
            secretError = error.localizedDescription
        }
    }

    private func isCurrentSecretReveal(_ reveal: SecretReveal) -> Bool {
        !Task.isCancelled && secretReveal == reveal && request == reveal.request
            && workspace.connection == reveal.request.connection
    }

    private nonisolated func rollout(_ arguments: [String], in connection: DesktopConnection,
                                     namespace: [String]) async -> RolloutCommand {
        do {
            let data = try await DesktopResourceReader.read(connection.command(arguments, namespace: namespace))
            return RolloutCommand(text: String(decoding: data, as: UTF8.self), succeeded: true)
        } catch {
            return RolloutCommand(text: error.localizedDescription, succeeded: false)
        }
    }
}
