import AppKit
import SwiftUI

struct DesktopPodActions: View {
    let workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let pod: PodResult
    let connection: DesktopConnection
    let copy: (String) -> Void

    var body: some View {
        let operationIssue = workspace.podOperationIssue(for: row, in: connection)
        let terminalIssue = workspace.podTerminalLaunchIssue(for: row, in: connection)
        let inList = workspace.hasListedPodIdentity(row, in: connection)
        Button(studioText("进入容器"), systemImage: "terminal") { workspace.enterPod(row, in: connection) }
            .disabled(terminalIssue != nil || workspace.pendingPodTerminal != nil)
            .help(terminalIssue ?? studioText("进入容器"))
        Button(studioText("手动转发…"), systemImage: "arrow.left.arrow.right") { workspace.presentPodForward(row, in: connection) }
            .disabled(operationIssue != nil)
            .help(operationIssue ?? studioText("手动转发…"))
        Divider()
        Button(studioText("复制 Pod 名称")) { copy(row.name) }
        Button(studioText("复制命名空间")) { copy(row.namespace) }
        Button(studioText("复制 Pod IP")) { copy(pod.addresses.joined(separator: "\n")) }
            .disabled(pod.addresses.isEmpty)
        Button(studioText("复制 YAML")) { workspace.copyPodManifest(row, in: connection, copy: copy) }
            .disabled(!workspace.hasCurrentPodIdentity(row, in: connection))
            .accessibilityIdentifier("desktopPodCopyYAML")
        Button(ResourceMutation.editYAML.title + "…") { workspace.presentResourceMutation(.editYAML, for: row) }
            .disabled(!inList || operationIssue != nil)
            .accessibilityIdentifier("resourceMutation.editYAML")
        DesktopDuplicateAction(workspace: workspace, row: row)
        if workspace.shows(.tools) {
            Button(studioText("保存资源快照…")) { workspace.presentSnapshot(row) }
                .disabled(!inList)
        }
        if workspace.shows(.rbac) {
            Button(studioText("检查权限")) { workspace.openRBACSubjects(checkResource: row.reference) }
        }
        Divider()
        Button(studioText("重建此 Pod") + "…", systemImage: "arrow.clockwise", role: .destructive) {
            workspace.presentPodRebuild(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("重建此 Pod"))
        .accessibilityIdentifier("podMaintenance.rebuild")
        Button(studioText("重启所属工作负载") + "…", systemImage: "arrow.trianglehead.clockwise.rotate.90", role: .destructive) {
            workspace.presentPodWorkloadRestart(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("重启所属工作负载"))
        .accessibilityIdentifier("podMaintenance.restartWorkload")
        Button(studioText("删除 Pod…"), systemImage: "trash", role: .destructive) {
            workspace.presentPodDeletion(row, in: connection)
        }
        .disabled(operationIssue != nil)
        .help(operationIssue ?? studioText("删除 Pod…"))
        .accessibilityIdentifier("resourceMutation.delete")
    }
}

struct DesktopResourceActions: View {
    let workspace: DesktopWorkspace
    let row: DesktopResourceRow

    var body: some View {
        if row.reference.kind.configurationKind != nil {
            Button(studioText("编辑配置…")) { workspace.presentConfiguration(row) }
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("desktopEditConfiguration")
        }
        if ![.nodes, .events].contains(row.reference.kind) {
            DesktopDuplicateAction(workspace: workspace, row: row)
        }
        if row.reference.kind == .nodes {
            ForEach(NodeMaintenanceAction.allCases) { action in
                Button { workspace.presentNodeMaintenance(action, for: row) } label: {
                    Label(action.title + "…", systemImage: action.icon)
                }
                .disabled(workspace.readOnly || row.reference.uid == nil)
                .accessibilityIdentifier("nodeMaintenance." + action.rawValue)
            }
        }
        ForEach(ResourceMutation.allCases.filter { $0.applies(to: row) }) { action in
            let scheduleBlock = action.changesCronSchedule ? workspace.connection.flatMap {
                workspace.cronScheduleChangeBlock(for: row, in: $0)
            } : nil
            Button(role: action == .delete ? .destructive : nil) { workspace.presentResourceMutation(action, for: row) } label: {
                Label(action.title + "…", systemImage: action.icon)
            }
            .disabled(workspace.readOnly || row.reference.uid == nil || scheduleBlock != nil)
            .help(scheduleBlock ?? action.title)
            .accessibilityIdentifier("resourceMutation." + action.rawValue)
        }
        let actions = MaintenanceAction.allCases.filter { $0.supports(row.reference.kind) }
        ForEach(actions) { action in
            Button(action.title + "…") { workspace.presentMaintenance(action, for: row) }
                .disabled(workspace.readOnly || row.reference.uid == nil)
        }
        if let kind = row.reference.kind.presetKind {
            let presets = ([CommandPreset.shell] + actions.map(\.preset)).filter { $0.resourceKinds.contains(kind) }
            if !presets.isEmpty {
                Menu(studioText("在终端中")) {
                    ForEach(presets) { preset in
                        Button(studioText("在终端执行 \(preset.title)…")) { workspace.presentTerminal(preset, for: row) }
                    }
                }
                .disabled(workspace.readOnly || row.reference.uid == nil)
            }
        }
    }
}
