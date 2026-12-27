import AppKit
import SwiftUI

private enum ForwardSessionColumns {
    static let mapping: CGFloat = 174
    static let status: CGFloat = 105
    static let actions: CGFloat = 172
    static let spacing: CGFloat = 12
    static let wideThreshold: CGFloat = 655
}

struct DesktopForwardSessionList: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var maintenance: MaintenanceSessions
    @Environment(\.colorScheme) private var scheme
    @State private var scrollPosition = ScrollPosition(idType: ForwardSession.ID.self)
    @State private var stopConfirmationID: ForwardSession.ID?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var visibleDetailID: ForwardSession.ID? {
        workspace.visibleSessionTab == .forwards ? workspace.forwardDetailID : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if maintenance.forwards.isEmpty {
                ContentUnavailableView(studioText("暂无转发会话"), systemImage: "arrow.left.arrow.right")
                    .frame(maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    let wide = geometry.size.width >= ForwardSessionColumns.wideThreshold
                    VStack(spacing: 0) {
                        if wide { tableHeader }
                        list(wide: wide)
                    }
                }
            }
            Divider()
            footer
        }
    }

    private var tableHeader: some View {
        HStack(spacing: ForwardSessionColumns.spacing) {
            Text(studioText("资源")).frame(maxWidth: .infinity, alignment: .leading)
            Text(studioText("本机地址 → 目标端口")).frame(width: ForwardSessionColumns.mapping, alignment: .leading)
            Text(studioText("状态")).frame(width: ForwardSessionColumns.status, alignment: .leading)
            Text(studioText("操作")).frame(width: ForwardSessionColumns.actions, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityHidden(true)
    }

    private func list(wide: Bool) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(maintenance.forwards) { session in
                    ForwardSessionRow(
                        session: session, wide: wide, retryIssue: workspace.sessionLaunchIssue(for: session.target),
                        showingDetails: workspace.forwardDetailID == session.id,
                        stopConfirmationID: $stopConfirmationID,
                        toggleDetails: {
                            workspace.forwardDetailID = workspace.forwardDetailID == session.id ? nil : session.id
                        },
                        retry: { workspace.retryForwardSession(session) },
                        remove: {
                            if workspace.forwardDetailID == session.id { workspace.forwardDetailID = nil }
                            maintenance.remove(session)
                        }
                    )
                    .id(session.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scrollPosition)
        .onChange(of: visibleDetailID, initial: true) { _, id in
            if let id { scrollPosition.scrollTo(id: id, anchor: .top) }
        }
        .onChange(of: stopConfirmationID) { _, id in
            if let id { scrollPosition.scrollTo(id: id, anchor: .bottom) }
        }
        .accessibilityIdentifier("desktopForwardSessionList")
    }

    private var footer: some View {
        let active = maintenance.activeCount
        let failed = maintenance.failedForwards.count
        let stopped = maintenance.forwards.count - active - failed
        return HStack(spacing: 6) {
            Text(studioText("\(active) 活动"))
            Text("·").accessibilityHidden(true)
            Text(studioText("\(failed) 失败"))
                .foregroundStyle(failed > 0 ? palette.critical : palette.muted)
            Text("·").accessibilityHidden(true)
            Text(studioText("\(stopped) 已停止"))
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(palette.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.surface)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopForwardCounts")
    }
}

private struct ForwardSessionRow: View {
    @ObservedObject var session: ForwardSession
    let wide: Bool
    let retryIssue: String?
    let showingDetails: Bool
    @Binding var stopConfirmationID: ForwardSession.ID?
    let toggleDetails: () -> Void
    let retry: () -> Void
    let remove: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var browserOpenFailed = false

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var confirmingStop: Bool { stopConfirmationID == session.id }

    private var status: (title: String, symbol: String, tint: Color) {
        switch session.state {
        case .starting: (studioText("启动中"), "circle.dotted", palette.reference)
        case .listening: (session.state.text, "checkmark.circle", palette.positive)
        case .stopping: (session.state.text, "clock", palette.reference)
        case .stopped where session.stopReason != nil: (session.state.text, "exclamationmark.triangle", palette.warning)
        case .stopped: (session.state.text, "stop.circle", palette.muted)
        case .bindingFailed, .failed: (studioText("失败"), "exclamationmark.octagon", palette.critical)
        }
    }

    private var mapping: String {
        let local = session.address ?? session.ports.local.map { "127.0.0.1:\($0)" } ?? studioText("自动端口")
        let remote = session.binding.map { String($0.remote) } ?? session.ports.remote
        return local + " → " + remote
    }

    private var issue: String? {
        if browserOpenFailed { return studioText("无法打开默认浏览器，可复制地址后手动打开。") }
        if session.state == .bindingFailed {
            return studioText("无法绑定本机端口，请更换端口或选择自动分配。")
        }
        return session.state.failed ? session.statusText : session.stopReason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            rowContent
                .padding(.horizontal, 12).padding(.vertical, 7)
            if let issue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(session.state.failed || browserOpenFailed ? palette.critical : palette.warning)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.bottom, 8)
                    .accessibilityIdentifier("desktopForwardIssue")
            }
            if showingDetails { details }
            if confirmingStop, session.active, session.state != .stopping { stopConfirmation }
            Divider()
        }
        .onChange(of: session.state) {
            if confirmingStop, !session.active || session.state == .stopping { stopConfirmationID = nil }
            browserOpenFailed = false
        }
    }

    @ViewBuilder private var rowContent: some View {
        if wide {
            HStack(spacing: ForwardSessionColumns.spacing) {
                target.frame(maxWidth: .infinity, alignment: .leading)
                portMapping.frame(width: ForwardSessionColumns.mapping, alignment: .leading)
                statusLabel.frame(width: ForwardSessionColumns.status, alignment: .leading)
                actions.frame(width: ForwardSessionColumns.actions, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    target
                    Spacer(minLength: 0)
                    statusLabel
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        portMapping.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        actions
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        portMapping
                        actions.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
    }

    private var statusLabel: some View {
        let status = status
        return Label(status.title, systemImage: status.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.tint)
            .fixedSize()
            .help(session.statusText)
            .accessibilityIdentifier("desktopForwardState")
    }

    private var target: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.target.argument).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
            Text([session.target.connection.context.name, session.target.resource.namespace]
                .filter { !$0.isEmpty }.joined(separator: " / "))
                .font(.caption).foregroundStyle(palette.muted)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .textSelection(.enabled)
        .help(session.target.title)
    }

    private var portMapping: some View {
        Text(mapping).font(.caption.monospacedDigit()).foregroundStyle(palette.ink)
            .textSelection(.enabled)
            .help(mapping)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopLocalGuide(label: studioText("检查转发状态"), lines: [
                mapping,
                session.state == .bindingFailed ? studioText("先检查本机端口占用与绑定权限，再考虑自动端口。")
                    : browserOpenFailed && session.state == .listening ? studioText("本机仍在监听。核对浏览器和协议，再检查后端响应。")
                    : studioText("先核对目标实例、就绪端点与远端监听，再检查连接中断原因。")
            ])
            if issue != session.statusText {
                Text(session.statusText).font(.callout.weight(.medium)).foregroundStyle(status.tint)
            }
            if !session.diagnostics.isEmpty {
                let diagnostics = Text(session.diagnostics).font(.caption.monospaced()).foregroundStyle(palette.ink)
                ViewThatFits(in: .vertical) {
                    diagnostics.fixedSize(horizontal: false, vertical: true)
                    ScrollView { diagnostics.frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxHeight: 132)
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .accessibilityIdentifier("desktopForwardDetails")
    }

    private var actions: some View {
        HStack(spacing: 3) {
            if let url = session.browserURL {
                action(studioText("在默认浏览器中打开"), symbol: "arrow.up.right.square", hint: url.absoluteString) {
                    guard let currentURL = session.browserURL else { return }
                    openURL(currentURL) { accepted in browserOpenFailed = !accepted && session.state == .listening }
                }
                .accessibilityIdentifier("desktopForwardOpenBrowser")
            }
            if session.state == .listening, let address = session.address {
                action(studioText("复制地址"), symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            }
            action(showingDetails ? studioText("收起转发详情") : studioText("查看详情"),
                   symbol: showingDetails ? "chevron.up" : "chevron.down", perform: toggleDetails)
            if session.active {
                action(studioText("停止"), symbol: "stop.fill", iconOnly: false, role: .destructive) {
                    stopConfirmationID = session.id
                }
                    .foregroundStyle(confirmingStop || session.state == .stopping ? palette.muted : palette.critical)
                    .disabled(confirmingStop || session.state == .stopping)
                    .accessibilityIdentifier("desktopForwardStop")
            } else {
                if session.state.failed {
                    action(studioText("重试"), symbol: "arrow.clockwise", iconOnly: false, hint: retryIssue, perform: retry)
                        .disabled(retryIssue != nil)
                        .accessibilityIdentifier("desktopForwardRetry")
                }
                action(studioText("移除转发记录"), symbol: "xmark", perform: remove)
                    .accessibilityIdentifier("desktopForwardRemove")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    private var stopConfirmation: some View {
        let message = Text(studioText("停止 \(mapping) 的转发？使用此转发的连接将断开。"))
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                message.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                confirmationActions
            }
            VStack(alignment: .leading, spacing: 6) {
                message
                confirmationActions.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.critical.opacity(0.07))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopForwardStopConfirmation")
    }

    private var confirmationActions: some View {
        HStack(spacing: 6) {
            Button(studioText("取消"), role: .cancel) { stopConfirmationID = nil }
                .keyboardShortcut(.cancelAction)
            Button(role: .destructive) {
                stopConfirmationID = nil
                session.stop()
            } label: {
                Label(studioText("停止转发"), systemImage: "stop.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(palette.critical)
            }
            .accessibilityIdentifier("desktopForwardConfirmStop")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    private func action(_ title: String, symbol: String, iconOnly: Bool = true, role: ButtonRole? = nil,
                        hint: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            if iconOnly {
                Label(title, systemImage: symbol)
                    .labelStyle(.iconOnly)
            } else {
                Label(title, systemImage: symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
        .help(hint.map { title + " · " + $0 } ?? title)
        .accessibilityHint(hint ?? "")
    }
}
