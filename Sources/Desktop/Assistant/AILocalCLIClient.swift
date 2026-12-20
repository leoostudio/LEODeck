import Darwin
import Foundation

enum OfflineCLIError: Error, Equatable, Sendable {
    case missingModel, placeholder, dependency, arguments, modelLoad, interrupted
    case emptyOutput, outputLimit, outputFormat

    var errorDescription: String {
        switch self {
        case .missingModel: studioText("参数引用了 {model}。请选择 GGUF 文件，或移除该参数。")
        case .placeholder: studioText("请将 {model} 单独写一行，或使用 --model={model}。不要添加引号。")
        case .dependency: studioText("离线 CLI 无法加载依赖库。请使用独立可执行文件，或将所需动态库与 CLI 放在同一目录。")
        case .arguments: studioText("离线 CLI 不接受当前参数。请核对选项名称，每行只填一个参数。")
        case .modelLoad: studioText("离线 CLI 无法加载模型。请检查 GGUF 文件、模型参数和可用内存。")
        case .interrupted: studioText("离线 CLI 意外退出。请检查可用内存和本机版本兼容性。")
        case .emptyOutput: studioText("离线 CLI 没有返回内容。请确认它从标准输入读取请求并向标准输出写入诊断 JSON。")
        case .outputLimit: studioText("离线 CLI 输出超过限制。请关闭详细日志并缩短回答。")
        case .outputFormat: studioText("离线 CLI 已响应，但未返回单个诊断 JSON 对象。请关闭提示词回显，将日志写到标准错误。")
        }
    }
}

struct AILocalCLIConfiguration: Codable, Equatable, Sendable {
    let executable: URL
    let arguments: [String]
    let modelFile: URL?

    init(executablePath: String, arguments: [String], modelPath: String? = nil) throws {
        guard let executable = Self.regularFile(executablePath),
              FileManager.default.isExecutableFile(atPath: executable.path),
              Self.isMachO(executable) else { throw AIModelError.invalidCLIExecutable }
        guard arguments.count <= 64, arguments.lazy.map(\.utf8.count).reduce(0, +) <= 4096,
              arguments.allSatisfy({ !$0.trimmed.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw AIModelError.invalidCLIArguments }
        for argument in arguments where argument.contains("{model}") {
            guard argument == "{model}" ||
                    argument.range(of: #"^--?[A-Za-z0-9][A-Za-z0-9._-]*=\{model\}$"#, options: .regularExpression) != nil
            else { throw AIModelError.offline(.placeholder) }
            guard let modelPath, !modelPath.trimmed.isEmpty else { throw AIModelError.offline(.missingModel) }
        }
        if let modelPath {
            guard let file = Self.regularFile(modelPath), Self.header(file) == Data("GGUF".utf8),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 4 else {
                throw AIModelError.invalidCLIModel
            }
            modelFile = file
        } else {
            modelFile = nil
        }
        self.executable = executable
        self.arguments = arguments
    }

    /// A runner may have a built-in default path. Warn about missing arguments without breaking that setup.
    static func referencesModel(_ arguments: [String], modelPath: String) -> Bool {
        arguments.contains { argument in
            argument.contains("{model}") || argument == modelPath || argument.hasSuffix("=" + modelPath)
        }
    }

    static func isMachO(_ file: URL) -> Bool {
        guard let magic = header(file) else { return false }
        switch Array(magic) {
        case [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf]: return true
        default: return false
        }
    }

    static func regularFile(_ path: String) -> URL? {
        guard let physical = physicalPath(path) else { return nil }
        let file = URL(fileURLWithPath: physical, isDirectory: false)
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }

    static func physicalPath(_ path: String) -> String? {
        let path = path.trimmed
        guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil,
              let canonicalPath = realpath(path, nil) else { return nil }
        defer { free(canonicalPath) }
        // The kernel matches literal sandbox rules against the physical path, including /private.
        return String(cString: canonicalPath)
    }

    private static func header(_ file: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 4)
    }
}

struct AILocalCLIClient: AIModelClient {
    let configuration: AILocalCLIConfiguration

    func complete(_ messages: [AIModelMessage]) async throws -> String {
        try await complete(messages, progress: { _ in })
    }

