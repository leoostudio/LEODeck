import Foundation

@MainActor
enum OfflineCLIRegression {
    static func run(in root: URL) async throws {
        let executable = root.appendingPathComponent("ai-local-cli")
        let model = root.appendingPathComponent("local model; $literal.gguf")
        let restricted = root.appendingPathComponent("private-offline-fixture")
        try Data("GGUF local fixture".utf8).write(to: model)
        try Data("unavailable".utf8).write(to: restricted)

        func make(_ arguments: [String], path: String? = nil) throws -> AILocalCLIConfiguration {
            try AILocalCLIConfiguration(executablePath: executable.path, arguments: arguments, modelPath: path)
        }

        for (args, issue) in [(["--model={model}"], AIModelError.offline(.missingModel)),
                              (["--model {model}"], .offline(.placeholder)),
                              (["\"{model}\""], .offline(.placeholder)),
                              (["{model}{model}"], .offline(.placeholder)),
                              (["value\nnext"], .invalidCLIArguments),
                              ([String(repeating: "a", count: 4097)], .invalidCLIArguments)] {
            do {
                _ = try make(args)
                throw DesktopReadError("Invalid offline argument passed validation")
            } catch let error as AIModelError {
                MaintenanceSmoke.check(error == issue, "offline argument validation identifies the corrective action")
            }
        }
        let truncatedModel = root.appendingPathComponent("empty-model.gguf")
        try Data("GGUF".utf8).write(to: truncatedModel)
        let invalid = try? make(["{model}"], path: truncatedModel.path)
        MaintenanceSmoke.check(invalid == nil, "a GGUF magic number alone is not a model")
        let implicit = try make([], path: model.path)
        MaintenanceSmoke.check(!AILocalCLIConfiguration.referencesModel(implicit.arguments, modelPath: model.path)
                               && AILocalCLIConfiguration.referencesModel([model.path], modelPath: model.path)
                               && AILocalCLIConfiguration.referencesModel(["--model={model}"], modelPath: model.path),
                               "implicit model selection can be flagged without blocking saved configurations")

        for (result, issue) in [
            (CommandResult(status: 9, stdout: Data(), stderr: Data(), timedOut: true, truncated: false), AIModelError.cliTimedOut),
            (CommandResult(status: 9, stdout: Data(), stderr: Data(), timedOut: false, truncated: false, exitedNormally: false),
             .offline(.interrupted)),
            (CommandResult(status: 1, stdout: Data(), stderr: Data("dyld: Library not loaded: sensitive-content".utf8),
                           timedOut: false, truncated: false), .offline(.dependency)),
            (CommandResult(status: 0, stdout: Data([0xff]), stderr: Data(), timedOut: false, truncated: false), .cliInvalidOutput)
        ] {
            do {
                _ = try AILocalCLIClient.response(result)
                throw DesktopReadError("Unexpected successful offline response")
            } catch let error as AIModelError {
                MaintenanceSmoke.check(error == issue && !error.localizedDescription.contains("sensitive-content"),
                                       "offline failures report only safe error categories")
            }
        }
        print("PASS offline CLI model arguments, file validation, timeout and launch diagnostics")

        let probe = Command(executable: "/usr/bin/sandbox-exec",
                            arguments: ["-p", "(version 3) (allow default)", "/usr/bin/true"], environment: [:])
        let result = try await CommandRunner.runInMemory(probe)
        if !result.succeeded && result.errorText.contains("sandbox_apply: Operation not permitted")
            && ProcessInfo.processInfo.environment["LEODECK_CLI_SANDBOX_REQUIRED"] != "1" {
            print("SKIP offline CLI subprocess checks because nested sandbox-exec is unavailable")
            return
        }
        MaintenanceSmoke.check(result.succeeded, "offline CLI sandbox loads")
        let configuration = try make(["one argument; $literal", "--model={model}", restricted.path], path: model.path)
        let client = AILocalCLIClient(configuration: configuration)
        func messages(_ mode: String) -> [AIModelMessage] {
            [.init(role: "system", content: "fixture"), .init(role: "user", content: "sample-pod " + mode)]
        }
        let answer = try await client.complete(messages("ok"))
        let decoded = try AIDiagnosis.decode(answer, allowedIDs: ["S1"])
        MaintenanceSmoke.check(decoded.evidenceIDs == ["S1"], "inline model arguments preserve literal paths")
        for (mode, issue) in [("probe-unknown-option", OfflineCLIError.arguments), ("probe-model-load", .modelLoad),
                              ("probe-empty", .emptyOutput), ("probe-text", .outputFormat), ("probe-long", .outputLimit)] {
            do {
                _ = try await client.complete(messages(mode))
                throw DesktopReadError("Invalid offline response accepted")
            } catch let error as AIModelError {
                MaintenanceSmoke.check(error == .offline(issue) && !error.localizedDescription.contains("sensitive-content"),
                                       "failure \(mode) does not reveal the CLI output")
            }
        }
        try Data("not a GGUF".utf8).write(to: model)
        do {
            _ = try await client.complete(messages("ok"))
            throw DesktopReadError("Offline session accepted a replaced model file")
        } catch AIModelError.invalidCLIModel {}
        print("PASS offline CLI sandbox, inline model paths, stderr privacy, bounded JSON and replaced files")
    }
}
