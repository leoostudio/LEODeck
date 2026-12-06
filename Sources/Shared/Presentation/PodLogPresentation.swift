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
