import Foundation
import Synchronization

enum AIEvidenceText {
    static let customKeysDefaultsKey = "aiSensitiveFieldNames"

    private static let ansi = try! NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*[@-~]"#)
    private static let credentials = #"[\w.-]{0,128}(?:password|passwd|secret|authorization|cookie|api[-_]?key|token|credential|connection[-_]?string|session[-_]?id|client[-_]?key(?:[-_]?data)?|private[-_]?key|access[-_]?key|auth[-_]?key)[\w.-]{0,128}"#
    // Match the name of a field as well as a Kubernetes env name followed by its value.
    // The optional timestamp keeps a YAML block sensitive even when kubectl prefixes each line.
    private static let timestamp = #"(?:\[[^\]\r\n]+\] )?\d{4}-\d\d-\d\dT[\d:.]+(?:Z|[+-]\d\d:\d\d) "#
    private static let scalar = #"\\"[^\n]*|"(?:\\.|[^"\\])*+(?:"|\z)|'(?:\\.|[^'\\])*+(?:'|\z)|[^\s,;}&\]]+"#
    private static func assignments(for keys: String) -> String {
        let separator = #"(?:\h*+[:=]|["']?\h*+,?\h*+(?:\n(?:\#(timestamp))?)?\h*+["']?value["']?\h*+:)"#
        let yaml = #"(?:[>|][+\-\d]*\h*(?:#[^\n]*)?)?(?:\n(?:\#(timestamp))?(?:\h+[^\n]*|(?=\n)))+"#
        // Plain YAML scalars allow spaces up to the end of the line.
        let plain = #"(?<=:)\h*+(?!["'\[{\s|>])[^\n]*"#
        // Capture the opening bracket so nested JSON values can be consumed as a whole.
        let field = #"\b(?:\#(keys))\\?["']?\#(separator)(?:\#(plain)|\h*+(?:\#(yaml)|(?:\n(?:\#(timestamp))?\h*)?(?:([\[{])|\#(scalar))))"#
        return #"(?i)(?:\#(field)|--(?:\#(keys))\h++(?:\#(scalar)))"#
    }
    private static let patterns: [NSRegularExpression] = [
        #"(?is)-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----.*?(?:-----END (?:[A-Z0-9]+ )*PRIVATE KEY-----|\z)"#,
        // A rolling log may have dropped the opening delimiter.
        #"(?is)\A.*?-----END (?:[A-Z0-9]+ )*PRIVATE KEY-----"#,
        #"(?i)\b(?:authorization|proxy-authorization|cookie|set-cookie)\h*["']?\h*[:=]\h*+\S[^\r\n]*"#,
        #"(?i)\b(?:bearer|basic)\s+[a-z0-9._~+/=-]{6,}"#,
        #"(?i)\b[a-z][a-z0-9+.-]*://[^/\s<>""']+:[^/\s<>""']+@"#,
        assignments(for: credentials),
        #"\b(?:eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+|sk-[a-zA-Z0-9_-]{12,}|(?:AKIA|ASIA)[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{16,}|xox[baprs]-[A-Za-z0-9-]{12,})\b"#
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let cachedRule = Mutex<(names: String, rule: NSRegularExpression)?>(nil)

    private static func customRule(_ names: String) -> NSRegularExpression? {
        if let cached = cachedRule.withLock({ $0 }), cached.names == names { return cached.rule }
        let keys = names.split { $0 == "," || $0 == "，" || $0.isWhitespace }
        let escaped = keys.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "|")
        guard let rule = try? NSRegularExpression(pattern: assignments(for: escaped)) else { return nil }
        cachedRule.withLock { $0 = (names, rule) }
        return rule
    }

    private static let strictPatterns: [NSRegularExpression] = [
        #"(?i)(?<![\w.+%-])[\w.+%-]+@[\w.-]+"#,
        #"(?i)\b(?:[\w-]+\.)+[a-z][\w-]*\b"#,
        #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
        #"(?i)(?<![\w:])(?:(?:[a-f0-9]{1,4}:){3,7}[a-f0-9]{1,4}|(?:[a-f0-9]{1,4}:){0,6}[a-f0-9]{0,4}::(?:[a-f0-9]{1,4}:){0,6}[a-f0-9]{0,4})(?![\w:])"#
    ].map { try! NSRegularExpression(pattern: $0) }

    static func strictRedact(_ input: String) -> String {
        redact(input, preservingLogLines: false, strict: true)
    }

