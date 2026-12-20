import Darwin
import Foundation

struct Command: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    let history: CommandHistory.Metadata?
    let workingDirectory: URL?

    init(executable: String, arguments: [String], environment: [String: String], history: CommandHistory.Metadata? = nil,
         workingDirectory: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.history = history
        self.workingDirectory = workingDirectory
    }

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
    let exitedNormally: Bool

    init(status: Int32, stdout: Data, stderr: Data, timedOut: Bool, truncated: Bool, exitedNormally: Bool = true) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.truncated = truncated
        self.exitedNormally = exitedNormally
    }

    var succeeded: Bool { status == 0 && !timedOut }
    var exitCode: Int32? { exitedNormally ? status : nil }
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
        try await execute(command.history) { invocation in
            try runBlocking(command, timeout: timeout, invocation: invocation)
        }
    }

    /// Uses bounded pipe capture for commands that handle Secrets or other sensitive data.
    static func runInMemory(_ command: Command, input: Data? = nil, timeout: TimeInterval = 20,
                            outputLimit: Int = 2 * 1024 * 1024) async throws -> CommandResult {
        try await execute(command.history) { invocation in
            try runInMemoryBlocking(command, input: input, timeout: timeout, outputLimit: outputLimit, invocation: invocation)
        }
    }

    /// A finite log read keeps the newest complete lines and shares cancellation with other finite reads.
    static func logSnapshot(_ command: Command) async throws -> CommandResult {
        try await execute(nil) { invocation in
            try runInMemoryBlocking(command, input: nil, timeout: 16, outputLimit: 512 * 1024,
                                    invocation: invocation, keepTail: true)
        }
    }

    private static func execute(_ metadata: CommandHistory.Metadata?,
                                _ work: @escaping @Sendable (ProcessLifetime) throws -> CommandResult) async throws -> CommandResult {
        let invocation = ProcessLifetime()
        let recording = CommandHistory.Recording(metadata)
        var completed: CommandResult?
        do {
            let result = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                // Process and pipe waits are blocking. Keep them off the Swift task executor.
                let response = await withCheckedContinuation { (continuation: CheckedContinuation<Result<CommandResult, Error>, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: Result { try work(invocation) })
                    }
                }
                completed = try? response.get()
                try Task.checkCancellation()
                return try response.get()
            } onCancel: {
                invocation.cancel()
            }
            if let recording { await recording.store.append(recording.entry(for: result)) }
            return result
        } catch {
            if let recording {
                let status: CommandHistory.Status
                let diagnosis: CommandHistory.Diagnosis
                if error is CancellationError { (status, diagnosis) = (.cancelled, .cancelled) }
                else if invocation.didTimeOut { (status, diagnosis) = (.timeout, .timeout) }
                else if invocation.didFailToStart { (status, diagnosis) = (.launchFailed, .launchFailed) }
                else { (status, diagnosis) = (.failed, .failed) }
                await recording.store.append(recording.entry(status, diagnosis: diagnosis, exitCode: completed?.exitCode))
            }
            throw error
        }
    }

    private static func runInMemoryBlocking(_ command: Command, input: Data?, timeout: TimeInterval,
                                           outputLimit: Int, invocation: ProcessLifetime, keepTail: Bool = false) throws -> CommandResult {
        let process = makeProcess(command)
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = input.map { _ in Pipe() }
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
        try invocation.start(process, timeout: timeout)
        defer { invocation.finish() }

        let group = DispatchGroup()
        let output = PipeCapture()
        let errors = PipeCapture()
        group.enter()
        DispatchQueue.global().async {
            output.read(from: stdout.fileHandleForReading, limit: outputLimit, keepTail: keepTail)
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

        process.waitUntilExit()
        if group.wait(timeout: .now() + 1) != .success {
            // A child can outlive the group leader and keep a pipe open after it exits.
            invocation.forceStop()
            guard group.wait(timeout: .now() + 1) == .success else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        return CommandResult(status: process.terminationStatus, stdout: output.data, stderr: errors.data,
                             timedOut: invocation.didTimeOut, truncated: output.truncated || errors.truncated,
                             exitedNormally: process.terminationReason == .exit)
    }

    private static func runBlocking(_ command: Command, timeout: TimeInterval, invocation: ProcessLifetime) throws -> CommandResult {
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

        try invocation.start(process, timeout: timeout)
        defer { invocation.finish() }
        process.waitUntilExit()
        let output = try readOutput(stdout)
        let errors = try readOutput(stderr)
        return CommandResult(status: process.terminationStatus, stdout: output.data, stderr: errors.data,
                             timedOut: invocation.didTimeOut, truncated: output.truncated || errors.truncated,
                             exitedNormally: process.terminationReason == .exit)
    }

    static func makeProcess(_ command: Command) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        if let directory = command.workingDirectory { process.currentDirectoryURL = directory }
        return process
    }

    final class ProcessLifetime: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var ownedGroup: pid_t?
        private var watchdog: DispatchWorkItem?
        private var escalation: DispatchWorkItem?
        private var cancelled = false
        private var timedOut = false
        private var forced = false
        private var launchFailed = false

        var didTimeOut: Bool { lock.withLock { timedOut } }
        var didFailToStart: Bool { lock.withLock { launchFailed } }

        func start(_ process: Process, timeout: TimeInterval? = nil) throws {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                // Publish the process and its group under the same lock that handles cancellation.
                do { try process.run() }
                catch { launchFailed = true; throw error }
                self.process = process
                let pid = process.processIdentifier
                ownedGroup = getpgid(pid) == pid ? pid : nil

                if let timeout {
                    let timer = DispatchWorkItem { [weak self] in self?.expire() }
                    watchdog = timer
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
                }
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                requestStop()
            }
        }

        private func expire() {
            lock.withLock {
                guard hasRunningProcess else { return }
                // Record the deadline even if the program catches TERM and returns a zero exit status.
                timedOut = true
                requestStop()
            }
        }

        // Called with the lock held. Both cancellation and the deadline share one escalation timer.
        private func requestStop() {
            guard escalation == nil, hasRunningProcess else { return }
            signal(SIGTERM)
            let timer = DispatchWorkItem { [weak self] in self?.forceStop() }
            escalation = timer
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: timer)
        }

        func forceStop() {
            lock.withLock { forceStopLocked() }
        }

        func finish() {
            lock.withLock {
                // The leader can exit before its descendants. Finish cleanup before discarding the group.
                if escalation != nil, ownedGroup != nil { forceStopLocked() }
                watchdog?.cancel()
                escalation?.cancel()
                process = nil
                ownedGroup = nil
            }
        }

        private func forceStopLocked() {
            guard !forced else { return }
            forced = true
            signal(SIGKILL)
        }

        private var hasRunningProcess: Bool {
            process?.isRunning == true || ownedGroup.map { kill(-$0, 0) == 0 } == true
        }

        private func signal(_ value: Int32) {
            if let ownedGroup {
                kill(-ownedGroup, value)
            } else if let process, process.isRunning {
                kill(process.processIdentifier, value)
            }
        }
    }

    // Each capture has a single writer. The caller reads it after its dispatch group finishes.
    private final class PipeCapture: @unchecked Sendable {
        private(set) var data = Data()
        private(set) var truncated = false

        func read(from handle: FileHandle, limit: Int, keepTail: Bool = false) {
            var tail = CommandLogProcess.Buffer(limit: limit)
            do {
                while let bytes = try handle.read(upToCount: 16 * 1024), !bytes.isEmpty {
                    if keepTail { tail.append(bytes); continue }
                    let remaining = limit - data.count
                    data.append(contentsOf: bytes.prefix(remaining))
                    if bytes.count > remaining { truncated = true }
                }
            } catch {
                truncated = true
            }
            if keepTail {
                data = tail.bytes
                truncated = truncated || tail.truncated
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
        var stdoutOffset = 0
        var stderr = ""
        var truncated = false
        var status: Int32?
        var archiveError: String?
    }

    fileprivate struct Buffer {
        let limit: Int
        var bytes = Data()
        var truncated = false
        var discardedBytes = 0

        mutating func append(_ chunk: Data) {
            bytes.append(chunk)
            let excess = bytes.count - limit
            guard excess > 0 else { return }
            let boundary = bytes.index(bytes.startIndex, offsetBy: excess)
            // Drop complete old lines where possible. Keep a suffix for oversized lines.
            let search = bytes[boundary...].prefix(4096)
            let start = bytes[bytes.index(before: boundary)] == 10 ? boundary
                : search.firstIndex(of: 10).map { bytes.index(after: $0) } ?? boundary
            discardedBytes += bytes.distance(from: bytes.startIndex, to: start)
            bytes = Data(bytes[start...])
            truncated = true
        }
    }

    // The log API resumes inclusively. Drop only as many complete, identical records as were retained.
    private struct ReplayFilter {
        private var counts: [Data: Int] = [:]
        private var longestRecord = 0
        private var passingLine = false
        private(set) var pending = Data()

        init?(_ retainedOutput: String) {
            guard !retainedOutput.isEmpty else { return nil }
            for bytes in retainedOutput.utf8.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                var line = Data(bytes)
                line.append(10)
                counts[line, default: 0] += 1
                longestRecord = max(longestRecord, line.count)
            }
            guard !counts.isEmpty else { return nil }
        }

        mutating func filter(_ chunk: Data) -> Data {
            var output = Data()
            var start = chunk.startIndex
            while start < chunk.endIndex {
                if counts.isEmpty {
                    output.append(contentsOf: chunk[start...])
                    break
                }
                let newline = chunk[start...].firstIndex(of: 10)
                let end = newline.map { chunk.index(after: $0) } ?? chunk.endIndex
                let part = chunk[start..<end]
                if passingLine || pending.count + part.count > longestRecord {
                    output.append(pending)
                    pending.removeAll(keepingCapacity: true)
                    output.append(part)
                    passingLine = newline == nil
                } else {
                    pending.append(part)
                    if newline != nil {
                        if let count = counts[pending] {
                            counts[pending] = count == 1 ? nil : count - 1
                        } else {
                            output.append(pending)
                        }
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                start = end
            }
            return output
        }
    }

    private let process: Process
    private let ownedGroup: pid_t?
    private let completion = DispatchGroup()
    private let lock = NSLock()
    private var stdout = Buffer(limit: 512 * 1024)
    private var stdoutReplay: ReplayFilter?
    private let archiveOutput: (@Sendable (Data) throws -> Void)?
    private var archiveError: String?
    private var stderr = Buffer(limit: 64 * 1024)
    private var status: Int32?
    private var stopped = false
    private var revision = 0

    init(_ command: Command, recordsHistory: Bool = false, removingReplayOf retainedOutput: String = "",
         archiveOutput: (@Sendable (Data) throws -> Void)? = nil) throws {
        self.archiveOutput = archiveOutput
        let recording = recordsHistory ? CommandHistory.Recording(command.history) : nil
        stdoutReplay = ReplayFilter(retainedOutput)
        process = CommandRunner.makeProcess(command)
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() }
        catch {
            if let recording {
                let entry = recording.entry(.launchFailed, diagnosis: .launchFailed)
                Task { await recording.store.append(entry) }
            }
            throw error
        }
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
        completion.enter()
        readers.notify(queue: queue) {
            defer { self.completion.leave() }
            self.process.waitUntilExit()
            let entry = self.lock.withLock { () -> CommandHistory.Entry? in
                self.status = self.process.terminationStatus
                self.revision += 1
                guard let recording else { return nil }
                let result = CommandResult(status: self.process.terminationStatus, stdout: Data(), stderr: self.stderr.bytes,
                                           timedOut: false, truncated: self.stdout.truncated || self.stderr.truncated,
                                           exitedNormally: self.process.terminationReason == .exit)
                return self.stopped ? recording.entry(.cancelled, diagnosis: .cancelled, exitCode: result.exitCode)
                    : recording.entry(for: result)
            }
            if let recording, let entry { Task { await recording.store.append(entry) } }
        }
    }

    func snapshot(after previousRevision: Int) -> (Int, Snapshot)? {
        let state = lock.withLock {
            previousRevision == revision ? nil : (revision, stdout, stderr, status, archiveError)
        }
        guard let (revision, stdout, stderr, status, archiveError) = state else { return nil }
        return (revision, Snapshot(stdout: String(decoding: stdout.bytes, as: UTF8.self),
                                   stdoutOffset: stdout.discardedBytes,
                                   stderr: String(decoding: stderr.bytes, as: UTF8.self),
                                   truncated: stdout.truncated || stderr.truncated, status: status, archiveError: archiveError))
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

    /// Reuse the reader's background wait. Sending TERM alone doesn't free a process slot.
    func waitForExit() async {
        await withCheckedContinuation { continuation in
            completion.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }

    private func read(_ handle: FileHandle, isError: Bool) {
        while true {
            let chunk = handle.availableData
            lock.withLock {
                if chunk.isEmpty {
                    if !isError, let remainder = stdoutReplay?.pending, !remainder.isEmpty {
                        appendLogOutput(remainder)
                        revision += 1
                    }
                } else {
                    if isError { stderr.append(chunk) }
                    else {
                        let filtered = stdoutReplay?.filter(chunk) ?? chunk
                        appendLogOutput(filtered)
                    }
                    revision += 1
                }
            }
            if chunk.isEmpty { return }
        }
    }

    private func appendLogOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        stdout.append(data)
        if archiveError == nil {
            do { try archiveOutput?(data) }
            catch { archiveError = error.localizedDescription }
        }
    }
}

enum Shell {
    static func pipeJSON(_ data: Data, to command: String) -> String {
        "printf '%s\\n' " + quote(String(decoding: data, as: UTF8.self)) + " | " + command
    }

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
