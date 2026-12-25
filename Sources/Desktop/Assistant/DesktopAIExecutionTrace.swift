import SwiftUI

private typealias Execution = AIConversationTimeline.Execution
private typealias Event = Execution.Event
private typealias Lane = Execution.Lane

private extension Execution {
    var hasReads: Bool { events.contains { $0.readIndex != nil } }
    var lanes: [Lane] { Lane.allCases.filter { $0 != .tools || hasReads } }
}

private extension Lane {
    var title: String {
        switch self {
        case .context: studioText("输入与上下文")
        case .evidence: studioText("证据检查")
        case .tools: studioText("工具调用")
        case .model: studioText("模型响应")
        case .validation: studioText("校验与结果")
        }
    }

    var short: String {
        switch self {
        case .context: studioText("输入")
        case .evidence: studioText("检查")
        case .tools: studioText("工具")
        case .model: studioText("模型")
        case .validation: studioText("校验")
        }
    }

    var icon: String {
        switch self {
        case .context: "doc.text"
        case .evidence: "magnifyingglass"
        case .tools: "wrench.and.screwdriver"
        case .model: "sparkles"
        case .validation: "checkmark.shield"
        }
    }

    var tint: Color {
        switch self {
        case .context: .blue
        case .evidence: .green
        case .tools: .teal
        case .model: .indigo
        case .validation: .orange
        }
    }
}

private func durationText(_ length: TimeInterval) -> String {
    if length > 0 && length < 0.001 { return "<1 ms" }
    return length < 1 ? String(format: "%.0f ms", length * 1000) : String(format: "%.2f s", length)
}

extension DesktopAIAssistantPane {
    /// The investigation includes steps before and between model calls. Showing this
    /// record must never replay a tool, reveal its raw output, or start another run.
    func investigationTrace(_ run: AIInvestigation) -> some View {
        AIInvestigationTraceView(run: run.trace, showStage: !run.active || assistant.page == .timeline, palette: palette)
    }
}

struct AIInvestigationTraceView: View {
    private typealias Typography = DesktopAIAssistantPane.Typography
    let run: AIInvestigationTrace
    let showStage: Bool
    let palette: WorkbenchPalette

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(run.steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "circle.fill").font(.system(size: 6))
                            .foregroundStyle(palette.reference).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: step.title)
                            if !step.detail.isEmpty {
                                Text(verbatim: step.detail)
                                    .font(Typography.chatDetail).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if let duration = step.duration {
                            Text(verbatim: durationText(duration)).monospacedDigit()
                                .fixedSize().foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                if showStage {
                    Text(verbatim: run.stage).fontWeight(.medium)
                }
                Text(studioText("调查轨迹 · 模型调用 \(run.calls)/3 · 补充读取 \(run.reads)/2"))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(Typography.detail)
        .fixedSize(horizontal: false, vertical: true)
        .id(run.id)
        .accessibilityIdentifier("aiInvestigationTrace")
    }
}

private extension AIConversationTimeline.ToolRead {
    var command: String { "kubectl get " + (kind?.rawValue ?? studioText("自定义资源")) }
    var purpose: String { related ? studioText("核对关联资源") : studioText("核对当前资源") }
    var status: String {
        switch result {
        case nil: studioText("进行中")
        case .verified: studioText("资源身份已核实")
        case .changed: studioText("资源已变化或无法核实")
        case .stopped: studioText("已停止")
        case .failed: studioText("读取失败")
        }
    }
}

private extension Event {
    var title: String {
        if let read { return read.command }
        return switch phase {
        case .checking where !attempt.checksEvidence: studioText("核对请求")
        case .waiting where attempt.firstContent != nil: studioText("等待首段回复")
        case .waiting where attempt.outcome == .success: studioText("调用至完整回复")
        case .validating where !attempt.checksEvidence: studioText("校验回复")
        default: phase.label
        }
    }

    var context: String {
        studioText("原文 \(attempt.full.count) 轮 · 摘要 \(attempt.summarized.count) 轮 · 排除 \(attempt.excluded.count) 轮")
    }

