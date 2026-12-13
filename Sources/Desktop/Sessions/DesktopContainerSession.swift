import Combine
import Foundation

struct DesktopTerminalStatus: Equatable {
    enum Phase: Equatable {
        case idle, connecting, running, stopping, stopped, exited, interrupted, failed
    }

    let phase: Phase
    let title: String

    var issueSeverity: StudioStatusSeverity? {
        switch phase {
        case .failed: .failure
        case .interrupted: .attention
        default: nil
        }
    }
}

struct DesktopContainerRequest: Identifiable {
    let id = UUID()
    let action: DesktopContainerOperation
    let target: MaintenanceTarget
    let namespace: DesktopNamespace
    let containers: [String]
    let initialContainer: String
    var choosesRunningContainers = false

    func readAuthorizedPod() async throws -> DesktopResourceRow {
        try await WorkloadMaintenance.requirePodStreamAccess(action.subresource, target: target)
        return try await DesktopResourceReader.row(target.resource, in: target.connection)
    }
}

@MainActor
final class DesktopContainerSession: ObservableObject, Identifiable {
    let id = UUID()
    let startedAt = Date()
    let request: DesktopContainerRequest
    let container: String

    @Published private(set) var running = true
    @Published private(set) var status = studioText("正在连接容器，等待输出…")
    @Published private(set) var failed = false
    @Published private(set) var display = DesktopTerminalScreen().display
    private(set) var interactive = false

    private let maintenance: MaintenanceSessions
    private var process: DesktopPTY?
    private var output: DesktopTerminalOutput?
    private var size = (columns: 80, rows: 24)
    private var stopPhase: DesktopTerminalStatus.Phase?
    private var receivedOutput = false

    init(request: DesktopContainerRequest, container: String, maintenance: MaintenanceSessions) {
        self.request = request
        self.container = container
        self.maintenance = maintenance
    }

    var title: String { request.target.title + " / " + container }

    var inputTarget: DesktopTerminalPaste.Target? {
        running && interactive ? .init(id: id, title: title) : nil
    }

    var presentationStatus: DesktopTerminalStatus {
        let phase: DesktopTerminalStatus.Phase
        if let stopPhase { phase = stopPhase }
        else if failed { phase = .failed }
        else if !running { phase = .exited }
        else { phase = receivedOutput ? .running : .connecting }
        return .init(phase: phase, title: status)
    }

    func start(in selected: PodResult.Container, useDefaultPrompt: Bool = false) throws {
        interactive = request.action == .shell || selected.stdin
        let command = request.action.command(for: request.target, container: selected, useDefaultPrompt: useDefaultPrompt)
        let output = DesktopTerminalOutput(columns: size.columns, rows: size.rows) { [weak self] display in
            self?.present(display)
        }
        process = try DesktopPTY(command) { data in
            output.receive(data)
        } didExit: { [weak self] status in
            output.finish { [weak self] in self?.finished(status) }
        }
        self.output = output
        if size != (80, 24) { process?.resize(columns: size.columns, rows: size.rows) }
    }

    func send(_ text: String) {
        if running && interactive { process?.send(text) }
    }

    func resize(columns: Int, rows: Int) {
        size = (columns, rows)
        output?.resize(columns: columns, rows: rows)
        process?.resize(columns: columns, rows: rows)
    }

    func stop(_ reason: String? = nil) {
        guard running else { return }
        let message = reason ?? studioText("终端会话已停止")
        stopPhase = reason == nil ? .stopped : .interrupted
        running = false
        status = message
        process?.stop()
        record(message, outcome: .stopped)
    }

    private func present(_ updatedDisplay: DesktopTerminalScreen.Display) {
        guard running else { return }
        if display != updatedDisplay { display = updatedDisplay }
        if !receivedOutput, !display.text.trimmed.isEmpty {
            receivedOutput = true
            status = studioText("终端收到输出")
            record(status, outcome: .succeeded)
        }
    }

    private func finished(_ exit: Int32) {
        running = false
        process = nil
        output = nil
        if stopPhase != nil { return }
        failed = exit != 0
        let diagnostic = display.text.lowercased()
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
        record(status, outcome: failed ? .failed : .succeeded)
    }

    private func record(_ message: String, outcome: MaintenanceRecord.Outcome) {
        maintenance.record(request.action.title, target: request.target, detail: container + " · " + message, outcome: outcome)
    }
}

extension DesktopWorkspace {
    var runningTerminalTitles: [String] {
        var titles = containerSessions.filter(\.running).map(\.title)
        if let local = localTerminal?.inputTarget { titles.insert(local.title, at: 0) }
        return titles
    }
}
