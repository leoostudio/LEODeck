import Combine
import Foundation

struct DesktopLogAnchor: Sendable {
    struct Line: Sendable {
        let bytes: Range<Int>
        let fingerprint: Int
    }

    let bufferID: UUID
    let lines: [Line]

    func ranges(in output: String, bufferID: UUID, offset: Int) -> [NSRange]? {
        guard self.bufferID == bufferID, !lines.isEmpty else { return nil }
        let bytes = output.utf8
        var ranges: [NSRange] = []
        for line in lines {
            let start = line.bytes.lowerBound - offset
            let end = line.bytes.upperBound - offset
            guard start >= 0, end <= bytes.count,
                  let lower = String.Index(bytes.index(bytes.startIndex, offsetBy: start), within: output),
                  let upper = String.Index(bytes.index(bytes.startIndex, offsetBy: end), within: output),
                  String(output[lower..<upper]).hashValue == line.fingerprint else { return nil }
            ranges.append(NSRange(lower..<upper, in: output))
        }
        return ranges
    }
}

@MainActor
final class DesktopLogSession: ObservableObject, Identifiable {
    enum Issue: CaseIterable {
        case connection, export, search, buffer
    }

    struct Citation {
        let id = UUID()
        let anchor: DesktopLogAnchor
    }

    let id = UUID()
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let containers: [String]
    private let isJobLog: Bool
    let groupOwners: [DesktopResourceReference]
    let groupWindowNumber: Int?
    private let collector: DesktopGroupLogCollector?
    private var snapshotBeforeLive: DesktopGroupLogCollector.Snapshot?
    @Published private(set) var groupSnapshot: DesktopGroupLogCollector.Snapshot?
    @Published private(set) var groupPod: String?
    @Published private(set) var groupRevision: String?
    @Published private(set) var groupLive = false
    @Published private(set) var groupAllContainers = false
    @Published private(set) var container: String
    @Published private(set) var previous: Bool
    @Published private(set) var range: PodLogRange
    @Published private(set) var output = ""
    @Published private(set) var state = PodLogConnectionState.waiting
    @Published private(set) var diagnostics: String?
    @Published private(set) var truncated = false
    @Published var search = "" { didSet { if oldValue != search { matchAnchor = nil } } }
    @Published var followTail = true
    @Published var wrap = true
    @Published var timestampMode = PodLogTimestampMode.hideKubernetes { didSet { if oldValue != timestampMode { matchAnchor = nil } } }
    @Published var matchingLinesOnly = false
    @Published var regularExpression = false { didSet { if oldValue != regularExpression { matchAnchor = nil } } }
    @Published var invertMatches = false { didSet { if oldValue != invertMatches { matchAnchor = nil } } }
    @Published private(set) var matchAnchor: Int?
    @Published var exportError: String?
    @Published private(set) var isInScope = true
    @Published private(set) var citation: Citation?
    var consoleOrigin: CGPoint?

    private var task: Task<Void, Never>?
    private var process: CommandLogProcess?
    private var generation = UUID()
    private(set) var outputID = UUID()
    private var outputOffset = 0
    private var displayBuffer = PodLogDisplayBuffer()

    init(connection: DesktopConnection, target: DesktopResourceReference, containers: [String],
         container: String?, previous: Bool, range: PodLogRange = .tail, isJobLog: Bool = false,
         groupOwners: [DesktopResourceReference] = [], groupWindowNumber: Int? = nil) {
        self.connection = connection
        self.target = target
        self.containers = containers
        self.isJobLog = isJobLog
        self.groupOwners = groupOwners
        self.groupWindowNumber = groupWindowNumber
        self.collector = groupOwners.isEmpty ? nil : DesktopGroupLogCollector(connection: connection, owners: groupOwners)
        self.container = container.flatMap { $0.isEmpty ? nil : $0 }
            ?? ((previous || containers.count == 1) ? containers.first ?? "" : "")
        self.previous = previous
        self.range = range
    }

