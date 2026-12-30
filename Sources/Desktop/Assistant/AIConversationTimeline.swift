import Foundation

/// Per-session observations, recorded with a monotonic clock. No prompt, output,
/// endpoint, raw error, model name, evidence content or credential enters this store.
struct AIConversationTimeline: Sendable {
    enum Phase: Int, CaseIterable, Sendable {
        case checking, preparing, waiting, receiving, validating
    }

    enum Outcome: String, Sendable {
        case success, local, stopped, blocked, failed
    }

    enum ReviewReason: Sendable {
        case containerChanged, resourceChanged, stale, related, authorizationChanged
    }

    enum Channel: String, CaseIterable, Sendable {
        case codex, claude, otherAgent, api, local

        init(_ configuration: AIProviderConfiguration) {
            switch configuration {
            case .cli: self = .local
            case .api: self = .api
            case .agentCLI(let agent):
                switch agent.tool {
                case .codex: self = .codex
                case .claude: self = .claude
                default: self = .otherAgent
                }
            }
        }
    }

    /// Closed categories only, never serialize or display error descriptions.
    enum Issue: String, Sendable {
        case timeout, authorization, connection, limited, validation, interrupted, configuration, other

        init(_ error: AIModelError) {
            switch error {
            case .timedOut, .cliTimedOut, .agentTimeout: self = .timeout
            case .forbidden, .authentication, .keychain, .missingKey, .invalidKey, .agentAccess,
                 .agentCLILogin, .codex(.serviceAuth), .codex(.rejected): self = .authorization
            case .connectionFailed, .serverUnavailable, .agentTLS, .codex(.dns), .codex(.proxy): self = .connection
            case .rateLimited, .quota: self = .limited
            case .invalidResponse, .invalidDiagnosis, .unexpectedToolCall, .agentOutput, .agentProtocolError,
                 .agentToolUse, .responseFiltered, .cliInvalidOutput: self = .validation
            case .incompleteResponse, .agentInterrupted: self = .interrupted
            case .invalidEndpoint, .invalidModel, .agentCLIChanged, .codex, .agentCLIUntrusted,
                 .agentCLIUnsupported, .requestTooLarge: self = .configuration
            default: self = .other
            }
        }
    }

    typealias Instant = ContinuousClock.Instant

    struct Step: Sendable {
        let phase: Phase
        let at: Instant
    }

    /// A child span for an application-initiated read. No command line,
    /// resource identifier, custom type, output or error text is retained.
    struct ToolRead: Sendable {
        enum Result: Sendable { case verified, changed, failed, stopped }
        let kind: DesktopResourceKind?
        let related: Bool
        let phase: Phase
        let at: Instant
        fileprivate(set) var ended: Instant?
        fileprivate(set) var result: Result?
    }

    struct Attempt: Identifiable, Sendable {
        let id: UUID
        let turnID: UUID
        let sequence: Int
        let question: Int
        // Older views use "turn" for the displayed question counter.
        var turn: Int { question }
        fileprivate(set) var answer: Int?
        let number: Int
        let channel: Channel
        let historical: Bool
        let version: Int
        let capturedAt: Date
        fileprivate(set) var bytes: Int
        fileprivate(set) var evidence: Int
        let checksEvidence: Bool
        fileprivate(set) var full: [Int]
        fileprivate(set) var summarized: [Int]
        fileprivate(set) var excluded: [Int]
        let date: Date
        fileprivate(set) var steps: [Step]
        fileprivate(set) var reads: [ToolRead] = []
        fileprivate(set) var ended: Instant?
        fileprivate(set) var outcome: Outcome?
        fileprivate(set) var issue: Issue?
        fileprivate(set) var reviewReason: ReviewReason?
        fileprivate(set) var investigation: AIInvestigationTrace?
        fileprivate(set) var discarded = false

        var duration: TimeInterval { elapsed(at: .now) }
        var phase: Phase { steps[steps.count - 1].phase }
        var wasCalled: Bool { phase.rawValue >= Phase.waiting.rawValue }
        var problematic: Bool { outcome == .stopped || outcome == .blocked || outcome == .failed || discarded }
        var modified: Bool { !summarized.isEmpty || !excluded.isEmpty }

        func elapsed(at now: Instant) -> TimeInterval {
            Self.interval(steps[0].at, ended ?? now)
        }

        func seconds(_ phase: Phase, at now: Instant = .now) -> TimeInterval? {
            guard let index = steps.firstIndex(where: { $0.phase == phase }) else { return nil }
            let next = index + 1 < steps.count ? steps[index + 1].at : ended ?? now
            return Self.interval(steps[index].at, next)
        }

        // Only a genuine content event makes a first-chunk latency observable.
        var firstContent: TimeInterval? {
            steps.contains { $0.phase == .receiving } ? seconds(.waiting) : nil
        }

