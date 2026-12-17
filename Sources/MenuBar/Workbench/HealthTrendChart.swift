import SwiftUI

/// One time window for the graph, cursor and labels. History keeps at most one sample per minute.
private struct TrendWindow {
    let points: ArraySlice<HealthSample>
    let start: Date
    let end: Date
    let gap: TimeInterval
    let minimum: Int
    let maximum: Int

    init?(_ samples: [HealthSample], hours: Int, gap: TimeInterval, now: Date = .now) {
        let cutoff = now.addingTimeInterval(-Double(hours) * 3600)
        var visible = samples.suffix(hours * 60 + 1).drop { $0.date < cutoff }
        guard let first = visible.first else { return nil }
        var low = first.ready, high = first.ready
        var previous = first.date
        for sample in visible {
            // A borrowed Watch may have been confirmed before our last local sample.
            if sample.date < previous || sample.date > now {
                visible = visible.filter { cutoff...now ~= $0.date }.sorted { $0.date < $1.date }[...]
                guard let first = visible.first else { return nil }
                low = visible.lazy.map(\.ready).min() ?? first.ready
                high = visible.lazy.map(\.ready).max() ?? first.ready
                break
            }
            low = min(low, sample.ready)
            high = max(high, sample.ready)
            previous = sample.date
        }
        points = visible
        start = cutoff
        end = now
        self.gap = gap
        minimum = low
        maximum = high
    }

    func position(_ sample: HealthSample, in size: CGSize) -> CGPoint {
        let fraction = sample.date.timeIntervalSince(start) / end.timeIntervalSince(start)
        let level = maximum == minimum ? 0.5 : Double(maximum - sample.ready) / Double(maximum - minimum)
        return CGPoint(x: 4 + max(1, size.width - 8) * fraction, y: 4 + max(1, size.height - 8) * level)
    }

    func nearest(to x: CGFloat, width: CGFloat) -> HealthSample? {
        let secondsPerPoint = end.timeIntervalSince(start) / max(1, width - 8)
        let date = start.addingTimeInterval((x - 4) * secondsPerPoint)
        var lo = points.startIndex, hi = points.endIndex
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        let left = points[max(points.startIndex, lo - 1)]
        let right = points[min(points.endIndex - 1, lo)]
        let nearest = abs(left.date.timeIntervalSince(date)) <= abs(right.date.timeIntervalSince(date)) ? left : right
        if left.date != right.date && right.joins(left, fallbackGap: gap) { return nearest }
        // Only snap to an isolated dot at its actual position, never across a collection gap.
        let tolerance = min(gap / 2, 4 * secondsPerPoint)
        return abs(nearest.date.timeIntervalSince(date)) <= tolerance ? nearest : nil
    }
}

/// One representative per visual cluster. Keep its actual onset, never a bucket midpoint.
/// The number of buckets is bounded by the chart width even during a rollout.
struct TrendIncidentMarkers {
    struct Marker {
        let alert: HealthAlert
        let x: CGFloat
        let count: Int
        let span: ClosedRange<Date>

        private var priority: Int {
            switch alert.stage {
            case .active: 3
            case .recovered: 2
            case .muted: 1
            case .observing: 0
            }
        }

        func precedes(_ other: Marker) -> Bool {
            if priority != other.priority { return priority > other.priority }
            if alert.severity != other.alert.severity { return alert.severity.rawValue > other.alert.severity.rawValue }
            if alert.since != other.alert.since { return alert.since > other.alert.since }
            return alert.id < other.alert.id
        }

        func merging(_ other: Marker) -> Marker {
            let chosen = precedes(other) ? self : other
            let earliest = min(span.lowerBound, other.span.lowerBound)
            let latest = max(span.upperBound, other.span.upperBound)
            return Marker(alert: chosen.alert, x: chosen.x, count: count + other.count, span: earliest...latest)
        }

        func color(_ palette: WorkbenchPalette) -> Color {
            switch alert.stage {
            case .recovered: palette.positive
            case .muted: palette.muted
            case .observing: palette.warning
            case .active: palette.color(for: alert.severity)
            }
        }
    }

    let markers: [Marker]
    let total: Int
    let primary: Marker?
    private let byID: [String: Marker]

