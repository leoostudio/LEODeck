import Combine
import Foundation

@MainActor
final class DesktopLogSession: ObservableObject, Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let containers: [String]
    @Published private(set) var container: String
    @Published private(set) var previous: Bool
    @Published private(set) var range: PodLogRange
    @Published private(set) var output = ""
    @Published private var state = PodLogConnectionState.waiting
    @Published private(set) var diagnostics: String?
    @Published private(set) var truncated = false
    @Published var search = ""
    @Published var followTail = true
    @Published var wrap = false
    @Published var showTimestamps = true
    @Published var matchingLinesOnly = false
    @Published var regularExpression = false
    @Published var invertMatches = false
    @Published private(set) var isInScope = true

    private var task: Task<Void, Never>?
    private var process: CommandLogProcess?
    private var generation = UUID()

    init(connection: DesktopConnection, target: DesktopResourceReference, containers: [String],
         container: String?, previous: Bool, range: PodLogRange = .tail) {
        self.connection = connection
        self.target = target
        self.containers = containers
        self.container = container.flatMap { $0.isEmpty ? nil : $0 }
            ?? ((previous || containers.count == 1) ? containers.first ?? "" : "")
        self.previous = previous
        self.range = range
    }

    var running: Bool { state.running }
    var presentationStatus: StudioStatus { state.presentation }
    var status: String { presentationStatus.title }

    var scopeTitle: String {
        [connection.context.name, target.namespace, target.name, container.isEmpty ? studioText("所有容器") : container]
            .joined(separator: " / ")
    }

    var displayedOutput: String {
        guard !showTimestamps else { return output }
        return output.replacingOccurrences(
            of: #"(?m)^((?:\[[^\r\n]+?\] )?)\d{4}-\d{2}-\d{2}T\S+ "#,
            with: "$1", options: .regularExpression
        )
    }

    func change(container: String, previous: Bool, range: PodLogRange? = nil) {
        guard self.container != container || self.previous != previous || (range != nil && self.range != range) else { return }
        self.container = previous && container.isEmpty ? containers.first ?? "" : container
        self.previous = previous
        if let range { self.range = range }
        start()
    }

    func change(range: PodLogRange) {
        guard self.range != range else { return }
        self.range = range
        start()
    }

    func start(keepingOutput: Bool = false) {
        guard isInScope else { return }
        cancel()
        let identifier = UUID()
        generation = identifier
        let previous = self.previous
        let saved = keepingOutput ? output : ""
        let resumeTime = keepingOutput && !previous ? Self.lastTimestamp(in: saved) : nil
        let existing = resumeTime == nil ? "" : saved
        if !keepingOutput || previous { output = ""; truncated = false }
        diagnostics = nil
        state = previous ? .readingPrevious : .connecting
        let capturedConnection = connection
        let capturedTarget = target
        let scope = DesktopNamespace.named(target.namespace).listArguments
        var arguments = ["logs", "pod/" + target.name, "--timestamps=true"]
        arguments.append(resumeTime.map { "--since-time=" + $0 } ?? range.argument)
        if container.isEmpty {
            arguments += ["--all-containers=true", "--prefix=true"]
            if !previous { arguments += ["--max-log-requests=\(max(5, containers.count))", "--ignore-errors=true"] }
        } else { arguments += ["--container", container] }
        arguments += previous ? ["--previous=true"] : ["--follow=true"]
        let command = connection.command(arguments, namespace: scope, requestTimeout: previous ? "12s" : "0")
        task = Task { [weak self] in
            do {
                if let uid = capturedTarget.uid, !uid.isEmpty {
                    let current = try await DesktopResourceReader.text(
                        ["get", "pod/" + capturedTarget.name, "-o", "jsonpath={.metadata.uid}"],
                        in: capturedConnection, namespace: scope
                    )
                    guard current == uid else { throw DesktopReadError(studioText("该 Pod 已被替换。请从资源表重新打开日志。")) }
                }
                guard !Task.isCancelled, self?.generation == identifier else { return }
                let stream = try CommandLogProcess(command, recordsHistory: previous)
                self?.process = stream
                defer { stream.stop() }
                var revision = -1
                while !Task.isCancelled, self?.generation == identifier {
                    if let (next, snapshot) = stream.snapshot(after: revision) {
                        revision = next
                        self?.receive(snapshot, previousOutput: existing)
                        if snapshot.status != nil { return }
                    }
                    try await Task.sleep(for: .milliseconds(160))
                }
            } catch {
                guard !Task.isCancelled, let self, self.generation == identifier else { return }
                self.state = .readFailed
                self.diagnostics = error.localizedDescription
            }
        }
    }

    func stop() {
        cancel()
        state = .stopped
    }

    func setInScope(_ value: Bool) {
        guard isInScope != value else { return }
        isInScope = value
        if !value {
            cancel()
            state = .scopeChanged
        }
    }

    private func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        process?.stop()
        process = nil
    }

    private func receive(_ snapshot: CommandLogProcess.Snapshot, previousOutput: String) {
        if !snapshot.stdout.isEmpty {
            let data = previousOutput + snapshot.stdout
            if data.utf8.count > 512 * 1024 {
                let bytes = data.utf8.suffix(512 * 1024)
                let boundary = bytes.prefix(4096).firstIndex(of: 10).map { bytes.index(after: $0) } ?? bytes.startIndex
                output = String(decoding: bytes[boundary...], as: UTF8.self)
                truncated = true
            } else {
                output = data
            }
            if case .connecting = state { state = .following }
        }
        truncated = truncated || snapshot.truncated
        let diagnostic = snapshot.stderr.trimmed
        if !diagnostic.isEmpty { diagnostics = diagnostic }
        if let exitStatus = snapshot.status {
            process = nil
            state = .completion(exitStatus: exitStatus, previous: previous, hasOutput: !output.isEmpty, diagnostics: diagnostic)
        }
    }

    private static func lastTimestamp(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let prefixEnd = line.first == "[" ? line.firstIndex(of: "]").map { line.index(after: $0) } : nil
            let timestamp = line[(prefixEnd ?? line.startIndex)...].split(separator: " ", maxSplits: 1).first
            if let timestamp, timestamp.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#,
                                               options: .regularExpression) != nil {
                return String(timestamp)
            }
        }
        return nil
    }
}
