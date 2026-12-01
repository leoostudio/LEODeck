import AppKit
import SwiftUI

struct DesktopContainerRequest: Identifiable {
    let id = UUID()
    let action: DesktopContainerOperation
    let target: MaintenanceTarget
    let namespace: DesktopNamespace
    let containers: [String]
    let initialContainer: String
}

@MainActor
final class DesktopContainerSession: ObservableObject, Identifiable {
    let id = UUID()
    let request: DesktopContainerRequest
    let container: String

    @Published private(set) var running = true
    @Published private(set) var status = studioText("正在连接容器，等待输出…")
    @Published private(set) var failed = false
    @Published private(set) var output = ""
    private(set) var interactive = false

    private let maintenance: MaintenanceSessions
    private var process: DesktopPTY?
    private var screen = DesktopTerminalScreen()
    private var stopped: String?
    private var receivedOutput = false

    init(request: DesktopContainerRequest, container: String, maintenance: MaintenanceSessions) {
        self.request = request
        self.container = container
        self.maintenance = maintenance
    }

    var title: String { request.target.title + " / " + container }

    var presentationStatus: StudioStatus {
        let severity: StudioStatusSeverity
        if failed { severity = .failure }
        else if !running { severity = .neutral }
        else { severity = receivedOutput ? .healthy : .attention }
        return StudioStatus(title: status, severity: severity)
    }

    func start(in selected: PodResult.Container) throws {
        interactive = request.action == .shell || selected.stdin
        process = try DesktopPTY(request.action.command(for: request.target, container: selected)) { [weak self] data in
            DispatchQueue.main.async { self?.receive(data) }
        } didExit: { [weak self] status in
            DispatchQueue.main.async { self?.finished(status) }
        }
    }

    func send(_ text: String) {
        if running && interactive { process?.send(text) }
    }

    func resize(columns: Int, rows: Int) {
        screen.resize(columns: columns, rows: rows)
        process?.resize(columns: columns, rows: rows)
    }

    func stop(_ reason: String = studioText("终端会话已停止")) {
        guard running else { return }
        stopped = reason
        running = false
        status = reason
        process?.stop()
        record(reason, failed: false)
    }

    private func receive(_ data: Data) {
        guard running else { return }
        screen.receive(data)
        output = screen.text
        if !receivedOutput, !output.trimmed.isEmpty {
            receivedOutput = true
            status = studioText("终端收到输出")
            record(status, failed: false)
        }
    }

    private func finished(_ exit: Int32) {
        running = false
        process = nil
        if stopped != nil { return }
        failed = exit != 0
        let diagnostic = output.lowercased()
        if exit == 0 { status = studioText("终端会话已结束") }
        else if diagnostic.contains("forbidden") || diagnostic.contains("permission denied") {
            status = studioText("权限不足 · pods/\(request.action.subresource)")
        } else if request.action == .shell, diagnostic.contains("/bin/sh"),
                  diagnostic.contains("no such file") || diagnostic.contains("executable file not found") || diagnostic.contains("not found") {
            status = studioText("容器内找不到 /bin/sh，无法启动 Shell。")
        } else if diagnostic.contains("is not running") || diagnostic.contains("container not found") {
            status = studioText("目标容器未运行或已被替换。")
        } else if diagnostic.contains("unable to upgrade") || diagnostic.contains("error dialing backend") {
            status = studioText("无法建立容器连接，请查看终端输出。")
        } else { status = studioText("终端会话已退出（\(exit)）") }
        record(status, failed: failed)
    }

    private func record(_ message: String, failed: Bool) {
        maintenance.record(request.action.title, target: request.target, detail: container + " · " + message, failed: failed)
    }
}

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
        guard !workbench.isReadOnly(target.connection.context.name) else { throw ConfigurationFailure.readOnly }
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
                                        retryIssue: workspace.sessionLaunchIssue(for: session.request.target),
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
    let retryIssue: String?
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                StudioStatusLabel(session.presentationStatus).accessibilityIdentifier("desktopTerminalStatus")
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
            DesktopTTYView(output: session.output, acceptsInput: session.running && session.interactive, send: session.send)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: 6))
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                    let advance = ("W" as NSString).size(withAttributes: [.font: font]).width
                    let lineHeight = ceil(font.ascender - font.descender + font.leading)
                    let columns = max(20, min(240, Int((size.width - 24) / max(1, advance))))
                    let rows = max(4, min(160, Int((size.height - 14) / max(1, lineHeight))))
                    session.resize(columns: columns, rows: rows)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DesktopTTYView: NSViewRepresentable {
    let output: String
    let acceptsInput: Bool
    let send: (String) -> Void

    func makeNSView(context: Context) -> TerminalScrollView {
        let view = TerminalScrollView()
        view.terminal.send = acceptsInput ? send : nil
        return view
    }

    func updateNSView(_ view: TerminalScrollView, context: Context) {
        view.terminal.send = acceptsInput ? send : nil
        if view.terminal.string != output {
            view.terminal.string = output
            view.terminal.scrollRangeToVisible(NSRange(location: output.utf16.count, length: 0))
        }
    }
}

private final class TerminalScrollView: NSScrollView {
    let terminal = TerminalTextView()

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
