import Foundation

enum AIFollowUpRegression {
    static func run() throws {
        let config = try AIProviderConfiguration.api(.init(address: "https://fixture.invalid/v1", model: "fixture"))
        func turn(_ number: Int) -> AIDiagnosisTurn {
            let input = AIDiagnosisInput(question: "question", namespace: "qa", pod: "sample", capturedAt: Date(),
                                         logCapturedAt: nil, evidence: [], notices: [])
            let answer = AIDiagnosis(summary: "summary", evidenceIDs: ["S1"], nextSteps: ["inspect", "step-\(number)"],
                missingInformation: nil, hypotheses: ["failure", "cause-\(number)"].map { .init(text: $0, evidenceIDs: ["S1"]) },
                recoveryChecks: ["verify"])
            return .init(number: number, configuration: config, input: input, diagnosis: answer, log: nil)
        }
        let first = turn(1), previous = turn(3)
        var turns = [first, previous]
        func resolve(_ question: String, _ explicit: UUID? = nil, item: String? = nil) -> AIFollowUp {
            .resolve(question: question, turns: turns, explicit: explicit, itemID: item)
        }
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else { throw DesktopReadError("AI reference: " + message) }
        }
        for question in ["上一轮", "上轮的建议", "your previous reply", "Turn #3", "第三轮", "第 3 轮"] {
            try check(resolve(question).target == previous.id, "previous or numbered turn")
        }
        for question in ["最初的问题", "最开始的问题", "第一轮", "my first question", "the original question"] {
            try check(resolve(question).target == first.id, "original question")
        }
        for question in ["第二个建议", "第二步", "第二项步骤", "your second recommendation", "the 2nd step"] {
            try check(resolve(question).selected?.text == "step-3", "specific next step")
        }
        try check(resolve("上一轮的第二个原因", first.id).selected?.text == "cause-1", "manual turn wins")
        try check(resolve("second possible cause").selected?.text == "cause-3", "English hypothesis")
        let ambiguous = resolve("你说的第二项")
        try check(ambiguous.selected == nil && !ambiguous.invalid && ambiguous.choices.count == 2
                  && resolve("second item").choices == ambiguous.choices, "ambiguous item requires a choice")
        guard let cause = ambiguous.choices.first(where: { $0.text == "cause-3" }) else { throw AIModelError.invalidDiagnosis }
        try check(resolve("第二项", item: cause.id).selected == cause && resolve("第二项", first.id, item: cause.id).invalid,
                  "choices cannot cross turn boundaries")
        try check(resolve("第2轮").invalid && resolve("第三个建议").invalid && resolve("Turn #99").invalid,
                  "missing targets do not silently fall back")
        try check(resolve("第二个容器").target == nil && resolve("second Pod").target == nil, "ordinary resource ordinals")
        let interrupted = AIFollowUp.resolve(question: "最初的问题", turns: turns, explicit: nil, itemID: nil, original: UUID())
        try check(interrupted.invalid && interrupted.missingOriginal, "unanswered original never falls through to answer #1")
        let byNumber = AIFollowUp.resolve(question: "第1轮", turns: turns, explicit: nil, itemID: nil, original: UUID())
        try check(byNumber.target == first.id, "explicit number still addresses first completed pair")
        turns = [previous]
        try check(resolve("第一轮").invalid, "missing original is not replaced by first retained turn")
        var hidden = turn(4)
        hidden.allowedForMemory = false
        turns.append(hidden)
        let privateItem = resolve("上一轮的第二项")
        try check(privateItem.invalid && privateItem.choices.isEmpty && privateItem.selected == nil,
                  "private previous turn does not expose candidates or fall back")
        print("PASS Chinese and English AI follow-up references and ambiguity")
    }
}
