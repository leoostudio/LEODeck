import AppKit
import SwiftUI

struct DesktopWindowStatusBar: View {
    static let height: CGFloat = 30

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let refresh: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringStatus = false
    @State private var showsIssue = false

    private struct Status {
        let title: String
        let icon: String
        let tint: Color
        var issue: String? = nil
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var showingResourceList: Bool {
        workspace.hasResourceBrowser && !workspace.panes.sessionPaneExpanded &&
            !(workspace.panes.compactResourceLayout && workspace.isInspectorVisible)
    }

    private var busy: Bool {
        workspace.connection == nil ? workbench.refreshing : showingResourceList && workspace.loading
    }

    private var status: Status {
        guard workspace.connection != nil else {
            if busy {
                return .init(title: studioText("正在检测配置…"), icon: "circle.dotted", tint: palette.muted)
            }
            if let issue = workbench.kubeconfigIssue {
                let title = workbench.tools.kubectl == nil ? studioText("未找到 kubectl") : studioText("未连接集群")
                return .init(title: title, icon: "exclamationmark.triangle", tint: palette.warning, issue: issue)
            }
            let title = workspace.contextName == nil ? studioText("未选择 Context") : studioText("未连接集群")
            return .init(title: title, icon: "circle", tint: palette.muted)
        }
        if showingResourceList {
            if let issue = workspace.inventoryAccess.authenticationIssue {
                return .init(title: studioText("身份验证失败"), icon: "lock.shield", tint: palette.warning, issue: issue)
            }
            if busy {
                let title = workspace.updatedAt == nil ? studioText("正在读取资源…") : studioText("正在刷新…")
                return .init(title: title, icon: "circle.dotted", tint: palette.muted)
            }
            if workspace.watchIsDisconnected() {
                let title = workspace.updatedAt == nil ? studioText("连接已中断") : studioText("连接已中断 · 显示上次结果")
                return .init(title: title, icon: "wifi.slash", tint: palette.warning, issue: workspace.watchIssue)
            }
            if let issue = workspace.listError {
                let title = workspace.updatedAt == nil ? studioText("读取失败") : studioText("刷新失败 · 显示上次结果")
                return .init(title: title, icon: "exclamationmark.triangle", tint: palette.warning, issue: issue)
            }
            if workspace.updatedAt != nil {
                return .init(title: studioText("读取正常"), icon: "circle.fill", tint: palette.positive)
            }
        }
        return .init(title: studioText("已选择 Context"), icon: "circle", tint: palette.muted)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: workspace.watchFailureSince == nil)) { _ in
            statusBar
        }
    }

    @ViewBuilder private var statusBar: some View {
        let status = status
        HStack(spacing: 10) {
            statusButton(status).fixedSize()

            if showingResourceList, let updatedAt = workspace.updatedAt {
                Divider().frame(height: 12).accessibilityHidden(true)
                resourceStats(updatedAt)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            if !workspace.isSessionContentVisible {
                DesktopCollapsedSessionIssues(workspace: workspace)
            }
            if !workspace.panes.showingSidebar {
                commandHistoryButton
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color(nsColor: .windowBackgroundColor)
                .overlay((workspace.environmentColor(in: workbench)?.foreground ?? .clear).opacity(scheme == .dark ? 0.08 : 0.05))
        }
        .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopWindowStatusBar")
        .onChange(of: status.issue) { showsIssue = false }
    }

    private var commandHistoryButton: some View {
        Button(action: workspace.toggleCommandHistory) {
            Label(studioText("命令记录"), systemImage: "clock.arrow.circlepath")
                .foregroundStyle(workspace.showingCommandHistory ? palette.reference : palette.muted)
                .padding(.horizontal, 5)
                .frame(height: 24)
                .background(workspace.showingCommandHistory ? palette.reference.opacity(0.15) : .clear,
                            in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(studioText("命令执行记录"))
        .accessibilityAddTraits(workspace.showingCommandHistory ? .isSelected : [])
        .accessibilityIdentifier("desktopCommandHistory")
    }

    private func statusButton(_ status: Status) -> some View {
        let hovered = hoveringStatus && !busy
        let showsRefresh = hovered && status.issue == nil
        let icon = showsRefresh ? "arrow.clockwise" : status.icon
        let actionHint = studioText(status.issue == nil ? "刷新资源（⌘R）" : "查看错误详情")

        return Button {
            if status.issue == nil { refresh() }
            else { showsIssue.toggle() }
        } label: {
            Label {
                Text(status.title)
                    .foregroundStyle(status.issue == nil ? palette.muted : status.tint)
            } icon: {
                Group {
                    if busy && status.issue == nil && !reduceMotion {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: icon == "circle.fill" ? 7 : 11))
                            .foregroundStyle(status.tint)
                    }
                }
                .frame(width: 15)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 5)
            .frame(height: 24)
            .background(hovered ? palette.well : .clear, in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(busy && workspace.connection == nil)
        .onHover { hoveringStatus = $0 }
        .help(busy ? status.title : actionHint)
        .accessibilityIdentifier("desktopConnectionStatus")
        .popover(isPresented: $showsIssue, arrowEdge: .top) {
            if let issue = status.issue { issueDetails(issue) }
        }
    }

    private func issueDetails(_ issue: String) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            ViewThatFits(in: .vertical) {
                Text(issue).fixedSize(horizontal: false, vertical: true)
                ScrollView { Text(issue).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .font(.callout)
            .lineLimit(nil)
            .textSelection(.enabled)
            .frame(width: 350, alignment: .leading)
            .frame(maxHeight: 190)

            Button(studioText("重试")) {
                showsIssue = false
                refresh()
            }
            .accessibilityIdentifier("desktopStatusRetry")
        }
        .padding(14)
    }

    private func resourceStats(_ updatedAt: Date) -> some View {
        let cluster = workspace.kind.hasClusterWorkbench && !workspace.batchMode
        let total = workspace.rows.count
        let visible = workspace.visibleResourceCount
        let count = cluster ? studioText("\(total.formatted()) 个资源") : studioText("\(visible) / \(total) 个资源")
        let time = updatedAt.formatted(.dateTime.hour().minute().second().locale(locale))
        let lastUpdate = Text(studioText("更新于 ") + time)
            .monospacedDigit()
            .accessibilityIdentifier("desktopStatusUpdatedAt")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                resourceCount(count)
                Text("·").accessibilityHidden(true)
                if workspace.autoRefresh {
                    Text(workspace.watchIsDisconnected() ? studioText("连接已中断")
                         : workspace.watching ? studioText("实时更新")
                         : workspace.hasWatchCheckpoint ? studioText("正在连接实时更新…") : studioText("定时刷新"))
                        .help(workspace.watchIssue ?? "")
                        .accessibilityIdentifier("desktopWatchMode")
                } else {
                    Text(studioText("手动更新"))
                }
                Text("·").accessibilityHidden(true)
                lastUpdate
            }
            .fixedSize()
            HStack(spacing: 8) {
                resourceCount(count)
                Text("·").accessibilityHidden(true)
                lastUpdate
            }
            .fixedSize()
            resourceCount(count).fixedSize()
            Text(cluster ? total.formatted() : "\(visible) / \(total)").monospacedDigit().fixedSize()
                .accessibilityLabel(count)
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private func resourceCount(_ count: String) -> some View {
        HStack(spacing: 6) {
            Text(workspace.kind.hasClusterWorkbench ? workspace.kind.clusterTitle : workspace.resourceTitle).fontWeight(.medium)
            Text(count).monospacedDigit()
            if workspace.kind == .pods, let issue = workspace.metricsIssue {
                Image(systemName: "chart.bar.xaxis")
                    .foregroundStyle(palette.warning)
                    .help(studioText("指标不可用") + "\n" + issue)
                    .accessibilityLabel(studioText("指标不可用"))
            }
            if workspace.kind.hasClusterWorkbench && !workspace.batchMode {
                clusterStatusDetails
            }
        }
        .accessibilityIdentifier("desktopStatusResourceCount")
    }

    @ViewBuilder private var clusterStatusDetails: some View {
        let kind = workspace.kind
        let configured = workspace.clusterNamespaceScope.configuredNames != nil
        if kind.clusterScoped {
            let scope = studioText("集群级")
            let note = configured && kind == .nodes ? studioText("Pod 仅含已配置的命名空间")
                : configured && kind == .namespaces ? studioText("配额仅含已配置的命名空间") : scope
            Label(scope, systemImage: "square.stack.3d.up").labelStyle(.iconOnly)
                .help(note).accessibilityLabel(note)
        }
        if let issue = workspace.clusterData?.metricsIssue ?? workspace.clusterData?.inventoryIssue {
            let title = studioText("部分指标不可用")
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .help(title + "\n" + issue)
                .accessibilityLabel(title)
        }
    }
}
