import Charts
import SwiftUI

struct DesktopCommandHistory: View {
    private typealias Entry = CommandHistory.Entry
    private typealias Status = CommandHistory.Status

    let findRequest: Int
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @State private var entries: [Entry] = []
    @State private var now = Date.now
    @State private var loading = true
    @State private var storageIssue = false
    @State private var range = CommandHistory.Range.day
    @State private var category: CommandHistory.Category?
    @State private var status: Status?
    @State private var context: String?
    @State private var includeBackground = false
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var selectedBucket: Int?
    @State private var selection: UUID?
    @State private var order = [KeyPathComparator(\Entry.startedAt, order: .reverse)]

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        let filtered = filteredEntries
        let buckets = CommandHistory.buckets(filtered, range: range, ending: now)
        let bucket = selectedBucket.flatMap { buckets.indices.contains($0) ? buckets[$0] : nil }
        let detail = filtered.filter { entry in
            bucket?.contains(entry.startedAt) ?? true
        }.sorted(using: order)
        let selected = selection.flatMap { id in detail.first { $0.id == id } }

        VStack(alignment: .leading, spacing: 9) {
            header
            filters
            if storageIssue {
                Label(studioText("部分命令记录无法读取或保存。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
            }
            summary(filtered)
            charts(buckets)
            HStack {
                Text(studioText("执行明细")).font(.headline)
                Text(detail.count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 4)
                if let bucket {
                    Button {
                        selectedBucket = nil
                    } label: {
                        Label(intervalLabel(bucket.interval), systemImage: "xmark.circle")
                    }
                    .font(.caption)
                    .accessibilityLabel(studioText("清除时段筛选"))
                    .accessibilityIdentifier("desktopCommandHistoryClearBucket")
                }
            }
            HStack(alignment: .top, spacing: 0) {
                records(detail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let selected {
                    Divider().padding(.leading, 8)
                    inspector(selected)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("desktopCommandHistoryPage")
        .task { await observeHistory() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                now = .now
            }
        }
        .onChange(of: range) { selectedBucket = nil }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: selected != nil) { if selected == nil { selection = nil } }
    }

    private var filteredEntries: [Entry] {
        let start = now.addingTimeInterval(-range.seconds)
        let query = search.trimmed
        return entries.filter { entry in
            entry.startedAt >= start && entry.startedAt <= now &&
                (includeBackground || entry.source != .backgroundRefresh) &&
                (category == nil || entry.metadata.category == category) &&
                (status == nil || entry.status == status) &&
                (context == nil || context == contextKey(entry)) &&
                (query.isEmpty || entry.metadata.summary.localizedStandardContains(query) ||
                 target(entry).localizedStandardContains(query))
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(studioText("命令执行记录")).font(.title2.weight(.semibold))
            Spacer(minLength: 4)
            Picker(studioText("时间范围"), selection: $range) {
                ForEach(CommandHistory.Range.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button(studioText("返回"), action: close)
                .accessibilityIdentifier("desktopCommandHistoryBack")
        }
    }

    private var filters: some View {
        let contexts = Set(entries.compactMap(\.metadata.context)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return HStack(spacing: 7) {
            TextField(studioText("搜索命令或命名空间"), text: $search)
                .focused($searchFocused)
                .accessibilityIdentifier("desktopCommandHistorySearch")
            Picker("Context", selection: $context) {
                Text(studioText("全部 Context")).tag(nil as String?)
                Text(studioText("本机")).tag(Optional(""))
                ForEach(contexts, id: \.self) { Text($0).tag(Optional($0)) }
                if let context, !context.isEmpty, !contexts.contains(context) { Text(context).tag(Optional(context)) }
            }
            .labelsHidden()
            Picker(studioText("分类"), selection: $category) {
                Text(studioText("全部分类")).tag(nil as CommandHistory.Category?)
                ForEach(CommandHistory.Category.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .labelsHidden()
            Picker(studioText("状态"), selection: $status) {
                Text(studioText("全部状态")).tag(nil as Status?)
                ForEach(Status.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .labelsHidden()
            Toggle(studioText("含后台"), isOn: $includeBackground).fixedSize()
                .accessibilityIdentifier("desktopCommandHistoryIncludeBackground")
        }
    }

    private func summary(_ entries: [Entry]) -> some View {
        let errors = entries.count { [.failed, .launchFailed, .timeout].contains($0.status) }
        let successes = entries.filter { $0.status == .success }.map(\.duration)
        return HStack(spacing: 0) {
            metric(studioText("命令总数"), value: entries.count.formatted())
            Divider().frame(height: 28)
            metric(studioText("失败与超时"), value: errors.formatted(),
                   tint: errors == 0 ? .primary : palette.critical)
            Divider().frame(height: 28)
            metric(studioText("P95 执行耗时"), value: CommandHistory.p95(successes).map(durationText) ?? "—")
        }
        .padding(.vertical, 4)
        .background(palette.well.opacity(0.6), in: .rect(cornerRadius: 6))
    }

    private func metric(_ label: String, value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.medium)).foregroundStyle(tint).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }

    private func charts(_ buckets: [CommandHistory.Bucket]) -> some View {
        HStack(alignment: .top, spacing: 13) {
            chartPanel(studioText("执行量与状态"), unit: studioText("次")) {
                makeChart(buckets, kind: .volume)
                ViewThatFits(in: .horizontal) {
                    legend(Status.allCases)
                    VStack(alignment: .leading, spacing: 3) {
                        legend(Array(Status.allCases.prefix(3)))
                        legend(Array(Status.allCases.dropFirst(3)))
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            chartPanel(studioText("P95 耗时趋势"), unit: studioText("秒")) {
                makeChart(buckets, kind: .latency)
                Text(studioText("每时段至少 20 次成功")).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func legend(_ statuses: [Status]) -> some View {
        HStack(spacing: 7) {
            ForEach(statuses) { status in
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2).fill(color(status)).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(status.title).fixedSize()
                }
            }
        }
    }

    private func chartPanel<Content: View>(_ title: String, unit: String,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private enum ChartKind { case volume, latency }

    private struct Segment: Identifiable {
        let status: Status
        let bottom: Int
        let top: Int
        var id: Status { status }
    }

    private struct LatencyPoint: Identifiable {
        let id: Int
        let duration: TimeInterval
        let series: Int
    }

    private func segments(_ bucket: CommandHistory.Bucket) -> [Segment] {
        var bottom = 0
        return Status.allCases.compactMap { status in
            guard let count = bucket.counts[status], count > 0 else { return nil }
            let segment = Segment(status: status, bottom: bottom, top: bottom + count)
            bottom += count
            return segment
        }
    }

    private func latencyPoints(_ buckets: [CommandHistory.Bucket]) -> [LatencyPoint] {
        var series = 0
        return buckets.compactMap { bucket in
            guard let duration = bucket.p95 else { series += 1; return nil }
            return LatencyPoint(id: bucket.id, duration: duration, series: series)
        }
    }

    private func makeChart(_ buckets: [CommandHistory.Bucket], kind: ChartKind) -> some View {
        let points = kind == .latency ? latencyPoints(buckets) : []
        let upperBound = kind == .volume ? max(1, Double(buckets.map(\.count).max() ?? 0))
            : max(0.1, points.map(\.duration).max() ?? 0)
        let xTicks = buckets.filter { $0.id.isMultiple(of: 2) }.map { Double($0.id) + 0.5 }
        return Chart {
            if let selectedBucket {
                RectangleMark(xStart: .value("Start", Double(selectedBucket)),
                              xEnd: .value("End", Double(selectedBucket) + 1))
                    .foregroundStyle(palette.reference.opacity(0.12))
                    .accessibilityHidden(true)
            }
            if kind == .volume {
                ForEach(buckets) { bucket in
                    ForEach(segments(bucket)) { segment in
                        RectangleMark(xStart: .value("Start", Double(bucket.id) + 0.22),
                                      xEnd: .value("End", Double(bucket.id) + 0.78),
                                      yStart: .value("Count", Double(segment.bottom)),
                                      yEnd: .value("Count", Double(segment.top)))
                            .foregroundStyle(color(segment.status))
                    }
                }
            } else {
                ForEach(points) { point in
                    LineMark(x: .value("Time", Double(point.id) + 0.5), y: .value("P95", point.duration),
                             series: .value("Series", point.series))
                        .foregroundStyle(palette.reference)
                    PointMark(x: .value("Time", Double(point.id) + 0.5), y: .value("P95", point.duration))
                        .foregroundStyle(palette.reference)
                        .symbolSize(16)
                }
            }
        }
        .chartXScale(domain: 0...Double(buckets.count), range: .plotDimension(padding: 0))
        .chartYScale(domain: 0...upperBound)
        .chartXAxis {
            AxisMarks(values: xTicks) { value in
                if let x = value.as(Double.self), buckets.indices.contains(Int(x)) {
                    let start = buckets[Int(x)].interval.start
                    AxisValueLabel(anchor: .top) {
                        Text(range == .week ? start.formatted(.dateTime.month(.twoDigits).day(.twoDigits).locale(locale))
                             : start.formatted(.dateTime.hour().minute().locale(locale)))
                        .font(.caption2)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                if let number = value.as(Double.self), kind == .latency || number.rounded() == number {
                    AxisGridLine()
                    AxisValueLabel(anchor: .trailing) {
                        Text(number.formatted(.number.precision(.fractionLength(0...2)))).font(.caption2)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    HStack(spacing: 0) {
                        ForEach(buckets) { bucket in
                            let label = bucketLabel(bucket, kind: kind)
                            Button {
                                selectedBucket = selectedBucket == bucket.id ? nil : bucket.id
                            } label: {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(label)
                            .accessibilityLabel(label)
                            .accessibilityAddTraits(selectedBucket == bucket.id ? .isSelected : [])
                            .accessibilityIdentifier("desktopCommandHistory-\(kind)-\(bucket.id)")
                        }
                    }
                    .frame(width: plot.width, height: plot.height)
                    .offset(x: plot.minX, y: plot.minY)
                }
            }
        }
        .frame(height: 94)
    }

    private func bucketLabel(_ bucket: CommandHistory.Bucket, kind: ChartKind) -> String {
        let detail = switch kind {
        case .volume:
            Status.allCases.map { $0.title + " " + (bucket.counts[$0] ?? 0).formatted() }.joined(separator: " · ")
        case .latency:
            bucket.p95.map { "P95 " + durationText($0) } ?? studioText("样本不足")
        }
        return intervalLabel(bucket.interval) + " · " + detail
    }

    private func records(_ entries: [Entry]) -> some View {
        Table(entries, selection: $selection, sortOrder: $order) {
            TableColumn(studioText("开始时间"), value: \.startedAt) { entry in
                Text(entry.startedAt.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().locale(locale)))
                    .font(.caption).monospacedDigit()
            }
            .width(min: 72, ideal: 106)
            TableColumn(studioText("命令")) { entry in
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.metadata.summary).font(.system(.callout, design: .monospaced)).lineLimit(1)
                    Text(target(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(entry.metadata.summary + "\n" + target(entry))
            }
            .width(min: 100, ideal: 280)
            TableColumn(studioText("分类")) { entry in Text(entry.metadata.category.title).lineLimit(1) }
                .width(min: 56, ideal: 90)
            TableColumn(studioText("执行耗时"), value: \.duration) { entry in
                Text(durationText(entry.duration)).monospacedDigit()
            }
            .width(min: 59, ideal: 78)
            TableColumn(studioText("状态")) { entry in statusLabel(entry.status) }
                .width(min: 59, ideal: 92)
        }
        .accessibilityIdentifier("desktopCommandHistoryTable")
        .overlay {
            if loading {
                ProgressView().controlSize(.small).allowsHitTesting(false)
            } else if entries.isEmpty {
                Text(studioText("没有符合条件的命令记录")).foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
    }

    private func inspector(_ entry: Entry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(studioText("命令详情")).font(.headline)
                    Spacer()
                    Button { selection = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(studioText("关闭"))
                }
                Text(entry.metadata.summary)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                statusLabel(entry.status)
                let timestamp = Date.FormatStyle().year().month().day().hour().minute().second().timeZone().locale(locale)
                field(studioText("开始时间"), entry.startedAt.formatted(timestamp))
                field(studioText("执行耗时"), durationText(entry.duration))
                field(studioText("执行目标"), target(entry))
                field(studioText("分类"), entry.metadata.category.title)
                field(studioText("来源"), entry.source.title)
                field(studioText("退出码"), entry.exitCode.map { String($0) } ?? "—")
                Divider()
                Text(entry.diagnosis.title).font(.caption).textSelection(.enabled)
            }
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 200)
        .accessibilityIdentifier("desktopCommandHistoryDetail")
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
        .font(.caption)
    }

    private func statusLabel(_ status: Status) -> some View {
        let symbol = switch status {
        case .success: "checkmark.circle"
        case .failed: "xmark.circle"
        case .timeout: "clock"
        case .cancelled: "minus.circle"
        case .launchFailed: "exclamationmark.circle"
        }
        return Label(status.title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(color(status))
            .lineLimit(1)
    }

    private func color(_ status: Status) -> Color {
        switch status {
        case .success: palette.positive
        case .failed: palette.critical
        case .timeout: palette.warning
        case .cancelled: palette.muted
        case .launchFailed: palette.configuration
        }
    }

    private func contextKey(_ entry: Entry) -> String { entry.metadata.context ?? "" }

    private func target(_ entry: Entry) -> String {
        [entry.metadata.context, entry.metadata.scope.title].compactMap { $0 }.joined(separator: " / ")
    }

    private func durationText(_ duration: TimeInterval) -> String {
        if duration < 1 { return (duration * 1000).formatted(.number.precision(.fractionLength(0))) + " ms" }
        return duration.formatted(.number.precision(.fractionLength(0...2))) + " s"
    }

    private func intervalLabel(_ interval: DateInterval) -> String {
        let format = Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour().minute().locale(locale)
        return interval.start.formatted(format) + " – " + interval.end.formatted(format)
    }

    private func observeHistory() async {
        guard let store = CommandHistory.store else { loading = false; return }
        for await _ in await store.updates() {
            guard !Task.isCancelled else { return }
            do {
                let snapshot = try await store.entries()
                guard !Task.isCancelled else { return }
                entries = snapshot
                storageIssue = await store.writeFailed
            } catch {
                storageIssue = true
            }
            now = .now
            loading = false
        }
    }
}
