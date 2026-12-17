import AppKit
import SwiftUI

/// Mark only the group name, leaving disclosure controls and ordinary Pod cells
/// to their original handlers. The window monitor reads the live cell identity.
struct DesktopGroupLogTarget: NSViewRepresentable {
    static let shortcutWidth: CGFloat = 24
    let owner: DesktopResourceReference
    let singleClick: () -> Void

    final class Marker: NSView {
        var target: DesktopGroupLogTarget?
        let shortcut = NSImageView()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { shortcut.isHidden = true }
        }

        override func layout() {
            super.layout()
            let size = DesktopGroupLogTarget.shortcutWidth
            shortcut.frame = NSRect(x: bounds.maxX - size, y: bounds.midY - size / 2, width: size, height: size)
        }

        func containsName(at location: NSPoint) -> Bool {
            !isHiddenOrHasHiddenAncestor && bounds.intersection(visibleRect).contains(convert(location, from: nil))
        }

        func hitsShortcut(at location: NSPoint) -> Bool {
            !shortcut.isHidden && shortcut.frame.contains(convert(location, from: nil))
        }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        view.shortcut.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        view.shortcut.contentTintColor = .controlAccentColor
        view.shortcut.isHidden = true
        view.shortcut.setAccessibilityElement(false)
        view.addSubview(view.shortcut)
        return view
    }

    func updateNSView(_ view: Marker, context: Context) {
        if view.target?.owner != owner {
            view.shortcut.isHidden = true
        }
        view.target = self
        view.shortcut.toolTip = studioText("查看组日志") + " · " + owner.name
    }

    static func marker(in view: NSView, at location: NSPoint) -> Marker? {
        if let marker = view as? Marker, marker.containsName(at: location) { return marker }
        for child in view.subviews {
            if let marker = marker(in: child, at: location) { return marker }
        }
        return nil
    }
}

