import AppKit
import SwiftUI

struct DesktopContainerSheet: View {
    let request: DesktopContainerRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var container: String
    @State private var containers: [PodResult.Container] = []
    @State private var problem: String?
    @State private var preparing = true
    @State private var submitting = false
    @State private var task: Task<Void, Never>?
    @State private var attempt = 0

    init(request: DesktopContainerRequest, workspace: DesktopWorkspace, workbench: WorkbenchModel) {
        self.request = request
        self.workspace = workspace
        self.workbench = workbench
        _container = State(initialValue: request.initialContainer)
    }

    private var target: MaintenanceTarget { request.target }
    private var selected: PodResult.Container? { containers.first { $0.name == container } }
    private var containerIssue: String? {
        guard !preparing, problem == nil else { return nil }
        guard let selected, selected.isRunning else { return studioText("目标容器未运行或已被替换。") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(request.choosesRunningContainers ? studioText("进入容器") : DesktopSessionLaunch.container(request.action).title)
                    .font(.headline)
                Spacer()
                if workspace.shows(.aiAssistant) {
                    DesktopLocalGuide(label: studioText("核对容器"), lines: [
                        scopeIssue != nil ? studioText("先核对环境和只读保护，再确认 Pod 身份。")
                            : containerIssue != nil ? studioText("容器可能已替换或未运行，请重新读取并核对。")
                            : studioText("核对容器是否运行。新建 Shell 需要镜像支持，附着会连接现有进程。"),
                        studioText("只需观察时优先查看日志或仅输出模式。终端内容不参与诊断。")
                    ])
                }
            }
            Text(request.action.sessionDescription).font(.callout).foregroundStyle(.secondary)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace)
            LabeledContent("Pod", value: target.resource.name)
            Picker(studioText("容器"), selection: $container) {
                ForEach(preparing ? request.containers : containers.map(\.name), id: \.self) { Text($0).tag($0) }
            }
            .disabled(preparing || submitting)
            .accessibilityIdentifier("desktopTerminalContainer")
            if let problem = scopeIssue ?? problem ?? containerIssue {
                StudioStatusLabel(StudioStatus(title: problem, severity: .attention)).textSelection(.enabled)
                    .accessibilityIdentifier("desktopTerminalError")
                if scopeIssue == nil {
                    Button(studioText("重新读取并核对")) { attempt += 1 }
                        .disabled(preparing || submitting)
                }
            } else if request.action == .attach, let selected, !selected.stdin {
                Text(studioText("目标进程未开启标准输入，本次附着仅显示输出。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if preparing || submitting { ProgressView().controlSize(.small) }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
                Button(studioText("启动会话")) { launch() }.keyboardShortcut(.defaultAction)
                    .disabled(preparing || submitting || problem != nil || scopeIssue != nil || containerIssue != nil)
                    .accessibilityIdentifier("desktopTerminalConfirm")
            }
        }
        .padding(20).frame(width: 480)
        .task(id: attempt) {
            preparing = true
            problem = nil
            defer { preparing = false }
            do {
                try validateScope()
                let row = try await request.readAuthorizedPod()
                try Task.checkCancellation()
                try validateScope()
                let current = row.pod?.containers ?? []
                containers = request.choosesRunningContainers ? current.filter(\.isRunning) : current
                if !containers.contains(where: { $0.name == container }), let first = containers.first {
                    container = containers.first(where: { $0.isRunning && $0.name == row.pod?.defaultContainer })?.name
                        ?? containers.first(where: \.isRunning)?.name ?? first.name
                }
            } catch is CancellationError { return }
            catch { fail(error) }
        }
        .onDisappear { task?.cancel() }
        .interactiveDismissDisabled(submitting)
    }

    private var scopeIssue: String? {
        do { try validateScope(); return nil } catch { return error.localizedDescription }
    }

    private func validateScope() throws {
        guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
        guard workspace.dialogs.containerRequest?.id == request.id, request.namespace == workspace.namespace,
              workspace.matches(target.connection, workbench: workbench) else { throw ResourceMutationFailure.changedScope }
    }

