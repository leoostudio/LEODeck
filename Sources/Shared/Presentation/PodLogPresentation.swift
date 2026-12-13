import Foundation

enum PodLogRange: String, CaseIterable, Identifiable, Codable, Sendable {
    case tail, fiveMinutes, fifteenMinutes, hour

    var id: Self { self }

    var title: String {
        switch self {
        case .tail: studioText("最近 200 行")
        case .fiveMinutes: studioText("最近 5 分钟")
        case .fifteenMinutes: studioText("最近 15 分钟")
        case .hour: studioText("最近 1 小时")
        }
    }

    var argument: String {
        switch self {
        case .tail: "--tail=200"
        case .fiveMinutes: "--since=5m"
        case .fifteenMinutes: "--since=15m"
        case .hour: "--since=1h"
        }
    }
}

enum PodLogColorMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case message, level, plain

    var id: Self { self }

    var title: String {
        switch self {
        case .message: studioText("整条消息着色")
        case .level: studioText("仅级别着色")
        case .plain: studioText("纯文本")
        }
    }
}

enum PodLogTimestampMode: String, CaseIterable, Identifiable, Sendable {
    case deduplicate, preferApplication, original, hideKubernetes

    var id: Self { self }

    var title: String {
        switch self {
        case .deduplicate: studioText("自动去重")
        case .preferApplication: studioText("优先应用时间")
        case .original: studioText("原样显示")
        case .hideKubernetes: studioText("隐藏 Kubernetes 时间")
        }
    }

    func display(_ output: String) -> String {
        guard self != .original, !output.isEmpty else { return output }
        let source = output as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        var rendered = ""
        var offset = 0
        Self.kubernetesPrefix.enumerateMatches(in: output, range: fullRange) { match, _, _ in
            guard let match else { return }
            let timestamp = match.range(at: 1)
            let remainder = NSMaxRange(match.range)

            if self != .hideKubernetes {
                let endOfLine = NSMaxRange(source.lineRange(for: timestamp))
                let body = NSRange(location: remainder, length: endOfLine - remainder)
                guard let application = Self.applicationPrefix.firstMatch(in: output, options: .anchored, range: body) else { return }
                let bracketed = application.range(at: 1)
                let token = bracketed.location == NSNotFound ? application.range(at: 2) : bracketed
                guard let applicationTime = Instant(source.substring(with: token)),
                      let kubernetesTime = Instant(source.substring(with: timestamp)),
                      self == .preferApplication || kubernetesTime == applicationTime else { return }
            }

            // Keep the container prefix and the original line endings for selection and log citations.
            rendered += source.substring(with: NSRange(location: offset, length: timestamp.location - offset))
            offset = remainder
        }
        guard offset > 0 else { return output }
        rendered += source.substring(from: offset)
        return rendered
    }

    private static let date = #"[0-9]{4}-[0-9]{2}-[0-9]{2}"#
    private static let time = #"[0-9]{2}:[0-9]{2}:[0-9]{2}"#
    private static let kubernetesPrefix = try! NSRegularExpression(
        pattern: #"(?m)^(?:\[[^\]\r\n]+\] )?(\#(date)T\#(time)(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})) "#)
    private static let applicationTimestamp = #"\#(date)[T ]\#(time)(?:[.,][0-9]{1,9})?(?:Z|[+-][0-9]{2}:?[0-9]{2})"#
    private static let applicationPrefix = try! NSRegularExpression(
        pattern: #"[ \t]*(?:\[(\#(applicationTimestamp))\]|(\#(applicationTimestamp)))(?=[ \t]|\R|\z)"#)

    private struct Instant: Equatable {
        let second: Date
        let fraction: String
        private static let utc = Date.ISO8601FormatStyle()

        init?(_ timestamp: String) {
            let tail = timestamp.dropFirst(19)
            guard let zoneStart = tail.firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) else { return nil }
            let zone = tail[zoneStart...]
            let wallTime = timestamp.prefix(19).replacingOccurrences(of: " ", with: "T") + "Z"
            guard let seconds = try? Self.utc.parse(wallTime), Self.utc.format(seconds) == wallTime else { return nil }

            var offset = 0
            if zone != "Z" {
                guard let hours = Int(zone.dropFirst().prefix(2)), hours < 24,
                      let minutes = Int(zone.suffix(2)), minutes < 60 else { return nil }
                offset = (hours * 60 + minutes) * (zone.first == "-" ? -60 : 60)
            }
            second = seconds.addingTimeInterval(TimeInterval(-offset))
            // Compare fractional seconds separately so Date rounding cannot collapse adjacent nanoseconds.
            fraction = String(tail[..<zoneStart].dropFirst()).padding(toLength: 9, withPad: "0", startingAt: 0)
        }
    }
}

struct PodLogBufferPosition: Equatable {
    let id: UUID
    let start: Int
    let completeLength: Int
}

/// Retains work on complete records as the live log appends text and discards its oldest records.
struct PodLogDisplayBuffer {
    struct Query: Equatable {
        let term: String
        let regex: Bool
        let inverted: Bool
        let matchesOnly: Bool

