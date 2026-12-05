import Darwin
import Foundation

struct AILocalCLIConfiguration: Codable, Equatable, Sendable {
    let executable: URL
    let arguments: [String]
    let modelFile: URL?

    init(executablePath: String, arguments: [String], modelPath: String? = nil) throws {
        guard let executable = Self.regularFile(executablePath),
              FileManager.default.isExecutableFile(atPath: executable.path),
              Self.isMachO(executable) else { throw AIModelError.invalidCLIExecutable }
        guard arguments.count <= 64, arguments.lazy.map(\.utf8.count).reduce(0, +) <= 4096,
              arguments.allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              !arguments.contains("{model}") || modelPath != nil else { throw AIModelError.invalidCLIArguments }
        if let modelPath {
            guard let file = Self.regularFile(modelPath), Self.header(file) == Data("GGUF".utf8) else {
                throw AIModelError.invalidCLIModel
            }
            modelFile = file
        } else {
            modelFile = nil
        }
        self.executable = executable
        self.arguments = arguments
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
        let input = Data(messages.map { "[\($0.role.uppercased())]\n\($0.content)" }.joined(separator: "\n\n").utf8)
        guard input.count <= AIModelLimits.request else { throw AIModelError.requestTooLarge }
        let command = try sandboxedCommand()
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, input: input, timeout: 180, outputLimit: AIModelLimits.response)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AIModelError.cliIsolationUnavailable
        }
        if result.timedOut { throw AIModelError.cliTimedOut }
        if result.stderr.starts(with: Data("sandbox-exec:".utf8)) { throw AIModelError.cliIsolationUnavailable }
        guard result.succeeded, result.exitedNormally else { throw AIModelError.cliFailed(result.status) }
        guard !result.truncated, let output = String(data: result.stdout, encoding: .utf8)?.trimmed, !output.isEmpty else {
            throw AIModelError.cliInvalidOutput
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
            verified.arguments.map { $0 == "{model}" ? model.path : $0 }
        } ?? verified.arguments
        return Command(executable: sandbox, arguments: ["-p", profile] + parameters + [verified.executable.path] + arguments,
                       environment: ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "TMPDIR": "/var/empty", "LC_ALL": "en_US.UTF-8"],
                       workingDirectory: URL(fileURLWithPath: "/", isDirectory: true))
    }
}
