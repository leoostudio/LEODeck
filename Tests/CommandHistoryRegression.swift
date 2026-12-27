import Foundation

enum CommandHistoryRegression {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(in root: URL) async throws {
        let directory = root.appendingPathComponent("command-history", isDirectory: true)
        let store = CommandHistoryStore(directory: directory)
        let metadata = CommandHistory.Metadata.kubectl(
            ["logs", "checkout", "--token", "credential-flag", "--kubeconfig=/private/config"],
            context: "prod-west", scope: .namespace("payments"))
        try require(metadata.summary == "kubectl logs checkout", "History must omit flags and their values")
        let ranged = CommandHistory.Metadata.kubectl(["get", "--raw", "/apis?token=credential-url"],
            context: "https://user:password@example.com", scope: .allNamespaces)
        try require(ranged.summary == "kubectl get --raw …" && ranged.context == "…",
                    "History must omit raw URLs and invalid Context names")

        func shell(_ code: String) -> Command {
            Command(executable: "/bin/sh", arguments: ["-c", code], environment: ["TOKEN": "credential-env"],
                    history: metadata)
        }

        try await CommandHistory.$testStore.withValue(store) {
            let success = try await CommandRunner.run(shell("printf 'credential-output'"))
            try require(success.succeeded, "The recorder must preserve the command result")
            let denied = try await CommandHistory.$source.withValue(.menuBar) {
                try await CommandRunner.runInMemory(shell("printf 'Forbidden credential-error' >&2; exit 3"),
                                                    input: Data("credential-input".utf8))
            }
            try require(denied.status == 3, "The recorder must preserve ordinary exit codes")
            let timeout = try await CommandRunner.runInMemory(shell("exec /bin/sleep 4"), timeout: 0.2)
            try require(timeout.timedOut, "A started command must time out")

            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await CommandRunner.runInMemory(shell("exit 0"))
            }
            do {
                _ = try await cancelled.value
                throw Failure(message: "A cancelled command returned")
            } catch is CancellationError {}

            let missing = Command(executable: directory.appendingPathComponent("missing-binary").path,
                                  arguments: [], environment: [:], history: metadata)
            let launch = try? await CommandRunner.runInMemory(missing)
            try require(launch == nil, "A missing executable must throw")

            _ = try await CommandHistory.$source.withValue(.backgroundRefresh) {
                try await CommandRunner.runInMemory(shell("exit 0"))
            }
        }

        let reopened = CommandHistoryStore(directory: directory)
        let entries = try await reopened.entries()
        try require(entries.count == 6, "Each command should be persisted exactly once")
        try require(entries.first?.source == .backgroundRefresh && entries.last?.source == .inspector,
                    "Capture source separately and sort by start time")
        try require(Set(entries.map(\.status)) == Set(CommandHistory.Status.allCases), "Persist every outcome")
        let overview = CommandHistory.Filter(range: .sixHours, context: "prod-west", includeBackground: false)
        let filtered = entries.filter { overview.contains($0, ending: .now) }
        try require(filtered.count == 5 && filtered.count(where: { $0.status.isError }) == 3,
                    "The overview filter excludes background refresh and counts cancellation only in the total")
        try require(!entries.contains { CommandHistory.Filter(context: "other").contains($0, ending: .now) },
                    "A command filter must keep histories for different Contexts separate")
        let tool = CommandHistory.Filter(tool: .kubectl, status: .failed)
        try require(entries.count { tool.contains($0, ending: .now) } == 1 &&
                    !entries.contains { CommandHistory.Filter(tool: .helm).contains($0, ending: .now) },
                    "Tool and failure filters intersect inside the selected time range")
        let denied = entries.first { $0.status == .failed }
        try require(denied?.exitCode == 3 && denied?.diagnosis == .permission && denied?.source == .menuBar,
                    "Permission failures must retain their safe diagnosis and exit code")
        try require(denied?.metadata.scope == .namespace("payments") && denied?.metadata.context == "prod-west",
                    "Keep the invocation's Context and namespace")
        try require(entries.first { $0.status == .timeout }?.exitCode == nil &&
                    entries.first { $0.status == .launchFailed }?.exitCode == nil,
                    "A signal and a launch failure must not be shown as numeric exit codes")
        let database = directory.appendingPathComponent("Command History/history.sqlite")
        let recordedBytes = try Data(contentsOf: database)
        try require(!String(decoding: recordedBytes, as: UTF8.self).contains("credential-"),
                    "Never persist arguments outside the summary, environment, stdin, stdout, or raw stderr")

        try verifyBuckets(metadata)
        let expired = try await reopened.entries(now: .now.addingTimeInterval(CommandHistoryStore.retention + 1))
        try require(expired.isEmpty, "Apply retention to data already on disk")
        print("PASS command history persistence, privacy, outcomes, source, P95, and linked time buckets")
    }

    private static func verifyBuckets(_ metadata: CommandHistory.Metadata) throws {
        let now = Date.now
        func entry(at offset: TimeInterval, duration: TimeInterval, status: CommandHistory.Status = .success)
            -> CommandHistory.Entry {
            .init(id: UUID(), startedAt: now.addingTimeInterval(offset), duration: duration, metadata: metadata,
                  source: .inspector, status: status, exitCode: 0, diagnosis: .success)
        }
        let samples = (1...20).map { entry(at: -120, duration: Double($0)) }
        let boundary = entry(at: -3600, duration: 1, status: .failed)
        let timeout = entry(at: -1, duration: 60, status: .timeout)
        let last = entry(at: 0, duration: 90, status: .cancelled)
        let older = entry(at: -21_601, duration: 1)
        let buckets = CommandHistory.buckets(samples + [boundary, timeout, last, older], range: .sixHours, ending: now)
        try require(buckets.last?.p95 == 19 && buckets.dropLast().allSatisfy { $0.p95 == nil },
                    "Use the 95th percentile of successful commands and leave gaps without enough samples")
        try require(CommandHistory.p95(Array(1...19).map(Double.init)) == nil, "Use a 20-sample threshold")
        try require(buckets.last?.count == 23 && buckets.reduce(0, { $0 + $1.count }) == 23,
                    "Count all in-range statuses in the same bucket used by the records table")
        try require(buckets.last?.contains(boundary.startedAt) == true && buckets[4].contains(boundary.startedAt) == false &&
                    buckets.last?.contains(last.startedAt) == true, "Boundary selections must match the chart")

        let shortRanges: [(range: CommandHistory.Range, duration: TimeInterval, bucketDuration: TimeInterval)] = [
            (.fifteenMinutes, 15 * 60, 3 * 60),
            (.halfHour, 30 * 60, 5 * 60)
        ]
        for (range, duration, bucketDuration) in shortRanges {
            let start = entry(at: -duration, duration: 1)
            let beforeStart = entry(at: -duration - 1, duration: 1)
            let buckets = CommandHistory.buckets([beforeStart, start, last], range: range, ending: now)
            try require(buckets.first?.contains(start.startedAt) == true &&
                        buckets.last?.contains(last.startedAt) == true &&
                        buckets.reduce(0, { $0 + $1.count }) == 2,
                        "Short ranges must include both endpoints and exclude older entries")
            try require(buckets.allSatisfy { $0.interval.duration == bucketDuration },
                        "Short ranges must use the correct minute intervals")
        }
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }
}