    private func launch() {
        let chosen = container
        guard !preparing, !submitting, scopeIssue == nil, problem == nil, containerIssue == nil else { return }
        submitting = true
        task = Task {
            defer { submitting = false }
            do {
                try await workspace.startContainerSession(request, container: chosen, validate: validateScope)
                dismiss()
            } catch is CancellationError { return }
            catch { fail(error) }
        }
    }

    private func fail(_ error: any Error) {
        problem = error.localizedDescription
        workspace.maintenance.record(request.action.title, target: target, detail: error.localizedDescription, failed: true)
    }
}

struct DesktopContainerPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    let launchError: String?
    let launch: (DesktopContainerOperation) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var closingSession: DesktopContainerSession?

    private var launchIssue: String? { workspace.sessionLaunchIssue() }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sessionBar
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                terminalContent
                connectionNotices
                if let detail = launchIssue ?? launchError {
                    Text(detail).font(.caption).foregroundStyle(palette.warning).textSelection(.enabled)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .alert(studioText("关闭终端会话？"), isPresented: Binding(
            get: { closingSession != nil }, set: { if !$0 { closingSession = nil } }
        ), presenting: closingSession) { session in
            Button(studioText("取消"), role: .cancel) { closingSession = nil }
            Button(studioText("关闭"), role: .destructive) { workspace.removeContainerSession(session) }
        } message: { session in
            Text(session.title + "\n" + studioText("关闭会断开终端连接并清除该会话的输出。"))
        }
    }

    private var sessionBar: some View {
        HStack(spacing: 6) {
            if !workspace.containerSessions.isEmpty {
                ViewThatFits(in: .horizontal) {
                    sessionTabs.fixedSize(horizontal: true, vertical: false)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) { sessionTabs }
                        .scrollIndicators(.hidden)
                        .onChange(of: workspace.activeContainerSession, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }
            }
            Menu {
                ForEach(DesktopContainerOperation.allCases, id: \.self) { operation in
                    Button {
                        launch(operation)
                    } label: {
                        Text(DesktopSessionLaunch.container(operation).title + "…")
                        Text(operation.sessionDescription)
                    }
                }
            } label: {
                Label(studioText("新建终端会话"), systemImage: "plus").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(launchIssue != nil)
            .help(launchIssue ?? studioText("新建终端会话"))
            .accessibilityIdentifier("desktopContainerSessionAdd")
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("终端会话"))
    }

    private var sessionTabs: some View {
        HStack(spacing: 4) {
            ForEach(workspace.containerSessions) { session in
                sessionTab(session).id(session.id)
            }
        }
    }

    private func sessionTab(_ session: DesktopContainerSession) -> some View {
        let selected = workspace.activeContainerSession == session.id
        let mode = session.request.action
        let target = session.request.target
        let detail = [target.connection.context.name, target.resource.namespace, session.title,
                      DesktopSessionLaunch.container(mode).title].joined(separator: " · ")
        return HStack(spacing: 4) {
            Button { workspace.activeContainerSession = session.id } label: {
                HStack(spacing: 4) {
                    DesktopTerminalTabMark(session: session, status: { $0.presentationStatus })
                    if mode == .attach {
                        Image(systemName: "link").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    Text(target.resource.name).fontWeight(selected ? .semibold : .regular).truncationMode(.middle)
                    Text(session.container).foregroundStyle(.secondary).truncationMode(.middle)
                }
                .lineLimit(1)
                .frame(maxWidth: 210, alignment: .leading)
                .padding(.vertical, 4)
            }
            .accessibilityLabel(detail)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(detail)
            Button {
                if session.running { closingSession = session }
                else { workspace.removeContainerSession(session) }
            } label: {
                Label(studioText("关闭"), systemImage: "xmark").labelStyle(.iconOnly)
                    .padding(3)
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel(studioText("关闭") + " · " + session.title)
            .accessibilityIdentifier("desktopContainerSessionClose")
            .help(studioText("关闭") + " · " + session.title)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 5)
        .background(selected ? palette.reference.opacity(0.14) : .clear, in: .rect(cornerRadius: 5))
    }

    @ViewBuilder private var connectionNotices: some View {
        if let request = workspace.pendingPodTerminal {
            ProgressView(request.target.title + " / " + request.initialContainer)
                .controlSize(.small)
                .accessibilityIdentifier("desktopPodTerminalConnecting")
        }
        if let issue = workspace.podTerminalIssue {
            let retryIssue = workspace.sessionLaunchIssue(for: issue.request.target)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(issue.message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(palette.critical).textSelection(.enabled)
                    .accessibilityIdentifier("desktopPodTerminalIssue")
                Spacer(minLength: 0)
                Button(studioText("重试"), action: workspace.retryFailedPodTerminal)
                    .disabled(retryIssue != nil)
                    .help(retryIssue ?? studioText("重试"))
                Button(action: workspace.dismissPodTerminalIssue) {
                    Label(studioText("关闭"), systemImage: "xmark").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .controlSize(.small)
        }
    }

    @ViewBuilder private var terminalContent: some View {
        if let session = workspace.containerSessions.first(where: { $0.id == workspace.activeContainerSession }) {
            DesktopContainerConsole(session: session,
                                     isVisible: workspace.visibleSessionTab == .terminal,
                                     retryIssue: workspace.sessionLaunchIssue(for: session.request.target),
                                     revealsIssue: workspace.sessionIssueDetail == .container(session.id),
                                     dismissIssue: workspace.dismissSessionIssue,
                                     retry: { workspace.retryContainerSession(session) })
                .id(session.id)
        } else if workspace.pendingPodTerminal == nil && workspace.podTerminalIssue == nil {
            ContentUnavailableView(studioText("暂无终端会话"), systemImage: "terminal")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Spacer(minLength: 0)
        }
    }
}

private struct DesktopContainerConsole: View {
    @Environment(\.desktopGuidanceEnabled) private var guidance
    @ObservedObject var session: DesktopContainerSession
    let isVisible: Bool
    let retryIssue: String?
    let revealsIssue: Bool
    let dismissIssue: () -> Void
    let retry: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var scope: String {
        let target = session.request.target
        return target.connection.context.name + " / " + target.resource.namespace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let status = session.presentationStatus
            DesktopTerminalSurface(display: session.display, running: session.running, interactive: session.interactive,
                                   isVisible: isVisible, target: { session.inputTarget }, send: session.send, resize: session.resize, scope: scope,
                                   endedHint: session.failed ? nil : status.title)
            if session.failed {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if revealsIssue {
                        DesktopTerminalIssueDetails(status: status, dismiss: dismissIssue)
                    } else {
                        Label(status.title, systemImage: "exclamationmark.octagon")
                            .foregroundStyle(WorkbenchPalette(scheme: scheme).critical)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("desktopTerminalStatus")
                    }
                    Spacer(minLength: 0)
                    if guidance {
                        DesktopLocalGuide(label: studioText("核对容器"), lines: [
                            retryIssue != nil ? studioText("先核对环境和只读保护，再确认 Pod 身份。")
                                : studioText("先确认容器仍在运行，再核对连接方式、Shell 可用性与权限。"),
                            studioText("只需观察时优先查看日志或仅输出模式。终端内容不参与诊断。")
                        ])
                    }
                    Button(studioText("重试"), action: retry)
                        .fixedSize()
                        .disabled(retryIssue != nil)
                        .help(retryIssue ?? studioText("重试"))
                        .accessibilityIdentifier("desktopTerminalRetry")
                }
                .font(.caption)
                .controlSize(.small)
            } else if revealsIssue {
                DesktopTerminalIssueDetails(status: status, dismiss: dismissIssue)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DesktopLocalTerminalPane: View {
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        if let session = workspace.localTerminal {
            DesktopLocalTerminalConsole(session: session, isVisible: workspace.visibleSessionTab == .localTerminal,
                                        revealedIssue: workspace.sessionIssueDetail, dismissIssue: workspace.dismissSessionIssue,
                                        start: workspace.startLocalTerminal, restart: workspace.restartLocalTerminal)
        } else {
            DesktopTerminalStatusMark(status: .init(phase: .connecting, title: studioText("正在启动本地终端…")))
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .task(id: workspace.visibleSessionTab) {
                    if workspace.visibleSessionTab == .localTerminal { workspace.startLocalTerminal() }
                }
        }
    }
}

private struct DesktopLocalTerminalConsole: View {
    private enum SessionAction {
        case close, restart

        var title: String { self == .close ? studioText("关闭会话") : studioText("重启终端") }
        var icon: String { self == .close ? "xmark" : "arrow.clockwise" }
        var confirmation: String { self == .close ? studioText("关闭本地终端会话？") : studioText("重启本地终端？") }
        var message: String {
            self == .close
                ? studioText("关闭会结束当前 Shell，可能中断正在运行的命令。屏幕输出会保留。")
                : studioText("重启会结束当前 Shell，可能中断正在运行的命令，并清空屏幕输出。")
        }
    }

    @ObservedObject var session: DesktopLocalTerminalSession
    @Environment(\.desktopGuidanceEnabled) private var guidance
    let isVisible: Bool
    let revealedIssue: DesktopSessionIssueTarget?
    let dismissIssue: () -> Void
    let start: () -> Void
    let restart: () -> Void
    @State private var pendingAction: SessionAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopTerminalSurface(display: session.display, running: session.running && !session.stopping,
                                   interactive: true, isVisible: isVisible, target: { session.inputTarget }, send: session.send, resize: session.resize,
                                   showsInputHint: false)
            footer
            if revealedIssue == .localTerminal {
                DesktopTerminalIssueDetails(status: session.presentationStatus, dismiss: dismissIssue)
            } else if revealedIssue == .localScope, let warning = session.scopeWarning {
                DesktopTerminalIssueDetails(status: warning, detail: session.scopeIssue, dismiss: dismissIssue)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("desktopLocalTerminalPane")
        .alert(pendingAction?.confirmation ?? "", isPresented: Binding(
            get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }
        ), presenting: pendingAction) { action in
            Button(studioText("取消"), role: .cancel) { pendingAction = nil }
            Button(action.title, role: .destructive) {
                pendingAction = nil
                if action == .close { session.stop() }
                else { restart() }
            }
        } message: { action in
            Text(action.message)
        }
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                statusAndScope.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                sessionActions(compact: false)
            }
            HStack(spacing: 6) {
                statusAndScope
                Spacer(minLength: 0)
                sessionActions(compact: true)
            }
        }
        .font(.caption)
        .controlSize(.small)
        .accessibilityIdentifier("desktopLocalTerminalFooter")
    }

    private var statusAndScope: some View {
        let status = session.presentationStatus
        let title = status.phase == .running ? studioText("运行中") : status.title
        return HStack(spacing: 5) {
            DesktopTerminalStatusMark(status: status)
                .accessibilityIdentifier("desktopLocalTerminalStatus")
            Text(title).foregroundStyle(.secondary).lineLimit(1).help(status.title)
            if let warning = session.scopeWarning {
                if guidance {
                    DesktopLocalGuide(label: studioText("核对环境范围"), lines: [
                        studioText("在环境设置中核对连接、只读状态和命名空间。同步未确认时，请先暂停依赖当前范围的操作。"),
                        studioText("仅检查同步状态，不读取 Shell 内容、历史记录或环境变量。")
                    ])
                }
                DesktopTerminalStatusMark(status: warning, detail: session.scopeIssue)
                    .accessibilityIdentifier("desktopLocalTerminalScopeIssue")
            } else if let scope = session.scopeTitle {
                Text("·").accessibilityHidden(true)
                Text(scope).lineLimit(1).truncationMode(.middle).help(scope)
                    .accessibilityIdentifier("desktopLocalTerminalScope")
            }
        }
    }

    @ViewBuilder private func sessionActions(compact: Bool) -> some View {
        if session.running {
            HStack(spacing: 5) {
                actionButton(.close, iconOnly: compact)
                if compact {
                    Menu {
                        actionButton(.restart, iconOnly: false)
                    } label: {
                        Label(studioText("终端操作"), systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                    .help(studioText("终端操作"))
                    .accessibilityIdentifier("desktopLocalTerminalActions")
                } else {
                    actionButton(.restart, iconOnly: false)
                }
            }
            .fixedSize()
            .disabled(session.stopping)
        } else {
            Button(action: start) { Label(studioText("启动会话"), systemImage: "play") }
                .fixedSize()
                .accessibilityIdentifier("desktopLocalTerminalStart")
        }
    }

    private func actionButton(_ action: SessionAction, iconOnly: Bool) -> some View {
        Button { pendingAction = action } label: {
            if iconOnly {
                Label(action.title, systemImage: action.icon).labelStyle(.iconOnly)
            } else {
                Label(action.title, systemImage: action.icon)
            }
        }
        .help(action.title)
        .accessibilityIdentifier(action == .close ? "desktopLocalTerminalClose" : "desktopLocalTerminalRestart")
    }
}

private struct DesktopTerminalIssueDetails: View {
    let status: DesktopTerminalStatus
    var detail: String?
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let severity = status.issueSeverity {
            let tint = WorkbenchPalette(scheme: scheme).color(for: severity)
            DesktopSessionIssueDetails(title: status.title, detail: detail, tint: tint, dismiss: dismiss)
                .padding(7)
                .background(tint.opacity(0.08), in: .rect(cornerRadius: 5))
        }
    }
}

struct DesktopTerminalTabMark<Session: ObservableObject>: View {
    @ObservedObject var session: Session
    let status: (Session) -> DesktopTerminalStatus

    var body: some View {
        DesktopTerminalStatusMark(status: status(session), compact: true)
    }
}

private struct DesktopTerminalStatusMark: View {
    let status: DesktopTerminalStatus
    var detail: String?
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let (symbol, tint) = appearance(in: WorkbenchPalette(scheme: scheme))
        if !compact && (status.phase == .failed || status.phase == .interrupted) {
            DesktopSessionStatusNotice(title: status.title, symbol: symbol, tint: tint, detail: detail)
        } else {
            DesktopSessionStatusMark(title: status.title, tint: tint, symbol: symbol, compact: compact)
        }
    }

    private func appearance(in palette: WorkbenchPalette) -> (String, Color) {
        switch status.phase {
        case .idle: ("clock", palette.muted)
        case .connecting: ("circle.dotted", palette.reference)
        case .running: ("play.circle", palette.positive)
        case .stopping: ("clock", palette.reference)
        case .stopped: ("stop.circle", palette.muted)
        case .exited: ("checkmark.circle", palette.positive)
        case .interrupted: ("exclamationmark.triangle", palette.warning)
        case .failed: ("exclamationmark.octagon", palette.critical)
        }
    }
}

private struct DesktopTerminalSurface: View {
    let display: DesktopTerminalScreen.Display
    let running: Bool
    let interactive: Bool
    let isVisible: Bool
    let target: () -> DesktopTerminalPaste.Target?
    let send: (String) -> Void
    let resize: (Int, Int) -> Void
    var scope: String? = nil
    var endedHint: String? = nil
    var showsInputHint = true
    @State private var inputFocused = false

    private var acceptsInput: Bool { isVisible && running && interactive }

    private var inputHint: String? {
        guard running else { return nil }
        if !interactive { return studioText("仅显示输出 · 容器未启用输入") }
        return inputFocused ? studioText("可键入命令 · ⌘V 粘贴") : studioText("点击终端输入 · ⌘V 粘贴")
    }

    private var shortInputHint: String {
        if !interactive { return studioText("仅显示输出") }
        return inputFocused ? studioText("可键入命令") : studioText("点击终端输入")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopTTYView(display: display, acceptsInput: acceptsInput,
                           help: inputHint, target: target, send: send, focusChanged: { inputFocused = $0 })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: 6))
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                    let advance = ("W" as NSString).size(withAttributes: [.font: font]).width
                    let lineHeight = ceil(font.ascender - font.descender + font.leading)
                    let columns = max(20, min(240, Int((size.width - 24) / max(1, advance))))
                    let rows = max(4, min(160, Int((size.height - 14) / max(1, lineHeight))))
                    resize(columns, rows)
                }
            if let scope {
                let hint = inputHint ?? endedHint
                let compactHint = running ? shortInputHint : endedHint
                ViewThatFits(in: .horizontal) {
                    statusLine(hint, scope: scope).fixedSize(horizontal: true, vertical: false)
                    statusLine(compactHint, scope: scope)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([hint, scope].compactMap { $0 }.joined(separator: " · "))
                .accessibilityIdentifier("desktopTerminalInputHint")
            } else if showsInputHint, let inputHint {
                Text(inputHint)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(inputHint)
                    .accessibilityIdentifier("desktopTerminalInputHint")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusLine(_ hint: String?, scope: String) -> some View {
        HStack(spacing: 4) {
            if let hint {
                Text(hint).help(hint)
                Text("·").accessibilityHidden(true)
            }
            Text(scope).truncationMode(.middle).layoutPriority(1).help(scope)
        }
        .lineLimit(1)
    }
}

private struct DesktopTTYView: NSViewRepresentable {
    let display: DesktopTerminalScreen.Display
    let acceptsInput: Bool
    let help: String?
    let target: () -> DesktopTerminalPaste.Target?
    let send: (String) -> Void
    let focusChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> TerminalScrollView {
        TerminalScrollView()
    }

    func updateNSView(_ view: TerminalScrollView, context: Context) {
        let terminal = view.terminal
        terminal.send = acceptsInput ? send : nil
        terminal.pasteTarget = acceptsInput ? target : nil
        terminal.focusChanged = focusChanged
        terminal.setAccessibilityHelp(help)
        terminal.setAutoFocus(acceptsInput)
        terminal.cursor = acceptsInput ? display.cursor : nil
        terminal.render(display, dark: scheme == .dark)
    }
}

private final class TerminalScrollView: NSScrollView {
    let terminal = TerminalTextView(usingTextLayoutManager: false)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        borderType = .noBorder
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        terminal.isEditable = false
        terminal.isSelectable = true
        terminal.isRichText = false
        terminal.isVerticallyResizable = true
        terminal.autoresizingMask = [.width]
        terminal.textContainer?.widthTracksTextView = true
        terminal.textContainerInset = NSSize(width: 8, height: 7)
        terminal.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        terminal.setAccessibilityLabel(studioText("交互式终端"))
        terminal.setAccessibilityIdentifier("desktopTerminalInput")
        documentView = terminal
    }

    required init?(coder: NSCoder) { nil }

}

@MainActor
enum DesktopTerminalInteraction {
    static func takesControlKey(_ responder: NSResponder?) -> Bool {
        (responder as? TerminalTextView)?.send != nil
    }

    static func confirmClose(_ sessions: [String], quitting: Bool) -> Bool {
        guard !sessions.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = quitting ? studioText("退出并断开 \(sessions.count) 个终端会话？")
            : studioText("关闭窗口并断开 \(sessions.count) 个终端会话？")
        alert.informativeText = studioText("正在运行的命令可能中断，窗口中的终端输出将被清除。")
        alert.accessoryView = preview(sessions.joined(separator: "\n"), label: studioText("活跃终端会话"))
        alert.addButton(withTitle: studioText("取消"))
        alert.addButton(withTitle: quitting ? studioText("退出 \(DeckBrand.name)") : studioText("关闭窗口"))
            .hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func preview(_ text: String, label: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 390, height: 120))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let content = NSTextView(frame: scroll.contentView.bounds)
        content.autoresizingMask = [.width]
        content.isVerticallyResizable = true
        content.isEditable = false
        content.isRichText = false
        content.textContainerInset = NSSize(width: 5, height: 5)
        content.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        content.string = text
        content.setAccessibilityLabel(label)
        scroll.documentView = content
        return scroll
    }
}

