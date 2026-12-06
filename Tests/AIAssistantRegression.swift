import Foundation
import Synchronization

enum AIAssistantRegression {
    actor ModelFixture: AIModelClient {
        private(set) var requests: [[AIModelMessage]] = []
        private let reply: String

        init(citesLog: Bool = false) {
            reply = citesLog ? #"{"summary":"Check the cited log line.","evidenceIDs":["L1"],"nextSteps":[],"missingInformation":null}"#
                : AIAssistantRegression.reply
        }

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            requests.append(messages)
            return reply
        }
    }

    private static let reply = #"{"summary":"The Pod is pending.","evidenceIDs":["S1"],"nextSteps":["Check the Pod events."],"missingInformation":null}"#

    @MainActor
    static func verifyTransport() async throws {
        let url = "https://model.example.invalid/v1/chat/completions"
        MaintenanceSmoke.check((try? AIModelConfiguration(address: "http://model.example.invalid", model: "fixture")) == nil,
                               "AI endpoint requires HTTPS")
        MaintenanceSmoke.check((try? AIModelConfiguration(address: url + "?key=value", model: "fixture")) == nil,
                               "AI endpoint rejects URL-embedded query credentials")
        let configuration = try AIModelConfiguration(address: url, model: "fixture")
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [ModelProtocol.self]
        let session = URLSession(configuration: network)
        defer { session.invalidateAndCancel() }
        let client = AIChatCompletionsClient(configuration: configuration, key: "fixture-model-key", session: session)
        let messages = [AIModelMessage(role: "user", content: "Read status S1")]
        let response = try await client.complete(messages)
        MaintenanceSmoke.check(ModelProtocol.fixture.withLock { $0.validRequest }, "Chat Completions request protocol")
        let diagnosis = try AIDiagnosis.decode(response, allowedIDs: ["S1"])
        MaintenanceSmoke.check(diagnosis.evidenceIDs == ["S1"], "diagnosis references the supplied evidence")
        MaintenanceSmoke.check((try? AIDiagnosis.decode(response, allowedIDs: ["E1"])) == nil,
                               "unsent evidence cannot be cited")
        ModelProtocol.fixture.withLock { $0.status = 429 }
        do {
            _ = try await client.complete(messages)
            MaintenanceSmoke.check(false, "rate limit maps to an actionable failure")
        } catch {
            MaintenanceSmoke.check(error as? AIModelError == .rateLimited, "rate limit maps to an actionable failure")
        }

        let sample = """
        INFO  process started
        authorization: Bearer token-for-this-fixture
        {"api_key": "hidden with spaces", "status": "ok"}
        postgres://fixture:fixture-password@db.example.invalid
        -----BEGIN PRIVATE KEY-----
        fixture-key-material
        -----END PRIVATE KEY-----
        ERROR stopped
        """
        let scrubbed = AIEvidenceText.redact(sample)
        MaintenanceSmoke.check(scrubbed.contains("ERROR stopped") && scrubbed.contains("INFO  process started")
                               && !scrubbed.contains("hidden with spaces") && !scrubbed.contains("token-for-this-fixture")
                               && !scrubbed.contains("fixture-password") && !scrubbed.contains("fixture-key-material"),
                               "AI redaction preserves relevant lines and masks common credential formats")
        let lines = (0...120).map { "line-\($0)" }.joined(separator: "\n")
        let log = AILogEvidence(text: lines, container: "web", previous: true, range: .tail, sessionID: UUID(),
                                selected: false, bufferTruncated: false)
        MaintenanceSmoke.check(log?.evidence.text.hasPrefix("line-21\n") == true
                               && log?.evidence.text.hasSuffix("line-120") == true && log?.evidence.truncated == true,
                               "recent log preview retains the last 100 lines and records truncation")
        verifyLogCitations()
        verifyLogQuestions()
        print("PASS AI model transport, evidence bounds and credential masking, and citation validation")
    }

    @MainActor
    private static func verifyLogCitations() {
        let logLines = (0..<110).map { "line-\($0) " + String(repeating: "x", count: 250) }
        let text = logLines.joined(separator: "\n")
        var indices: [Int] = []
        let recent = AILogEvidence(text: text, container: "web", previous: false, range: .tail, sessionID: UUID(),
                                   selected: false, bufferTruncated: false) { indices = $0; return nil }
        let recentLines = indices.map { logLines[$0] }.joined(separator: "\n")
        MaintenanceSmoke.check(recent?.evidence.text == recentLines && indices.last == 109
                               && indices.count < 100 && recent?.evidence.truncated == true,
                               "a recent-log citation starts at the first line retained by the byte limit")

        let line = String(repeating: "w", count: 4095)
        let selected = AILogEvidence(text: "\r\n" + [line, line, "unselected tail"].joined(separator: "\r\n"),
                                     container: "web", previous: false, range: .tail, sessionID: UUID(),
                                     selected: true, bufferTruncated: false) { indices = $0; return nil }
        MaintenanceSmoke.check(selected?.evidence.text == line + "\n" + line + "\n" && indices == [1, 2],
                               "a selected-log citation excludes leading blank lines and the tail cut by the byte limit")

        let credentials = "ready\n-----BEGIN PRIVATE KEY-----\nfixture-material\n-----END PRIVATE KEY-----\nfinished"
        let sanitized = AILogEvidence(text: credentials, container: "web", previous: false, range: .tail, sessionID: UUID(),
                                      selected: true, bufferTruncated: false) { indices = $0; return nil }
        MaintenanceSmoke.check(sanitized?.evidence.text.contains("fixture-material") == false
                               && sanitized?.evidence.text.hasSuffix("finished") == true && indices == [0, 1, 4],
                               "multiline credential redaction preserves the source positions of surrounding evidence")
    }

    @MainActor
    private static func verifyLogQuestions() {
        let assistant = DesktopAIAssistant(isEnabled: true)
        defer { assistant.close() }
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "fixture", user: "fixture", namespace: "qa"))
        let connection = DesktopConnection(context: context, executable: "/usr/bin/false", environment: [:])
        let scope = AIPodScope(connection: connection, workspaceNamespace: .named("qa"),
                               pod: .init(kind: .pods, name: "fixture", namespace: "qa", uid: "fixture"))
        let evidence = AILogEvidence(text: "fixture output", container: "web", previous: false, range: .tail,
                                     sessionID: UUID(), selected: true, bufferTruncated: false)
        assistant.open(scope)
        let podQuestion = assistant.question
        assistant.open(scope, log: evidence)
        let logQuestion = assistant.question
        MaintenanceSmoke.check(!logQuestion.isEmpty && podQuestion != logQuestion,
                               "opening logs for the same Pod replaces its initial Pod question")
        assistant.question = ""
        assistant.open(scope)
        MaintenanceSmoke.check(assistant.question == podQuestion, "switching to Pod analysis fills an empty question")
        assistant.question = "Fixture's own draft"
        assistant.open(scope, log: evidence)
        MaintenanceSmoke.check(assistant.question == "Fixture's own draft", "changing log evidence preserves a custom draft")
    }

    @MainActor
    static func verifyLocalCLI(in root: URL) async throws {
        let fixture = root.appendingPathComponent("ai-local-cli")
        let model = root.appendingPathComponent("fixture model.gguf")
        let restrictedFile = root.appendingPathComponent("synthetic-kubeconfig")
        try Data("GGUF fixture only".utf8).write(to: model)
        try Data("synthetic credential".utf8).write(to: restrictedFile)
        let configuration = try AILocalCLIConfiguration(executablePath: fixture.path,
                                                        arguments: ["one argument; $literal", "{model}", restrictedFile.path],
                                                        modelPath: model.path)
        let rejectedModel = try? AILocalCLIConfiguration(executablePath: fixture.path, arguments: [],
                                                          modelPath: restrictedFile.path)
        let missingModel = try? AILocalCLIConfiguration(executablePath: fixture.path, arguments: ["{model}"])
        MaintenanceSmoke.check(rejectedModel == nil && missingModel == nil, "only the selected GGUF gets a file grant")
        let api = try AIModelConfiguration(address: "https://model.example.invalid/v1/chat/completions",
                                           model: "fixture", credentialID: UUID())
        let files = EnvironmentFiles(directory: root.appendingPathComponent("ai-settings"))
        var legacy = Preferences()
        legacy.aiModel = api
        try files.save(legacy)
        let workbench = WorkbenchModel(files: files)
        MaintenanceSmoke.check(workbench.preferences.aiProvider == .api(api), "an existing API config defaults to API mode")
        MaintenanceSmoke.check(workbench.saveAIProvider(.cli(configuration)), "switch to CLI")
        var stored = try files.load()
        MaintenanceSmoke.check(stored.aiProvider == .cli(configuration) && stored.aiModel == api,
                               "CLI settings persist while retaining the API configuration")
        MaintenanceSmoke.check(workbench.saveAIProvider(.api(api)), "switch back to API")
        stored = try files.load()
        MaintenanceSmoke.check(stored.aiProvider == .api(api) && stored.aiLocalCLI == configuration,
                               "API settings persist while retaining the CLI configuration")

        let probe = Command(executable: "/usr/bin/sandbox-exec",
                            arguments: ["-p", "(version 3) (allow default)", "/usr/bin/true"], environment: [:])
        let result = try await CommandRunner.runInMemory(probe)
        if !result.succeeded && result.errorText.contains("sandbox_apply: Operation not permitted")
            && ProcessInfo.processInfo.environment["LEODECK_CLI_SANDBOX_REQUIRED"] != "1" {
            print("SKIP AI local CLI process isolation: the outer development sandbox does not allow nested sandbox-exec")
            return
        }
        MaintenanceSmoke.check(result.succeeded, "macOS CLI sandbox loads")
        let evidence = AIEvidence(id: "S1", kind: .status, title: "Container status", text: "synthetic-status-marker")
        let input = AIDiagnosisInput(question: "Why is this Pod pending?", namespace: "fixture", pod: "web", capturedAt: Date(),
                                     logCapturedAt: nil, evidence: [evidence], notices: [])
        let client = try AIProviderConfiguration.cli(configuration).makeClient()
        let output = try await client.complete(input.messages(history: [], language: .english))
        let diagnosis = try AIDiagnosis.decode(output, allowedIDs: [evidence.id])
        MaintenanceSmoke.check(diagnosis.evidenceIDs == [evidence.id], "local CLI reuses diagnosis citation validation")
        print("PASS AI mode persistence, local CLI stdin/stdout and citation validation, and file, process and network isolation")
    }

    @MainActor
    static func verifyAgentCLI(in root: URL) async throws {
        let files = FileManager.default
        let home = root.appendingPathComponent("agent-home", isDirectory: true).resolvingSymlinksInPath()
        let applications = root.appendingPathComponent("fixture-applications", isDirectory: true)
        let fixture = root.appendingPathComponent("ai-agent-cli")
        let codex = applications.appendingPathComponent(AIAgentCLI.codex.bundledPaths[0])
        let claude = home.appendingPathComponent(".local/bin/claude")
        for binary in [codex, claude] {
            let parent = binary.deletingLastPathComponent()
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            try files.copyItem(at: fixture, to: binary)
            try Data("fixture private data".utf8).write(to: parent.appendingPathComponent("private.txt"))
        }
        let alias = home.appendingPathComponent(".local/bin/codex")
        try files.createSymbolicLink(at: alias, withDestinationURL: codex)
        let candidates = AIAgentCLIInstallation.discover(path: "/usr/bin:/bin:relative-path", home: home, applications: [applications])
        guard let physicalRoot = AILocalCLIConfiguration.physicalPath(root.path) else { throw CocoaError(.fileNoSuchFile) }
        let discovered = candidates.filter { $0.executable.path.hasPrefix(physicalRoot + "/") }
        MaintenanceSmoke.check(discovered.map(\.tool) == [.codex, .claude] && discovered.allSatisfy(\.canConnect),
                               "Finder-style PATH finds bundled Codex and user-local Claude, deduplicating aliases")
        let configurations = try discovered.map(AIAgentCLIConfiguration.init(installation:))
        MaintenanceSmoke.check(configurations.allSatisfy { !$0.hasOfficialSignature }, "unsigned CLIs cannot receive a real login or evidence")
        let environment = EnvironmentFiles(directory: root.appendingPathComponent("agent-settings"))
        let workbench = WorkbenchModel(files: environment)
        let preset = AIAPIPreset.deepSeek
        let api = try AIModelConfiguration(address: preset.endpoint, model: preset.model, credentialID: UUID())
        MaintenanceSmoke.check(AIAPIPreset.allCases.allSatisfy { (try? AIModelConfiguration(address: $0.endpoint, model: $0.model)) != nil }
                               && AIProviderConfiguration.api(api).brand == .deepSeek, "API presets preserve valid endpoints and provider marks")
        MaintenanceSmoke.check(workbench.saveAIProvider(.api(api)), "save an API before choosing the online CLI")
        MaintenanceSmoke.check(workbench.saveAIProvider(.agentCLI(configurations[0])), "activate the tested CLI configuration")
        let stored = try environment.load()
        MaintenanceSmoke.check(stored.aiProvider == .agentCLI(configurations[0]) && stored.aiModel == api,
                               "CLI activation preserves the saved API configuration")

        let probe = Command(executable: "/usr/bin/sandbox-exec",
                            arguments: ["-p", "(version 3) (allow default)", "/usr/bin/true"], environment: [:])
        let sandbox = try await CommandRunner.runInMemory(probe)
        let testHTTPS = ProcessInfo.processInfo.environment["LEODECK_TEST_CODEX_HTTPS"] == "1"
        if !sandbox.succeeded && sandbox.errorText.contains("sandbox_apply: Operation not permitted")
            && !testHTTPS
            && ProcessInfo.processInfo.environment["LEODECK_CLI_SANDBOX_REQUIRED"] != "1" {
            print("SKIP AI online CLI process isolation: the outer development sandbox does not allow nested sandbox-exec")
        } else {
            MaintenanceSmoke.check(sandbox.succeeded, "macOS CLI sandbox loads")
            for (index, configuration) in configurations.enumerated() {
                let path = index == 0 ? ".codex/auth.json" : ".claude/.credentials.json"
                let credential = home.appendingPathComponent(path)
                try files.createDirectory(at: credential.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("fixture credential".utf8).write(to: credential)
                let client = AIAgentCLIClient(configuration: configuration, home: home, isTrusted: { _ in true })
                try await client.verify()
                let probeHTTPS = testHTTPS && configuration.tool == .codex
                let prompt = probeHTTPS ? "synthetic-status-marker\nprobe-public-https" : "synthetic-status-marker"
                let output = try await client.complete([.init(role: "user", content: prompt)])
                let diagnosis = try AIDiagnosis.decode(output, allowedIDs: ["S1"])
                MaintenanceSmoke.check(diagnosis.evidenceIDs == ["S1"], "sandboxed provider receives stdin and returns validated diagnosis")
                if probeHTTPS {
                    MaintenanceSmoke.check(diagnosis.summary == "DNS and HTTPS passed", "Codex model request completes the live HTTPS probe")
                    print("PASS Codex model-request DNS and certificate-verified HTTPS without login")
                }
            }
            print("PASS DNS socket permissions are limited to Codex model requests")
        }
        let toolOutput = Data(#"{"type":"item.completed","item":{"type":"command_execution"}}"#.utf8)
        MaintenanceSmoke.check((try? AIAgentCLIClient.decode(toolOutput, tool: .codex)) == nil,
                               "Codex tool output is rejected")
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: claude)
        MaintenanceSmoke.check((try? configurations[0].validate()) == nil, "a replaced installation requires testing again")
        print("PASS Finder-style AI CLI discovery, configuration activation, API presets, and provider output guards")
    }

    private final class ModelProtocol: URLProtocol, @unchecked Sendable {
        static let fixture = Mutex((status: 200, validRequest: false))

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, url.absoluteString == "https://model.example.invalid/v1/chat/completions",
                  let body = body(), let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            let status = Self.fixture.withLock { fixture in
                fixture.validRequest = request.httpMethod == "POST"
                    && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-model-key"
                    && request.value(forHTTPHeaderField: "Content-Type") == "application/json"
                    && payload["model"] as? String == "fixture" && payload["stream"] as? Bool == false
                    && (payload["messages"] as? [[String: String]])?.first?["content"] == "Read status S1"
                return fixture.status
            }
            let result: [String: Any] = ["choices": [["message": ["content": reply], "finish_reason": "stop"]]]
            let data = try! JSONSerialization.data(withJSONObject: result)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private func body() -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }
}