    static func redact(_ input: String) -> String {
        redact(input, preservingLogLines: false)
    }

    static func redact(_ input: String, preservingLogLines: Bool, strict: Bool = false,
                       customKeys: String? = nil) -> String {
        let source = input.replacingOccurrences(of: #"\R"#, with: "\n", options: .regularExpression)
        let clean = ansi.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source),
                                                   withTemplate: "")
        var text = String(clean.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        })
        var rules = patterns
        let names = customKeys ?? UserDefaults.standard.string(forKey: customKeysDefaultsKey) ?? ""
        if names.contains(where: { $0 != "," && $0 != "，" && !$0.isWhitespace }) {
            guard let custom = customRule(names) else {
                let breaks = preservingLogLines ? text.lazy.filter(\.isNewline).count : 0
                return "[REDACTED]" + String(repeating: "\n", count: breaks)
            }
            rules.append(custom)
        }
        if strict { rules += strictPatterns }
        for pattern in rules {
            let range = NSRange(text.startIndex..., in: text)
            if preservingLogLines || pattern.numberOfCaptureGroups > 0 {
                text = replace(pattern.matches(in: text, range: range), in: text, preservingLogLines: preservingLogLines)
            } else {
                text = pattern.stringByReplacingMatches(in: text, range: range, withTemplate: "[REDACTED]")
            }
        }
        return text
    }

    private static func replace(_ matches: [NSTextCheckingResult], in text: String, preservingLogLines: Bool) -> String {
        guard !matches.isEmpty else { return text }
        let original = text as NSString
        var redacted = ""
        var cursor = 0
        for match in matches where match.range.location >= cursor {
            redacted += original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            redacted += "[REDACTED]"
            cursor = NSMaxRange(match.range)
            if match.numberOfRanges == 2, match.range(at: 1).location != NSNotFound {
                cursor = endOfCollection(in: original, afterOpening: cursor)
            }
            if preservingLogLines {
                let span = NSRange(location: match.range.location, length: cursor - match.range.location)
                let breaks = original.substring(with: span).lazy.filter(\.isNewline).count
                redacted += String(repeating: "\n", count: breaks)
            }
        }
        redacted += original.substring(from: cursor)
        return redacted
    }

    // Consume nested arrays/objects without expanding a regex over arbitrarily nested payloads.
    // If a value is cut off, hide everything through the end of this buffer.
    private static func endOfCollection(in source: NSString, afterOpening start: Int) -> Int {
        var depth = 1
        var quote: unichar?
        var escaped = false
        for index in start..<source.length {
            let unit = source.character(at: index)
            if let current = quote {
                if escaped { escaped = false }
                else if unit == 92 { escaped = true } // backslash
                else if unit == current { quote = nil }
            } else {
                switch unit {
                case 34, 39: quote = unit
                case 91, 123: depth += 1  // [ {
                case 93, 125:             // ] }
                    depth -= 1
                    if depth == 0 { return index + 1 }
                default: break
                }
            }
        }
        return source.length
    }

    static func clip(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var prefix = Data(text.utf8.prefix(bytes))
        while !prefix.isEmpty {
            if let clipped = String(data: prefix, encoding: .utf8) { return clipped }
            prefix.removeLast()
        }
        return ""
    }
}

struct AILogEvidence: Sendable {
    /// Process-local identity only. A new filter or a rolled buffer can put different text at the same range.
    struct Selection: Sendable, Equatable {
        let range: NSRange
        let fingerprint: Int
        let offset: Int
    }
    var selection: Selection?
    // Eligibility is local. Selecting only the suffix of "example: connection refused"
    // or clipping away a negation must not turn the fragment into a diagnostic.
    fileprivate(set) var incompleteLines: Set<Int> = []
    fileprivate(set) var sourceTimes: [Int: Date] = [:]
    var exit: PreviousExit?
    var currentInstance: CurrentLogTarget?
    let evidence: AIEvidence
    let capturedAt: Date
    let container: String
    let previous: Bool
    let sessionID: UUID
    let anchor: DesktopLogAnchor?
    let strictAtCapture: Bool
    let customKeysAtCapture: String