        fileprivate static func interval(_ start: Instant, _ end: Instant) -> TimeInterval {
            let parts = start.duration(to: end).components
            return max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
    }

    struct Question: Identifiable, Sendable {
        let latest: Attempt
        let attempts: [Attempt]
        var id: UUID { latest.turnID }
    }

    /// A retry stays with the original question even after newer questions or a refresh.
    var questions: [Question] {
        Dictionary(grouping: attempts, by: \.turnID).values.compactMap { group in
            group.last.map { Question(latest: $0, attempts: group) }
        }.sorted { $0.latest.sequence > $1.latest.sequence }
    }

    struct Snapshot: Identifiable, Sendable {
        let id: Int
        let version: Int
        let date: Date
    }

    enum Entry: Identifiable, Sendable {
        case snapshot(Snapshot)
        case attempt(Attempt)

        var id: Int {
            switch self {
            case .snapshot(let value): value.id
            case .attempt(let value): value.sequence
            }
        }
    }

    static let limit = 512
    private(set) var attempts: [Attempt] = []
    private(set) var snapshots: [Snapshot] = []
    private(set) var truncated = false
    private var sequence = 0
    private var retainedSources: [UUID: Int] = [:]

    var entries: [Entry] {
        (attempts.map(Entry.attempt) + snapshots.map(Entry.snapshot)).sorted { $0.id > $1.id }
    }

    mutating func snapshot(_ capturedAt: Date, revision: Int? = nil) {
        guard !snapshots.contains(where: { $0.date == capturedAt && (revision == nil || revision == $0.version) }) else { return }
        sequence += 1
        let version = revision ?? ((snapshots.last?.version ?? 0) + 1)
        snapshots.append(Snapshot(id: sequence, version: version, date: capturedAt))
        prune()
    }

    mutating func begin(id: UUID, turnID: UUID, provider: AIProviderConfiguration, historical: Bool,
                        snapshot capturedAt: Date, bytes: Int, evidence: Int,
                        full: [UUID], summarized: [UUID] = [], excluded: [UUID] = [],
                        checksEvidence: Bool = true, question: Int? = nil, revision: Int? = nil, sourceNumbers: [UUID: Int] = [:],
                        at now: Instant = .now, date: Date = Date()) {
        guard !attempts.contains(where: { $0.id == id || ($0.turnID == turnID && ($0.outcome == nil || $0.outcome == .success)) })
        else { return }
        snapshot(capturedAt, revision: revision)
        let previous = attempts.last { $0.turnID == turnID }
        let ordinal = previous?.question ?? question ?? ((attempts.map(\.question).max() ?? 0) + 1)
        sequence += 1
        // Zero means that a source predates this in-memory timeline, such as restored history.
        func ordinals(_ ids: [UUID]) -> [Int] {
            ids.map { key in
                let value = sourceNumbers[key] ?? attempts.last { $0.turnID == key }?.answer ?? 0
                if value > 0 { retainedSources[key] = value }
                return value
            }
        }
        let event = Attempt(id: id, turnID: turnID, sequence: sequence, question: ordinal,
                            number: (previous?.number ?? 0) + 1, channel: Channel(provider), historical: historical,
                            version: revision ?? snapshots.last { $0.date == capturedAt }?.version ?? 0, capturedAt: capturedAt,
                            bytes: bytes, evidence: evidence, checksEvidence: checksEvidence,
                            full: ordinals(full), summarized: ordinals(summarized),
                            excluded: ordinals(excluded), date: date, steps: [Step(phase: .checking, at: now)])
        attempts.append(event)
        prune()
    }

    mutating func record(_ trace: AIInvestigationTrace) {
        guard let i = attempts.lastIndex(where: { $0.id == trace.id }), attempts[i].investigation == nil else { return }
        attempts[i].investigation = trace
        prune()
    }

    mutating func account(id: UUID, bytes: Int, evidence: Int) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome == nil else { return }
        attempts[i].bytes += bytes
        attempts[i].evidence = evidence
    }

