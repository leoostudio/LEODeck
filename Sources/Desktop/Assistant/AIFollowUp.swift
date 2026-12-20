import Foundation

/// Resolve references only against the displayed turns. The memory planner still authorizes
/// the target and its dependencies before any candidate can enter a request.
struct AIFollowUp: Sendable {
    struct Item: Identifiable, Sendable, Equatable {
        let id: String
        let label: String
        let text: String
    }

    var target: UUID?
    var invalid = false
    var missingOriginal = false
    var choices: [Item] = []
    var selected: Item?

    private static let turnPattern = try! NSRegularExpression(pattern:
        #"最(?:开始|初|早)的?问题|上(?:一)?轮|第\s*([0-9]{1,5}|[一二三四五六七八九十]{1,3})\s*轮|\b(?:first|initial|original) question\b|\b(?:previous|last) (?:turn|answer|reply|response)\b|\bturn\s+#([0-9]{1,5})\b"#)
    private static let itemPattern = try! NSRegularExpression(pattern:
        #"第\s*([0-9]{1,5}|[一二三四五六七八九十]{1,3})\s*(?:个|条|项)?\s*(恢复检查|恢复验证|建议|步骤|(?:可能)?原因|假设|观察|现象|项|点|步)|\b(first|second|third|fourth|fifth|[0-9]{1,5}(?:st|nd|rd|th))\s+(?:possible\s+|next\s+)?(suggestion|recommendation|step|cause|reason|hypothesis|observation|recovery check|item|point)\b"#)

    private static func number(_ word: String) -> Int? {
        if let value = Int(word.prefix(while: \.isNumber)) { return value }
        if let i = ["first", "second", "third", "fourth", "fifth"].firstIndex(of: word) { return i + 1 }
        let digits = Array("零一二三四五六七八九")
        if word.count == 1, let digit = word.first { return digit == "十" ? 10 : digits.firstIndex(of: digit) }
        let parts = word.components(separatedBy: "十")
        guard parts.count == 2, parts.allSatisfy({ $0.count <= 1 }) else { return nil }
        return (parts[0].first.flatMap { digits.firstIndex(of: $0) } ?? 1) * 10
            + (parts[1].first.flatMap { digits.firstIndex(of: $0) } ?? 0)
    }

    static func resolve(question: String, turns: [AIDiagnosisTurn], explicit: UUID?, itemID: String?, original: UUID? = nil) -> AIFollowUp {
        let text = question.lowercased() as NSString
        let range = NSRange(location: 0, length: text.length)
        func groups(_ match: NSTextCheckingResult) -> [String] {
            (1..<match.numberOfRanges).compactMap {
                let part = match.range(at: $0)
                return part.location == NSNotFound ? nil : text.substring(with: part)
            }
        }
        var target = explicit
        if explicit == nil {
            for match in turnPattern.matches(in: text as String, range: range) {
                let phrase = text.substring(with: match.range)
                let id: UUID?
                if phrase.hasPrefix("上") || phrase.hasPrefix("previous") || phrase.hasPrefix("last") {
                    id = turns.last?.id
                } else if groups(match).isEmpty, let original {
                    guard turns.contains(where: { $0.id == original }) else {
                        return .init(invalid: true, missingOriginal: true)
                    }
                    id = original
                } else {
                    let ordinal = groups(match).first.map { number($0) ?? -1 } ?? 1
                    id = turns.first { $0.number == ordinal }?.id
                }
                guard let id, target == nil || target == id else { return .init(invalid: true) }
                target = id
            }
        }
        let matches = itemPattern.matches(in: text as String, range: range)
        if turns.isEmpty && target == nil { return .init(invalid: itemID != nil) }
        if target == nil && matches.isEmpty { return .init(invalid: itemID != nil) }
        guard let id = target ?? turns.last?.id, let turn = turns.first(where: { $0.id == id }),
              turn.allowedForMemory else { return .init(target: target, invalid: true) }
        guard let match = matches.first else { return .init(target: id, invalid: itemID != nil) }
        let pair = groups(match)
        guard matches.count == 1, pair.count == 2, let ordinal = number(pair[0]), ordinal > 0 else {
            return .init(target: id, invalid: true)
        }
        let answer = turn.diagnosis
        var result = AIFollowUp(target: id)
        func add(_ key: String, _ label: String, _ values: [String]) {
            guard values.indices.contains(ordinal - 1) else { return }
            result.choices.append(.init(id: id.uuidString + "." + key + "." + String(ordinal),
                                        label: label + " " + String(ordinal), text: values[ordinal - 1]))
        }
        let category = pair[1]
        let generic = ["项", "点", "point", "item"].contains(category)
        if generic || ["建议", "步骤", "步", "suggestion", "recommendation", "step"].contains(category) {
            add("step", studioText("下一步"), answer.nextSteps)
        }
        if generic || ["可能原因", "原因", "假设", "reason", "cause", "hypothesis"].contains(category) {
            add("cause", studioText("可能原因"), answer.hypotheses?.map(\.text) ?? [])
        }
        if generic || ["观察", "现象", "observation"].contains(category) {
            add("observation", studioText("AI 观察"), answer.observations?.map(\.text) ?? [])
        }
        if generic || ["恢复检查", "恢复验证", "recovery check"].contains(category) {
            add("recovery", studioText("恢复检查"), answer.recoveryChecks ?? [])
        }
        if let itemID {
            result.selected = result.choices.first { $0.id == itemID }
            result.invalid = result.selected == nil
        } else {
            result.invalid = result.choices.isEmpty
            if result.choices.count == 1 { result.selected = result.choices.first }
        }
        return result
    }
}
