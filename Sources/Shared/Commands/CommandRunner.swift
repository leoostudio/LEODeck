import Darwin
import Foundation

struct Command: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]

    var preview: String {
        ([executable] + arguments).map { Shell.quote($0) }.joined(separator: " ")
    }
}

struct CommandResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let truncated: Bool

    var succeeded: Bool { status == 0 && !timedOut }
    var errorText: String { String(decoding: stderr, as: UTF8.self).trimmed }

    var output: String {
        let detail = [String(decoding: stdout, as: UTF8.self).trimmed, errorText]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        return [
            timedOut ? studioText("命令执行超时。") : "",
            detail,
            truncated ? studioText("输出已截断。") : ""
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

enum CommandRunner {
    /// Captures CLI output in private temporary files and removes them after the command returns.
    static func run(_ command: Command, timeout: TimeInterval = 20) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            try runBlocking(command, timeout: timeout)
        }.value
    }

    /// Uses bounded pipe capture for commands that handle Secrets or other sensitive data.
    static func runInMemory(_ command: Command, input: Data? = nil, timeout: TimeInterval = 20,
                            outputLimit: Int = 2 * 1024 * 1024) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            try runInMemoryBlocking(command, input: input, timeout: timeout, outputLimit: outputLimit)
        }.value
    }

    private static func runInMemoryBlocking(_ command: Command, input: Data?, timeout: TimeInterval,
                                           outputLimit: Int) throws -> CommandResult {
        let process = makeProcess(command)
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = input.map { _ in Pipe() }
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
        try process.run()

        let group = DispatchGroup()
        let output = PipeCapture()
        let errors = PipeCapture()
        group.enter()
        DispatchQueue.global().async {
            output.read(from: stdout.fileHandleForReading, limit: outputLimit)
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errors.read(from: stderr.fileHandleForReading, limit: 2 * 1024 * 1024)
            group.leave()
        }
        if let stdin, let input {
            group.enter()
            DispatchQueue.global().async {
                let writer = stdin.fileHandleForWriting
                if fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 {
                    try? writer.write(contentsOf: input)
                }
                try? writer.close()
                group.leave()
            }
        }

        let timedOut = wait(for: process, timeout: timeout)
        guard group.wait(timeout: .now() + 1) == .success else { throw CocoaError(.fileReadUnknown) }
        return CommandResult(status: process.terminationStatus, stdout: output.data, stderr: errors.data,
                             timedOut: timedOut, truncated: output.truncated || errors.truncated)
    }

    private static func runBlocking(_ command: Command, timeout: TimeInterval) throws -> CommandResult {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }

        let stdout = directory.appendingPathComponent("stdout")
        let stderr = directory.appendingPathComponent("stderr")
        try Data().write(to: stdout)
        try Data().write(to: stderr)
        let outputHandle = try FileHandle(forWritingTo: stdout)
        let errorHandle = try FileHandle(forWritingTo: stderr)
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }

        let process = makeProcess(command)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = errorHandle

        try process.run()
        let timedOut = wait(for: process, timeout: timeout)
        let output = try readOutput(stdout)
        let errors = try readOutput(stderr)
        return CommandResult(status: process.terminationStatus, stdout: output.data, stderr: errors.data,
                             timedOut: timedOut, truncated: output.truncated || errors.truncated)
    }

    static func makeProcess(_ command: Command) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        return process
    }

    private static func wait(for process: Process, timeout: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + timeout
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: deadline, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()

        return process.terminationReason == .uncaughtSignal && DispatchTime.now() >= deadline
    }

    // Each capture has a single writer. The caller reads it after its dispatch group finishes.
    private final class PipeCapture: @unchecked Sendable {
        private(set) var data = Data()
        private(set) var truncated = false

        func read(from handle: FileHandle, limit: Int) {
            do {
                while let bytes = try handle.read(upToCount: 16 * 1024), !bytes.isEmpty {
                    let remaining = limit - data.count
                    data.append(contentsOf: bytes.prefix(remaining))
                    if bytes.count > remaining { truncated = true }
                }
            } catch {
                truncated = true
            }
        }
    }

    private static func readOutput(_ url: URL) throws -> (data: Data, truncated: Bool) {
        let limit = 2 * 1024 * 1024
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        return (Data(data.prefix(limit)), data.count > limit)
    }
}

final class CommandLogProcess: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var stdout = ""
        var stderr = ""
        var truncated = false
        var status: Int32?
    }

    private struct Buffer {
        let limit: Int
        var bytes = Data()
        var truncated = false

        mutating func append(_ chunk: Data) {
            bytes.append(chunk)
            let excess = bytes.count - limit
            guard excess > 0 else { return }
            let boundary = bytes.index(bytes.startIndex, offsetBy: excess)
            // Drop complete old lines where possible. Keep a suffix for oversized lines.
            let search = bytes[boundary...].prefix(4096)
            let start = search.firstIndex(of: 10).map { bytes.index(after: $0) } ?? boundary
            bytes = Data(bytes[start...])
            truncated = true
        }
    }

    private let process: Process
    private let ownedGroup: pid_t?
    private let lock = NSLock()
    private var stdout = Buffer(limit: 512 * 1024)
    private var stderr = Buffer(limit: 64 * 1024)
    private var status: Int32?
    private var stopped = false
    private var revision = 0

    init(_ command: Command) throws {
        process = CommandRunner.makeProcess(command)
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let pid = process.processIdentifier
        ownedGroup = getpgid(pid) == pid ? pid : nil

        let readers = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)
        readers.enter()
        queue.async {
            self.read(output.fileHandleForReading, isError: false)
            readers.leave()
        }
        readers.enter()
        queue.async {
            self.read(errors.fileHandleForReading, isError: true)
            readers.leave()
        }
        readers.notify(queue: queue) {
            self.process.waitUntilExit()
            self.lock.withLock {
                self.status = self.process.terminationStatus
                self.revision += 1
            }
        }
    }

    func snapshot(after previousRevision: Int) -> (Int, Snapshot)? {
        let state = lock.withLock {
            previousRevision == revision ? nil : (revision, stdout, stderr, status)
        }
        guard let (revision, stdout, stderr, status) = state else { return nil }
        return (revision, Snapshot(stdout: String(decoding: stdout.bytes, as: UTF8.self),
                                   stderr: String(decoding: stderr.bytes, as: UTF8.self),
                                   truncated: stdout.truncated || stderr.truncated, status: status))
    }

    func stop() {
        let shouldStop = lock.withLock {
            guard !stopped, status == nil, process.isRunning || ownedGroup != nil else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        if let ownedGroup {
            kill(-ownedGroup, SIGTERM)
        } else if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.lock.withLock({ self.status == nil }) else { return }
            if let group = self.ownedGroup {
                kill(-group, SIGKILL)
            } else if self.process.isRunning {
                kill(self.process.processIdentifier, SIGKILL)
            }
        }
    }

    private func read(_ handle: FileHandle, isError: Bool) {
        while true {
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.withLock {
                if isError { stderr.append(chunk) } else { stdout.append(chunk) }
                revision += 1
            }
        }
    }
}

enum Shell {
    static func quote(_ value: String) -> String {
        if !value.isEmpty && value.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || "/._-:=@".utf8.contains($0)
        }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