    mutating func beginRead(id: UUID, kind: DesktopResourceKind, related: Bool, at now: Instant = .now) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome == nil,
              attempts[i].reads.last?.result != nil || attempts[i].reads.isEmpty,
              let step = attempts[i].steps.last, now >= step.at else { return }
        let safeKind = DesktopResourceKind.allCases.contains(kind) ? kind : nil
        attempts[i].reads.append(.init(kind: safeKind, related: related, phase: step.phase, at: now))
        prune()
    }

    mutating func endRead(id: UUID, result: ToolRead.Result, at now: Instant = .now) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome == nil,
              let j = attempts[i].reads.indices.last, attempts[i].reads[j].result == nil else { return }
        attempts[i].reads[j].ended = max(now, attempts[i].reads[j].at)
        attempts[i].reads[j].result = result
    }

    mutating func advance(id: UUID, to phase: Phase, at now: Instant = .now) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome == nil,
              phase.rawValue > attempts[i].phase.rawValue,
              let last = attempts[i].steps.last, now >= last.at else { return }
        attempts[i].steps.append(Step(phase: phase, at: now))
        prune()
    }

    mutating func finish(id: UUID, outcome: Outcome, error: AIModelError? = nil, answer: Int? = nil,
                         reviewReason: ReviewReason? = nil, at now: Instant = .now) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome == nil,
              let last = attempts[i].steps.last else { return }
        endRead(id: id, result: outcome == .stopped ? .stopped : .failed, at: now)
        attempts[i].outcome = outcome
        if outcome == .success {
            let number = answer ?? attempts[i].question
            attempts[i].answer = number
        }
        attempts[i].ended = max(last.at, now)
        attempts[i].issue = error.map(Issue.init)
        attempts[i].reviewReason = reviewReason
        prune()
    }

    mutating func discarded(id: UUID) {
        guard let i = attempts.lastIndex(where: { $0.id == id }), attempts[i].outcome != nil,
              attempts[i].outcome != .success else { return }
        attempts[i].discarded = true
        prune()
    }

    /// Keep only the selected success and its completed ancestry in a new branch.
    mutating func fork(through turnID: UUID) {
        guard let point = attempts.last(where: { $0.turnID == turnID && $0.outcome == .success }) else {
            self = Self()
            return
        }
        attempts.removeAll { $0.sequence > point.sequence || $0.outcome == nil }
        snapshots.removeAll { $0.id > point.sequence }
        sequence = point.sequence
        pruneSources()
    }

    mutating func remove(turnID: UUID) {
        let number = retainedSources.removeValue(forKey: turnID)
        attempts.removeAll { $0.turnID == turnID }
        guard let number else { return }
        for i in attempts.indices {
            attempts[i].full.removeAll { $0 == number }
            attempts[i].summarized.removeAll { $0 == number }
            attempts[i].excluded.removeAll { $0 == number }
        }
    }

    private mutating func pruneSources() {
        let used = Set(attempts.flatMap { $0.full + $0.summarized + $0.excluded })
        retainedSources = retainedSources.filter { used.contains($0.value) }
    }

    private mutating func prune() {
        func weight(_ a: Attempt) -> Int { a.steps.count + a.reads.count + (a.investigation?.steps.count ?? 0) + (a.outcome == nil ? 0 : 1) + (a.discarded ? 1 : 0) }
        var count = attempts.reduce(snapshots.count) { $0 + weight($1) }
        guard count > Self.limit else { return }
        while count > Self.limit {
            let finished = attempts.firstIndex { $0.outcome != nil }
            if let first = snapshots.first, first.id < (finished.map { attempts[$0].sequence } ?? .max) {
                snapshots.removeFirst()
                count -= 1
            } else if let finished {
                count -= weight(attempts.remove(at: finished))
            } else { break }
            truncated = true
        }
        pruneSources()
    }

    /// Construct a separate allow-listed document. Never encode Attempt, Entry, user-visible strings
    /// or the associated session. Ordinals are local to this export and all times are relative.
    func redactedJSON(at now: Instant = .now) throws -> String {
        struct Row: Encodable {
            let turn, attempt, snapshot: Int
            let historical: Bool
            let channel, outcome: String
            let issue: String?
            let full, summarized, excluded, evidence, bytes: Int
            let elapsedMs: Int
            let firstContentMs: Int?
            let modelCalls, optionalReads: Int?
            let phasesMs: [String: Int]
            let discarded: Bool
        }
        struct Report: Encodable {
            let schema: Int
            let truncated: Bool
            let requests: [Row]
        }
        var turns = [UUID: Int]()
        var versions = [Int: Int]()
        let rows = attempts.map { a -> Row in
            if turns[a.turnID] == nil { turns[a.turnID] = turns.count + 1 }
            if versions[a.version] == nil { versions[a.version] = versions.count + 1 }
            var phases = [String: Int]()
            func ms(_ interval: TimeInterval) -> Int { Int((interval * 1000).rounded()) }
            for step in a.steps {
                phases[String(describing: step.phase)] = a.seconds(step.phase, at: now).map(ms)
            }
            return Row(turn: turns[a.turnID] ?? 0, attempt: a.number, snapshot: versions[a.version] ?? 0,
                       historical: a.historical, channel: a.channel.rawValue, outcome: a.outcome?.rawValue ?? "pending",
                       issue: a.issue?.rawValue, full: a.full.count, summarized: a.summarized.count,
                       excluded: a.excluded.count, evidence: a.evidence, bytes: a.bytes,
                       elapsedMs: ms(a.elapsed(at: now)), firstContentMs: a.firstContent.map(ms),
                       modelCalls: a.investigation?.calls, optionalReads: a.investigation?.reads,
                       phasesMs: phases, discarded: a.discarded)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Report(schema: 1, truncated: truncated, requests: rows))
        return String(decoding: data, as: UTF8.self)
    }
}