private final class TerminalTextView: NSTextView {
    private static let regularFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private static let lightPalette: [UInt32] = [0x1b1d24, 0xa12637, 0x27663c, 0x755600, 0x2858a4, 0x803a8e, 0x136671, 0x565d6c,
                                                 0x626a7b, 0xba3347, 0x147248, 0x846000, 0x275db9, 0x9133a1, 0x087381, 0x39414e]
    private static let darkPalette: [UInt32] = [0x171a20, 0xf68c95, 0x82d8a5, 0xf2c678, 0x8ab4ff, 0xd7a0f5, 0x80d4df, 0xcad1df,
                                                0x8590a3, 0xffa1a8, 0x9ce8b8, 0xffd98e, 0xa5c9ff, 0xe5b4ff, 0x9ee7f0, 0xf4f6fc]
    private var rendered: DesktopTerminalScreen.Display?
    private var renderedInDarkMode = false
    var send: ((String) -> Void)?
    var pasteTarget: (() -> DesktopTerminalPaste.Target?)?
    var focusChanged: ((Bool) -> Void)?
    var cursor: DesktopTerminalScreen.Cursor? {
        didSet { if cursor != oldValue { needsDisplay = true } }
    }
    private var autoFocus = false
    private var focusPending = false

    func render(_ display: DesktopTerminalScreen.Display, dark: Bool) {
        let textChanged = rendered?.text != display.text
        guard textChanged || rendered?.styledRuns != display.styledRuns || renderedInDarkMode != dark,
              let textStorage else { return }
        let text = NSMutableAttributedString(string: display.text, attributes: [.font: Self.regularFont, .foregroundColor: NSColor.textColor])
        for run in display.styledRuns {
            if run.style.bold { text.addAttribute(.font, value: Self.boldFont, range: run.range) }
            if let color = run.style.foreground { text.addAttribute(.foregroundColor, value: Self.color(color, dark: dark), range: run.range) }
            if let color = run.style.background { text.addAttribute(.backgroundColor, value: Self.color(color, dark: dark), range: run.range) }
        }
        let selection = selectedRanges
        textStorage.setAttributedString(text)
        rendered = display
        renderedInDarkMode = dark
        if textChanged { scrollRangeToVisible(NSRange(location: text.length, length: 0)) }
        else { selectedRanges = selection }
    }