    init?(text: String, container: String, previous: Bool, range: PodLogRange, sessionID: UUID,
          selected: Bool, bufferTruncated: Bool, anchorForLines: ([Int]) -> DesktopLogAnchor? = { _ in nil }) {
        let keys = UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? ""
        self.init(redacted: AIEvidenceText.redact(text, preservingLogLines: true, customKeys: keys), container: container,
                  previous: previous, sessionID: sessionID, capturedAt: Date(), strict: false, customKeys: keys,
                  portion: selected ? .selection : .original, bufferTruncated: bufferTruncated,
                  anchorForLines: anchorForLines)
    }

    fileprivate init?(redacted: String, container: String, previous: Bool, sessionID: UUID, capturedAt: Date,
                      strict: Bool, customKeys: String, portion: AILogRequest.Portion, bufferTruncated: Bool,
                      anchorForLines: ([Int]) -> DesktopLogAnchor?) {
        let selected = portion == .selection
        let content = redacted.trimmed
        guard !content.isEmpty else { return nil }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let includedLines = selected ? lines.prefix(100) : lines.suffix(100)
        let limited = includedLines.joined(separator: "\n")
        let logLimit = 8 * 1024
        let excerpt: String
        if !selected, limited.utf8.count > logLimit {
            let tail = String(decoding: limited.utf8.suffix(logLimit), as: UTF8.self)
            if let newline = tail.firstIndex(of: "\n"), tail.index(after: newline) != tail.endIndex {
                excerpt = String(tail[tail.index(after: newline)...])
            } else {
                excerpt = AIEvidenceText.clip(tail, bytes: logLimit)
            }
        } else {
            excerpt = AIEvidenceText.clip(limited, bytes: logLimit)
        }
        let count = excerpt.split(separator: "\n", omittingEmptySubsequences: false).count - (excerpt.last == "\n" ? 1 : 0)
        if limited != excerpt {
            if selected {
                let nonempty = excerpt.split(separator: "\n").count { !$0.allSatisfy(\.isWhitespace) }
                if excerpt.last != "\n" { incompleteLines.insert(nonempty - 1) }
            } else if !excerpt.contains("\n") && (limited.split(separator: "\n").last?.utf8.count ?? 0) > logLimit {
                incompleteLines.insert(0)
            }
        }
        let title = [
            portion.title, studioText("\(count) 行"), previous ? studioText("上次日志") : studioText("当前日志"),
            container.isEmpty ? studioText("所有容器") : AIEvidenceText.clip(AIEvidenceText.redact(container), bytes: 128)
        ].joined(separator: " · ")
        evidence = .init(id: "L1", kind: .log, title: title, text: excerpt,
                         truncated: lines.count > 100 || limited != excerpt || (!selected && bufferTruncated))
        self.capturedAt = capturedAt
        self.strictAtCapture = strict
        self.customKeysAtCapture = customKeys
        self.container = container
        self.previous = previous
        self.sessionID = sessionID

        // Account for lines omitted by trimming, the line limit, and the recent-log byte limit.
        let leadingLines = redacted.prefix(while: \.isWhitespace).lazy.filter(\.isNewline).count
        let clippedLines = selected ? 0
            : limited.lazy.filter(\.isNewline).count - excerpt.lazy.filter(\.isNewline).count
        let firstLine = leadingLines + includedLines.startIndex + clippedLines
        let sourceLines = excerpt.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .compactMap { index, line in line.allSatisfy(\.isWhitespace) ? nil : firstLine + index }
        anchor = anchorForLines(sourceLines)
    }
}

/// A value snapshot of what the user could see when choosing the attachment.
struct AILogRequest: Sendable {
    enum Portion: Sendable {
        case original, selection, filtered, warnings

        var title: String {
            switch self {
            case .original: studioText("最近原始日志")
            case .selection: studioText("所选片段")
            case .filtered: studioText("筛选结果")
            case .warnings: studioText("最近警告与错误")
            }
        }
    }

    let source: AILogSource
    let portion: Portion
    let shown: String
    let matchingLines: [Int]?
    var selection: (text: String, range: NSRange)?
    var strict = false
    var customKeys = UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? ""

