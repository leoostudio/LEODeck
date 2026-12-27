import SwiftUI

/// Groups cards using the space offered by the workspace, which is already measured in points.
/// One layout keeps the same subviews alive when a window crosses a width or display boundary.
struct DesktopPulseGrid: Layout {
    let minimumColumnWidth: CGFloat
    let columnOptions: [Int]
    var spacing: CGFloat = 12

    private func columns(for width: CGFloat) -> Int {
        columnOptions.last {
            CGFloat($0) * minimumColumnWidth + CGFloat($0 - 1) * spacing <= width
        } ?? 1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maximumColumns = columnOptions.last ?? 1
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
            ?? minimumColumnWidth * CGFloat(maximumColumns) + spacing * CGFloat(maximumColumns - 1)
        let grid = measure(width: width, subviews: subviews)
        return .init(width: width, height: grid.rowHeights.reduce(0, +) + spacing * CGFloat(max(0, grid.rowHeights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = measure(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (row, height) in grid.rowHeights.enumerated() {
            for column in 0..<grid.columns {
                let index = row * grid.columns + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (grid.columnWidth + spacing)
                subviews[index].place(at: .init(x: x, y: y), anchor: .topLeading,
                                      proposal: .init(width: grid.columnWidth, height: nil))
            }
            y += height + spacing
        }
    }

    private func measure(width: CGFloat, subviews: Subviews) -> (columns: Int, columnWidth: CGFloat, rowHeights: [CGFloat]) {
        let count = min(columns(for: width), max(1, subviews.count))
        let columnWidth = max(0, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        let proposal = ProposedViewSize(width: columnWidth, height: nil)
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + count - 1) / count)
        for (index, subview) in subviews.enumerated() {
            heights[index / count] = max(heights[index / count], subview.sizeThatFits(proposal).height)
        }
        return (count, columnWidth, heights)
    }
}

struct DesktopPulsePanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var fill: Color?
    @ViewBuilder var content: Content

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(fill ?? palette.surface, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border).allowsHitTesting(false) }
    }
}

extension AIConversationSession {
    /// The overview and window picker share visibility and priority rules. A background
    /// reply may have arrived since sessions were last reordered by select(_:).
    static func visibleByActivity(_ sessions: [AIConversationSession]) -> [AIConversationSession] {
        sessions.filter { !$0.archived && !$0.expired }.sorted {
            if ($0.phase == .idle) != ($1.phase == .idle) { return $0.phase != .idle }
            if $0.hasTask != $1.hasTask { return $0.hasTask }
            if $0.queue.isEmpty != $1.queue.isEmpty { return !$0.queue.isEmpty }
            if $0.unread != $1.unread { return $0.unread }
            return $0.touched > $1.touched
        }
    }

    var activityStatus: (label: String, symbol: String, color: Color) {
        if investigation?.phase == .awaitingApproval { return (studioText("待确认"), "lock.open", .orange) }
        if phase == .sending { return (studioText("分析中"), "waveform", .accentColor) }
        if phase == .collecting { return (studioText("采集中"), "arrow.triangle.2.circlepath", .secondary) }
        if taskPlan != nil { return (studioText("等待授权"), "lock.open", .orange) }
        if approval != nil { return (studioText("待确认"), "doc.text.magnifyingglass", .orange) }
        if hasTask || !queue.isEmpty { return (studioText("待处理"), "text.line.first.and.arrowtriangle.forward", .accentColor) }
        if issue != nil {
            if timeline.attempts.last?.outcome == .stopped { return (studioText("已停止"), "pause.circle", .secondary) }
            if timeline.attempts.last?.outcome == .failed { return (studioText("请求失败"), "exclamationmark.circle", .red) }
            return (studioText("需关注"), "exclamationmark.triangle", .orange)
        }
        if unread { return (studioText("新回复"), "circle.fill", .accentColor) }
        if !failures.isEmpty { return (studioText("未完成"), "arrow.clockwise.circle", .orange) }
        if recoveryConfirmed { return (studioText("已恢复 · 人工确认"), "checkmark.circle", .green) }
        if !question.trimmed.isEmpty { return (studioText("草稿"), "pencil", .secondary) }
        if let local = localAnswers.last, local.date > (turns.last?.createdAt ?? .distantPast) {
            return (studioText("本机核对"), "desktopcomputer", .secondary)
        }
        if mode == .resource, let scope, scope.isPod, let last = turns.last,
           !last.input.evidence.contains(where: { excluded.contains($0.kind) }) {
            let policy = AIPrivacyPolicy.load(scope.connection, from: .standard)
            let keys = UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? ""
            if verification.checklist(turns: [last], omitted: omitted, policy: policy,
                                      customKeys: keys, expired: expired).contains(where: \.unresolved) {
                return (studioText("待核验"), "circle.dashed", .orange)
            }
        }
        if turns.isEmpty && !isInspection { return (studioText("已就绪"), "bubble.left", .secondary) }
        if mode == .resource { return (studioText("排查中"), "magnifyingglass", .secondary) }
        return (studioText("已完成"), "checkmark.circle", .secondary)
    }
}

