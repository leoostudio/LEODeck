import Foundation
import Synchronization

enum AIAssistantRegression {
    actor ModelFixture: AIModelClient {
        private(set) var requests: [[AIModelMessage]] = []

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            requests.append(messages)
            return AIAssistantRegression.reply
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
        print("PASS AI model transport, evidence bounds and credential masking, and citation validation")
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