        var pattern: Result<NSRegularExpression, Error>? {
            guard regex, !term.isEmpty else { return nil }
            return Result { try NSRegularExpression(pattern: term) }
        }
    }

    struct Hit {
        // Absolute UTF-16 offset in the unfiltered stream, even after the buffer rolls.
        let anchor: Int
        let range: NSRange
    }

    struct Presentation {
        var text = ""
        var filteredText: String?
        var matchingLines: [Int] = []
        var matchCount = 0
        var hits: [Hit] = []
        var searchID = UUID()
        var pattern: Result<NSRegularExpression, Error>?
        var position: PodLogBufferPosition?
        var filteredPosition: PodLogBufferPosition?

        func index(for anchor: Int?) -> Int? {
            guard !hits.isEmpty else { return nil }
            guard let anchor else { return 0 }
            var left = 0
            var right = hits.count
            while left < right {
                let middle = (left + right) / 2
                if hits[middle].anchor < anchor { left = middle + 1 }
                else { right = middle }
            }
            return min(left, hits.count - 1)
        }
    }

    private struct Match {
        let line: Int
        let text: String
        let offset: Int
        let ranges: [NSRange]
    }

    private struct Record {
        let rawEnd: Int
        let displayEnd: Int
        let text: String
        let lineCount: Int
        var matches: [Match]
    }

    private var raw = ""
    private var rawID: UUID?
    private var rawOffset = 0
    private var mode: PodLogTimestampMode?
    private var records: [Record] = []
    private var partial = ""
    private var positionID = UUID()
    private var displayStart = 0
    private var filteredID = UUID()
    private var filteredStart = 0
    private var query: Query?
    private var expression: NSRegularExpression?
    private var presentation = Presentation()
    private let recordLimit = 16_384

    mutating func resolve(_ output: String, id: UUID, offset: Int, mode: PodLogTimestampMode,
                          query: Query) -> Presentation {
        let sourceChanged = rawID != id || rawOffset != offset || self.mode != mode || raw.utf8.count != output.utf8.count
            || !Self.samePrefix(output, and: raw, after: 0, count: output.utf8.count)
        let queryChanged = self.query != query
        guard sourceChanged || queryChanged else { return presentation }

        if queryChanged {
            self.query = query
            presentation.pattern = query.pattern
            expression = presentation.pattern.flatMap { try? $0.get() }
            filteredID = UUID()
            filteredStart = 0
        }
        if sourceChanged {
            update(output, id: id, offset: offset, mode: mode, matchNewRecords: !queryChanged)
        }
        if queryChanged {
            for index in records.indices {
                let text = records[index].text
                records[index].matches = matches(in: text)
            }
        }

        let filtering = !query.term.isEmpty && (!query.regex || expression != nil)
            && (query.matchesOnly || query.inverted)
        var filtered: [String] = []
        var hits: [Hit] = []
        var matchingLines: [Int] = []
        var matchCount = 0
        var completeLength = 0
        if !query.term.isEmpty {
            var line = 0
            var recordStart = 0
            var filteredLength = 0
            func append(_ matches: [Match]) {
                matchCount += matches.count
                for match in matches {
                    let source = recordStart + match.offset
                    let shown = filtering ? filteredLength : source
                    for range in match.ranges {
                        hits.append(.init(anchor: displayStart + source + range.location,
                                          range: NSRange(location: shown + range.location, length: range.length)))
                    }
                    if filtering {
                        filtered.append(match.text)
                        matchingLines.append(line + match.line)
                        filteredLength += match.text.utf16.count + 1
                    }
                }
            }
            for record in records {
                append(record.matches)
                recordStart = record.displayEnd - displayStart
                line += record.lineCount
            }
            completeLength = filteredLength
            append(matches(in: partial))
        }
        presentation.hits = hits
        presentation.searchID = filteredID
        presentation.matchCount = matchCount
        presentation.matchingLines = matchingLines
        presentation.filteredText = filtering ? filtered.joined(separator: "\n") : nil
        // The last complete match's separator only appears once another match follows it.
        presentation.filteredPosition = filtering && presentation.position != nil
            ? .init(id: filteredID, start: filteredStart, completeLength: max(0, completeLength - 1)) : nil
        return presentation
    }

