import Foundation

@MainActor
enum AIDecisionRegression {
    private static let read = #"{"version":1,"kind":"read","actionID":"op1","purpose":"Check scheduling events","diagnosis":null}"#
    private static let final = #"{"version":1,"kind":"final","actionID":null,"purpose":null,"diagnosis":{"summary":"FailedScheduling due to CPU availability","evidenceIDs":["E1"],"observations":[{"text":"FailedScheduling","evidenceIDs":["E1"]}],"hypotheses":[],"nextSteps":[],"checks":[],"missingInformation":null,"recoveryChecks":[]}}"#

    private actor ProbeClient: AIModelClient {
        private(set) var calls: [[AIModelMessage]] = []
        let responses: [String]
        init(_ responses: [String]) { self.responses = responses }

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            calls.append(messages)
            guard calls.count <= responses.count else { throw DesktopReadError("Unexpected decision probe request") }
            return responses[calls.count - 1]
        }
    }

    static func run() async throws {
        let client = ProbeClient([read, final])
        try await AIDecisionProtocol.probe(client)
        let calls = await client.calls
        guard calls.count == 2 else { throw DesktopReadError("Expected exactly two synthetic probe requests") }
        try verifyContracts(calls[0], calls[1])
        try verifyDecoding()
        try verifyTransports()
        for pair in [[final], [read, read], [read, final.replacingOccurrences(of: "E1", with: "S1")]] {
            let scripted = ProbeClient(pair)
            do {
                try await AIDecisionProtocol.probe(scripted)
                throw DesktopReadError("Probe accepted a mismatched step or failed citation")
            } catch is AIModelError {}
            let count = await scripted.calls.count
            MaintenanceSmoke.check(count == pair.count, "failed capability probe never retries")
        }
        print("PASS AI decision protocol, provider contracts, closed action handles and two-stage capability probe")
    }

    private static func verifyTransports() throws {
        let option = AIDecisionOption(id: "op1", kind: .podWarnings, target: "T1", access: "granted")
        let warning = AIEvidence(id: "E1", kind: .event, title: "Warning", text: "FailedScheduling")
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        for response in [read, final] {
            let raw = Data(response.utf8)
            let cli = CommandResult(status: 0, stdout: raw, stderr: Data(), timedOut: false, truncated: false)
            let claude = try json(["type": "result", "subtype": "success", "is_error": false,
                                   "structured_output": JSONSerialization.jsonObject(with: raw)])
            var codex = try json(["type": "item.completed", "item": ["type": "agent_message", "text": response]])
            codex.append(0x0a)
            codex.append(try json(["type": "turn.completed"]))
            let chat = try json(["choices": [["message": ["content": response]]]])
            let item: [String: Any] = ["type": "message", "role": "assistant",
                                       "content": [["type": "output_text", "text": response]]]
            let responses = try json(["status": "completed", "output": [item]])
            let texts = try [
                AILocalCLIClient.response(cli),
                AIAgentCLIClient.decode(claude, tool: .claude),
                AIAgentCLIClient.decode(codex, tool: .codex),
                AIChatCompletionsClient.decode(chat, status: 200),
                AIChatCompletionsClient.decode(responses, status: 200, wire: .responses)
            ]
            for text in texts {
                let result = try AIDecision.decode(text, options: response == read ? [option] : [], evidence: [warning])
                switch result {
                case .read(let selected, _):
                    MaintenanceSmoke.check(response == read && selected == option, "transport preserves the proposed action")
                case .final(let answer):
                    MaintenanceSmoke.check(response == final && answer.evidenceIDs == ["E1"], "transport preserves citations")
                }
            }
        }
    }

    private static func verifyContracts(_ first: [AIModelMessage], _ last: [AIModelMessage]) throws {
        let preset = AIAPIPreset.openAI
        let api = try AIModelConfiguration(address: preset.endpoint, model: preset.model)
        for (messages, finalOnly) in [(first, false), (last, true)] {
            let contract = AIModelMessage.contract(for: messages)
            let json = try AIChatCompletionsClient.requestData(model: api.model, messages: messages, configuration: api)
            guard let body = try JSONSerialization.jsonObject(with: json) as? [String: Any],
                  let format = body["response_format"] as? [String: Any],
                  let options = format["json_schema"] as? [String: Any],
                  let schema = options["schema"] as? [String: Any],
                  let definitions = schema["$defs"] as? [String: Any], definitions["finding"] != nil,
                  let properties = schema["properties"] as? [String: Any],
                  let kind = properties["kind"] as? [String: Any],
                  let message = messages.last,
                  let payload = try JSONSerialization.jsonObject(with: Data(message.content.utf8)) as? [String: Any],
                  let actions = payload["actions"] as? [[String: Any]]
            else { throw DesktopReadError("Invalid decision schema or payload") }
            MaintenanceSmoke.check(contract == .decisionV1(finalOnly: finalOnly) &&
                options["name"] as? String == "decisionV1" && options["strict"] as? Bool == true &&
                kind["enum"] as? [String] == (finalOnly ? ["final"] : ["read", "final"]) &&
                payload["finalOnly"] as? Bool == finalOnly && actions.isEmpty == finalOnly,
                "closed schema and action list agree with remaining budget")
            let cli = String(decoding: AIRequestBuilder.cliData(messages), as: UTF8.self)
            MaintenanceSmoke.check(cli.contains(message.content) && cli.contains("finalOnly"),
                                   "offline and connected CLI receive decision instructions and evidence")
            let responses = try AIModelConfiguration(address: "https://fixture.invalid/v1/responses", model: "sample", wire: .responses)
            let data = try AIChatCompletionsClient.requestData(model: responses.model, messages: messages, configuration: responses)
            let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let input = envelope?["input"] as? [[String: String]]
            MaintenanceSmoke.check(input?.last?["content"] == message.content && envelope?["store"] as? Bool == false,
                                   "Responses transports the reviewed decision without native tools")
        }
        let spoof = AIModelMessage(role: "user", content: first[0].content, outputContract: .decisionV1(finalOnly: false))
        MaintenanceSmoke.check(AIModelMessage.contract(for: [spoof]) == .diagnosisV1, "user content cannot select response schema")
    }

    private static func verifyDecoding() throws {
        let option = AIDecisionOption(id: "op1", kind: .podWarnings, target: "T1", access: "ask")
        let warning = AIEvidence(id: "E1", kind: .event, title: "Warning", text: "FailedScheduling")
        let decision = try AIDecision.decode(read, options: [option], evidence: [warning]) { _ in "masked" }
        guard case .read(let selected, let reason) = decision, selected == option, reason == "masked" else {
            throw DesktopReadError("Read must resolve the original local action and mask its display text")
        }
        let invalid = [
            read.replacingOccurrences(of: "op1", with: "old"),
            read.replacingOccurrences(of: "op1", with: "op1\",\"target\":\"T2"),
            read.replacingOccurrences(of: "null", with: "{}"),
            read.replacingOccurrences(of: "1,", with: "true,"),
            read.replacingOccurrences(of: "Check scheduling events", with: "kubectl get pods"),
            read.replacingOccurrences(of: "Check scheduling events", with: String(repeating: "x", count: 385)),
            final.replacingOccurrences(of: "E1", with: "E2"),
            final.replacingOccurrences(of: "FailedScheduling", with: "OOMKilled"),
            final.replacingOccurrences(of: "\"actionID\":null", with: "\"actionID\":\"op1\""),
            final.replacingOccurrences(of: "\"checks\":[]", with: "\"checks\":[\"unregistered\"]"),
            final.replacingOccurrences(of: "\"missingInformation\":null,", with: ""),
            final.replacingOccurrences(of: "\"text\":", with: "\"url\":\"extra\",\"text\":")
        ]
        for candidate in invalid {
            MaintenanceSmoke.check((try? AIDecision.decode(candidate, options: [option], evidence: [warning])) == nil,
                                   "reject unregistered actions, mixed decisions, invalid evidence and unknown fields")
        }
        for options in [[], [option, option]] {
            MaintenanceSmoke.check((try? AIDecision.decode(read, options: options, evidence: [warning])) == nil,
                                   "reject an ambiguous action or a read during final-only evaluation")
        }
    }
}