    init(_ incidents: [HealthAlert], start: Date, end: Date, width: CGFloat, compact: Bool = false) {
        let spacing: CGFloat = compact ? 8 : 12
        let diameter: CGFloat = compact ? 5 : 8
        let duration = end.timeIntervalSince(start)
        var buckets: [Int: Marker] = [:]
        var count = 0
        for alert in incidents where duration > 0 && start <= alert.since && alert.since <= end {
            let x = 4 + max(1, width - 8) * alert.since.timeIntervalSince(start) / duration
            let marker = Marker(alert: alert, x: x, count: 1, span: alert.since...alert.since)
            let index = Int(x / spacing)
            buckets[index] = buckets[index]?.merging(marker) ?? marker
            count += 1
        }
        var visible: [Marker] = []
        for next in buckets.values.sorted(by: { $0.x < $1.x }) {
            // Only coalesce overlapping glyphs across bucket edges. Using the entire
            // spacing here can cascade a dense run into one misleading marker.
            if let last = visible.last, next.x - last.x < diameter {
                visible[visible.count - 1] = last.merging(next)
            } else {
                visible.append(next)
            }
        }
        markers = visible
        total = count
        primary = visible.min { $0.precedes($1) }
        byID = compact ? [:] : Dictionary(visible.map { ($0.alert.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func matching(_ alert: HealthAlert) -> Marker? {
        guard let current = byID[alert.id], current.alert.since == alert.since,
              current.alert.resource == alert.resource else { return nil }
        return current
    }

    func nearest(to x: CGFloat) -> Marker? {
        guard !markers.isEmpty else { return nil }
        var lo = 0, hi = markers.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if markers[mid].x < x { lo = mid + 1 } else { hi = mid }
        }
        let left = markers[max(0, lo - 1)], right = markers[min(markers.count - 1, lo)]
        let candidate = abs(left.x - x) <= abs(right.x - x) ? left : right
        return abs(candidate.x - x) <= 6 ? candidate : nil
    }
}

struct HealthTrendChart: View {
    let samples: [HealthSample]
    let hours: Int
    let tint: Color
    var compact = false
    let gap: TimeInterval
    var incidents: [HealthAlert] = []
    var onSelect: ((TrendIncidentMarkers.Marker) -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    private var graphHeight: CGFloat { compact ? 41 : 110 }

    var body: some View {
        if let window = TrendWindow(samples, hours: hours, gap: gap) {
            let marked = incidents.contains { window.start...window.end ~= $0.since }
            let inset: CGFloat = marked ? (compact ? 7 : 11) : 0
            GeometryReader { geometry in
                let events = TrendIncidentMarkers(incidents, start: window.start, end: window.end,
                                                  width: geometry.size.width, compact: compact)
                ZStack(alignment: .top) {
                    graph(window)
                        .frame(height: graphHeight - inset)
                        .padding(.top, inset)
                        .accessibilityLabel(studioText("就绪趋势，最低 \(window.minimum)，最高 \(window.maximum)"))
                    if marked {
                        timeline(events)
                            .frame(height: graphHeight)
                            .accessibilityLabel(studioText("首次发现 \(events.total) 组异常"))
                    }
                    if window.points.count == 1 {
                        Text(studioText("等待更多样本"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .frame(height: graphHeight, alignment: .bottom)
                    }
                    if !compact {
                        TrendCursor(window: window, events: events, tint: tint, height: graphHeight,
                                    inset: inset, onSelect: onSelect)
                            .id(hours)
                    }
                }
            }
            .frame(height: graphHeight + (compact ? 0 : (marked ? 45 : 20)))
        } else {
            Text(studioText("暂无趋势")).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: graphHeight)
        }
    }

    private func timeline(_ events: TrendIncidentMarkers) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        return Canvas { context, size in
            let radius: CGFloat = compact ? 2.5 : 4
            for marker in events.markers {
                let color = marker.color(palette)
                var flag = Path()
                flag.move(to: CGPoint(x: marker.x - radius, y: 1))
                flag.addLine(to: CGPoint(x: marker.x + radius, y: 1))
                flag.addLine(to: CGPoint(x: marker.x, y: radius * 2))
                flag.closeSubpath()
                if marker.alert.stage == .observing {
                    context.stroke(flag, with: .color(color), lineWidth: 1)
                } else {
                    context.fill(flag, with: .color(color))
                }
                if !compact && events.markers.count <= 12 {
                    var line = Path()
                    line.move(to: CGPoint(x: marker.x, y: 10))
                    line.addLine(to: CGPoint(x: marker.x, y: size.height))
                    context.stroke(line, with: .color(color.opacity(0.45)),
                                   style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }
            }
        }
    }

    private func graph(_ window: TrendWindow) -> some View {
        Canvas { context, size in
            var guides = Path()
            for y in [4, size.height / 2, size.height - 4] {
                guides.move(to: CGPoint(x: 4, y: y))
                guides.addLine(to: CGPoint(x: size.width - 4, y: y))
            }
            context.stroke(guides, with: .color(.secondary.opacity(0.24)),
                           style: StrokeStyle(lineWidth: 0.6, dash: [2, 3]))
            var line = Path(), fill = Path(), dots = Path()
            var runStart = CGPoint.zero
            let points = window.points
            for index in points.indices {
                let sample = points[index]
                let point = window.position(sample, in: size)
                if index > points.startIndex, sample.joins(points[index - 1], fallbackGap: window.gap) {
                    // A constant run needs just one horizontal segment, even over 24 hours.
                    if sample.ready == points[index - 1].ready, index + 1 < points.endIndex,
                       points[index + 1].joins(sample, fallbackGap: window.gap) { continue }
                    line.addLine(to: CGPoint(x: point.x, y: runStart.y))
                    line.addLine(to: point)
                    fill.addRect(CGRect(x: runStart.x, y: runStart.y, width: point.x - runStart.x,
                                        height: size.height - runStart.y))
                } else {
                    line.move(to: point)
                    dots.addEllipse(in: CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3))
                }
                runStart = point
            }
            context.fill(fill, with: .linearGradient(Gradient(colors: [tint.opacity(0.18), tint.opacity(0.02)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .color(tint), lineWidth: 1.6)
            if let latest = window.points.last {
                let point = window.position(latest, in: size)
                dots.addEllipse(in: CGRect(x: point.x - 2.8, y: point.y - 2.8, width: 5.6, height: 5.6))
            }
            context.fill(dots, with: .color(tint))
        }
    }
}

/// Keep pointer changes outside the chart so they don't rebuild the time window or redraw its line.
private struct TrendCursor: View {
    let window: TrendWindow
    let events: TrendIncidentMarkers
    let tint: Color
    let height: CGFloat
    let inset: CGFloat
    let onSelect: ((TrendIncidentMarkers.Marker) -> Void)?
    @Environment(\.colorScheme) private var scheme
    @State private var hoverX: CGFloat?
    @State private var inspected: HealthAlert?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let selected = hoverX.flatMap { window.nearest(to: $0, width: width) }
            let marker = inspected == nil ? events.primary : inspected.flatMap(events.matching)
            VStack(spacing: 4) {
                Color.clear.frame(height: height)
                    .overlay {
                        if let marker {
                            Rectangle().fill(marker.color(WorkbenchPalette(scheme: scheme)).opacity(0.55))
                                .frame(width: 1, height: height - inset)
                                .position(x: marker.x, y: (height + inset) / 2)
                        }
                        if let selected {
                            let point = window.position(selected, in: CGSize(width: width, height: height - inset))
                            Rectangle().fill(tint.opacity(0.35)).frame(width: 1, height: height - inset)
                                .position(x: point.x, y: (height + inset) / 2)
                            Circle().fill(tint).frame(width: 6, height: 6).position(x: point.x, y: point.y + inset)
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case let .active(location) = phase {
                            hoverX = location.x
                            // Only the flag rail changes selection. A diagonal move toward
                            // the caption can cross several unrelated vertical guides.
                            if location.y <= inset + 10, let hit = events.nearest(to: location.x) {
                                inspected = hit.alert
                            }
                        } else {
                            // Leaving the plot for the detail button must keep the chosen incident.
                            hoverX = nil
                        }
                    }
                    .onTapGesture(coordinateSpace: .local) { location in
                        if location.y <= inset + 10 || events.markers.count <= 12,
                           let hit = events.nearest(to: location.x) { onSelect?(hit) }
                    }
                HStack {
                    Text(window.start, style: .time)
                    Spacer(minLength: 3)
                    if let selected {
                        Text(selected.date, style: .time)
                        Text(studioText("就绪 \(selected.ready) / \(selected.total)"))
                    } else {
                        Text(studioText("最低 \(window.minimum) · 最高 \(window.maximum)"))
                    }
                    Spacer(minLength: 3)
                    Text(window.end, style: .time)
                }
                .foregroundStyle(.secondary).minimumScaleFactor(0.8)
                if let marker {
                    Group {
                        if let onSelect {
                            Button { onSelect(marker) } label: { caption(marker) }
                                .buttonStyle(.plain)
                                #if DESKTOP_GUI_REGRESSION
                                .background { DesktopGUIRegression.probe(.trendIncident, message: marker.alert.id) }
                                #endif
                        } else {
                            caption(marker)
                        }
                    }
                    .accessibilityAdjustableAction { direction in
                        guard let i = events.markers.firstIndex(where: { $0.x == marker.x }) else { return }
                        let next = direction == .increment ? i + 1 : i - 1
                        if events.markers.indices.contains(next) { inspected = events.markers[next].alert }
                    }
                } else if !events.markers.isEmpty {
                    Button(studioText("资源已变化")) { inspected = nil }.buttonStyle(.link)
                }
            }
            .font(.caption).monospacedDigit().lineLimit(1)
        }
    }

    private func caption(_ marker: TrendIncidentMarkers.Marker) -> some View {
        let alert = marker.alert
        let color = marker.color(WorkbenchPalette(scheme: scheme))
        return HStack(spacing: 5) {
            Image(systemName: "arrowtriangle.down.fill").foregroundStyle(color).font(.system(size: 8))
            Text(studioText("首次发现")).foregroundStyle(.secondary)
            Text(alert.since, format: .dateTime.hour().minute().second())
            Text(alert.reason).foregroundStyle(color)
            Text(alert.displayName).truncationMode(.middle).layoutPriority(-1)
            Spacer(minLength: 0)
            if marker.count > 1 { Text(studioText("另 \(marker.count - 1) 组")).foregroundStyle(.secondary) }
            if onSelect != nil { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
        }
        .frame(height: 21)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .help(alert.displayName + " · " + alert.reason)
    }
}
