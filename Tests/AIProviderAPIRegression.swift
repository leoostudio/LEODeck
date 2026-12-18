import Foundation
import Synchronization

@MainActor
enum AIProviderAPIRegression {
    static func run() async throws {
        let messages = [AIModelMessage(role: "user", content: "Return JSON for evidence S1")]
        func request(_ api: AIModelConfiguration) throws -> [String: Any] {
            let data = try AIChatCompletionsClient.requestData(model: api.model, messages: messages, configuration: api)
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        for preset in AIAPIPreset.allCases {
            let api = try AIModelConfiguration(address: preset.endpoint, model: preset.model)
            let body = try request(api)
            let format = body["response_format"] as? [String: Any]
            switch preset {
            case .openAI, .gemini:
                let options = format?["json_schema"] as? [String: Any]
                let schema = options?["schema"] as? [String: Any]
                MaintenanceSmoke.check(format?["type"] as? String == "json_schema" && options?["strict"] as? Bool == true
                    && schema?["additionalProperties"] as? Bool == false, "strict default schema")
            case .deepSeek, .zai, .bigModel, .siliconFlow:
                MaintenanceSmoke.check(format?["type"] as? String == "json_object", "default JSON output")
            case .openRouter:
                MaintenanceSmoke.check(format == nil, "leave automatic routing compatible")
            }
            let custom = try request(AIModelConfiguration(address: preset.endpoint, model: "custom-model"))
            MaintenanceSmoke.check(custom["response_format"] == nil, "do not force JSON mode on a changed model")
        }
        let endpoint = "https://fixture.invalid/v1/chat/completions"
        let config = try AIModelConfiguration(address: endpoint, model: AIAPIPreset.openAI.model)
        let custom = try request(config)
        MaintenanceSmoke.check(custom["response_format"] == nil, "custom host keeps Chat Completions basics")
        for address in ["https://foo:password@fixture.invalid", "https://fixture.invalid:70000/a",
                        "https://fixture.invalid/invalid path", endpoint + "#hidden", endpoint + "?key=value"] {
            MaintenanceSmoke.check((try? AIModelConfiguration(address: address, model: "fixture")) == nil,
                                   "reject unsafe API endpoint")
        }
        do {
            try AIModelCredentials.validate("Bearer fixture")
            throw DesktopReadError("Accepted an authorization header as a raw key")
        } catch AIModelError.invalidKey {}

        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [Fixture.self]
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let client = AIChatCompletionsClient(configuration: config, key: "synthetic-key", session: session)
        let parts = #"{"choices":[{"message":{"content":[{"type":"text","text":"part "},{"type":"text","text":"two"}]},"finish_reason":"stop"}]}"#
        Fixture.reply.withLock { $0 = (200, parts) }
        let reply = try await client.complete(messages)
        MaintenanceSmoke.check(reply == "part two", "combine typed text parts")
        let privateError = #"{"error":{"message":"private-marker"}}"#
        let cases: [(Int, String, AIModelError)] = [
            (301, privateError, .redirect), (401, privateError, .authentication), (402, privateError, .quota),
            (403, privateError, .forbidden), (404, privateError, .endpointNotFound), (408, privateError, .timedOut),
            (413, privateError, .requestTooLarge), (429, privateError, .rateLimited), (503, privateError, .serverUnavailable),
            (429, #"{"error":{"code":"insufficient_quota"}}"#, .quota),
            (400, #"{"error":{"type":"context_length_exceeded"}}"#, .requestTooLarge),
            (200, #"{"error":{"code":429}}"#, .rateLimited),
            (200, #"{"choices":[{"message":{"content":"answer","tool_calls":[{}]}}]}"#, .unexpectedToolCall),
            (200, #"{"choices":[{"message":{"content":"answer","refusal":"private-marker"}}]}"#, .responseFiltered),
            (200, #"{"choices":[{"message":{"content":"answer"},"finish_reason":"length"}]}"#, .incompleteResponse),
            (200, #"{"choices":[{"message":{"content":[{"type":"image","text":"invalid"}]}}]}"#, .invalidResponse),
            (200, String(repeating: "z", count: AIModelLimits.response + 1), .responseTooLarge)
        ]
        for (status, text, expected) in cases {
            Fixture.reply.withLock { $0 = (status, text) }
            do {
                _ = try await client.complete(messages)
                throw DesktopReadError("Unexpected API success")
            } catch let issue as AIModelError {
                MaintenanceSmoke.check(issue == expected && !issue.localizedDescription.contains("private-marker"),
                                       "safe model API error for HTTP \(status), expected \(expected), got \(issue)")
            }
        }
        let delayed = DelayedResponse()
        let probe = AIConnectionTest()
        var passed = false
        probe.testDraft(delayed) { passed = true }
        try await MaintenanceSmoke.wait { delayed.pending.withLock { $0 != nil } }
        probe.cancel()
        delayed.pending.withLock { continuation in
            continuation?.resume(returning: #"{"summary":"Pending","evidenceIDs":["S1"],"nextSteps":[]}"#)
            continuation = nil
        }
        // A late response from the cancelled request cannot replace a new test's result.
        Fixture.reply.withLock { $0 = (403, privateError) }
        probe.testDraft(client) { passed = true }
        try await MaintenanceSmoke.wait { !probe.busy }
        MaintenanceSmoke.check(!passed && probe.state == .failed(.response, .forbidden), "ignore cancelled draft responses")
        print("PASS model API preset formats, custom endpoint compatibility, credentials, text parts and safe service errors")
    }

    private final class DelayedResponse: AIModelClient {
        let pending = Mutex<CheckedContinuation<String, Never>?>(nil)
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            await withCheckedContinuation { response in pending.withLock { $0 = response } }
        }
    }

    private final class Fixture: URLProtocol, @unchecked Sendable {
        static let reply = Mutex((200, ""))
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let (status, body) = Self.reply.withLock { $0 }
            guard let url = request.url, url.host == "fixture.invalid",
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Length": String(body.utf8.count)]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
