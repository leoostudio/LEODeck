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
        let ports = try [8100, 8200].map { port in
            let api = try AIModelConfiguration(address: "https://fixture.invalid:\(port)/private-path", model: "sample")
            return AIProviderConfiguration.api(api).selectionLabel
        }
        MaintenanceSmoke.check(ports == ["https://fixture.invalid:8100 · sample", "https://fixture.invalid:8200 · sample"]
                               && config.origin == "https://fixture.invalid", "display distinct API origins without request paths")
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
        let responses = try AIModelConfiguration(address: "https://fixture.invalid/v1/responses", model: "custom", wire: .responses)
        let body = try request(responses)
        MaintenanceSmoke.check(body["store"] as? Bool == false && body["input"] != nil && body["messages"] == nil &&
                               body["stream"] as? Bool == false, "Responses API uses non-stored input")
        let newClient = AIChatCompletionsClient(configuration: responses, key: "synthetic-key", session: session)
        let answer = #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}]}"#
        Fixture.reply.withLock { $0 = (200, answer) }
        let output = try await newClient.complete(messages)
        let restored = try JSONDecoder().decode(AIModelConfiguration.self, from: JSONEncoder().encode(responses))
        MaintenanceSmoke.check(output == "ok" && restored.wire == .responses && config.wire == .chat, "wire persistence and response")
        for invalid in [#"{"status":"incomplete","output":[]}"#,
                        #"{"status":"completed","output":[{"type":"function_call"}]}"#,
                        #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"refusal"}]}]}"#] {
            MaintenanceSmoke.check((try? AIChatCompletionsClient.decode(Data(invalid.utf8), status: 200, wire: .responses)) == nil,
                                   "Responses refusal, tool or incomplete output rejected")
        }
        print("PASS Responses API request, protocol persistence, refusal, tool and partial output guards")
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
        try await verifyStreaming(session, messages: messages)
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

    private static func verifyStreaming(_ session: URLSession, messages: [AIModelMessage]) async throws {
        let endpoint = "https://fixture.invalid/v1/chat/completions"
        let chat = try AIModelConfiguration(address: endpoint, model: "test", streaming: true)
        let responses = try AIModelConfiguration(address: "https://fixture.invalid/v1/responses", model: "test",
                                                   wire: .responses, streaming: true)
        let http = try AIModelConfiguration(address: "http://fixture.invalid/v1/responses", model: "test",
                                           wire: .responses, streaming: true)
        let legacy = try JSONDecoder().decode(AIModelConfiguration.self,
                                               from: Data(#"{"endpoint":"https://fixture.invalid","model":"old"}"#.utf8))
        for profile in [chat, responses, http, legacy] {
            let body = try AIChatCompletionsClient.requestData(model: profile.model, messages: messages, configuration: profile)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let restored = try JSONDecoder().decode(AIModelConfiguration.self, from: JSONEncoder().encode(profile))
            let enabled = profile == chat || profile == responses
            MaintenanceSmoke.check(restored == profile && restored.streaming == enabled && json?["stream"] as? Bool == enabled,
                                   "streaming is persisted only for approved HTTPS profiles")
        }
        let first = #"{"choices":[{"index":0,"delta":{"role":"assistant"},"finish_reason":null}]}"#
        let text = #"{"choices":[{"index":0,"delta":{"content":"你好🌐"},"finish_reason":null}]}"#
        let finished = #"{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        let sse = "\u{FEFF}: heartbeat\r\n\r\ndata: \(first)\r\n\r\ndata: \(text)\r\n\r\ndata: \(finished)\n\ndata: [DONE]\n\n"
        let output = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}]}"#
        let chunk = #"{"type":"response.output_text.delta","delta":"ok","sequence_number":1}"#
        let end = #"{"type":"response.completed","sequence_number":2,"response":\#(output)}"#
        let valid = "event: response.output_text.delta\ndata: \(chunk)\n\nevent: response.completed\ndata: \(end)\n\n"
        let progress = Mutex<[AIModelProgress]>([])
        func verify(_ profile: AIModelConfiguration, _ body: String, answer: String? = nil, error: AIModelError? = nil,
                    content: Bool = false, streaming: Bool = true) async throws {
            let client: any AIModelClient = AIChatCompletionsClient(configuration: profile, key: "synthetic-key", session: session)
            Fixture.reply.withLock { $0 = (200, body) }
            Fixture.streamed.withLock { $0 = streaming }
            let before = Fixture.calls.withLock { $0 }
            progress.withLock { $0 = [] }
            do {
                let result = try await client.complete(messages, progress: { milestone in
                    progress.withLock { $0.append(milestone) }
                })
                MaintenanceSmoke.check(result == answer && error == nil, "completed stream returns a single validated envelope")
            } catch let issue as AIModelError {
                MaintenanceSmoke.check(issue == error, "stream expected \(String(describing: error)), got \(issue)")
            }
            let events = progress.withLock { $0 }
            let after = Fixture.calls.withLock { $0 }
            MaintenanceSmoke.check(events == (content ? [.invoking, .receiving] : [.invoking]) && after == before + 1,
                                   "one request, only content emits first-delta progress")
        }
        defer { Fixture.streamed.withLock { $0 = false } }
        try await verify(chat, sse, answer: "你好🌐", content: true)
        let firstID = first.replacingOccurrences(of: "{\"choices\"", with: "{\"id\":\"one\",\"choices\"")
        let nextID = text.replacingOccurrences(of: "{\"choices\"", with: "{\"id\":\"two\",\"choices\"")
        try await verify(chat, "data: \(firstID)\n\ndata: \(nextID)\n\n", error: .invalidResponse)
        try await verify(chat, "data: \(text)\n\ndata: \(finished)\n\nevent: error\ndata: [DONE]\n\n",
                         error: .incompleteResponse, content: true)
        try await verify(chat, "data: {invalid}\n\n", error: .invalidResponse)
        try await verify(chat, "data: \(text)\n\ndata: \(finished)\n\ndata: \(finished)\n\n",
                         error: .invalidResponse, content: true)
        try await verify(responses, valid, answer: "ok", content: true)
        try await verify(responses, "data: \(end)\n\n", answer: "ok")
        try await verify(responses, output, answer: "ok", streaming: false)
        try await verify(chat, ": hello\n\ndata: \(first)\n\n", error: .incompleteResponse)
        try await verify(chat, "data: \(text)\n\ndata: [DONE]\n\n", error: .incompleteResponse, content: true)
        try await verify(chat, "data: \(text)\n\ndata: \(finished)\n\n", error: .incompleteResponse, content: true)
        try await verify(chat, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{}]}}]}\n\n", error: .unexpectedToolCall)
        try await verify(chat, "data: {\"choices\":[{\"delta\":{\"refusal\":\"no\"}}]}\n\n", error: .responseFiltered)
        try await verify(chat, "data: {\"error\":{\"code\":\"rate_limit_exceeded\"}}\n\n", error: .rateLimited)
        try await verify(chat, "data: " + String(repeating: "x", count: AIModelLimits.response) + "\n\n", error: .responseTooLarge)
        try await verify(responses, "data: \(chunk)\n\ndata: \(chunk)\n\n", error: .invalidResponse, content: true)
        try await verify(responses, valid.replacingOccurrences(of: #""delta":"ok""#, with: #""delta":"bad""#),
                         error: .incompleteResponse, content: true)
        try await verify(responses, "data: {\"type\":\"response.function_call_arguments.delta\"}\n\n",
                         error: .unexpectedToolCall)
        Fixture.reply.withLock { $0 = (200, sse) }
        let cancelled = Task {
            try await AIChatCompletionsClient(configuration: chat, key: "synthetic-key", session: session)
                .complete(messages, progress: { event in
                    if event == .receiving { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }
        do { _ = try await cancelled.value; throw DesktopReadError("Cancelled SSE returned a reply") }
        catch is CancellationError {}
        print("PASS opt-in HTTPS Chat and Responses SSE, first content, UTF-8, no replay, refusal, tool, truncation and cancellation")
    }

    private final class DelayedResponse: AIModelClient {
        let pending = Mutex<CheckedContinuation<String, Never>?>(nil)
        func complete(_ messages: [AIModelMessage]) async throws -> String {
            await withCheckedContinuation { response in pending.withLock { $0 = response } }
        }
    }

    private final class Fixture: URLProtocol, @unchecked Sendable {
        static let reply = Mutex((200, ""))
        static let streamed = Mutex(false)
        static let calls = Mutex(0)
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.calls.withLock { $0 += 1 }
            let (status, body) = Self.reply.withLock { $0 }
            let streamed = Self.streamed.withLock { $0 }
            var headers = ["Content-Length": String(body.utf8.count)]
            if streamed { headers["Content-Type"] = "text/event-stream; charset=utf-8" }
            guard let url = request.url, url.host == "fixture.invalid",
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if streamed && body.utf8.count < 1024 {
                for byte in body.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
            } else {
                client?.urlProtocol(self, didLoad: Data(body.utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
