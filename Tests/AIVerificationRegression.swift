import Foundation

@MainActor
enum AIVerificationRegression {
    static func run() throws {
        typealias Ledger = AIVerificationLedger
        let baseline = Date(timeIntervalSince1970: 1711234567)
        let config = try AIProviderConfiguration.api(.init(address: "https://verification.invalid/v1/responses",
                                                          model: "private-model", credentialID: UUID(), wire: .responses))
        let input = AIDiagnosisInput(question: "question-canary", namespace: "namespace-canary", pod: "pod-canary",
                                     capturedAt: baseline, logCapturedAt: nil, evidence: [], notices: [])
        let diagnosis = AIDiagnosis(summary: "summary-canary", evidenceIDs: [], nextSteps: ["memory sk-fake-canary-value"],
                                    missingInformation: nil, hypotheses: [.init(text: "readiness probe hypothesis-canary", evidenceIDs: [])])
        let source = AIDiagnosisTurn(number: 2, revision: 11, configuration: config, input: input, diagnosis: diagnosis, log: nil)
        var child = source
        child.id = UUID()
        child.sources = [source.id]
        child.number = 3
        let hypothesis = Ledger.Key(turnID: source.id, kind: .hypothesis, index: 0)
        let step = Ledger.Key(turnID: child.id, kind: .nextStep, index: 0)
        var ledger = Ledger()
        ledger.opened(hypothesis, check: .compare, revision: 11, capturedAt: baseline, at: baseline)
        ledger.opened(hypothesis, check: .events, revision: 11, capturedAt: baseline, at: baseline.addingTimeInterval(30))
        guard ledger.records.isEmpty, hypothesis.text(in: child) == nil,
              Ledger.Topic("检查就绪探针").target == .events, Ledger.Topic("memory limit").target == .resources,
              Ledger.Topic("run this command").target == .resources
        else { throw DesktopReadError("Unsafe or stale verification action") }
        ledger.opened(hypothesis, check: .events, revision: 11, capturedAt: baseline, at: baseline)
        guard let initial = ledger.records[hypothesis], initial.verdict == nil, initial.checkedAt == nil
        else { throw DesktopReadError("Opening inspector must not count as verification") }
        ledger.opened(hypothesis, check: .events, revision: 12, capturedAt: baseline, at: baseline)
        guard let current = ledger.records[hypothesis],
              !ledger.record(.supported, for: hypothesis, opened: initial.id, at: baseline),
              !ledger.record(.supported, for: hypothesis, opened: current.id, at: baseline.addingTimeInterval(-1)),
              ledger.record(.insufficient, for: hypothesis, opened: current.id, at: baseline)
        else { throw DesktopReadError("Stale verification overwrote a newer check") }
        ledger.opened(step, check: .resources, revision: 12, capturedAt: baseline, at: baseline)
        guard let review = ledger.records[step], ledger.record(.supported, for: step, opened: review.id, at: baseline)
        else { throw DesktopReadError("Operator review was lost") }
        var branch = ledger
        branch.retain([source.id])
        guard branch.records[step] == nil, branch.records[hypothesis] == ledger.records[hypothesis],
              ledger.records[step]?.verdict == .supported
        else { throw DesktopReadError("Branch inherited sibling checks or mutated parent") }

        var hidden = child
        hidden.id = UUID()
        hidden.allowedForMemory = false
        var related = child
        related.id = UUID()
        related.relatedEvidence = true
        let turns = [source, child, hidden, related]
        let list = ledger.checklist(turns: turns, omitted: [], policy: .init(), customKeys: "", expired: false)
        guard list.count == 4, list.filter(\.unresolved).count == 3,
              ledger.checklist(turns: turns, omitted: [source.id], policy: .init(), customKeys: "", expired: false).isEmpty,
              ledger.checklist(turns: turns, omitted: [], policy: .init(strict: true), customKeys: "", expired: false).isEmpty,
              ledger.checklist(turns: turns, omitted: [], policy: .init(), customKeys: "private", expired: false).isEmpty,
              ledger.checklist(turns: turns, omitted: [], policy: .init(), customKeys: "", expired: true).isEmpty
        else { throw DesktopReadError("Checklist did not apply privacy and ancestry constraints") }
        let body = Ledger.handoff(items: list, facts: .init(revision: 12, capturedAt: baseline, restarts: 42, warningCount: nil))
        guard body.contains("#2 · V11"), body.contains("V12"), body.contains(baseline.ISO8601Format()), body.contains("42"),
              body.contains(PodCheck.events.title), body.contains(Ledger.Verdict.insufficient.title),
              !["canary", source.id.uuidString, child.id.uuidString, "private-model", "verification.invalid", "sk-fake"]
                .contains(where: { body.contains($0) })
        else { throw DesktopReadError("Handoff included untrusted or sensitive text") }
        guard ledger.record(.refuted, for: hypothesis, opened: current.id, at: baseline) else {
            throw DesktopReadError("Refutation was not saved")
        }
        let refuted = ledger.checklist(turns: [source], omitted: [], policy: .init(), customKeys: "", expired: false)
        guard !Ledger.handoff(items: refuted, facts: nil).contains(Ledger.Topic.probe.title)
        else { throw DesktopReadError("Refuted hypothesis leaked into handoff") }
        ledger.retain([])
        guard ledger.records.isEmpty else { throw DesktopReadError("Delete retained verification metadata") }
        print("PASS AI verification read-only routing, explicit decisions, freshness, branch isolation, privacy and handoff")
    }
}