    var info: String {
        if let read { return read.purpose + " · " + read.status }
        if final, attempt.outcome != nil { return attempt.status }
        switch phase {
        case .checking: return "V\(attempt.version) · " + studioText("证据 \(attempt.evidence) 条")
        case .preparing: return context
        case .waiting, .receiving: return attempt.channel.label
        case .validating: return studioText("校验回复")
        }
    }

    var reason: String {
        guard final else { return "" }
        switch attempt.reviewReason {
        case .stale: return studioText("证据快照已过期，请更新证据或分析原快照。")
        case .containerChanged: return studioText("容器又发生了变化。可分析原快照，或重新采集上次日志。")
        case .resourceChanged: return studioText("资源状态已变化，请重新核对证据。")
        case .related: return studioText("关联证据已过期或变化。请刷新对应资源后重新选择。")
        case .authorizationChanged: return studioText("发送内容已变化，请重新预览。")
        case nil: return attempt.guidance
        }
    }

    var number: String { studioText("问题 \(attempt.question) · 第 \(attempt.number) 次尝试") }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [number, "#\(attempt.question)·\(attempt.number)", lane.title, title, info, reason, "V\(attempt.version)", attempt.channel.label,
                          attempt.number > 1 ? studioText("重试") : ""].joined(separator: " ").localizedStandardContains(query)
    }
}

private extension AITracePresentation.Order {
    var label: String {
        switch self {
        case .earliest: studioText("最早在前")
        case .latest: studioText("最新在前")
        case .longest: studioText("耗时从长到短")
        case .shortest: studioText("耗时从短到长")
        }
    }
}
/// A read-only view of observed stages. Playback never invokes an AI client.
struct DesktopAIExecutionTrace: View {
    let timeline: AIConversationTimeline
    let visible: Bool
    let focus: UUID?
    let canRetry: UUID?
    let locate: (UUID) -> Void
    let retry: (UUID) -> Void
    let scroll: ScrollViewProxy?
    let state: AITracePresentation

    @State private var liveNow = ContinuousClock.now

    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var compact = true
    @State private var hovered: Event.ID?
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var active: Bool { visible && scenePhase == .active }
    @State private var viewportHeight: CGFloat = 0

    // Each viewport keeps its own capacity. The session stores only the
    // selected row index, so resizing cannot strand it on a different page.
    private func capacity(_ trace: Execution) -> Int {
        let tools: CGFloat = trace.hasReads ? 29 : 0
        let player: CGFloat = state.cursor == nil ? 0 : 20
        let available = viewportHeight - (compact ? 452 : 380) - tools - player
        return max(compact ? 5 : 8, Int(available / (compact ? 50 : 40)))
    }

