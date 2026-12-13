import Foundation
import Combine

enum ForwardBrowserScheme: String, Codable, CaseIterable, Sendable {
    case http, https
}

struct ForwardPorts: Equatable, Sendable {
    let local: Int?
    let remote: String
    let browserScheme: ForwardBrowserScheme?

    init?(local: String, remote: String, namedPorts: [String], allowedRemotePorts: [Int]? = nil,
          browserScheme: ForwardBrowserScheme? = nil) {
        let local = local.trimmed
        let remote = remote.trimmed
        if !local.isEmpty {
            guard let number = Int(local), (1...65535).contains(number) else { return nil }
            self.local = number
        } else {
            self.local = nil
        }
        if let number = Int(remote) {
            guard (1...65535).contains(number), allowedRemotePorts?.contains(number) != false else { return nil }
            self.remote = String(number)
        } else {
            guard !remote.isEmpty, namedPorts.contains(remote) else { return nil }
            self.remote = remote
        }
        self.browserScheme = browserScheme
    }

    var argument: String { (local.map(String.init) ?? "") + ":" + remote }
}

struct MaintenanceRecord: Identifiable {
    enum Outcome: Equatable {
        case submitted, succeeded, inProgress, stopped, skipped, attention, failed

        var title: String {
            switch self {
            case .submitted: studioText("已提交")
            case .succeeded: studioText("成功")
            case .inProgress: studioText("进行中")
            case .stopped: studioText("已停止")
            case .skipped: studioText("已跳过")
            case .attention: studioText("需要关注")
            case .failed: studioText("失败")
            }
        }
    }

    let id = UUID()
    let date = Date()
    let action: String
    let target: String
    let resource: String
    let scope: String
    let detail: String
    let outcome: Outcome

    init(action: String, target: MaintenanceTarget, detail: String, outcome: Outcome) {
        self.action = action
        self.target = target.title
        resource = target.argument
        let namespace = target.resource.kind.clusterScoped ? studioText("集群级") : target.resource.namespace
        scope = [target.connection.context.name, namespace].filter { !$0.isEmpty }.joined(separator: " / ")
        self.detail = detail
        self.outcome = outcome
    }

    var failed: Bool { outcome == .failed }

    var failureReason: String? {
        guard failed else { return nil }
        return detail.trimmed.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmed
        return term.isEmpty || [action, target, scope, outcome.title, detail].contains { $0.localizedStandardContains(term) }
    }
}

@MainActor
final class MaintenanceSessions: ObservableObject {
    @Published private(set) var forwards: [ForwardSession] = []
    @Published private(set) var records: [MaintenanceRecord] = []
    @Published private(set) var activeCount = 0
    var failedForwards: [ForwardSession] { forwards.filter { $0.state.failed } }
    let workloadChanged = PassthroughSubject<MaintenanceTarget, Never>()
    private var forwardPolicy = Preferences()
    private var policyUpdates: AnyCancellable?

    init(workbench: WorkbenchModel? = nil) {
        policyUpdates = workbench?.$preferences.sink { [weak self] preferences in
            self?.applyForwardPolicy(preferences)
        }
    }

