import Charts
import SwiftUI

struct DesktopCommandHistory: View {
    private typealias Entry = CommandHistory.Entry
    private typealias Status = CommandHistory.Status

    private enum Typography {
        static let sectionTitle = Font.headline.weight(.semibold)
        static let content = Font.callout
        static let code = Font.system(.callout, design: .monospaced)
        static let metadata = Font.caption
    }

    let findRequest: Int
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @State private var entries: [Entry] = []
    @State private var now = Date.now
    @State private var loading = true
    @State private var storageIssue = false
    @State private var storageReadIssue: DesktopInspectorGuidanceState?
    @State private var range = CommandHistory.Range.day
    @State private var category: CommandHistory.Category?
    @State private var status: Status?
    @State private var tool: CommandHistory.Tool?
    @State private var context: String?
    @State private var includeBackground = true
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var selectedBucket: Int?
    @State private var selection: UUID?
    @State private var order = [KeyPathComparator(\Entry.startedAt, order: .reverse)]

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var guide: DesktopInspectorGuidance {
        .init(title: studioText("选择命令记录"), icon: "clock.arrow.circlepath",
              what: studioText("命令历史汇总工作台执行的操作和后台读取。"),
              can: studioText("按条件查找记录，查看执行目标、耗时、状态和诊断。"),
              start: studioText("选择一条记录查看执行详情。"))
    }

    init(findRequest: Int, filter: CommandHistory.Filter?, close: @escaping () -> Void) {
        self.findRequest = findRequest
        self.close = close
        let filter = filter ?? .init()
        _range = State(initialValue: filter.range)
        _tool = State(initialValue: filter.tool)
        _status = State(initialValue: filter.status)
        _context = State(initialValue: filter.context)
        _includeBackground = State(initialValue: filter.includeBackground)
    }

