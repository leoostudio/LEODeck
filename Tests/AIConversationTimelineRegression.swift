import Foundation

@MainActor
enum AIConversationTimelineRegression {
    static func run() throws {
        typealias Timeline = AIConversationTimeline
        let provider = try AIProviderConfiguration.api(.init(address: "https://timeline-private.invalid/v1/responses",
                                                             model: "private-model", credentialID: UUID(), wire: .responses))
        let now = ContinuousClock.now
        let first = Date(timeIntervalSince1970: 1711234567)
        let second = first.addingTimeInterval(-3600)
        let t1 = UUID(), t2 = UUID(), initial = UUID(), retry = UUID(), blocked = UUID()
        for count in [0, 1, 8, 9, 10, 50, 100, Timeline.limit] {
            for capacity in [5, 8, 10, 17] {
                var offset = 0
                repeat {
                    let page = Timeline.Execution.EventPage(count: count, capacity: capacity, anchor: offset)
                    guard page.range.lowerBound == offset, page.range.count <= capacity,
                          page.range.upperBound <= count, count == 0 || !page.range.isEmpty,
                          page.range.count >= count / page.total else {
                        throw DesktopReadError("Trace dropped or duplicated a row at a page boundary")
                    }
                    for row in page.range {
                        let selected = Timeline.Execution.EventPage(count: count, capacity: capacity, anchor: row)
                        guard selected.range == page.range else { throw DesktopReadError("Trace lost the selected event") }
                    }
                    offset = page.range.upperBound
                } while offset < count
            }
        }
        var tools = Timeline()
        tools.begin(id: initial, turnID: t1, provider: provider, historical: false, snapshot: first,
                    bytes: 800, evidence: 1, full: [], at: now, date: first)
        tools.beginRead(id: initial, kind: .pods, related: false, at: now + .milliseconds(50))
        let pending = Timeline.Execution(tools, at: now + .milliseconds(150))
        guard pending.events.last?.lane == .tools, pending.events.last?.read?.result == nil,
              pending.events.last?.duration == 0.1 else { throw DesktopReadError("Missing live resource read") }
        tools.endRead(id: initial, result: .verified, at: now + .milliseconds(250))
        tools.advance(id: initial, to: .preparing, at: now + .seconds(1))
        for offset in [2, 3] {
            tools.beginRead(id: initial, kind: .services, related: true, at: now + .seconds(offset))
            if offset == 2 { tools.endRead(id: initial, result: .verified, at: now + .milliseconds(2400)) }
        }
        tools.finish(id: initial, outcome: .stopped, at: now + .seconds(4))
        tools.endRead(id: initial, result: .verified, at: now + .seconds(5))
        let withReads = Timeline.Execution(tools)
        let calls = withReads.events.filter { $0.lane == .tools }
        let exported = try tools.redactedJSON()
        guard withReads.duration == 4, withReads.events.count == 5,
              Set(withReads.events.map(\.id)).count == 5, calls.map(\.start) == [0.05, 2, 3],
              calls.map(\.duration) == [0.2, 0.4, 1], calls.last?.read?.result == .stopped,
              withReads.finalEvent(for: initial)?.problem == true,
              withReads.events.filter(\.problem).count == 1,
              !exported.contains("services"), !exported.contains("pods") else {
            throw DesktopReadError("Tool trace ordering, cancellation, elapsed time or privacy mismatch")
        }
        tools.remove(turnID: t1)
        guard Timeline.Execution(tools).events.isEmpty else { throw DesktopReadError("Orphaned tool events") }
        var timeline = Timeline()
        timeline.snapshot(first)
        timeline.snapshot(first)
        timeline.begin(id: initial, turnID: t1, provider: provider, historical: false, snapshot: first,
                       bytes: 3000, evidence: 2, full: [], at: now, date: first)
        timeline.advance(id: initial, to: .waiting, at: now + .seconds(1))
        timeline.advance(id: initial, to: .preparing, at: now + .seconds(2))
        timeline.finish(id: initial, outcome: .failed, error: .timedOut, at: now + .seconds(11))
        timeline.finish(id: initial, outcome: .success, at: now + .seconds(12))
        timeline.advance(id: initial, to: .validating, at: now + .seconds(13))
        timeline.discarded(id: initial)
        timeline.begin(id: retry, turnID: t1, provider: provider, historical: true, snapshot: first,
                       bytes: 3000, evidence: 2, full: [], at: now + .seconds(13), date: second)
        timeline.advance(id: retry, to: .waiting, at: now + .seconds(14))
        timeline.advance(id: retry, to: .receiving, at: now + .seconds(15))
        timeline.advance(id: retry, to: .receiving, at: now + .seconds(16))
        timeline.advance(id: retry, to: .validating, at: now + .seconds(17))
        timeline.finish(id: retry, outcome: .success, at: now + .seconds(18))
        timeline.begin(id: UUID(), turnID: t1, provider: provider, historical: true, snapshot: first,
                       bytes: 3000, evidence: 2, full: [])
        guard timeline.attempts.count == 2, timeline.snapshots.count == 1,
              let failed = timeline.attempts.first, failed.outcome == .failed, failed.issue == .timeout,
              failed.duration == 11, failed.firstContent == nil, failed.discarded, failed.steps.count == 2,
              let success = timeline.attempts.last, success.outcome == .success, success.firstContent == 1,
              success.duration == 5, success.seconds(.receiving) == 2, success.turn == failed.turn,
              success.number == 2, success.version == 1, success.historical
        else { throw DesktopReadError("Timeline retry, duplicate events, clock or latency mismatch") }
        let grouped = Timeline.Execution(timeline)
        let zoomed = Timeline.Execution(timeline, turn: t1)
        guard grouped.bands.count == 1, grouped.bands.first?.retried == true,
              grouped.bands.first?.duration == 16, zoomed.bands.map(\.number) == [1, 2],
              zoomed.bands.map(\.start) == [0, 11], grouped.events.filter(\.problem).count == 1,
              grouped.events.filter({ $0.phase == .receiving }).map(\.attempt.id) == [retry]
        else { throw DesktopReadError("Trace combined attempts incorrectly or invented first content") }

        timeline.begin(id: blocked, turnID: t2, provider: provider, historical: false, snapshot: second,
                       bytes: 4500, evidence: 3, full: [t1], summarized: [UUID()], excluded: [UUID()])
        timeline.finish(id: blocked, outcome: .blocked)
        guard let last = timeline.attempts.last, last.version == 2, last.turn == 2, !last.wasCalled,
              last.full == [1], last.modified, last.excluded.count == 1, last.summarized.count == 1,
              timeline.entries.map(\.id) == [5, 4, 3, 2, 1] else { throw DesktopReadError("Timeline snapshot ordering or exclusions") }
        let report = try timeline.redactedJSON()
        let object = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
        guard let requests = object?["requests"] as? [[String: Any]], requests.count == 3,
              requests[0]["firstContentMs"] == nil, requests[0]["elapsedMs"] as? Int == 11000,
              requests[1]["firstContentMs"] as? Int == 1000, requests[1]["attempt"] as? Int == 2,
              requests[2]["full"] as? Int == 1,
              !["private-model", "timeline-private", "https", "1711234567", first.ISO8601Format(),
                t1.uuidString, t2.uuidString, initial.uuidString, retry.uuidString, blocked.uuidString]
                .contains(where: { report.contains($0) }) else { throw DesktopReadError("Timeline export privacy") }
        var branch = timeline
        branch.fork(through: t1)
        branch.begin(id: UUID(), turnID: UUID(), provider: provider, historical: true,
                     snapshot: first, bytes: 5100, evidence: 3, full: [t1])
        guard branch.attempts.count == 3, branch.snapshots.count == 1,
              branch.attempts.last?.turn == 2, branch.attempts.last?.full == [1],
              !branch.attempts.contains(where: { $0.turnID == t2 }), timeline.attempts.last?.turnID == t2
        else { throw DesktopReadError("Timeline branch did not isolate later attempts") }
        branch.fork(through: t2)
        guard branch.entries.isEmpty else { throw DesktopReadError("Unknown fork retained unrelated history") }
        timeline.remove(turnID: t1)
        guard timeline.attempts.count == 1, timeline.attempts.first?.full.isEmpty == true
        else { throw DesktopReadError("Removed turn still linked to a timeline entry") }
        let active = UUID()
        timeline.begin(id: active, turnID: UUID(), provider: provider, historical: false,
                       snapshot: first, bytes: 900, evidence: 1, full: [])
        for i in 1...Timeline.limit {
            let id = UUID()
            timeline.begin(id: id, turnID: UUID(), provider: provider, historical: false,
                           snapshot: first.addingTimeInterval(Double(i)), bytes: 1000, evidence: 1, full: [])
            timeline.finish(id: id, outcome: .stopped)
        }
        guard timeline.truncated, timeline.entries.count < Timeline.limit, timeline.attempts.first?.id == active,
              timeline.attempts.dropFirst().allSatisfy({ $0.outcome == .stopped })
        else { throw DesktopReadError("Truncation lost a running attempt or split an ended attempt") }

        // The first accepted answer may follow an earlier blocked question. A later retry
        // belongs to that original question but carries the refreshed evidence version.
        var mapped = Timeline()
        mapped.begin(id: blocked, turnID: t1, provider: provider, historical: false, snapshot: first,
                     bytes: 32, evidence: 1, full: [], question: 8, revision: 90)
        mapped.finish(id: blocked, outcome: .blocked, reviewReason: .stale)
        mapped.begin(id: initial, turnID: t2, provider: provider, historical: false, snapshot: first,
                     bytes: 32, evidence: 1, full: [], question: 9, revision: 90)
        mapped.finish(id: initial, outcome: .success, answer: 1)
        mapped.begin(id: retry, turnID: t1, provider: provider, historical: false, snapshot: second,
                     bytes: 32, evidence: 1, full: [t2], question: 8, revision: 97, sourceNumbers: [t2: 1])
        mapped.finish(id: retry, outcome: .success, answer: 2)
        guard mapped.questions.count == 2, let group = mapped.questions.first,
              group.id == t1, group.latest.question == 8, group.latest.answer == 2,
              group.latest.full == [1], group.attempts.map(\.version) == [90, 97],
              group.attempts.first?.answer == nil, group.attempts.last?.number == 2,
              mapped.questions.last?.latest.question == 9, mapped.questions.last?.latest.answer == 1
        else { throw DesktopReadError("Timeline misnumbered question, accepted answer or snapshot") }
        let history = Timeline.Execution(mapped)
        let retried = Timeline.Execution(mapped, turn: t1)
        guard history.events.map(\.attempt.id) == [blocked, initial, retry],
              history.bands.map(\.id) == [blocked, initial, retry],
              retried.events.map(\.attempt.id) == [blocked, retry],
              retried.events.filter(\.problem).map(\.attempt.reviewReason) == [.stale],
              !retried.live, !((try mapped.redactedJSON()).contains("stale"))
        else { throw DesktopReadError("Trace lost attempt order or exposed review metadata") }
        mapped.remove(turnID: t2)
        guard mapped.questions.count == 1, mapped.questions.first?.latest.full == []
        else { throw DesktopReadError("Timeline used the wrong ordinal for source deletion") }
        timeline.fork(through: t1)
        timeline.begin(id: retry, turnID: UUID(), provider: provider, historical: true, snapshot: second,
                       bytes: 64, evidence: 2, full: [t1], question: 17, revision: 34, sourceNumbers: [t1: 12])
        guard timeline.attempts.last?.full == [12], timeline.attempts.last?.version == 34,
              timeline.attempts.last?.question == 17 else { throw DesktopReadError("Timeline reset numbering on pruned fork") }
        timeline.remove(turnID: t1)
        guard timeline.attempts.last?.full == [] else { throw DesktopReadError("Pruned source references not revoked") }
        var sample = Timeline()
        sample.begin(id: initial, turnID: t1, provider: provider, historical: false, snapshot: first,
                     bytes: 10, evidence: 1, full: [], at: now, date: first)
        sample.advance(id: initial, to: .preparing, at: now + .seconds(1))
        sample.advance(id: initial, to: .waiting, at: now + .seconds(2))
        sample.advance(id: initial, to: .receiving, at: now + .seconds(4))
        sample.advance(id: initial, to: .validating, at: now + .seconds(7))
        sample.finish(id: initial, outcome: .success, at: now + .seconds(8))
        sample.begin(id: active, turnID: t2, provider: provider, historical: false, snapshot: second,
                     bytes: 9, evidence: 0, full: [], checksEvidence: false, at: now + .seconds(100), date: second)
        let trace = Timeline.Execution(sample, at: now + .seconds(102))
        guard trace.live, trace.duration == 10, trace.events.map(\.start) == [0, 1, 2, 4, 7, 8],
              trace.events.map(\.duration) == [1, 1, 2, 3, 1, 2],
              trace.events.map(\.lane) == [.evidence, .context, .model, .model, .validation, .context],
              trace.events.last?.date == second, trace.events[3].date == first.addingTimeInterval(4),
              Set(trace.events.map(\.id)).count == 6
        else { throw DesktopReadError("Trace phase, monotonic offset, clock or live duration mismatch") }
        sample.remove(turnID: t1)
        guard Timeline.Execution(sample).events.map(\.attempt.id) == [active] else {
            throw DesktopReadError("Trace kept deleted events")
        }
        print("PASS AI execution trace ordering, retries, measured lanes, privacy, live timing and deletion")
        print("PASS AI Timeline retries, monotonic timings, blocked requests, context, redacted export, deletion and bounded retention")
    }
}
