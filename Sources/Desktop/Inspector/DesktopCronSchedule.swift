import Foundation

struct DesktopCronJobTiming: Sendable {
    enum Prediction: Equatable {
        case scheduled(Date), paused, unknownTimeZone, invalidTimeZone, unavailable
    }

    let lastScheduled: Date?
    let activeJobUIDs: Set<String>
    let concurrencyPolicy: String
    let suspended: Bool
    let timeZoneName: String?
    let expression: String
    private let schedule: DesktopCronSchedule?
    private let created: Date?

    init(spec: [String: Any], status: [String: Any], created: String) {
        lastScheduled = Self.timestamp(status["lastScheduleTime"] as? String)
        concurrencyPolicy = spec["concurrencyPolicy"] as? String ?? "Allow"
        let active = status["active"] as? [[String: Any]] ?? []
        activeJobUIDs = Set(active.compactMap { $0["uid"] as? String }.filter { !$0.isEmpty })
        self.created = Self.timestamp(created)
        suspended = spec["suspend"] as? Bool == true
        var expression = (spec["schedule"] as? String ?? "").split(whereSeparator: \.isWhitespace)
        if let first = expression.first, first.hasPrefix("CRON_TZ=") || first.hasPrefix("TZ=") {
            timeZoneName = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init)
            expression.removeFirst()
        } else {
            timeZoneName = (spec["timeZone"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        self.expression = expression.joined(separator: " ")
        schedule = DesktopCronSchedule(self.expression)
    }

    func replacingExpression(_ expression: String, suspended: Bool? = nil) -> Self {
        .init(expression: expression, timing: self, suspended: suspended ?? self.suspended)
    }

    private init(expression: String, timing: Self, suspended: Bool) {
        self.expression = expression
        schedule = DesktopCronSchedule(expression)
        timeZoneName = timing.timeZoneName
        lastScheduled = timing.lastScheduled
        activeJobUIDs = timing.activeJobUIDs
        concurrencyPolicy = timing.concurrencyPolicy
        created = timing.created
        self.suspended = suspended
    }

    static func normalizedExpression(_ expression: String) -> String {
        expression.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func isValidExpression(_ expression: String) -> Bool {
        DesktopCronSchedule(normalizedExpression(expression)) != nil
    }

    func upcoming(after now: Date, limit: Int) -> [Date] {
        var cursor = now
        var dates: [Date] = []
        for _ in 0..<max(0, limit) {
            guard let next = prediction(after: cursor).date, next > cursor else { break }
            dates.append(next)
            cursor = next
        }
        return dates
    }

    func cadenceDescription(language: StudioLanguage) -> String {
        let fields = expression.split(separator: " ")
        guard fields.count == 5, fields[2] == "*", fields[3] == "*" else { return expression }
        if fields.allSatisfy({ $0 == "*" }) { return studioText("每分钟", language: language) }
        if let weekday = Int(fields[4]), (0...6).contains(weekday),
           let minute = Int(fields[0]), (0...59).contains(minute), let hour = Int(fields[1]), (0...23).contains(hour) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = language.locale
            let localizedDay = calendar.weekdaySymbols[weekday]
            let time = String(format: "%02d:%02d", hour, minute)
            return studioText("每逢 \(localizedDay) \(time)", language: language)
        }
        guard fields[4] == "*" else { return expression }
        if fields[0].hasPrefix("*/"), fields[1] == "*", let minutes = Int(fields[0].dropFirst(2)),
           (1...59).contains(minutes), 60.isMultiple(of: minutes) {
            return studioText("每 \(minutes.formatted()) 分钟", language: language)
        }
        if fields[0] == "0", fields[1].hasPrefix("*/"), let hours = Int(fields[1].dropFirst(2)),
           (1...23).contains(hours), 24.isMultiple(of: hours) {
            return studioText("每 \(hours.formatted()) 小时", language: language)
        }
        if fields[1] == "*", let minute = Int(fields[0]), (0...59).contains(minute) {
            return studioText("每小时第 \(minute) 分钟", language: language)
        }
        if let minute = Int(fields[0]), let hour = Int(fields[1]), (0...59).contains(minute), (0...23).contains(hour) {
            let time = String(format: "%02d:%02d", hour, minute)
            return studioText("每天 \(time)", language: language)
        }
        return expression
    }

    var timeZone: TimeZone? {
        if let timeZoneName { return TimeZone(identifier: timeZoneName) }
        return .gmt
    }

    var estimatesInUTC: Bool {
        timeZoneName == nil && schedule?.isCalendarBased == true
    }

    var refreshInterval: TimeInterval { !suspended && schedule?.isCalendarBased == false ? 1 : 60 }

    func prediction(after date: Date) -> Prediction {
        if suspended { return .paused }
        if timeZone == nil { return .invalidTimeZone }
        if estimatesInUTC { return .unknownTimeZone }
        return nextScheduled(after: date).map(Prediction.scheduled) ?? .unavailable
    }

    func nextScheduled(after date: Date) -> Date? {
        guard !suspended, let schedule, let timeZone else { return nil }
        switch schedule {
        case .calendar(let rules):
            return rules.next(after: max(date, lastScheduled ?? created ?? date), in: timeZone)
        case .interval(let delay):
            guard let anchor = lastScheduled ?? created else { return nil }
            let start = floor(anchor.timeIntervalSince1970)
            let elapsed = max(0, date.timeIntervalSince1970 - start)
            let count = floor(elapsed / delay) + 1
            return Date(timeIntervalSince1970: start + count * delay)
        }
    }

    static func timestamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        return (try? Date(value, strategy: .iso8601))
            ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

extension DesktopCronJobTiming.Prediction {
    var date: Date? {
        if case .scheduled(let date) = self { return date }
        return nil
    }

    var unavailableTitle: String {
        switch self {
        case .scheduled: ""
        case .paused: studioText("调度已暂停")
        case .unknownTimeZone: studioText("调度时区未知")
        case .invalidTimeZone: studioText("调度时区无效")
        case .unavailable: studioText("无法计算下次执行时间")
        }
    }
}

struct DesktopBatchDisplayTime {
    let timeZone: TimeZone
    let locale: Locale

    func compact(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone)
            .month(.twoDigits).day(.twoDigits).hour().minute())
    }

    func full(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, timeZone: timeZone)
            .timeZone(.localizedGMT(.long)))
    }
}