/// Isolate assistant updates and the draft from DesktopPulse's resource grids.
struct DesktopPulseAI: View {
    let workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    let suggestions: [String]
    @Environment(\.colorScheme) private var scheme
    @State private var question = ""

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        let items = AIConversationSession.visibleByActivity(assistant.sessions)
        DesktopPulsePanel {
            ViewThatFits(in: .horizontal) {
                HStack { title(items.count); Spacer(minLength: 8); actions }
                VStack(alignment: .leading, spacing: 5) { title(items.count); actions }
            }
            let approvals = items.filter { $0.approval != nil || $0.taskPlan != nil || $0.investigation?.approval != nil }
            let checks = items.filter { $0.verification.records.values.contains { $0.verdict == nil || $0.verdict == .insufficient } }
            let unread = items.filter(\.unread)
            if !approvals.isEmpty || !checks.isEmpty || !unread.isEmpty {
                HStack(spacing: 10) {
                    pendingMenu(studioText("待确认"), approvals)
                    pendingMenu(studioText("待核验"), checks)
                    pendingMenu(studioText("未读"), unread)
                }
            }
            ForEach(items.prefix(3)) { item in
                Divider()
                session(item)
            }
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(palette.reference).accessibilityHidden(true)
                TextField(studioText("询问当前集群…"), text: $question)
                    .textFieldStyle(.plain).onSubmit { compose() }
                    .accessibilityIdentifier("pulseAIQuestion")
                Menu {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) { workspace.startAIChat(.cluster, question: suggestion) }
                    }
                } label: {
                    Label(studioText("建议问题"), systemImage: "lightbulb")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help(studioText("建议问题"))
                .accessibilityIdentifier("pulseAISuggestions")
                Button(action: compose) {
                    Label(studioText("在 AI 助手中预览问题"), systemImage: "arrow.up.circle.fill")
                        .labelStyle(.iconOnly).font(.title2)
                }
                .buttonStyle(.borderless).help(studioText("在 AI 助手中预览问题"))
                .accessibilityIdentifier("pulseAICompose")
            }
            .padding(8)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.reference.opacity(0.4)).allowsHitTesting(false) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pulseAISessions")
    }

    private func compose() {
        if workspace.startAIChat(.cluster, question: question.trimmed) { question = "" }
    }

    private func title(_ count: Int) -> some View {
        HStack(spacing: 5) {
            Label(studioText("AI 会话"), systemImage: "sparkles").font(.headline).foregroundStyle(palette.reference)
            Text(count.formatted()).font(.caption).foregroundStyle(palette.muted)
        }.fixedSize()
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button(studioText("查看全部")) { workspace.showAIConversationCenter() }
                .buttonStyle(.link).accessibilityIdentifier("pulseAIAll")
            Button { workspace.startAIChat(.cluster) } label: {
                Label(studioText("新对话"), systemImage: "plus")
            }.accessibilityIdentifier("pulseAINew")
        }.fixedSize().controlSize(.small)
    }

    @ViewBuilder private func pendingMenu(_ title: String, _ sessions: [AIConversationSession]) -> some View {
        if !sessions.isEmpty {
            Menu {
                forEachSession(sessions)
            } label: {
                Text(title + " · " + String(sessions.count))
            }.menuStyle(.borderlessButton).fixedSize().font(.caption)
        }
    }

    private func forEachSession(_ sessions: [AIConversationSession]) -> some View {
        ForEach(sessions) { item in
            Button { workspace.resumeAIConversation(item) } label: {
                Text(verbatim: item.displayTitle + " · " + (item.scope?.title ?? "—"))
            }
        }
    }

    private func session(_ item: AIConversationSession) -> some View {
        let status = item.activityStatus
        let symbol = item.mode == .resource ? item.scope?.pod.kind.symbol : item.mode.symbol
        return Button { workspace.resumeAIConversation(item) } label: {
            HStack(spacing: 9) {
                Image(systemName: item.isInspection ? "waveform.path.ecg" : symbol ?? item.mode.symbol)
                    .foregroundStyle(palette.reference)
                    .frame(width: 28, height: 28)
                    .background(palette.reference.opacity(0.1), in: .rect(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.displayTitle).font(.callout.weight(.medium)).lineLimit(1)
                        .truncationMode(.middle).help(item.displayTitle)
                    if let scope = item.scope {
                        Text(verbatim: scope.title).font(.caption).foregroundStyle(palette.muted)
                            .lineLimit(1).truncationMode(.middle).help(scope.title)
                    }
                }
                Spacer(minLength: 2)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { state(status); timestamp(item) }.fixedSize()
                    VStack(alignment: .trailing, spacing: 2) { state(status); timestamp(item) }.fixedSize()
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
            }
            .padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pulseAIResume")
    }

    private func state(_ status: (label: String, symbol: String, color: Color)) -> some View {
        Label(status.label, systemImage: status.symbol).font(.caption).foregroundStyle(status.color)
    }

    private func timestamp(_ item: AIConversationSession) -> some View {
        Group {
            if let attempt = item.pending {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(verbatim: "\(attempt.started.duration(to: .now).components.seconds) s")
                }
            } else {
                TimelineView(.periodic(from: .now, by: 15)) { tick in
                    if tick.date.timeIntervalSince(item.touched) < 15 {
                        Text(studioText("刚刚"))
                    } else {
                        Text(item.touched, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                    }
                }
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
    }
}
