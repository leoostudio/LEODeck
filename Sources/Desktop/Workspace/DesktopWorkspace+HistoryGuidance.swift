import Foundation

/// An individual run can only be compared to completed runs of the same scheduled task.
struct DesktopJobComparison {
    struct Run {
        let uid: String
        let name: String
        let start: Date
        let seconds: Double
        let images: [String]
        let budget: String?
        let comparable: Bool
    }
    let selected: Run
    let previous: [Run]
    let median: Double
    var change: Double { (selected.seconds / median - 1) * 100 }
    // A navigation hint, never a performance verdict.
    var matched: Int { previous.count(where: \.comparable) }
    var hasBaseline: Bool { matched >= 3 && matched == previous.count }
    var noteworthy: Bool { hasBaseline && abs(change) >= 25 && abs(selected.seconds - median) >= 1 }

    init?(_ row: DesktopResourceRow, runs: [DesktopResourceRow]) {
        guard let plan = row.cronJobOwner, plan.uid?.isEmpty == false,
              let selectedUID = row.reference.uid, !selectedUID.isEmpty else { return nil }
        func sample(_ other: DesktopResourceRow) -> Run? {
            guard other.reference.kind == .jobs, other.batchStatus == .succeeded, let uid = other.reference.uid,
                  other.namespace == row.namespace, other.cronJobOwner == plan,
                  other.isManuallyTriggeredJob == row.isManuallyTriggeredJob,
                  let job = other.jobRun, job.completions == row.jobRun?.completions,
                  let start = job.started, let end = job.finished, end > start else { return nil }
            let comparable = row.jobTemplateKey != nil && row.jobTemplateKey == other.jobTemplateKey &&
                (row.jobRun?.failed ?? 0) == 0 && (job.failed ?? 0) == 0
            return .init(uid: uid, name: other.reference.name, start: start, seconds: end.timeIntervalSince(start),
                         images: job.images, budget: other.jobRequestSummary, comparable: comparable)
        }
        guard let current = sample(row) else { return nil }
        var seen = Set([selectedUID])
        let earlier = runs.compactMap { other -> Run? in
            guard let uid = other.reference.uid, !uid.isEmpty, let run = sample(other),
                  let end = other.jobRun?.finished, end <= current.start, seen.insert(uid).inserted else { return nil }
            return run
        }.sorted { $0.start > $1.start }
        guard !earlier.isEmpty else { return nil }
        selected = current
        previous = Array(earlier.prefix(5))
        let sorted = previous.map(\.seconds).sorted()
        median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
}

extension DesktopWorkspace {
    func jobComparison(for row: DesktopResourceRow) -> DesktopJobComparison? {
        guard shows(.aiAssistant), row.batchStatus == .succeeded, let plan = row.cronJobOwner,
              let connection, batchJobHistoryIssue == nil, !showingListSnapshot,
              let runs = batchRuns(for: plan, in: connection),
              runs.contains(where: { $0.reference == row.reference && $0.resourceVersion == row.resourceVersion })
        else { return nil }
        // Shared inventory deliberately strips container details. Enrich only from current visible versions.
        var visible = [DesktopResourceReference: DesktopResourceRow]()
        for job in rows where job.cronJobOwner == plan { visible[job.reference] = job }
        return .init(row, runs: runs.map { run in
            guard let full = visible[run.reference], full.resourceVersion == run.resourceVersion else { return run }
            return full
        })
    }
}

/// Use only ordered observations. A retained series is an aggregate, not a sequence of changes.
struct DesktopScaleTrace {
    struct Point: Equatable {
        let at: Date
        let replicas: Int
    }
    let points: [Point]
    let reversals: Int
    let failures: Int
    let omitted: Int