    private mutating func update(_ output: String, id: UUID, offset: Int, mode: PodLogTimestampMode, matchNewRecords: Bool) {
        let previousCompleteEnd = records.last?.rawEnd ?? rawOffset
        let removed = records.prefix { $0.rawEnd <= offset }
        let sharedStart = removed.last?.rawEnd ?? rawOffset
        let sharedLength = previousCompleteEnd - offset
        let canReuse = rawID == id && self.mode == mode && sharedStart == offset && sharedLength >= 0
            && sharedLength <= output.utf8.count && Self.samePrefix(output, and: raw, after: offset - rawOffset, count: sharedLength)
        if canReuse {
            if let last = removed.last {
                displayStart = last.displayEnd
                if matchNewRecords {
                    for record in removed {
                        for match in record.matches { filteredStart += match.text.utf16.count + 1 }
                    }
                }
                records.removeFirst(removed.count)
            }
        } else {
            resetRecords()
        }

        raw = output
        rawID = id
        rawOffset = offset
        self.mode = mode
        let suffix = output.utf8.dropFirst(canReuse ? sharedLength : 0)
        // LF provides a safe boundary for both CRLF and Unicode content, including an unfinished last record.
        let available = recordLimit - records.count
        let sourceRecords = suffix.split(separator: 10, maxSplits: available + 1, omittingEmptySubsequences: false)
        guard sourceRecords.count <= available + 1 else {
            // Dense output stays readable without retaining a large per-line index for each tab.
            resetRecords()
            partial = mode.display(output)
            presentation.text = partial
            presentation.position = nil
            return
        }
        let text = mode.display(String(decoding: suffix, as: UTF8.self))
        let renderedRecords = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        var rawEnd = canReuse ? previousCompleteEnd : offset
        var displayEnd = records.last?.displayEnd ?? displayStart
        for (source, rendered) in zip(sourceRecords.dropLast(), renderedRecords.dropLast()) {
            let line = String(decoding: rendered, as: UTF8.self) + "\n"
            rawEnd += source.count + 1
            displayEnd += line.utf16.count
            records.append(.init(rawEnd: rawEnd, displayEnd: displayEnd, text: line,
                                 lineCount: line.lazy.filter(\.isNewline).count, matches: matchNewRecords ? matches(in: line) : []))
        }
        partial = renderedRecords.last.map { String(decoding: $0, as: UTF8.self) } ?? ""
        presentation.text = mode == .original ? output : records.map(\.text).joined() + partial
        presentation.position = .init(id: positionID, start: displayStart, completeLength: displayEnd - displayStart)
    }

    private mutating func resetRecords() {
        positionID = UUID()
        displayStart = 0
        filteredID = UUID()
        filteredStart = 0
        records.removeAll()
    }

    private func matches(in text: String) -> [Match] {
        guard let query, !query.term.isEmpty, !query.regex || expression != nil else { return [] }
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated().compactMap { index, line in
            guard !line.isEmpty else { return nil }
            let value = String(line)
            let whole = NSRange(location: 0, length: value.utf16.count)
            var ranges: [NSRange] = []
            if let expression {
                expression.enumerateMatches(in: value, range: whole) { match, _, stop in
                    if let match { ranges.append(match.range) }
                    if query.inverted { stop.pointee = true }
                }
            } else {
                let source = value as NSString
                var start = 0
                while start < whole.length {
                    let range = source.range(of: query.term, options: [.caseInsensitive, .diacriticInsensitive],
                                             range: NSRange(location: start, length: whole.length - start))
                    guard range.location != NSNotFound, range.length > 0 else { break }
                    ranges.append(range)
                    if query.inverted { break }
                    start = NSMaxRange(range)
                }
            }
            guard ranges.isEmpty == query.inverted else { return nil }
            let offset = text.utf16.distance(from: text.utf16.startIndex, to: line.startIndex)
            return .init(line: index, text: value, offset: offset, ranges: query.inverted ? [whole] : ranges)
        }
    }

    private static func samePrefix(_ prefix: String, and previous: String, after offset: Int, count: Int) -> Bool {
        guard offset >= 0 else { return false }
        guard count > 0 else { return true }
        var prefix = prefix
        var previous = previous
        return previous.withUTF8 { left in
            prefix.withUTF8 { right in
                guard let old = left.baseAddress, let latest = right.baseAddress else { return false }
                return memcmp(old.advanced(by: offset), latest, count) == 0
            }
        }
    }
}

enum PodLogConnectionState: Equatable {
    case waiting, connecting, readingPrevious, following
    case stopped, scopeChanged, finished, previousFinished
    case readFailed, permissionDenied, previousUnavailable, interrupted(Int32)

    var running: Bool {
        switch self {
        case .connecting, .readingPrevious, .following: true
        default: false
        }
    }

