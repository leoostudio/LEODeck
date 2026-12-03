import Combine
import Foundation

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
    @Published private(set) var display = DesktopTerminalScreen().display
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
        let updatedDisplay = screen.display
        if display != updatedDisplay { display = updatedDisplay }
        if !receivedOutput, !display.text.trimmed.isEmpty {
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
        record(status, failed: failed)
    }

    private func record(_ message: String, failed: Bool) {
        maintenance.record(request.action.title, target: request.target, detail: container + " · " + message, failed: failed)
    }
}
