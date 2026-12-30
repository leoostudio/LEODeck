import SwiftUI
import UniformTypeIdentifiers

private typealias Trace = AIConversationTimeline

private struct AITraceDocument: FileDocument, Identifiable {
    static let readableContentTypes: [UTType] = [.json]
    let id = UUID()
    let content: String

    init(_ content: String) { self.content = content }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let value = String(data: data, encoding: .utf8)
        else { throw CocoaError(.fileReadCorruptFile) }
        self.content = value
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(content.utf8))
    }
}

extension AIConversationTimeline.Phase {
    var label: String {
        switch self {
        case .checking: studioText("核对资源")
        case .preparing: studioText("组织上下文")
        case .waiting: studioText("等待回复")
        case .receiving: studioText("接收回复")
        case .validating: studioText("校验引用")
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .checking: palette.muted
        case .preparing: palette.configuration
        case .waiting: palette.reference
        case .receiving: palette.network
        case .validating: palette.positive
        }
    }
}

extension AIConversationTimeline.Channel {
    var label: String {
        switch self {
        case .api: studioText("模型 API")
        case .local: studioText("离线 CLI")
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .otherAgent: studioText("联网 CLI")
        }
    }
}

extension AIConversationTimeline.Attempt {
    var status: String {
        switch outcome {
        case nil: phase.label
        case .success: studioText("已核验")
        case .local: studioText("仅本机检查")
        case .blocked: studioText("发送前拦截")
        case .stopped: studioText("已停止")
        case .failed:
            if !wasCalled { studioText("调用前失败") }
            else if issue == .validation { studioText("回复校验失败") }
            else { issue == .timeout ? studioText("已超时") : studioText("请求失败") }
        }
    }

    var symbol: String {
        switch outcome {
        case nil: "waveform"
        case .success: "checkmark.circle.fill"
        case .local: "desktopcomputer"
        case .blocked: "shield.lefthalf.filled"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch outcome {
        case nil: palette.reference
        case .success: palette.positive
        case .local: palette.reference
        case .blocked: palette.warning
        case .stopped: palette.muted
        case .failed: palette.critical
        }
    }

    var guidance: String {
        switch outcome {
        case nil: return studioText("回复通过校验后才会写入会话。")
        case .success: return studioText("本次回答已通过本地校验，仍需结合证据判断。")
        case .local: return studioText("本机检查未调用模型。")
        case .blocked: return studioText("请求未发出。请核对资源身份、证据时效和发送权限。")
        case .stopped:
            return wasCalled ? studioText("本机已停止等待。服务可能仍计费。") : studioText("在调用模型前已停止。")
        case .failed: break
        }
        switch issue {
        case .timeout, .connection, .interrupted:
            return studioText("连接中断或超时。核对网络和服务状态，重试可能消耗额度。")
        case .authorization: return studioText("请检查凭据和服务访问权限。")
        case .configuration: return studioText("请检查服务配置、模型和请求大小。")
        case .limited: return studioText("请核对额度和限流状态，稍后再试。")
        case .validation: return studioText("回复结构、内容或引用校验失败。请核对证据和模型能力。")
        case .other, nil: return studioText("本次未写入会话记忆。请返回对话查看详情。")
        }
    }
}

private func traceTime(_ value: TimeInterval) -> String {
    if value > 0 && value < 0.001 { return "<1 ms" }
    if value < 1 { return String(format: "%.0f ms", value * 1000) }
    return String(format: "%.1f s", value)
}

/// Embedded in the assistant's existing ScrollView. Timers are scoped to in-flight rows.
struct DesktopAITimelineView: View {
    private typealias Typography = DesktopAIAssistantPane.Typography

    let timeline: AIConversationTimeline
    let canRetry: UUID?
    var focus: UUID? = nil
    var visible = true
    @Environment(\.scenePhase) private var scenePhase
    let locate: (UUID) -> Void
    let retry: (UUID) -> Void
    var scroll: ScrollViewProxy? = nil