    var presentation: StudioStatus {
        switch self {
        case .waiting: StudioStatus(title: studioText("等待连接…"), severity: .neutral)
        case .connecting: StudioStatus(title: studioText("正在连接日志…"), severity: .attention)
        case .readingPrevious: StudioStatus(title: studioText("正在读取上次日志…"), severity: .attention)
        case .following: StudioStatus(title: studioText("正在跟踪日志"), severity: .healthy)
        case .stopped: StudioStatus(title: studioText("日志已停止"), severity: .neutral)
        case .scopeChanged: StudioStatus(title: studioText("环境已切换，日志流已停止"), severity: .neutral)
        case .finished: StudioStatus(title: studioText("日志连接已结束"), severity: .neutral)
        case .previousFinished: StudioStatus(title: studioText("上次日志读取完毕"), severity: .healthy)
        case .readFailed: StudioStatus(title: studioText("无法读取日志"), severity: .failure)
        case .permissionDenied: StudioStatus(title: studioText("没有读取日志的权限"), severity: .failure)
        case .previousUnavailable: StudioStatus(title: studioText("没有上次容器日志"), severity: .neutral)
        case .interrupted(let code): StudioStatus(title: studioText("日志连接中断（\(code)）"), severity: .failure)
        }
    }

    static func completion(exitStatus: Int32, previous: Bool, hasOutput: Bool, diagnostics: String) -> Self {
        let lower = diagnostics.lowercased()
        if (exitStatus != 0 || !hasOutput) && (lower.contains("forbidden") || lower.contains("permission denied")) {
            return .permissionDenied
        }
        if exitStatus != 0 {
            return previous && (lower.contains("previous terminated container") || lower.contains("no previous"))
                ? .previousUnavailable : .interrupted(exitStatus)
        }
        return previous ? .previousFinished : .finished
    }
}

enum PodLogLevel: CaseIterable, Hashable {
    case quiet, normal, warning, error

    init?(token: String) {
        switch token.uppercased() {
        case "TRACE", "DEBUG": self = .quiet
        case "INFO": self = .normal
        case "WARN", "WARNING": self = .warning
        case "ERROR", "FATAL": self = .error
        default: return nil
        }
    }
}

struct PodLogStyle {
    let level: PodLogLevel
    let message: NSRange
    let marker: NSRange

    private static let prefix = try! NSRegularExpression(
        pattern: #"^(?:\[[^\]\r\n]+?/[^\]\r\n]+?\] +)?(?:\d{4}-\d{2}-\d{2}T[\d:.]+(?:Z|[+-]\d{2}:\d{2}) +)?"#)
    private static let textLevel = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?)\s+)?\s*(?:\[([a-zA-Z]+)\]|([a-zA-Z]+)(?=\s|:|$))"#)
    private static let jsonFields = ["level", "severity", "severityText", "SeverityText"]

    static func parse(_ line: NSString, needsMarker: Bool = true) -> Self? {
        let lineRange = NSRange(location: 0, length: line.length)
        let lineText = line as String
        let offset = prefix.firstMatch(in: lineText, range: lineRange).map { NSMaxRange($0.range) } ?? 0
        let body = line.substring(from: offset) as NSString
        let bodyRange = NSRange(location: 0, length: body.length)
        let marker: NSRange
        let level: PodLogLevel
        if body.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
            guard let data = (body as String).data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let severity = jsonFields.lazy.compactMap({ object[$0] as? String })
                    .first(where: { PodLogLevel(token: $0) != nil }),
                  let parsed = PodLogLevel(token: severity) else { return nil }
            level = parsed
            marker = (needsMarker ? rootJSONMarker(body, keys: jsonFields, token: severity) : nil) ?? NSRange(location: 0, length: 0)
        } else {
            guard let match = textLevel.firstMatch(in: body as String, range: bodyRange) else { return nil }
            marker = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
            guard let parsed = PodLogLevel(token: body.substring(with: marker)) else { return nil }
            level = parsed
        }
        return Self(level: level, message: NSRange(location: offset, length: body.length),
                    marker: NSRange(location: offset + marker.location, length: marker.length))
    }

    private static let jsonTokens = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)"|[{}\[\]:,]"#)

    private static func rootJSONMarker(_ body: NSString, keys: [String], token: String) -> NSRange? {
        let tokens = jsonTokens.matches(in: body as String, range: NSRange(location: 0, length: body.length))
        var depth = 0
        var isKey = false
        for (index, match) in tokens.enumerated() {
            let value = body.substring(with: match.range)
            switch value {
            case "{", "[": depth += 1; isKey = depth == 1
            case "}", "]": depth -= 1
            case ",": isKey = depth == 1
            case ":":
                isKey = false
            default:
                guard depth == 1, isKey, keys.contains(body.substring(with: match.range(at: 1))),
                      index + 2 < tokens.count,
                      body.substring(with: tokens[index + 1].range) == ":" else { continue }
                let severity = tokens[index + 2].range(at: 1)
                if severity.location != NSNotFound, body.substring(with: severity) == token { return severity }
            }
        }
        return nil
    }
}
