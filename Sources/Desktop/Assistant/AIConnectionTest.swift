import Combine
import CryptoKit
import Foundation

/// Opaque equality key for a complete draft. Never include text entered into a secure field.
/// Editing a secret instead invalidates the in-memory receipt. Persist only the digest and time.
struct AIConnectionIdentity: Equatable {
    let digest: String

    init(_ provider: AIProviderConfiguration) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(provider)
        switch provider {
        case .agentCLI(let cli):
            try cli.validate()
        case .api(let api):
            try api.validate()
        case .cli(let cli):
            // Offline profiles store URLs. Bind a test to the actual binary and GGUF as well.
            for file in [cli.executable, cli.modelFile].compactMap({ $0 }) {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    throw AIModelError.invalidCLIExecutable
                }
                bytes.append(try encoder.encode([Int64(info.st_dev), Int64(bitPattern: info.st_ino),
                    info.st_size, Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]))
            }
        }
        digest = Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    func matches(_ provider: AIProviderConfiguration) -> Bool {
        (try? AIConnectionIdentity(provider)) == self
    }

    func record(in data: Data, at time: Date) -> Data {
        var entries = (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
        entries[digest] = time
        if entries.count > 64, let oldest = entries.min(by: { $0.value < $1.value })?.key { entries[oldest] = nil }
        return (try? JSONEncoder().encode(entries)) ?? data
    }
}

/// A failed probe never replaces the active provider. Only a passed diagnosis can be retried at the save stage.
@MainActor
final class AIConnectionTest: ObservableObject {
    enum Stage: Int, CaseIterable {
        case installation, capabilities, environment, login, network, response, diagnosis, save

        var title: String {
            switch self {
            case .installation: studioText("验证签名和架构")
            case .capabilities: studioText("检查版本和功能")
            case .environment: studioText("检查认证目录")
            case .network: studioText("检查网络配置")
            case .login: studioText("检查登录")
            case .response: studioText("等待模型响应")
            case .diagnosis: studioText("校验诊断和引用")
            case .save: studioText("保存设置")
            }
        }