    func prepare() -> AILogEvidence? {
        guard !Task.isCancelled, !source.output.isEmpty else { return nil }
        let capturedAt = Date()
        let raw = source.output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // Redact the whole source before filtering. A selection can start inside a password,
        // or an earlier filtered-out line can introduce a multiline private key.
        let masked = AIEvidenceText.redact(source.output, preservingLogLines: true, strict: strict, customKeys: customKeys)
        guard !Task.isCancelled else { return nil }
        let protected = masked.split(separator: "\n", omittingEmptySubsequences: false)
        guard protected.count == raw.count else { return nil }
        var indices: [Int]?
        var partial = Set<Int>()
        let redacted: String
        if portion == .original {
            guard matchingLines == nil, selection == nil else { return nil }
            redacted = masked
        } else {
            var first = 0
            let content: String
            if portion == .selection {
                guard let selection, !selection.text.trimmed.isEmpty,
                      let range = Range(selection.range, in: shown), shown[range] == selection.text else { return nil }
                first = shown[..<range.lowerBound].lazy.filter(\.isNewline).count
                content = selection.text
            } else {
                guard selection == nil, portion != .filtered || matchingLines != nil else { return nil }
                content = shown
            }

            var excerpts: [String] = []
            var sourceLines: [Int] = []
            var lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if lines.last?.isEmpty == true { lines.removeLast() }
            for (offset, line) in lines.enumerated() {
                guard !Task.isCancelled else { return nil }
                let displayed = first + offset
                let index: Int
                if let matchingLines {
                    guard matchingLines.indices.contains(displayed) else { return nil }
                    index = matchingLines[displayed]
                } else {
                    index = displayed
                }
                guard raw.indices.contains(index), index > (sourceLines.last ?? -1) else { return nil }
                let sourceLine = String(raw[index])
                let fragment = String(line)
                if portion == .selection {
                    guard fragment.isEmpty || sourceLine.contains(fragment)
                            || source.displayMode.display(sourceLine).contains(fragment) else { return nil }
                    if fragment != sourceLine && fragment != source.displayMode.display(sourceLine) {
                        partial.insert(index)
                    }
                } else {
                    guard sourceLine == fragment || source.displayMode.display(sourceLine) == fragment else { return nil }
                }
                if portion == .warnings {
                    guard let level = PodLogStyle.parse(String(line) as NSString, needsMarker: false)?.level,
                          level == .warning || level == .error else { continue }
                }
                if raw[index] == protected[index] {
                    excerpts.append(fragment)
                } else if sourceLine == fragment, !protected[index].isEmpty {
                    excerpts.append(String(protected[index]))
                } else {
                    // Never substitute the entire raw line for a partial or transformed selection.
                    excerpts.append("[REDACTED]")
                }
                sourceLines.append(index)
            }
            indices = sourceLines
            redacted = excerpts.joined(separator: "\n")
        }
        var sourceTimes = [Int: Date]()
        var incomplete = Set<Int>()
        var result = AILogEvidence(redacted: redacted, container: source.container, previous: source.previous,
                             sessionID: source.sessionID, capturedAt: capturedAt, strict: strict, customKeys: customKeys,
                             portion: portion, bufferTruncated: source.truncated) { included in
            let bytes = source.output.utf8
            let positions = included.enumerated().compactMap { ordinal, index -> DesktopLogAnchor.Line? in
                if let indices, !indices.indices.contains(index) { return nil }
                let position = indices?[index] ?? index
                guard raw.indices.contains(position), !raw[position].isEmpty else { return nil }
                let line = raw[position]
                if partial.contains(position) { incomplete.insert(ordinal) }
                if let first = line.split(maxSplits: 1, whereSeparator: \.isWhitespace).first, first.count <= 40,
                   first.contains("T"), let time = DesktopCronJobTiming.timestamp(String(first)) {
                    sourceTimes[ordinal] = time
                }
                let start = source.offset + bytes.distance(from: bytes.startIndex, to: line.startIndex)
                return .init(bytes: start..<(start + line.utf8.count), fingerprint: String(line).hashValue)
            }
            return positions.isEmpty ? nil : DesktopLogAnchor(bufferID: source.bufferID, lines: positions)
        }
        result?.exit = source.exit
        result?.currentInstance = source.currentInstance
        result?.incompleteLines.formUnion(incomplete)
        result?.sourceTimes = sourceTimes
        if portion == .selection, let selection {
            result?.selection = .init(range: selection.range, fingerprint: selection.text.hashValue, offset: source.offset)
        }
        return result
    }
}

struct AILogSource: Sendable {
    let output: String
    let bufferID: UUID
    let offset: Int
    let truncated: Bool
    let sessionID: UUID
    let container: String
    let previous: Bool
    var displayMode: PodLogTimestampMode = .original
    var exit: PreviousExit?
    var currentInstance: CurrentLogTarget?
}