    @Environment(\.colorScheme) private var scheme
    let presentation: AITracePresentation
    @State private var selected: UUID?
    @State private var filter = Filter.all
    @State private var channel: Trace.Channel?
    @State private var preview: AITraceDocument?
    @State private var document: AITraceDocument?
    @State private var export = false
    @State private var failed = false
    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private enum Filter: CaseIterable {
        case all, issues, blocked, failed, stopped, timeout, context, snapshots

        var label: String {
            switch self {
            case .all: studioText("全部问题")
            case .blocked: studioText("本地拦截")
            case .failed: studioText("模型调用失败")
            case .stopped: studioText("用户停止")
            case .issues: studioText("异常与停止")
            case .timeout: studioText("超时请求")
            case .context: studioText("压缩与排除")
            case .snapshots: studioText("证据快照")
            }
        }

        func matches(_ entry: Trace.Entry, channel: Trace.Channel?) -> Bool {
            switch entry {
            case .snapshot: return channel == nil && (self == .all || self == .snapshots)
            case .attempt(let attempt):
                if let channel, channel != attempt.channel { return false }
                switch self {
                case .all: return true
                case .blocked: return attempt.outcome == .blocked || (attempt.outcome == .failed && !attempt.wasCalled)
                case .failed: return attempt.outcome == .failed && attempt.wasCalled
                case .stopped: return attempt.outcome == .stopped
                case .issues: return attempt.problematic
                case .timeout: return attempt.issue == .timeout
                case .context: return attempt.modified
                case .snapshots: return false
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "AI " + studioText("时间线")).font(.headline)
                Spacer(minLength: 2)
                Button { prepareExport() } label: {
                    Label(studioText("脱敏报告"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DesktopAIAssistantPane.EvidenceActionStyle())
                .disabled(timeline.attempts.isEmpty)
                .accessibilityIdentifier("aiTimelineExport")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTimelineExport))
                #endif
            }
            HStack(spacing: 3) {
                modeButton(false, studioText("概览"), "square.grid.2x2")
                modeButton(true, studioText("执行轨迹"), "chart.bar.xaxis")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiTraceMode))
                    #endif
            }
            .padding(3)
            .background(palette.well, in: .rect(cornerRadius: 9))
            if timeline.truncated {
                Text(studioText("已省略早期记录。统计仅含当前保留的请求。"))
                    .font(Typography.chatDetail).foregroundStyle(palette.warning)
            }
            if presentation.execution {
                DesktopAIExecutionTrace(timeline: timeline, visible: visible, focus: focus,
                                        canRetry: canRetry, locate: locate, retry: retry, scroll: scroll, state: presentation)
            } else {
                overview
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("aiTimeline")
        .onChange(of: focus, initial: true) {
            selected = focus
            if focus != nil { filter = .all; channel = nil }
        }
        .sheet(item: $preview) { report in reportPreview(report) }
        .fileExporter(isPresented: $export, document: document, contentType: .json, defaultFilename: "LEO-Deck-AI-Timeline") { result in
            if case .failure = result { failed = true }
            document = nil
        }
        .alert(studioText("保存失败"), isPresented: $failed) {
            Button(studioText("完成")) {}
        }
    }