    var body: some View {
        let filtered = filteredEntries
        let buckets = CommandHistory.buckets(filtered, range: range, ending: now)
        let bucket = selectedBucket.flatMap { buckets.indices.contains($0) ? buckets[$0] : nil }
        let detail = filtered.filter { entry in
            bucket?.contains(entry.startedAt) ?? true
        }.sorted(using: order)
        let selected = selection.flatMap { id in detail.first { $0.id == id } }

        GeometryReader { page in
            let compactHeight = page.size.height < 480
            let sectionSpacing: CGFloat = compactHeight ? 9 : 14
            let horizontalPadding: CGFloat = 16
            VStack(alignment: .leading, spacing: sectionSpacing) {
                VStack(alignment: .leading, spacing: compactHeight ? 6 : 8) {
                    header
                    filters(width: page.size.width - 2 * horizontalPadding)
                }
                if storageIssue && !entries.isEmpty {
                    Label(studioText("部分命令记录无法读取或保存。"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning)
                }
                summary(bucket == nil ? filtered : detail, compact: compactHeight)
                GeometryReader { available in
                    VStack(alignment: .leading, spacing: sectionSpacing) {
                        charts(buckets, height: chartHeight(available.size.height, compact: compactHeight))
                        results(detail, selected: selected, bucket: bucket,
                                width: available.size.width, compact: compactHeight)
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, compactHeight ? 8 : 14)
        }
        .font(Typography.content)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("desktopCommandHistoryPage")
        .task { await observeHistory() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if selectedBucket == nil { now = .now }
            }
        }
        .onChange(of: range) { selectedBucket = nil }
        .onChange(of: selectedBucket) { if selectedBucket == nil { now = .now } }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: selected != nil) { if selected == nil { selection = nil } }
    }

    private var filteredEntries: [Entry] {
        let filter = CommandHistory.Filter(range: range, context: context, includeBackground: includeBackground,
                                           tool: tool, status: status)
        let query = search.trimmed
        return entries.filter { entry in
            filter.contains(entry, ending: now) &&
                (category == nil || entry.metadata.category == category) &&
                (query.isEmpty || entry.metadata.summary.localizedStandardContains(query) ||
                 target(entry).localizedStandardContains(query))
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(studioText("命令历史")).font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Picker(studioText("工具"), selection: $tool) {
                Text(studioText("全部工具")).tag(nil as CommandHistory.Tool?)
                ForEach(CommandHistory.Tool.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .labelsHidden().fixedSize().accessibilityIdentifier("commandHistoryTool")
            Picker(studioText("时间范围"), selection: $range) {
                ForEach(CommandHistory.Range.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button(studioText("返回"), action: close)
                .accessibilityIdentifier("desktopCommandHistoryBack")
        }
    }

    private func filters(width: CGFloat) -> some View {
        let contexts = Set(entries.compactMap(\.metadata.context)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let searchWidth = min(300, max(180, width / 3))
        let searchLabel = studioText("搜索命令或命名空间")
        let searchPrompt = searchWidth < 230 ? studioText("命令或命名空间") : searchLabel
        return HStack(spacing: 7) {
            TextField(searchLabel, text: $search, prompt: Text(searchPrompt))
                .frame(width: searchWidth)
                .focused($searchFocused)
                .accessibilityIdentifier("desktopCommandHistorySearch")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    contextFilter(contexts).labelsHidden()
                    categoryFilter.labelsHidden()
                    statusFilter.labelsHidden()
                    backgroundFilter
                }
                .fixedSize()

                HStack(spacing: 7) {
                    contextFilter(contexts).labelsHidden()
                    Menu(studioText("更多筛选")) {
                        categoryFilter
                        statusFilter
                        backgroundFilter
                    }
                }
                .fixedSize()

                Menu(studioText("更多筛选")) {
                    contextFilter(contexts)
                    categoryFilter
                    statusFilter
                    backgroundFilter
                }
                .fixedSize()
            }
        }
    }

    private func contextFilter(_ contexts: [String]) -> some View {
        Picker("Context", selection: $context) {
            Text(studioText("全部 Context")).tag(nil as String?)
            Text(studioText("本机")).tag(Optional(""))
            ForEach(contexts, id: \.self) { Text($0).tag(Optional($0)) }
            if let context, !context.isEmpty, !contexts.contains(context) { Text(context).tag(Optional(context)) }
        }
    }

    private var categoryFilter: some View {
        Picker(studioText("分类"), selection: $category) {
            Text(studioText("全部分类")).tag(nil as CommandHistory.Category?)
            ForEach(CommandHistory.Category.allCases) { Text($0.title).tag(Optional($0)) }
        }
    }

    private var statusFilter: some View {
        Picker(studioText("状态"), selection: $status) {
            Text(studioText("全部状态")).tag(nil as Status?)
            ForEach(Status.allCases) { Text($0.title).tag(Optional($0)) }
        }
    }

    private var backgroundFilter: some View {
        Toggle(studioText("含后台"), isOn: $includeBackground)
            .accessibilityIdentifier("desktopCommandHistoryIncludeBackground")
    }

    private func summary(_ entries: [Entry], compact: Bool) -> some View {
        let errors = entries.count { $0.status.isError }
        let successes = entries.filter { $0.status == .success }.map(\.duration)
        return HStack(spacing: 0) {
            metric(studioText("命令总数"), value: entries.count.formatted(), compact: compact)
            Divider().frame(height: compact ? 16 : 28)
            metric(studioText("失败与超时"), value: errors.formatted(),
                   tint: errors == 0 ? .primary : palette.critical, compact: compact)
            Divider().frame(height: compact ? 16 : 28)
            metric(studioText("P95 执行耗时"), value: CommandHistory.p95(successes).map(durationText) ?? "—", compact: compact)
            if errors > 0 {
                DesktopLocalGuide(label: studioText("定位失败记录"), lines: [
                    context.map { "Context · " + $0 } ?? studioText("统计包含本机各环境的命令。"),
                    studioText("共 \(entries.count) 条，失败或超时 \(errors) 条。本机命令耗时包含工具和连接开销。"),
                    studioText("超时 \(entries.count { $0.status == .timeout }) · 启动失败 \(entries.count { $0.status == .launchFailed }) · 非零退出 \(entries.count { $0.status == .failed })"),
                    tool?.title ?? studioText("全部工具"),
                    studioText("按时间段、工具与前后台来源分别比较。P95 只统计成功记录。")
                ], actionTitle: studioText("查看执行明细"), action: {
                    selection = entries.filter { $0.status.isError }.max { $0.startedAt < $1.startedAt }?.id
                }, compact: true).padding(.trailing, 8)
            }
        }
        .padding(.vertical, compact ? 4 : 7)
        .background(palette.well.opacity(0.6), in: .rect(cornerRadius: 8))
    }

    private func metric(_ label: String, value: String, tint: Color = .primary, compact: Bool) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
        return layout {
            Text(label).font(Typography.metadata).foregroundStyle(.secondary)
            Text(value).font((compact ? Typography.content : .title3).weight(.semibold))
                .foregroundStyle(tint).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }

    private func chartHeight(_ availableHeight: CGFloat, compact: Bool) -> CGFloat {
        let minimumResultsHeight: CGFloat = 185
        // Allow for the chart titles, the two-line legend and the gap above the results.
        let labelsAndSpacing: CGFloat = compact ? 65 : 74
        return min(176, max(compact ? 76 : 94, availableHeight - minimumResultsHeight - labelsAndSpacing))
    }

    private func charts(_ buckets: [CommandHistory.Bucket], height: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 16) {
            chartPanel(studioText("执行量与状态"), unit: studioText("次")) {
                makeChart(buckets, kind: .volume).frame(height: height)
                ViewThatFits(in: .horizontal) {
                    legend(Status.allCases)
                    VStack(alignment: .leading, spacing: 3) {
                        legend(Array(Status.allCases.prefix(3)))
                        legend(Array(Status.allCases.dropFirst(3)))
                    }
                }
                .font(Typography.metadata).foregroundStyle(.secondary)
            }
            chartPanel(studioText("P95 耗时趋势"), unit: studioText("秒")) {
                makeChart(buckets, kind: .latency).frame(height: height)
                Text(studioText("每时段至少 20 次成功"))
                    .font(Typography.metadata).foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(title)
                Spacer()
                Text(unit).font(Typography.metadata).foregroundStyle(.secondary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(Typography.sectionTitle).accessibilityAddTraits(.isHeader)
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
                            .font(Typography.metadata).monospacedDigit()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                if let number = value.as(Double.self), kind == .latency || number.rounded() == number {
                    AxisGridLine()
                    AxisValueLabel(anchor: .trailing) {
                        Text(number.formatted(.number.precision(.fractionLength(0...2))))
                            .font(Typography.metadata).monospacedDigit()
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

    private func results(_ entries: [Entry], selected: Entry?, bucket: CommandHistory.Bucket?,
                         width: CGFloat, compact: Bool) -> some View {
        let border = RoundedRectangle(cornerRadius: 8)
        return VStack(spacing: 0) {
            resultsHeader(count: entries.count, bucket: bucket)
                .padding(.horizontal, 12)
                .padding(.vertical, compact ? 5 : 8)
                .background(palette.well.opacity(0.6))
            Divider().accessibilityHidden(true)
            if entries.isEmpty {
                DesktopInspectorGuidanceView(guide: guide, state: emptyResultsState,
                    compact: compact, stateDetail: emptyResultsDetail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                if selected == nil {
                    DesktopInspectorGuidanceView(guide: guide, state: .ready, compact: true)
                }
                ResultsLayout(width: width, selected: selected, records: { records(entries, width: $0) }, inspector: inspector)
            }
        }
        .clipShape(border)
        .overlay {
            border.strokeBorder(palette.border, lineWidth: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var emptyResultsState: DesktopInspectorGuidanceState {
        if loading { return .loading }
        if let storageReadIssue { return storageReadIssue }
        if storageIssue && entries.isEmpty {
            return .unavailable(studioText("部分命令记录无法读取或保存。"))
        }
        return entries.isEmpty ? .empty : .filtered
    }

    private var emptyResultsDetail: String? {
        if let recovery = storageReadIssue?.localReadRecovery { return recovery }
        guard !loading, storageReadIssue == nil, !storageIssue, entries.isEmpty else { return nil }
        return studioText("工作台执行命令后，记录会显示在这里。")
    }

    private func resultsHeader(count: Int, bucket: CommandHistory.Bucket?) -> some View {
        HStack(spacing: 8) {
            sectionTitle(studioText("执行明细"))
            Text(count.formatted()).font(Typography.metadata).foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 0)
            if let bucket {
                let interval = intervalLabel(bucket.interval)
                let clearTitle = studioText("清除时段筛选")
                Button {
                    selectedBucket = nil
                } label: {
                    HStack(spacing: 6) {
                        Text(interval).monospacedDigit().lineLimit(1)
                        Image(systemName: "xmark").accessibilityHidden(true)
                    }
                    .font(Typography.metadata)
                    .foregroundStyle(palette.reference)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.reference.opacity(0.12), in: .rect(cornerRadius: 4))
                    .contentShape(.rect(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help(clearTitle)
                .accessibilityLabel(clearTitle)
                .accessibilityValue(interval)
                .accessibilityIdentifier("desktopCommandHistoryClearBucket")
            }
        }
        .frame(minHeight: 20)
    }

    private struct ResultsLayout<Records: View, Inspector: View>: View {
        let width: CGFloat
        let selected: Entry?
        let records: (CGFloat) -> Records
        let inspector: (Entry, Bool) -> Inspector

        @AppStorage("desktop.commandHistoryDetailWidth") private var preferredDetailWidth = 280.0
        @GestureState private var detailDragOffset: CGFloat = 0

        private let minimumTableWidth: CGFloat = 500
        private let minimumDetailWidth: CGFloat = 220
        private let maximumDetailWidth: CGFloat = 480
        private let dividerWidth: CGFloat = 8

        var body: some View {
            let detailLimit = min(maximumDetailWidth, width - minimumTableWidth - dividerWidth)
            let compactDetail = selected != nil && detailLimit < minimumDetailWidth
            let preferredWidth = clampedDetailWidth(preferredDetailWidth, limit: detailLimit)
            let displayedWidth = clampedDetailWidth(preferredWidth - detailDragOffset, limit: detailLimit)
            let tableWidth = selected == nil || compactDetail ? width : width - displayedWidth - dividerWidth

            return HStack(alignment: .top, spacing: 0) {
                records(tableWidth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: compactDetail ? 0 : nil)
                    .opacity(compactDetail ? 0 : 1)
                    .accessibilityHidden(compactDetail)
                    .allowsHitTesting(!compactDetail)
                if let selected {
                    if !compactDetail {
                        detailDivider(width: preferredWidth, limit: detailLimit)
                    }
                    inspector(selected, compactDetail)
                        .frame(width: compactDetail ? width : displayedWidth)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }

        private func clampedDetailWidth(_ width: CGFloat, limit: CGFloat) -> CGFloat {
            max(minimumDetailWidth, min(width, limit))
        }

        private func detailDivider(width: CGFloat, limit: CGFloat) -> some View {
            Color.clear
                .frame(width: dividerWidth)
                .frame(maxHeight: .infinity)
                .overlay {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($detailDragOffset) { value, offset, _ in
                            offset = value.translation.width
                        }
                        .onEnded { value in
                            saveDetailWidth(width - value.translation.width, previous: width, limit: limit)
                        }
                )
                .accessibilityElement()
                .accessibilityLabel(studioText("命令详情宽度"))
                .accessibilityValue(Int(width.rounded()).formatted())
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: saveDetailWidth(width + 20, previous: width, limit: limit)
                    case .decrement: saveDetailWidth(width - 20, previous: width, limit: limit)
                    @unknown default: break
                    }
                }
        }

        private func saveDetailWidth(_ width: CGFloat, previous: CGFloat, limit: CGFloat) {
            let adjustedWidth = clampedDetailWidth(width, limit: limit)
            if adjustedWidth != previous { preferredDetailWidth = adjustedWidth }
        }
    }

    private func records(_ entries: [Entry], width: CGFloat) -> some View {
        let compact = width < 760
        let timeWidth: CGFloat = compact ? 88 : 112
        let categoryWidth: CGFloat = compact ? 60 : 90
        let durationWidth: CGFloat = compact ? 62 : 84
        let statusWidth: CGFloat = compact ? 94 : 110
        // Leave room for the inset table's cell margins across all five columns.
        let columnMargins: CGFloat = 84
        let availableCommandWidth = width - columnMargins - timeWidth - categoryWidth - durationWidth - statusWidth
        let commandWidth = min(280, max(110, availableCommandWidth))

        return Table(entries, selection: $selection, sortOrder: $order) {
            TableColumn(studioText("开始时间"), value: \.startedAt) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.startedAt.formatted(.dateTime.hour().minute().second().locale(locale)))
                        .font(Typography.content)
                    Text(entry.startedAt.formatted(.dateTime.month(.twoDigits).day(.twoDigits).locale(locale)))
                        .font(Typography.metadata).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .lineLimit(1)
                .padding(.vertical, 3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(timestamp(entry.startedAt))
                .help(timestamp(entry.startedAt))
            }
            .width(min: 88, ideal: timeWidth)
            TableColumn(studioText("命令")) { entry in
                let destination = target(entry)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.metadata.summary).font(Typography.code)
                    Text(destination).font(Typography.metadata).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.vertical, 3)
                .help(entry.metadata.summary + "\n" + destination)
            }
            .width(min: 110, ideal: commandWidth)
            TableColumn(studioText("分类")) { entry in
                Text(entry.metadata.category.title).font(Typography.content).lineLimit(1)
                    .help(entry.metadata.category.title)
            }
            .width(min: 60, ideal: categoryWidth)
            TableColumn(studioText("执行耗时"), value: \.duration) { entry in
                Text(durationText(entry.duration)).font(Typography.content).monospacedDigit().lineLimit(1)
            }
            .width(min: 62, ideal: durationWidth)
            TableColumn(studioText("状态")) { entry in
                statusLabel(entry.status).help(entry.status.title)
            }
            .width(min: 94, ideal: statusWidth)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: !entries.isEmpty))
        .accessibilityIdentifier("desktopCommandHistoryTable")
    }

    private func inspector(_ entry: Entry, compact: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    sectionTitle(studioText("命令详情"))
                    Spacer()
                    if compact {
                        Button(studioText("返回列表")) { selection = nil }
                    } else {
                        Button { selection = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(studioText("关闭"))
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.metadata.summary).font(Typography.code).textSelection(.enabled)
                    statusLabel(entry.status)
                }
                Divider()
                field(studioText("开始时间"), timestamp(entry.startedAt), numeric: true)
                field(studioText("执行耗时"), durationText(entry.duration), numeric: true)
                field(studioText("执行目标"), target(entry))
                field(studioText("分类"), entry.metadata.category.title)
                field(studioText("来源"), entry.source.title)
                field(studioText("退出码"), entry.exitCode.map { String($0) } ?? "—", numeric: true)
                Divider()
                Text(entry.diagnosis.title).font(Typography.content).textSelection(.enabled)
                if entry.status.isError {
                    DesktopLocalGuide(label: studioText("查看诊断信息"), lines: [
                        entry.metadata.category.title + " · " + entry.source.title,
                        studioText("退出码") + " · " + (entry.exitCode.map(String.init) ?? "—"),
                        entry.diagnosis.title,
                        studioText("先区分工具启动、认证连接和集群响应。完整命令与输出留在本机。")
                    ])
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopCommandHistoryDetail")
    }

    private func field(_ label: String, _ value: String, numeric: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typography.metadata).foregroundStyle(.secondary)
            Text(value).font(numeric ? Typography.content.monospacedDigit() : Typography.content)
                .textSelection(.enabled)
        }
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
            .font(Typography.content)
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

    private func target(_ entry: Entry) -> String {
        [entry.metadata.context, entry.metadata.scope.title].compactMap { $0 }.joined(separator: " / ")
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().timeZone().locale(locale))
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
                storageReadIssue = nil
            } catch {
                storageIssue = true
                storageReadIssue = .toolReadFailure(error)
            }
            now = .now
            loading = false
        }
    }
}

extension DesktopInspectorGuidanceState {
    static func toolReadFailure(_ error: Error) -> Self {
        let nativeError = error as NSError
        let fileError = nativeError.domain == NSCocoaErrorDomain ? CocoaError.Code(rawValue: nativeError.code) : nil
        if (error as? DesktopReadError)?.accessDenial == .forbidden ||
            fileError == .fileReadNoPermission || fileError == .fileWriteNoPermission {
            return .permissionDenied(error.localizedDescription)
        }
        return .unavailable(error.localizedDescription)
    }
}
