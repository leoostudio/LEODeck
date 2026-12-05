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
    @State private var configurationMode = ConfigurationDataMode.table
    @State private var configurationQuery = ""
    @State private var configurationKey: ConfigurationKey?
    @State private var secretReveal: SecretReveal?
    @State private var secretValue: ConfigurationEntry?
    @State private var secretError: String?
    @State private var warningsOnly = false
    @State private var expandedEvents: Set<DesktopResourceRow.ID> = []
    @State private var podLogSelection = DesktopPodLogSelection()
    @State private var podContainerExpansion: [String: Bool] = [:]
    @State private var showsPodTroubleshooting = false

    private enum OutputMode: Hashable { case structured, raw }

    private struct InspectorSection: Identifiable {
        let tabs: [DesktopInspectorTab]
        let title: String
        let icon: String

        var id: DesktopInspectorTab { tabs[0] }
    }

    private enum ConfigurationDataMode: CaseIterable, Hashable {
        case table, preview

        var title: String { studioText(self == .table ? "键值表" : "逐键预览") }
    }

    private enum ConfigurationValueSummary {
        case text(String), empty, multiline(Int), binary(Int?), hidden

        var title: String {
            switch self {
            case .text(let value): value
            case .empty: studioText("空值")
            case .multiline(let lines): studioText("\(lines.formatted()) 行")
            case .binary(let bytes): bytes.map { "Base64 · " + $0.formatted() + " B" } ?? "Base64"
            case .hidden: studioText("值已隐藏")
            }
        }
    }

    private struct ConfigurationDataRow: Identifiable {
        let id: ConfigurationKey
        let summary: ConfigurationValueSummary
        let entry: ConfigurationEntry?

        init(entry: ConfigurationEntry) {
            self.id = entry.configurationKey
            self.entry = entry
            if entry.format == .base64 {
                summary = .binary(Data(base64Encoded: entry.value)?.count)
            } else if entry.value.isEmpty {
                summary = .empty
            } else {
                let lines = entry.value.lazy.filter(\.isNewline).count + 1
                let prefix = entry.value.prefix(120)
                summary = lines > 1 ? .multiline(lines)
                    : .text(prefix.endIndex == entry.value.endIndex ? String(prefix) : String(prefix) + "…")
            }
        }

        init(secretKey: String) {
            id = .init(section: .data, name: secretKey)
            summary = .hidden
            entry = nil
        }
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
        let inventoryIdentity: UUID
        let configurationVersion: String?
        let overviewWarning: Bool
        let lastCronSchedule: Date?
        let jobVersion: String?
        let usesBatchRuns: Bool
        let refreshSeconds: Int?

        func keepsContent(from previous: Self) -> Bool {
            [.overview, .relations, .events].contains(tab) && tab == previous.tab && resource == previous.resource
                && connection == previous.connection && inventoryIdentity == previous.inventoryIdentity
        }
    }

    private struct Content {
        var request: Request
        var text = ""
        var events: [DesktopResourceRow] = []
        var relations = DesktopResourceRelations()
        var error: String?
        var podMetric: DesktopPodMetric?
        var podDescribe: PodDescribe?
        var rollout: RolloutOutput?
        var endpointReadiness: DesktopResourceRelations.EndpointReadiness?
        var cronJobRunHistory: DesktopResourceRelations.CronJobRunHistory?
        var jobPods: [DesktopResourceRow] = []
        var configurationRows: [ConfigurationDataRow] = []
        var configurationImmutable = false
        var isPreview = false
        var eventsAccess: DesktopInventoryAccess.Stamp?
        var relationsAccess: DesktopInventoryAccess.Stamp?
        var metricsAccess: DesktopInventoryAccess.Stamp?
    }

    @State private var showsWorkloadHistory = false

    private var request: Request {
        Request(tab: tab, resource: row.reference, connection: connection, revision: inspectionRevision ?? workspace.revision,
                inventoryIdentity: workspace.inventoryAccess.identity,
                configurationVersion: tab.configurationVersion(for: row),
                overviewWarning: tab == .overview && row.pod != nil && row.presentationStatus.needsAttention,
                lastCronSchedule: tab == .overview ? row.cronTiming?.lastScheduled : nil,
                jobVersion: tab == .relations && row.jobRun != nil ? row.resourceVersion : nil,
                usesBatchRuns: [.overview, .relations].contains(tab) && isListSelection
                    && workspace.hasBatchRuns(for: row.reference, in: connection),
                refreshSeconds: refreshSeconds)
    }

    private var refreshSeconds: Int? {
        guard workspace.autoRefresh else { return nil }
        if tab == .events { return 10 }
        if tab == .overview && row.reference.kind == .pods && !isListSelection { return workspace.refreshIntervals[.podMetrics] }
        if tab == .relations && DesktopResourceRelations.inventoryScope(for: row.reference) != nil
            || tab == .overview && (row.reference.kind.hasReplicaWorkbench || row.reference.kind == .cronjobs) {
            return workspace.refreshIntervals[.workloadRelations]
        }
        return nil
    }

    private var tab: DesktopInspectorTab {
        let selected = workspace.inspectorTab
        if row.pod == nil && [.containers, .logs].contains(selected) {
            return row.reference.kind.configurationKind == nil ? .overview : .data
        }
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
            if activeContent?.isPreview == true && activeContent?.error != nil {
                Text(studioText("显示上次结果"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
            switch tab {
            case .overview:
                if let pod = row.pod { podOverview(pod) } else { overview }
            case .containers: podContainers
            case .logs: podLogs
            case .events: events
            case .relations:
                if row.reference.kind == .cronjobs { batchRelations }
                else if row.reference.kind == .jobs { batchPods }
                else { relations }
            case .describe, .yaml: formattedOutput
            case .rollout: rolloutPanel
            case .data: configurationData
            case .metadata: configurationMetadata
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(palette.ink)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: request) { [request = request] in
            if !Task.isCancelled, self.request == request, activeContent == nil,
               let preview = cachedContent(for: request) { loaded = preview }
            await CommandHistory.$source.withValue(.inspector) { await load(request) }
            while let seconds = request.refreshSeconds, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard !Task.isCancelled, self.request == request else { return }
                await CommandHistory.$source.withValue(.backgroundRefresh) { await load(request) }
            }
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
        .onChange(of: workspace.configurationEdit?.id) { hideSecretValue() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if secretReveal != nil { hideSecretValue() }
        }
        .onChange(of: workspace.configurationFocus?.id, initial: true) {
            guard isListSelection, let key = workspace.takeConfigurationFocus(for: row.reference, in: connection) else { return }
            selectConfigurationKey(key)
            if !configurationKeyMatches(key, query: configurationQuery.trimmed) { configurationQuery = "" }
        }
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
                configurationQuery = ""
                podLogSelection = .init()
                podContainerExpansion = [:]
                showsPodTroubleshooting = false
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
        let color: Color = switch kind {
        case .deployments, .cronjobs: palette.configuration
        case .replicasets: palette.network
        default: kind.configurationKind != nil ? palette.configuration : palette.reference
        }
        let typeTitle: String = switch kind {
        case .pods: "Pod"
        case .jobs: "Job"
        case .cronjobs: "CronJob"
        case .deployments: "Deployment"
        case .replicasets: "ReplicaSet"
        default: kind.presetKind?.title ?? kind.title
        }
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: kind == .pods ? "shippingbox" : kind == .jobs ? "checklist" : kind == .cronjobs ? "calendar" : kind.symbol)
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
                        Text(typeTitle)
                        Label(scope, systemImage: "square.stack.3d.up")
                        if let revision = row.workloadRevision, kind.hasReplicaWorkbench { Text(studioText("修订 #\(revision)")) }
                        if row.batchStatus != nil { Text(connection.context.name) }
                        if let phase = row.pod?.phase { Text(phase).monospaced().help(studioText("Pod 阶段")) }
                        if row.pod == nil, let node = row.node { Label(node, systemImage: "server.rack") }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(typeTitle)
                        Label(scope, systemImage: "square.stack.3d.up")
                        if let revision = row.workloadRevision, kind.hasReplicaWorkbench { Text(studioText("修订 #\(revision)")) }
                        if row.batchStatus != nil { Text(connection.context.name) }
                        if let phase = row.pod?.phase { Text(phase).monospaced().help(studioText("Pod 阶段")) }
                        if row.pod == nil, let node = row.node { Label(node, systemImage: "server.rack") }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(scope)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                if row.pod != nil {
                    if canOpenLog {
                        Button { inspectLog() } label: { Label(studioText("查看日志"), systemImage: "terminal").labelStyle(.iconOnly) }
                            .help(studioText("查看日志"))
                            .accessibilityLabel(studioText("查看日志"))
                            .accessibilityIdentifier("desktopInspectorOpenLog")
                    }
                }
                locateResourceButton
                if isListSelection { resourceActions }
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder private var locateResourceButton: some View {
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
    }

    private var canOpenLog: Bool { workspace.connection == connection && workspace.canOpenLog(row) }

    private func openLog(container: String? = nil, previous: Bool = false) {
        guard workspace.connection == connection else { return }
        workspace.openLog(row, container: container, previous: previous)
    }

    private func inspectLog(container: String? = nil, previous: Bool = false) {
        guard canOpenLog else { return }
        podLogSelection = .init(container: container, previous: previous)
        workspace.inspectorTab = .logs
    }

    private struct PodLogIdentity: Hashable {
        let connection: DesktopConnection
        let resource: DesktopResourceReference
        let containers: [String]
    }

    @ViewBuilder private var podLogs: some View {
        if canOpenLog, let pod = row.pod, let first = pod.containers.first?.name {
            let containers = pod.containers.map(\.name)
            DesktopPodInspectorLogs(connection: connection, target: row.reference, containers: containers,
                                    preferredContainer: pod.defaultContainer ?? first, selection: $podLogSelection) { container, previous in
                openLog(container: container, previous: previous)
            }
            .id(PodLogIdentity(connection: connection, resource: row.reference, containers: containers))
        } else {
            ContentUnavailableView(studioText("容器日志不可用"), systemImage: "terminal")
        }
    }

    private var resourceTitle: some View {
        Text(row.reference.name)
            .font(.headline).lineLimit(2).truncationMode(.middle)
            .textSelection(.enabled).help(row.reference.name)
            .accessibilityIdentifier("desktopInspectedResource")
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var headerStatus: some View {
        if let pod = row.pod {
            let state = DesktopPodState(row)
            let reason = row.presentationStatus.title
            DesktopPodStatusMark(state: state, detail: reason == pod.phase ? nil : reason, showsLabel: true)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 6).frame(minHeight: 24)
                .background(state.color(palette).opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        } else if row.reference.kind.hasReplicaWorkbench {
            DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason, showsTitle: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        } else if let status = row.batchStatus {
            DesktopBatchStatusGlyph(status: status, showsTitle: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        } else if row.reference.kind == .secrets, !row.status.isEmpty {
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
                Button(studioText("查看日志")) { inspectLog() }
                Button(studioText("查看上次日志")) { inspectLog(previous: true) }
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
        let yaml = InspectorSection(tabs: [.yaml, .describe], title: "YAML", icon: "doc.text")
        let primary: [InspectorSection]
        let extra: [InspectorSection]
        if row.pod != nil {
            primary = [overview, InspectorSection(tabs: [.containers], title: DesktopInspectorTab.containers.title(), icon: "shippingbox"),
                       InspectorSection(tabs: [.logs], title: DesktopInspectorTab.logs.title(), icon: "terminal"), events]
            extra = [related, InspectorSection(tabs: [.yaml, .describe], title: studioText("原始信息"), icon: "doc.text")]
        } else if row.batchStatus != nil {
            let cron = row.reference.kind == .cronjobs
            primary = [overview, InspectorSection(tabs: [.relations], title: studioText(cron ? "执行记录" : "关联 Pods"),
                                                  icon: cron ? "clock.arrow.circlepath" : "shippingbox"),
                       events]
            extra = [yaml]
        } else if configuration {
            primary = [InspectorSection(tabs: [.data], title: studioText(row.reference.kind == .secrets ? "键与值" : "数据"),
                                        icon: row.reference.kind == .secrets ? "key" : "list.bullet.rectangle"),
                       related, InspectorSection(tabs: [.metadata, .yaml], title: studioText("元数据"), icon: "info.circle")]
            extra = [events, InspectorSection(tabs: [.describe], title: DesktopInspectorTab.describe.title(), icon: "doc.text")]
        } else if row.reference.kind.hasReplicaWorkbench {
            let release = InspectorSection(tabs: [.rollout], title: studioText("发布"), icon: "arrow.up.right.circle")
            primary = row.reference.kind == .deployments ? [overview, related, events, release] : [overview, related, events]
            extra = [yaml]
        } else {
            primary = [overview, related, events, raw]
            extra = []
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

    private var usesWorkloadTabs: Bool {
        row.pod != nil || row.reference.kind.hasReplicaWorkbench || row.batchStatus != nil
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
            if usesWorkloadTabs {
                Text(selected?.title ?? studioText("更多"))
                    .fontWeight(selected == nil ? .regular : .semibold)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(selected == nil ? .clear : palette.reference.opacity(0.14), in: .rect(cornerRadius: 5))
                    .foregroundStyle(selected == nil ? palette.ink : palette.reference)
            } else {
                Image(systemName: selected?.icon ?? "ellipsis.circle")
                    .foregroundStyle(selected == nil ? palette.ink : palette.reference)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(selected?.title ?? studioText("更多详情页签"))
        .accessibilityLabel(selected?.title ?? studioText("更多详情页签"))
        .accessibilityIdentifier("desktopInspectorMoreTabs")
    }

    private func tabButton(_ section: InspectorSection) -> some View {
        let selected = section.tabs.contains(tab)
        return Button { selectSection(section) } label: {
            Group {
                if usesWorkloadTabs { Text(section.title) }
                else { Label(section.title, systemImage: section.icon) }
            }
                .fontWeight(selected ? .semibold : .regular)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 5).fill(palette.reference.opacity(0.14))
                    }
                }
                .foregroundStyle(selected ? palette.reference : palette.ink)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopInspectorTab-" + section.id.rawValue)
    }

    private func selectSection(_ section: InspectorSection) {
        if !section.tabs.contains(tab) { workspace.inspectorTab = section.id }
    }

    private var activeContent: Content? {
        let request = self.request
        guard var content = loaded, content.request == request || request.keepsContent(from: content.request) else { return nil }
        let access = workspace.inventoryAccess
        if let stamp = content.eventsAccess, !stamp.isVisible(in: access) {
            content.events = []
            if request.tab == .events {
                content.text = ""
                content.error = access.authenticationIssue ?? studioText("权限不足")
            }
        }
        if let stamp = content.metricsAccess, !stamp.isVisible(in: access) { content.podMetric = nil }
        if let stamp = content.relationsAccess, !stamp.isVisible(in: access) {
            content.relations = content.relations.visible(for: request.resource, stamp: stamp, access: access)
            content.cronJobRunHistory = nil
            content.jobPods = []
            content.endpointReadiness = nil
            if [.cronjobs, .jobs].contains(request.resource.kind) { content.error = studioText("权限不足") }
        }
        return content
    }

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
                if row.jobRun == nil && !row.reference.kind.hasReplicaWorkbench && (row.owner != nil || row.node != nil) {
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

    private func podOverview(_ pod: PodResult) -> some View {
        let applications = pod.applicationContainers
        let owner = DesktopPodGroup.owner(for: row, deployments: workspace.podDeploymentOwners)
        let address = pod.fields.first { $0.name == "Pod IP" }?.value
        let conditions = pod.fields.first { $0.name == studioText("条件") }?.value
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                podSummary
                if request.overviewWarning { podAttention(pod) }
                if !applications.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            sectionTitle(studioText("应用容器"), symbol: "shippingbox")
                            Spacer(minLength: 6)
                            Button(studioText("查看全部容器")) { workspace.inspectorTab = .containers }.buttonStyle(.link)
                        }
                        ForEach(applications) { container in
                            Divider()
                            HStack(spacing: 8) {
                                Image(systemName: "shippingbox").foregroundStyle(palette.muted).accessibilityHidden(true)
                                Text(container.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(container.name)
                                Spacer(minLength: 4)
                                podContainerState(container)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle(studioText("运行位置"), symbol: "point.3.connected.trianglepath.dotted")
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        podFact(studioText("节点")) {
                            if let node = row.node, !node.isEmpty {
                                resourceLinkValue(.init(kind: .nodes, name: node, namespace: "", uid: nil))
                            } else { Text(pod.phase == "Pending" ? studioText("待调度") : "—").foregroundStyle(.secondary) }
                        }
                        podFact("Pod IP") {
                            Text(address ?? (pod.phase == "Pending" ? studioText("待分配") : "—"))
                                .foregroundStyle(address == nil ? Color.secondary : palette.network).textSelection(.enabled)
                        }
                        if let owner, owner != row.owner {
                            podFact(studioText("所属工作负载")) { resourceLinkValue(owner, qualified: true) }
                        }
                        if let direct = row.owner {
                            podFact(studioText("上级控制器")) { resourceLinkValue(direct, qualified: true) }
                        }
                        if let podMetric {
                            podFact(studioText("Pod CPU／内存")) { Text(podMetric.total.title).textSelection(.enabled) }
                        }
                    }
                }
                if let conditions {
                    DisclosureGroup(studioText("Pod 条件")) {
                        Text(conditions).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                }
                metadata("Labels", row.labels)
                metadata("Annotations", row.annotations)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func podFact<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func podContainerState(_ container: PodResult.Container) -> some View {
        let state = DesktopPodState(container: container)
        let status = container.presentationStatus.title
        return HStack(spacing: 7) {
            DesktopPodStatusMark(state: state, detail: status == "Running" && state == .ready ? nil : status, showsLabel: true)
                .font(.caption.weight(.medium))
            if container.restarts > 0 {
                let count = container.restarts.formatted()
                Label(count, systemImage: "arrow.counterclockwise")
                    .font(.caption.monospacedDigit()).foregroundStyle(palette.warning).fixedSize()
                    .accessibilityLabel(studioText("重启 \(count)"))
            }
        }
    }

    private func podAttention(_ pod: PodResult) -> some View {
        let warning = activeContent?.events.first(where: \.warning)
        let container = pod.containers.first { $0.name == pod.health?.blockingContainer }
        let color = palette.color(for: row.presentationStatus.severity)
        return VStack(alignment: .leading, spacing: 6) {
            if let warning {
                Label(warning.name, systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold)).foregroundStyle(color)
            } else {
                DesktopPodStatusMark(state: .init(row), detail: row.presentationStatus.title, showsLabel: true)
            }
            if let container {
                Text(container.name).font(.callout.weight(.medium)).textSelection(.enabled)
                if let termination = container.termination {
                    field(studioText("退出记录"), termination)
                }
            }
            if let message = warning.map({ $0.eventDetail?.message ?? $0.summary }), !message.isEmpty {
                Text(message).font(.callout).textSelection(.enabled)
            }
            if let observed = warning?.eventDetail?.lastObserved {
                Text(observed, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            if !showsPodTroubleshooting {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { podAttentionActions(container) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { podAttentionActions(container) }
                }
            }
            if let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: warning) {
                DisclosureGroup(isExpanded: $showsPodTroubleshooting) {
                    podTroubleshooting(guide)
                        .padding(.top, 8)
                } label: {
                    Text(studioText("查看排查步骤")).font(.callout.weight(.semibold))
                }
                .accessibilityIdentifier("desktopPodTroubleshootingToggle")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("desktopPodRecentWarning")
    }

    @ViewBuilder private func podAttentionActions(_ container: PodResult.Container?) -> some View {
        if canOpenLog, let container, container.restarts > 0 {
            Button(studioText("查看上次日志")) { inspectLog(container: container.name, previous: true) }.buttonStyle(.link)
        }
        Button(studioText("查看事件")) { workspace.inspectorTab = .events }.buttonStyle(.link)
    }

    private func podTroubleshooting(_ guide: DesktopPodTroubleshooting) -> some View {
        let instructions = guide.instructions
        return VStack(alignment: .leading, spacing: 12) {
            troubleshootingStep("这意味着什么", instructions.meaning)
            VStack(alignment: .leading, spacing: 4) {
                troubleshootingStep("先查哪里", instructions.firstCheck)
                switch guide.check {
                case .previousLog(let container) where canOpenLog:
                    Button(studioText("查看上次日志")) { inspectLog(container: container, previous: true) }
                case .containers(let container):
                    Button(studioText("查看容器详情")) {
                        podContainerExpansion[container] = true
                        workspace.inspectorTab = .containers
                    }
                default:
                    Button(studioText("查看事件")) { workspace.inspectorTab = .events }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                troubleshootingStep("怎么确认恢复", instructions.recovery)
                Button(studioText("刷新 Pod 状态"), action: workspace.refresh)
            }
        }
        .buttonStyle(.link)
        .accessibilityIdentifier("desktopPodTroubleshootingSteps")
    }

    private func troubleshootingStep(_ title: StudioMessage, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText(title)).font(.callout.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var podContainers: some View {
        if let pod = row.pod, !pod.containers.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(pod.containers) { container in
                        DisclosureGroup(isExpanded: Binding(get: {
                            podContainerExpansion[container.id] ?? (container.presentationStatus.severity == .failure)
                        }, set: { podContainerExpansion[container.id] = $0 })) {
                            containerOverview(container).padding(.top, 6)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "shippingbox").foregroundStyle(palette.muted).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(container.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(container.name)
                                    Text(container.role).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                podContainerState(container)
                            }
                        }
                        .padding(.vertical, 5)
                        if container.id != pod.containers.last?.id { Divider() }
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("desktopPodContainers")
        } else {
            ContentUnavailableView(studioText("暂无容器"), systemImage: "shippingbox")
        }
    }

    private func cronJobOverview(_ timing: DesktopCronJobTiming) -> some View {
        let cadence = timing.refreshInterval
        let now = Date.now.timeIntervalSince1970
        let tick = Date(timeIntervalSince1970: floor(now / cadence) * cadence)
        let format = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, timeZone: timing.timeZone ?? .gmt)
            .timeZone(.specificName(.short))
        let history = cronHistory
        return VStack(alignment: .leading, spacing: 14) {
            TimelineView(.periodic(from: tick, by: cadence)) { _ in
                let next = timing.nextScheduled(after: .now)
                VStack(alignment: .leading, spacing: 4) {
                    Label(studioText("下次预计调度"), systemImage: "clock")
                        .font(.caption.weight(.semibold)).foregroundStyle(palette.configuration)
                    Text(next?.formatted(format) ?? studioText(timing.suspended ? "调度已暂停" : "无法计算下次执行时间"))
                        .font(.title3.weight(.semibold)).monospacedDigit()
                        .accessibilityIdentifier("desktopCronJobNextSchedule")
                    if let timeZone = timing.timeZoneName {
                        Text(timeZone).font(.caption).foregroundStyle(.secondary)
                    } else if next != nil && timing.estimatesInUTC {
                        Text(studioText("未设置调度时区，按 UTC 估算。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(palette.configuration.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            }
            if isListSelection {
                Button { workspace.presentResourceMutation(.triggerCronJob, for: row) } label: {
                    Label(studioText("立即执行…"), systemImage: ResourceMutation.triggerCronJob.icon)
                        .foregroundStyle(palette.filledText)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.reference)
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("desktopCronJobRunNow")
            }
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(studioText("调度计划"), symbol: "calendar")
                if !timing.expression.isEmpty { field(studioText("调度表达式"), timing.expression).monospaced() }
                if case .cronJob(let schedule) = row.workloadDetails {
                    field(studioText("运行中 Job"), (schedule.active ?? 0).formatted()).monospacedDigit()
                    field(studioText("并发策略"), schedule.concurrencyPolicy ?? "Allow")
                    field(studioText("历史保留"), studioText("成功 \(schedule.successfulHistoryLimit.formatted()) 条 · 失败 \(schedule.failedHistoryLimit.formatted()) 条"))
                    if let successful = schedule.lastSuccessful {
                        field(studioText("最近一次成功"), successful.formatted(format)).monospacedDigit()
                    }
                }
                if let started = history?.lastStarted {
                    field(studioText("最近一次 Job 启动"), started.formatted(format)).monospacedDigit()
                        .accessibilityIdentifier("desktopCronJobLastStart")
                }
                field(studioText("最近一次调度"), timing.lastScheduled?.formatted(format) ?? studioText("暂无调度记录"))
                    .monospacedDigit().accessibilityIdentifier("desktopCronJobLastSchedule")
                if let manual = history?.lastManuallyTriggered {
                    field(studioText("最近一次手动触发"), manual.formatted(format)).monospacedDigit()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    sectionTitle(studioText("最近执行"), symbol: "clock.arrow.circlepath")
                    Spacer()
                    Button(studioText("查看记录")) { workspace.inspectorTab = .relations }.buttonStyle(.link)
                }
                cronRuns(history, limit: 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cachedCronRuns: [DesktopResourceRow]? {
        isListSelection ? workspace.batchRuns(for: row.reference, in: connection) : nil
    }

    private var cronHistory: DesktopResourceRelations.CronJobRunHistory? {
        cachedCronRuns.map { .init(runs: $0) } ?? activeContent?.cronJobRunHistory
    }

    private var batchRelations: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(studioText("当前保留的记录"), symbol: "clock.arrow.circlepath")
                cronRuns(cronHistory)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopBatchRunHistory")
    }

    @ViewBuilder private func cronRuns(_ history: DesktopResourceRelations.CronJobRunHistory?, limit: Int = .max) -> some View {
        if let history {
            if history.runs.isEmpty { Text(studioText("暂无保留的执行记录")).foregroundStyle(.secondary) }
            ForEach(history.runs.prefix(limit)) { run in
                let timestamp = run.jobRun?.started ?? DesktopCronJobTiming.timestamp(run.created)
                let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale,
                                              timeZone: row.cronTiming?.timeZone ?? .current)
                Button {
                    workspace.inspectBatchRelation(run.reference, from: row.reference, in: connection)
                } label: {
                    HStack(spacing: 8) {
                        if let status = run.batchStatus { DesktopBatchStatusGlyph(status: status) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(run.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text([run.jobSource, timestamp?.formatted(format)].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 3)
                        if let job = run.jobRun, let duration = jobDuration(job) {
                            Text(duration).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(run.name)
                .accessibilityIdentifier("desktopBatchRun-" + run.id)
            }
        } else if let issue = activeContent?.error {
            errorLabel(issue)
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        }
    }

    @ViewBuilder private func emptyInventory(_ title: StudioMessage, preview: Bool) -> some View {
        if preview { ProgressView(studioText("正在读取…")).controlSize(.small) }
        else { Text(studioText(title)).foregroundStyle(.secondary) }
    }

    private var batchPods: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(studioText("关联 Pods"), symbol: "shippingbox")
                if let content = activeContent {
                    if let issue = content.error { errorLabel(issue) }
                    else if content.jobPods.isEmpty { emptyInventory("暂无关联 Pod", preview: content.isPreview) }
                    ForEach(content.jobPods) { pod in
                        Button { workspace.inspectRelation(pod.reference, from: row.reference, in: connection) } label: {
                            HStack(spacing: 8) {
                                Text(pod.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                StudioStatusLabel(pod.presentationStatus)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.reference)
                            }
                            .padding(8).background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(pod.name)
                        .accessibilityIdentifier("desktopBatchPod-" + pod.id)
                    }
                } else {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopBatchPods")
    }

    @ViewBuilder private var overviewSummary: some View {
        if !row.status.isEmpty || !row.summary.isEmpty
            || row.reference.kind == .namespaces || row.reference.kind == .deployments {
            VStack(alignment: .leading, spacing: 8) {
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

    private var podSummary: some View {
        VStack(spacing: 7) {
            Divider()
            HStack(alignment: .top, spacing: 10) {
                podMetricValue(studioText("容器就绪")) {
                    Text(row.ready.isEmpty || DesktopPodState(row) == .completed ? "—" : row.ready)
                }
                podMetricValue(studioText("重启次数")) {
                    Text(row.restarts.formatted()).foregroundStyle(row.restarts > 0 ? palette.warning : palette.ink)
                }
                podMetricValue(studioText("存续时间")) {
                    if let created = DesktopCronJobTiming.timestamp(row.created) {
                        Text(created, format: .relative(presentation: .numeric, unitsStyle: .abbreviated).locale(locale))
                            .help(created.formatted())
                    } else { Text("—") }
                }
            }
            Divider()
        }
    }

    private func podMetricValue<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.headline.monospacedDigit()).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            workloadCallout
            workloadOverviewLayout {
                workloadProgressPanel
                VStack(alignment: .leading, spacing: 12) {
                    deploymentRevisions
                    workloadFacts(studioText("发布配置"), symbol: "slider.horizontal.3", fields: [
                        (studioText("更新策略"), rollout.strategy),
                        (studioText("最大额外副本"), rollout.maxSurge),
                        (studioText("最大不可用副本"), rollout.maxUnavailable),
                        (studioText("容器镜像"), nonemptyList(rollout.images))
                    ])
                    if isListSelection, row.reference.uid != nil {
                        Button(studioText("查看关联 Pods")) { workspace.showPods(for: row.reference) }.buttonStyle(.link)
                    }
                }
            }
        case .replicaSet(let template):
            workloadCallout
            workloadOverviewLayout {
                workloadProgressPanel
                VStack(alignment: .leading, spacing: 12) {
                    replicaController
                    replicaPods(preview: true)
                    workloadFacts(studioText("Pod 模板"), symbol: "square.on.square", fields: [
                        (studioText("标签选择器"), nonemptyList(template.selectors)),
                        (studioText("容器镜像"), nonemptyList(template.images))
                    ])
                }
            }
        case .job(let job):
            batchJobOverview(job)
        case .cronJob:
            EmptyView()
        }
    }

    private func workloadOverviewLayout<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let layout = width >= 700 ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        return layout(content)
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
            let deployment = row.reference.kind == .deployments
            workloadPanel {
                sectionTitle(studioText(deployment ? "发布进度" : "副本概况"), symbol: "waveform.path")
                if deployment, let current = progress.current {
                    Text(studioText("当前 \(current.formatted()) 个副本")).font(.caption).foregroundStyle(.secondary)
                }
                let fields: [(String, Int?, Color)] = [
                    (studioText("目标"), progress.desired, palette.ink),
                    (studioText(deployment ? "已更新" : "当前"), deployment ? progress.updated : progress.current,
                     deployment ? palette.configuration : palette.ink),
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
        workloadPanel {
            sectionTitle(studioText("管理的 ReplicaSet"), symbol: "point.3.connected.trianglepath.dotted")
            if let content = activeContent {
                let revisions = DesktopDeploymentRevisions(deployment: row, replicas: content.relations.workloadChildren)
                if let issue = content.error ?? content.relations.issue { errorLabel(issue) }
                if revisions.active.isEmpty && revisions.history.isEmpty && content.error == nil && content.relations.issue == nil {
                    emptyInventory("没有关联资源", preview: content.isPreview).font(.caption)
                }
                ForEach(revisions.active) { replica in workloadRelation(replica, deployment: row) }
                if !revisions.history.isEmpty {
                    DisclosureGroup(isExpanded: $showsWorkloadHistory) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(revisions.history) { replica in workloadRelation(replica, deployment: row) }
                        }.padding(.top, 5)
                    } label: {
                        Text(studioText("历史修订") + " · " + revisions.history.count.formatted()).font(.callout)
                    }
                    .accessibilityIdentifier("desktopDeploymentRevisionHistory")
                }
            } else {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .accessibilityIdentifier("desktopDeploymentRevisions")
    }

    private var replicaController: some View {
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
    }

    private func replicaPods(preview: Bool) -> some View {
        workloadPanel {
            sectionTitle(studioText("关联 Pods"), symbol: "shippingbox")
            if let content = activeContent {
                let pods = content.relations.workloadChildren
                if let issue = content.error ?? content.relations.issue { errorLabel(issue) }
                else if pods.isEmpty { emptyInventory("没有关联资源", preview: content.isPreview).font(.caption) }
                ForEach(preview ? Array(pods.prefix(2)) : pods) { pod in workloadRelation(pod) }
                if preview && pods.count > 2 {
                    Button(studioText("查看全部 \(pods.count.formatted()) 个 Pod")) { workspace.inspectorTab = .relations }
                        .buttonStyle(.link)
                }
            } else {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .accessibilityIdentifier("desktopReplicaSetPods")
    }

    private func workloadRelation(_ target: DesktopResourceRow, deployment: DesktopResourceRow? = nil) -> some View {
        let kind = target.reference.kind
        let tint = kind == .replicasets ? palette.network : palette.reference
        let revision = target.workloadRevision.map { "#" + String($0) }
        let role = deployment.flatMap { DesktopDeploymentRevisions.role(of: target, in: $0) }
        return relationRow(target.reference, color: tint, subtitle: [role, revision, target.namespace].compactMap { $0 }.joined(separator: " · ")) {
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

    private func jobDuration(_ job: DesktopWorkloadDetails.JobRun) -> String? {
        guard let start = job.started, let finish = job.finished, finish >= start else { return nil }
        return Duration.seconds(finish.timeIntervalSince(start))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }

    private func batchJobOverview(_ job: DesktopWorkloadDetails.JobRun) -> some View {
        let format = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale).timeZone(.specificName(.short))
        return VStack(alignment: .leading, spacing: 14) {
            if row.batchStatus == .failed || job.failureReason != nil || job.failureMessage != nil {
                let tint = row.batchStatus == .failed ? palette.critical : palette.warning
                VStack(alignment: .leading, spacing: 5) {
                    Label(job.failureReason ?? studioText(row.batchStatus == .failed ? "Job 失败" : "收尾中"), systemImage: "exclamationmark.octagon")
                        .font(.callout.weight(.semibold)).foregroundStyle(tint)
                    if let message = job.failureMessage, !message.isEmpty {
                        Text(message).font(.callout).textSelection(.enabled)
                    }
                    Button(studioText("查看事件")) { workspace.inspectorTab = .events }.buttonStyle(.link)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 7))
                .accessibilityIdentifier("desktopBatchJobFailure")
            }
            VStack(alignment: .leading, spacing: 7) {
                sectionTitle(studioText("执行结果"), symbol: "checklist")
                HStack(alignment: .top, spacing: 6) {
                    jobMetric("完成数", value: job.completion, status: .succeeded)
                    jobMetric("运行中 Pod", value: (job.active ?? 0).formatted(), status: .running)
                    jobMetric("失败 Pod", value: (job.failed ?? 0).formatted(), status: .failed)
                }
            }
            workloadFacts(studioText("执行时间"), symbol: "clock", fields: [
                (studioText("开始时间"), job.started?.formatted(format) ?? studioText("尚未启动")),
                (studioText("完成时间"), job.finished?.formatted(format) ?? "—"),
                (studioText("持续时间"), jobDuration(job) ?? "—")
            ])
            VStack(alignment: .leading, spacing: 7) {
                sectionTitle(studioText("来源及配置"), symbol: "point.3.connected.trianglepath.dotted")
                field(studioText("来源"), row.jobSource)
                if let owner = row.owner {
                    resourceLink(studioText(owner.kind == .cronjobs ? "上级 CronJob" : "上级资源"), target: owner)
                }
                if let images = nonemptyList(job.images) { field(studioText("容器镜像"), images) }
            }
        }
    }

    private func jobMetric(_ label: String, value: String, status: DesktopBatchStatus) -> some View {
        let tint = status == .failed ? palette.warning : status.color(palette)
        return VStack(alignment: .leading, spacing: 4) {
            Label(StudioTranslations.lookup(label), systemImage: status == .failed ? "exclamationmark.triangle" : status.symbol)
                .font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(7)
        .background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 7))
        .accessibilityElement(children: .combine)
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
        if !row.created.isEmpty || row.reference.kind == .nodes {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(studioText("基本信息"))
                let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .topLeading),
                                    count: width >= 400 ? 2 : 1)
                LazyVGrid(columns: columns,
                          alignment: .leading, spacing: 8) {
                    if !row.created.isEmpty { field(studioText("创建时间"), row.created) }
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
            resourceLinkValue(target)
        }
    }

    @ViewBuilder private func resourceLinkValue(_ target: DesktopResourceReference, qualified: Bool = false) -> some View {
        let label = qualified ? target.kind.rawValue + "/" + target.name : target.name
        let name = Text(label).lineLimit(2).truncationMode(.middle)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).help(label)
        if workspace.showsResource(target.kind) {
            Button {
                if row.reference.kind == .jobs && target.kind == .cronjobs {
                    workspace.inspectBatchRelation(target, from: row.reference, in: connection)
                } else {
                    workspace.inspectRelation(target, from: row.reference, in: connection)
                }
            } label: { name }
                .buttonStyle(.link)
                .tint(target.kind.group == .network ? palette.network : palette.reference)
        } else {
            name.textSelection(.enabled)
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
            field(studioText("配置镜像"), container.image, color: palette.configuration)
            containerImageID(container.imageID)
            field(studioText("重启次数"), container.restarts.formatted())
            if let termination = container.termination { field(studioText("退出记录"), termination) }
            if let usage { Text(usage.title).monospacedDigit() }
            if let resources = row.containerResources[container.name] {
                containerBudget(studioText("资源请求"), budget: resources.requests, usage: usage)
                containerBudget(studioText("资源限制"), budget: resources.limits, usage: usage)
            }
            if canOpenLog { containerActions(container) }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func containerImageID(_ imageID: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText("实际镜像 ID")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            if let imageID {
                HStack(spacing: 6) {
                    Text(verbatim: imageID).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(imageID)
                    Button { copy(imageID) } label: { Image(systemName: "document.on.document") }
                        .buttonStyle(.borderless)
                        .help(studioText("复制 imageID"))
                        .accessibilityLabel(studioText("复制 imageID"))
                        .accessibilityIdentifier("desktopPodContainerCopyImageID")
                }
            } else {
                Text(studioText("运行时尚未报告")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func containerActions(_ container: PodResult.Container) -> some View {
        HStack(spacing: 10) {
            Button(studioText("查看日志")) { inspectLog(container: container.name) }
                .buttonStyle(.link)
            if container.restarts > 0 {
                Button(studioText("上次日志")) { inspectLog(container: container.name, previous: true) }
                    .buttonStyle(.link)
            }
            if isListSelection && !workspace.readOnly {
                Menu {
                    ForEach(DesktopContainerOperation.allCases, id: \.self) { operation in
                        Button(operation.title) { workspace.presentContainer(operation, for: row, container: container.name) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .help(studioText("容器操作"))
                .accessibilityLabel(studioText("容器操作") + " · " + container.name)
            }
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
                if row.reference.kind == .deployments { deploymentRevisions }
                if row.reference.kind == .replicasets {
                    replicaController
                    replicaPods(preview: false)
                }
                if let content = activeContent {
                    if !row.reference.kind.hasReplicaWorkbench, let issue = content.relations.issue ?? content.error { errorLabel(issue) }
                    if let subjects = row.access?.subjects {
                        subjectLinks(subjects)
                    }
                    if content.relations.links.isEmpty && content.relations.issue == nil && content.error == nil
                        && (row.access?.principals.isEmpty ?? true) && !row.reference.kind.hasReplicaWorkbench {
                        emptyInventory("没有关联资源", preview: content.isPreview)
                    }
                    let links = content.relations.links.filter { link in
                        if row.reference.kind == .replicasets { return link.label != "上级资源" && link.label != "下级资源" }
                        if row.reference.kind == .deployments { return link.label != "下级资源" }
                        return true
                    }
                    let groups = Dictionary(grouping: links, by: \.label)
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
                } else if !row.reference.kind.hasReplicaWorkbench {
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

    private func relationRow(_ target: DesktopResourceReference, color: Color) -> some View {
        relationRow(target, color: color, subtitle: [target.kind.title, target.namespace].filter { !$0.isEmpty }.joined(separator: " · ")) {
            EmptyView()
        }
    }

    @ViewBuilder private func relationRow<Trailing: View>(_ target: DesktopResourceReference, color: Color, subtitle: String,
                                                          @ViewBuilder trailing: () -> Trailing) -> some View {
        let linksEnabled = workspace.showsResource(target.kind)
        let details = HStack(alignment: .center, spacing: 8) {
            Image(systemName: target.kind.symbol).foregroundStyle(color).frame(width: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).font(.callout.weight(.medium))
                    .lineLimit(2).truncationMode(.middle).help(target.name)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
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
                }
                if content.events.isEmpty && content.error == nil {
                    emptyInventory("没有相关事件", preview: content.isPreview)
                } else if !content.events.isEmpty {
                    Toggle(studioText("仅 Warning"), isOn: $warningsOnly)
                        .toggleStyle(.button).controlSize(.small)
                        .accessibilityIdentifier("desktopEventWarningsOnly")
                    if visibleEvents.isEmpty && content.error == nil {
                        emptyInventory("没有 Warning 事件", preview: content.isPreview)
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
            if let error = content.error {
                ScrollView { errorLabel(error).padding(12) }
            } else if content.configurationRows.isEmpty {
                VStack(spacing: 8) {
                    ContentUnavailableView(studioText("没有数据键。"), systemImage: isSecret ? "key" : "doc")
                    configurationAddButton
                }
                .padding(12)
            } else {
                let query = configurationQuery.trimmed
                let rows = content.configurationRows.filter { configurationKeyMatches($0.id, query: query) }
                let groups = Set(content.configurationRows.map { $0.id.section }).count > 1
                VStack(alignment: .leading, spacing: 8) {
                    configurationDataControls(total: content.configurationRows.count, matches: rows.count, filtering: !query.isEmpty)
                    if rows.isEmpty {
                        ContentUnavailableView(studioText("没有匹配的键名"), systemImage: "magnifyingglass")
                    } else if configurationMode == .table {
                        configurationTable(rows, groups: groups)
                    } else if let current = rows.first(where: { $0.id == configurationKey }) ?? rows.first {
                        configurationSplitView(rows, selected: current, isSecret: isSecret)
                    }
                }
                .padding(12)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
    }

    private func configurationDataControls(total: Int, matches: Int, filtering: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Picker(studioText("数据视图"), selection: Binding(get: { configurationMode }, set: { mode in
                    if configurationMode != mode { hideSecretValue() }
                    configurationMode = mode
                })) {
                    ForEach(ConfigurationDataMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityIdentifier("desktopConfigurationDataMode")

                configurationAddButton
            }
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(studioText("按键名筛选"), text: Binding(get: { configurationQuery }, set: updateConfigurationQuery))
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("desktopConfigurationKeyFilter")
                    if !configurationQuery.isEmpty {
                        Button { updateConfigurationQuery("") } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(studioText("清除筛选"))
                            .accessibilityLabel(studioText("清除筛选"))
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(palette.well, in: .rect(cornerRadius: 6))
                Text(filtering ? studioText("匹配 \(matches.formatted())/\(total.formatted())") : studioText("\(total.formatted()) 个键"))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder private var configurationAddButton: some View {
        if isListSelection {
            Button {
                hideSecretValue()
                workspace.presentConfiguration(row, action: .addKey)
            } label: {
                Label(studioText("添加键"), systemImage: "plus")
            }
            .disabled(workspace.readOnly || row.reference.uid == nil || activeContent?.configurationImmutable == true)
            .accessibilityIdentifier("desktopConfigurationAddKey")
        }
    }

    private var configurationKeyColumnWidth: CGFloat { max(0, (width - 68) * 0.49) }

    private func configurationTable(_ rows: [ConfigurationDataRow], groups: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(studioText("键名")).frame(width: configurationKeyColumnWidth, alignment: .leading)
                Text(studioText("值")).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(palette.well, in: .rect(cornerRadius: 5))
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if groups {
                            ForEach(ConfigurationSection.allCases, id: \.self) { section in
                                let entries = rows.filter { $0.id.section == section }
                                if !entries.isEmpty {
                                    Text(section.rawValue).font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8).padding(.vertical, 5)
                                        .accessibilityAddTraits(.isHeader)
                                    ForEach(entries) { configurationTableRow($0) }
                                }
                            }
                        } else {
                            ForEach(rows) { configurationTableRow($0) }
                        }
                    }
                }
                .onAppear {
                    if let configurationKey { scroll.scrollTo(configurationKey, anchor: .center) }
                }
            }
        }
        .accessibilityIdentifier("desktopConfigurationKeyValueTable")
    }

    private func configurationTableRow(_ item: ConfigurationDataRow) -> some View {
        let opened = item.id == configurationKey
        let (symbol, color, format): (String, Color, String) = switch item.summary {
        case .hidden: ("lock.fill", palette.configuration, "")
        case .binary: ("01.square", palette.reference, "")
        default: ("text.alignleft", palette.network, studioText("文本"))
        }
        return VStack(spacing: 0) {
            Button {
                selectConfigurationKey(opened ? nil : item.id)
            } label: {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: symbol).foregroundStyle(color).frame(width: 14)
                        Text(item.id.name)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .frame(width: configurationKeyColumnWidth, alignment: .leading)
                    configurationSummary(item.summary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: opened ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
                .background(opened ? palette.reference.opacity(0.13) : .clear, in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.id.name)
            .accessibilityLabel(item.id.name)
            .accessibilityValue([format, item.summary.title].filter { !$0.isEmpty }.joined(separator: " · "))
            .accessibilityHint(studioText(opened ? "折叠键值" : "展开键值"))
            .accessibilityAddTraits(opened ? .isSelected : [])
            .accessibilityIdentifier("desktopConfigurationKeyRow")
            if opened {
                configurationValue(item, inline: true)
                    .padding(8)
                    .background(palette.well.opacity(0.5), in: .rect(cornerRadius: 6))
                    .padding(.vertical, 4)
            }
            Divider()
        }
        .id(item.id)
    }

    private func configurationSummary(_ summary: ConfigurationValueSummary) -> some View {
        let isText: Bool = if case .text = summary { true } else { false }
        return Text(verbatim: summary.title)
            .font(.system(size: 12, design: isText ? .monospaced : .default))
            .foregroundStyle(isText ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .lineLimit(1)
    }

    private func configurationSplitView(_ rows: [ConfigurationDataRow], selected: ConfigurationDataRow, isSecret: Bool) -> some View {
        Group {
            if width >= 530 {
                HStack(alignment: .top, spacing: 12) {
                    configurationKeyList(rows, selected: selected.id, isSecret: isSecret)
                        .frame(width: min(200, width * 0.30))
                    Divider()
                    configurationValue(selected)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(studioText("键名"), selection: Binding(get: { selected.id }, set: { selectConfigurationKey($0) })) {
                        ForEach(rows) { item in Text(item.id.name).lineLimit(1).tag(item.id) }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("desktopConfigurationKey")
                    configurationValue(selected)
                }
            }
        }
    }

    private func configurationKeyList(_ rows: [ConfigurationDataRow], selected: ConfigurationKey, isSecret: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(studioText("键名"), symbol: isSecret ? "key" : "list.bullet")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(rows) { item in
                        let key = item.id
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

    private func configurationKeyMatches(_ key: ConfigurationKey, query: String) -> Bool {
        query.isEmpty || key.name.localizedCaseInsensitiveContains(query)
    }

    private func updateConfigurationQuery(_ query: String) {
        hideSecretValue()
        configurationQuery = query
        if let configurationKey, !configurationKeyMatches(configurationKey, query: query.trimmed) {
            self.configurationKey = nil
        }
    }

    private func selectConfigurationKey(_ key: ConfigurationKey?) {
        hideSecretValue()
        configurationKey = key
    }

    @ViewBuilder private func configurationValue(_ item: ConfigurationDataRow, inline: Bool = false) -> some View {
        if let entry = item.entry {
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle(entry.key, symbol: "doc.text")
                HStack {
                    Button(studioText("复制")) { copy(entry.value) }
                    configurationKeyEditButton(item.id)
                    Spacer(minLength: 0)
                    Text(configurationFormat(entry)).font(.caption).foregroundStyle(.secondary)
                }
                .controlSize(.small)
                configurationPreview(entry)
                    .frame(height: inline && !entry.value.isEmpty ? configurationInlineHeight(item.summary) : nil)
            }
        } else {
            secretValuePanel(item.id, inline: inline)
        }
    }

    private func configurationInlineHeight(_ summary: ConfigurationValueSummary) -> CGFloat {
        switch summary {
        case .multiline: 150
        case .binary: 105
        default: 50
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

    private func secretValuePanel(_ key: ConfigurationKey, inline: Bool) -> some View {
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
                configurationKeyEditButton(key)
            }
            .controlSize(.small)
            if revealing, let secretValue {
                if secretValue.format == .base64 { Text("Base64").font(.caption).foregroundStyle(.secondary) }
                configurationPreview(secretValue)
                    .frame(height: inline && !secretValue.value.isEmpty ? 116 : nil)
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
            Button(studioText("编辑配置…")) {
                hideSecretValue()
                workspace.presentConfiguration(row, startsInYAML: startsInYAML)
            }
            .disabled(workspace.readOnly || row.reference.uid == nil)
            .accessibilityIdentifier("desktopInspectorEditConfiguration")
        }
    }

    @ViewBuilder private func configurationKeyEditButton(_ key: ConfigurationKey) -> some View {
        if isListSelection {
            Button(studioText(row.reference.kind == .secrets ? "替换值…" : "编辑此键…")) {
                hideSecretValue()
                workspace.presentConfiguration(row, action: .changeKey(key))
            }
            .disabled(workspace.readOnly || row.reference.uid == nil || activeContent?.configurationImmutable == true)
            .accessibilityIdentifier("desktopConfigurationEditKey")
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

    private func field(_ title: String, _ value: String, color: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).font(.callout).foregroundStyle(color ?? palette.ink).textSelection(.enabled)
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

    private func content(for request: Request) -> Content {
        let target = request.resource
        let namespace = target.namespace.isEmpty ? DesktopNamespace.all : .named(target.namespace)
        let access = workspace.inventoryAccess
        var content = Content(request: request)
        if request.tab == .events || request.overviewWarning { content.eventsAccess = access.stamp(for: .list(.events, namespace: namespace)) }
        if request.tab == .overview && target.kind == .pods && !isListSelection {
            content.metricsAccess = access.stamp(for: .init(resource: .podMetrics, namespace: namespace))
        }
        if request.tab == .relations || request.tab == .overview && (target.kind.hasReplicaWorkbench || [.cronjobs, .services].contains(target.kind)),
           let scope = DesktopResourceRelations.inventoryScope(for: target) {
            content.relationsAccess = access.stamp(for: scope)
        }
        return content
    }

    private func cachedContent(for request: Request) -> Content? {
        let target = request.resource
        let namespace = target.namespace.isEmpty ? DesktopNamespace.all : .named(target.namespace)
        func cached(_ kind: DesktopResourceKind) -> [DesktopResourceRow]? {
            workspace.cachedResources(kind, in: request.connection, namespace: namespace)?.value
        }
        var preview = content(for: request)
        preview.isPreview = true
        var hasPreview = false
        if request.tab == .events || request.overviewWarning, let uid = target.uid, let events = cached(.events) {
            let matches = events.filter { $0.eventDetail?.target?.uid == uid }
            preview.events = matches.sorted {
                ($0.eventDetail?.lastObserved ?? .distantPast, $0.created) > ($1.eventDetail?.lastObserved ?? .distantPast, $1.created)
            }
            hasPreview = !matches.isEmpty
        }
        if request.tab == .overview && target.kind == .pods && !isListSelection,
           let metric = workspace.cachedPodMetrics(in: request.connection, namespace: namespace)?.value[target.namespace + "/" + target.name],
           metric.applies(to: row) {
            preview.podMetric = metric
            hasPreview = true
        }
        if let scope = preview.relationsAccess?.scope, case .list(let kind) = scope.resource,
           let inventory = workspace.cachedResources(kind, in: request.connection, namespace: scope.namespace)?.value {
            switch target.kind {
            case .cronjobs:
                preview.cronJobRunHistory = .init(runs: DesktopResourceRelations.owned(by: target, among: inventory))
            case .jobs:
                preview.jobPods = DesktopResourceRelations.owned(by: target, among: inventory).sorted { $0.name < $1.name }
            default:
                preview.relations = DesktopResourceRelations.preview(for: row, relatedRows: inventory)
            }
            hasPreview = hasPreview || !preview.relations.links.isEmpty || !preview.relations.workloadChildren.isEmpty
                || !(preview.cronJobRunHistory?.runs.isEmpty ?? true) || !preview.jobPods.isEmpty
        }
        return hasPreview ? preview : nil
    }

    private func load(_ request: Request) async {
        let resource = request.resource
        let workspace = self.workspace
        let accessScope = DesktopInventoryAccess.Scope.list(resource.kind,
            namespace: resource.namespace.isEmpty ? .all : .named(resource.namespace))
        let accessTicket = workspace.inventoryAccess.ticket(for: accessScope)
        let inventory: DesktopResourceRelations.Inventory = { kind, namespace in
            try await workspace.sharedResources(kind, in: request.connection, namespace: namespace, revision: request.revision).value
        }
        let namespace = resource.namespace.isEmpty ? [] : DesktopNamespace.named(resource.namespace).listArguments
        let resourceName = resource.kind.group == .access && !resource.kind.apiGroup.isEmpty
            ? resource.kind.rawValue + "." + resource.kind.apiGroup : resource.kind.rawValue
        let argument = resourceName + "/" + resource.name
        var value = content(for: request)
        let previous = activeContent
        do {
            switch request.tab {
            case .overview:
                if request.overviewWarning {
                    do {
                        value.events = try await workspace.readInspectionEvents(for: resource, in: request.connection, revision: request.revision).rows
                    } catch is CancellationError {
                        return
                    } catch {
                        if (error as? DesktopReadError)?.isAccessDenied != true,
                           previous?.eventsAccess?.isVisible(in: workspace.inventoryAccess) == true {
                            value.events = previous?.events ?? []
                        }
                    }
                }
                if resource.kind == .pods, !isListSelection {
                    let metrics = try await workspace.sharedPodMetrics(in: request.connection, namespace: .named(resource.namespace),
                                                                       revision: request.revision).value
                    value.podMetric = metrics[resource.namespace + "/" + resource.name].flatMap { $0.applies(to: row) ? $0 : nil }
                } else if resource.kind == .nodes {
                    value.text = try await DesktopResourceReader.text(
                        ["top", "node", resource.name, "--no-headers"], in: request.connection, namespace: namespace
                    ).split(whereSeparator: \.isWhitespace).dropFirst().joined(separator: " · ")
                } else if resource.kind == .services {
                    value.endpointReadiness = try await DesktopResourceRelations.readEndpointReadiness(for: resource, in: request.connection)
                    guard !Task.isCancelled, self.request == request else { return }
                    if let stamp = value.relationsAccess {
                        workspace.confirmInventoryAccess(stamp.scope, ticket: stamp.ticket, in: request.connection)
                    }
                } else if resource.kind == .cronjobs {
                    if !request.usesBatchRuns {
                        value.cronJobRunHistory = try await DesktopResourceRelations.cronJobRunHistory(for: resource, in: request.connection,
                                                                                                       inventory: inventory)
                    }
                } else if resource.kind.hasReplicaWorkbench {
                    value.relations.workloadChildren = try await DesktopResourceRelations.workloadChildren(of: resource, in: request.connection,
                                                                                                            inventory: inventory)
                }
            case .relations:
                if resource.kind == .cronjobs {
                    if !request.usesBatchRuns {
                        value.cronJobRunHistory = try await DesktopResourceRelations.cronJobRunHistory(for: resource, in: request.connection,
                                                                                                       inventory: inventory)
                    }
                } else if resource.kind == .jobs {
                    value.jobPods = try await DesktopResourceRelations.jobPods(for: resource, in: request.connection, inventory: inventory)
                } else {
                    value.relations = try await DesktopResourceRelations.load(for: row, in: request.connection, inventory: inventory)
                    guard !Task.isCancelled, self.request == request else { return }
                    if let stamp = value.relationsAccess {
                        switch value.relations.inventoryFailure {
                        case .denied(let error):
                            workspace.recordInventoryError(error, scope: stamp.scope, ticket: stamp.ticket, in: request.connection)
                        case .transient:
                            if let previous, previous.relationsAccess?.isVisible(in: workspace.inventoryAccess) == true {
                                value.relations = value.relations.retainingInventory(from: previous.relations, for: resource)
                            }
                        case nil:
                            if [.services, .nodes].contains(resource.kind) {
                                workspace.confirmInventoryAccess(stamp.scope, ticket: stamp.ticket, in: request.connection)
                            }
                        }
                    }
                }
            case .events:
                let events = try await workspace.readInspectionEvents(for: resource, in: request.connection, revision: request.revision)
                value.events = events.rows
                value.text = events.raw
            case .yaml:
                if resource.kind == .secrets { value.text = row.redactedSecretYAML }
                else if resource.kind == .pods {
                    value.text = try await DesktopResourceReader.podYAML(resource, in: request.connection)
                }
                else {
                    value.text = try await DesktopResourceReader.text(
                        ["get", argument, "-o", "yaml"], in: request.connection, namespace: namespace
                    )
                }
            case .data:
                if resource.kind == .secrets {
                    let keys = try await DesktopResourceReader.secretKeys(for: resource, in: request.connection)
                    value.configurationRows = keys.map(ConfigurationDataRow.init(secretKey:))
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
                    value.configurationRows = document.entries.map(ConfigurationDataRow.init(entry:))
                    value.configurationImmutable = document.immutable == true
                }
            case .metadata, .containers, .logs:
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
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            if request.tab == .overview, resource.kind == .services, let stamp = value.relationsAccess {
                workspace.recordInventoryError(error, scope: stamp.scope, ticket: stamp.ticket, in: request.connection)
            } else {
                workspace.recordInventoryError(error, scope: accessScope, ticket: accessTicket, in: request.connection, includeForbidden: false)
            }
            if (error as? DesktopReadError)?.isAccessDenied != true,
               var retained = previous ?? cachedContent(for: request), request.keepsContent(from: retained.request) {
                retained.request = request
                retained.isPreview = true
                value = retained
            }
            value.error = error.localizedDescription
        }
        if !Task.isCancelled, self.request == request { loaded = value }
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