    var isGroup: Bool { collector != nil }
    var groupTitle: String {
        Self.groupTitle(name: target.name, namespace: target.namespace, count: groupOwners.count)
    }

    static func groupTitle(name: String, namespace: String, count: Int) -> String {
        count > 1 ? studioText("全部组") + " · " + namespace + " (\(count))" : name
    }
    var groupRevisions: [String] {
        guard groupOwners.count == 1, let groupSnapshot else { return [] }
        return Set(groupSnapshot.revisions.values).sorted { $0.localizedStandardCompare($1) == .orderedDescending }
    }
    var containerTitle: String {
        if isGroup { return groupAllContainers ? studioText("全部常规容器") : studioText("默认容器") }
        return container.isEmpty ? studioText("所有容器") : container
    }

    struct LiveCapacityHint: Equatable {
        let used: Int
        let needed: Int
        let limit = DesktopGroupLogCollector.liveLimit
        var shortfall: Int { max(0, used + needed - limit) }

        var text: String {
            if shortfall == 0 {
                return studioText("已用 \(used)/\(limit) 路，本次需 \(needed) 路，额度已足够，可手动重试。")
            }
            return studioText("已用 \(used)/\(limit) 路，本次需 \(needed) 路，还需释放 \(shortfall) 路。")
        }
    }

    var pendingLiveStreams: Int? {
        guard isInScope, state != .scopeChanged, state != .stopped,
              let snapshot = groupSnapshot, snapshot.supportsLive, snapshot.total > 0 else { return nil }
        // A rejected start or expansion releases this group's entire reservation.
        // A partial retry keeps its healthy streams in the global usage count.
        if snapshot.liveCapacityExceeded { return snapshot.total }
        if snapshot.retryCapacityExceeded && !snapshot.failures.isEmpty { return snapshot.failures.count }
        return nil
    }

    func liveCapacityHint(used: Int) -> LiveCapacityHint? {
        pendingLiveStreams.map { LiveCapacityHint(used: used, needed: $0) }
    }

    var running: Bool { state.running }
    var presentationStatus: StudioStatus {
        if isGroup, state != .scopeChanged, state != .stopped, let snapshot = groupSnapshot {
            if let issue = snapshot.issue {
                let warning = snapshot.liveCapacityExceeded || snapshot.succeeded > 0
                    || issue == studioText("暂无关联 Pod") || !snapshot.supportsLive && groupLive
                return .init(title: issue, severity: warning ? .attention : .failure)
            }
            if !snapshot.failures.isEmpty {
                return .init(title: studioText("\(snapshot.failures.count.formatted()) 路日志读取失败"),
                             severity: snapshot.retryCapacityExceeded || snapshot.succeeded > 0 ? .attention : .failure)
            }
            if snapshot.waitingForSnapshot {
                return .init(title: studioText("快照排队中"), severity: .neutral)
            }
            if state == .finished { return .init(title: studioText("快照读取完毕"), severity: .healthy) }
        }
        return state.presentation
    }
    var status: String { presentationStatus.title }

    var searchPattern: Result<NSRegularExpression, Error>? {
        searchQuery.pattern
    }

    private var searchQuery: PodLogDisplayBuffer.Query {
        .init(term: search.trimmed, regex: regularExpression, inverted: invertMatches, matchesOnly: matchingLinesOnly)
    }

    var connectionIssue: StudioStatus? {
        if isGroup, state != .scopeChanged, state != .stopped, diagnostics != nil { return presentationStatus }
        return switch state {
        case .readFailed, .permissionDenied, .interrupted: presentationStatus
        case .previousUnavailable, .scopeChanged: .init(title: status, severity: .attention)
        default: nil
        }
    }

