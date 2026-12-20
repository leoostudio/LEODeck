import Foundation

@MainActor
enum ClaudeCLIRegression {
    // Opt in to inspecting a real signed installation. Stop before auth, Keychain or inference.
    static func inspectInstallation(in root: URL, path: String) async throws {
        guard let installation = AIAgentCLIInstallation(tool: .claude, path: path) else {
            throw AIModelError.agentCLIUnsupported
        }
        let home = root.appendingPathComponent("empty-claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let client = AIAgentCLIClient(configuration: try .init(installation: installation), home: home)
        let inspection = Task {
            try await client.verify(onLogin: { version in
                print("PASS installed Claude Code \(version ?? "unknown") signature, isolated startup and required flags")
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await inspection.value
            throw DesktopReadError("Expected inspection to stop before sign-in")
        } catch is CancellationError where inspection.isCancelled {}
    }

    static func run(in root: URL) async throws {
        func expect(_ error: AIModelError, from text: String) throws {
            do {
                _ = try AIAgentCLIClient.decode(Data(text.utf8), tool: .claude)
                throw DesktopReadError("Claude accepted an invalid response")
            } catch let issue as AIModelError {
                MaintenanceSmoke.check(issue == error && !issue.localizedDescription.contains("private-marker"),
                                       "Claude error handling keeps CLI text private")
            }
        }

        let scalar = #"{"type":"result","subtype":"success","is_error":false,"result":"legacy"}"#
        let legacy = try AIAgentCLIClient.decode(Data(scalar.utf8), tool: .claude)
        MaintenanceSmoke.check(legacy == "legacy", "plain result envelope remains readable")
        try expect(.agentToolUse, from: #"{"type":"result","subtype":"success","is_error":false,"usage":{"server_tool_use":{"web_search_requests":1}},"result":"private-marker"}"#)
        try expect(.agentOutput, from: #"{"type":"tool_use","name":"Bash","input":{}}"#)
        try expect(.agentProtocolError, from: #"{"type":"result","subtype":"error_max_structured_output_retries","is_error":true,"errors":["private-marker"]}"#)
        try expect(.serverUnavailable, from: #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["overloaded_error private-marker"]}"#)
        try expect(.agentAccess, from: #"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 403 private-marker"}"#)
        let rejected = CommandResult(status: 1, stdout: Data(#"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 401 private-marker"}"#.utf8),
                                     stderr: Data(), timedOut: false, truncated: false)
        MaintenanceSmoke.check(AIAgentCLIClient.failure(rejected, tool: .claude) == .agentCLILogin(.claude),
                               "Claude rejects invalid sessions on nonzero exit")
        print("PASS Claude response envelopes, structured failure classification and tool-use rejection")

        let probe = Command(executable: "/usr/bin/sandbox-exec",
                            arguments: ["-p", "(version 3) (allow default)", "/usr/bin/true"], environment: [:])
        let sandbox = try await CommandRunner.runInMemory(probe)
        if !sandbox.succeeded && sandbox.errorText.contains("sandbox_apply: Operation not permitted")
            && ProcessInfo.processInfo.environment["LEODECK_CLI_SANDBOX_REQUIRED"] != "1" {
            print("SKIP Claude process isolation: the outer development sandbox does not allow nested sandbox-exec")
            return
        }
        MaintenanceSmoke.check(sandbox.succeeded, "macOS sandbox for Claude")
        let home = root.appendingPathComponent("claude-regression", isDirectory: true)
        let credential = home.appendingPathComponent(".claude/.credentials.json")
        let files = FileManager.default
        try files.createDirectory(at: credential.deletingLastPathComponent(), withIntermediateDirectories: true)
        func fixture(_ name: String) throws -> AIAgentCLIClient {
            let executable = home.appendingPathComponent(name)
            try files.copyItem(at: root.appendingPathComponent("ai-agent-cli"), to: executable)
            guard let install = AIAgentCLIInstallation(tool: .claude, path: executable.path) else {
                throw DesktopReadError("Cannot install Claude fixture")
            }
            let configuration = try AIAgentCLIConfiguration(installation: install)
            return AIAgentCLIClient(configuration: configuration, home: home, isTrusted: { $0 == configuration })
        }

        let native = try fixture("claude")
        let older = try fixture("claude-without-auth")
        let unsupported = try fixture("claude-without-schema")
        let test = AIConnectionTest()
        func check(_ client: AIAgentCLIClient, mode: String, state: AIConnectionTest.State) async throws {
            try Data(mode.utf8).write(to: credential)
            var saved: AIAgentCLIConfiguration?
            test.run(client) { saved = $0; return true }
            try await MaintenanceSmoke.wait { !test.busy }
            MaintenanceSmoke.check(test.state == state && saved == (state == .enabled ? client.configuration : nil),
                                   "Claude \(mode) response, state and save gate")
        }
        try await check(unsupported, mode: "valid", state: .failed(.installation, .agentSchemaUnavailable))
        try await check(native, mode: "signed-out", state: .failed(.login, .agentCLILogin(.claude)))
        try await check(native, mode: "status-failed", state: .failed(.login, .connectionFailed))
        try await check(native, mode: "limited", state: .failed(.response, .rateLimited))
        try await check(native, mode: "tool", state: .failed(.response, .agentToolUse))
        try await check(native, mode: "malformed", state: .failed(.diagnosis, .agentProtocolError))
        try await check(native, mode: "invalid", state: .failed(.diagnosis, .invalidDiagnosis))
        try await check(native, mode: "valid", state: .enabled)
        try await check(older, mode: "expired", state: .failed(.login, .agentCLILogin(.claude)))
        try await check(older, mode: "valid", state: .enabled)
        print("PASS Claude native flags, schema, sign-in with and without auth status, citations and activation")
    }
}
