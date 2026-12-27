import AppKit
import SwiftUI

extension DesktopInspector {
    var deploymentHeader: some View {
        let scope = ["Deployment", row.namespace, connection.context.name].filter { !$0.isEmpty }.joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 10) {
            workloadHeading(symbol: DesktopResourceKind.deployments.symbol, tint: palette.configuration, scope: scope) {
                resourceActions
            }
            HStack(spacing: 8) {
                if row.workloadProgress?.currentGeneration != false {
                    headerStatus
                } else {
                    StudioStatusLabel(.init(title: studioText("等待控制器同步"), severity: .attention))
                        .accessibilityIdentifier("desktopOverviewResourceStatus")
                }
                if let revision = row.workloadRevision {
                    Text(studioText("修订 #\(revision)")).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.caption)
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopDeploymentInspectorHeader")
    }

    @ViewBuilder private var deploymentReplicas: some View {
        if let progress = row.workloadProgress {
            let status = row.workloadStatus
            let display = DesktopDeploymentReplicaDisplay(progress: progress, status: status)
            let expanded = workloadDisclosure(.replicas)
            let showsMetrics = display.showsMetrics(expanded: expanded.wrappedValue)
            let desired = progress.desired?.formatted() ?? "—"
            let tint = status.color(palette)
            VStack(alignment: .leading, spacing: 9) {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    sectionTitle(studioText("副本状态"), symbol: "square.stack")
                    Spacer(minLength: 8)
                    Text(showsMetrics
                         ? studioText("当前 \(progress.current?.formatted() ?? "—") · 目标 \(desired)")
                         : studioText("目标 \(desired)"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                switch display {
                case .waiting:
                    Label(studioText("等待控制器确认新配置"), systemImage: "clock")
                        .font(.callout).foregroundStyle(.secondary)
                case .summary(let summary):
                    HStack(spacing: 6) {
                        Image(systemName: status.symbol).foregroundStyle(tint).accessibilityHidden(true)
                        Text(summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button { expanded.wrappedValue.toggle() } label: {
                            HStack(spacing: 3) {
                                Text(showsMetrics ? studioText("收起") : studioText("明细"))
                                Image(systemName: showsMetrics ? "chevron.up" : "chevron.down").accessibilityHidden(true)
                            }
                        }
                        .buttonStyle(.link).font(.caption).fixedSize()
                        .accessibilityIdentifier("desktopDeploymentReplicaDetails")
                    }
                case .details:
                    EmptyView()
                }
                if showsMetrics {
                    HStack(spacing: 14) {
                        deploymentReplicaMetric("就绪", value: progress.ready, desired: progress.desired, tint: tint)
                        Divider()
                        deploymentReplicaMetric("可用", value: progress.available, desired: progress.desired, tint: tint)
                        Divider()
                        deploymentReplicaMetric("已更新", value: progress.updated, desired: progress.desired, tint: tint)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if case .details(let note?) = display {
                        Text(note).font(.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityIdentifier("desktopWorkloadProgress")
        }
    }

    private func deploymentReplicaMetric(_ title: StudioMessage, value: Int?, desired: Int?, tint: Color) -> some View {
        let belowTarget = if let value, let desired { value < desired } else { false }
        return VStack(alignment: .leading, spacing: 3) {
            Text(studioText(title)).font(.caption).foregroundStyle(.secondary)
            Text(value?.formatted() ?? "—")
                .font(.title2.weight(.semibold).monospacedDigit())
                .foregroundStyle(belowTarget ? tint : palette.ink)
                .lineLimit(1).minimumScaleFactor(0.7).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    var currentReplica: DesktopAIFocus.Replica? {
        guard matchesLoadedRequest, let content = activeContent, !content.isPreview, content.error == nil,
              content.relations.issue == nil, let access = content.relationsAccess, let revision = row.workloadRevision,
              let replica = content.relations.workloadChildren.first(where: {
                  $0.workloadRevision == revision && $0.deploymentController == row.reference && $0.reference.uid?.isEmpty == false
              }) else { return nil }
        return .init(deployment: row.reference, version: row.resourceVersion, revision: workspace.revision,
                     access: access, current: replica.reference)
    }

    var deploymentOverview: some View {
        let contentReady = activeContent.map { !$0.isPreview || $0.error != nil } ?? false
        let state = workloadState
        let output = state.openSections.contains(.raw) ? state.output : nil
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    deploymentAttention { scrollToDeployment(.events, using: proxy, contentReady: contentReady) }
                    deploymentReplicas
                    deploymentBasics
                    deploymentEvents.id(DeploymentAnchor.events)
                    deploymentRevisions.id(DeploymentAnchor.revisions)
                        .simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.revisions, in: row.reference) })
                    workloadPodsSection(preview: false)
                    deploymentRelations.id(DeploymentAnchor.relations)
                    if !row.labels.isEmpty || !row.annotations.isEmpty {
                        detailSection(studioText("标签与注解"), symbol: "tag") {
                            metadataFields("Labels", row.labels)
                            metadataFields("Annotations", row.annotations)
                        }
                    }
                    deploymentRawOutput.id(DeploymentAnchor.raw)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background { workloadScrollTracker(contentReady: contentReady) }
            }
            .accessibilityIdentifier("desktopDeploymentInspectorDetails")
            .onChange(of: currentReplica, initial: true) { _, value in workspace.aiFocus.replica = value }
            .onChange(of: workspace.aiFocus.jump, initial: true) { _, jump in
                guard let jump, jump.source == row.reference else { return }
                if jump.section == .summary {
                    workspace.aiFocus.jump = nil
                    state.openSections.remove(.raw)
                    proxy.scrollTo(DeploymentAnchor.events, anchor: .top)
                    return
                }
                guard jump.section == .revisions else { return }
                workspace.aiFocus.jump = nil
                scrollToDeployment(.revisions, using: proxy, contentReady: contentReady)
            }
            .onChange(of: contentReady) { _, ready in
                guard ready, let anchor = pendingDeploymentAnchor else { return }
                scrollToDeployment(anchor, using: proxy, contentReady: true)
            }
            .onChange(of: output) { _, format in
                workspace.aiFocus.focusOutput(format, in: row.reference)
                if format != nil { scrollToDeployment(.raw, using: proxy, contentReady: contentReady) }
            }
            .onChange(of: workspace.inspectorTab, initial: true) { _, selected in
                switch selected {
                case .events:
                    workspace.aiFocus.focus(.events, in: row.reference)
                    scrollToDeployment(.events, using: proxy, contentReady: contentReady)
                case .relations:
                    workspace.aiFocus.focus(.references, in: row.reference)
                    scrollToDeployment(.relations, using: proxy, contentReady: contentReady)
                case .yaml, .describe, .rollout:
                    workspace.aiFocus.focusOutput(selected, in: row.reference)
                    state.output = selected
                    state.openSections.insert(.raw)
                    scrollToDeployment(.raw, using: proxy, contentReady: contentReady)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    enum DeploymentAnchor: Hashable { case events, revisions, relations, raw }

    @ViewBuilder private func deploymentAttention(showEvents: @escaping () -> Void) -> some View {
        if let health = row.workloadHealth, health.status == .failed || health.status == .attention {
            let reason = health.reason ?? health.status.title
            let tint = health.status.color(palette)
            VStack(alignment: .leading, spacing: 6) {
                Label(reason == "ProgressDeadlineExceeded" ? studioText("发布进度超时") : reason, systemImage: health.status.symbol)
                    .font(.callout.weight(.semibold)).foregroundStyle(tint).textSelection(.enabled).help(reason)
                if let message = health.message, !message.isEmpty {
                    Text(message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { deploymentAttentionActions(showEvents: showEvents) }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { deploymentAttentionActions(showEvents: showEvents) }
                }
                .buttonStyle(.link)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.10), in: .rect(cornerRadius: 8))
            .accessibilityIdentifier("desktopWorkloadCondition")
        }
    }

    @ViewBuilder private func deploymentAttentionActions(showEvents: @escaping () -> Void) -> some View {
        Button(studioText("查看事件"), action: showEvents)
            .accessibilityIdentifier("desktopDeploymentRevealEvents")
        if workspace.showsResource(.replicasets), let revision = row.workloadRevision,
           let replica = activeContent?.relations.workloadChildren.first(where: { $0.workloadRevision == revision }) {
            Button(studioText("检查当前 ReplicaSet")) {
                workspace.inspectRelation(replica.reference, from: row.reference, in: connection)
            }
            .accessibilityIdentifier("desktopDeploymentInspectCurrentReplicaSet")
        }
    }

    private func scrollToDeployment(_ anchor: DeploymentAnchor, using proxy: ScrollViewProxy, contentReady: Bool) {
        pendingDeploymentAnchor = contentReady ? nil : anchor
        proxy.scrollTo(anchor, anchor: .top)
    }

    @ViewBuilder private var deploymentBasics: some View {
        if case .deployment(let rollout) = row.workloadDetails {
            detailSection(studioText("发布配置"), symbol: "slider.horizontal.3") {
                detailCaption(studioText("更新策略"), rollout.strategy ?? "—")
                if let surge = rollout.maxSurge { detailCaption(studioText("最大额外副本"), surge) }
                if workspace.shows(.aiAssistant), let capacity = row.rolloutCapacity {
                    DesktopLocalGuide(label: studioText("预览发布容量"), lines: [
                        studioText("允许不可用 \(capacity.unavailable) 个，额外 \(capacity.extra) 个。策略下限 \(capacity.minimum)，上限 \(capacity.peak)。"),
                        studioText("按期望副本预演，不含正在终止的实例。另行核对配额和节点容量。")
                    ])
                }
                if let unavailable = rollout.maxUnavailable { detailCaption(studioText("最大不可用副本"), unavailable) }
                field(studioText("模板镜像"), nonemptyList(rollout.images) ?? "—")
                if !row.created.isEmpty { detailCaption(studioText("创建时间"), row.created) }
            }
        }
    }

    func workloadSection<SectionContent: View>(_ section: DesktopWorkloadInspectorState.Section,
        title: StudioMessage, symbol: String, @ViewBuilder content: @escaping () -> SectionContent) -> some View {
        DisclosureGroup(isExpanded: workloadDisclosure(section)) {
            VStack(alignment: .leading, spacing: 8, content: content)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 7)
        } label: {
            sectionTitle(studioText(title), symbol: symbol)
        }
    }

    private func workloadDisclosure(_ section: DesktopWorkloadInspectorState.Section) -> Binding<Bool> {
        let state = workloadState
        return Binding(get: { state.openSections.contains(section) }, set: { expanded in
            if row.reference.kind == .cronjobs || row.reference.kind == .jobs {
                switch section {
                case .events: workspace.aiFocus.focus(.events, in: row.reference, expanded: expanded)
                case .history, .relations: workspace.aiFocus.focus(.references, in: row.reference, expanded: expanded)
                case .parameters where row.reference.kind == .cronjobs:
                    workspace.aiFocus.focus(.schedule, in: row.reference, expanded: expanded)
                case .parameters where row.reference.kind == .jobs:
                    workspace.aiFocus.focus(.jobSource, in: row.reference, expanded: expanded)
                case .raw: workspace.aiFocus.focusOutput(expanded ? state.output : nil, in: row.reference)
                default: break
                }
            }
            if expanded { state.openSections.insert(section) } else { state.openSections.remove(section) }
        })
    }

    private var deploymentEvents: some View {
        @Bindable var state = workloadState
        return detailSection(studioText("最近事件"), symbol: "clock.arrow.circlepath") {
            inlineEventTimeline(warningsOnly: $state.warningsOnly, expandedEvents: $state.expandedEvents,
                                showsMessages: true)
        }
        .accessibilityIdentifier("desktopDeploymentEventsSection")
    }

    private var replicaRecentEvents: some View {
        @Bindable var state = workloadState
        let limit = 3
        return workloadPanel {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sectionTitle(studioText("最近事件"), symbol: "clock.arrow.circlepath")
                Spacer(minLength: 0)
                if (activeContent?.events.count ?? 0) > limit {
                    Button(studioText("查看全部事件")) {
                        workspace.inspectorTab = .events
                    }
                    .buttonStyle(.link)
                }
            }
            inlineEventTimeline(warningsOnly: $state.warningsOnly, expandedEvents: $state.expandedEvents,
                                previewLimit: limit)
        }
        .accessibilityIdentifier("desktopReplicaSetRecentEvents")
    }

    private var deploymentRelations: some View {
        detailSection(studioText("关联资源"), symbol: "link") {
            let links = (activeContent?.relations.links ?? DesktopResourceRelations.preview(for: row, relatedRows: []).links)
                .filter { $0.label != "下级资源" }
            if links.isEmpty { emptyInventory("没有关联资源", preview: false) }
            else { relationGroups(links) }
            if isListSelection {
                Button { workspace.openXRay(row) } label: {
                    Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                }
                .accessibilityIdentifier("desktopOpenXRay")
            }
        }
        .accessibilityIdentifier("desktopDeploymentRelationsSection")
    }

    private var deploymentRawOutput: some View {
        let state = workloadState
        return detailSection(studioText("原始输出"), symbol: "doc.text") {
            HStack(spacing: 8) {
                ForEach([DesktopInspectorTab.yaml, .describe, .rollout]) { format in
                    let selected = Binding(get: { state.openSections.contains(.raw) && state.output == format }, set: { enabled in
                        if enabled {
                            state.output = format
                            state.openSections.insert(.raw)
                        } else if state.output == format {
                            state.openSections.remove(.raw)
                        }
                    })
                    Toggle(format == .rollout ? studioText("发布输出") : format.title(), isOn: selected)
                        .toggleStyle(.button).controlSize(.small)
                }
            }
            .accessibilityIdentifier("desktopInspectorOutputFormat")
            if state.openSections.contains(.raw) {
                rawOutput(state.output)
                    .frame(minHeight: 270, alignment: .topLeading)
            }
        }
        .accessibilityIdentifier("desktopDeploymentRawSection")
    }

    func workloadCounts(_ progress: DesktopWorkloadProgress) -> some View {
        var fields: [(String, Int?)] = [
            (studioText("目标副本"), progress.desired),
            (studioText("就绪副本"), progress.ready),
            (studioText("可用副本"), progress.available)
        ]
        if row.reference.kind == .replicasets { fields.insert((studioText("当前副本"), progress.current), at: 1) }
        else { fields.insert((studioText("已更新副本"), progress.updated), at: 1) }
        return metricGrid(fields.map { ($0.0, $0.1?.formatted() ?? "—") })
    }

    @ViewBuilder func workloadOverview(_ details: DesktopWorkloadDetails) -> some View {
        switch details {
        case .replicaSet(let template):
            workloadCallout
            workloadProgressPanel
            workloadPodsSection()
            workloadOverviewLayout {
                replicaController
                workloadPanel {
                    sectionTitle(studioText("Pod 模板"), symbol: "square.on.square")
                    if let images = nonemptyList(template.images) { field(studioText("容器镜像"), images) }
                    if let selector = nonemptyList(template.selectors) { field(studioText("标签选择器"), selector) }
                    if template.images.isEmpty && template.selectors.isEmpty { Text("—").foregroundStyle(.secondary) }
                }
                .accessibilityIdentifier("desktopReplicaSetTemplate")
            }
            replicaRecentEvents
        case .job(let job):
            jobExecutionTime(job)
        case .deployment, .cronJob:
            EmptyView()
        }
    }

    private func workloadOverviewLayout<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let column = GridItem(.flexible(minimum: 0), spacing: 14, alignment: .topLeading)
        return LazyVGrid(columns: Array(repeating: column, count: width >= 700 ? 2 : 1),
                         alignment: .leading, spacing: 12, content: content)
    }

    @ViewBuilder private var workloadCallout: some View {
        if let health = row.workloadHealth, let reason = health.reason,
           health.status == .failed || health.status == .attention {
            let tint = health.status.color(palette)
            workloadPanel {
                Label(reason, systemImage: health.status.symbol)
                    .font(.callout.weight(.semibold)).foregroundStyle(tint).textSelection(.enabled)
                if let message = health.message, !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
                Button(studioText("查看事件")) { workspace.inspectorTab = .events }.buttonStyle(.link).tint(tint)
            }
            .background(tint.opacity(0.10), in: .rect(cornerRadius: 8))
            .accessibilityIdentifier("desktopWorkloadCondition")
        }
    }

    @ViewBuilder private var workloadProgressPanel: some View {
        if let progress = row.workloadProgress {
            workloadPanel {
                sectionTitle(studioText("副本概况"), symbol: "waveform.path")
                let fields: [(String, Int?, Color)] = [
                    (studioText("目标"), progress.desired, palette.ink),
                    (studioText("当前"), progress.current, palette.ink),
                    (studioText("就绪"), progress.ready, palette.ink),
                    (studioText("可用"), progress.available, palette.positive)
                ]
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 6, alignment: .topLeading),
                                          count: width < 325 ? 2 : 4), alignment: .leading, spacing: 8) {
                    ForEach(fields.indices, id: \.self) { index in
                        let (label, value, tint) = fields[index]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(label).font(.caption).foregroundStyle(.secondary)
                            Text(value?.formatted() ?? "—").font(.title2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(tint)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if progress.readinessSegments != nil {
                    DesktopWorkloadReadinessTrack(progress: progress, height: 6)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { readinessLegend }.fixedSize()
                        VStack(alignment: .leading, spacing: 3) { readinessLegend }
                    }
                }
            }
            .accessibilityIdentifier("desktopWorkloadProgress")
        }
    }

    private var readinessLegend: some View {
        Group {
            readinessLegendItem(studioText("可用"), color: palette.positive)
            readinessLegendItem(studioText("已就绪，待可用"), color: palette.reference)
            readinessLegendItem(studioText("距就绪目标"), color: palette.muted.opacity(0.35))
        }
    }

    private func readinessLegendItem(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func workloadPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.36), in: .rect(cornerRadius: 8))
    }

    private var deploymentRevisions: some View {
        detailSection(studioText("管理的 ReplicaSet"), symbol: "point.3.connected.trianglepath.dotted") {
            if let content = activeContent {
                let revisions = DesktopDeploymentRevisions(deployment: row, replicas: content.relations.workloadChildren)
                if let issue = content.error ?? content.relations.issue { errorLabel(issue) }
                if revisions.active.isEmpty && revisions.history.isEmpty && content.error == nil && content.relations.issue == nil {
                    emptyInventory("没有关联资源", preview: content.isPreview).font(.caption)
                }
                ForEach(revisions.active) { replica in workloadRelation(replica, deployment: row) }
                if !revisions.history.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        sectionTitle(studioText("历史修订") + " · " + revisions.history.count.formatted())
                        ForEach(revisions.history) { replica in workloadRelation(replica, deployment: row) }
                    }
                    .accessibilityIdentifier("desktopDeploymentRevisionHistory")
                }
            } else {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .accessibilityIdentifier("desktopDeploymentRevisions")
    }

    var replicaController: some View {
        workloadPanel {
            sectionTitle(studioText("所属 Deployment"), symbol: "point.3.connected.trianglepath.dotted")
            if let controller = row.deploymentController {
                if isListSelection, workspace.hasCheckedReplicaOwnership, workspace.replicaOwnership(of: row) == .unavailable {
                    Text(studioText("上级不可见")).font(.caption).foregroundStyle(.secondary)
                }
                relationRow(controller, color: palette.configuration)
            } else if let controller = row.controllerOwner {
                Text(studioText("其他控制器")).font(.caption).foregroundStyle(.secondary)
                relationRow(controller, color: palette.reference)
            } else {
                Text(studioText(row.hasUnresolvedController ? "其他控制器" : "独立 ReplicaSet"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("desktopReplicaSetController")
    }

    func workloadPodsSection(preview: Bool = true) -> some View {
        let content = activeContent
        let pods = isDeployment ? content?.deploymentPods : content?.relations.workloadChildren
        let issue = content?.error ?? content?.relations.issue ?? content?.deploymentPodsError
        return VStack(alignment: .leading, spacing: 7) {
            if isDeployment { Divider() }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                let title = studioText("关联 Pods")
                sectionTitle(isDeployment && pods != nil ? title + " · " + (pods?.count ?? 0).formatted() : title,
                             symbol: "shippingbox")
                Spacer(minLength: 0)
                if workspace.showsResource(.pods), row.reference.uid?.isEmpty == false {
                    let action = isDeployment ? studioText("在资源列表中打开")
                        : pods.map { studioText("查看全部 \($0.count.formatted()) 个 Pod") } ?? studioText("查看关联 Pods")
                    Button(action) {
                        workspace.showPods(for: row.reference, from: row.reference)
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier(isDeployment ? "desktopDeploymentRelatedPods" : "desktopReplicaSetRelatedPods")
                }
            }
            if let issue { errorLabel(issue) }
            if let workloadLogError { errorLabel(workloadLogError) }
            if let pods {
                if pods.isEmpty && issue == nil { emptyInventory("暂无关联 Pod", preview: content?.isPreview == true).font(.caption) }
                let sorted = DesktopResourceRelations.prioritizedPods(pods)
                let replicas = isDeployment ? content?.relations.workloadChildren ?? [] : []
                let revisions = Dictionary(replicas.compactMap { replica in
                    replica.workloadRevision.map { (replica.reference, $0) }
                }, uniquingKeysWith: { first, _ in first })
                if workspace.shows(.aiAssistant), isDeployment, content?.isPreview == false, issue == nil,
                   !pods.isEmpty {
                    DesktopLocalGuide(label: studioText("对照可见修订"),
                                      lines: revisionSummary(pods, revisions: revisions, events: content?.events ?? []))
                }
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(preview ? Array(sorted.prefix(5)) : sorted) { pod in
                        workloadPodRow(pod, revision: pod.controllerOwner.flatMap { revisions[$0] })
                    }
                }
            } else if issue == nil {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .padding(isDeployment ? 0 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if !isDeployment { RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.36)) }
        }
        .accessibilityIdentifier(isDeployment ? "desktopDeploymentPods" : "desktopReplicaSetPods")
    }

    private func revisionSummary(_ pods: [DesktopResourceRow], revisions: [DesktopResourceReference: Int],
                                 events: [DesktopResourceRow]) -> [String] {
        let counts = Dictionary(grouping: pods) { pod in
            pod.controllerOwner.flatMap { revisions[$0] }.map { "#" + String($0) } ?? "—"
        }
        var lines = counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedDescending }.map { key in
            key + " · " + DesktopResourceRow.stageCounts(counts[key] ?? []).joined(separator: " / ")
        }
        if let first = events.filter({ $0.warning && $0.eventDetail?.involvedUID == row.reference.uid })
            .compactMap({ $0.eventDetail?.firstObserved }).min() {
            lines.append(studioText("首次可见告警 \(first.formatted())"))
        }
        if let reason = row.workloadHealth?.reason { lines.append(reason) }
        lines.append(studioText("按当前可见 Pod 分组。修订差异不能单独证明发布导致故障。"))
        return lines
    }

    private func workloadPodRow(_ pod: DesktopResourceRow, revision: Int?) -> some View {
        let enabled = workspace.showsResource(.pods) && pod.reference.uid?.isEmpty == false
        let logIssue = workspace.sessionLaunchIssue(for: .init(connection: connection, resource: pod.reference),
                                                   requiresWritableContext: false)
        let canOpenLogs = enabled && logIssue == nil
        let status = HStack(spacing: 6) {
            DesktopPodStatusMark(state: .init(pod), detail: pod.presentationStatus.title, showsLabel: true)
            if !pod.ready.isEmpty {
                Text(pod.ready).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
        }
        let title = VStack(alignment: .leading, spacing: 2) {
            Text(pod.name).lineLimit(isDeployment ? nil : 1).truncationMode(.middle).help(pod.name)
                .fixedSize(horizontal: false, vertical: true)
            if isDeployment, let revision {
                Text(studioText("修订 #\(revision)")).font(.caption).foregroundStyle(.secondary)
            }
        }
        let openPod = {
            guard enabled, workspace.connection == connection else { return }
            workspace.showPods(for: row.deploymentController ?? row.reference, selecting: pod.reference, from: row.reference)
        }
        let openLogs = {
            guard canOpenLogs else { return }
            workloadLogError = nil
            workloadLogTarget = pod.reference
        }
        return HStack(spacing: 8) {
            Button(action: openPod) {
                Group {
                    if width >= 520 {
                        HStack(spacing: 8) {
                            title.frame(maxWidth: .infinity, alignment: .leading)
                            status
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) { title; status }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .highPriorityGesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { click in
                switch click {
                case .first where canOpenLogs: openLogs()
                case .first, .second: openPod()
                }
            }, including: enabled ? .all : .none)
            .accessibilityHint(canOpenLogs ? studioText("单击定位 Pod，双击查看日志") : "")
            .accessibilityIdentifier("desktopWorkloadPod-" + pod.id)
            Button(action: openLogs) {
                Label(studioText("查看日志"), systemImage: "doc.text").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(!canOpenLogs)
            .help(logIssue ?? studioText("查看日志"))
            .accessibilityIdentifier("desktopWorkloadPodLogs-" + pod.id)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
    }

    private func workloadRelation(_ target: DesktopResourceRow, deployment: DesktopResourceRow? = nil) -> some View {
        let kind = target.reference.kind
        let tint = kind == .replicasets ? palette.network : palette.reference
        let revision = target.workloadRevision.map { "#" + String($0) }
        let role = deployment.flatMap { DesktopDeploymentRevisions.role(of: target, in: $0) }
        let images: String? = if case .replicaSet(let template) = target.workloadDetails {
            template.images.isEmpty ? nil : template.images.map { PodImageReference($0)?.compactName ?? $0 }.joined(separator: ", ")
        } else { nil }
        let revisionLabel = [role, revision].compactMap { $0 }.joined(separator: " ")
        let scope = kind == .replicasets && deployment != nil ? images : target.namespace
        return relationRow(target.reference, color: tint,
                           subtitle: [revisionLabel, scope ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                           lineLimit: deployment == nil ? 2 : nil) {
            if kind == .replicasets {
                if let progress = target.workloadProgress {
                    Text(progress.readiness).font(.caption.monospacedDigit())
                        .accessibilityLabel(studioText("就绪 / 目标") + " " + progress.readiness)
                }
                DesktopWorkloadStatusMark(status: target.workloadStatus, reason: target.workloadHealth?.reason)
            } else if kind == .pods {
                DesktopPodStatusMark(state: .init(target), detail: target.presentationStatus.title)
            }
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

    @ViewBuilder func workloadFacts(_ title: String, symbol: String, fields: [(String, String?)]) -> some View {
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

    func nonemptyList(_ values: [String]) -> String? {
        values.isEmpty ? nil : values.joined(separator: "\n")
    }
}