        var failureTitle: String {
            switch self {
            case .installation, .capabilities: studioText("CLI 检查未通过")
            case .environment: studioText("认证环境不可用")
            case .network: studioText("网络配置检查未通过")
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
    private(set) var verifiedIdentity: AIConnectionIdentity?
    private(set) var finishedAt: Date?
    private(set) var version: String?
    private(set) var loginKind: AIAgentCLIClient.LoginKind?
    private(set) var resolvedStore: AICodexEnvironment.Store?
    private(set) var nestedExecutable: Bool?
    private(set) var passed: [Stage] = []
    private func advance(_ next: Stage) {
        guard !Task.isCancelled, case .running(let stage) = state else { return }
        if stage != next { passed.append(stage); state = .running(next) }
    }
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
        return codex.first ?? (native.count == 1 ? native[0] : nil)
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
        verifiedIdentity = nil
        finishedAt = nil
        passed = []
        loginKind = nil
        resolvedStore = nil
        nestedExecutable = nil
        version = nil
        elapsed = 0
        state = .idle
    }

    func cancel() {
        guard busy else { return }
        reset()
        state = .cancelled
    }

    func checkNetwork(_ installation: AIAgentCLIInstallation, options: AICodexEnvironment) {
        guard !busy else { return }
        reset()
        started = .now
        state = .running(.network)
        task = Task { [self] in
            do {
                let config = try AIAgentCLIConfiguration(installation: installation, options: options)
                try await AIAgentCLIClient(configuration: config).checkNetwork()
                try Task.checkCancellation()
                passed = [.network]
                elapsed = seconds; finishedAt = Date()
                state = .verified
            } catch {
                guard !Task.isCancelled else { return }
                elapsed = seconds; finishedAt = Date()
                state = .failed(.network, error as? AIModelError ?? .connectionFailed)
            }
            task = nil
        }
    }

    /// Testing a draft never activates it or persists the supplied key.
    func testDraft(_ client: any AIModelClient, identity: AIConnectionIdentity? = nil, passed: @escaping () -> Void) {
        guard !busy else { return }
        reset()
        started = .now
        state = .running(.response)
        task = Task { [self] in
            do {
                try await diagnose(client)
                try Task.checkCancellation()
                elapsed = seconds; finishedAt = Date()
                verifiedIdentity = identity
                state = .verified
                passed()
            } catch {
                guard !Task.isCancelled, case .running(let stage) = state else { return }
                elapsed = seconds; finishedAt = Date()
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
        advance(.diagnosis)
        _ = try AIDiagnosis.decode(response, allowedIDs: Set(input.evidence.map(\.id)), evidence: input.evidence)
    }

    func start(_ installation: AIAgentCLIInstallation, options: AICodexEnvironment = .init(), draftKey: String? = nil,
               localOnly: Bool = false, testOnly: Bool = false, save: @escaping (AIAgentCLIConfiguration) -> Bool) {
        guard !busy else { return }
        do {
            let client = AIAgentCLIClient(configuration: try .init(installation: installation, options: options), frozen: true, draftKey: draftKey)
            run(client, localOnly: localOnly, testOnly: testOnly, save: save)
        } catch {
            reset()
            state = .failed(.installation, .agentCLIChanged)
        }
    }

    /// Only Retry Save reuses the previous response. Test Only still calls the model.
    private func retriesSave(testOnly: Bool) -> Bool {
        !testOnly && state == .failed(.save, .agentSave)
    }

    func needsOfficialConfirmation(options: AICodexEnvironment, home: URL, customService: Bool, testOnly: Bool) -> Bool {
        guard options.service == nil, options.store != .dedicated, !retriesSave(testOnly: testOnly) else { return false }
        return customService || options.hints(home).customProvider
    }

    func run(_ client: AIAgentCLIClient, localOnly: Bool = false, testOnly: Bool = false,
             save: @escaping (AIAgentCLIConfiguration) -> Bool) {
        guard !busy else { return }
        let config = client.configuration
        let saveOnly = !localOnly && retriesSave(testOnly: testOnly)
        // A save-only click must never silently send a new request after an installation change.
        if saveOnly && checked != config {
            reset()
            state = .failed(.installation, .agentCLIChanged)
            return
        }
        if !saveOnly { reset() }
        started = .now
        elapsed = 0
        state = .running(saveOnly ? .save : .installation)
        task = Task { [self] in
            do {
                try Task.checkCancellation()
                if !saveOnly {
                    let kind = try await client.verify(onEnvironment: { [weak self] store, nested in
                        await self?.recordEnvironment(store, nested)
                    }, progress: { [weak self] stage in
                        await self?.advance(stage)
                    }, onLogin: { [weak self] version in
                        await self?.checkingLogin(version)
                    })
                    try Task.checkCancellation()
                    loginKind = kind
                    if localOnly {
                        if case .running(let stage) = state { passed.append(stage) }
                        elapsed = seconds; finishedAt = Date()
                        state = .verified
                        task = nil
                        return
                    }
                    advance(.response)
                    try await diagnose(client)
                    try Task.checkCancellation()
                    guard try config.refreshedForConversation() == config else { throw AIModelError.codex(.followChanged) }
                    verifiedIdentity = try AIConnectionIdentity(.agentCLI(config))
                    finishedAt = Date()
                    checked = config
                    if testOnly {
                        passed.append(.diagnosis)
                        elapsed = seconds; finishedAt = Date()
                        state = .verified
                        task = nil
                        return
                    }
                }
                try Task.checkCancellation()
                advance(.save)
                try config.validate()
                guard try config.refreshedForConversation() == config else { throw AIModelError.codex(.followChanged) }
                guard save(config) else { throw AIModelError.agentSave }
                checked = nil
                elapsed = seconds; finishedAt = Date()
                passed.append(.save)
                state = .enabled
            } catch {
                guard !Task.isCancelled, case .running(let phase) = state else { return }
                let issue = error as? AIModelError ?? .agentOutput
                let failedStage: Stage = switch issue {
                case .agentCLIChanged, .agentCLIUntrusted, .agentCLIUnsupported, .codex(.standalone): .installation
                case .agentSchemaUnavailable: config.tool == .claude ? .installation : phase
                case .agentCLILogin(.claude): .login
                case .codex(.proxy), .codex(.pac), .codex(.certificate), .codex(.dns): phase == .response ? .response : .network
                case .invalidDiagnosis, .agentProtocolError: .diagnosis
                default: phase
                }
                elapsed = seconds; finishedAt = Date()
                state = .failed(failedStage, issue)
            }
            if !Task.isCancelled { task = nil }
        }
    }

    /// Applying an earlier test is deliberately synchronous. No network request or CLI launch is allowed.
    func applyVerifiedAgent(_ current: AIAgentCLIConfiguration, save: (AIAgentCLIConfiguration) -> Bool) {
        guard !busy, state == .verified, checked == current,
              verifiedIdentity?.matches(.agentCLI(current)) == true,
              (try? current.refreshedForConversation()) == current else {
            if !busy { reset(); state = .failed(.installation, .agentCLIChanged) }
            return
        }
        // Keep both explicit destinations available after a failed apply. A retry must never
        // turn a failed cluster-only write into a default-provider change.
        guard save(current) else { return }
        checked = nil
        passed.append(.save)
        state = .enabled
    }

    private func recordEnvironment(_ store: AICodexEnvironment.Store, _ nested: Bool) {
        guard !Task.isCancelled else { return }
        resolvedStore = store
        nestedExecutable = nested
    }

    private func checkingLogin(_ version: String?) {
        guard !Task.isCancelled else { return }
        self.version = version
        advance(.login)
    }
}