extension AIConversationTimeline {
    /// Derived on demand. Deletion, pruning, branches and the export allow-list
    /// continue to have a single source of truth in the session timeline.
    struct Execution: Sendable {
        enum Lane: Int, CaseIterable, Sendable { case context, evidence, tools, model, validation }
        struct Event: Identifiable, Sendable {
            struct ID: Hashable, Sendable {
                let attempt: UUID
                let phase: Phase
                var readIndex: Int? = nil
            }
            let attempt: Attempt
            let phase: Phase
            let start: TimeInterval
            let duration: TimeInterval
            let date: Date
            var readIndex: Int? = nil
            var read: ToolRead? { readIndex.map { attempt.reads[$0] } }
            var id: ID { ID(attempt: attempt.id, phase: phase, readIndex: readIndex) }
            var end: TimeInterval { start + duration }
            var final: Bool { readIndex == nil && phase == attempt.phase }
            var problem: Bool { final && attempt.problematic }
            var lane: Lane {
                if readIndex != nil { return .tools }
                return switch phase {
                case .checking: attempt.checksEvidence ? .evidence : .context
                case .preparing: .context
                case .waiting, .receiving: .model
                case .validating: .validation
                }
            }
        }

        /// Distribute rows evenly so an extra event does not leave a nearly empty last page.
        struct EventPage {
            let total: Int
            let index: Int
            let range: Range<Int>

            init(count: Int, capacity: Int, anchor: Int) {
                let pages = max(1, (count + capacity - 1) / capacity)
                let size = count / pages
                let extra = count % pages
                let row = min(max(0, anchor), max(0, count - 1))
                let boundary = extra * (size + 1)
                let page = row < boundary ? row / (size + 1) : extra + (row - boundary) / max(1, size)
                let start = page * size + min(page, extra)
                total = pages
                index = page
                range = start..<(start + size + (page < extra ? 1 : 0))
            }
        }

        struct Band: Identifiable, Sendable {
            let id: UUID
            let turn: UUID
            let question: Int
            let number: Int
            let start: TimeInterval
            var duration: TimeInterval
            var retried: Bool
        }

        let bands: [Band]
        let events: [Event]
        let duration: TimeInterval
        let live: Bool

        func finalEvent(for attempt: UUID) -> Event? {
            events.last { $0.attempt.id == attempt && $0.final }
        }

        // Preserve actual invocation order even for retries after newer questions.
        // Only the display axis folds idle gaps. Row timestamps keep wall time.
        init(_ timeline: AIConversationTimeline, turn: UUID? = nil, at now: Instant = .now) {
            var elapsed: TimeInterval = 0
            var rows = [Event]()
            var spans = [Band]()
            var active = false
            for attempt in timeline.attempts where turn == nil || attempt.turnID == turn {
                if attempt.ended == nil { active = true }
                let duration = attempt.elapsed(at: now)
                // Keep adjacent retries under one header until zoomed into that question.
                if turn == nil, spans.last?.turn == attempt.turnID {
                    spans[spans.count - 1].duration += duration
                    spans[spans.count - 1].retried = true
                } else {
                    spans.append(Band(id: attempt.id, turn: attempt.turnID, question: attempt.question,
                                      number: attempt.number, start: elapsed, duration: duration, retried: attempt.number > 1))
                }
                for step in attempt.steps {
                    let offset = Attempt.interval(attempt.steps[0].at, step.at)
                    let length = attempt.seconds(step.phase, at: now) ?? 0
                    rows.append(Event(attempt: attempt, phase: step.phase, start: elapsed + offset,
                                      duration: length, date: attempt.date.addingTimeInterval(offset)))
                    // Reads overlap their parent phase. Never add their duration twice.
                    for (index, read) in attempt.reads.enumerated() where read.phase == step.phase {
                        let start = Attempt.interval(attempt.steps[0].at, read.at)
                        rows.append(Event(attempt: attempt, phase: step.phase, start: elapsed + start,
                                          duration: Attempt.interval(read.at, read.ended ?? now),
                                          date: attempt.date.addingTimeInterval(start), readIndex: index))
                    }
                }
                elapsed += duration
            }
            bands = spans
            events = rows
            duration = elapsed
            live = active
        }
    }
}