private enum DesktopCronSchedule: Sendable {
    case calendar(CalendarRules)
    case interval(TimeInterval)

    private static let macros = [
        "@yearly": "0 0 1 1 *", "@annually": "0 0 1 1 *", "@monthly": "0 0 1 * *",
        "@weekly": "0 0 * * 0", "@daily": "0 0 * * *", "@midnight": "0 0 * * *", "@hourly": "0 * * * *"
    ]
    private static let secondsByUnit: [Substring: Double] = [
        "ns": 1e-9, "us": 1e-6, "µs": 1e-6, "μs": 1e-6, "ms": 1e-3, "s": 1, "m": 60, "h": 3_600
    ]

    init?(_ expression: String) {
        if expression.hasPrefix("@every ") {
            guard let duration = Self.intervalSeconds(expression.dropFirst("@every ".count)) else { return nil }
            self = .interval(duration)
        } else {
            guard let rules = CalendarRules(Self.macros[expression] ?? expression) else { return nil }
            self = .calendar(rules)
        }
    }

    var isCalendarBased: Bool {
        if case .calendar = self { return true }
        return false
    }

    private static func intervalSeconds(_ duration: Substring) -> TimeInterval? {
        let durationPart = #/([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(ns|us|µs|μs|ms|s|m|h)/#
        let negative = duration.hasPrefix("-")
        var rest = duration.hasPrefix("+") || negative ? duration.dropFirst() : duration
        if rest == "0" { return 1 }
        guard !rest.isEmpty else { return nil }
        var seconds: TimeInterval = 0
        while !rest.isEmpty {
            guard let part = rest.prefixMatch(of: durationPart),
                  let value = Double(part.1), let unit = secondsByUnit[part.2] else { return nil }
            seconds += value * unit
            rest = rest[part.range.upperBound...]
        }
        guard seconds < 9_223_372_036.855 else { return nil }
        return negative ? 1 : max(1, floor(seconds))
    }

