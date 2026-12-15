import AppKit
import SwiftUI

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
    @Environment(\.locale) private var locale
    @State private var loaded: Content?
    @State private var expanded = false
    @State private var wrapsText = true
    @State private var outputMode = OutputMode.structured
    @State private var configurationMode = ConfigurationDataMode.table
    @GestureState private var configurationKeyResizeOffset: CGFloat = 0
    @State private var configurationQuery = ""
    @State private var configurationKey: ConfigurationKey?
    @State private var savedConfigurationKey: ConfigurationKey?
    @State private var configurationDocument: ConfigurationDocument?
    @State private var inlineConfiguration: InlineConfiguration?
    @FocusState private var inlineConfigurationFocused: Bool
    @State private var secretReveal: SecretReveal?
    @State private var secretValue: ConfigurationEntry?
    @State private var secretError: String?
    @State private var warningsOnly = false
    @State private var expandedEvents: Set<DesktopResourceRow.ID> = []
    @State private var showsPodEvents = false
    @State private var showsPodRelations = false
    @State private var podOutput: DesktopInspectorTab?
    @State private var podContainerExpansion: [String: Bool] = [:]
    @State private var showsPodTroubleshooting = false
    @State private var pendingDeploymentAnchor: DeploymentAnchor?
    @State private var batchArchiveRun: UUID?
    @State private var workloadLogTarget: DesktopResourceReference?
    @State private var workloadLogError: String?
    @State private var ingressQuery = ""
    @State private var ingressTLSOnly = false
    @State private var ingressHostExpansion: [String: Bool] = [:]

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

    private struct ConfigurationDocument: Identifiable {
        let edit: DesktopConfigurationEdit
        let entry: ConfigurationEntry
        var id: UUID { edit.id }
    }

    private struct InlineConfiguration {
        let edit: DesktopConfigurationEdit
        let key: ConfigurationKey
        var original: String
        var value: String
        var busy = false
        var failure: ConfigurationFailure?
        var needsReload = false

        var id: UUID { edit.id }
        var changed: Bool { !original.utf8.elementsEqual(value.utf8) }
    }

    private struct SecretReveal: Equatable {
        let request: Request
        let key: String
    }

    private struct Request: Equatable {
        let tab: DesktopInspectorTab
        let resource: DesktopResourceReference
        let connection: DesktopConnection
        let revision: Int
        let inventoryIdentity: UUID
        let configurationVersion: String?
        let overviewWarning: Bool
        let inlineEvents: Bool
        let podRelations: Bool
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
                && pvcVolumeName == previous.pvcVolumeName && pvcNeedsInventory == previous.pvcNeedsInventory
                && serviceUsesEndpoints == previous.serviceUsesEndpoints
        }
    }

    private struct Content {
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

    private var isDeployment: Bool { row.reference.kind == .deployments }
    private var isBatchWorkload: Bool { row.reference.kind == .cronjobs || row.reference.kind == .jobs }
    private var workloadState: DesktopWorkloadInspectorState { workspace.workloadInspector(for: row.reference) }
    private var showsBatchEvents: Bool { isBatchWorkload && workloadState.openSections.contains(.events) }
    private var showsJobPods: Bool { row.reference.kind == .jobs && workloadState.openSections.contains(.relations) }
    private var usesBatchRunInventory: Bool {
        isListSelection && workspace.usesBatchRunInventory(for: row.reference, in: connection)
            && (!workspace.namespace.isAggregate || workspace.batchJobHistoryIssue == nil)
    }

    private var request: Request {
        Request(tab: tab, resource: row.reference, connection: connection, revision: inspectionRevision ?? workspace.revision,
                inventoryIdentity: workspace.inventoryAccess.identity,
                configurationVersion: tab.configurationVersion(for: row),
                overviewWarning: row.pod != nil && row.presentationStatus.needsAttention,
                inlineEvents: tab == .overview && row.reference.kind.hasReplicaWorkbench || showsBatchEvents
                    || row.pod != nil && (showsPodEvents || row.presentationStatus.needsAttention),
                podRelations: row.pod != nil && showsPodRelations,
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
            let relations = showsPodRelations ? workspace.refreshIntervals[.workloadRelations] : nil
            let events: Int? = showsPodEvents ? 10 : nil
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

    private var tab: DesktopInspectorTab {
        let selected = workspace.inspectorTab
        if row.pod != nil || isDeployment || isBatchWorkload { return .overview }
        if selected == .ingressSettings, row.reference.kind == .ingresses { return selected }
        if row.reference.kind.configurationKind != nil {
            return [.overview, .ingressSettings].contains(selected) ? .data : selected
        }
        return [.data, .metadata, .rollout, .ingressSettings].contains(selected) ? .overview : selected
    }
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var isSecret: Bool { row.reference.kind == .secrets }
    private var configurationAppearance: DesktopConfigurationAppearance {
        .init(palette: palette,
              namespace: workbench.preferences.namespaceAppearance(for: row.namespace, in: connection.environmentScope),
              isSecret: isSecret)
    }
    private var canEditConfiguration: Bool {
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
            if activeContent?.isPreview == true && activeContent?.error != nil {
                Text(studioText("显示上次结果"))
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
        .onChange(of: row.reference) { batchArchiveRun = nil }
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
            inlineConfiguration = nil
        }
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
            savedConfigurationKey = key
            selectConfigurationKey(key)
            if !configurationKeyMatches(key, query: configurationQuery.trimmed) { configurationQuery = "" }
        }
        .onChange(of: request) { previous, current in
            hideSecretValue()
            if previous.tab != current.tab || previous.resource != current.resource || previous.connection != current.connection {
                outputMode = .structured
                expanded = false
                inlineConfiguration = nil
                configurationDocument = nil
            }
            if previous.resource != current.resource || previous.connection != current.connection {
                warningsOnly = false
                expandedEvents = []
                configurationKey = nil
                savedConfigurationKey = nil
                configurationQuery = ""
                ingressQuery = ""
                ingressTLSOnly = false
                ingressHostExpansion = [:]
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
        .sheet(item: $configurationDocument) { document in
            DesktopConfigurationValueSheet(model: workbench, edit: document.edit, entry: document.entry,
                isCurrent: {
                    configurationDocument?.id == document.id && isCurrentConfigurationEdit(document.edit)
                },
                onClose: { configurationDocument = nil },
                onSaved: { reference, key in
                    guard configurationDocument?.id == document.id, isCurrentConfigurationEdit(document.edit) else { return }
                    configurationDocument = nil
                    workspace.configurationDidSave(reference, in: connection, key: key)
                })
        }
    }

    private var configurationHeader: some View {
        let appearance = configurationAppearance
        let type = isSecret ? (row.status.isEmpty ? "Secret" : "Secret · " + row.status) : "ConfigMap"
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: isSecret ? "lock.fill" : "list.bullet.rectangle")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(appearance.kindColor)
                .frame(width: 33, height: 33)
                .background(appearance.kindColor.opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                resourceTitle
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        configurationKindBadge(type)
                        configurationNamespaceLabel
                        Text(connection.context.name).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        configurationKindBadge(type)
                        configurationNamespaceLabel
                        Text(connection.context.name).foregroundStyle(.secondary)
                    }
                }
                if activeContent?.configurationImmutable == true {
                    Label(studioText("不可变"), systemImage: "lock").foregroundStyle(.secondary)
                } else if workspace.readOnly {
                    Label(studioText("只读"), systemImage: "lock").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                locateResourceButton
                if isListSelection { resourceActions }
            }
            .controlSize(.small)
        }
    }

    private func configurationKindBadge(_ type: String) -> some View {
        Text(type).fontWeight(.medium).foregroundStyle(configurationAppearance.kindColor)
            .lineLimit(1).truncationMode(.middle).help(type)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(configurationAppearance.kindColor.opacity(0.10), in: .rect(cornerRadius: 4))
    }

    private var configurationNamespaceLabel: some View {
        DesktopScopeLabel(title: row.namespace, appearance: configurationAppearance.namespace, defaultIcon: .grid)
            .lineLimit(1).truncationMode(.middle).help(row.namespace)
    }

    private var header: some View {
        let kind = row.reference.kind
        let color: Color = switch kind {
        case .deployments, .cronjobs: palette.configuration
        case .replicasets: palette.network
        default: kind.configurationKind != nil ? palette.configuration : palette.reference
        }
        let typeTitle: String = switch kind {
        case .jobs: "Job"
        case .cronjobs: "CronJob"
        case .deployments: "Deployment"
        case .replicasets: "ReplicaSet"
        default: kind.presetKind?.title ?? kind.title
        }
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: kind == .jobs ? "checklist" : kind == .cronjobs ? "calendar" : kind.symbol)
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
                        if let node = row.node { Label(node, systemImage: "server.rack") }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(typeTitle)
                        Label(scope, systemImage: "square.stack.3d.up")
                        if let revision = row.workloadRevision, kind.hasReplicaWorkbench { Text(studioText("修订 #\(revision)")) }
                        if row.batchStatus != nil { Text(connection.context.name) }
                        if let node = row.node { Label(node, systemImage: "server.rack") }
                    }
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

    private var resourceTitle: some View {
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

    @ViewBuilder private var headerStatus: some View {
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

    private var resourceActions: some View {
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
        } else if row.reference.kind == .services {
            primary = [overview, events, yaml]
            extra = [related]
        } else if row.reference.kind == .persistentvolumeclaims {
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
        if !section.tabs.contains(tab) { workspace.inspectorTab = section.id }
    }

    private var activeContent: Content? {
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

    private func formatPicker(tabs: [DesktopInspectorTab], selection: Binding<DesktopInspectorTab>? = nil,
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

    private var deploymentHeader: some View {
        let scope = ["Deployment", row.namespace, connection.context.name].filter { !$0.isEmpty }.joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: DesktopResourceKind.deployments.symbol)
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(palette.configuration)
                    .frame(width: 40, height: 40)
                    .background(palette.configuration.opacity(0.12), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    resourceTitle
                    Text(scope).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(scope)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                locateResourceButton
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

    private var deploymentOverview: some View {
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
                    deploymentRevisions
                    workloadPodsSection(preview: false)
                    deploymentRelations.id(DeploymentAnchor.relations)
                    if !row.labels.isEmpty || !row.annotations.isEmpty {
                        podSection(studioText("标签与注解"), symbol: "tag") {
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
            .onChange(of: contentReady) { _, ready in
                guard ready, let anchor = pendingDeploymentAnchor else { return }
                scrollToDeployment(anchor, using: proxy, contentReady: true)
            }
            .onChange(of: output) { _, format in
                if format != nil { scrollToDeployment(.raw, using: proxy, contentReady: contentReady) }
            }
            .onChange(of: workspace.inspectorTab, initial: true) { _, selected in
                switch selected {
                case .events:
                    scrollToDeployment(.events, using: proxy, contentReady: contentReady)
                case .relations:
                    scrollToDeployment(.relations, using: proxy, contentReady: contentReady)
                case .yaml, .describe, .rollout:
                    state.output = selected
                    state.openSections.insert(.raw)
                    scrollToDeployment(.raw, using: proxy, contentReady: contentReady)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    private enum DeploymentAnchor: Hashable { case events, relations, raw }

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
            podSection(studioText("发布配置"), symbol: "slider.horizontal.3") {
                podCaption(studioText("更新策略"), rollout.strategy ?? "—")
                if let surge = rollout.maxSurge { podCaption(studioText("最大额外副本"), surge) }
                if let unavailable = rollout.maxUnavailable { podCaption(studioText("最大不可用副本"), unavailable) }
                field(studioText("模板镜像"), nonemptyList(rollout.images) ?? "—")
                if !row.created.isEmpty { podCaption(studioText("创建时间"), row.created) }
            }
        }
    }

    private func workloadSection<SectionContent: View>(_ section: DesktopWorkloadInspectorState.Section,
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
            if expanded { state.openSections.insert(section) } else { state.openSections.remove(section) }
        })
    }

    private var deploymentEvents: some View {
        @Bindable var state = workloadState
        return podSection(studioText("最近事件"), symbol: "clock.arrow.circlepath") {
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
        podSection(studioText("关联资源"), symbol: "link") {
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
        return podSection(studioText("原始输出"), symbol: "doc.text") {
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
                DesktopInspectorRawOutput(connection: connection, target: row.reference, format: state.output,
                                          revision: request.revision, inventoryIdentity: request.inventoryIdentity,
                                          isAuthorized: workspace.inventoryAccess.authenticationIssue == nil, copy: copy)
                    .frame(minHeight: 270, alignment: .topLeading)
            }
        }
        .accessibilityIdentifier("desktopDeploymentRawSection")
    }

    private func podHeader(_ pod: PodResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(palette.reference)
                    .frame(width: 40, height: 40)
                    .background(palette.reference.opacity(0.12), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    resourceTitle
                    Text(podScope).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(podScope)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                locateResourceButton
                Menu {
                    DesktopPodActions(workspace: workspace, row: row, pod: pod, connection: connection, copy: copy)
                } label: {
                    Label(studioText("Pod 操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(studioText("Pod 操作"))
                .accessibilityLabel(studioText("Pod 操作"))
                .accessibilityIdentifier("desktopInspectorActions")
            }
            podSummary(pod)
            let issue = workspace.podTerminalLaunchIssue(for: row, in: connection)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { podHeaderActions(pod, issue: issue) }.fixedSize()
                VStack(alignment: .leading, spacing: 5) { podHeaderActions(pod, issue: issue) }
            }
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).help(issue)
            }
        }
        .controlSize(.small)
    }

    private func podSummary(_ pod: PodResult) -> some View {
        let readinessWidth: CGFloat = 96
        let restartsWidth: CGFloat = 72
        let spacing: CGFloat = 10
        let state = DesktopPodState(row)
        let readiness = pod.ready.isEmpty || state == .completed ? nil : pod.ready
        let status = podMetricValue(studioText("状态")) {
            DesktopPodStatusMark(state: state, detail: row.presentationStatus.title, showsLabel: true)
                .minimumScaleFactor(1)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        }
        let ready = podMetricValue(studioText("容器就绪")) {
            Text(readiness ?? "—").lineLimit(1)
                .accessibilityLabel(readiness ?? studioText("就绪不适用"))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopOverviewPodReadiness")
        let restarts = podMetricValue(studioText("重启次数")) {
            Text(pod.restartCount.formatted()).lineLimit(1)
                .foregroundStyle(pod.restartCount > 0 ? palette.warning : palette.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopOverviewPodRestarts")

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: spacing) {
                status.fixedSize(horizontal: true, vertical: false)
                ready.frame(width: readinessWidth, alignment: .leading)
                restarts.frame(width: restartsWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: spacing) {
                status
                HStack(alignment: .lastTextBaseline, spacing: spacing) {
                    ready
                    restarts
                }
                .frame(maxWidth: 2 * readinessWidth + spacing, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.well.opacity(0.65), in: .rect(cornerRadius: 8))
    }

    private struct PodHeaderAction: View {
        let title: String
        let symbol: String
        let hint: String
        let enabled: Bool
        let action: () -> Void
        @FocusState private var focused: Bool

        var body: some View {
            Button(title, systemImage: symbol, action: action)
                .buttonStyle(Style(focused: focused))
                .focusable(enabled)
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    guard enabled, focused else { return .ignored }
                    action()
                    return .handled
                }
                .disabled(!enabled)
                .help(hint)
        }

        private struct Style: ButtonStyle {
            let focused: Bool
            @Environment(\.isEnabled) private var enabled
            @Environment(\.colorScheme) private var scheme
            @Environment(\.colorSchemeContrast) private var contrast
            @State private var hovered = false

            func makeBody(configuration: Configuration) -> some View {
                let palette = WorkbenchPalette(scheme: scheme)
                let shape = RoundedRectangle(cornerRadius: 7)
                let highlighted = enabled && focused
                let interactionOpacity = !enabled ? 0 : configuration.isPressed ? 0.13 : hovered ? 0.07 : 0
                return configuration.label
                    .font(.callout.weight(.medium))
                    .foregroundStyle(enabled ? palette.ink : palette.muted)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(enabled ? palette.well : palette.surface, in: shape)
                    .overlay {
                        shape.fill(palette.ink.opacity(interactionOpacity))
                            .allowsHitTesting(false)
                    }
                    .overlay {
                        let border = contrast == .increased ? palette.muted : palette.border
                        shape.strokeBorder(highlighted ? palette.reference : border, lineWidth: highlighted ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(shape)
                    .onHover { hovered = $0 }
            }
        }
    }

    @ViewBuilder private func podHeaderActions(_ pod: PodResult, issue: String?) -> some View {
        let canOpenLog = workspace.canOpenLog(row)
        if request.overviewWarning {
            if let previous = previousLogContainer(pod), canOpenLog {
                Button {
                    workspace.openLog(row, container: previous, previous: true)
                } label: {
                    Label(studioText("查看上次日志"), systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .help(previous)
                .accessibilityIdentifier("desktopInspectorOpenPreviousPodLog")
            } else {
                Button { workspace.inspectorTab = .events } label: {
                    Label(studioText("查看事件"), systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("desktopInspectorPrimaryEvents")
            }
        }
        PodHeaderAction(title: studioText("查看日志"), symbol: "doc.text",
                        hint: studioText(canOpenLog ? "查看日志" : "容器日志不可用"), enabled: canOpenLog) {
            workspace.openLog(row, container: pod.defaultContainer ?? pod.containers.first?.name)
        }
        .accessibilityIdentifier("desktopInspectorOpenPodLog")
        if !request.overviewWarning || issue == nil {
            PodHeaderAction(title: studioText("进入容器"), symbol: "terminal",
                            hint: issue ?? studioText("在底部容器终端打开 Shell"),
                            enabled: issue == nil && workspace.pendingPodTerminal == nil) {
                workspace.enterPod(row, in: connection)
            }
            .accessibilityIdentifier("desktopEnterPod")
        }
    }

    private func previousLogContainer(_ pod: PodResult) -> String? {
        pod.containers.first { $0.name == pod.health?.blockingContainer && $0.restarts > 0 }?.name
    }

    private var podScope: String {
        ["Pod", row.namespace, connection.context.name].filter { !$0.isEmpty }.joined(separator: " / ")
    }

    private enum PodSection: Hashable { case resources, events, raw }

    private func podOverview(_ pod: PodResult) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if request.overviewWarning { podAttention(pod, proxy: proxy) }
                    podBasics(pod)
                    podLocation(pod)
                    podPorts(pod)
                    podResources(pod).id(PodSection.resources)
                    podConditions(pod)
                    podEventsSection.id(PodSection.events)
                    podRelationsSection
                    metadata("Labels", row.labels)
                    metadata("Annotations", row.annotations)
                    podRawSection.id(PodSection.raw)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("desktopPodInspectorDetails")
            .onChange(of: workspace.inspectorTab, initial: true) { _, target in
                switch target {
                case .events: revealPodEvents(proxy)
                case .yaml, .describe:
                    podOutput = target
                    proxy.scrollTo(PodSection.raw, anchor: .top)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    private func podBasics(_ pod: PodResult) -> some View {
        let primary = pod.primaryApplicationContainer
        let image = primary?.declaredImage
        let created = DesktopCronJobTiming.timestamp(row.created)
        return podSection(studioText("基本信息"), symbol: "info.circle") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                if pod.applicationContainers.count > 1, let primary {
                    podFact(studioText("主应用容器")) { Text(primary.name).textSelection(.enabled) }
                }
                podFact(studioText("镜像标签 / 摘要")) { Text(image?.compactVersion ?? "—").help(image?.digest ?? image?.tag ?? "") }
                podFact(studioText("镜像地址")) { Text(image?.fullName ?? "—").foregroundStyle(palette.configuration).textSelection(.enabled) }
                podFact(studioText("创建时间")) {
                    Text(created?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second().locale(locale))
                         ?? (row.created.isEmpty ? "—" : row.created))
                        .textSelection(.enabled).help(row.created)
                }
                podFact(studioText("存续时间")) {
                    if let created {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            let duration = (created..<max(created, context.date)).formatted(
                                .components(style: .abbreviated, fields: [.day, .hour, .minute]).locale(locale))
                            Text(duration)
                        }
                    } else { Text("—") }
                }
            }
        }
    }

    private var podWorkload: DesktopResourceReference? {
        let grouped = DesktopPodGroup.owner(for: row, replicaSets: workspace.podReplicaSets)
        let discovered = activeContent?.relations.links.first { $0.label == "上级资源" && $0.target.kind == .deployments }?.target
        return activeContent?.podDeployment ?? discovered ?? grouped
    }

    private func podLocation(_ pod: PodResult) -> some View {
        podSection(studioText("运行位置"), symbol: "point.3.connected.trianglepath.dotted") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                podFact(studioText("节点")) {
                    if let node = row.node, !node.isEmpty {
                        resourceLinkValue(.init(kind: .nodes, name: node, namespace: "", uid: nil))
                    } else { Text(pod.phase == "Pending" ? studioText("待调度") : "—").foregroundStyle(.secondary) }
                }
                podFact("Pod IP") {
                    if pod.addresses.isEmpty {
                        Text(pod.phase == "Pending" ? studioText("待分配") : "—").foregroundStyle(.secondary)
                    } else {
                        Text(pod.addresses.joined(separator: "\n")).foregroundStyle(palette.network).textSelection(.enabled)
                    }
                }
                podFact(studioText("所属工作负载")) {
                    if let podWorkload { resourceLinkValue(podWorkload, qualified: true) }
                    else { Text("—").foregroundStyle(.secondary) }
                }
                podFact(studioText("上级控制器")) {
                    if let direct = row.controllerOwner { resourceLinkValue(direct, qualified: true) }
                    else { Text(pod.controllerDisplayName ?? "—").foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
        }
    }

    private func podResources(_ pod: PodResult) -> some View {
        podSection(studioText("资源需求与容器"), symbol: "cpu") {
            if let budget = row.podResources, !budget.requests.title.isEmpty || !budget.limits.title.isEmpty {
                Text(studioText("Pod 级资源配置")).font(.callout.weight(.semibold))
                resourceBudget(budget.requests, limits: budget.limits)
            }
            if let metric = podMetric, !metric.total.title.isEmpty {
                podCaption(studioText("当前用量"), metric.total.title)
            }
            if pod.containers.isEmpty { Text(studioText("暂无容器")).font(.caption).foregroundStyle(.secondary) }
            ForEach(pod.containers) { container in
                podContainerCard(container)
            }
        }
        .accessibilityIdentifier("desktopPodContainers")
    }

    private func podPorts(_ pod: PodResult) -> some View {
        let issue = workspace.podOperationIssue(for: row, in: connection)
        return podSection(studioText("声明端口"), symbol: "network") {
            if pod.declaredPorts.isEmpty {
                Text(studioText("Pod 未声明端口。"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(studioText("手动转发…")) { workspace.presentPodForward(row, in: connection) }
                    .buttonStyle(.link).disabled(issue != nil)
                    .help(issue ?? studioText("手动转发…"))
            }
            ForEach(pod.declaredPorts) { port in
                if port.canForward {
                    Button { workspace.presentPodForward(row, in: connection, port: port) } label: {
                        podPortLabel(port, action: studioText("转发…"))
                    }
                    .buttonStyle(.bordered).disabled(issue != nil)
                    .help(issue ?? studioText("预选此端口进行转发"))
                    .accessibilityIdentifier("desktopPodForward-\(port.container)-\(port.number)")
                } else {
                    podPortLabel(port, action: studioText("不可转发"))
                }
            }
        }
        .accessibilityIdentifier("desktopPodDeclaredPorts")
    }

    private func podPortLabel(_ port: PodResult.DeclaredPort, action: String) -> some View {
        HStack(spacing: 8) {
            Text("\(port.number)/\(port.transport)").font(.callout.monospaced().weight(.medium)).fixedSize()
            Text([port.name, port.container].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            Text(action).font(.caption).foregroundStyle(port.canForward ? palette.reference : palette.muted).fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func podConditions(_ pod: PodResult) -> some View {
        podSection(studioText("Pod 条件"), symbol: "checklist") {
            if pod.conditions.isEmpty {
                Text(studioText("暂无 Pod 条件")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(pod.conditions) { condition in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(condition.type).font(.caption.monospaced().weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        let color = condition.status == "True" ? palette.positive : condition.status == "False" ? palette.warning : palette.muted
                        Label(condition.status, systemImage: condition.status == "True" ? "checkmark.circle" : condition.status == "False" ? "exclamationmark.circle" : "questionmark.circle")
                            .font(.caption.monospaced()).foregroundStyle(color).fixedSize()
                    }
                    if let reason = condition.reason, !reason.isEmpty {
                        Text(reason).font(.caption.weight(.medium)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let message = condition.message, !message.isEmpty {
                        Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private func podSection<Section: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Section) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            sectionTitle(title, symbol: symbol)
            content()
        }
    }

    private func podFact<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func podCaption(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var podEventsSection: some View {
        DisclosureGroup(isExpanded: $showsPodEvents) {
            inlineEventTimeline(warningsOnly: $warningsOnly, expandedEvents: $expandedEvents).padding(.top, 7)
        } label: {
            sectionTitle(studioText("事件"), symbol: "clock.arrow.circlepath")
        }
    }

    private func inlineEventTimeline(warningsOnly: Binding<Bool>, expandedEvents: Binding<Set<DesktopResourceRow.ID>>,
                                     previewLimit: Int? = nil, showsMessages: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let content = activeContent, content.request.inlineEvents {
                if let issue = content.inlineEventsError { errorLabel(issue) }
                if content.events.isEmpty && content.inlineEventsError == nil {
                    emptyInventory("没有相关事件", preview: content.isPreview)
                } else if !content.events.isEmpty {
                    if previewLimit == nil {
                        Toggle(studioText("仅 Warning"), isOn: warningsOnly).toggleStyle(.button).controlSize(.small)
                            .accessibilityIdentifier("desktopEventWarningsOnly")
                    }
                    let events = previewLimit != nil || showsMessages
                        ? content.events.filter(\.warning) + content.events.filter { !$0.warning } : content.events
                    let shown: [DesktopResourceRow] = if let previewLimit {
                        Array(events.prefix(previewLimit))
                    } else {
                        warningsOnly.wrappedValue ? events.filter(\.warning) : events
                    }
                    if shown.isEmpty { emptyInventory("没有 Warning 事件", preview: content.isPreview) }
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(shown) { event in
                            Divider()
                            eventTimelineItem(event, allowNavigation: false, expansion: expandedEvents,
                                              showsMessage: showsMessages)
                        }
                    }
                }
            } else {
                ProgressView(studioText("正在读取事件…")).controlSize(.small)
            }
        }
        .accessibilityIdentifier("desktopEventTimeline")
    }

    private var podRelationsSection: some View {
        DisclosureGroup(isExpanded: $showsPodRelations) {
            VStack(alignment: .leading, spacing: 8) {
                if isListSelection {
                    Button { workspace.openXRay(row) } label: {
                        Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("desktopOpenXRay")
                }
                if let content = activeContent, content.request.podRelations {
                    if let issue = content.relations.issue ?? content.podRelationsError ?? content.error { errorLabel(issue) }
                    let links = content.relations.links.filter {
                        $0.label != "运行节点" && !($0.label == "上级资源" && ($0.target == row.controllerOwner || $0.target == podWorkload))
                    }
                    if links.isEmpty && content.relations.issue == nil && content.podRelationsError == nil && content.error == nil {
                        emptyInventory("没有关联资源", preview: content.isPreview)
                    }
                    let groups = Dictionary(grouping: links, by: \.label)
                    ForEach(groups.keys.sorted(), id: \.self) { label in
                        sectionTitle(StudioTranslations.lookup(label))
                        ForEach(groups[label] ?? []) { link in
                            relationRow(link.target, color: DesktopRelationCategory(label: label).color(in: palette))
                        }
                    }
                } else {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(.top, 7)
        } label: {
            sectionTitle(studioText("关联资源"), symbol: "link")
        }
    }

    private var podRawSection: some View {
        DisclosureGroup(isExpanded: Binding(get: { podOutput != nil }, set: { podOutput = $0 ? .yaml : nil })) {
            if let podOutput {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(studioText("输出格式"), selection: Binding(get: { podOutput }, set: { self.podOutput = $0 })) {
                        Text("YAML").tag(DesktopInspectorTab.yaml)
                        Text(DesktopInspectorTab.describe.title()).tag(DesktopInspectorTab.describe)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    .accessibilityIdentifier("desktopInspectorOutputFormat")
                    DesktopInspectorRawOutput(connection: connection, target: row.reference, format: podOutput,
                                              revision: request.revision, inventoryIdentity: request.inventoryIdentity,
                                              isAuthorized: workspace.inventoryAccess.authenticationIssue == nil, copy: copy)
                }
                .padding(.top, 5)
            }
        } label: {
            sectionTitle(studioText("原始信息"), symbol: "doc.text")
        }
    }

    private func revealPodEvents(_ proxy: ScrollViewProxy) {
        showsPodEvents = true
        proxy.scrollTo(PodSection.events, anchor: .top)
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

    private func podAttention(_ pod: PodResult, proxy: ScrollViewProxy) -> some View {
        let warning = activeContent?.events.first(where: \.warning)
        let container = pod.containers.first { $0.name == pod.health?.blockingContainer }
        let color = palette.color(for: row.presentationStatus.severity)
        return VStack(alignment: .leading, spacing: 6) {
            if let warning {
                Label(warning.name, systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold)).foregroundStyle(color)
            } else if let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: nil) {
                Text(guide.instructions.meaning).font(.callout.weight(.medium)).foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let container {
                Label(container.name, systemImage: "shippingbox").font(.callout.weight(.medium)).textSelection(.enabled)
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
            if workspace.canDiagnose(row) {
                Button(studioText("AI 辅助诊断")) { workspace.diagnose(row, in: connection) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("desktopDiagnosePodIssue")
            }
            if previousLogContainer(pod) != nil, workspace.canOpenLog(row) {
                Button { revealPodEvents(proxy) } label: {
                    Label(studioText("查看事件"), systemImage: "list.bullet.rectangle")
                }.buttonStyle(.bordered).controlSize(.small)
            }
            if let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: warning) {
                DisclosureGroup(isExpanded: $showsPodTroubleshooting) {
                    podTroubleshooting(guide, proxy: proxy)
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

    private func podTroubleshooting(_ guide: DesktopPodTroubleshooting, proxy: ScrollViewProxy) -> some View {
        let instructions = guide.instructions
        return VStack(alignment: .leading, spacing: 12) {
            troubleshootingStep("这意味着什么", instructions.meaning)
            VStack(alignment: .leading, spacing: 4) {
                troubleshootingStep("先查哪里", instructions.firstCheck)
                switch guide.check {
                case .containers(let container):
                    Button(studioText("查看容器详情")) {
                        podContainerExpansion[container] = true
                        proxy.scrollTo(PodSection.resources, anchor: .top)
                    }
                default:
                    Button(studioText("查看事件")) { revealPodEvents(proxy) }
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

    private func podContainerCard(_ container: PodResult.Container) -> some View {
        let resources = row.containerResources[container.name]
        return VStack(alignment: .leading, spacing: 7) {
            DisclosureGroup(isExpanded: Binding(get: {
                podContainerExpansion[container.id] ?? (container.presentationStatus.severity == .failure)
            }, set: { podContainerExpansion[container.id] = $0 })) {
                containerOverview(container).padding(.top, 6)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        podContainerName(container)
                        Spacer(minLength: 0)
                        podContainerState(container)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        podContainerName(container)
                        podContainerState(container)
                    }
                }
            }
            let usage = podMetric?.containers.first { $0.name == container.name }?.usage
            resourceBudget(resources?.requests ?? .init(), limits: resources?.limits ?? .init(), usage: usage)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.well.opacity(0.55), in: .rect(cornerRadius: 7))
    }

    private func podContainerName(_ container: PodResult.Container) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(container.name).fontWeight(.semibold).lineLimit(2).truncationMode(.middle).help(container.name)
            Text(container.role).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func resourceBudget(_ requests: DesktopCompute, limits: DesktopCompute, usage: DesktopCompute? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            podCaption(studioText("资源请求"), budgetDescription(requests, usage: usage))
            podCaption(studioText("资源限制"), budgetDescription(limits, usage: usage))
        }
    }

    private func budgetDescription(_ budget: DesktopCompute, usage: DesktopCompute?) -> String {
        let title = budget.title
        guard !title.isEmpty else { return studioText("未配置") }
        let ratio = usage?.percentages(of: budget) ?? ""
        return ratio.isEmpty ? title : "\(title) (\(ratio))"
    }

    private var batchDisplayTime: DesktopBatchDisplayTime {
        .init(timeZone: workbench.batchDisplayTimeZone(for: connection), locale: locale)
    }

    private var batchHeader: some View {
        let kind = row.reference.kind
        let cron = kind == .cronjobs
        let tint = cron ? palette.configuration : palette.reference
        let scope = [cron ? "CronJob" : "Job", row.namespace, connection.context.name].joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: cron ? "calendar" : "checklist")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.12), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    resourceTitle
                    Text(scope).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(scope)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                locateResourceButton
                resourceActions
            }
            if let timing = row.cronTiming {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { cronScheduleControls }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { cronScheduleControls }
                }
                Text(timing.cadenceDescription(language: .preference))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if workspace.compactResourceLayout || !isListSelection {
                    DesktopBatchTimeZonePicker(workbench: workbench, connection: connection)
                        .id(connection.environmentScope)
                }
                cronTimeSummary(timing)
            } else if let job = row.jobRun {
                headerStatus
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), alignment: .topLeading)], spacing: 6) {
                    jobMetric("完成数", value: job.completion, status: .succeeded)
                    jobMetric("活动 Pod", value: (job.active ?? 0).formatted(), status: .running)
                    jobMetric("失败 Pod", value: (job.failed ?? 0).formatted(), status: .failed)
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopBatchInspectorHeader")
    }

    @ViewBuilder private var cronScheduleControls: some View {
        DesktopCronScheduleSwitch(workspace: workspace, row: row, connection: connection)
        let action = ResourceMutation.configureCronSchedule
        let blocked = workspace.cronScheduleChangeBlock(for: row, in: connection)
        Button { workspace.presentResourceMutation(action, for: row) } label: {
            Label(action.title + "…", systemImage: action.icon)
        }
        .buttonStyle(.bordered)
        .disabled(blocked != nil)
        .help(blocked ?? action.title)
        .accessibilityIdentifier("desktopCronConfigureCadence")
        if isListSelection {
            Button { workspace.presentResourceMutation(.triggerCronJob, for: row) } label: {
                Label(studioText("立即执行…"), systemImage: ResourceMutation.triggerCronJob.icon)
            }
            .buttonStyle(.bordered)
            .tint(palette.reference)
            .disabled(workspace.readOnly || row.reference.uid == nil || workspace.resourceMutation != nil)
            .accessibilityIdentifier("desktopCronJobRunNow")
        }
    }

    private func cronTimeSummary(_ timing: DesktopCronJobTiming) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 146), alignment: .topLeading)], spacing: 6) {
            DesktopCronNextTime(timing: timing, time: batchDisplayTime, compact: false,
                               unverified: workspace.unverifiedCronSchedules.contains(row.reference))
            DesktopCronRecentTime(latest: cronHistory?.latest(for: timing), time: batchDisplayTime,
                                  compact: false, issue: cronHistoryIssue)
                .accessibilityIdentifier("desktopCronJobLastStart")
        }
    }

    private enum BatchAnchor: Hashable { case relations, events, raw }

    private var batchOverview: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let timing = row.cronTiming {
                        if case .job(let latest) = cronHistory?.latest(for: timing), latest.batchStatus != .succeeded {
                            if latest.batchStatus == .failed || latest.jobRun?.failureTarget == true {
                                batchFailure(latest, latestRun: true)
                            } else {
                                cronRunLink(latest)
                            }
                        }
                        workloadSection(.parameters, title: "调度设置", symbol: "calendar") { cronSettings(timing) }
                        DesktopCronLogTracking(archive: workbench.batchLogArchive, cron: row.reference, connection: connection)
                        if case .cronJob(let schedule) = row.workloadDetails { cronRetention(schedule) }
                        workloadSection(.history, title: "执行记录", symbol: "clock.arrow.circlepath") { cronRuns }
                            .id(BatchAnchor.relations)
                            .accessibilityIdentifier("desktopBatchRunHistory")
                    } else if let job = row.jobRun {
                        if row.batchStatus == .failed || (row.batchStatus != .succeeded && job.failureTarget) {
                            batchFailure(row, latestRun: false)
                        }
                        jobExecutionTime(job)
                        workloadSection(.relations, title: "关联 Pods", symbol: "shippingbox") { batchPodLinks }
                            .id(BatchAnchor.relations)
                            .accessibilityIdentifier("desktopBatchPods")
                        workloadSection(.parameters, title: "来源及配置", symbol: "point.3.connected.trianglepath.dotted") {
                            field(studioText("来源"), row.jobSource)
                            if let owner = row.owner {
                                resourceLink(studioText(owner.kind == .cronjobs ? "上级 CronJob" : "上级资源"), target: owner)
                            }
                            if let images = nonemptyList(job.images) { field(studioText("容器镜像"), images) }
                        }
                    }
                    batchTroubleshooting
                    batchEvents.id(BatchAnchor.events)
                    if !row.labels.isEmpty || !row.annotations.isEmpty {
                        workloadSection(.metadata, title: "标签与注解", symbol: "tag") {
                            metadataFields("Labels", row.labels)
                            metadataFields("Annotations", row.annotations)
                        }
                    }
                    batchRawOutput.id(BatchAnchor.raw)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background { workloadScrollTracker(contentReady: request.usesBatchRuns
                    ? cronHistory != nil || cronHistoryIssue != nil : loaded?.request == request) }
            }
            .accessibilityIdentifier("desktopBatchInspectorDetails")
            .onChange(of: workspace.inspectorTab, initial: true) { _, target in
                switch target {
                case .events:
                    workloadState.openSections.insert(.events)
                    proxy.scrollTo(BatchAnchor.events, anchor: .top)
                case .relations:
                    workloadState.openSections.insert(row.reference.kind == .cronjobs ? .history : .relations)
                    proxy.scrollTo(BatchAnchor.relations, anchor: .top)
                case .yaml, .describe:
                    workloadState.output = target
                    workloadState.openSections.insert(.raw)
                    proxy.scrollTo(BatchAnchor.raw, anchor: .top)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    private func cronSettings(_ timing: DesktopCronJobTiming) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !timing.expression.isEmpty { field(studioText("调度表达式"), timing.expression).monospaced() }
            field(studioText("调度时区"), timing.timeZoneName ?? studioText("控制器本地时区"))
            if case .cronJob(let schedule) = row.workloadDetails {
                field(studioText("运行中 Job"), (schedule.active ?? 0).formatted()).monospacedDigit()
                field(studioText("并发策略"), schedule.concurrencyPolicy ?? "Allow")
                field(studioText("允许延迟启动"), schedule.startingDeadline.map { studioText("\($0.formatted()) 秒") }
                      ?? studioText("未设置"))
                if let successful = schedule.lastSuccessful {
                    field(studioText("最近一次成功"), batchDisplayTime.full(successful)).monospacedDigit()
                }
            }
            if let scheduled = timing.lastScheduled {
                field(studioText("最近一次调度"), batchDisplayTime.full(scheduled))
                    .monospacedDigit().accessibilityIdentifier("desktopCronJobLastSchedule")
            }
        }
    }

    private func cronRetention(_ schedule: DesktopWorkloadDetails.Schedule) -> some View {
        let history = cronHistory
        return VStack(alignment: .leading, spacing: 7) {
            sectionTitle(studioText("历史保留"), symbol: "archivebox")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), alignment: .topLeading)], spacing: 7) {
                retentionCard(.succeeded, count: history?.succeededCount, limit: schedule.successfulHistoryLimit)
                retentionCard(.failed, count: history?.failedCount, limit: schedule.failedHistoryLimit)
            }
            if let ttl = schedule.historyTTL {
                Text(studioText("模板设置了完成后 \(ttl.formatted()) 秒清理，实际保留数量可能低于上限。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("desktopCronHistoryRetention")
    }

    private func retentionCard(_ status: DesktopBatchStatus, count: Int?, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(status.title, systemImage: status.symbol).font(.caption.weight(.medium))
                .foregroundStyle(status.color(palette))
            Text(count.map { studioText("\($0.formatted()) 条可见") }
                 ?? studioText(cronHistoryIssue == nil ? "正在读取…" : "数量不可用"))
                .font(.callout.weight(.semibold)).monospacedDigit()
            Text(limit == 0 ? studioText("上限 0 · 不保留") : studioText("上限 \(limit.formatted()) 条"))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        .background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopCronRetention-" + status.rawValue)
    }

    private var cronHistory: DesktopResourceRelations.CronJobRunHistory? {
        if request.usesBatchRuns { return workspace.batchRunHistory(for: row.reference, in: connection) }
        guard let content = activeContent, !content.isPreview, content.request.lastCronSchedule == row.cronTiming?.lastScheduled else {
            return nil
        }
        return content.cronJobRunHistory
    }

    private var cronHistoryIssue: String? {
        request.usesBatchRuns ? workspace.batchJobHistoryIssue : activeContent?.error
    }

    @ViewBuilder private var cronRuns: some View {
        if let history = cronHistory {
            if history.runs.isEmpty { Text(studioText("暂无保留的执行记录")).foregroundStyle(.secondary) }
            ForEach(history.runs) { cronRunLink($0) }
        } else if let issue = cronHistoryIssue {
            errorLabel(issue)
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        }
        DesktopCronArchivedRuns(archive: workbench.batchLogArchive, cron: row.reference, connection: connection,
                                liveUIDs: Set(cronHistory?.runs.compactMap(\.reference.uid) ?? [])) { batchArchiveRun = $0 }
    }

    private func openCronRun(_ run: DesktopResourceRow, events: Bool = false) {
        workspace.inspectRelation(run.reference, from: row.reference, in: connection)
        if events && workspace.relationInspection?.target == run.reference {
            workspace.inspectorTab = .events
        }
    }

    private func cronRunLink(_ run: DesktopResourceRow) -> some View {
        let started = run.jobRun?.started
        let time = started ?? DesktopCronJobTiming.timestamp(run.created)
        let detail = time.map { (started == nil ? studioText("创建于") + " " : "") + batchDisplayTime.full($0) }
        return Button { openCronRun(run) } label: {
            HStack(spacing: 8) {
                if let status = run.batchStatus { DesktopBatchStatusGlyph(status: status, showsTitle: true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text([run.jobSource, detail].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 3)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                    .accessibilityHidden(true)
            }
            .padding(8).background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(run.name)
        .accessibilityIdentifier("desktopBatchRun-" + run.id)
    }

    private func batchFailure(_ run: DesktopResourceRow, latestRun: Bool) -> some View {
        let failed = run.batchStatus == .failed
        let tint = failed ? palette.critical : palette.warning
        let title: StudioMessage = failed ? (latestRun ? "最近执行失败" : "Job 失败") : "失败收尾中"
        let reason = run.jobRun?.failureReason
        let message = run.jobRun?.failureMessage
        return VStack(alignment: .leading, spacing: 6) {
            Label(studioText(title), systemImage: failed ? "xmark.octagon" : "exclamationmark.triangle")
                .font(.callout.weight(.semibold)).foregroundStyle(tint)
            if latestRun {
                Text(run.name).font(.callout.weight(.medium)).textSelection(.enabled)
            }
            if let guidance = DesktopBatchTroubleshooting.job(reason: reason, message: message) { batchGuidance(guidance) }
            if let reason, !reason.isEmpty { Text(reason).font(.callout.monospaced()).textSelection(.enabled) }
            if let message, !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            if reason?.isEmpty != false && message?.isEmpty != false {
                Text(studioText("控制器未提供失败原因")).font(.callout).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { batchFailureActions(run, latestRun: latestRun) }.fixedSize()
                VStack(alignment: .leading, spacing: 5) { batchFailureActions(run, latestRun: latestRun) }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 8))
        .accessibilityIdentifier(latestRun ? "desktopCronLatestJobFailure" : "desktopBatchJobFailure")
    }

    private var batchTroubleshooting: some View {
        let cron = row.reference.kind == .cronjobs
        let topics = cron ? DesktopBatchTroubleshooting.scheduleTopics : DesktopBatchTroubleshooting.jobTopics
        return workloadSection(.troubleshooting, title: cron ? "调度排查" : "执行失败排查", symbol: "wrench.and.screwdriver") {
            ForEach(topics, id: \.self) { topic in
                batchGuidance(topic)
            }
            Button(studioText(cron ? "查看 CronJob 事件" : "查看 Job 事件")) { workspace.inspectorTab = .events }
                .buttonStyle(.link)
        }
        .accessibilityIdentifier("desktopBatchTroubleshooting")
    }

    private func batchGuidance(_ topic: DesktopBatchTroubleshooting) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText(topic.title)).font(.caption.weight(.semibold))
            VStack(alignment: .leading, spacing: 3) {
                Text(studioText(topic.resolution))
                if let prevention = topic.prevention { Text(studioText(prevention)) }
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier(topic == .clusterAlreadyExists ? "desktopBatchClusterAlreadyExists" : "desktopBatchGuidance")
    }

    @ViewBuilder private func batchFailureActions(_ run: DesktopResourceRow, latestRun: Bool) -> some View {
        if latestRun {
            Button(studioText("查看 Job")) { openCronRun(run) }
            Button(studioText("查看该 Job 的事件")) { openCronRun(run, events: true) }
        } else {
            Button(studioText("查看事件")) { workspace.inspectorTab = .events }
            Button(studioText("关联 Pods")) { workspace.inspectorTab = .relations }
        }
    }

    @ViewBuilder private var batchPodLinks: some View {
        DesktopBatchJobArchiveLink(archive: workbench.batchLogArchive, job: row.reference, connection: connection) {
            batchArchiveRun = $0
        }
        if let content = activeContent, content.request.jobPods {
            if let issue = content.jobPodsError { errorLabel(issue) }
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

    private var batchEvents: some View {
        @Bindable var state = workloadState
        return workloadSection(.events, title: row.reference.kind == .cronjobs ? "CronJob 事件" : "Job 事件",
                               symbol: "clock.arrow.circlepath") {
            inlineEventTimeline(warningsOnly: $state.warningsOnly, expandedEvents: $state.expandedEvents)
        }
    }

    private var batchRawOutput: some View {
        @Bindable var state = workloadState
        return workloadSection(.raw, title: "原始输出", symbol: "doc.text") {
            formatPicker(tabs: [.yaml, .describe], selection: $state.output, identifier: "desktopInspectorOutputFormat")
            if state.openSections.contains(.raw) {
                DesktopInspectorRawOutput(connection: connection, target: row.reference, format: state.output,
                                          revision: request.revision, inventoryIdentity: request.inventoryIdentity,
                                          isAuthorized: workspace.inventoryAccess.authenticationIssue == nil, copy: copy)
                    .frame(height: 280, alignment: .topLeading)
            }
        }
    }

    @ViewBuilder private func emptyInventory(_ title: StudioMessage, preview: Bool) -> some View {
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

    private var canEditIngress: Bool {
        isListSelection && !workspace.readOnly && !workbench.isReadOnly(connection) && row.reference.uid != nil
    }

    private func editIngress(_ focus: IngressEditFocus) {
        guard canEditIngress else { return }
        workspace.presentResourceMutation(.editIngress, for: row, ingressFocus: focus)
    }

    private var ingressHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(palette.network)
                    .frame(width: 40, height: 40)
                    .background(palette.network.opacity(0.14), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ingress / " + row.namespace).font(.caption.weight(.medium))
                        .foregroundStyle(palette.network)
                        .lineLimit(1).truncationMode(.middle).help(connection.context.name)
                    resourceTitle
                }
                Spacer(minLength: 0)
                locateResourceButton
                if isListSelection { resourceActions }
            }
            HStack(spacing: 6) {
                ingressBadge(row.ingress?.className ?? studioText("未指定 Class"), symbol: "square.stack.3d.up", color: palette.configuration)
                if let address = row.ingressAddresses.first {
                    ingressBadge(address, symbol: "network", color: palette.positive)
                } else {
                    ingressBadge(studioText("等待分配"), symbol: "clock", color: palette.warning)
                }
            }
            if !row.labels.isEmpty {
                HStack(spacing: 6) {
                    ForEach(row.labels.keys.sorted().prefix(2), id: \.self) { key in
                        ingressBadge(key + "=" + (row.labels[key] ?? ""), symbol: "tag", color: palette.reference)
                    }
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopIngressInspectorHeader")
    }

    private func ingressBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color.opacity(0.11), in: .rect(cornerRadius: 5))
            .help(title)
    }

    private var serviceHeader: some View {
        let type = row.service?.displayType ?? row.status
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: DesktopResourceKind.services.symbol)
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(palette.network)
                .frame(width: 34, height: 34)
                .background(palette.network.opacity(0.14), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Service / " + row.namespace)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(row.namespace)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { resourceTitle; serviceTypeBadge(type) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { resourceTitle; serviceTypeBadge(type) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            locateResourceButton
            if isListSelection { resourceActions }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopServiceInspectorHeader")
    }

    @ViewBuilder private func serviceTypeBadge(_ type: String) -> some View {
        if !type.isEmpty {
            Text(type).font(.caption.weight(.medium)).foregroundStyle(palette.network)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(palette.network.opacity(0.11), in: .rect(cornerRadius: 5))
        }
    }

    private var serviceOverview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let details = row.service {
                    serviceAddresses(details)
                    servicePorts(details)
                    serviceBackends(details)
                }
                metadata("Labels", row.labels)
                metadata("Annotations", row.annotations)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopServiceInspectorDetails")
    }

    private func servicePanel<Panel: View>(
        _ title: String, symbol: String, identifier: String, status: DesktopServiceEndpointStatus? = nil,
        @ViewBuilder content: () -> Panel
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                sectionTitle(title, symbol: symbol)
                Spacer(minLength: 0)
                if let status { status }
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private func serviceAddresses(_ details: DesktopServiceDetails) -> some View {
        servicePanel(studioText("访问地址"), symbol: "globe", identifier: "desktopServiceAddresses") {
            let columnCount = width >= 365 ? 2 : 1
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: columnCount),
                      alignment: .leading, spacing: 8) {
                if details.kind == .loadBalancer {
                    serviceAddress(studioText("负载均衡地址"), details.loadBalancerAddresses,
                                   empty: studioText("等待分配"), emptyColor: palette.warning)
                }
                if details.kind != .externalName {
                    serviceAddress("ClusterIP", details.clusterIPs)
                }
                if !row.namespace.isEmpty {
                    // Use a cluster DNS search name so custom cluster domains do not appear as cluster.local.
                    serviceAddress(studioText("集群内 DNS"), [row.name + "." + row.namespace + ".svc"])
                }
                if details.kind == .externalName {
                    serviceAddress(studioText("DNS 别名目标"), [details.externalName].compactMap { $0 })
                }
                if !details.externalIPs.isEmpty {
                    serviceAddress(studioText("额外外部 IP"), details.externalIPs)
                }
                if details.kind == .nodePort {
                    let ports = details.ports.compactMap(\.nodePort)
                    if !ports.isEmpty {
                        serviceAddress(studioText("节点访问方式"), ports.map { studioText("节点 IP") + ":" + String($0) })
                    }
                }
            }
        }
    }

    private func serviceAddress(_ title: String, _ values: [String], empty: String = "—", emptyColor: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if values.isEmpty {
                Text(empty).font(.callout).foregroundStyle(emptyColor ?? palette.muted)
            } else {
                ForEach(values.indices, id: \.self) { index in
                    Text(values[index]).font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func servicePorts(_ details: DesktopServiceDetails) -> some View {
        let hasNodePort = details.ports.contains { $0.nodePort != nil }
        return servicePanel(studioText("端口映射"), symbol: "arrow.left.arrow.right", identifier: "desktopServicePorts") {
            if details.ports.isEmpty {
                Text(studioText("未配置端口")).font(.callout).foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 7, verticalSpacing: 6) {
                    GridRow(alignment: .top) {
                        servicePortCell(studioText("名称"))
                        servicePortCell("Service Port")
                        servicePortCell("Target Port")
                        servicePortCell(studioText("协议"))
                        if hasNodePort { servicePortCell("NodePort") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ForEach(details.ports.indices, id: \.self) { index in
                        let port = details.ports[index]
                        Divider().gridCellUnsizedAxes(.horizontal)
                        GridRow(alignment: .top) {
                            servicePortCell(port.name ?? "—")
                            servicePortCell(String(port.number))
                            servicePortCell(port.target)
                            servicePortCell(port.protocolName)
                            if hasNodePort { servicePortCell(port.nodePort.map(String.init) ?? "—") }
                        }
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(servicePortAccessibilityLabel(port))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func servicePortCell(_ value: String) -> some View {
        Text(value).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func servicePortAccessibilityLabel(_ port: DesktopServiceDetails.Port) -> String {
        [port.name, "Service Port \(port.number)", "Target Port \(port.target)", port.protocolName,
         port.nodePort.map { "NodePort \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }

    private func serviceBackends(_ details: DesktopServiceDetails) -> some View {
        let alias = details.kind == .externalName
        let content = activeContent
        let status = DesktopServiceEndpointStatus(readiness: content?.serviceEndpoints.map(DesktopResourceRelations.EndpointReadiness.init),
                                                  alias: alias)
        return servicePanel(studioText("后端端点"), symbol: "server.rack", identifier: "desktopServiceEndpoints", status: status) {
            if alias {
                Text(studioText("ExternalName 通过 DNS 别名访问。")).font(.callout).foregroundStyle(.secondary)
            } else {
                if let error = content?.serviceEndpointsError { errorLabel(error) }
                if let endpoints = content?.serviceEndpoints {
                    if endpoints.isEmpty {
                        Text(studioText("当前没有后端端点。")).font(.callout).foregroundStyle(.secondary)
                    }
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(endpoints) { endpoint in serviceEndpointRow(endpoint) }
                    }
                } else if content?.serviceEndpointsError == nil {
                    ProgressView(studioText("正在读取端点…")).controlSize(.small)
                }
                Divider()
                serviceSelectors
            }
        }
    }

    private func serviceEndpointRow(_ endpoint: DesktopResourceRelations.ServiceEndpoint) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if let pod = endpoint.pod { resourceLinkValue(pod) }
                Text(endpoint.address).font(.callout.monospaced())
                    .foregroundStyle(endpoint.pod == nil ? palette.ink : palette.muted)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 2)
            DesktopServiceEndpointStatus(label: studioText(endpoint.ready ? "已就绪" : "未就绪"), warning: !endpoint.ready)
                .fixedSize()
        }
        .padding(.vertical, 2)
    }

    private var serviceSelectors: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(studioText("选择器")).font(.caption).foregroundStyle(.secondary)
            if row.serviceSelector.isEmpty {
                Text(studioText("未配置")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(row.serviceSelector.keys.sorted(), id: \.self) { key in
                Text(key + "=" + (row.serviceSelector[key] ?? ""))
                    .font(.caption.monospaced()).foregroundStyle(palette.network)
                    .textSelection(.enabled)
            }
        }
    }

    private var ingressOverview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let ingress = row.ingress {
                    ingressRoutes(ingress)
                    HStack(spacing: 7) {
                        Label(studioText("默认后端"), systemImage: "arrow.turn.down.right")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(ingress.defaultBackend?.title ?? studioText("未配置")).font(.caption.monospaced())
                            .lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if canEditIngress {
                            Button(studioText("配置")) { editIngress(.controller) }
                                .controlSize(.small)
                                .accessibilityIdentifier("desktopIngressConfigureDefault")
                        }
                    }
                } else {
                    Text(studioText("暂无 Ingress 路由数据")).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopIngressInspectorDetails")
    }

    private func ingressRoutes(_ ingress: IngressConfiguration) -> some View {
        let query = ingressQuery.trimmed
        let filtered = ingress.rules.filter { rule in
            let bindings = ingress.bindings(for: rule.host)
            return (!ingressTLSOnly || !bindings.isEmpty) && (query.isEmpty ||
                [rule.hostTitle, rule.path, rule.pathType, rule.backend?.title ?? "",
                 bindings.map(\.secretTitle).joined(separator: " ")]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
        let groups = IngressConfiguration.grouped(filtered)
        let firstHost = groups.first?.id
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                sectionTitle(studioText("路由规则"), symbol: "arrow.triangle.branch")
                Text("\(filtered.count)/\(ingress.rules.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if canEditIngress {
                    Button { editIngress(.newRule) } label: {
                        Label(studioText("新增规则"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent).tint(palette.configuration).controlSize(.small)
                    .accessibilityIdentifier("desktopIngressAddRule")
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(studioText("筛选 Host、路径或 Service"), text: $ingressQuery)
                    .textFieldStyle(.plain)
                if !ingressQuery.isEmpty {
                    Button { ingressQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("清除搜索"))
                }
                Toggle(studioText("仅 TLS"), isOn: $ingressTLSOnly)
                    .toggleStyle(.button).controlSize(.small).tint(palette.configuration)
            }
            .padding(8)
            .background(palette.well, in: .rect(cornerRadius: 7))
            if groups.isEmpty {
                Text(ingress.rules.isEmpty ? studioText("没有 Host 路由") : studioText("没有符合当前筛选的路由"))
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ForEach(groups) { group in
                    ingressHostGroup(group, bindings: ingress.bindings(for: group.id), initiallyOpen: group.id == firstHost)
                }
            }
        }
        .onChange(of: query) { ingressHostExpansion = [:] }
        .accessibilityIdentifier("desktopIngressRoutes")
    }

    private func ingressHostGroup(_ group: IngressConfiguration.HostGroup, bindings: [IngressConfiguration.TLSBinding],
                                  initiallyOpen: Bool) -> some View {
        let expanded = Binding(get: { ingressHostExpansion[group.id] ?? (initiallyOpen || !ingressQuery.trimmed.isEmpty) },
                               set: { ingressHostExpansion[group.id] = $0 })
        return DisclosureGroup(isExpanded: expanded) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.rules) { rule in
                    Divider()
                    ingressRouteRow(rule)
                }
            }
            .padding(.top, 3)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Image(systemName: "globe").foregroundStyle(palette.network)
                    Text(IngressConfiguration.Rule.title(for: group.id))
                        .font(.callout.monospaced().weight(.semibold)).lineLimit(2).truncationMode(.middle)
                        .help(IngressConfiguration.Rule.title(for: group.id))
                    Spacer(minLength: 0)
                    Text(group.rules.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(palette.well, in: Capsule())
                }
                if !bindings.isEmpty {
                    ingressBadge("TLS · " + bindings.map(\.secretTitle).joined(separator: ", "), symbol: "lock.fill", color: palette.positive)
                } else {
                    Text(studioText("无显式 TLS 绑定")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border, lineWidth: 1))
    }

    private func ingressRouteRow(_ rule: IngressConfiguration.Rule) -> some View {
        HStack(alignment: .center, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    ingressRoutePath(rule).fixedSize()
                    ingressRouteBackend(rule).fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    ingressRoutePath(rule)
                    ingressRouteBackend(rule)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy(rule.address) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(studioText("复制路由"))
                .accessibilityLabel(studioText("复制路由") + " " + rule.address)
            if canEditIngress {
                Button { editIngress(.rule(rule)) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).foregroundStyle(palette.configuration)
                    .help(studioText("编辑路由规则"))
                    .accessibilityLabel(studioText("编辑路由规则") + " " + rule.address)
                    .accessibilityIdentifier("desktopIngressEditRule")
            }
        }
        .padding(.vertical, 8)
        .padding(.leading, 16)
    }

    private func ingressRoutePath(_ rule: IngressConfiguration.Rule) -> some View {
        HStack(spacing: 6) {
            Text(rule.pathTitle).font(.callout.monospaced().weight(.medium))
                .lineLimit(2).truncationMode(.middle).help(rule.pathTitle)
            Text(rule.pathType).font(.caption2.weight(.medium))
                .foregroundStyle(rule.pathType == "Exact" ? palette.configuration : palette.reference)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background((rule.pathType == "Exact" ? palette.configuration : palette.reference).opacity(0.11),
                            in: .rect(cornerRadius: 4))
        }
    }

    @ViewBuilder private func ingressRouteBackend(_ rule: IngressConfiguration.Rule) -> some View {
        if let backend = rule.backend {
            HStack(spacing: 5) {
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                if let service = backend.serviceName, workspace.showsResource(.services) {
                    Button {
                        workspace.inspectRelation(.init(kind: .services, name: service, namespace: row.namespace, uid: nil),
                                                  from: row.reference, in: connection)
                    } label: {
                        Text(service).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                    }
                    .buttonStyle(.link).tint(palette.network).help(service)
                } else {
                    Text(backend.serviceName ?? backend.title).font(.callout.monospaced()).foregroundStyle(palette.network)
                        .lineLimit(2).truncationMode(.middle).help(backend.title)
                }
                if let port = backend.port {
                    Text(port.text).font(.caption.monospaced()).padding(.horizontal, 4)
                        .background(palette.well, in: .rect(cornerRadius: 4))
                }
            }
        } else {
            Label(studioText("未配置后端"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(palette.warning)
        }
    }

    private var ingressSettingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let ingress = row.ingress {
                    podSection(studioText("控制器与默认后端"), symbol: "slider.horizontal.3") {
                        LabeledContent("IngressClass", value: ingress.className ?? studioText("未指定"))
                        LabeledContent(studioText("默认后端"), value: ingress.defaultBackend?.title ?? studioText("未配置"))
                        if canEditIngress {
                            Button(studioText("编辑配置")) { editIngress(.controller) }
                                .controlSize(.small)
                                .accessibilityIdentifier("desktopIngressEditConfiguration")
                        }
                    }
                    podSection(studioText("TLS 绑定"), symbol: "lock.fill") {
                        if ingress.tls.isEmpty {
                            Text(studioText("未配置 TLS 绑定")).font(.callout).foregroundStyle(.secondary)
                        }
                        ForEach(ingress.tls) { binding in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    ingressBadge(binding.secretTitle, symbol: "lock.fill", color: palette.positive)
                                    Text(binding.hostTitle).font(.caption.monospaced()).textSelection(.enabled)
                                }
                                Spacer(minLength: 0)
                                if canEditIngress {
                                    Button(studioText("编辑")) { editIngress(.tls(binding)) }
                                        .controlSize(.small)
                                        .accessibilityIdentifier("desktopIngressEditTLS")
                                }
                            }
                        }
                        if canEditIngress {
                            Button { editIngress(.newTLS) } label: {
                                Label(studioText("添加绑定"), systemImage: "plus")
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("desktopIngressAddTLS")
                        }
                    }
                }
                podSection(studioText("入口地址"), symbol: "network") {
                    LabeledContent("LoadBalancer") {
                        Text(row.ingressAddresses.isEmpty ? studioText("等待分配") : row.ingressAddresses.joined(separator: ", "))
                            .font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
                if !row.labels.isEmpty || !row.annotations.isEmpty {
                    podSection(studioText("标签与注解"), symbol: "tag") {
                        metadataFields("Labels", row.labels)
                        metadataFields("Annotations", row.annotations)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopIngressSettings")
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
        podSection(studioText("管理的 ReplicaSet"), symbol: "point.3.connected.trianglepath.dotted") {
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
        .accessibilityIdentifier("desktopReplicaSetController")
    }

    private func workloadPodsSection(preview: Bool = true) -> some View {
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

    private func jobDuration(_ job: DesktopWorkloadDetails.JobRun) -> String? {
        guard let start = job.started, let finish = job.finished, finish >= start else { return nil }
        return Duration.seconds(finish.timeIntervalSince(start))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }

    private func jobExecutionTime(_ job: DesktopWorkloadDetails.JobRun) -> some View {
        workloadFacts(studioText("执行时间"), symbol: "clock", fields: [
            (studioText("开始时间"), job.started.map(batchDisplayTime.full) ?? studioText("启动时间未记录")),
            (studioText("完成时间"), job.finished.map(batchDisplayTime.full) ?? "—"),
            (studioText("持续时间"), jobDuration(job) ?? "—")
        ])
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
            if workspace.canOpenLog(row) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { containerLogActions(container) }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { containerLogActions(container) }
                }
                .buttonStyle(.link)
            }
            if isListSelection && !workspace.readOnly { containerActions(container) }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func containerLogActions(_ container: PodResult.Container) -> some View {
        Button(studioText("查看日志")) { workspace.openLog(row, container: container.name) }
            .accessibilityIdentifier("desktopInspectorContainerLog-\(container.name)")
        if container.restarts > 0 {
            Button(studioText("查看上次日志")) { workspace.openLog(row, container: container.name, previous: true) }
                .accessibilityIdentifier("desktopInspectorContainerPreviousLog-\(container.name)")
        }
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

    private var relations: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isListSelection {
                    Button { workspace.openXRay(row) } label: {
                        Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("desktopOpenXRay")
                }
                if row.reference.kind == .replicasets {
                    replicaController
                    workloadPodsSection(preview: false)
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
                        return true
                    }
                    relationGroups(links)
                } else if !row.reference.kind.hasReplicaWorkbench {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background { replicaScrollTracker }
        }
        .accessibilityIdentifier("desktopRelations")
    }

    @ViewBuilder private var replicaScrollTracker: some View {
        if row.reference.kind == .replicasets {
            workloadScrollTracker(contentReady: activeContent.map { !$0.isPreview || $0.error != nil } ?? false)
        }
    }

    private func workloadScrollTracker(contentReady: Bool) -> some View {
        let state = workloadState
        let tab = self.tab
        return DesktopResourceScrollTracker(offset: state.scrollOffsets[tab], ready: contentReady, canClampOffset: true,
                                            findsNearbyTable: false) { offset in
            workspace.saveWorkloadInspectorScroll(offset, tab: tab, state: state)
        }
    }

    private func relationGroups(_ links: [DesktopResourceRelation]) -> some View {
        let groups = Dictionary(grouping: links, by: \.label)
        return ForEach(groups.keys.sorted {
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
                                                          lineLimit: Int? = 2,
                                                          @ViewBuilder trailing: () -> Trailing) -> some View {
        let linksEnabled = workspace.showsResource(target.kind)
        let details = HStack(alignment: .center, spacing: 8) {
            Image(systemName: target.kind.symbol).foregroundStyle(color).frame(width: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).font(.callout.weight(.medium))
                    .lineLimit(lineLimit).truncationMode(.middle).help(target.name)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(lineLimit).truncationMode(.middle)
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

    private func eventTimelineItem(_ event: DesktopResourceRow, allowNavigation: Bool,
                                   expansion: Binding<Set<DesktopResourceRow.ID>>? = nil,
                                   showsMessage: Bool = false) -> some View {
        let expansion = expansion ?? $expandedEvents
        let detail = event.eventDetail
        let message = detail?.message ?? event.summary
        let time = detail?.lastObserved?.formatted(date: .abbreviated, time: .standard) ?? event.created
        let metadata = [
            time,
            detail?.count.map { studioText("发生 \($0.formatted()) 次") } ?? "",
            detail?.source ?? ""
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        let status = StudioStatusLabel(event.presentationStatus, prominent: true).font(.caption.weight(.medium))
        let title = Text(event.name).font(.callout.weight(.semibold)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)

        return VStack(alignment: .leading, spacing: 6) {
            if showsMessage {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { status; title }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { status; title }
                }
            } else {
                status
                title
            }
            if let detail, !detail.targetName.isEmpty, !showsMessage || detail.target?.uid != row.reference.uid {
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
            if isBatchWorkload,
               let topic = DesktopBatchTroubleshooting.event(reason: detail?.reason, message: message, for: row.reference.kind) {
                batchGuidance(topic)
            }
            if !message.isEmpty && showsMessage {
                Text(message).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !message.isEmpty {
                DisclosureGroup(isExpanded: Binding(get: { expansion.wrappedValue.contains(event.id) }, set: {
                    if $0 { expansion.wrappedValue.insert(event.id) }
                    else { expansion.wrappedValue.remove(event.id) }
                })) {
                    Text(message).font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                } label: {
                    if expansion.wrappedValue.contains(event.id) {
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

    @ViewBuilder private var configurationData: some View {
        if let content = activeContent {
            let items = configurationRows(in: content)
            if let error = content.error, inlineConfiguration == nil {
                ScrollView { errorLabel(error).padding(12) }
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    ContentUnavailableView(studioText("没有数据键。"), systemImage: isSecret ? "key" : "doc")
                    configurationAddButton
                }
                .padding(12)
            } else {
                let query = configurationQuery.trimmed
                let rows = items.filter { configurationKeyMatches($0.id, query: query) }
                let groups = Set(items.map { $0.id.section }).count > 1
                VStack(alignment: .leading, spacing: 8) {
                    configurationDataControls(total: items.count, matches: rows.count, filtering: !query.isEmpty)
                    if let error = content.error { errorLabel(error) }
                    if rows.isEmpty {
                        ContentUnavailableView(studioText("没有匹配的键名"), systemImage: "magnifyingglass")
                    } else if configurationMode == .table {
                        configurationTable(rows, groups: groups)
                    } else if let current = rows.first(where: { $0.id == configurationKey }) ?? rows.first {
                        configurationSplitView(rows, selected: current, isSecret: isSecret)
                    }
                }
                .padding(Self.configurationInset)
                .tint(configurationAppearance.kindColor)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
    }

    private func configurationRows(in content: Content) -> [ConfigurationDataRow] {
        guard let draft = inlineConfiguration,
              !content.configurationRows.contains(where: { $0.id == draft.key }) else { return content.configurationRows }
        let entry = ConfigurationEntry(section: draft.key.section, format: .text, key: draft.key.name, value: draft.original)
        return content.configurationRows + [.init(entry: entry)]
    }

    private func configurationDataControls(total: Int, matches: Int, filtering: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(filtering ? studioText("匹配 \(matches.formatted())/\(total.formatted())") : studioText("\(total.formatted()) 个键"))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if total > 1 {
                    Picker(studioText("数据视图"), selection: Binding(get: { configurationMode }, set: { mode in
                        if configurationMode != mode { hideSecretValue() }
                        configurationMode = mode
                    })) {
                        ForEach(ConfigurationDataMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .disabled(inlineConfiguration != nil)
                    .accessibilityIdentifier("desktopConfigurationDataMode")
                }
                configurationAddButton
            }
            if total > 1 || filtering {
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
                .disabled(inlineConfiguration != nil)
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
            .disabled(!canEditConfiguration || inlineConfiguration != nil)
            .accessibilityIdentifier("desktopConfigurationAddKey")
        }
    }

    private static let configurationInset: CGFloat = 12
    private static let configurationRowInset: CGFloat = 9
    private static let configurationColumnDividerWidth: CGFloat = 16
    private static let configurationActionSpacing: CGFloat = 8
    private static let configurationMinimumKeyWidth: CGFloat = 100
    private static let configurationMinimumValueWidth: CGFloat = 110
    private static let configurationKeyIconWidth: CGFloat = 16
    private static let configurationKeyIconSpacing: CGFloat = 5

    private var configurationTableContentWidth: CGFloat {
        max(0, width - 2 * (Self.configurationInset + Self.configurationRowInset))
    }
    private var configurationActionColumnWidth: CGFloat { isSecret ? 216 : 128 }
    private var compactConfigurationRows: Bool {
        configurationTableContentWidth < Self.configurationMinimumKeyWidth + Self.configurationColumnDividerWidth
            + Self.configurationMinimumValueWidth + configurationActionColumnWidth + Self.configurationActionSpacing
    }
    private var configurationKeyWidthLimits: ClosedRange<CGFloat> {
        let actionWidth = compactConfigurationRows ? 0 : configurationActionColumnWidth + Self.configurationActionSpacing
        let available = configurationTableContentWidth - Self.configurationColumnDividerWidth
            - Self.configurationMinimumValueWidth - actionWidth
        let maximum = max(0, available)
        return min(Self.configurationMinimumKeyWidth, maximum)...maximum
    }
    private var configurationKeyBaseWidth: CGFloat {
        clampedConfigurationKeyWidth(workspace.preferredConfigurationKeyWidth
            ?? min(220, configurationTableContentWidth * 0.34))
    }
    private var configurationKeyColumnWidth: CGFloat {
        clampedConfigurationKeyWidth(configurationKeyBaseWidth + configurationKeyResizeOffset)
    }
    private var configurationKeyFont: NSFont {
        .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    }

    private func clampedConfigurationKeyWidth(_ value: CGFloat) -> CGFloat {
        let limits = configurationKeyWidthLimits
        return min(max(value, limits.lowerBound), limits.upperBound)
    }

    private func resizeConfigurationKeyColumn(to value: CGFloat) {
        let adjusted = clampedConfigurationKeyWidth(value)
        if adjusted != configurationKeyBaseWidth { workspace.preferredConfigurationKeyWidth = adjusted }
    }

    private func fitConfigurationKeyColumn(to rows: [ConfigurationDataRow]) {
        let attributes: [NSAttributedString.Key: Any] = [.font: configurationKeyFont]
        let longest = rows.lazy.map { ($0.id.name as NSString).size(withAttributes: attributes).width }.max() ?? 0
        // Keep the requested width when the current inspector is too narrow to show it.
        workspace.preferredConfigurationKeyWidth = ceil(longest) + Self.configurationKeyIconWidth
            + Self.configurationKeyIconSpacing + 2
    }

    private func configurationTable(_ rows: [ConfigurationDataRow], groups: Bool) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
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
                    } header: {
                        configurationTableHeader(rows)
                    }
                }
                .background(palette.surface)
                .clipShape(.rect(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.border).allowsHitTesting(false))
            }
            .onAppear {
                if let configurationKey { scroll.scrollTo(configurationKey, anchor: .center) }
            }
            .onChange(of: configurationKey) { _, key in
                if let key { scroll.scrollTo(key, anchor: .center) }
            }
        }
        .accessibilityIdentifier("desktopConfigurationKeyValueTable")
    }

    private func configurationTableHeader(_ rows: [ConfigurationDataRow]) -> some View {
        HStack(spacing: 0) {
            Text(studioText("键名")).frame(width: configurationKeyColumnWidth, alignment: .leading)
            configurationKeyColumnDivider(rows)
            Text(studioText(isSecret ? "值状态" : "值")).frame(maxWidth: .infinity, alignment: .leading)
            if !compactConfigurationRows {
                Spacer(minLength: 0).frame(width: Self.configurationActionSpacing)
                Text(studioText("操作")).frame(width: configurationActionColumnWidth, alignment: .trailing)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(configurationAppearance.kindColor)
        .padding(.horizontal, Self.configurationRowInset).padding(.vertical, 3)
        .background(configurationAppearance.kindColor.opacity(0.11))
        .background(palette.surface)
    }

    private func configurationKeyColumnDivider(_ rows: [ConfigurationDataRow]) -> some View {
        Color.clear
            .frame(width: Self.configurationColumnDividerWidth, height: 24)
            .overlay {
                Rectangle().fill(configurationAppearance.kindColor.opacity(0.45))
                    .frame(width: 1, height: 18).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($configurationKeyResizeOffset) { value, offset, _ in
                        offset = value.translation.width
                    }
                    .onEnded { value in
                        resizeConfigurationKeyColumn(to: configurationKeyBaseWidth + value.translation.width)
                    }
                    .simultaneously(with: TapGesture(count: 2).onEnded { fitConfigurationKeyColumn(to: rows) })
            )
            .help(studioText("拖动调整键名列宽，双击自动适配。"))
            .accessibilityElement()
            .accessibilityLabel(studioText("键名列宽"))
            .accessibilityValue(Int(configurationKeyColumnWidth.rounded()).formatted())
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resizeConfigurationKeyColumn(to: configurationKeyBaseWidth + 20)
                case .decrement: resizeConfigurationKeyColumn(to: configurationKeyBaseWidth - 20)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text(studioText("自动适配键名列宽"))) { fitConfigurationKeyColumn(to: rows) }
            .accessibilityIdentifier("desktopConfigurationKeyColumnResize")
    }

    private func configurationTableRow(_ item: ConfigurationDataRow) -> some View {
        let draft = inlineConfiguration.flatMap { $0.key == item.id ? $0 : nil }
        let revealing = isSecret && secretReveal == SecretReveal(request: request, key: item.id.name)
        let visible = revealing && secretValue != nil
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 0) {
                configurationRowKey(item)
                    .frame(width: configurationKeyColumnWidth, alignment: .leading)
                Spacer(minLength: 0).frame(width: Self.configurationColumnDividerWidth)
                Group {
                    if let draft {
                        inlineConfigurationField(draft)
                    } else if isSecret {
                        Label(studioText(visible ? "当前可见" : "值已隐藏"), systemImage: visible ? "eye" : "lock")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(visible ? palette.network : configurationAppearance.kindColor)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background((visible ? palette.network : configurationAppearance.kindColor).opacity(0.10),
                                        in: .rect(cornerRadius: 4))
                    } else {
                        configurationSummary(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !compactConfigurationRows {
                    Spacer(minLength: 0).frame(width: Self.configurationActionSpacing)
                    configurationRowActions(item, draft: draft)
                        .frame(width: configurationActionColumnWidth, alignment: .trailing)
                }
            }
            if compactConfigurationRows {
                configurationRowActions(item, draft: draft).frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let draft { inlineConfigurationStatus(draft) }
            if item.id == savedConfigurationKey {
                Label(studioText("已保存"), systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(palette.positive)
            }
            if revealing { secretRevealContent }
        }
        .padding(.horizontal, Self.configurationRowInset).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visible ? palette.network.opacity(0.10)
                    : draft != nil || item.id == configurationKey ? configurationAppearance.namespaceColor.opacity(0.10) : .clear)
        .overlay(alignment: .bottom) { Divider() }
        .contextMenu {
            Button(studioText("复制键名")) { copy(item.id.name) }
            if let entry = item.entry {
                Button(studioText("复制")) { copy(entry.value) }
                if entry.supportsInlineEditing {
                    Button(studioText("在弹窗中打开…")) { openConfigurationDocument(entry) }
                        .disabled(inlineConfiguration != nil)
                }
            }
            configurationKeyRemovalButton(item.id)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopConfigurationKeyRow")
        .id(item.id)
    }

    private func configurationRowKey(_ item: ConfigurationDataRow) -> some View {
        let symbol = switch item.summary {
        case .hidden: "key"
        case .binary: "01.square"
        default: "doc.text"
        }
        return HStack(alignment: .firstTextBaseline, spacing: Self.configurationKeyIconSpacing) {
            Image(systemName: symbol).frame(width: Self.configurationKeyIconWidth, alignment: .leading)
                .accessibilityHidden(true)
            Text(verbatim: item.id.name)
                .lineLimit(compactConfigurationRows ? 2 : 1)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Font(configurationKeyFont))
        .help(item.id.name)
    }

    private func configurationSummary(_ item: ConfigurationDataRow) -> some View {
        let syntax = item.id.syntax
        let structured = syntax == .yaml || syntax == .json
        let summary: String
        if structured {
            let lines = item.entry.flatMap { entry in entry.value.isEmpty ? nil : entry.value.lazy.filter(\.isNewline).count + 1 }
            summary = [syntax.title, lines.map { studioText("\($0.formatted()) 行") } ?? item.summary.title].joined(separator: " · ")
        } else {
            summary = item.summary.title
        }
        return Text(verbatim: summary)
            .font(.system(.callout, design: structured ? .default : .monospaced))
            .foregroundStyle(structured ? AnyShapeStyle(configurationAppearance.kindColor) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .help(summary)
    }

    private func configurationRowActions(_ item: ConfigurationDataRow, draft: InlineConfiguration?) -> some View {
        HStack(spacing: 5) {
            if let draft {
                Button(studioText("取消")) { inlineConfiguration = nil }.disabled(draft.busy)
                Button(studioText("保存")) { Task { await submitInlineConfiguration() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.busy || draft.needsReload || !draft.changed || !canEditConfiguration)
                    .accessibilityIdentifier("desktopConfigurationInlineSave")
            } else if isSecret {
                secretRevealButton(item.id)
                configurationKeyEditButton(item.id)
            } else if let entry = item.entry {
                if entry.supportsInlineEditing {
                    if isListSelection {
                        Button(studioText("编辑")) { beginInlineConfiguration(entry) }
                            .disabled(!canEditConfiguration || inlineConfiguration != nil)
                            .accessibilityIdentifier("desktopConfigurationInlineEdit")
                    }
                } else {
                    configurationDocumentButton(entry)
                }
            }
            if draft == nil { configurationKeyRemovalButton(item.id, iconOnly: true) }
        }
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func inlineConfigurationField(_ draft: InlineConfiguration) -> some View {
        TextField(studioText("新值"), text: Binding(get: { inlineConfiguration?.value ?? draft.value },
            set: { inlineConfiguration?.value = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.system(.callout, design: .monospaced))
            .autocorrectionDisabled()
            .focused($inlineConfigurationFocused)
            .onAppear { inlineConfigurationFocused = true }
            .disabled(draft.busy)
            .onSubmit { Task { await submitInlineConfiguration() } }
            .accessibilityIdentifier("desktopConfigurationInlineValue")
    }

    private func inlineConfigurationStatus(_ draft: InlineConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(studioText("原值") + " · " + (draft.original.isEmpty ? studioText("空值") : draft.original))
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
            if let failure = draft.failure {
                Label(failure.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
                    .accessibilityIdentifier("desktopConfigurationInlineError")
            }
            if draft.needsReload {
                Button(studioText("重新读取并保留输入")) { Task { await submitInlineConfiguration(.reload) } }
                    .controlSize(.small).disabled(draft.busy || !canEditConfiguration)
            } else if draft.changed {
                Button(studioText("复制修改命令")) { Task { await submitInlineConfiguration(.copy) } }
                    .controlSize(.small).disabled(draft.busy || !canEditConfiguration)
                    .accessibilityIdentifier("desktopConfigurationInlineCopyCommand")
            }
            if draft.busy { ProgressView().controlSize(.small) }
        }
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

    private func configurationEditRequest(for key: ConfigurationKey) -> DesktopConfigurationEdit {
        .init(connection: connection, reference: row.reference, workspaceNamespace: workspace.namespace, action: .changeKey(key))
    }

    private func isCurrentConfigurationEdit(_ edit: DesktopConfigurationEdit) -> Bool {
        guard let reference = edit.reference, canEditConfiguration else { return false }
        return workspace.canEditSelectedConfiguration(reference, in: edit.connection, namespace: edit.workspaceNamespace)
    }

    private func openConfigurationDocument(_ entry: ConfigurationEntry) {
        guard !isSecret, inlineConfiguration == nil else { return }
        savedConfigurationKey = nil
        configurationDocument = .init(edit: configurationEditRequest(for: entry.configurationKey), entry: entry)
    }

    private func beginInlineConfiguration(_ entry: ConfigurationEntry) {
        guard canEditConfiguration, !isSecret, inlineConfiguration == nil, entry.supportsInlineEditing else { return }
        savedConfigurationKey = nil
        let key = entry.configurationKey
        inlineConfiguration = .init(edit: configurationEditRequest(for: key), key: key, original: entry.value, value: entry.value)
    }

    private enum InlineConfigurationAction { case save, reload, copy }

    private func submitInlineConfiguration(_ action: InlineConfigurationAction = .save) async {
        guard let draft = inlineConfiguration, !draft.busy, canEditConfiguration,
              action == .reload ? draft.needsReload : draft.changed && !draft.needsReload,
              let reference = draft.edit.reference, reference.kind == .configmaps,
              let scope = workbench.lookupScope(for: draft.edit.connection.context, namespace: reference.namespace),
              scope.connection == draft.edit.connection else { return }
        let isCurrent = {
            self.inlineConfiguration?.id == draft.id && self.isCurrentConfigurationEdit(draft.edit)
        }
        guard isCurrent() else { return }
        inlineConfiguration?.busy = true
        inlineConfiguration?.failure = nil
        defer { if inlineConfiguration?.id == draft.id { inlineConfiguration?.busy = false } }
        let resource = KubernetesResource(kind: .configMap, name: reference.name)
        do {
            try await workbench.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
            let current = try await workbench.loadConfiguration(resource, in: scope, validate: isCurrent)
            guard current.metadata.uid == reference.uid, let previous = current.data?[draft.key.name] else {
                throw ConfigurationFailure.conflict
            }
            guard current.immutable != true else { throw ConfigurationFailure.immutable }
            if action == .reload {
                inlineConfiguration?.original = previous
                inlineConfiguration?.needsReload = false
                return
            }
            guard previous.utf8.elementsEqual(draft.original.utf8) else { throw ConfigurationFailure.conflict }
            let entry = ConfigurationEntry(section: .data, format: .text, key: draft.key.name, value: draft.value)
            let review = try current.reviewEntry(entry, replacing: draft.key)
            if action == .copy {
                if isCurrent(), let command = review.terminalCommand(in: scope) { workbench.copy(command) }
                return
            }
            _ = try await workbench.saveConfiguration(review, resource: resource, in: scope, validate: isCurrent)
            guard isCurrent() else { return }
            inlineConfiguration = nil
            workspace.configurationDidSave(reference, in: draft.edit.connection, key: draft.key)
        } catch is CancellationError {
            return
        } catch {
            guard inlineConfiguration?.id == draft.id else { return }
            let failure = (error as? ConfigurationFailure) ?? .read
            inlineConfiguration?.failure = failure
            switch failure {
            case .conflict, .uncertainWrite: inlineConfiguration?.needsReload = true
            default: break
            }
        }
    }

    @ViewBuilder private func configurationValue(_ item: ConfigurationDataRow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionTitle(item.id.name, symbol: isSecret ? "key" : "doc.text")
            HStack {
                if let entry = item.entry {
                    Button(studioText("复制")) { copy(entry.value) }
                    configurationDocumentButton(entry)
                    Spacer(minLength: 0)
                    Text(entry.configurationKey.syntax.title).font(.caption).foregroundStyle(.secondary)
                } else {
                    secretRevealButton(item.id)
                    configurationKeyEditButton(item.id)
                }
                configurationKeyRemovalButton(item.id)
            }
            .controlSize(.small)
            if let entry = item.entry {
                DesktopConfigurationValuePreview(entry: entry, wraps: wrapsText)
            } else if secretReveal == SecretReveal(request: request, key: item.id.name) {
                secretRevealContent
            } else {
                Label(studioText("值已隐藏"), systemImage: "lock")
                    .font(.caption).foregroundStyle(configurationAppearance.kindColor)
            }
        }
    }

    private func configurationDocumentButton(_ entry: ConfigurationEntry) -> some View {
        Button(studioText(entry.configurationKey.syntax == .yaml ? "打开 YAML…" : "打开值…")) {
            openConfigurationDocument(entry)
        }
        .disabled(inlineConfiguration != nil)
        .accessibilityIdentifier("desktopConfigurationOpenValue")
    }

    private func secretRevealButton(_ key: ConfigurationKey) -> some View {
        let reveal = SecretReveal(request: request, key: key.name)
        let revealing = secretReveal == reveal
        return Button {
            hideSecretValue()
            if !revealing { secretReveal = reveal }
        } label: {
            Label(studioText(revealing ? "隐藏值" : "显示值"), systemImage: revealing ? "eye.slash" : "eye")
        }
        .disabled(request.resource.uid == nil)
        .accessibilityIdentifier("desktopRevealSecretValue")
    }

    @ViewBuilder private var secretRevealContent: some View {
        if let secretValue {
            VStack(alignment: .leading, spacing: 4) {
                if secretValue.format == .base64 { Text("Base64").font(.caption).foregroundStyle(.secondary) }
                DesktopConfigurationValuePreview(entry: secretValue, wraps: wrapsText)
                    .frame(height: secretValue.value.isEmpty ? 34 : secretValue.value.contains(where: \.isNewline) ? 124 : 54)
            }
        } else if let secretError {
            errorLabel(secretError)
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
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
        if isListSelection && isSecret {
            Button(studioText("替换值…")) {
                hideSecretValue()
                savedConfigurationKey = nil
                workspace.presentConfiguration(row, action: .changeKey(key))
            }
            .disabled(!canEditConfiguration)
            .accessibilityIdentifier("desktopConfigurationEditKey")
        }
    }

    @ViewBuilder private func configurationKeyRemovalButton(_ key: ConfigurationKey, iconOnly: Bool = false) -> some View {
        if isListSelection {
            Button(role: .destructive) {
                guard canEditConfiguration, inlineConfiguration == nil else { return }
                hideSecretValue()
                savedConfigurationKey = nil
                workspace.presentConfiguration(row, action: .removeKey(key))
            } label: {
                if iconOnly { Image(systemName: "trash") }
                else { Text(studioText("删除键…")) }
            }
            .disabled(!canEditConfiguration || inlineConfiguration != nil)
            .help(studioText("删除键…"))
            .accessibilityLabel(studioText("删除键…"))
            .accessibilityIdentifier("desktopConfigurationRemoveKey")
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
            metadataFields(nil, values).padding(.top, 6)
        } label: {
            Label(title + " (" + values.count.formatted() + ")", systemImage: title == "Labels" ? "tag" : "note.text")
                .font(.subheadline.weight(.medium))
        }
        .disabled(values.isEmpty)
    }

    @ViewBuilder private func metadataFields(_ title: String?, _ values: [String: String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let title { sectionTitle(title) }
                ForEach(values.keys.sorted(), id: \.self) { key in
                    let value = values[key] ?? ""
                    field(key, value)
                        .contextMenu {
                            Button(studioText("复制")) { copy(key + "=" + value) }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
                        if previous?.request.revision == request.revision, let deployment = previous?.podDeployment {
                            value.podDeployment = deployment
                        } else if !request.podRelations, row.controllerOwner?.kind == .replicasets {
                            value.podDeployment = try? await DesktopResourceRelations.deploymentOwner(of: row, in: request.connection)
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

}

struct DesktopServiceEndpointStatus: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let severity: StudioStatusSeverity

    init(readiness: DesktopResourceRelations.EndpointReadiness?, alias: Bool) {
        if alias {
            label = studioText("DNS 别名")
            severity = .neutral
        } else if let readiness {
            label = readiness.total == 0 ? studioText("无端点")
                : studioText("\(readiness.ready.formatted())/\(readiness.total.formatted()) 就绪")
            severity = readiness.total > 0 && readiness.ready == readiness.total ? .healthy : .attention
        } else {
            label = studioText("状态未知")
            severity = .neutral
        }
    }

    init(label: String, warning: Bool) {
        self.label = label
        severity = warning ? .attention : .healthy
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let tint = severity == .healthy ? palette.positive : (severity == .attention ? palette.warning : palette.muted)
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(label).lineLimit(1).monospacedDigit().help(label)
        }
        .font(.caption)
        .foregroundStyle(tint)
    }
}

private struct DesktopInspectorRawOutput: View {
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let format: DesktopInspectorTab
    let revision: Int
    let inventoryIdentity: UUID
    let isAuthorized: Bool
    let copy: (String) -> Void

    @State private var loaded: Output?
    @State private var showsStructured = true
    @State private var expanded = false
    @State private var wraps = true

    private struct Request: Equatable {
        let connection: DesktopConnection
        let target: DesktopResourceReference
        let format: DesktopInspectorTab
        let revision: Int
        let inventoryIdentity: UUID
        let isAuthorized: Bool
    }

    private struct Output {
        let request: Request
        var text = ""
        var describe: PodDescribe?
        var error: String?
    }

    private var request: Request {
        .init(connection: connection, target: target, format: format, revision: revision,
              inventoryIdentity: inventoryIdentity, isAuthorized: isAuthorized)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !isAuthorized {
                Text(studioText("权限不足")).font(.caption).foregroundStyle(.secondary)
            } else if let loaded, loaded.request == request {
                if let error = loaded.error {
                    Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    HStack {
                        Button(studioText("复制原始输出")) { copy(loaded.text) }
                        if loaded.describe != nil { Toggle(studioText("结构化"), isOn: $showsStructured).toggleStyle(.button) }
                        if target.kind == .deployments { Button(studioText("展开")) { expanded = true } }
                    }
                    .controlSize(.small)
                    Group {
                        if let describe = loaded.describe, showsStructured { DesktopPodDescribeView(describe: describe) }
                        else { rawText(loaded.text) }
                    }
                    .frame(height: 240)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                }
            } else {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .task(id: request) { [request = request] in
            guard request.isAuthorized else { return }
            await CommandHistory.$source.withValue(.inspector) { await load(request) }
        }
        .onChange(of: request) { expanded = false }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .leading) {
                HStack {
                    Text(target.name).font(.headline).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Toggle(studioText("自动换行"), isOn: $wraps).toggleStyle(.button)
                    Button(studioText("完成")) { expanded = false }.keyboardShortcut(.cancelAction)
                }
                if let loaded, loaded.request == request, request.isAuthorized { rawText(loaded.text) }
            }
            .padding().frame(minWidth: 600, idealWidth: 820, minHeight: 420, idealHeight: 580)
        }
    }

    @ViewBuilder private func rawText(_ text: String) -> some View {
        if format == .yaml { YAMLDocumentView(text: text, wraps: wraps) }
        else { ConsoleTextView(text: text, search: "", wraps: wraps) }
    }

    private func load(_ request: Request) async {
        var value = Output(request: request)
        let namespace = DesktopNamespace.named(request.target.namespace).listArguments
        let argument = request.target.qualifiedName
        do {
            switch request.format {
            case .yaml:
                if request.target.kind == .pods {
                    value.text = try await DesktopResourceReader.podYAML(request.target, in: request.connection)
                } else {
                    value.text = try await DesktopResourceReader.text(["get", argument, "-o", "yaml"],
                                                                      in: request.connection, namespace: namespace)
                }
            case .describe:
                let raw = try await DesktopResourceReader.text(["describe", argument], in: request.connection, namespace: namespace)
                value.text = raw
                if request.target.kind == .pods {
                    value.describe = await Task.detached {
                        PodDescribe(raw, pod: request.target.name, namespace: request.target.namespace)
                    }.value
                }
            case .rollout:
                async let status = rollout(["rollout", "status", argument, "--watch=false"], request: request, namespace: namespace)
                async let history = rollout(["rollout", "history", argument], request: request, namespace: namespace)
                value.text = await [studioText("发布状态") + "\n" + status,
                                    studioText("发布历史") + "\n" + history].joined(separator: "\n\n")
            default:
                return
            }
        } catch {
            value.error = error.localizedDescription
        }
        if !Task.isCancelled { loaded = value }
    }

    private nonisolated func rollout(_ arguments: [String], request: Request, namespace: [String]) async -> String {
        do { return try await DesktopResourceReader.text(arguments, in: request.connection, namespace: namespace) }
        catch { return error.localizedDescription }
    }
}
