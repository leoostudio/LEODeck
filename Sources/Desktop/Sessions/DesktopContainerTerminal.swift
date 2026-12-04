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
            Text(request.action.title).font(.headline)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace)
            LabeledContent("Pod", value: target.resource.name)
            Picker(studioText("容器"), selection: $container) {
                ForEach(containers.isEmpty ? request.containers : containers.map(\.name), id: \.self) { Text($0).tag($0) }
            }
            .disabled(preparing || submitting)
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
                let row = try await loadAndAuthorize()
                try Task.checkCancellation()
                try validateScope()
                containers = row.pod?.containers ?? []
                if !containers.contains(where: { $0.name == container }), let first = containers.first {
                    container = containers.first(where: \.isRunning)?.name ?? first.name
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
        guard workspace.containerRequest?.id == request.id, request.namespace == workspace.namespace,
              workspace.matches(target.connection, workbench: workbench) else { throw ResourceMutationFailure.changedScope }
    }

    private func loadAndAuthorize() async throws -> DesktopResourceRow {
        try await WorkloadMaintenance.requirePodStreamAccess(request.action.subresource, target: target)
        return try await DesktopResourceReader.row(target.resource, in: target.connection)
    }

    private func launch() {
        let chosen = container
        guard !preparing, !submitting, scopeIssue == nil, problem == nil, containerIssue == nil else { return }
        submitting = true
        task = Task {
            defer { submitting = false }
            do {
                let row = try await loadAndAuthorize()
                try Task.checkCancellation()
                try validateScope()
                guard let current = row.pod?.containers.first(where: { $0.name == chosen }), current.isRunning else {
                    throw DesktopReadError(studioText("目标容器未运行或已被替换。"))
                }
                let session = DesktopContainerSession(request: request, container: chosen, maintenance: workspace.maintenance)
                try session.start(in: current)
                workspace.addContainerSession(session)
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

    var body: some View {
        if let session = workspace.containerSessions.first(where: { $0.id == workspace.activeContainerSession }) {
            VStack(spacing: 8) {
                Picker(studioText("终端会话"), selection: $workspace.activeContainerSession) {
                    ForEach(workspace.containerSessions) { item in
                        Text(item.title).tag(Optional(item.id))
                    }
                }
                .labelsHidden().accessibilityLabel(studioText("终端会话"))
                DesktopContainerConsole(session: session,
                                        isVisible: workspace.sessionsVisible,
                                        retryIssue: workspace.sessionLaunchIssue(for: session.request.target),
                                        revealsIssue: workspace.sessionIssueDetail == .container(session.id),
                                        dismissIssue: workspace.dismissSessionIssue,
                                        retry: { workspace.retryContainerSession(session) },
                                        close: { workspace.removeContainerSession(session) })
                    .id(session.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(10)
        } else {
            ContentUnavailableView(studioText("暂无终端会话"), systemImage: "terminal")
        }
    }
}

private struct DesktopContainerConsole: View {
    @ObservedObject var session: DesktopContainerSession
    let isVisible: Bool
    let retryIssue: String?
    let revealsIssue: Bool
    let dismissIssue: () -> Void
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                DesktopTerminalStatusMark(status: session.presentationStatus)
                    .accessibilityIdentifier("desktopTerminalStatus")
                Spacer()
                if session.running {
                    Button(studioText("停止")) { session.stop() }.accessibilityIdentifier("desktopTerminalStop")
                } else {
                    if session.failed {
                        Button(studioText("重试"), action: retry)
                            .disabled(retryIssue != nil)
                            .help(retryIssue ?? studioText("重试"))
                    }
                    Button(studioText("关闭")) { close() }
                }
            }
            .font(.caption)
            if revealsIssue {
                DesktopTerminalIssueDetails(status: session.presentationStatus, dismiss: dismissIssue)
            }
            DesktopTerminalSurface(display: session.display, running: session.running, interactive: session.interactive,
                                   isVisible: isVisible, send: session.send, resize: session.resize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DesktopLocalTerminalPane: View {
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        if let session = workspace.localTerminal {
            DesktopLocalTerminalConsole(session: session, isVisible: workspace.sessionsVisible,
                                        revealedIssue: workspace.sessionIssueDetail, dismissIssue: workspace.dismissSessionIssue,
                                        start: workspace.startLocalTerminal)
        } else {
            DesktopTerminalStatusMark(status: .init(phase: .connecting, title: studioText("正在启动本地终端…")))
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .task { workspace.startLocalTerminal() }
        }
    }
}

private struct DesktopLocalTerminalConsole: View {
    @ObservedObject var session: DesktopLocalTerminalSession
    let isVisible: Bool
    let revealedIssue: DesktopSessionIssueTarget?
    let dismissIssue: () -> Void
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                DesktopTerminalStatusMark(status: session.presentationStatus)
                    .accessibilityIdentifier("desktopLocalTerminalStatus")
                if let warning = session.scopeWarning {
                    DesktopTerminalStatusMark(status: warning, detail: session.scopeIssue)
                        .accessibilityIdentifier("desktopLocalTerminalScopeIssue")
                }
                Spacer()
                if session.running {
                    Button(studioText("停止"), action: session.stop).disabled(session.stopping)
                } else {
                    Button(studioText("启动会话"), action: start)
                }
            }
            .font(.caption)
            if revealedIssue == .localTerminal {
                DesktopTerminalIssueDetails(status: session.presentationStatus, dismiss: dismissIssue)
            } else if revealedIssue == .localScope, let warning = session.scopeWarning {
                DesktopTerminalIssueDetails(status: warning, detail: session.scopeIssue, dismiss: dismissIssue)
            }
            DesktopTerminalSurface(display: session.display, running: session.running && !session.stopping,
                                   interactive: true, isVisible: isVisible, send: session.send, resize: session.resize)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("desktopLocalTerminalPane")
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
    let send: (String) -> Void
    let resize: (Int, Int) -> Void
    @State private var inputFocused = false

    private var acceptsInput: Bool { running && interactive }

    private var inputHint: String? {
        guard running else { return nil }
        if !interactive { return studioText("仅显示输出 · 容器未启用输入") }
        return inputFocused ? studioText("可键入命令 · ⌘V 粘贴") : studioText("点击终端输入 · ⌘V 粘贴")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopTTYView(display: display, acceptsInput: acceptsInput, autoFocus: isVisible && acceptsInput,
                           help: inputHint, send: send, focusChanged: { inputFocused = $0 })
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
            if let inputHint {
                Text(inputHint)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(inputHint)
                    .accessibilityIdentifier("desktopTerminalInputHint")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DesktopTTYView: NSViewRepresentable {
    let display: DesktopTerminalScreen.Display
    let acceptsInput: Bool
    let autoFocus: Bool
    let help: String?
    let send: (String) -> Void
    let focusChanged: (Bool) -> Void

    func makeNSView(context: Context) -> TerminalScrollView {
        TerminalScrollView()
    }

    func updateNSView(_ view: TerminalScrollView, context: Context) {
        let terminal = view.terminal
        terminal.send = acceptsInput ? send : nil
        terminal.focusChanged = focusChanged
        terminal.setAccessibilityHelp(help)
        terminal.setAutoFocus(autoFocus)
        terminal.cursor = acceptsInput ? display.cursor : nil
        if terminal.string != display.text {
            terminal.string = display.text
            terminal.scrollRangeToVisible(NSRange(location: display.text.utf16.count, length: 0))
        }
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

private final class TerminalTextView: NSTextView {
    var send: ((String) -> Void)?
    var focusChanged: ((Bool) -> Void)?
    var cursor: DesktopTerminalScreen.Cursor? {
        didSet { if cursor != oldValue { needsDisplay = true } }
    }
    private var autoFocus = false
    private var focusPending = false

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
        if send != nil, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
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
        if let text = NSPasteboard.general.string(forType: .string) { send?(text) }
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