    init?(target: DesktopResourceReference, events: [DesktopResourceRow]) {
        guard target.kind == .horizontalpodautoscalers, target.uid?.isEmpty == false else { return nil }
        let matching = events.compactMap { row -> DesktopEventDetail? in
            guard row.namespace == target.namespace, let event = row.eventDetail, event.target == target,
                  event.reason == "SuccessfulRescale" || event.reason == "FailedRescale" else { return nil }
            return event
        }
        guard !matching.isEmpty else { return nil }
        failures = matching.count { $0.reason == "FailedRescale" }
        let successes = matching.filter { $0.reason == "SuccessfulRescale" }
        let readings = successes.compactMap { event -> Point? in
            guard (event.count ?? 1) == 1, let time = event.lastObserved ?? event.firstObserved,
                  let match = event.message.prefix(128).firstMatch(of: #/^\s*New size:\s*([0-9]+)(?:;|\s|$)/#),
                  let size = Int(match.1), size <= Int32.max else { return nil }
            return Point(at: time, replicas: size)
        }.sorted { $0.at < $1.at }
        let times = Dictionary(grouping: readings, by: \.at)
        points = readings.filter { times[$0.at]?.count == 1 }
        omitted = successes.count - points.count
        // Do not interpolate a direction across an ambiguous record.
        var changes = 0
        if omitted == 0 {
            var direction: Bool?
            for (a, b) in zip(points, points.dropFirst()) where a.replicas != b.replicas {
                let up = b.replicas > a.replicas
                if let direction, direction != up { changes += 1 }
                direction = up
            }
        }
        reversals = changes
    }
}

/// A field locator is local to the selected instance. Never carry annotation keys or values.
enum DesktopCustomEventField {
    static func path(_ field: String?) -> [String]? {
        guard let field, field.utf8.count <= 256,
              field.wholeMatch(of: #/(?:spec|status)(?:\.[A-Za-z_][A-Za-z0-9_-]*|\[[0-9]+\])+/#) != nil else { return nil }
        return field.split(whereSeparator: { ".[]".contains($0) }).map(String.init)
    }
}

/// Input is explicitly chosen by the user and never placed in the AI evidence cache.
struct DesktopUsageHistory: Decodable, Sendable {
    struct Scope: Codable, Hashable, Sendable {
        let context: String
        let namespace: String
        let kind: String
        let name: String
        let uid: String
        let revision: String
        let container: String?
        let targetUID: String?

        init?(row: DesktopResourceRow, context: String, container: String? = nil, target: DesktopResourceRow? = nil) {
            guard let uid = row.reference.uid, !uid.isEmpty, !context.isEmpty, !row.namespace.isEmpty else { return nil }
            self.context = context
            namespace = row.namespace
            self.uid = uid
            name = row.reference.name
            self.container = container
            switch row.reference.kind {
            case .pods:
                guard let container, row.pod?.applicationContainers.contains(where: { $0.name == container }) == true else { return nil }
                targetUID = nil
                kind = "Pod"
                revision = row.labels["controller-revision-hash"] ?? row.labels["pod-template-hash"] ?? row.controllerOwner?.uid ?? uid
            case .horizontalpodautoscalers:
                guard container == nil, let hpa = row.autoscaler, hpa.metrics.count == 1,
                      hpa.metrics.first?.name == "cpu", hpa.metrics.first?.field == "averageUtilization",
                      hpa.metrics.first?.type == "Resource", let expected = hpa.target(in: row.namespace),
                      let target, expected.kind == target.reference.kind, expected.name == target.reference.name,
                      expected.namespace == target.namespace, let id = target.reference.uid, !id.isEmpty,
                      let version = target.workloadRevision.map(String.init) ?? target.resourceVersion, !version.isEmpty
                else { return nil }
                targetUID = id
                kind = "HorizontalPodAutoscaler"
                revision = hpa.targetDisplay + "@" + version
            default: return nil
            }
            guard !revision.isEmpty else { return nil }
        }
    }

    struct Sample: Decodable, Sendable {
        let time: String
        let cpuMilli: Double?
        let memoryMiB: Double?
        let latencyMs: Double?
        let restarts: Int?
        let replicas: Int?
        let utilizationPercent: Double?
    }

    let scope: Scope
    enum RestartMode: String, Decodable, Sendable { case cumulative, delta }
    let restartMode: RestartMode?
    let peakStart: String
    let peakEnd: String
    let intervalSeconds: Int
    let samples: [Sample]

    struct Record: Sendable {
        let date: Date
        let sample: Sample
    }

    struct Summary: Sendable {
        let scope: Scope
        let peak: ClosedRange<Date>
        let interval: Int
        let records: [Record]
        let cpu: Distribution?
        let memory: Distribution?
        let peakCPU: Distribution?
        let peakMemory: Distribution?
        let latency: Distribution?
        let restarts: Int?
        let peakCount: Int
        // UI guardrails for a local what-if, not a statistical guarantee of representative usage.
        var canPreview: Bool {
            guard let first = records.first, let last = records.last else { return false }
            return records.count >= 20 && peakCount >= 10 && peak.upperBound.timeIntervalSince(peak.lowerBound) >= 600 &&
                first.date < peak.lowerBound && last.date > peak.upperBound
        }