    private static func color(_ color: DesktopTerminalScreen.Color, dark: Bool) -> NSColor {
        switch color {
        case .rgb(let red, let green, let blue): return rgb(Int(red), Int(green), Int(blue))
        case .indexed(let index):
            switch Int(index) {
            case 0..<16:
                let value = (dark ? darkPalette : lightPalette)[Int(index)]
                return rgb(Int(value >> 16), Int((value >> 8) & 0xff), Int(value & 0xff))
            case 16..<232:
                let value = Int(index) - 16
                let levels = [0, 95, 135, 175, 215, 255]
                return rgb(levels[value / 36], levels[(value / 6) % 6], levels[value % 6])
            default:
                let level = 8 + (Int(index) - 232) * 10
                return rgb(level, level, level)
            }
        }
    }

    private static func rgb(_ red: Int, _ green: Int, _ blue: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let notifications = NotificationCenter.default
        notifications.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didEndSheetNotification] {
            notifications.addObserver(self, selector: #selector(windowFocusChanged), name: name, object: window)
        }
        windowFocusChanged()
    }

    func setAutoFocus(_ enabled: Bool) {
        guard enabled != autoFocus else { return }
        autoFocus = enabled
        focusPending = enabled
        if !enabled, window?.firstResponder === self { window?.makeFirstResponder(nil) }
        focusIfPending()
    }