    @discardableResult
    func start(_ target: MaintenanceTarget, uid: String, ports: ForwardPorts,
               inferredBrowserScheme: ForwardBrowserScheme? = nil, replacingFailed: ForwardSession.ID? = nil,
               onStartup: ((ForwardSession) -> Void)? = nil) throws -> ForwardSession {
        try validateForwardPolicy(target.connection)
        if let local = ports.local,
           forwards.contains(where: { $0.active && ($0.boundPort == local || $0.ports.local == local) }) {
            throw DesktopReadError(studioText("本机端口 \(local) 已被 \(DeckBrand.name) 的端口转发占用。"))
        }
        let session = ForwardSession(target: target, uid: uid, ports: ports,
                                     browserScheme: ports.browserScheme ?? inferredBrowserScheme,
                                     onStartup: onStartup, validate: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.validateForwardPolicy(target.connection)
        }) { [weak self] session in
            guard let self else { return }
            self.activeCount = self.forwards.count(where: \.active)
            let outcome: MaintenanceRecord.Outcome = switch session.state {
            case .starting, .stopping: .inProgress
            case .listening: .succeeded
            case .stopped: session.stopReason == nil ? .stopped : .attention
            case .bindingFailed, .failed: .failed
            }
            self.record(studioText("端口转发"), target: session.target, detail: session.statusText, outcome: outcome)
        }
        if let replacingFailed, let index = forwards.firstIndex(where: { $0.id == replacingFailed && $0.state.failed }) {
            forwards[index] = session
        } else {
            forwards.insert(session, at: 0)
        }
        session.start()
        return session
    }

    func remove(_ session: ForwardSession) {
        guard !session.active else { return }
        forwards.removeAll { $0.id == session.id }
    }

    func stopAll() { forwards.forEach { $0.stop() } }

    private func applyForwardPolicy(_ preferences: Preferences) {
        // @Published delivers the new value before the WorkbenchModel property itself is updated.
        forwardPolicy = preferences
        for session in forwards where session.active && isReadOnly(session.target.connection) {
            session.stop(reason: ConfigurationFailure.readOnly.localizedDescription)
        }
    }

    private func validateForwardPolicy(_ connection: DesktopConnection) throws {
        if isReadOnly(connection) { throw ConfigurationFailure.readOnly }
    }

    private func isReadOnly(_ connection: DesktopConnection) -> Bool {
        forwardPolicy.isContextReadOnly(connection.environmentScope, target: connection.readOnlyPolicyTarget)
    }

    func record(_ action: String, target: MaintenanceTarget, detail: String, failed: Bool) {
        record(action, target: target, detail: detail, outcome: failed ? .failed : .succeeded)
    }

    func record(_ action: String, target: MaintenanceTarget, detail: String, outcome: MaintenanceRecord.Outcome) {
        records.insert(MaintenanceRecord(action: action, target: target, detail: detail, outcome: outcome), at: 0)
        if records.count > 200 { records.removeLast(records.count - 200) }
    }
}

@MainActor
final class ForwardSession: ObservableObject, Identifiable {
    enum State: Equatable {
        case starting, listening, stopping, stopped, bindingFailed, failed(String)

        var isActive: Bool { self == .starting || self == .listening || self == .stopping }
        var failed: Bool {
            switch self {
            case .bindingFailed, .failed: true
            default: false
            }
        }
        var text: String {
            switch self {
            case .starting: studioText("正在建立连接")
            case .listening: studioText("本机已监听")
            case .stopping: studioText("正在停止")
            case .stopped: studioText("已停止")
            case .bindingFailed: studioText("无法绑定本机端口")
            case .failed(let detail): detail
            }
        }
    }

    struct Binding: Equatable {
        let local: Int
        let remote: Int
    }

    let id = UUID()
    let startedAt = Date()
    let target: MaintenanceTarget
    let ports: ForwardPorts
    @Published private(set) var state = State.stopped
    @Published private(set) var binding: Binding?
    @Published private(set) var diagnostics = ""

    var active: Bool { state.isActive }
    var statusText: String { state == .stopped ? stopReason ?? state.text : state.text }
    var boundPort: Int? { binding?.local }
    var address: String? { boundPort.map { "127.0.0.1:\($0)" } }
    var browserURL: URL? {
        guard state == .listening, let browserScheme, let boundPort else { return nil }
        var components = URLComponents()
        components.scheme = browserScheme.rawValue
        components.host = "127.0.0.1"
        components.port = boundPort
        return components.url
    }

    private let uid: String
    private let browserScheme: ForwardBrowserScheme?
    private let validate: () throws -> Void
    private let changed: (ForwardSession) -> Void
    private var onStartup: ((ForwardSession) -> Void)?
    private var process: CommandLogProcess?
    private var task: Task<Void, Never>?
    private(set) var stopReason: String?

    fileprivate init(target: MaintenanceTarget, uid: String, ports: ForwardPorts, browserScheme: ForwardBrowserScheme?,
                     onStartup: ((ForwardSession) -> Void)?,
                     validate: @escaping () throws -> Void, changed: @escaping (ForwardSession) -> Void) {
        self.target = target
        self.uid = uid
        self.ports = ports
        self.browserScheme = browserScheme
        self.onStartup = onStartup
        self.validate = validate
        self.changed = changed
    }