        func forecast(target: Int, window: Int, limits: ClosedRange<Int>) -> (raw: Int, stabilized: Int)? {
            guard canPreview, scope.targetUID != nil, target > 0, (0...3600).contains(window),
                  let first = records.first, let last = records.last,
                  last.date.timeIntervalSince(first.date) >= Double(window) else { return nil }
            var raw = 0, highest = 0
            for record in records where last.date.timeIntervalSince(record.date) <= Double(window) {
                guard let replicas = record.sample.replicas, let percent = record.sample.utilizationPercent else { return nil }
                let demand = (Double(replicas) * percent / Double(target)).rounded(.up)
                raw = max(limits.lowerBound, Int(min(Double(limits.upperBound), demand)))
                highest = max(highest, raw)
            }
            guard let current = last.sample.replicas else { return nil }
            return (raw, raw < current ? min(highest, current) : raw)
        }
    }

    struct Distribution: Sendable {
        let p95: Double
        let max: Double
        init?(_ values: [Double], count: Int) {
            guard !values.isEmpty, values.count == count else { return nil }
            let ordered = values.sorted()
            p95 = ordered[(ordered.count * 95 - 1) / 100]
            max = ordered[ordered.count - 1]
        }
    }

    enum Issue: Error { case scope, invalid, coverage }
    static let maxBytes = 8 * 1024 * 1024

    static func read(_ url: URL, for scope: Scope, created: Date?) async throws -> Summary {
        let task = Task.detached(priority: .userInitiated) {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= maxBytes else { throw Issue.invalid }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            return try validate(data, for: scope, created: created)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func validate(_ data: Data, for scope: Scope, created: Date?, now: Date = .now) throws -> Summary {
        guard data.count <= maxBytes else { throw Issue.invalid }
        let file = try JSONDecoder().decode(Self.self, from: data)
        guard file.scope == scope else { throw Issue.scope }
        guard (3...50000).contains(file.samples.count), (1...3600).contains(file.intervalSeconds),
              let start = DesktopCronJobTiming.timestamp(file.peakStart), let end = DesktopCronJobTiming.timestamp(file.peakEnd),
              start < end, end <= now else { throw Issue.coverage }
        let records = try file.samples.map { sample -> Record in
            try Task.checkCancellation()
            guard let date = DesktopCronJobTiming.timestamp(sample.time), date <= now, date >= (created ?? .distantPast)
            else { throw Issue.coverage }
            if scope.kind == "Pod" {
                guard let cpu = sample.cpuMilli, let memory = sample.memoryMiB, cpu >= 0, memory >= 0,
                      (sample.latencyMs ?? 0) >= 0, (0...Int(Int32.max)).contains(sample.restarts ?? 0)
                else { throw Issue.invalid }
            } else {
                guard let count = sample.replicas, (1...Int(Int32.max)).contains(count),
                      let percent = sample.utilizationPercent, (0...1_000_000).contains(percent) else { throw Issue.invalid }
            }
            return Record(date: date, sample: sample)
        }.sorted { $0.date < $1.date }
        let peakRecords = records.filter { (start...end).contains($0.date) }
        let peakCount = peakRecords.count
        guard let first = records.first, let last = records.last, first.date <= start, last.date >= end, peakCount >= 3,
              zip(records, records.dropFirst()).allSatisfy({ pair in
                  let gap = pair.1.date.timeIntervalSince(pair.0.date)
                  return gap > 0 && gap <= Double(file.intervalSeconds) * 1.1
              }) else { throw Issue.coverage }
        let n = records.count
        let restarts = records.compactMap(\.sample.restarts)
        // Files saved before restartMode used interval deltas.
        let restartTotal: Int?
        if restarts.count != n { restartTotal = nil }
        else if file.restartMode == .cumulative {
            restartTotal = zip(restarts, restarts.dropFirst()).allSatisfy { $0 <= $1 }
                ? restarts[n - 1] - restarts[0] : nil
        } else { restartTotal = restarts.reduce(0, +) }
        return .init(scope: scope, peak: start...end, interval: file.intervalSeconds, records: records,
                     cpu: .init(records.compactMap(\.sample.cpuMilli), count: n),
                     memory: .init(records.compactMap(\.sample.memoryMiB), count: n),
                     peakCPU: .init(peakRecords.compactMap(\.sample.cpuMilli), count: peakCount),
                     peakMemory: .init(peakRecords.compactMap(\.sample.memoryMiB), count: peakCount),
                     latency: .init(records.compactMap(\.sample.latencyMs), count: n),
                     restarts: restartTotal, peakCount: peakCount)
    }
}
