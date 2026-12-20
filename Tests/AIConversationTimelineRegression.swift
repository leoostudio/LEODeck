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
        mapped.finish(id: blocked, outcome: .blocked)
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
        print("PASS AI Timeline retries, monotonic timings, blocked requests, context, redacted export, deletion and bounded retention")
    }
}
