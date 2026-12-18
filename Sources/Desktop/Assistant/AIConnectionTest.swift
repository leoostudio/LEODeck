import Combine
import Foundation

/// A failed probe never replaces the active provider. Only a passed diagnosis can be retried at the save stage.
@MainActor
final class AIConnectionTest: ObservableObject {
    enum Stage: Int, CaseIterable {
        case installation, login, response, diagnosis, save

        var title: String {
            switch self {
            case .installation: studioText("检查签名和版本")
            case .login: studioText("检查登录")
            case .response: studioText("等待模型响应")
            case .diagnosis: studioText("校验诊断和引用")
            case .save: studioText("保存设置")
            }
        }

        var failureTitle: String {
            switch self {
            case .installation: studioText("CLI 检查未通过")
            case .login: studioText("登录检查未通过")
            case .response: studioText("模型请求失败")
            case .diagnosis: studioText("已连接，诊断校验未通过")
            case .save: studioText("设置未保存")
            }
        }
    }

    enum State: Equatable {
        case idle, running(Stage), failed(Stage, AIModelError), verified, enabled, cancelled
    }

    @Published private(set) var state = State.idle
    private(set) var version: String?
    private var started = ContinuousClock.now
    private(set) var elapsed = 0
    private var checked: AIAgentCLIConfiguration?
    private var task: Task<Void, Never>?

    var busy: Bool { if case .running = state { true } else { false } }
    var seconds: Int { Int((ContinuousClock.now - started).components.seconds) }

    static func choice(_ candidates: [AIAgentCLIInstallation], selection: AIAgentCLIInstallation?,
                       saved: AIAgentCLIConfiguration?) -> AIAgentCLIInstallation? {
        let native = candidates.filter(\.canConnect)
        if let selection, native.contains(selection) { return selection }
        if let saved {
            return native.first { $0.tool == saved.tool && $0.path == saved.path }
                ?? native.first { $0.tool == saved.tool && $0.executable == saved.executable }
        }
        let codex = native.filter { $0.tool == .codex }
        return codex.count == 1 ? codex[0] : (native.count == 1 ? native[0] : nil)
    }

    static func sample() -> AIDiagnosisInput {
        let evidence = AIEvidence(id: "S1", kind: .status, title: studioText("容器状态"), text: "Pending · 0/1")
        return AIDiagnosisInput(question: studioText("这个 Pod 当前是什么状态？下一步先检查什么？"),
                                namespace: "example", pod: "sample-pod", capturedAt: Date(),
                                logCapturedAt: nil, evidence: [evidence], notices: [])
    }

    func reset() {
        task?.cancel()
        task = nil
        checked = nil
        version = nil
        elapsed = 0
        state = .idle
    }

    func cancel() {
        guard busy else { return }
        reset()
        state = .cancelled
    }

    /// Testing a draft never activates it or persists the supplied key.
    func testDraft(_ client: any AIModelClient, passed: @escaping () -> Void) {
        guard !busy else { return }
        reset()
        started = .now
        state = .running(.response)
        task = Task { [self] in
            do {
                try await diagnose(client)
                elapsed = seconds
                state = .verified
                passed()
            } catch {
                guard !Task.isCancelled, case .running(let stage) = state else { return }
                elapsed = seconds
                state = .failed(stage, error as? AIModelError ?? .invalidResponse)
            }
            if !Task.isCancelled { task = nil }
        }
    }

    private func diagnose(_ client: any AIModelClient) async throws {
        try Task.checkCancellation()
        if state != .running(.response) { state = .running(.response) }
        let input = Self.sample()
        let messages = try input.messages(history: [], language: StudioLanguage.preference.resolved())
        let response = try await client.complete(messages)
        try Task.checkCancellation()
        state = .running(.diagnosis)
        _ = try AIDiagnosis.decode(response, allowedIDs: Set(input.evidence.map(\.id)), evidence: input.evidence)
    }

    func start(_ installation: AIAgentCLIInstallation, save: @escaping (AIAgentCLIConfiguration) -> Bool) {
        guard !busy else { return }
        do {
            let client = AIAgentCLIClient(configuration: try .init(installation: installation))
            run(client, save: save)
        } catch {
            reset()
            state = .failed(.installation, .agentCLIChanged)
        }
    }

    func run(_ client: AIAgentCLIClient, save: @escaping (AIAgentCLIConfiguration) -> Bool) {
        guard !busy else { return }
        let config = client.configuration
        let saveOnly = state == .failed(.save, .agentSave)
        // A save-only click must never silently send a new request after an installation change.
        if saveOnly && checked != config {
            reset()
            state = .failed(.installation, .agentCLIChanged)
            return
        }
        if !saveOnly {
            checked = nil
            version = nil
        }
        started = .now
        elapsed = 0
        state = .running(saveOnly ? .save : .installation)
        task = Task { [self] in
            do {
                try Task.checkCancellation()
                if !saveOnly {
                    try await client.verify { [weak self] version in
                        await self?.checkingLogin(version)
                    }
                    try await diagnose(client)
                    checked = config
                }
                try Task.checkCancellation()
                state = .running(.save)
                try config.validate()
                guard save(config) else { throw AIModelError.agentSave }
                checked = nil
                elapsed = seconds
                state = .enabled
            } catch {
                guard !Task.isCancelled, case .running(let phase) = state else { return }
                let issue = error as? AIModelError ?? .agentOutput
                let failedStage: Stage = switch issue {
                case .agentCLIChanged, .agentCLIUntrusted, .agentCLIUnsupported, .agentSchemaUnavailable: .installation
                case .agentCLILogin: .login
                case .invalidDiagnosis, .agentProtocolError: .diagnosis
                default: phase
                }
                elapsed = seconds
                state = .failed(failedStage, issue)
            }
            if !Task.isCancelled { task = nil }
        }
    }

    private func checkingLogin(_ version: String?) {
        guard !Task.isCancelled else { return }
        self.version = version
        state = .running(.login)
    }
}