struct DesktopResourceTable: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let rows: [DesktopResourceRow]
    let width: CGFloat
    let columns: [DesktopResourceColumn]
    let subtitleLabel: String
    let filteringPods: Bool
    let resourceTableFocused: FocusState<Bool>.Binding
    @Binding var podDisclosure: [DesktopResourceReference: Bool]
    @Binding var filteredPodDisclosure: [DesktopResourceReference: Bool]
    let podHoverHelp: PodHoverHelpController

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.locale) private var locale

    var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        Group {
            if workspace.isBatchPage { batchResourceTable }
            else if workspace.usesPodList { podList }
            else if workspace.usesPVCWorkbench { pvcResourceTable }
            else { resourceTable }
        }
    }

    var savedResourceScrollOffset: Double? {
        workspace.request.flatMap { workspace.scrollOffset(for: $0) }
    }

    @ViewBuilder var resourceScrollTracker: some View {
        if let request = workspace.request {
            DesktopResourceScrollTracker(offset: workspace.scrollOffset(for: request), ready: workspace.updatedAt != nil,
                                         canClampOffset: workspace.canClampListScrollOffset) { offset in
                workspace.saveScrollOffset(offset, for: request)
            }
            .id(request)
        }
    }

    func resourceSelection(preservingGroupedPod: Bool = false) -> Binding<DesktopResourceRow.ID?> {
        let request = workspace.request
        return Binding(get: { workspace.selection }, set: { selection in
            guard workspace.request == request, workspace.selection != selection else { return }
            if selection == nil, let current = workspace.selection {
                let isVisible = rows.contains { $0.id == current }
                if (preservingGroupedPod && isVisible) || (workspace.relationInspection != nil && !isVisible) { return }
            }
            workspace.dismissRelationInspection()
            workspace.dismissFoundResource()
            workspace.selection = selection
            if selection != nil {
                if workspace.kind.configurationKind != nil { workspace.inspectSelection(tab: .data) }
                else if workspace.usesPVCWorkbench { workspace.inspectSelection(tab: .overview) }
            }
        })
    }

    private var pvcResourceTable: some View {
        let showBinding = width >= 365
        let showAllocation = width >= 465
        let showPods = width >= 535
        let now = Date.now
        let table = Table(rows, selection: resourceSelection()) {
            TableColumn(studioText("PVC / 命名空间")) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                    let metadata = [row.namespace, row.pvc?.storageClass].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(metadata)
                    if !showBinding || !showAllocation {
                        HStack(spacing: 5) {
                            if !showBinding { pvcBinding(workspace.pvcEntry(for: row, at: now), compact: true) }
                            if !showAllocation { pvcAllocation(row, compact: true) }
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .width(min: 112, ideal: 167)
            if showBinding {
                TableColumn(studioText("绑定")) { row in pvcBinding(workspace.pvcEntry(for: row, at: now)) }
                    .width(min: 62, ideal: 74, max: 94)
            }
            if showAllocation {
                TableColumn(studioText("已分配")) { row in pvcAllocation(row) }
                    .width(min: 65, ideal: 82, max: 110)
            }
            TableColumn(studioText("使用率 / 可用")) { row in
                DesktopPVCUsageView(entry: workspace.pvcEntry(for: row, at: now))
            }
            .width(min: 98, ideal: 140)
            if showPods {
                TableColumn("Pod") { row in
                    let count = workspace.pvcEntry(for: row, at: now).inventory?.consumers.count
                    Text(count?.formatted() ?? "—").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary).help(studioText("引用此 PVC 的 Pod"))
                }
                .width(min: 31, ideal: 36, max: 48)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .transformEnvironment(\.defaultMinListRowHeight) { $0 = max($0, showAllocation ? 44 : 50) }
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
        }
        .onKeyPress(.return) {
            guard workspace.selectedRow != nil else { return .ignored }
            workspace.inspectSelection(tab: .overview)
            return .handled
        }
        return scrollableTable(table, id: [showBinding, showAllocation, showPods])
    }

    private func scrollableTable(_ table: some View, id: some Hashable) -> some View {
        ScrollViewReader { proxy in
            table.focused(resourceTableFocused)
                .accessibilityIdentifier("desktopResourceTable")
                .id(id)
                .background { resourceScrollTracker }
                .onAppear {
                    if savedResourceScrollOffset == nil, let selection = workspace.selection { proxy.scrollTo(selection) }
                }
                .onChange(of: workspace.selection) { _, selection in
                    if let selection { proxy.scrollTo(selection) }
                }
        }
    }

    private func pvcBinding(_ entry: DesktopPVCEntry, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            StudioStatusLabel(entry.row.presentationStatus, icon: "circle.fill").lineLimit(1)
            if let detail = entry.bindingDetail {
                Text(detail).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(compact ? 1 : 2).help(detail)
            }
        }
    }

    private func pvcAllocation(_ row: DesktopResourceRow, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(DesktopPVCStorage.format(row.pvc?.allocated)).font(.caption)
                .lineLimit(1).minimumScaleFactor(0.8)
            if let request = row.pvc?.requested, request != row.pvc?.allocated {
                let value = DesktopPVCStorage.format(request)
                Text(studioText("申请 \(value)")).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .monospacedDigit()
        .foregroundStyle(compact ? .secondary : .primary)
    }

    private var resourceTable: some View {
        let workload = workspace.kind.hasReplicaWorkbench
        let configuration = workspace.kind.configurationKind != nil
        let usesResourceList = workspace.usesResourceList && !workload
        let showNamespace = workspace.namespace.isAggregate && !workspace.kind.clusterScoped
        let available = columns.filter { $0.visible && ($0.kind != .namespace || showNamespace) }
        let layout = DesktopColumnLayout.fitting(usesResourceList ? [] : available, width: width, batchMode: workspace.batchMode,
                                                  resource: workspace.kind)
        let fallbackStatus = available.contains { $0.kind == .status } && !layout.columns.contains { $0.kind == .status }
        let fallbackReadiness = available.contains { $0.kind == .ready } && !layout.columns.contains { $0.kind == .ready }
        let fallbackAge = available.contains { $0.kind == .created } && !layout.columns.contains { $0.kind == .created }
        let parents = workload && workspace.kind == .deployments && !workspace.batchMode
            ? Dictionary(uniqueKeysWithValues: rows.map { ($0.reference, $0) }) : [:]
        let groups = parents.mapValues { workspace.revisions(for: $0).active }
        let expanded = workspace.expandedDeployments
        let displayRows = groups.isEmpty || expanded.isEmpty ? rows : rows.flatMap { row in
            expanded.contains(row.reference) ? [row] + (groups[row.reference] ?? []) : [row]
        }
        let selectedID = workloadTableSelection(displayRows, parents: parents)
        let columnIdentity = [usesResourceList ? "list" : "table", workspace.batchMode ? "batch" : "single"]
            + layout.columns.map(\.id)
        let table = Table(displayRows, selection: workload ? selectedID : resourceSelection(), sortOrder: $workspace.sortOrder) {
            if workspace.batchMode {
                TableColumn(studioText("标记")) { row in
                    Toggle(studioText("标记") + " " + row.name, isOn: Binding(
                        get: { workspace.batchMarks.contains(row.id) },
                        set: { workspace.mark(row, enabled: $0) }
                    ))
                    .labelsHidden().disabled(row.reference.uid == nil)
                }
                .width(DesktopColumnLayout.batchColumnWidth)
            }
            TableColumn(Text(studioText("名称")), sortUsing: DesktopTableSort()) { row in
                if workload {
                    let parent = row.deploymentController.flatMap { parents[$0] }
                    workloadNameCell(row, parent: parent, expandable: !(groups[row.reference] ?? []).isEmpty,
                                     fallbackStatus: fallbackStatus, fallbackReadiness: fallbackReadiness, fallbackAge: fallbackAge,
                                     selection: selectedID)
                } else if row.reference.kind.configurationKind != nil {
                    configurationResourceCell(row)
                } else if row.reference.kind == .ingresses {
                    ingressResourceCell(row)
                } else if row.reference.kind == .services && !workspace.batchMode {
                    serviceResourceCell(row)
                } else if usesResourceList {
                    resourceListCell(row, showNamespace: showNamespace)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                        if let pod = row.pod { podImageSubtitle(pod) }
                        if fallbackStatus, !row.status.isEmpty {
                            resourceStatus(row, lineLimit: 2)
                        }
                    }
                }
            }
            .width(min: max(DesktopColumnLayout.minimumNameWidth, layout.nameWidth - 24),
                   ideal: layout.nameWidth, max: layout.nameWidth)
            TableColumnForEach(layout.columns) { item in
                resourceColumn(item)
            }
        }
        .tableColumnHeaders(usesResourceList ? .hidden : .visible)
        .tableStyle(.inset(alternatesRowBackgrounds: !displayRows.isEmpty && !usesResourceList && !workload))
        .transformEnvironment(\.defaultMinListRowHeight) { height in
            if configuration { height = max(height, 52) }
            if workspace.kind == .services && !workspace.batchMode { height = max(height, 47) }
        }
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) {
                resourceContextActions(row)
            } else if let replica = displayRows.first(where: { ids.contains($0.id) }),
                      let parent = replica.deploymentController.flatMap({ parents[$0] }) {
                Button(studioText("检查资源")) { workspace.inspectReplica(replica, in: parent) }
                groupLogActions(replica.reference)
                Button(studioText("复制名称")) { workbench.copy(replica.name) }
            }
        }
        .onKeyPress(.return) {
            if workload, workspace.relationInspection != nil {
                workspace.showResourceInspector()
                return .handled
            }
            guard let row = workspace.selectedRow else { return .ignored }
            workspace.inspectSelection(tab: row.reference.kind.configurationKind == nil ? nil : .yaml)
            return .handled
        }
        // Rebuild the native header when columns change so reused headers cannot drift from their cells.
        return scrollableTable(table, id: columnIdentity)
    }

    private func workloadTableSelection(_ rows: [DesktopResourceRow], parents: [DesktopResourceReference: DesktopResourceRow])
        -> Binding<DesktopResourceRow.ID?> {
        let request = workspace.request
        return Binding {
            if let target = workspace.relationInspection?.target, let replica = rows.first(where: { $0.reference == target }) {
                return replica.id
            }
            return workspace.selection
        } set: { id in
            guard workspace.request == request, let id, let row = rows.first(where: { $0.id == id }) else { return }
            if let parent = row.deploymentController.flatMap({ parents[$0] }) {
                workspace.inspectReplica(row, in: parent)
            } else if id != workspace.selection || workspace.relationInspection != nil || workspace.foundInspection != nil {
                workspace.dismissRelationInspection()
                workspace.dismissFoundResource()
                workspace.selection = id
                if !workspace.batchMode { workspace.inspectSelection(tab: .overview) }
            } else if workspace.panes.compactResourceLayout && !workspace.batchMode {
                workspace.showResourceInspector()
            }
        }
    }

    private func workloadNameCell(_ row: DesktopResourceRow, parent: DesktopResourceRow?, expandable: Bool,
                                  fallbackStatus: Bool, fallbackReadiness: Bool, fallbackAge: Bool,
                                  selection: Binding<DesktopResourceRow.ID?>) -> some View {
        let kind = row.reference.kind
        let canOpenLogs = offersGroupLogs(row.reference)
        let tint = kind == .deployments ? palette.configuration : palette.network
        let revision = row.workloadRevision.map { "#" + String($0) }
        let ownership: String? = if let parent { DesktopDeploymentRevisions.role(of: row, in: parent) }
        else if kind == .replicasets {
            workspace.replicaOwnership(of: row) == .managed ? row.deploymentController?.name : workspace.replicaOwnership(of: row).title
        } else { nil }
        return HStack(spacing: 6) {
            if expandable {
                let expanded = workspace.expandedDeployments.contains(row.reference)
                Button { workspace.toggleDeployment(row.reference) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(palette.muted)
                        .frame(width: 16, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(studioText(expanded ? "收起 ReplicaSets" : "展开 ReplicaSets"))
                .accessibilityLabel(studioText(expanded ? "收起 ReplicaSets" : "展开 ReplicaSets") + " · " + row.name)
                .accessibilityIdentifier("desktopDeploymentDisclosure-" + row.id)
            } else if workspace.kind == .deployments && !workspace.batchMode {
                if parent != nil {
                    Rectangle().fill(palette.border).frame(width: 1, height: 24)
                        .frame(width: 23).accessibilityHidden(true)
                } else {
                    Color.clear.frame(width: 16, height: 1).accessibilityHidden(true)
                }
            }
            Image(systemName: kind.symbol).font(.system(size: parent == nil ? 13 : 11, weight: .medium))
                .foregroundStyle(tint).frame(width: parent == nil ? 27 : 21, height: parent == nil ? 27 : 21)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 6)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
                HStack(spacing: 5) {
                    if fallbackStatus { DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason) }
                    if fallbackReadiness { workloadReadiness(row).frame(width: 38) }
                    let metadata = [parent == nil ? row.namespace : nil, ownership, revision].compactMap { $0 }.joined(separator: " · ")
                    Text(metadata).lineLimit(1).truncationMode(.middle).help(metadata)
                    if fallbackAge { workloadAge(row) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, canOpenLogs ? DesktopGroupLogTarget.shortcutWidth : 0)
            .background {
                if canOpenLogs {
                    DesktopGroupLogTarget(owner: row.reference) { selection.wrappedValue = row.id }
                }
            }
            .accessibilityActions {
                if canOpenLogs { Button(studioText("查看组日志")) { workspace.openGroupLog(row.reference) } }
            }
        }
        .padding(.vertical, parent == nil ? 5 : 3)
    }

    func offersGroupLogs(_ owner: DesktopResourceReference) -> Bool {
        !workspace.batchMode && workspace.showsResource(.pods) && owner.uid?.isEmpty == false && owner.kind.supportsGroupLogs
    }

    @ViewBuilder func groupLogActions(_ owner: DesktopResourceReference) -> some View {
        if offersGroupLogs(owner) {
            Button(studioText("查看组日志")) { workspace.openGroupLog(owner) }
            if owner.kind.hasReplicaWorkbench, workspace.canOpenAllGroupLogs(in: owner.namespace) {
                Button(studioText("全部组日志…")) { workspace.requestAllGroupLogs(in: owner.namespace) }
            }
        }
    }

    @ViewBuilder func resourceContextActions(_ row: DesktopResourceRow) -> some View {
        Button(studioText("检查资源")) { workspace.selection = row.id; workspace.inspectSelection() }
        if row.reference.kind.hasReplicaWorkbench { groupLogActions(row.reference) }
        if let connection = workspace.connection, workspace.canDiagnose(row) {
            Button(studioText(row.eventDetail == nil ? "AI 辅助诊断" : "诊断事件关联资源")) {
                workspace.diagnose(row, in: connection)
            }
            .accessibilityIdentifier("desktopDiagnoseResource")
        }
        if row.reference.kind.configurationKind != nil || row.pod != nil || row.reference.kind == .persistentvolumeclaims {
            Button(studioText("查看 YAML")) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .yaml)
            }
            .accessibilityIdentifier("desktopViewConfigurationYAML")
        }
        if row.reference.kind != .events {
            Button(studioText("查看事件")) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .events)
            }
        }
        if row.reference.kind == .pods {
            Button(DesktopInspectorTab.describe.title()) {
                workspace.selection = row.id
                workspace.inspectSelection(tab: .describe)
            }
        }
        if row.pod == nil, workspace.shows(.tools) {
            Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }.disabled(row.reference.uid == nil)
        }
        Button(studioText("展开依赖树")) { workspace.openXRay(row) }
        if let pod = row.pod, let connection = workspace.connection {
            Button(studioText("查看日志")) { workspace.openPodRowLog(row) }
            Button(studioText("在会话窗格中打开上次日志")) { workspace.openLog(row, previous: true) }
            Menu(studioText("Pod 操作")) {
                DesktopPodActions(workspace: workspace, row: row, pod: pod, connection: connection, copy: workbench.copy)
            }
        } else {
            DesktopResourceActions(workspace: workspace, row: row)
            Divider()
            Button(studioText("复制名称")) { workbench.copy(row.reference.name) }
        }
        if !row.namespace.isEmpty {
            Button(studioText("使用此命名空间")) { workspace.setNamespace(.named(row.namespace)) }
        }
    }

    private var batchResourceTable: some View {
        let outline = workspace.batchOutline
        let selectable = workspace.batchMode ? workspace.batchSelection.selectableIDs : []
        let groups = Dictionary(uniqueKeysWithValues: outline.plans.map { ($0.id, $0) })
        let planReferences = Set(outline.plans.map(\.row.reference))
        let selection = Binding(get: { workspace.selection }, set: { id in
            if id != nil {
                workspace.selectBatchRow(id)
                if workspace.panes.compactResourceLayout && !workspace.batchMode { workspace.inspectSelection() }
            }
        })
        let spacing = DesktopColumnLayout.nativeColumnSpacing
        let marksWidth = workspace.batchMode ? DesktopColumnLayout.batchColumnWidth + spacing : 0
        let inlineTimes = width < (workspace.batchMode ? 390 : 370)
        let timeWidth: CGFloat = inlineTimes ? 0 : (width >= 500 ? 196 : 152)
        let statusWidth: CGFloat = workspace.batchMode ? 48 : 87
        let nameWidth = max(56, width - DesktopColumnLayout.nativeHorizontalInset - 3 * spacing - marksWidth - timeWidth - statusWidth)
        let table = Table(of: DesktopResourceRow.self, selection: selection) {
            if workspace.batchMode {
                TableColumn(studioText("标记")) { row in
                    if selectable.contains(row.id) {
                        Toggle(studioText("标记") + " " + row.namespace + " / " + row.reference.kind.objectKind + " / " + row.name,
                               isOn: Binding(get: { workspace.batchMarks.contains(row.id) },
                                             set: { workspace.mark(row, enabled: $0) }))
                            .labelsHidden()
                    } else {
                        Text("—").foregroundStyle(.secondary)
                            .accessibilityLabel(studioText("此行不参与批量操作"))
                            .help(studioText("此行不参与批量操作"))
                    }
                }
                .width(DesktopColumnLayout.batchColumnWidth)
            }
            TableColumn(studioText("名称")) { row in
                batchNameCell(row, group: groups[row.id], indented: row.cronJobOwner.map(planReferences.contains) ?? false,
                              inlineTimes: inlineTimes)
            }
            .width(min: 56, ideal: nameWidth)
            if !inlineTimes {
                TableColumn(studioText("执行时间 / 完成数"), content: batchTimeCell)
                    .width(timeWidth)
            }
            TableColumn(studioText("状态")) { row in
                if row.cronTiming != nil, !workspace.batchMode, let connection = workspace.connection {
                    DesktopCronScheduleSwitch(workspace: workspace, row: row, connection: connection, compact: true)
                } else if let status = row.batchStatus {
                    DesktopBatchStatusGlyph(status: status).frame(maxWidth: .infinity)
                }
            }
            .width(statusWidth)
        } rows: {
            if !outline.plans.isEmpty {
                Section(DesktopResourceKind.cronjobs.title) {
                    ForEach(outline.plans) { plan in
                        TableRow(plan.row)
                        if workspace.isBatchPlanExpanded(plan.id) {
                            ForEach(plan.runs) { TableRow($0) }
                        }
                    }
                }
            }
            if !outline.standalone.isEmpty {
                Section(studioText("独立任务")) { ForEach(outline.standalone) { TableRow($0) } }
            }
            if !outline.ungrouped.isEmpty {
                Section(studioText("未分组 Job")) { ForEach(outline.ungrouped) { TableRow($0) } }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
            if let row = workspace.rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
        }
        .onKeyPress(.return) {
            guard workspace.selectedRow != nil else { return .ignored }
            workspace.inspectSelection()
            return .handled
        }
        return scrollableTable(table, id: BatchTableLayout(marking: workspace.batchMode, timeWidth: timeWidth))
    }

    private struct BatchTableLayout: Hashable {
        let marking: Bool
        let timeWidth: CGFloat
    }

    private func batchNameCell(_ row: DesktopResourceRow, group: DesktopBatchOutline.Plan?, indented: Bool,
                               inlineTimes: Bool) -> some View {
        let plan = row.reference.kind == .cronjobs
        let tint = plan ? palette.configuration : palette.reference
        let descriptor = plan ? row.cronTiming?.cadenceDescription(language: .preference) : indented ? row.jobSource : row.cronJobOwner?.name
        return HStack(spacing: 6) {
            if let group, !group.runs.isEmpty {
                let expanded = workspace.isBatchPlanExpanded(row.id)
                Button { workspace.toggleBatchPlan(row.id) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(palette.muted)
                        .frame(width: 17, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(studioText(expanded ? "折叠执行记录" : "展开执行记录"))
                .accessibilityLabel(studioText(expanded ? "折叠执行记录" : "展开执行记录") + " · " + row.name)
                .accessibilityIdentifier("desktopBatchDisclosure-" + row.id)
            } else {
                Color.clear.frame(width: indented ? 27 : 17, height: 1).accessibilityHidden(true)
            }
            Image(systemName: plan ? "calendar" : "checklist")
                .font(.system(size: indented ? 11 : 13, weight: .medium)).foregroundStyle(tint)
                .frame(width: indented ? 22 : 26, height: indented ? 22 : 26)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
                    if !plan, let connection = workspace.connection {
                        DesktopBatchArchiveIndicator(archive: workbench.batchLogArchive, job: row.reference, connection: connection)
                    }
                }
                Text([row.namespace, descriptor ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if inlineTimes { batchTimeCell(row) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, indented ? 4 : 6)
    }

    @ViewBuilder private func batchTimeCell(_ row: DesktopResourceRow) -> some View {
        if let timing = row.cronTiming, let connection = workspace.connection {
            let time = DesktopBatchDisplayTime(timeZone: workbench.batchDisplayTimeZone(for: connection), locale: locale)
            let latest = workspace.batchRunHistory(for: row.reference, in: connection)?.latest(for: timing)
            VStack(alignment: .leading, spacing: 2) {
                DesktopCronNextTime(timing: timing, time: time, compact: true,
                                    unverified: workspace.unverifiedCronSchedules.contains(row.reference))
                DesktopCronRecentTime(latest: latest, time: time, compact: true, issue: workspace.batchJobHistoryIssue)
            }
            .padding(.vertical, 3)
        } else if let run = row.jobRun {
            Text(run.completion).font(.callout.monospacedDigit())
                .accessibilityLabel(studioText("完成数") + " " + run.completion)
        }
    }

    private func resourceListCell(_ row: DesktopResourceRow, showNamespace: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
            HStack(spacing: 5) {
                if row.pod != nil {
                    resourceStatus(row)
                    if !row.ready.isEmpty, DesktopPodState(row) != .completed { podReadiness(row.ready) }
                    if row.restarts > 0 { podRestartMark(row.restarts) }
                }
                if let value = row.labels[subtitleLabel] {
                    Text("\(subtitleLabel)=\(value)").fontDesign(.monospaced)
                        .lineLimit(1).help("\(subtitleLabel)=\(value)")
                } else if row.pod == nil {
                    if !row.status.isEmpty { resourceStatus(row) }
                    if row.status.isEmpty && !row.summary.isEmpty {
                        Text(row.summary).lineLimit(1).help(row.summary)
                    }
                }
                if showNamespace && !row.namespace.isEmpty {
                    Text(row.namespace).lineLimit(1).truncationMode(.middle).help(row.namespace)
                        .layoutPriority(1)
                }
            }
            .font(.caption).foregroundStyle(palette.muted)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func ingressResourceCell(_ row: DesktopResourceRow) -> some View {
        let routes = row.ingress?.rules ?? []
        let hostCount = Set(routes.map(\.host).filter { !$0.isEmpty }).count
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: DesktopResourceKind.ingresses.symbol)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.network)
                .frame(width: 30, height: 30)
                .background(palette.surface.mix(with: palette.network, by: 0.13), in: .rect(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(row.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(row.name)
                HStack(spacing: 5) {
                    ingressListBadge(row.ingress?.className ?? studioText("未指定 Class"), symbol: "square.stack.3d.up", color: palette.configuration)
                    ingressListBadge(studioText("\(routes.count) 条路由"), symbol: "arrow.triangle.branch", color: palette.network)
                    if row.ingress?.tls.isEmpty == false {
                        ingressListBadge("TLS", symbol: "lock.fill", color: palette.positive)
                    }
                    if row.ingressAddresses.isEmpty {
                        ingressListBadge(studioText("待分配"), symbol: "clock", color: palette.warning)
                    }
                }
                HStack(spacing: 7) {
                    Text(row.namespace).lineLimit(1).truncationMode(.middle).help(row.namespace)
                    if hostCount > 0 { Label("\(hostCount) Host", systemImage: "globe") }
                    else if !routes.isEmpty { Text(studioText("任意 Host")) }
                    if let address = row.ingressAddresses.first {
                        Label(address, systemImage: "circle.fill").font(.caption2.monospaced())
                            .lineLimit(1).truncationMode(.middle).help(address)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopIngressResourceItem")
    }

    private func serviceResourceCell(_ row: DesktopResourceRow) -> some View {
        let type = row.service?.displayType ?? row.status
        return VStack(alignment: .leading, spacing: 4) {
            Text(row.name).font(.callout.weight(.semibold).monospaced())
                .lineLimit(1).truncationMode(.middle).help(row.name)
            HStack(spacing: 4) {
                resourceMetadataBadge(type, tint: palette.muted)
                    .help(type)
                    .accessibilityLabel(studioText("Service 类型") + " · " + type)
                    .layoutPriority(1)
                if workspace.namespace.isAggregate, !row.namespace.isEmpty {
                    resourceNamespaceBadge(row.namespace)
                }
                Spacer(minLength: 0)
                DesktopServiceEndpointStatus(readiness: workspace.serviceReadiness(for: row),
                                             alias: row.service?.kind == .externalName)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopServiceResourceItem")
    }

    private func ingressListBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium)).foregroundStyle(color)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(palette.surface.mix(with: color, by: 0.11), in: .rect(cornerRadius: 5))
            .help(title)
    }

    private func configurationResourceCell(_ row: DesktopResourceRow) -> some View {
        let kind = row.reference.kind
        let kindColor = kind == .secrets ? palette.configuration : palette.reference
        let namespaceBadge = configurationBadge("NS " + row.namespace, symbol: "square.stack.3d.up", color: palette.reference)
            .accessibilityLabel(studioText("命名空间") + " " + row.namespace)
        let countBadge = configurationBadge(
            row.configurationKeyCount.map { studioText("\($0.formatted()) 个键") } ?? studioText("Key 数量未知"),
            symbol: "list.bullet", color: row.configurationKeyCount == nil ? palette.muted : palette.network
        )
        let secretType = switch row.status {
        case ConfigurationTLSMaterial.type: "TLS"
        case "kubernetes.io/dockerconfigjson", "kubernetes.io/dockercfg": studioText("镜像凭据")
        default: row.status
        }
        let typeBadge = configurationBadge(secretType, symbol: "lock", color: palette.configuration).help(row.status)

        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: kind.symbol).foregroundStyle(kindColor)
                .frame(width: 26, height: 26)
                .background(kindColor.opacity(0.12), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        namespaceBadge
                        countBadge
                        if kind == .secrets && !secretType.isEmpty { typeBadge }
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) { namespaceBadge; countBadge }.fixedSize()
                            VStack(alignment: .leading, spacing: 4) { namespaceBadge; countBadge }
                        }
                        if kind == .secrets && !secretType.isEmpty { typeBadge }
                    }
                }
                if workspace.usesResourceList, let value = row.labels[subtitleLabel] {
                    Text("\(subtitleLabel)=\(value)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help("\(subtitleLabel)=\(value)")
                }
            }
        }
        .padding(.vertical, 5)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopConfigurationResourceItem")
    }

    private func configurationBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).monospacedDigit()
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 4))
            .background(palette.surface, in: .rect(cornerRadius: 4))
            .help(title)
    }

    private func resourceColumn(_ item: DesktopResourceColumn)
        -> some TableColumnContent<DesktopResourceRow, DesktopTableSort> {
        let width = item.preferredWidth(for: workspace.kind)
        let minimumWidth = item.kind == .status ? width : 50
        let title: String = if workspace.kind.hasReplicaWorkbench && item.kind == .ready { studioText("就绪 / 目标") }
        else if workspace.kind.hasReplicaWorkbench && item.kind == .created { studioText("存续时间") }
        else { item.title }
        return TableColumn(Text(title), sortUsing: DesktopTableSort(column: item)) { (row: DesktopResourceRow) in
            columnCell(item, row: row)
        }
        .width(min: minimumWidth, ideal: width, max: width)
    }

    @ViewBuilder private func columnCell(_ item: DesktopResourceColumn, row: DesktopResourceRow) -> some View {
        switch item.kind {
        case .namespace: columnText(row.namespace).foregroundStyle(palette.reference)
        case .status:
            if row.reference.kind.hasReplicaWorkbench {
                DesktopWorkloadStatusMark(status: row.workloadStatus, reason: row.workloadHealth?.reason)
                    .frame(maxWidth: .infinity)
            } else if row.status.isEmpty { columnText(nil) }
            else { resourceStatus(row) }
        case .ready:
            if row.reference.kind.hasReplicaWorkbench { workloadReadiness(row) }
            else if row.pod != nil, !row.ready.isEmpty, DesktopPodState(row) != .completed { podReadiness(row.ready) }
            else { columnText(row.pod == nil ? row.ready : nil) }
        case .restarts:
            if row.pod != nil, row.restarts > 0 { podRestartMark(row.restarts) }
            else { columnText(row.pod == nil ? row.restarts.formatted() : nil) }
        case .node: columnText(row.node).foregroundStyle(palette.reference)
        case .cpu: columnText(workspace.metrics(for: row)?.total.cpu)
        case .memory: columnText(workspace.metrics(for: row)?.total.memory)
        case .summary: columnText(row.summary)
        case .created:
            if row.reference.kind.hasReplicaWorkbench { workloadAge(row) }
            else { columnText(row.created) }
        case .field: columnText(item.path.flatMap(row.tableField))
        }
    }

    @ViewBuilder private func workloadReadiness(_ row: DesktopResourceRow) -> some View {
        if let progress = row.workloadProgress {
            VStack(alignment: .leading, spacing: 3) {
                Text(progress.readiness).monospacedDigit().lineLimit(1)
                DesktopWorkloadReadinessTrack(progress: progress)
            }
            .frame(maxWidth: 61, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(studioText("就绪 / 目标") + " " + progress.readiness)
            .help(studioText("可用副本") + " " + (progress.available?.formatted() ?? "—"))
        } else {
            columnText(nil)
        }
    }

    @ViewBuilder private func workloadAge(_ row: DesktopResourceRow) -> some View {
        if let created = DesktopCronJobTiming.timestamp(row.created) {
            Text(created, format: .relative(presentation: .numeric, unitsStyle: .narrow).locale(locale))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).help(created.formatted())
        } else {
            columnText(nil)
        }
    }

    @ViewBuilder private func resourceStatus(_ row: DesktopResourceRow, lineLimit: Int = 1) -> some View {
        if row.reference.kind == .pods {
            DesktopPodStatusMark(state: .init(row), detail: row.presentationStatus.title)
        } else {
            StudioStatusLabel(row.presentationStatus)
                .lineLimit(lineLimit)
                .help(row.presentationStatus.title)
        }
    }

    private func columnText(_ raw: String?) -> some View {
        let text = raw.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        return Text(text).lineLimit(1).help(text)
    }
}