    private func modeButton(_ trace: Bool, _ title: String, _ icon: String) -> some View {
        Button {
            if !trace { presentation.playing = false }
            presentation.execution = trace
        } label: {
            Label(title, systemImage: icon)
                .font(Typography.chatTitle)
                .foregroundStyle(presentation.execution == trace ? palette.reference : palette.muted)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(presentation.execution == trace ? palette.surface : Color.clear, in: .rect(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(presentation.execution == trace ? .isSelected : [])
        .accessibilityIdentifier(trace ? "aiTraceMode" : "aiTimelineOverview")
    }

    @ViewBuilder private var overview: some View {
        let items = timeline.questions.filter { question in
            question.attempts.contains { filter.matches(.attempt($0), channel: channel) }
        }
        DisclosureGroup {
            metrics
            filters
        } label: {
            Text(studioText("统计与筛选")).font(Typography.chatTitle)
        }
        .font(.callout)
        .accessibilityIdentifier("aiTimelineOptions")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiTimelineOptions))
        #endif
        if filter == .snapshots && !timeline.snapshots.isEmpty {
            LazyVStack(alignment: .leading, spacing: 9) {
                ForEach(timeline.snapshots.reversed()) { snapshot in
                    Label(studioText("证据快照 V\(snapshot.version)"), systemImage: "square.stack.3d.up")
                        .font(Typography.chatDetail.weight(.medium)).foregroundStyle(palette.configuration)
                    Text(snapshot.date, format: .dateTime.month().day().hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        } else if items.isEmpty {
            Text(studioText("暂无匹配记录。")).font(Typography.chatDetail).foregroundStyle(.secondary)
        } else {
            if filter != .all || channel != nil {
                Text(studioText("展开可查看匹配问题的所有尝试。"))
                    .font(Typography.chatDetail).foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 9) {
                ForEach(items) { question in
                    card(question).id(question.attempts.first { $0.id == focus }?.id ?? question.latest.id)
                }
            }
        }
    }

    private var metrics: some View {
        let attempts = timeline.attempts
        let completed = attempts.filter { $0.outcome == .success }
        let failures = attempts.filter { $0.outcome == .failed }
        let average = completed.isEmpty ? "—" : traceTime(completed.reduce(0) { $0 + $1.duration } / Double(completed.count))
        let retries = attempts.filter { $0.number > 1 }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 4) {
                metric(studioText("完成轮次"), String(completed.count), palette.positive)
                metric(studioText("成功平均耗时"), average, palette.reference)
                metric(studioText("失败 / 尝试"), "\(failures.count) / \(attempts.count)", failures.isEmpty ? palette.ink : palette.critical)
            }
            Text(studioText("全部保留记录 · 重试 \(retries) 次 · 最新在前"))
                .font(Typography.chatDetail).foregroundStyle(.secondary)
        }
        .padding(9)
        .background(palette.well, in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiTimelineMetrics")
    }

    private func metric(_ title: String, _ value: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Typography.chatDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: value).font(.callout.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var filters: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(Filter.allCases, id: \.self) { value in
                    Button { filter = value; selected = nil; if value == .snapshots { channel = nil } } label: {
                        if filter == value { Label(value.label, systemImage: "checkmark") }
                        else { Text(value.label) }
                    }
                }
            } label: {
                filterLabel { Label(filter.label, systemImage: "line.3.horizontal.decrease.circle") }
            }
            .accessibilityIdentifier("aiTimelineFilter")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiTimelineFilter))
            #endif
            if filter != .snapshots {
                Menu {
                    Button(studioText("全部服务")) { channel = nil; selected = nil }
                    ForEach(Trace.Channel.allCases.filter { value in timeline.attempts.contains { $0.channel == value } }, id: \.self) { value in
                        Button(value.label) { channel = value; selected = nil }
                    }
                } label: {
                    filterLabel { Text(channel?.label ?? studioText("全部服务")) }
                }
                .accessibilityIdentifier("aiTimelineChannel")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiTimelineChannel))
                #endif
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(DesktopAIAssistantPane.EvidenceActionStyle())
    }

