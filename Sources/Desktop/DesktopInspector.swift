import SwiftUI

struct DesktopInspector: View {
    @ObservedObject var workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let connection: DesktopConnection
    let width: CGFloat
    var isListSelection = true

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @State private var loaded: Content?
    @State private var expanded = false
    @State private var wrapsText = true
    @State private var outputMode = OutputMode.structured
    @State private var showingConfigurationKeys = false
    @State private var configurationKey: String?
    @State private var warningsOnly = false
    @State private var expandedEvents: Set<DesktopResourceRow.ID> = []

    private enum OutputMode: Hashable { case structured, raw }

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
        let configurationKeys: Bool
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
    }

    private var request: Request {
        Request(tab: tab, resource: row.reference, connection: connection, revision: workspace.revision,
                configurationKeys: tab == .yaml && row.reference.kind == .configmaps && showingConfigurationKeys,
                lastCronSchedule: tab == .overview ? row.cronTiming?.lastScheduled : nil)
    }

    private var tab: DesktopInspectorTab { workspace.inspectorTab }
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
            case .describe:
                if let content = activeContent, let describe = content.podDescribe {
                    structuredPanel(raw: content.text, identifier: "desktopPodDescribe") {
                        DesktopPodDescribeView(describe: describe)
                    }
                } else {
                    textPanel
                }
            case .yaml:
                if row.reference.kind == .configmaps { configurationPanel }
                else { textPanel }
            case .rollout: rolloutPanel
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: request) { await load(request) }
        .onChange(of: request) { previous, current in
            if previous.tab != current.tab || previous.resource != current.resource || previous.connection != current.connection {
                outputMode = .structured
                expanded = false
            }
            if previous.resource != current.resource || previous.connection != current.connection {
                warningsOnly = false
                expandedEvents = []
            }
        }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .leading) {
                HStack {
                    Text(row.reference.name + " · " + tabTitle(tab))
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
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.reference.name)
                    .font(.headline).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled).help(row.reference.name)
                    .accessibilityIdentifier("desktopInspectedResource")
                    .accessibilityAddTraits(.isHeader)
                let kind = row.reference.kind
                let scope = row.namespace.isEmpty ? studioText("集群级") : row.namespace
                Text((kind.presetKind?.title ?? kind.title) + " · " + scope)
                    .font(.caption).foregroundStyle(palette.reference)
                    .lineLimit(2).truncationMode(.middle).help(scope)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isListSelection { resourceActions }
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
            if row.pod != nil {
                Button(studioText("查看日志")) { workspace.openLog(row) }
                Button(studioText("查看上次日志")) { workspace.openLog(row, previous: true) }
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
        let available = DesktopInspectorTab.allCases.filter { $0 != .rollout || row.reference.kind == .deployments }
        let primary: [DesktopInspectorTab] = row.reference.kind == .pods ? [.overview, .events, .describe] : [.overview, .events]
        let overflow = available.filter { !primary.contains($0) }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(available, content: tabButton)
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                ForEach(primary, content: tabButton)
                tabMenu(overflow, iconOnly: true)
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                ForEach(primary.prefix(2), content: tabButton)
                tabMenu(available.filter { !primary.prefix(2).contains($0) })
            }
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("资源详情"))
    }

    private func tabMenu(_ tabs: [DesktopInspectorTab], iconOnly: Bool = false) -> some View {
        Menu {
            ForEach(tabs) { item in
                Button { workspace.inspectorTab = item } label: {
                    if item == tab { Label(tabTitle(item), systemImage: "checkmark") }
                    else { Text(tabTitle(item)) }
                }
            }
        } label: {
            if iconOnly {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(tabs.contains(tab) ? Color.accentColor : .primary)
            } else {
                Label(tabs.contains(tab) ? tabTitle(tab) : studioText("更多"), systemImage: "ellipsis")
                    .lineLimit(1)
            }
        }
        .help(studioText("更多详情页签"))
        .accessibilityLabel(tabs.contains(tab) ? tabTitle(tab) : studioText("更多详情页签"))
        .accessibilityIdentifier("desktopInspectorMoreTabs")
    }

    private func tabButton(_ item: DesktopInspectorTab) -> some View {
        Button { workspace.inspectorTab = item } label: {
            Text(tabTitle(item)).fontWeight(item == tab ? .semibold : .regular)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if item == tab {
                        RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.16))
                    }
                }
                .foregroundStyle(item == tab ? Color.accentColor : Color.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item == tab ? .isSelected : [])
        .accessibilityIdentifier("desktopInspectorTab-" + item.rawValue)
    }

    private func tabTitle(_ item: DesktopInspectorTab) -> String { StudioTranslations.lookup(item.rawValue) }

    private var activeContent: Content? { loaded.flatMap { $0.request == request ? $0 : nil } }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let timing = row.cronTiming {
                    cronJobOverview(timing)
                } else {
                    overviewSummary
                }
                if row.reference.kind == .events {
                    eventTimelineItem(row, allowNavigation: true)
                }
                if let pod = row.pod, !pod.containers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle(studioText("容器"))
                        ForEach(pod.containers) { container in
                            containerOverview(container)
                        }
                    }
                }
                if row.owner != nil || row.node != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle(studioText("运行位置"))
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
                if row.reference.kind.configurationKind != nil {
                    Button(studioText("查看 YAML")) { workspace.inspectorTab = .yaml }
                        .accessibilityIdentifier("desktopInspectorViewConfigurationYAML")
                    if row.reference.kind == .secrets {
                        Text(studioText("敏感字段已隐藏。")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                metadata("Labels", row.labels)
                metadata("Annotations", row.annotations)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func cronJobOverview(_ timing: DesktopCronJobTiming) -> some View {
        let cadence = timing.refreshInterval
        let now = Date.now.timeIntervalSince1970
        let tick = Date(timeIntervalSince1970: floor(now / cadence) * cadence)
        let format = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, timeZone: timing.timeZone ?? .gmt)
            .timeZone(.specificName(.short))
        return VStack(alignment: .leading, spacing: 8) {
            statusField
            field(studioText("调度表达式"), row.summary).monospaced()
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
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 20) { podSummary }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) { podSummary }
                    }
                } else {
                    if !row.status.isEmpty { statusField }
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
        statusField
        field(studioText("就绪"), row.ready.isEmpty ? "—" : row.ready)
            .monospacedDigit()
        field(studioText("重启"), row.restarts.formatted())
            .monospacedDigit()
    }

    private var statusField: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText("状态")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            StudioStatusLabel(row.presentationStatus, prominent: true)
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("desktopOverviewResourceStatus")
    }

    private func workloadCounts(_ progress: DesktopWorkloadProgress) -> some View {
        let fields: [(String, Int?)] = [
            (studioText("目标副本"), progress.desired),
            (studioText("已更新副本"), progress.updated),
            (studioText("就绪副本"), progress.ready),
            (studioText("可用副本"), progress.available)
        ]
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), alignment: .topLeading)], alignment: .leading, spacing: 8) {
            ForEach(fields.indices, id: \.self) { index in
                field(fields[index].0, fields[index].1?.formatted() ?? "—")
                    .monospacedDigit()
            }
        }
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
                Button { workspace.navigate(to: target, remember: true) } label: { name }
                    .buttonStyle(.link)
                    .tint(target.kind.group == .network ? palette.network : palette.reference)
            } else {
                name.textSelection(.enabled)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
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
            if isListSelection { containerActions(container) }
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
            Button(studioText("查看日志")) { workspace.openLog(row, container: container.name) }
                .buttonStyle(.link)
            Menu {
                Button(studioText("上次日志")) { workspace.openLog(row, container: container.name, previous: true) }
                if !workspace.readOnly {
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
                    ForEach(groups.keys.sorted(), id: \.self) { label in
                        let category = DesktopRelationCategory(label: label)
                        VStack(alignment: .leading, spacing: 6) {
                            Label(StudioTranslations.lookup(label), systemImage: category.symbol)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(category.color(in: palette))
                                .accessibilityAddTraits(.isHeader)
                            ForEach(groups[label] ?? []) { link in
                                let details = VStack(alignment: .leading, spacing: 2) {
                                    Text(link.target.name).font(.callout.weight(.medium))
                                        .lineLimit(2).truncationMode(.middle).help(link.target.name)
                                    Text([link.target.kind.title, link.target.namespace]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(2).truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if workspace.showsResource(link.target.kind) {
                                    Button { workspace.navigate(to: link.target, remember: true) } label: {
                                        details.contentShape(Rectangle())
                                    }
                                    .buttonStyle(.link)
                                    .tint(category.color(in: palette))
                                } else {
                                    details.textSelection(.enabled)
                                }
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
                if row.reference.kind != .events, !row.status.isEmpty { statusField }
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

    private var configurationPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker(studioText("资源 YAML"), selection: $showingConfigurationKeys) {
                Text(studioText("资源 YAML")).tag(false)
                Text(studioText("数据键")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .accessibilityIdentifier("desktopConfigurationFormat")

            if showingConfigurationKeys { configurationKeyPanel }
            else { textPanel }
        }
    }

    @ViewBuilder private var configurationKeyPanel: some View {
        if let content = activeContent {
            if let error = content.error {
                ScrollView { errorLabel(error).padding(12) }
            } else if let entry = content.configurationEntries.first(where: { $0.key == configurationKey })
                ?? content.configurationEntries.first {
                VStack(alignment: .leading, spacing: 6) {
                    Picker(studioText("键名"), selection: Binding(get: { entry.key }, set: { configurationKey = $0 })) {
                        ForEach(content.configurationEntries, id: \.key) { item in
                            Text(item.key).lineLimit(1).tag(item.key)
                        }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("desktopConfigurationKey")
                    HStack {
                        Button(studioText("复制")) { copy(entry.value) }
                        configurationEditButton(startsInYAML: false)
                        Spacer(minLength: 0)
                        if entry.format == .base64 { Text("Base64").font(.caption).foregroundStyle(.secondary) }
                    }
                    .controlSize(.small)
                    Group {
                        if entry.format == .text && ["yaml", "yml"].contains((entry.key as NSString).pathExtension.lowercased()) {
                            YAMLDocumentView(text: entry.value, wraps: wrapsText)
                        } else {
                            ConsoleTextView(text: entry.value, search: "", wraps: wrapsText)
                        }
                    }
                    .id(entry.key)
                    .background(Color(nsColor: .textBackgroundColor))
                    .accessibilityIdentifier("desktopConfigurationKeyValue")
                }
                .padding(10)
            } else {
                ContentUnavailableView(studioText("没有数据键。"), systemImage: "doc")
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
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
                        statusField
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
                else if request.configurationKeys {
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
                else {
                    value.text = try await DesktopResourceReader.text(
                        ["get", argument, "-o", "yaml"], in: request.connection, namespace: namespace
                    )
                }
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