    var body: some View {
        let running = timeline.attempts.last { $0.outcome == nil && (state.turn == nil || state.turn == $0.turnID) }
        let now = running.map { attempt in
            let last = attempt.steps.last?.at ?? liveNow
            return max(last, liveNow, attempt.reads.last?.ended ?? attempt.reads.last?.at ?? last)
        } ?? .now
        let trace = Execution(timeline, turn: state.turn, at: now)
        VStack(alignment: .leading, spacing: 10) {
            if !trace.events.isEmpty {
                controls(trace)
                graph(trace)
                eventLog(trace)
            } else {
                Text(studioText("暂无匹配记录。")).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        // AppKit hosts can suspend animation timelines even while the pane is visible.
        .task(id: visible ? running?.id : nil) {
            guard visible, running != nil else { return }
            while !Task.isCancelled {
                liveNow = .now
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 570 } action: { compact = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.bounds(of: .scrollView)?.height ?? 0 } action: { viewportHeight = $0 }
        .onChange(of: focus, initial: true) {
            if let attempt = timeline.attempts.first(where: { $0.id == focus }) {
                state.turn = attempt.turnID
            }
        }
        .onChange(of: timeline.attempts.map(\.id)) {
            if let turn = state.turn, !timeline.attempts.contains(where: { $0.turnID == turn }) { state.turn = nil }
            resetSelection()
            followLive()
        }
        .onChange(of: trace.events.last?.id) { previous, next in
            if previous?.attempt == next?.attempt { followLive(includingCompletion: true) }
        }
        .onAppear { followLive() }
        .onChange(of: active) { if !active { state.playing = false } }
        .onChange(of: state.selected) {
            if let selected = state.selected { scroll?.scrollTo(selected) }
        }
        .task(id: state.playing && visible) {
            guard state.playing && visible else { return }
            var last = ContinuousClock.now
            while !Task.isCancelled && state.playing {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                let now = ContinuousClock.now
                let delta = last.duration(to: now).components
                last = now
                let next = (state.cursor ?? 0) + state.speed * (Double(delta.seconds) + Double(delta.attoseconds) / 1e18)
                seek(next, in: trace)
            }
        }
    }

    private func followLive(includingCompletion: Bool = false) {
        guard let last = timeline.attempts.last, last.outcome == nil || includingCompletion, state.turn == nil || last.turnID == state.turn,
              state.selected == nil, state.order == .earliest, state.search.isEmpty, state.lane == nil, !state.issues else { return }
        state.anchorIndex = max(0, Execution(timeline, turn: state.turn).events.count - 1)
    }

    private func resetSelection() {
        state.cursor = nil
        state.playing = false
        state.anchorIndex = 0
        state.selected = nil
        hovered = nil
    }

    private func clearFilters() {
        state.lane = nil
        state.issues = false
        state.search = ""
        state.order = .earliest
        resetSelection()
    }

    private func seek(_ offset: TimeInterval, in trace: Execution) {
        if offset >= trace.duration { state.playing = false; state.cursor = nil }
        else { state.cursor = offset }
        state.anchorIndex = max(0, trace.events.prefix { $0.start <= offset }.count - 1)
    }

    private func select(_ event: Event, in trace: Execution) {
        state.playing = false
        if !matches(event) { clearFilters() }
        let rows = filtered(trace)
        if let index = rows.firstIndex(where: { $0.id == event.id }) { state.anchorIndex = index }
        state.selected = event.id
    }

    private func matches(_ event: Event) -> Bool {
        (state.lane == nil || state.lane == event.lane) && (!state.issues || event.problem) && event.matches(state.search)
    }

    private func filtered(_ trace: Execution) -> [Event] {
        let rows = trace.events.filter { $0.start <= (state.cursor ?? .infinity) && matches($0) }
        switch state.order {
        case .earliest: return rows
        case .latest: return rows.reversed()
        case .longest: return rows.sorted { $0.duration > $1.duration }
        case .shortest: return rows.sorted { $0.duration < $1.duration }
        }
    }

    private func controls(_ trace: Execution) -> some View {
        let count = trace.events.filter(\.problem).count
        let rounds = HStack(spacing: 8) {
            Menu {
                Button(studioText("全部轮次")) { state.turn = nil; clearFilters() }
                ForEach(timeline.questions) { question in
                    Button(studioText("问题 \(question.latest.question)")) {
                        state.turn = question.id
                        clearFilters()
                    }
                }
            } label: {
                Label(state.turn == nil ? studioText("全部轮次") : studioText("问题 \(trace.events.first?.attempt.question ?? 0)"),
                      systemImage: "square.stack.3d.up")
            }
            .menuStyle(.button).fixedSize()
            Text(verbatim: durationText(trace.duration)).monospacedDigit().fontWeight(.medium)
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTraceClock, message: String(state.cursor ?? trace.duration)))
                #endif
            if count > 0 {
                Button {
                    let enabled = !state.issues
                    clearFilters()
                    state.issues = enabled
                    if enabled && count == 1 { state.selected = trace.events.first(where: \.problem)?.id }
                } label: {
                    Label(studioText("异常 \(count)"), systemImage: state.issues ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                        .foregroundStyle(palette.critical)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("aiTraceIssues")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTraceIssues))
                #endif
            }
            Spacer(minLength: 0)
        }
        let layout = compact && !trace.live ? AnyLayout(VStackLayout(spacing: 7)) : AnyLayout(HStackLayout())
        return layout {
            rounds
            player(trace)
        }
        .controlSize(.small)
    }

    private func player(_ trace: Execution) -> some View {
        HStack(spacing: 7) {
            if trace.live {
                Label(studioText("进行中"), systemImage: "waveform").foregroundStyle(palette.reference)
            } else {
                if let cursor = state.cursor {
                    Text(verbatim: durationText(cursor)).monospacedDigit()
                    if compact { Spacer(minLength: 0) }
                    Button {
                        resetSelection()
                    } label: { Image(systemName: "stop.fill") }
                    .help(studioText("结束回放"))
                }
                if compact && state.cursor == nil { Spacer(minLength: 0) }
                Menu {
                    ForEach([0.5, 1, 2, 4], id: \.self) { value in
                        Button(String(format: "%g×", value)) { state.speed = value }
                    }
                } label: { Text(verbatim: String(format: "%g×", state.speed)) }
                .menuStyle(.button).fixedSize()
                Button {
                    if state.cursor == nil {
                        clearFilters()
                        state.cursor = 0
                    }
                    state.selected = nil
                    state.playing.toggle()
                } label: {
                    Label(state.playing ? studioText("暂停回放") : state.cursor == nil ? studioText("回放") : studioText("继续回放"),
                          systemImage: state.playing ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(trace.duration <= 0)
                .accessibilityIdentifier("aiTracePlay")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTracePlay, message: state.playing ? "playing" : "ready"))
                #endif
            }
        }
    }


    private func graph(_ trace: Execution) -> some View {
        let lanes = trace.lanes
        let trackHeight = CGFloat(lanes.count) * 29 + 1
        let total = max(trace.duration, 0.000001)
        let inset: CGFloat = compact ? 54 : 114
        let end: CGFloat = compact ? 0 : 66
        let highlighted = hovered ?? state.selected
        let marked = trace.events.first { $0.id == highlighted }
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let width = max(1, geo.size.width - inset - end)
                let scale = width / total
                let ticks = max(2, Int(width / 78))
                ZStack(alignment: .topLeading) {
                    ForEach(0...ticks, id: \.self) { i in
                        let x = width * CGFloat(i) / CGFloat(ticks)
                        Rectangle().fill(palette.border).frame(width: 1, height: trackHeight)
                            .offset(x: inset + x, y: 23)
                        Text(verbatim: i == 0 ? "0" : durationText(total * Double(i) / Double(ticks)))
                            .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize()
                            .position(x: inset + min(max(x, 4), width - 22), y: trackHeight + 34)
                    }
                    if let marked {
                        Rectangle().fill(palette.reference.opacity(0.12))
                            .frame(width: max(2, marked.duration * scale), height: trackHeight)
                            .offset(x: inset + marked.start * scale, y: 23)
                    }
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Text(studioText("轮次")).frame(width: inset, alignment: .leading)
                            attemptHeaders(trace, scale: scale).frame(width: width, height: 21, alignment: .leading)
                            if !compact { Text(studioText("耗时")).frame(width: end, alignment: .trailing) }
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(.bottom, 2)
                        ForEach(lanes, id: \.self) { item in
                            track(item, trace, width: width, inset: inset, end: end)
                        }
                    }
                    if let cursor = state.cursor {
                        Rectangle().fill(Color.accentColor).frame(width: 1.5, height: trackHeight + 1)
                            .offset(x: inset + cursor * scale, y: 22)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: trackHeight + 46)
            if let cursor = state.cursor {
                Slider(value: Binding(get: { cursor }, set: { value in
                    state.playing = false
                    state.selected = nil
                    seek(value, in: trace)
                }), in: 0...total)
                .controlSize(.mini)
                .accessibilityLabel(studioText("定位回放时间"))
            }
            HStack(spacing: 5) {
                if trace.bands.count > 1 || trace.events.first?.attempt.id != trace.events.last?.attempt.id {
                    Text(studioText("累计耗时 · 已折叠请求间隔"))
                }
                Spacer(minLength: 0)
                if !compact {
                    Image(systemName: "square.dashed").foregroundStyle(Lane.model.tint)
                    Text(studioText("等待回复"))
                    Image(systemName: "square.fill").foregroundStyle(Lane.model.tint)
                    Text(studioText("接收回复"))
                }
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(palette.well.opacity(0.65), in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiTraceGraph")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiTraceGraph))
        #endif
    }

    private func attemptHeaders(_ trace: Execution, scale: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Color.clear
            ForEach(trace.bands) { a in
                let width = max(0, a.duration * scale - 2)
                if width >= 22 {
                    Button {
                        state.turn = state.turn == nil ? a.turn : nil
                        clearFilters()
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: state.turn == nil ? "#\(a.question)" : "#\(a.question)·\(a.number)")
                            if width > 104 { Text(verbatim: durationText(a.duration)).monospacedDigit() }
                            if a.retried && width > 48 { Image(systemName: "arrow.clockwise") }
                        }
                        .lineLimit(1)
                        .frame(width: width, height: 21)
                        .background(palette.border.opacity(0.72), in: .rect(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help(state.turn == nil ? studioText("问题 \(a.question)") : studioText("全部轮次"))
                    .offset(x: a.start * scale)
                }
            }
        }
        .clipped()
    }

    private func track(_ item: Lane, _ trace: Execution, width: CGFloat, inset: CGFloat, end: CGFloat) -> some View {
        let events = trace.events.filter { $0.lane == item }
        let elapsed = events.reduce(0.0) { $0 + displayedDuration($1) }
        let scale = width / max(trace.duration, 0.000001)
        return HStack(spacing: 0) {
            Button {
                let next = state.lane == item ? nil : item
                clearFilters()
                state.lane = next
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: item.icon).foregroundStyle(item.tint).frame(width: 14)
                    Text(compact ? item.short : item.title)
                        .fontWeight(state.lane == item ? .bold : .regular)
                }
                .frame(width: inset, height: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.85)
            .help(item.title + " · " + durationText(elapsed))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(palette.muted.opacity(0.065)).frame(height: 17)
                ForEach(events) { event in
                    let span = min(width, max(5, event.duration * scale - 1))
                    let x = min(width - span, event.start * scale)
                    mark(event, trace, width: span)
                        .offset(x: x)
                }
            }
            .frame(width: width, height: 29)
            if !compact {
                Text(verbatim: durationText(elapsed)).font(.system(size: 11).monospacedDigit())
                    .frame(width: end, alignment: .trailing)
            }
        }
        .frame(height: 29)
    }

    private func displayedDuration(_ event: Event) -> TimeInterval {
        guard let cursor = state.cursor else { return event.duration }
        return min(event.duration, max(0, cursor - event.start))
    }

    private func mark(_ event: Event, _ trace: Execution, width: CGFloat) -> some View {
        let tint = event.problem || event.read?.result == .failed || event.read?.result == .changed ? Color.red : event.lane.tint
        let on = (hovered ?? state.selected) == event.id
        let future = event.start > (state.cursor ?? .infinity)
        let elapsed = displayedDuration(event)
        let fraction = !future && event.duration > 0 ? elapsed / event.duration : 1
        let waiting = event.phase == .waiting && !event.problem
        let text = event.number + " · " + event.title + " · " + durationText(event.duration) + " · " + event.info
        return Button {
            select(event, in: trace)
        } label: {
            RoundedRectangle(cornerRadius: 3)
                .fill(tint.opacity(0.1))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(tint.opacity(waiting ? 0.35 : 0.83))
                        .frame(width: width * fraction)
                }
                .overlay {
                    if waiting {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(tint, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    }
                    if !future && event.problem && width >= 12 {
                        Image(systemName: "exclamationmark").font(.caption.bold()).foregroundStyle(.white)
                    } else if !future && width >= 50 {
                        Text(verbatim: durationText(elapsed))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(waiting || fraction < 0.7 ? palette.ink : Color.white)
                    }
                }
                .frame(width: width, height: on ? 21 : 17)
                .overlay(alignment: .bottom) {
                    if on { Image(systemName: "arrowtriangle.up.fill").font(.system(size: 7)).offset(y: 5) }
                }
                .frame(height: 27)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(future || !matches(event) ? 0.17 : 1)
        .disabled(future)
        .help(text).accessibilityLabel(text)
        .onHover { over in
            if over { hovered = event.id }
            else if hovered == event.id { hovered = nil }
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiTraceMark(event.id)))
        #endif
    }

    private func eventLog(_ trace: Execution) -> some View {
        let rows = filtered(trace)
        let page = Execution.EventPage(count: rows.count, capacity: capacity(trace), anchor: state.anchorIndex)
        let shown = rows[page.range]
        let heading = HStack(spacing: 6) {
            Text(studioText("事件明细")).font(.system(size: 13, weight: .semibold))
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTraceCount, message: String(rows.count)))
                #endif
            Text(verbatim: "\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
            if page.total > 1 {
                HStack(spacing: 5) {
                    Button { showPage(at: page.range.lowerBound - 1) } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(page.index == 0).help(studioText("上一页"))
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiTracePrevious))
                    #endif
                    Text(verbatim: "\(page.index + 1) / \(page.total)").monospacedDigit()
                    Button { showPage(at: page.range.upperBound) } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(page.index + 1 == page.total).help(studioText("下一页"))
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiTraceNext))
                    #endif
                }
                .controlSize(.small)
                .fixedSize()
            }
            Spacer(minLength: 0)
            if state.issues || state.lane != nil || !state.search.isEmpty {
                if compact {
                    Button(action: clearFilters) { Image(systemName: "line.3.horizontal.decrease.circle.fill") }
                        .buttonStyle(.plain).help(studioText("清除筛选")).accessibilityLabel(studioText("清除筛选"))
                } else {
                    Button(studioText("清除筛选"), action: clearFilters).buttonStyle(.link)
                }
            }
        }
        return VStack(alignment: .leading, spacing: 5) {
            if compact {
                heading
                filters(trace)
            } else {
                HStack { heading; filters(trace).frame(maxWidth: 390) }
            }
            Divider()
            if rows.isEmpty {
                Text(studioText("暂无匹配记录。")).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(shown) { event in
                row(event, trace).id(event.id)
                Divider()
            }
        }
    }

    private func showPage(at index: Int) {
        state.playing = false
        state.anchorIndex = max(0, index)
        state.selected = nil
    }

    private func filters(_ trace: Execution) -> some View {
        HStack(spacing: 6) {
            Menu {
                Button(studioText("全部类型")) { state.lane = nil; state.issues = false; resetSelection() }
                ForEach(trace.lanes, id: \.self) { item in
                    Button(item.title) { state.lane = item; state.issues = false; resetSelection() }
                }
                Button(studioText("异常与停止")) { state.lane = nil; state.issues = true; resetSelection() }
            } label: {
                Text(state.issues ? studioText("异常与停止") : state.lane?.title ?? studioText("全部类型"))
            }
            .menuStyle(.button).fixedSize()
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(compact ? studioText("搜索事件") : studioText("搜索事件或轮次"), text: Binding(get: { state.search }, set: {
                    state.search = $0
                    resetSelection()
                }))
                .textFieldStyle(.plain)
                .accessibilityIdentifier("aiTraceSearch")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTraceSearch))
                #endif
                if !state.search.isEmpty {
                    Button { state.search = ""; resetSelection() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help(studioText("清除搜索"))
                }
            }
            .padding(.horizontal, 7).frame(minHeight: 26)
            .background(palette.well, in: .rect(cornerRadius: 6))
            Menu {
                ForEach(AITracePresentation.Order.allCases, id: \.self) { sort in
                    Button { state.order = sort; resetSelection() } label: {
                        if sort == state.order { Label(sort.label, systemImage: "checkmark") }
                        else { Text(sort.label) }
                    }
                }
            } label: { Image(systemName: "arrow.up.arrow.down") }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .help(state.order.label)
        }
        .controlSize(.small)
    }


    private func row(_ event: Event, _ trace: Execution) -> some View {
        let expanded = state.selected == event.id
        let duration = durationText(displayedDuration(event))
        let opacity: Double = expanded || isActive(event) ? 0.12 : (hovered == event.id ? 0.06 : 0)
        return VStack(alignment: .leading, spacing: 5) {
            rowButton(event, trace, expanded: expanded, duration: duration)
            if expanded {
                if let read = event.read {
                    readDetail(read, event: event, duration: duration)
                } else { detail(event, trace) }
            }
        }
        .padding(.horizontal, 5)
        .background(palette.reference.opacity(opacity), in: .rect(cornerRadius: 6))
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiTraceEvent(event.id), message: expanded ? "expanded" : "collapsed"))
        #endif
    }

    private func rowButton(_ event: Event, _ trace: Execution, expanded: Bool, duration: String) -> some View {
        let label = [event.number, event.title, event.info, duration].joined(separator: " · ")
        return Button {
            if expanded { state.selected = nil }
            else { select(event, in: trace) }
        } label: {
            rowLabel(event, expanded: expanded, duration: duration)
        }
        .buttonStyle(.plain)
        .onHover { over in updateHover(event.id, over: over) }
        .accessibilityLabel(label)
        .help(event.info)
    }

    private func updateHover(_ id: Event.ID, over: Bool) {
        if over { hovered = id }
        else if hovered == id { hovered = nil }
    }

    private func readDetail(_ read: AIConversationTimeline.ToolRead, event: Event, duration: String) -> some View {
        let status = isActive(event) ? studioText("进行中") : read.status
        return VStack(alignment: .leading, spacing: 5) {
            Text(event.number + " · " + read.purpose).fontWeight(.medium)
            Text(studioText("应用发起 · 只读 · 资源名称与返回内容已隐藏"))
            Text(verbatim: read.command).font(.system(size: 12, design: .monospaced))
            Text(status + " · " + duration).foregroundStyle(palette.reference)
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.muted)
        .padding(.bottom, 9)
    }

    private func isActive(_ event: Event) -> Bool {
        state.cursor.map { event.start <= $0 && $0 < event.end } ?? (event.read.map { $0.ended == nil } ?? (event.final && event.attempt.outcome == nil))
    }

    private func rowLabel(_ event: Event, expanded: Bool, duration: String) -> some View {
        let tint = event.problem ? palette.critical : tagColor(event.lane)
        let current = isActive(event)
        let clock = Text(event.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(3)))
            .monospacedDigit().foregroundStyle(.secondary)
        let number = Text(verbatim: "#\(event.attempt.question)·\(event.attempt.number)")
            .foregroundStyle(.secondary).monospacedDigit()
        return HStack(spacing: 7) {
            if !compact {
                clock.frame(width: 83, alignment: .leading)
                number.frame(width: 46, alignment: .leading)
            }
            Text(event.problem ? studioText("异常") : event.lane.short)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(tint.opacity(0.12), in: .rect(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(event.title).fontWeight(.medium).layoutPriority(1)
                    if !compact {
                        Text(current ? studioText("进行中") : event.info)
                            .lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                if compact { HStack(spacing: 5) { number; clock; if let read = event.read { Text(current ? studioText("进行中") : read.status) } }.font(.system(size: 10)) }
            }
            Spacer(minLength: 0)
            Text(verbatim: duration).monospacedDigit().fixedSize()
            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: compact ? 39 : 29, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func tagColor(_ lane: Lane) -> Color {
        switch lane {
        case .context: palette.reference
        case .evidence: palette.positive
        case .tools: Color.teal
        case .model: palette.configuration
        case .validation: palette.warning
        }
    }

    private func detail(_ event: Event, _ trace: Execution) -> some View {
        let a = event.attempt
        let attempts = timeline.attempts.filter { $0.turnID == a.turnID }
        let next = attempts.first { $0.number > a.number }
        let adjacent = next ?? attempts.last { $0.number < a.number }
        return VStack(alignment: .leading, spacing: 6) {
            Text(event.number + " · " + a.channel.label + " · " + a.status).fontWeight(.medium)
            Text(verbatim: "V\(a.version) · " + studioText("证据 \(a.evidence) 条") + " · \(a.bytes) B")
            Text(event.context)
            if a.problematic, let final = trace.finalEvent(for: a.id) {
                Text(final.reason).foregroundStyle(palette.critical)
            }
            if a.discarded { Text(studioText("迟到回复已丢弃")).foregroundStyle(palette.warning) }
            if let adjacent, let target = trace.finalEvent(for: adjacent.id) {
                Button {
                    clearFilters()
                    select(target, in: trace)
                } label: {
                    Label(studioText("尝试 \(adjacent.number)") + " · V\(adjacent.version) · " + adjacent.status,
                          systemImage: next != nil ? "arrow.right" : "arrow.left")
                }
                .buttonStyle(.link)
            }
            if a.outcome == .success {
                Button(studioText("定位到对话")) { locate(a.turnID) }.buttonStyle(.link)
            } else if a.id == canRetry, a.outcome != nil {
                Button(studioText("重试本轮")) { retry(a.id) }.buttonStyle(.link)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.muted)
        .padding(.bottom, 9)
    }
}
