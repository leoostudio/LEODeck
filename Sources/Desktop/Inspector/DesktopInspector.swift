import AppKit
import SwiftUI

/// Use the inspector's color scheme for both the label and the surface.
/// The AppKit bezel can otherwise follow the system appearance independently.
struct InspectorActionStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let emphasized = enabled && configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(enabled ? palette.reference : palette.muted)
            .padding(.horizontal, 9)
            .frame(minHeight: 26)
            .background(emphasized ? palette.reference.opacity(0.18) : palette.well, in: shape)
            .overlay {
                shape.strokeBorder(contrast == .increased ? palette.muted : palette.border)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
    }
}

struct DesktopInspector: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let row: DesktopResourceRow
    let connection: DesktopConnection
    let width: CGFloat
    var isListSelection = true
    var inspectionRevision: Int? = nil
    var showsHeader = true

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) var locale
    @State private var loaded: Content?
    @State private var expanded = false
    @State var wrapsText = true
    @State private var outputMode = OutputMode.structured
    @State var configuration = ConfigurationPresentation()
    @GestureState var configurationKeyResizeOffset: CGFloat = 0
    @FocusState var inlineConfigurationFocused: Bool
    @State var warningsOnly = false
    @State var expandedEvents: Set<DesktopResourceRow.ID> = []
    @State var podDetail = PodPresentation()
    @State var pendingDeploymentAnchor: DeploymentAnchor?
    @State var batchArchiveRun: UUID?
    @State var workloadLogTarget: DesktopResourceReference?
    @State var workloadLogError: String?
    @State var ingressDetail = IngressPresentation()

    private enum OutputMode: Hashable { case structured, raw }

    private struct InspectorSection: Identifiable {
        let tabs: [DesktopInspectorTab]
        let title: String
        let icon: String

        var id: DesktopInspectorTab { tabs[0] }
    }

    struct Request: Equatable {
        let tab: DesktopInspectorTab
        let resource: DesktopResourceReference
        let connection: DesktopConnection
        let revision: Int
        let inventoryIdentity: UUID
        let configurationVersion: String?
        let overviewWarning: Bool
        let inlineEvents: Bool
        let podRelations: Bool
        let podController: DesktopResourceReference?
        let jobPods: Bool
        let lastCronSchedule: Date?
        let jobVersion: String?
        let usesBatchRuns: Bool
        let refreshSeconds: Int?
        let pvcVolumeName: String?
        let pvcNeedsInventory: Bool
        let serviceUsesEndpoints: Bool

        func keepsContent(from previous: Self) -> Bool {
            [.overview, .relations, .events].contains(tab) && tab == previous.tab && resource == previous.resource
                && connection == previous.connection && inventoryIdentity == previous.inventoryIdentity
                && podController == previous.podController
                && pvcVolumeName == previous.pvcVolumeName && pvcNeedsInventory == previous.pvcNeedsInventory
                && serviceUsesEndpoints == previous.serviceUsesEndpoints
        }
    }

    struct Content {
        var request: Request
        var text = ""
        var events: [DesktopResourceRow] = []
        var relations = DesktopResourceRelations()
        var error: String?
        var podMetric: DesktopPodMetric?
        var podDeployment: DesktopResourceReference?
        var inlineEventsError: String?
        var podRelationsError: String?
        var jobPodsError: String?
        var serviceEndpoints: [DesktopResourceRelations.ServiceEndpoint]?
        var serviceEndpointsError: String?
        var cronJobRunHistory: DesktopResourceRelations.CronJobRunHistory?
        var jobPods: [DesktopResourceRow] = []
        var configurationRows: [ConfigurationDataRow] = []
        var configurationImmutable = false
        var isPreview = false
        var eventsAccess: DesktopInventoryAccess.Stamp?
        var relationsAccess: DesktopInventoryAccess.Stamp?
        var deploymentPodsAccess: DesktopInventoryAccess.Stamp?
        var deploymentPods: [DesktopResourceRow]?
        var deploymentPodsError: String?
        var metricsAccess: DesktopInventoryAccess.Stamp?
        var pvcReclaimPolicy: String?
        var pvcInspection: DesktopWorkspace.PVCInspection?
    }

    var isDeployment: Bool { row.reference.kind == .deployments }
    var isBatchWorkload: Bool { row.reference.kind == .cronjobs || row.reference.kind == .jobs }
    var workloadState: DesktopWorkloadInspectorState { workspace.workloadInspector(for: row.reference) }
    private var showsBatchEvents: Bool { isBatchWorkload && workloadState.openSections.contains(.events) }
    private var showsJobPods: Bool { row.reference.kind == .jobs && workloadState.openSections.contains(.relations) }
    private var usesBatchRunInventory: Bool {
        isListSelection && workspace.usesBatchRunInventory(for: row.reference, in: connection)
            && (!workspace.namespace.isAggregate || workspace.batchJobHistoryIssue == nil)
    }

    var request: Request {
        Request(tab: tab, resource: row.reference, connection: connection, revision: inspectionRevision ?? workspace.revision,
                inventoryIdentity: workspace.inventoryAccess.identity,
                configurationVersion: tab.configurationVersion(for: row),
                overviewWarning: row.pod != nil && row.presentationStatus.needsAttention,
                inlineEvents: tab == .overview && row.reference.kind.hasReplicaWorkbench || showsBatchEvents
                    || row.pod != nil && (podDetail.showsEvents || row.presentationStatus.needsAttention),
                podRelations: row.pod != nil && podDetail.showsRelations,
                podController: row.pod == nil ? nil : row.controllerOwner,
                jobPods: showsJobPods,
                lastCronSchedule: tab == .overview ? row.cronTiming?.lastScheduled : nil,
                jobVersion: showsJobPods ? row.resourceVersion : nil,
                usesBatchRuns: usesBatchRunInventory,
                refreshSeconds: refreshSeconds,
                pvcVolumeName: row.status == "Bound" ? row.pvc?.volumeName : nil,
                pvcNeedsInventory: tab == .overview && row.reference.kind == .persistentvolumeclaims && !isListSelection,
                serviceUsesEndpoints: tab == .overview && row.reference.kind == .services && row.service?.kind != .externalName)
    }

    private var refreshSeconds: Int? {
        guard workspace.autoRefresh else { return nil }
        if tab == .events || showsBatchEvents { return 10 }
        if tab == .overview && row.reference.kind == .pods {
            let metrics = isListSelection ? nil : workspace.refreshIntervals[.podMetrics]
            let relations = podDetail.showsRelations ? workspace.refreshIntervals[.workloadRelations] : nil
            let events: Int? = podDetail.showsEvents ? 10 : nil
            return [metrics, relations, events].compactMap { $0 }.min()
        }
        if tab == .overview && row.reference.kind == .services && row.service?.kind != .externalName {
            return workspace.refreshIntervals[.workloadRelations]
        }
        if tab == .overview && row.reference.kind == .persistentvolumeclaims && !isListSelection { return 30 }
        if tab == .relations && DesktopResourceRelations.inventoryScope(for: row.reference) != nil
            || tab == .overview && (row.reference.kind.hasReplicaWorkbench || row.reference.kind == .cronjobs || showsJobPods) {
            return workspace.refreshIntervals[.workloadRelations]
        }
        return nil
    }

    var tab: DesktopInspectorTab {
        let selected = workspace.inspectorTab
        if row.pod != nil || isDeployment || isBatchWorkload { return .overview }
        if selected == .ingressSettings, row.reference.kind == .ingresses { return selected }
        if row.reference.kind.configurationKind != nil {
            return [.overview, .ingressSettings].contains(selected) ? .data : selected
        }
        return [.data, .metadata, .rollout, .ingressSettings].contains(selected) ? .overview : selected
    }
    var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    var isSecret: Bool { row.reference.kind == .secrets }
    var configurationAppearance: DesktopConfigurationAppearance {
        .init(palette: palette,
              namespace: workbench.preferences.namespaceAppearance(for: row.namespace, in: connection.environmentScope),
              isSecret: isSecret)
    }
    var canEditConfiguration: Bool {
        isListSelection && !workbench.isReadOnly(connection) && activeContent?.configurationImmutable != true
            && workspace.canEditSelectedConfiguration(row.reference, in: connection, namespace: workspace.namespace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                VStack(alignment: .leading, spacing: 10) {
                    if let pod = row.pod { podHeader(pod) }
                    else if isDeployment { deploymentHeader }
                    else if isBatchWorkload { batchHeader }
                    else if row.reference.kind == .ingresses { ingressHeader; tabBar }
                    else if row.reference.kind == .services { serviceHeader; tabBar }
                    else if row.reference.kind == .persistentvolumeclaims { pvcHeader; tabBar }
                    else if row.reference.kind.configurationKind != nil { configurationHeader; tabBar }
                    else { header; tabBar }
                }
                .padding(12)
                .background {
                    if row.reference.kind.configurationKind != nil { configurationAppearance.headerFill }
                }
                Divider()
            }
            if let content = activeContent, content.isPreview {
                let pending = content.error == nil && content.inlineEventsError == nil && content.relations.issue == nil
                Text(pending ? studioText("显示上次结果") + " · " + studioText("正在读取…") : studioText("显示上次结果"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
            switch tab {
            case .overview, .rollout:
                if let pod = row.pod { podOverview(pod) }
                else if isDeployment { deploymentOverview }
                else if isBatchWorkload {
                    if let id = batchArchiveRun {
                        DesktopBatchArchiveDetail(archive: workbench.batchLogArchive, runID: id,
                                                  back: { batchArchiveRun = nil }).id(id)
                    } else { batchOverview }
                }
                else if row.reference.kind == .ingresses { ingressOverview }
                else if row.reference.kind == .services { serviceOverview }
                else if row.reference.kind == .persistentvolumeclaims {
                    let content = activeContent
                    DesktopPVCInspectorOverview(entry: workspace.pvcEntry(for: row, inspection: content?.pvcInspection),
                                                reclaimPolicy: content?.pvcReclaimPolicy) {
                        workspace.inspectRelation($0, from: row.reference, in: connection)
                    }
                }
                else { overview }
            case .events: events
            case .relations: relations
            case .describe, .yaml: formattedOutput
            case .data: configurationData
            case .metadata: configurationMetadata
            case .ingressSettings: ingressSettingsPage
            case .versions, .schema: EmptyView()
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(palette.ink)
        .background(Color(nsColor: .windowBackgroundColor))
        #if DESKTOP_GUI_REGRESSION
        .background {
            if matchesLoadedRequest, let content = activeContent, !content.isPreview,
               content.error == nil, content.inlineEventsError == nil, content.serviceEndpointsError == nil {
                DesktopGUIRegression.probe(.inspectorLoaded, message: row.reference.uid)
            }
        }
        #endif
        .onChange(of: row.reference) { batchArchiveRun = nil }
        .onChange(of: workspace.aiFocus.eventJump) { _, jump in
            if jump?.source == row.reference { outputMode = .structured }
        }
        .onChange(of: pageDetailFacts, initial: true) { _, facts in
            if workspace.inspectedResource == row.reference { workspace.aiFocus.detail = facts }
        }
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
        .task(id: configuration.reveal) {
            if let reveal = configuration.reveal { await loadSecretValue(reveal) }
        }
        .task(id: workloadLogTarget) {
            guard let target = workloadLogTarget else { return }
            do { try await workspace.openWorkloadPodLog(target, from: row.reference, in: connection) }
            catch is CancellationError {}
            catch {
                if !Task.isCancelled, workloadLogTarget == target { workloadLogError = error.localizedDescription }
            }
            if !Task.isCancelled, workloadLogTarget == target { workloadLogTarget = nil }
        }
        .onDisappear {
            hideSecretValue()
            configuration.draft = nil
        }
        .onChange(of: workspace.panes.showingInspector) { _, showing in
            if !showing { hideSecretValue() }
        }
        .onChange(of: workspace.panes.sessionPaneExpanded) { _, expanded in
            if expanded { hideSecretValue() }
        }
        .onChange(of: workspace.revision) { hideSecretValue() }
        .onChange(of: workspace.dialogs.configurationEdit?.id) { hideSecretValue() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if configuration.reveal != nil { hideSecretValue() }
        }
        .onChange(of: workspace.dialogs.configurationFocus?.id, initial: true) {
            guard isListSelection, let key = workspace.takeConfigurationFocus(for: row.reference, in: connection) else { return }
            configuration.savedKey = key
            selectConfigurationKey(key)
            if !configurationKeyMatches(key, query: configuration.query.trimmed) { configuration.query = "" }
        }
        .onChange(of: request) { previous, current in
            hideSecretValue()
            if previous.tab != current.tab || previous.resource != current.resource || previous.connection != current.connection {
                outputMode = .structured
                expanded = false
                configuration.draft = nil
                configuration.document = nil
            }
            if previous.resource != current.resource || previous.connection != current.connection {
                warningsOnly = false
                expandedEvents = []
                configuration.key = nil
                configuration.savedKey = nil
                configuration.query = ""
                ingressDetail = IngressPresentation()
                podDetail.containers = [:]
                podDetail.troubleshooting = false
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
        .sheet(item: $configuration.document) { document in
            DesktopConfigurationValueSheet(model: workbench, edit: document.edit, entry: document.entry,
                isCurrent: {
                    configuration.document?.id == document.id && isCurrentConfigurationEdit(document.edit)
                },
                onClose: { configuration.document = nil },
                onSaved: { reference, key in
                    guard configuration.document?.id == document.id, isCurrentConfigurationEdit(document.edit) else { return }
                    configuration.document = nil
                    workspace.configurationDidSave(reference, in: connection, key: key)
                })
                .environment(\.desktopGuidanceEnabled, workspace.shows(.aiAssistant))
        }
    }

    func workloadHeading<Actions: View>(symbol: String, tint: Color, scope: String,
                                        @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium)).foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                resourceTitle
                Text(scope).font(.callout).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle).help(scope)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            locateResourceButton
            actions()
        }
    }

    private var header: some View {
        let kind = row.reference.kind
        let color = kind == .replicasets ? palette.network : palette.reference
        let typeTitle = kind == .replicasets ? "ReplicaSet" : kind.presetKind?.title ?? kind.title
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
                    HStack(spacing: 8) { scopeLabels(typeTitle, scope: scope) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) { scopeLabels(typeTitle, scope: scope) }
                }
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(scope)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                locateResourceButton
                if isListSelection { resourceActions }
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder private func scopeLabels(_ typeTitle: String, scope: String) -> some View {
        Text(typeTitle)
        Label(scope, systemImage: "square.stack.3d.up")
        if let revision = row.workloadRevision, row.reference.kind.hasReplicaWorkbench { Text(studioText("修订 #\(revision)")) }
        if row.batchStatus != nil { Text(connection.context.name) }
        if let node = row.node { Label(node, systemImage: "server.rack") }
    }

    @ViewBuilder var locateResourceButton: some View {
        if workspace.canLocateFoundResource(row, in: connection) {
            Button { workspace.locateFoundResource(row, in: connection) } label: {
                if width >= 600 { Label(studioText("在资源列表中打开"), systemImage: "list.bullet.rectangle") }
                else { Label(studioText("在资源列表中打开"), systemImage: "list.bullet.rectangle").labelStyle(.iconOnly) }
            }
            .controlSize(.small)
            .buttonStyle(InspectorActionStyle())
            .help(studioText("在资源列表中打开"))
            .accessibilityLabel(studioText("在资源列表中打开"))
            .accessibilityIdentifier("desktopInspectorLocateFoundResource")
        }
    }

    var resourceTitle: some View {
        Text(row.reference.name)
            .font(.headline).lineLimit(2).truncationMode(.middle)
            .textSelection(.enabled).help(row.reference.name)
            .accessibilityIdentifier("desktopInspectedResource")
            .accessibilityAddTraits(.isHeader)
    }

    private var pvcHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(studioText("PVC 检查器"), systemImage: "internaldrive")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                locateResourceButton
                if isListSelection { resourceActions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { resourceTitle; headerStatus }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { resourceTitle; headerStatus }
            }
            let scope = [row.namespace, row.pvc?.storageClass].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            Text(scope).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(scope)
        }
    }

    @ViewBuilder var headerStatus: some View {
        if row.reference.kind.hasReplicaWorkbench {
            DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason, showsTitle: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        } else if let status = row.batchStatus {
            DesktopBatchStatusGlyph(status: status, showsTitle: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        } else if row.reference.kind == .secrets, !row.status.isEmpty {
            Text(row.status).font(.caption).foregroundStyle(palette.configuration)
                .lineLimit(1).truncationMode(.middle).help(row.status)
        } else if row.reference.kind.configurationKind == nil && !row.status.isEmpty {
            StudioStatusLabel(row.presentationStatus)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        }
    }

    var resourceActions: some View {
        Menu {
            Button(studioText("复制资源名称")) { copy(row.reference.name) }
            if isListSelection && workspace.shows(.tools) {
                Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
            }
            if workspace.shows(.rbac) {
                Button(studioText("检查权限")) { workspace.openRBACSubjects(checkResource: row.reference) }
            }
            if !row.namespace.isEmpty { Button(studioText("复制命名空间")) { copy(row.namespace) } }
            if isListSelection {
                if isDeployment && workspace.readOnly { Text(studioText("此 Context 已启用只读模式。")) }
                DesktopResourceActions(workspace: workspace, row: row)
            }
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
        if configuration {
            primary = [InspectorSection(tabs: [.data], title: studioText(row.reference.kind == .secrets ? "键与值" : "数据"),
                                        icon: row.reference.kind == .secrets ? "key" : "list.bullet.rectangle"),
                       related, InspectorSection(tabs: [.metadata, .yaml], title: studioText("元数据"), icon: "info.circle")]
            extra = [events, InspectorSection(tabs: [.describe], title: DesktopInspectorTab.describe.title(), icon: "doc.text")]
        } else if row.reference.kind == .ingresses {
            primary = [InspectorSection(tabs: [.overview], title: studioText("路由规则"), icon: "arrow.triangle.branch"),
                       InspectorSection(tabs: [.ingressSettings], title: studioText("设置"), icon: "slider.horizontal.3"), yaml]
            extra = [events, related]
        } else if row.reference.kind == .services || row.reference.kind == .persistentvolumeclaims {
            primary = [overview, events, yaml]
            extra = [related]
        } else if row.reference.kind == .replicasets {
            primary = [overview, related, events]
            extra = [yaml]
        } else {
            primary = [overview, related, events, raw]
            extra = []
        }
        let available = primary + extra
        return ViewThatFits(in: .horizontal) {
            tabRow(available, count: primary.count).fixedSize(horizontal: true, vertical: false)
            if primary.count > 3 {
                tabRow(available, count: 3).fixedSize(horizontal: true, vertical: false)
            }
            tabRow(available, count: 2)
            tabRow(available, count: 1)
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("资源详情"))
    }

    private func tabRow(_ sections: [InspectorSection], count: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(sections.prefix(count), content: tabButton)
            if sections.count > count { tabMenu(Array(sections.dropFirst(count))) }
        }
    }

    private var usesWorkloadTabs: Bool {
        row.reference.kind.hasReplicaWorkbench
    }

    private func tabMenu(_ sections: [InspectorSection]) -> some View {
        let selected = sections.first { $0.tabs.contains(tab) }
        let color = isSecret ? palette.configuration : palette.reference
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
                    .background(selected == nil ? .clear : color.opacity(0.14), in: .rect(cornerRadius: 5))
                    .foregroundStyle(selected == nil ? palette.ink : color)
            } else {
                Image(systemName: selected?.icon ?? "ellipsis.circle")
                    .foregroundStyle(selected == nil ? palette.ink : color)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(selected?.title ?? studioText("更多详情页签"))
        .accessibilityLabel(selected?.title ?? studioText("更多详情页签"))
        .accessibilityAddTraits(selected != nil ? .isSelected : [])
        .accessibilityIdentifier("desktopInspectorMoreTabs")
    }

    private func tabButton(_ section: InspectorSection) -> some View {
        let selected = section.tabs.contains(tab)
        let color = isSecret ? palette.configuration : palette.reference
        return Button { selectSection(section) } label: {
            Group {
                if usesWorkloadTabs { Text(section.title) }
                else { Label(section.title, systemImage: section.icon) }
            }
                .fontWeight(selected ? .semibold : .regular)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.14))
                    }
                }
                .foregroundStyle(selected ? color : palette.ink)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopInspectorTab-" + section.id.rawValue)
    }

    private func selectSection(_ section: InspectorSection) {
        workspace.aiFocus.log = nil
        if !section.tabs.contains(tab) { workspace.inspectorTab = section.id }
    }

    var matchesLoadedRequest: Bool { loaded?.request == request }

    var activeContent: Content? {
        let request = self.request
        guard var content = loaded, content.request == request || request.keepsContent(from: content.request) else { return nil }
        let access = workspace.inventoryAccess
        if let stamp = content.eventsAccess, !stamp.isVisible(in: access) {
            content.events = []
            content.inlineEventsError = access.authenticationIssue ?? studioText("权限不足")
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
            if request.jobPods { content.jobPodsError = studioText("权限不足") }
            content.serviceEndpoints = nil
            if request.tab == .overview, request.resource.kind == .services {
                content.serviceEndpointsError = access.authenticationIssue ?? studioText("无权读取 EndpointSlice")
            }
            if request.podRelations { content.podRelationsError = studioText("权限不足") }
            if [.cronjobs, .jobs].contains(request.resource.kind) { content.error = studioText("权限不足") }
        }
        if let stamp = content.deploymentPodsAccess,
           !stamp.isVisible(in: access) || content.relationsAccess?.isVisible(in: access) != true {
            content.deploymentPods = nil
            content.deploymentPodsError = access.authenticationIssue ?? studioText("权限不足")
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
            textPanel
        }
    }

    func formatPicker(tabs: [DesktopInspectorTab], selection: Binding<DesktopInspectorTab>? = nil,
                              identifier: String) -> some View {
        Picker(studioText("输出格式"), selection: selection ?? $workspace.inspectorTab) {
            ForEach(tabs) { item in Text(item == .rollout ? studioText("发布输出") : item.title()).tag(item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, selection == nil ? 12 : 0)
        .padding(.top, selection == nil ? 10 : 0)
        .accessibilityIdentifier(identifier)
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let details = row.workloadDetails {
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
            .background { replicaScrollTracker }
        }
    }

    @ViewBuilder func emptyInventory(_ title: StudioMessage, preview: Bool) -> some View {
        if preview { ProgressView(studioText("正在读取…")).controlSize(.small) }
        else { Text(studioText(title)).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var overviewSummary: some View {
        if !row.status.isEmpty || !row.summary.isEmpty || row.reference.kind == .namespaces {
            VStack(alignment: .leading, spacing: 8) {
                if let progress = row.workloadProgress {
                    workloadCounts(progress)
                } else if !row.summary.isEmpty, row.reference.kind != .events {
                    field(studioText("摘要"), row.summary)
                }
                if row.reference.kind == .namespaces {
                    let name = row.reference.name
                    let canSelect = workspace.canSelectNamespace(name)
                    Button(studioText("使用此命名空间")) {
                        guard workspace.setNamespace(.named(name)) else { return }
                        workspace.setKind(.pods)
                    }
                    .buttonStyle(.link)
                    .disabled(!canSelect)
                    .help(canSelect ? "" : studioText("此命名空间不在当前 Context 的配置中。"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        }
    }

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

    func resourceLink(_ title: String, target: DesktopResourceReference) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            resourceLinkValue(target)
        }
    }

    @ViewBuilder func resourceLinkValue(_ target: DesktopResourceReference, qualified: Bool = false) -> some View {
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

    func detailSection<Section: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Section) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            sectionTitle(title, symbol: symbol)
            content()
        }
    }

    func detailCaption(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func sectionTitle(_ title: String, symbol: String? = nil) -> some View {
        Group {
            if let symbol { Label(title, systemImage: symbol) }
            else { Text(title) }
        }
        .font(.subheadline.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var textPanel: some View {
        if let content = activeContent {
            if let error = content.error {
                ScrollView { errorLabel(error).padding(12) }
            } else if content.text.allSatisfy(\.isWhitespace) {
                ContentUnavailableView(studioText("暂无输出"), systemImage: "doc")
            } else {
                VStack(spacing: 4) {
                    if tab == .yaml && row.reference.kind.configurationKind != nil {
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

    func structuredPanel<StructuredContent: View>(raw: String, identifier: String,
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

    @ViewBuilder private var textControls: some View {
        Button(studioText("展开")) { expanded = true }
        Spacer(minLength: 0)
        Toggle(studioText("自动换行"), isOn: $wrapsText).toggleStyle(.button)
    }

    @ViewBuilder private func inspectorText(_ text: String) -> some View {
        Group {
            if workspace.shows(.aiAssistant), row.reference.kind.configurationKind == nil {
                DesktopInspectorDocument(text: text, format: tab, wraps: wrapsText, source: row.reference)
                    .id(row.reference)
            } else if tab == .yaml {
                YAMLDocumentView(text: text, wraps: wrapsText)
            } else {
                ConsoleTextView(text: text, search: "", wraps: wrapsText)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder func subjectLinks(_ subjects: [DesktopRBACSubject]) -> some View {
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

    func metadata(_ title: String, _ values: [String: String]) -> some View {
        DisclosureGroup {
            if workspace.shows(.aiAssistant), row.reference.kind.configurationKind == nil {
                DesktopLocalGuide(label: studioText("定位字段来源"), lines: [
                    row.reference.kind.title + " · " + row.name,
                    title == "Labels" ? studioText("标签可能影响选择器、服务匹配或调度。先核对哪些对象引用了这个键。")
                        : studioText("注解由具体控制器解释。核对写入方和相关事件，字段值留在本机。")
                ])
            }
            metadataFields(nil, values, category: title).padding(.top, 6)
        } label: {
            Label(title + " (" + values.count.formatted() + ")", systemImage: title == "Labels" ? "tag" : "note.text")
                .font(.subheadline.weight(.medium))
        }
        .disabled(values.isEmpty)
    }

    @ViewBuilder func metadataFields(_ title: String?, _ values: [String: String], category: String? = nil) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let title { sectionTitle(title) }
                ForEach(values.keys.sorted(), id: \.self) { key in
                    let value = values[key] ?? ""
                    HStack(alignment: .top, spacing: 6) {
                        field(key, value)
                            .contextMenu { Button(studioText("复制")) { copy(key + "=" + value) } }
                        if workspace.shows(.aiAssistant), row.reference.kind.configurationKind == nil,
                           let source = category ?? title, source == "Labels" || source == "Annotations" {
                            let item = DesktopAIFocus.Section.metadataField(key: key, label: source == "Labels")
                            let current = workspace.aiFocus.section?.source == row.reference && workspace.aiFocus.section?.value == item
                            Spacer(minLength: 0)
                            Button {
                                workspace.aiFocus.focus(item, in: row.reference, expanded: !current)
                                if !current && !workspace.isAssistantVisible { workspace.openGlobalAI() }
                            } label: {
                                Image(systemName: current ? "xmark.circle.fill" : "scope").frame(width: 22, height: 22)
                            }
                            .buttonStyle(.borderless)
                            .help(current ? studioText("关闭") : studioText("定位字段来源"))
                            .accessibilityLabel((current ? studioText("关闭") : studioText("定位字段来源")) + " · " + key)
                            .onDisappear {
                                if workspace.aiFocus.section?.source == row.reference && workspace.aiFocus.section?.value == item {
                                    workspace.aiFocus.section = nil
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func field(_ title: String, _ value: String, color: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).font(.callout).foregroundStyle(color ?? palette.ink).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func errorLabel(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(palette.warning)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func content(for request: Request) -> Content {
        let target = request.resource
        let namespace = target.namespace.isEmpty ? workspace.crossNamespaceScope : .named(target.namespace)
        let access = workspace.inventoryAccess
        var content = Content(request: request)
        if request.tab == .events || request.inlineEvents { content.eventsAccess = access.stamp(for: .list(.events, namespace: namespace)) }
        if request.tab == .overview && target.kind == .pods && !isListSelection {
            content.metricsAccess = access.stamp(for: .init(resource: .podMetrics, namespace: namespace))
        }
        if request.tab == .overview && target.kind == .deployments {
            content.deploymentPodsAccess = access.stamp(for: .list(.pods, namespace: namespace))
        }
        if request.tab == .relations || request.podRelations || request.jobPods || request.serviceUsesEndpoints
            || request.tab == .overview && (target.kind.hasReplicaWorkbench || target.kind == .cronjobs),
           let scope = DesktopResourceRelations.inventoryScope(for: target, crossNamespaceScope: workspace.crossNamespaceScope) {
            content.relationsAccess = access.stamp(for: scope)
        }
        return content
    }

    private func cachedContent(for request: Request) -> Content? {
        let target = request.resource
        let namespace = target.namespace.isEmpty ? workspace.crossNamespaceScope : .named(target.namespace)
        func cached(_ kind: DesktopResourceKind) -> [DesktopResourceRow]? {
            workspace.cachedResources(kind, in: request.connection, namespace: namespace)?.value
        }
        var preview = content(for: request)
        preview.isPreview = true
        var hasPreview = false
        if (request.tab == .events || request.inlineEvents), let uid = target.uid, let events = cached(.events) {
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
            if target.kind == .deployments, let pods = cached(.pods) {
                preview.deploymentPods = DesktopResourceRelations.deploymentPods(of: target, replicas: inventory, pods: pods)
                hasPreview = true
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
        let crossNamespaceScope = workspace.crossNamespaceScope
        let inventory: DesktopResourceRelations.Inventory = { kind, namespace in
            try await workspace.sharedResources(kind, in: request.connection, namespace: namespace, revision: request.revision,
                                                observeInspectorCache: true).value
        }
        let namespace = resource.namespace.isEmpty ? [] : DesktopNamespace.named(resource.namespace).listArguments
        let resourceName = resource.kind.group == .access && !resource.kind.apiGroup.isEmpty
            ? resource.kind.rawValue + "." + resource.kind.apiGroup : resource.kind.rawValue
        let argument = resourceName + "/" + resource.name
        var value = content(for: request)
        let previous = activeContent
        do {
            switch request.tab {
            case .overview where [.cronjobs, .jobs].contains(resource.kind):
                async let events = readInlineEvents(request, retaining: previous)
                if resource.kind == .cronjobs && !request.usesBatchRuns {
                    do {
                        value.cronJobRunHistory = try await DesktopResourceRelations.cronJobRunHistory(
                            for: resource, in: request.connection, inventory: inventory)
                    } catch is CancellationError { return }
                    catch { value.error = error.localizedDescription }
                } else if request.jobPods {
                    do {
                        value.jobPods = try await DesktopResourceRelations.jobPods(for: resource, in: request.connection, inventory: inventory)
                    } catch is CancellationError { return }
                    catch { value.jobPodsError = error.localizedDescription }
                }
                (value.events, value.inlineEventsError) = try await events
            case .overview where resource.kind.hasReplicaWorkbench:
                async let events = readInlineEvents(request, retaining: previous)
                var relations = try await DesktopResourceRelations.load(for: row, in: request.connection,
                        crossNamespaceScope: crossNamespaceScope, inventory: inventory)
                if case .transient = relations.inventoryFailure,
                   let previous, previous.relationsAccess?.isVisible(in: workspace.inventoryAccess) == true {
                    relations = relations.retainingInventory(from: previous.relations, for: resource)
                }
                value.relations = relations
                if resource.kind == .deployments, relations.issue == nil {
                    if relations.workloadChildren.isEmpty {
                        value.deploymentPods = []
                    } else {
                        do {
                            let pods = try await inventory(.pods, .named(resource.namespace))
                            value.deploymentPods = DesktopResourceRelations.deploymentPods(of: resource,
                                replicas: relations.workloadChildren, pods: pods)
                        } catch is CancellationError { return }
                        catch { value.deploymentPodsError = error.localizedDescription }
                    }
                }
                (value.events, value.inlineEventsError) = try await events
            case .overview:
                (value.events, value.inlineEventsError) = try await readInlineEvents(request, retaining: previous)
                if resource.kind == .pods {
                    if request.podRelations {
                        let relations = try await DesktopResourceRelations.load(for: row, in: request.connection,
                        crossNamespaceScope: crossNamespaceScope, inventory: inventory)
                        guard !Task.isCancelled, self.request == request else { return }
                        value.relations = relations
                        if case .denied(let error) = relations.inventoryFailure, let stamp = value.relationsAccess {
                            workspace.recordInventoryError(error, scope: stamp.scope, ticket: stamp.ticket, in: request.connection)
                        }
                    }
                    if !isListSelection {
                        if request.podRelations {
                            // An expanded relation has just checked the ReplicaSet. Never overwrite that
                            // answer (including denial or a missing owner) with the previous deployment.
                            value.podDeployment = value.relations.links.first {
                                $0.label == "上级资源" && $0.target.kind == .deployments
                            }?.target
                        } else if previous?.request.revision == request.revision, let deployment = previous?.podDeployment {
                            value.podDeployment = deployment
                        } else if request.podController?.kind == .replicasets {
                            do { value.podDeployment = try await DesktopResourceRelations.deploymentOwner(of: row, in: request.connection) }
                            catch is CancellationError { return }
                            catch let error as DesktopReadError where error.accessDenial == .unauthorized { throw error }
                            catch { value.podDeployment = nil }
                        }
                        do {
                            let metrics = try await workspace.sharedPodMetrics(in: request.connection, namespace: .named(resource.namespace),
                                                                               revision: request.revision).value
                            value.podMetric = metrics[resource.namespace + "/" + resource.name].flatMap { $0.applies(to: row) ? $0 : nil }
                        } catch is CancellationError { return }
                        catch {
                            if (error as? DesktopReadError)?.isAccessDenied != true { value.podMetric = previous?.podMetric }
                        }
                    }
                } else if resource.kind == .nodes {
                    value.text = try await DesktopResourceReader.text(
                        ["top", "node", resource.name, "--no-headers"], in: request.connection, namespace: namespace
                    ).split(whereSeparator: \.isWhitespace).dropFirst().joined(separator: " · ")
                } else if request.serviceUsesEndpoints {
                    value.serviceEndpoints = try await DesktopResourceRelations.readServiceEndpoints(for: resource, in: request.connection)
                    guard !Task.isCancelled, self.request == request else { return }
                    if let stamp = value.relationsAccess {
                        workspace.confirmInventoryAccess(stamp.scope, ticket: stamp.ticket, in: request.connection)
                    }
                } else if resource.kind == .persistentvolumeclaims {
                    let claim = row
                    if request.pvcNeedsInventory {
                        value.pvcInspection = try await workspace.readPVCInspection(for: claim, in: request.connection,
                                                                                   revision: request.revision)
                    }
                    if request.pvcVolumeName != nil {
                        if previous?.request == request, let policy = previous?.pvcReclaimPolicy {
                            value.pvcReclaimPolicy = policy
                        } else {
                            value.pvcReclaimPolicy = await DesktopPVCInventory.reclaimPolicy(for: claim, in: request.connection)
                        }
                    }
                }
            case .relations:
                value.relations = try await DesktopResourceRelations.load(for: row, in: request.connection,
                    crossNamespaceScope: crossNamespaceScope, inventory: inventory)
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
            case .events:
                let events = try await workspace.readInspectionEvents(for: resource, in: request.connection, revision: request.revision)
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
                    let keys = try await DesktopResourceReader.secretKeys(for: resource, in: request.connection)
                    value.configurationRows = keys.map(ConfigurationDataRow.init(secretKey:))
                } else if resource.kind == .configmaps {
                    let data = try await DesktopResourceReader.read(request.connection.command(
                        ["get", argument, "-o", "json"], namespace: namespace
                    ), outputLimit: KubernetesConfiguration.responseLimit)
                    let document = try JSONDecoder().decode(KubernetesConfiguration.self, from: data)
                    guard document.kind == KubernetesResourceKind.configMap.title,
                          document.metadata.name == resource.name, document.metadata.namespace == resource.namespace,
                          resource.uid == nil || document.metadata.uid == resource.uid else {
                        throw ResourceMutationFailure.targetChanged
                    }
                    value.configurationRows = document.entries.map(ConfigurationDataRow.init(entry:))
                    value.configurationImmutable = document.immutable == true
                }
            case .metadata, .rollout, .ingressSettings, .versions, .schema:
                break
            case .describe:
                if resource.kind == .secrets {
                    value.text = row.redactedSecretYAML
                } else {
                    value.text = try await DesktopResourceReader.text(
                        ["describe", argument], in: request.connection, namespace: namespace
                    )
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            if request.serviceUsesEndpoints, let stamp = value.relationsAccess {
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
            if request.serviceUsesEndpoints { value.serviceEndpointsError = error.localizedDescription }
        }
        if !Task.isCancelled, self.request == request { loaded = value }
    }

    private func readInlineEvents(_ request: Request, retaining previous: Content?) async throws -> ([DesktopResourceRow], String?) {
        guard request.inlineEvents else { return ([], nil) }
        do {
            let events = try await workspace.readInspectionEvents(for: request.resource, in: request.connection, revision: request.revision)
            return (events.rows, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let canRetain = (error as? DesktopReadError)?.isAccessDenied != true
                && previous?.eventsAccess?.isVisible(in: workspace.inventoryAccess) == true
            return (canRetain ? previous?.events ?? [] : [], error.localizedDescription)
        }
    }

}