    func issue(_ kind: Issue) -> (status: StudioStatus, detail: String?)? {
        switch kind {
        case .connection:
            return connectionIssue.map { ($0, diagnostics) }
        case .export:
            return exportError.map { (.init(title: studioText("保存失败"), severity: .failure), $0) }
        case .search:
            guard case .failure(let error)? = searchPattern else { return nil }
            return (.init(title: studioText("无效的正则表达式"), severity: .attention), error.localizedDescription)
        case .buffer:
            guard truncated else { return nil }
            return (.init(title: studioText("较早输出已从缓冲区移除"), severity: .attention), nil)
        }
    }

    var issueUpdates: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            $state.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $diagnostics.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $truncated.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $exportError.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $search.combineLatest($regularExpression).dropFirst().map { _ in () }.eraseToAnyPublisher()
        ).eraseToAnyPublisher()
    }

    var scopeTitle: String {
        [connection.context.name, target.namespace, groupOwners.count > 1 ? studioText("全部组") : target.name, containerTitle]
            .joined(separator: " / ")
    }

    var displayedOutput: String {
        presentation.text
    }

    var presentation: PodLogDisplayBuffer.Presentation {
        displayBuffer.resolve(output, id: outputID, offset: outputOffset, mode: timestampMode, query: searchQuery)
    }

    func navigateMatch(backwards: Bool) {
        clearCitation()
        let current = presentation
        guard let index = current.index(for: matchAnchor) else { return }
        followTail = false
        let count = current.hits.count
        matchAnchor = current.hits[(index + (backwards ? count - 1 : 1)) % count].anchor
    }

    var hasClusterAlreadyExists: Bool {
        isInScope && isJobLog && DesktopBatchTroubleshooting.mentionsClusterAlreadyExists(output)
    }

    var citationRanges: [NSRange]? {
        citation?.anchor.ranges(in: output, bufferID: outputID, offset: outputOffset)
    }

    func reveal(_ anchor: DesktopLogAnchor) -> Bool {
        guard anchor.ranges(in: output, bufferID: outputID, offset: outputOffset) != nil else { return false }
        followTail = false
        consoleOrigin = nil
        citation = .init(anchor: anchor)
        return true
    }

    func clearCitation() {
        if citation != nil { citation = nil }
    }

    private var verifiedExit: PreviousExit?

    var aiSource: AILogSource {
        .init(output: output, bufferID: outputID, offset: outputOffset, truncated: truncated,
              sessionID: id, container: container, previous: previous, displayMode: timestampMode, exit: verifiedExit)
    }

    func aiEvidence(text: String, selectedLines: [Int]?) -> AILogEvidence? {
        guard !isGroup else { return nil }
        if let selectedLines {
            return AILogRequest(source: aiSource, portion: .selection, shown: text, matchingLines: selectedLines,
                                selection: (text, NSRange(text.startIndex..., in: text))).prepare()
        }
        guard text == output else { return nil }
        return AILogRequest(source: aiSource, portion: .original, shown: text, matchingLines: nil).prepare()
    }

    func prepareAIEvidence(_ request: AILogRequest) async -> AILogEvidence? {
        func valid() -> Bool {
            !isGroup && isInScope && request.source.sessionID == id && request.source.bufferID == outputID
                && request.source.container == container && request.source.previous == previous
        }
        guard valid(), !Task.isCancelled else { return nil }
        let worker = Task.detached(priority: .userInitiated) { request.prepare() }
        let evidence = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        return valid() && !Task.isCancelled ? evidence : nil
    }

    func change(container: String, previous: Bool, range: PodLogRange? = nil, matching exit: PreviousExit? = nil) {
        guard !isGroup else { return }
        guard exit != nil || self.container != container || self.previous != previous || (range != nil && self.range != range) else { return }
        self.container = previous && container.isEmpty ? containers.first ?? "" : container
        self.previous = previous
        if let range { self.range = range }
        start(matching: exit)
    }

    func change(range: PodLogRange) {
        guard self.range != range else { return }
        self.range = range
        start()
    }

    func start(keepingOutput: Bool = false, matching expectedExit: PreviousExit? = nil) {
        guard isInScope else { return }
        cancel()
        let identifier = UUID()
        generation = identifier
        if let collector {
            groupSnapshot = nil
            resetOutput()
            diagnostics = nil
            state = .connecting
            collector.start(session: self, range: range, allContainers: groupAllContainers, live: groupLive) { [weak self] snapshot in
                guard let self, self.generation == identifier, self.isInScope else { return }
                self.receiveGroup(snapshot)
            }
            return
        }
        let previous = self.previous
        let saved = keepingOutput && !previous ? output : ""
        let complete = saved.utf8.lastIndex(of: 10).map { String(decoding: saved.utf8[...$0], as: UTF8.self) } ?? ""
        let resumeTime = Self.lastTimestamp(in: complete)
        let existing = resumeTime == nil ? "" : complete
        if resumeTime == nil {
            resetOutput()
        }
        let startOffset = outputOffset
        diagnostics = nil
        state = previous ? .readingPrevious : .connecting
        let capturedConnection = connection
        let capturedTarget = target
        let selectedContainer = container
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
                // Keep ordinary logs usable when full Pod status is unavailable. Mark those excerpts unverified.
                var before: PreviousExit?
                if previous, let row = try? await DesktopResourceReader.row(capturedTarget, in: capturedConnection) {
                    before = PreviousExit(row, container: selectedContainer)
                }
                if let expectedExit, before != expectedExit {
                    throw DesktopReadError(studioText("无法确认原退出实例，请刷新 Pod 后重试。"))
                }
                guard !Task.isCancelled, self?.generation == identifier else { return }
                let stream = try CommandLogProcess(command, recordsHistory: previous, removingReplayOf: existing)
                self?.process = stream
                defer { stream.stop() }
                var revision = -1
                while !Task.isCancelled, self?.generation == identifier {
                    if let (next, snapshot) = stream.snapshot(after: revision) {
                        revision = next
                        // A page action names a specific exit. Keep partial output private until
                        // the read completes and the Pod still reports that exact exit.
                        if expectedExit != nil, snapshot.status == nil {
                            try await Task.sleep(for: .milliseconds(160))
                            continue
                        }
                        if snapshot.status == 0, let before,
                           let row = try? await DesktopResourceReader.row(capturedTarget, in: capturedConnection),
                           PreviousExit(row, container: selectedContainer) == before {
                            guard !Task.isCancelled, self?.generation == identifier else { return }
                            self?.verifiedExit = before
                        }
                        guard !Task.isCancelled, self?.generation == identifier else { return }
                        if let expectedExit, snapshot.status == 0, self?.verifiedExit != expectedExit {
                            throw DesktopReadError(studioText("无法确认原退出实例，请刷新 Pod 后重试。"))
                        }
                        self?.receive(snapshot, previousOutput: existing, startOffset: startOffset)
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
            clearCitation()
            cancel()
            state = .scopeChanged
        }
    }

    private func cancel() {
        generation = UUID()
        snapshotBeforeLive = nil
        collector?.stop()
        task?.cancel()
        task = nil
        process?.stop()
        process = nil
    }

    private func resetOutput() {
        verifiedExit = nil
        clearCitation()
        matchAnchor = nil
        outputID = UUID()
        consoleOrigin = nil
        outputOffset = 0
        output = ""
        truncated = false
    }

    func setGroupAllContainers(_ enabled: Bool) {
        guard isGroup, isInScope, groupAllContainers != enabled else { return }
        groupAllContainers = enabled
        start()
    }

    func setGroupLive(_ enabled: Bool) {
        guard isGroup, isInScope, groupLive != enabled else { return }
        let prior = enabled && state == .finished && groupSnapshot?.failures.isEmpty == true ? groupSnapshot : nil
        groupLive = enabled
        start()
        snapshotBeforeLive = prior
    }

    func selectGroupPod(_ name: String?) {
        guard isGroup, name == nil || groupSnapshot?.podNames.contains(where: { $0 == name }) == true else { return }
        groupPod = name
        groupRevision = nil
        refreshGroupFilter()
    }

    func selectGroupRevision(_ revision: String?) {
        guard isGroup, revision == nil || groupRevisions.contains(where: { $0 == revision }) else { return }
        groupPod = nil
        groupRevision = revision
        refreshGroupFilter()
    }

    private func refreshGroupFilter() {
        resetOutput()
        guard let snapshot = groupSnapshot else { return }
        truncated = snapshot.truncated
        output = snapshot.output(pod: groupPod, revision: groupRevision)
    }

    func retryFailed() {
        guard isGroup, isInScope, let snapshot = groupSnapshot, snapshot.issue == nil,
              !snapshot.failures.isEmpty, (!running || groupLive), state != .stopped, state != .scopeChanged else { return }
        if !groupLive { state = .connecting }
        collector?.retryFailed()
    }

    private func receiveGroup(_ update: DesktopGroupLogCollector.Snapshot) {
        var snapshot = update
        // Keep a complete snapshot if the live request was refused. Never restore
        // old output over a changed set of Pod identities or a later live update.
        if update.liveCapacityExceeded, var prior = snapshotBeforeLive, prior.succeeded > 0,
           prior.pods == update.pods, prior.revisions == update.revisions, prior.total == update.total {
            groupLive = false
            prior.liveCapacityExceeded = true
            prior.issue = studioText("仍显示上次快照")
            snapshot = prior
        }
        snapshotBeforeLive = nil
        groupSnapshot = snapshot
        let merged = snapshot.output(pod: groupPod, revision: groupRevision)
        if output != merged { output = merged }
        if truncated != snapshot.truncated { truncated = snapshot.truncated }
        let problems = [snapshot.issue].compactMap { $0 } + snapshot.failures
        let detail = problems.isEmpty ? nil : problems.joined(separator: "\n")
        if diagnostics != detail { diagnostics = detail }
        let next: PodLogConnectionState = snapshot.running
            ? (groupLive && snapshot.succeeded > 0 ? .following : .connecting)
            : (snapshot.succeeded == 0 && detail != nil ? .readFailed : .finished)
        if state != next { state = next }
    }

    private func receive(_ snapshot: CommandLogProcess.Snapshot, previousOutput: String, startOffset: Int) {
        if !snapshot.stdout.isEmpty {
            var data = snapshot.stdoutOffset == 0 ? previousOutput + snapshot.stdout : snapshot.stdout
            var offset = startOffset
            if snapshot.stdoutOffset > 0 { offset += previousOutput.utf8.count + snapshot.stdoutOffset }
            if data.utf8.count > 512 * 1024 {
                let bytes = data.utf8.suffix(512 * 1024)
                let boundary = bytes.prefix(4096).firstIndex(of: 10).map { bytes.index(after: $0) } ?? bytes.startIndex
                offset += data.utf8.distance(from: data.utf8.startIndex, to: boundary)
                data = String(decoding: bytes[boundary...], as: UTF8.self)
                if !truncated { truncated = true }
            }
            if outputOffset != offset || output.utf8.count != data.utf8.count || !output.utf8.elementsEqual(data.utf8) {
                outputOffset = offset
                output = data
            }
            if case .connecting = state { state = .following }
        }
        if !truncated && snapshot.truncated { truncated = true }
        let diagnostic = snapshot.stderr.trimmed
        if !diagnostic.isEmpty && diagnostics != diagnostic { diagnostics = diagnostic }
        if let exitStatus = snapshot.status {
            process = nil
            state = .completion(exitStatus: exitStatus, previous: previous, hasOutput: !output.isEmpty, diagnostics: diagnostic)
        }
    }

    private static func lastTimestamp(in text: String) -> String? {
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).reversed() {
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