    fileprivate func start() {
        guard !active else { return }
        stopReason = nil
        update(.starting)
        let target = self.target
        let uid = self.uid
        let command = target.command(["port-forward", target.argument, ports.argument,
                                      "--address=127.0.0.1", "--pod-running-timeout=15s"], requestTimeout: "0")
        task = Task { [weak self] in
            do {
                try await WorkloadMaintenance.verifyIdentity(target, uid: uid)
                try Task.checkCancellation()
                guard let stream = try self?.openStream(command) else { return }
                defer {
                    stream.stop()
                    self?.process = nil
                }
                let deadline = ContinuousClock.now + .seconds(25)
                var revision = -1
                while !Task.isCancelled {
                    if let (next, snapshot) = stream.snapshot(after: revision) {
                        revision = next
                        self?.receive(snapshot)
                        if snapshot.status != nil { return }
                    }
                    if self?.state == .starting, ContinuousClock.now >= deadline {
                        self?.update(.failed(studioText("端口转发连接超时")))
                        return
                    }
                    guard self != nil else { return }
                    try await Task.sleep(for: .milliseconds(150))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.update(.failed(error.localizedDescription))
            }
        }
    }

    private func openStream(_ command: Command) throws -> CommandLogProcess? {
        guard state == .starting else { return nil }
        try validate()
        let stream = try CommandLogProcess(command)
        process = stream
        return stream
    }

    func stop(reason: String? = nil) {
        guard active, state != .stopping else { return }
        stopReason = reason
        if let process {
            update(.stopping)
            process.stop()
        } else {
            task?.cancel()
            update(.stopped)
        }
    }

    private func receive(_ snapshot: CommandLogProcess.Snapshot) {
        let text = [snapshot.stdout.trimmed, snapshot.stderr.trimmed].filter { !$0.isEmpty }.joined(separator: "\n")
        if diagnostics != text { diagnostics = text }
        if state == .starting, binding == nil {
            binding = Self.advertisedBinding(in: snapshot.stdout)
        }
        if let status = snapshot.status {
            if state == .stopping || status == 0 {
                update(.stopped)
            } else {
                let lower = snapshot.stderr.lowercased()
                if lower.contains("address already in use") || lower.contains("unable to listen") {
                    update(.bindingFailed)
                } else if lower.contains("forbidden") || lower.contains("permission denied") {
                    let permission = lower.contains("portforward") ? studioText("权限不足 · pods/portforward")
                        : studioText("端口转发权限不足，请查看详情。")
                    update(.failed(permission))
                } else if lower.contains("no pods found") || lower.contains("is not running")
                            || lower.contains("timed out waiting for the condition") || lower.contains("no running pods") {
                    update(.failed(studioText("没有可用的运行中 Pod，请检查目标资源。")))
                } else if lower.contains("does not have a service port") || lower.contains("does not have a named port")
                            || lower.contains("udp protocol") {
                    update(.failed(studioText("目标端口不可用，请核对 TCP 端口。")))
                } else if lower.contains("connection refused") && lower.contains("forwarding port") {
                    update(.failed(studioText("目标 Pod 的端口拒绝连接。")))
                } else if lower.contains("unable to upgrade") || lower.contains("error dialing backend") {
                    update(.failed(studioText("无法建立转发连接，请查看详情。")))
                } else {
                    update(.failed(studioText("端口转发已断开（\(status)）")))
                }
            }
            return
        }
        if state == .starting, binding != nil {
            update(.listening)
        }
    }

    private func update(_ newState: State) {
        guard state != newState else { return }
        state = newState
        changed(self)
        if newState == .listening || !newState.isActive, let onStartup {
            self.onStartup = nil
            onStartup(self)
        }
    }

    static func advertisedBinding(in output: String) -> Binding? {
        let prefix = "Forwarding from 127.0.0.1:"
        guard let end = output.lastIndex(where: \.isNewline) else { return nil }
        for line in output[..<end].split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let fields = line.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace)
            if fields.count == 3, fields[1] == "->",
               let local = Int(fields[0]), (1...65535).contains(local),
               let remote = Int(fields[2]), (1...65535).contains(remote) {
                return Binding(local: local, remote: remote)
            }
        }
        return nil
    }
}