    struct CalendarRules: Sendable {
        private static let monthNames = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        private static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        private let minute: Field
        private let hour: Field
        private let day: Field
        private let month: Field
        private let weekday: Field

        init?(_ expression: String) {
            let fields = expression.split(whereSeparator: \.isWhitespace)
            guard fields.count == 5,
                  let minute = Field(fields[0], bounds: 0...59),
                  let hour = Field(fields[1], bounds: 0...23),
                  let day = Field(fields[2], bounds: 1...31),
                  let month = Field(fields[3], bounds: 1...12, names: Self.monthNames),
                  let weekday = Field(fields[4], bounds: 0...6, names: Self.weekdayNames) else { return nil }
            self.minute = minute
            self.hour = hour
            self.day = day
            self.month = month
            self.weekday = weekday
        }

        func next(after date: Date, in zone: TimeZone) -> Date? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard var candidate = calendar.dateInterval(of: .minute, for: date)?.end else { return nil }
            let lastYear = calendar.component(.year, from: candidate) + 5
            while calendar.component(.year, from: candidate) <= lastYear,
                  let dayInterval = calendar.dateInterval(of: .day, for: candidate) {
                if matchesDay(candidate, in: calendar) {
                    // Traverse real minutes so missing and repeated local times follow DST transitions.
                    while candidate < dayInterval.end {
                        let components = calendar.dateComponents([.hour, .minute], from: candidate)
                        if let h = components.hour, let m = components.minute,
                           hour.values.contains(h), minute.values.contains(m) { return candidate }
                        candidate += 60
                    }
                }
                candidate = dayInterval.end
            }
            return nil
        }

        private func matchesDay(_ date: Date, in calendar: Calendar) -> Bool {
            let components = calendar.dateComponents([.day, .month, .weekday], from: date)
            guard let m = components.month, month.values.contains(m),
                  let d = components.day, let w = components.weekday else { return false }
            let dayMatches = day.values.contains(d)
            let weekdayMatches = weekday.values.contains(w - 1)
            return day.wildcard || weekday.wildcard ? dayMatches && weekdayMatches : dayMatches || weekdayMatches
        }
    }

    private struct Field: Sendable {
        let values: Set<Int>
        let wildcard: Bool

        init?(_ text: Substring, bounds: ClosedRange<Int>, names: [String] = []) {
            var values = Set<Int>()
            var wildcard = false
            for item in text.split(separator: ",", omittingEmptySubsequences: false) {
                let stepParts = item.split(separator: "/", omittingEmptySubsequences: false)
                guard let range = stepParts.first, stepParts.count <= 2,
                      let step = stepParts.count == 2 ? Int(stepParts[1]) : 1, step > 0 else { return nil }
                let limits = range.split(separator: "-", omittingEmptySubsequences: false)
                let lower: Int
                let upper: Int
                if range == "*" || range == "?" {
                    lower = bounds.lowerBound
                    upper = bounds.upperBound
                    wildcard = wildcard || step == 1
                } else if let first = limits.first, let start = Self.number(first, bounds: bounds, names: names),
                          limits.count <= 2 {
                    lower = start
                    if limits.count == 2 {
                        guard let end = Self.number(limits[1], bounds: bounds, names: names), start <= end else { return nil }
                        upper = end
                    } else {
                        upper = stepParts.count == 2 ? bounds.upperBound : start
                    }
                } else {
                    return nil
                }
                // Cap the stride to the field width to keep any valid oversized step safe.
                values.formUnion(stride(from: lower, through: upper, by: min(step, bounds.count)))
            }
            guard !values.isEmpty else { return nil }
            self.values = values
            self.wildcard = wildcard
        }

        private static func number(_ text: Substring, bounds: ClosedRange<Int>, names: [String]) -> Int? {
            if let index = names.firstIndex(of: text.lowercased()) { return bounds.lowerBound + index }
            return Int(text).flatMap { bounds.contains($0) ? $0 : nil }
        }
    }
}
