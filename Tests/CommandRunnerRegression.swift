import Darwin
import Foundation

enum CommandRunnerRegression {
    private enum Capture: CaseIterable {
        case files, memory

        func run(_ command: Command, timeout: TimeInterval) async throws -> CommandResult {
            switch self {
            case .files: try await CommandRunner.run(command, timeout: timeout)
            case .memory: try await CommandRunner.runInMemory(command, timeout: timeout)
            }
        }
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(in root: URL) async throws {
        let directory = root.appendingPathComponent("command-runner-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        for capture in Capture.allCases {
            try await verifySuccess(capture)
            try await verifyCancellationBeforeLaunch(capture, directory: directory)
            try await verifyCancellationAfterLaunch(capture, directory: directory)
            try await verifyTimeout(capture, directory: directory)
        }
        try await verifySuccessWithOpenDescendantPipe()
        try await verifyLogSnapshotTail()
        try await verifyInterruptedWrites()
        try await verifyCancellationWithOpenDescendantPipe(directory: directory)
        try await verifyWatchCancellationWithOpenDescendantPipe(directory: directory)
        try await verifyWatchEmitsWhileProcessRuns(directory: directory)
        print("PASS command exit status, cancellation before and after launch, process cleanup, descendant pipes and timeouts")
    }

    private static func verifySuccess(_ capture: Capture) async throws {
        let command = shell(#"printf 'out'; printf 'err' >&2; exit 7"#)
        let result = try await capture.run(command, timeout: 4)
        try require(result.status == 7 && !result.succeeded && !result.timedOut && !result.truncated
                    && result.stdout == Data("out".utf8) && result.stderr == Data("err".utf8),
                    "\(capture) should preserve the ordinary exit status and both streams")
    }

    private static func verifyLogSnapshotTail() async throws {
        let command = shell(#"""
            /usr/bin/awk 'BEGIN {print "oldest"; for (i=0; i<60000; i++) print "sample line"; print "newest"}'
            """#)
        let snapshot = try await CommandRunner.logSnapshot(command)
        let lines = String(decoding: snapshot.stdout, as: UTF8.self)
        try require(snapshot.succeeded && snapshot.truncated && snapshot.stdout.count <= 512 * 1024
                    && lines.hasPrefix("sample line\n") && lines.hasSuffix("newest\n"),
                    "finite log reads retain a bounded tail of complete lines")
        let ordinary = try await CommandRunner.runInMemory(command, outputLimit: 512 * 1024)
        try require(ordinary.truncated && ordinary.stdout.starts(with: Data("oldest\n".utf8)),
                    "ordinary memory capture still keeps the beginning of its output")
        let exact = try await CommandRunner.logSnapshot(shell(#"""
            /usr/bin/awk 'BEGIN {print "discard"; for (i=0; i<65536; i++) print "1234567"}'
            """#))
        try require(exact.truncated && exact.stdout.count == 512 * 1024 && exact.stdout.starts(with: "1234567\n".utf8),
                    "a complete log line starting exactly at the tail boundary must not be dropped")
    }

    private static func verifyInterruptedWrites() async throws {
        let disconnected = shell("echo 'error: connection reset by peer' >&2; exit 1")
        for command in [disconnected, shell("exit 1"), shell("kill -KILL $$"),
                        shell("echo 'Error from server (ServerTimeout): request expired' >&2; exit 1")] {
            do {
                try await WorkloadMaintenance.runWrite(command, input: Data())
                throw Failure(message: "a lost write reply must not signal success")
            } catch is WorkloadMaintenance.WriteUnverified {}
        }
        let rejected = shell("echo 'Error from server (Invalid): admission webhook denied due to i/o timeout' >&2; exit 1")
        for (command, dryRun) in [(rejected, false), (disconnected, true)] {
            do {
                try await WorkloadMaintenance.runWrite(command, input: Data(), dryRun: dryRun)
                throw Failure(message: "an explicit rejection or failed dry run must report failure")
            } catch is DesktopReadError {}
        }
        print("PASS interrupted writes remain unverified while explicit rejections and dry runs fail")
    }

    private static func verifyCancellationBeforeLaunch(_ capture: Capture, directory: URL) async throws {
        let marker = directory.appendingPathComponent("pre-cancel-\(capture)")
        let command = shell(#"printf 'launched' > "$1""#, marker.path)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await capture.run(command, timeout: 8)
        }
        try await verifyCancelled(task)
        try require(!FileManager.default.fileExists(atPath: marker.path), "a pre-cancelled \(capture) command should never launch")
    }

    private static func verifyCancellationAfterLaunch(_ capture: Capture, directory: URL) async throws {
        let marker = directory.appendingPathComponent("running-\(capture)")
        let command = shell(#"""
            trap '' TERM
            printf '%s\n' "$$" > "$1"
            exec /bin/sleep 8
            """#, marker.path)
        let task = Task { try await capture.run(command, timeout: 8) }
        defer { task.cancel() }
        let pid = try await readyPID(in: marker)
        let started = ContinuousClock.now
        task.cancel()
        try await verifyCancelled(task)
        try require(started.duration(to: .now) < .seconds(4), "cancelling \(capture) should stop the process promptly")
        try require(kill(pid, 0) == -1 && errno == ESRCH, "cancelling \(capture) should reap the process")
    }

    private static func verifyTimeout(_ capture: Capture, directory: URL) async throws {
        let marker = directory.appendingPathComponent("timeout-\(capture)")
        let command = shell(#"""
            trap 'exit 0' TERM
            printf '%s\n' "$$" > "$1"
            while :; do /bin/sleep 0.05; done
            """#, marker.path)
        let result = try await capture.run(command, timeout: 1)
        try require(FileManager.default.fileExists(atPath: marker.path) && result.status == 0 && result.timedOut && !result.succeeded,
                    "a \(capture) command that exits zero in response to the deadline should still time out")
    }

    private static func verifyCancellationWithOpenDescendantPipe(directory: URL) async throws {
        let leader = directory.appendingPathComponent("leader")
        let descendant = directory.appendingPathComponent("descendant")
        let command = shell(#"""
            /bin/sh -c 'trap "" TERM; printf "%s\n" "$$" > "$1"; exec /bin/sleep 8' descendant "$2" &
            while [ ! -s "$2" ]; do /bin/sleep 0.01; done
            printf '%s\n' "$$" > "$1"
            exit 0
            """#, leader.path, descendant.path)
        let task = Task { try await Capture.memory.run(command, timeout: 8) }
        defer { task.cancel() }
        let leaderPID = try await readyPID(in: leader)
        let childPID = try await readyPID(in: descendant)
        try await waitUntil("group leader exits while its child holds the pipe open") {
            kill(leaderPID, 0) == -1 && errno == ESRCH
        }
        try require(kill(childPID, 0) == 0, "the fixture should have a live descendant after its leader exits")
        task.cancel()
        try await verifyCancelled(task)
        try await waitUntil("cancelled descendant exits") { hasExited(childPID) }
    }

    private static func verifySuccessWithOpenDescendantPipe() async throws {
        let command = shell("/bin/sleep 8 & printf 'submitted'; exit 0")
        let result = try await Capture.memory.run(command, timeout: 4)
        try require(result.succeeded && result.stdout == Data("submitted".utf8),
                    "closing an inherited pipe should preserve the successful command result")
    }

    private static func verifyWatchCancellationWithOpenDescendantPipe(directory: URL) async throws {
        let fixture = directory.appendingPathComponent("watch-fixture")
        let leader = directory.appendingPathComponent("watch-leader")
        let descendant = directory.appendingPathComponent("watch-descendant")
        let script = #"""
        #!/bin/sh
        /bin/sh -c 'trap "" TERM; printf "%s\n" "$$" > "$1"; exec /bin/sleep 8' descendant "$WATCH_DESCENDANT" &
        while [ ! -s "$WATCH_DESCENDANT" ]; do /bin/sleep 0.01; done
        printf '%s\n' "$$" > "$WATCH_LEADER"
        exit 0
        """# + "\n"
        try Data(script.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let context = KubernetesContext(name: "watch-fixture", context: .init(cluster: "fixture", user: "fixture"))
        let connection = KubernetesConnection(context: context, executable: fixture.path,
            environment: ["WATCH_LEADER": leader.path, "WATCH_DESCENDANT": descendant.path])
        let source = DesktopWatchSource(.init(connection: connection, namespace: .named("fixture"),
                                               kind: .pods, selector: "", owner: nil))!
        let subscription = try source.subscribe(version: "1")
        defer { subscription.stop() }
        let leaderPID = try await readyPID(in: leader)
        let childPID = try await readyPID(in: descendant)
        try await waitUntil("Watch group leader exits") { kill(leaderPID, 0) == -1 && errno == ESRCH }
        try require(!hasExited(childPID), "Watch fixture leaves a descendant holding both pipes")
        subscription.stop()
        try await waitUntil("stopping Watch terminates its remaining process group") { hasExited(childPID) }
        var iterator = subscription.events.makeAsyncIterator()
        let firstEvent = try await iterator.next()
        try require(firstEvent == nil, "stopping Watch closes the event stream")
        print("PASS Watch cancellation terminates descendant processes after group leader exit")
    }

    private static func verifyWatchEmitsWhileProcessRuns(directory: URL) async throws {
        let fixture = directory.appendingPathComponent("watch-streaming")
        let script = #"""
        #!/bin/sh
        printf '%s\n' '{"type":"BOOKMARK","object":{"metadata":{"resourceVersion":"42"}}}'
        exec /bin/sleep 8
        """# + "\n"
        try Data(script.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let context = KubernetesContext(name: "watch-streaming", context: .init(cluster: "fixture", user: "fixture"))
        let connection = KubernetesConnection(context: context, executable: fixture.path, environment: [:])
        let source = DesktopWatchSource(.init(connection: connection, namespace: .named("fixture"),
                                               kind: .pods, selector: "", owner: nil))!
        let subscription = try source.subscribe(version: "41", deadline: .seconds(3))
        defer { subscription.stop() }
        var events = subscription.events.makeAsyncIterator()
        guard let event = try await events.next() else { throw Failure(message: "Watch closed before delivering a small event") }
        try require(event.version == "42", "Watch must deliver a single line before stdout closes")
        print("PASS Watch delivers individual events before the subprocess exits")
    }

    private static func hasExited(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == -1 && errno == ESRCH { return true }
        // An orphan can briefly be a zombie until the system reaps it.
        var info = proc_bsdinfo()
        let size = withUnsafeMutableBytes(of: &info) { bytes in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, bytes.baseAddress, Int32(bytes.count))
        }
        return size == MemoryLayout<proc_bsdinfo>.size && info.pbi_status == SZOMB
    }

    private static func shell(_ script: String, _ arguments: String...) -> Command {
        Command(executable: "/bin/sh", arguments: ["-c", script, "command-runner-regression"] + arguments, environment: [:])
    }

    private static func readyPID(in marker: URL) async throws -> pid_t {
        func read() -> pid_t? {
            guard let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text.trimmed), pid > 1 else { return nil }
            return pid
        }
        try await waitUntil("fixture writes \(marker.lastPathComponent)") { read() != nil }
        guard let pid = read() else { throw Failure(message: "Could not read fixture PID") }
        return pid
    }

    private static func waitUntil(_ detail: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(message: "Timed out waiting for \(detail)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func verifyCancelled(_ task: Task<CommandResult, Error>) async throws {
        do {
            _ = try await task.value
            throw Failure(message: "A cancelled command should throw CancellationError")
        } catch is CancellationError {
            return
        }
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }
}