    private func filterLabel(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 6) {
            content()
            Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
        }
    }

    private func card(_ question: Trace.Question) -> some View {
        let attempt = question.latest
        let expanded = question.attempts.contains { $0.id == selected }
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                selected = expanded ? nil : attempt.id
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: attempt.symbol).foregroundStyle(attempt.color(palette))
                        Text(studioText("问题 \(attempt.question) · 第 \(attempt.number) 次尝试") + (attempt.answer.map { " → #\($0)" } ?? ""))
                            .font(.callout.weight(.semibold))
                        Spacer(minLength: 2)
                        Text(attempt.date, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .help(attempt.date.formatted())
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(attempt.status).foregroundStyle(attempt.color(palette))
                        Text(verbatim: "· " + attempt.channel.label + " · V\(attempt.version)")
                            .font(Typography.chatDetail).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if visible && scenePhase == .active && attempt.outcome == nil {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text(verbatim: traceTime(attempt.duration)).monospacedDigit()
                            }
                        } else {
                            Text(verbatim: traceTime(attempt.duration)).monospacedDigit()
                        }
                    }
                    .font(Typography.chatDetail.weight(.medium))
                    Text(studioText("原文 \(attempt.full.count) 轮 · 摘要 \(attempt.summarized.count) 轮 · 排除 \(attempt.excluded.count) 轮"))
                        .font(Typography.chatDetail).foregroundStyle(.secondary)
                    if attempt.outcome != nil && attempt.duration > 0 {
                        durationBar(attempt)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("aiTimelineAttempt.\(attempt.turn).\(attempt.number)")
            .accessibilityHint(expanded ? studioText("收起请求详情") : studioText("展开请求详情"))
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiTimelineAttempt(attempt.id), message: expanded ? "expanded" : "collapsed"))
            #endif
            if expanded {
                ForEach(question.attempts.reversed()) { item in
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        Label(studioText("尝试 \(item.number)"), systemImage: item.symbol)
                        Text(item.status)
                        Spacer(minLength: 0)
                        Text(verbatim: traceTime(item.duration)).monospacedDigit()
                    }
                    .foregroundStyle(item.color(palette)).font(.callout.weight(.medium))
                    detail(studioText("调用通道"), item.channel.label)
                    detail(studioText("证据采集时间"), "V\(item.version) · " + item.capturedAt.formatted(date: .abbreviated, time: .standard))
                    if let previous = question.attempts.last(where: { $0.number < item.number }), previous.version != item.version {
                        Label(studioText("更新证据 V\(previous.version) → V\(item.version)"), systemImage: "arrow.triangle.2.circlepath")
                            .font(Typography.chatDetail).foregroundStyle(palette.configuration)
                    }
                    details(item)
                }
            }
        }
        .padding(10)
        .background(expanded ? palette.reference.opacity(0.05) : palette.surface, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(expanded ? palette.reference : palette.border) }
    }

    private func durationBar(_ attempt: Trace.Attempt) -> some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(attempt.steps, id: \.phase) { step in
                    let ratio = (attempt.seconds(step.phase) ?? 0) / max(attempt.duration, 0.000001)
                    Rectangle().fill(step.phase.color(palette)).frame(width: geometry.size.width * ratio)
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 5)
        .accessibilityHidden(true)
        .help(studioText("每段表示该阶段占本次总耗时的比例。"))
    }

    private func detail(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(verbatim: value).monospacedDigit().multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(Typography.chatDetail)
    }

    private func turnNumbers(_ values: [Int]) -> String {
        if values.isEmpty { return "—" }
        let missing = values.filter { $0 == 0 }.count
        let named = values.filter { $0 > 0 }.map { "#\($0)" }
        return (named + (missing == 0 ? [] : [studioText("另有 \(missing) 轮无记录")])).joined(separator: ", ")
    }

    @ViewBuilder private func details(_ a: Trace.Attempt) -> some View {
        if let trace = a.investigation {
            AIInvestigationTraceView(run: trace, showStage: true, palette: palette)
        }
        Text(studioText("分阶段耗时")).font(Typography.chatTitle)
        if a.ended != nil, let longest = a.steps.max(by: { (a.seconds($0.phase) ?? 0) < (a.seconds($1.phase) ?? 0) }) {
            DesktopLocalGuide(label: studioText("定位耗时阶段"), lines: [
                longest.phase.label + " · " + traceTime(a.seconds(longest.phase) ?? 0),
                a.wasCalled ? studioText("分开核对采集、模型等待与回复校验。总耗时不能单独定位故障。")
                    : studioText("本轮尚未调用模型，先核对采集和访问权限。")
            ])
        }
        ForEach(a.steps, id: \.phase) { step in
            HStack(spacing: 5) {
                Circle().fill(step.phase.color(palette)).frame(width: 7, height: 7)
                let label = step.phase == .waiting && a.outcome == .success && a.firstContent == nil
                    ? studioText("调用至完整回复") : step.phase.label
                if visible && scenePhase == .active && step.phase == a.phase && a.outcome == nil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        detail(label, traceTime(a.seconds(step.phase) ?? 0))
                    }
                } else {
                    detail(label, traceTime(a.seconds(step.phase) ?? 0))
                }
            }
        }
        detail(studioText("已调用模型"), a.wasCalled ? studioText("是") : studioText("否"))
        detail(studioText("首段内容延迟"), a.firstContent.map(traceTime) ?? studioText("不可观测"))
        Divider()
        Text(studioText("本次上下文")).font(Typography.chatTitle)
        detail(studioText("证据模式"), a.historical ? studioText("原快照") : studioText("实时诊断"))
        detail(studioText("证据数量"), "\(a.evidence)")
        detail(studioText("请求大小"), "\(a.bytes) B")
        detail(studioText("完整问答"), turnNumbers(a.full))
        detail(studioText("历史摘要"), turnNumbers(a.summarized))
        detail(studioText("排除问答"), turnNumbers(a.excluded))
        if !a.summarized.isEmpty {
            Text(studioText("摘要用于节省请求空间，旧证据仅供历史参考。"))
                .font(Typography.chatDetail).foregroundStyle(.secondary)
        }
        if a.discarded {
            Label(studioText("迟到回复已丢弃"), systemImage: "clock.badge.xmark")
                .font(Typography.chatDetail).foregroundStyle(palette.warning)
        }
        Text(a.guidance).font(Typography.chatDetail).foregroundStyle(attemptTint(a))
            .fixedSize(horizontal: false, vertical: true)
        if a.outcome == .success {
            Button(studioText("定位到对话")) { locate(a.turnID) }
                .buttonStyle(TimelineActionStyle(tint: palette.reference))
                .accessibilityIdentifier("aiTimelineLocate")
        } else if canRetry == a.id, a.outcome != nil {
            Button(studioText("重试本轮")) { retry(a.id) }
                .buttonStyle(TimelineActionStyle(tint: palette.reference, prominent: true))
                .accessibilityIdentifier("aiTimelineRetry")
        }
    }

    private struct TimelineActionStyle: ButtonStyle {
        let tint: Color
        var prominent = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(prominent ? Typography.chatTitle : Typography.chatDetail)
                .foregroundStyle(tint)
                .padding(.horizontal, prominent ? 10 : 8)
                .frame(minHeight: prominent ? 26 : 24)
                .background(tint.opacity(configuration.isPressed ? 0.2 : 0.11),
                            in: .rect(cornerRadius: prominent ? 6 : 5))
                .contentShape(Rectangle())
        }
    }

    private func attemptTint(_ attempt: Trace.Attempt) -> Color {
        attempt.problematic ? palette.warning : palette.muted
    }

    private func prepareExport() {
        do { preview = try AITraceDocument(timeline.redactedJSON()) }
        catch { failed = true }
    }

    private func reportPreview(_ report: AITraceDocument) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("预览脱敏报告")).font(.headline)
            Text(studioText("报告包含此会话全部保留请求的耗时、计数和结果，已省略消息原文、资源标识、地址和凭据。"))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: report.content).font(.caption.monospaced())
                    .textSelection(.enabled).fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(8).background(palette.well, in: .rect(cornerRadius: 8))
            HStack {
                Spacer()
                Button(studioText("取消")) { preview = nil }.keyboardShortcut(.cancelAction)
                Button(studioText("保存 JSON…")) {
                    document = report
                    preview = nil
                    export = true
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("aiTimelineSave")
            }
        }
        .padding(18)
        .frame(minWidth: 340, idealWidth: 485, minHeight: 280, idealHeight: 400)
    }
}