    func complete(_ messages: [AIModelMessage], progress: AIModelProgressHandler) async throws -> String {
        try Task.checkCancellation()
        let input = AIRequestBuilder.cliData(messages)
        guard input.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        let command = try sandboxedCommand()
        await progress(.invoking)
        try Task.checkCancellation()
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, input: input, timeout: 180, outputLimit: AIModelLimits.response)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AIModelError.cliIsolationUnavailable
        }
        try Task.checkCancellation()
        return try Self.response(result)
    }

    static func response(_ result: CommandResult) throws -> String {
        if result.timedOut { throw AIModelError.cliTimedOut }
        // Report only known symptoms. Neither stream is safe to include in UI errors.
        guard result.succeeded, result.exitedNormally else {
            let detail = String(decoding: result.stderr.prefix(4096), as: UTF8.self).lowercased()
            if detail.hasPrefix("sandbox-exec:") { throw AIModelError.cliIsolationUnavailable }
            if detail.contains("library not loaded:") || detail.contains("symbol not found:") {
                throw AIModelError.offline(.dependency)
            }
            if !result.exitedNormally { throw AIModelError.offline(.interrupted) }
            if detail.contains("unknown argument") || detail.contains("unrecognized option") || detail.contains("unknown option") {
                throw AIModelError.offline(.arguments)
            }
            if detail.contains("failed to load model") || detail.contains("error loading model") {
                throw AIModelError.offline(.modelLoad)
            }
            throw AIModelError.cliFailed(result.status)
        }
        guard !result.truncated else { throw AIModelError.offline(.outputLimit) }
        guard let output = String(data: result.stdout, encoding: .utf8)?.trimmed else { throw AIModelError.cliInvalidOutput }
        guard !output.isEmpty else { throw AIModelError.offline(.emptyOutput) }
        // Preserve the existing fenced-JSON compatibility in AIDiagnosis.decode.
        let content: String
        if output.hasPrefix("```") && output.hasSuffix("```"), let line = output.firstIndex(of: "\n") {
            content = String(output[output.index(after: line)...].dropLast(3)).trimmed
        } else {
            content = output
        }
        guard (try? JSONSerialization.jsonObject(with: Data(content.utf8))) is [String: Any] else {
            throw AIModelError.offline(.outputFormat)
        }
        return output
    }

    private func sandboxedCommand() throws -> Command {
        let sandbox = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: sandbox) else { throw AIModelError.cliIsolationUnavailable }
        // Recheck saved paths at launch, including symlinks that may have been replaced since setup.
        let verified = try AILocalCLIConfiguration(executablePath: configuration.executable.path,
                                                   arguments: configuration.arguments, modelPath: configuration.modelFile?.path)
        guard verified.executable == configuration.executable else { throw AIModelError.invalidCLIExecutable }
        guard verified.modelFile == configuration.modelFile else { throw AIModelError.invalidCLIModel }

        let parent = verified.executable.deletingLastPathComponent()
        let neighbors = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        let libraries = Set(neighbors.filter { $0.pathExtension == "dylib" }.compactMap { AILocalCLIConfiguration.regularFile($0.path) })
            .filter {
                $0.deletingLastPathComponent().path == parent.path && $0.pathExtension == "dylib"
                    && AILocalCLIConfiguration.isMachO($0)
            }
            .sorted { $0.path < $1.path }

        // SBPL parameters pass paths as data, keeping shell and profile syntax out of operator inputs.
        var parameters = ["-D", "AI_EXEC=\(verified.executable.path)"]
        var libraryRules = ""
        for (index, library) in libraries.enumerated() {
            let name = "AI_LIB_\(index)"
            parameters += ["-D", "\(name)=\(library.path)"]
            libraryRules += "\n(allow file-read* file-test-existence file-map-executable (literal (param \"\(name)\")))"
        }
        var modelRule = ""
        if let model = verified.modelFile {
            parameters += ["-D", "AI_MODEL=\(model.path)"]
            modelRule = "\n(allow file-read* file-test-existence (literal (param \"AI_MODEL\")))"
        }

        let profile = """
        (version 3)
        (deny default)
        (import "dyld-support.sb")
        (allow syscall*)
        (allow mach-bootstrap)
        (allow sysctl-read)
        (allow process-info* (target self))
        (allow process-exec (literal (param "AI_EXEC")))
        (allow file-read* file-test-existence file-map-executable
            (literal (param "AI_EXEC")) (subpath "/usr/lib") (subpath "/System/Library"))
        (allow file-read* file-test-existence
            (literal "/dev/null") (literal "/dev/zero") (literal "/dev/random") (literal "/dev/urandom")
            (literal "/dev/stdin") (literal "/dev/fd/0") (subpath "/usr/share/locale"))
        \(libraryRules)\(modelRule)
        (deny file-write*)
        (deny network*)
        (deny process-fork)
        """
        let arguments = verified.modelFile.map { model in
            // Each substituted value remains one literal argv member, including spaces and shell punctuation.
            verified.arguments.map { $0.replacingOccurrences(of: "{model}", with: model.path) }
        } ?? verified.arguments
        return Command(executable: sandbox, arguments: ["-p", profile] + parameters + [verified.executable.path] + arguments,
                       environment: ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "TMPDIR": "/var/empty", "LC_ALL": "en_US.UTF-8"],
                       workingDirectory: URL(fileURLWithPath: "/", isDirectory: true))
    }
}