    @objc private func windowFocusChanged() {
        reportFocus()
        focusIfPending()
    }

    private func focusIfPending() {
        guard focusPending else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, focusPending, let window, window.isKeyWindow,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return }
            focusPending = !window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusPending = false
            reportFocus()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { reportFocus() }
        return accepted
    }

    private var hasInputFocus: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    private func reportFocus() {
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            focusChanged?(hasInputFocus)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if send != nil { window?.makeFirstResponder(self) }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let cursor, let frame = caretFrame(at: cursor), dirtyRect.intersects(frame) else { return }
        (hasInputFocus ? NSColor.keyboardFocusIndicatorColor : .secondaryLabelColor).setFill()
        frame.fill()
    }

    private func caretFrame(at cursor: DesktopTerminalScreen.Cursor) -> NSRect? {
        guard let layoutManager, let textContainer, let textStorage, let font else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let x: CGFloat
        let line: NSRect
        if cursor.utf16Offset < textStorage.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: cursor.utf16Offset)
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            x = line.minX + layoutManager.location(forGlyphAt: glyph).x
        } else if layoutManager.extraLineFragmentTextContainer === textContainer {
            line = layoutManager.extraLineFragmentRect
            x = textContainer.lineFragmentPadding
        } else if layoutManager.numberOfGlyphs > 0 {
            let glyph = layoutManager.numberOfGlyphs - 1
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            x = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxX
        } else {
            line = NSRect(x: 0, y: 0, width: 0, height: layoutManager.defaultLineHeight(for: font))
            x = textContainer.lineFragmentPadding
        }
        let advance = ("W" as NSString).size(withAttributes: [.font: font]).width
        return NSRect(x: floor(textContainerOrigin.x + x + CGFloat(cursor.virtualColumns) * advance),
                      y: floor(textContainerOrigin.y + line.minY) + 1,
                      width: 2, height: max(2, ceil(line.height) - 2))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if hasInputFocus, send != nil, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "v" {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) { return send != nil && NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue]) }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        guard hasInputFocus, let window, window.attachedSheet == nil,
              let send, let target = pasteTarget?(), let text = NSPasteboard.general.string(forType: .string) else { return }
        let paste = DesktopTerminalPaste(text: text, target: target)
        let alert = NSAlert()
        if paste.tooLarge {
            alert.messageText = studioText("粘贴内容超过 64 KiB")
            alert.informativeText = studioText("内容共 \(text.utf8.count.formatted()) 字节。未向终端发送任何内容，请缩短后重试。")
            alert.beginSheetModal(for: window)
            return
        }
        guard paste.needsReview else {
            paste.deliver(.original, to: target, send: send)
            return
        }
        alert.alertStyle = .warning
        alert.messageText = studioText("向终端粘贴 \(paste.lineCount) 行内容？")
        let ending = paste.hasTrailingNewline ? studioText("末尾含换行。") : ""
        alert.informativeText = target.title + "\n" + ending + studioText("换行或控制字符可能立即执行命令。")
        alert.accessoryView = DesktopTerminalInteraction.preview(paste.preview, label: studioText("粘贴预览"))
        alert.addButton(withTitle: studioText("取消"))
        if paste.hasTrailingNewline { alert.addButton(withTitle: studioText("去掉末尾换行并粘贴")) }
        alert.addButton(withTitle: studioText("原样粘贴")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard let self, let window, self.window === window, !isHiddenOrHasHiddenAncestor, let send = self.send else { return }
            let choice: DesktopTerminalPaste.Choice
            switch response {
            case .alertSecondButtonReturn: choice = paste.hasTrailingNewline ? .stripTrailingNewlines : .original
            case .alertThirdButtonReturn where paste.hasTrailingNewline: choice = .original
            default: choice = .cancel
            }
            paste.deliver(choice, to: pasteTarget?(), send: send)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let send, !event.modifierFlags.contains(.command) else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 123: send("\u{1B}[D")
        case 124: send("\u{1B}[C")
        case 125: send("\u{1B}[B")
        case 126: send("\u{1B}[A")
        case 51: send("\u{7F}")
        case 117: send("\u{1B}[3~")
        case 36, 76: send("\r")
        case 53: send("\u{1B}")
        default:
            if let text = event.characters { send(text) }
        }
    }
}
