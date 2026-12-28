import SwiftUI

/// Groups cards using the space offered by the workspace, which is already measured in points.
/// One layout keeps the same subviews alive when a window crosses a width or display boundary.
struct DesktopPulseGrid: Layout {
    let minimumColumnWidth: CGFloat
    let columnOptions: [Int]
    var spacing: CGFloat = 12
    var equalHeight = false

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
                                      proposal: .init(width: grid.columnWidth, height: equalHeight ? height : nil))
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
    var stretch = false
    @ViewBuilder var content: Content

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: stretch ? .infinity : nil, alignment: .topLeading)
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

private extension AIConversationSession {
    var pulseNeedsApproval: Bool {
        approval != nil || taskPlan != nil || investigation?.approval != nil || investigation?.phase == .awaitingApproval
    }

    var pulseNeedsReview: Bool {
        verification.records.values.contains { $0.verdict == nil || $0.verdict == .insufficient }
    }

    func pulseStatus(_ palette: WorkbenchPalette) -> (label: String, symbol: String, color: Color) {
        if pulseNeedsApproval { return (studioText("需确认"), "lock.open", palette.warning) }
        if pulseNeedsReview && phase == .idle && issue == nil {
            return (studioText("待核验"), "circle.dashed", palette.warning)
        }
        let status = activityStatus
        return (status.label, status.symbol, status.color == .accentColor ? palette.reference : status.color)
    }
}

@MainActor
private struct PulseChatHistory {
    let items: [AIConversationSession]
    let approvals: Int
    let reviews: Int
    let unread: Int
    let running: Int

    init(_ sessions: [AIConversationSession], in workspace: DesktopWorkspace) {
        // Keep the badge and the picker scoped to conversations that can actually resume here.
        items = AIConversationSession.visibleByActivity(sessions).filter {
            $0.scope.map(workspace.matchesAIEnvironment) == true
        }
        approvals = items.count(where: \.pulseNeedsApproval)
        reviews = items.count(where: \.pulseNeedsReview)
        unread = items.count(where: \.unread)
        running = items.count { $0.phase != .idle }
    }

    var help: String {
        var parts = [studioText("会话历史")]
        if approvals > 0 { parts.append(studioText("待确认会话 \(approvals)")) }
        if unread > 0 { parts.append(studioText("未读会话 \(unread)")) }
        if running > 0 { parts.append(studioText("分析中 \(running)")) }
        if reviews > 0 { parts.append(studioText("待核验会话 \(reviews)")) }
        return parts.joined(separator: " · ")
    }
}

/// Isolate assistant updates and the draft from DesktopPulse's resource grids.
struct PulseAIComposer: View {
    private static let height: CGFloat = 42
    private static let offset: CGFloat = 6
    static let clearance = height + offset + 10

    let workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    let suggestions: [String]
    let palette: WorkbenchPalette
    @Binding var question: String
    @FocusState private var focused: Bool
    @State private var showingHistory = false

    var body: some View {
        let history = PulseChatHistory(assistant.sessions, in: workspace)
        let outline = RoundedRectangle(cornerRadius: 20, style: .circular)
        HStack(spacing: 10) {
            Group {
                if history.running > 0 {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sparkles").font(.title3).foregroundStyle(palette.reference)
                }
            }
            .frame(width: 18).accessibilityHidden(true)
            TextField(studioText("询问当前集群…"), text: $question)
                .textFieldStyle(.plain).font(.body)
                .focused($focused)
                .frame(minHeight: 38).contentShape(Rectangle())
                .onTapGesture { focused = true }
                .onSubmit { compose() }
                .accessibilityIdentifier("pulseAIQuestion")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.pulseQuestion))
                #endif
            historyButton(history)
            Menu {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button(suggestion) { workspace.startAIChat(.cluster, question: suggestion) }
                }
            } label: {
                Label(studioText("建议问题"), systemImage: "lightbulb")
                    .labelStyle(.iconOnly).font(.title3)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(studioText("建议问题"))
            .accessibilityIdentifier("pulseAISuggestions")
            Button(action: compose) {
                Label(studioText("在 AI 助手中预览问题"), systemImage: "arrow.up.circle.fill")
                    .labelStyle(.iconOnly).font(.system(size: 26))
                    .foregroundStyle(question.trimmed.isEmpty ? palette.muted : Color.accentColor)
            }
            .buttonStyle(.plain).disabled(question.trimmed.isEmpty)
            .help(studioText("在 AI 助手中预览问题"))
            .accessibilityIdentifier("pulseAICompose")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.pulsePreview, message: question.trimmed.isEmpty ? "empty" : "ready"))
            #endif
        }
        .padding(.leading, 16).padding(.trailing, 9)
        .frame(maxWidth: 440, minHeight: Self.height)
        .background(.regularMaterial, in: outline)
        .overlay {
            outline.strokeBorder(focused ? palette.reference : palette.muted.opacity(0.4),
                                 lineWidth: focused ? 1.5 : 1).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(palette.scheme == .dark ? 0.28 : 0.12), radius: 8, y: 3)
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.pulseComposer))
        #endif
        .padding(.horizontal, 12).padding(.bottom, Self.offset)
    }

    private func historyButton(_ history: PulseChatHistory) -> some View {
        Button { showingHistory.toggle() } label: {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(showingHistory ? palette.reference : palette.muted)
                .frame(width: 26, height: 30)
                .overlay(alignment: .topTrailing) {
                    if history.approvals > 0 || history.unread > 0 {
                        let approval = history.approvals > 0
                        Text(verbatim: approval ? "!" : String(history.unread))
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(approval ? Color.black : .white)
                            .frame(width: 14, height: 14)
                            .background(approval ? Color.orange : .blue, in: Circle())
                            .offset(x: 4, y: -1)
                    } else if history.reviews > 0 {
                        Circle().fill(.orange).frame(width: 7, height: 7).offset(y: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(history.help)
        .accessibilityLabel(history.help)
        .accessibilityIdentifier("pulseAIHistory")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.pulseHistory, message: history.help))
        #endif
        .popover(isPresented: $showingHistory, arrowEdge: .bottom) {
            PulseChatHistoryPicker(workspace: workspace, assistant: assistant)
        }
    }

    private func compose() {
        let draft = question.trimmed
        guard !draft.isEmpty else { return }
        if workspace.startAIChat(.cluster, question: draft) { question = "" }
    }
}

private struct PulseChatHistoryPicker: View {
    private static let rowHeight: CGFloat = 50
    let workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: UUID?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        let history = PulseChatHistory(assistant.sessions, in: workspace)
        // Stable sort keeps the shared activity order within each priority group.
        let items = history.items.sorted { $0.pulseNeedsApproval && !$1.pulseNeedsApproval }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(studioText("会话历史")).font(.headline)
                if !items.isEmpty {
                    Text(items.count.formatted()).foregroundStyle(palette.muted).font(.callout)
                }
                Spacer()
                Button {
                    dismiss()
                    workspace.startAIChat(.cluster)
                } label: {
                    Label(studioText("新对话"), systemImage: "plus")
                }
                .controlSize(.small).accessibilityIdentifier("pulseAINew")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.historyProbe(.pulseHistoryNew).allowsHitTesting(false))
                #endif
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            Divider()
            if items.isEmpty {
                Label(studioText("没有可继续的会话"), systemImage: "bubble.left.and.bubble.right")
                    .font(.callout).foregroundStyle(palette.muted).padding(.vertical, 24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { item in session(item) }
                    }
                    .padding(.horizontal, 6)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(items.count, 4)) * Self.rowHeight)
                .padding(.vertical, 5)
            }
            Divider()
            Button {
                dismiss()
                workspace.showAIConversationCenter()
            } label: {
                HStack(spacing: 5) {
                    Text(studioText("查看全部"))
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(palette.reference).frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("pulseAIAll")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.historyProbe(.pulseHistoryAll, message: String(items.count)).allowsHitTesting(false))
            #endif
        }
        .frame(width: 380)
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pulseAIHistoryPicker")
    }

    private func session(_ item: AIConversationSession) -> some View {
        let status = item.pulseStatus(palette)
        let symbol = item.mode == .resource ? item.scope?.pod.kind.symbol : item.mode.symbol
        return Button {
            dismiss()
            workspace.resumeAIConversation(item)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.isInspection ? "waveform.path.ecg" : symbol ?? item.mode.symbol)
                    .foregroundStyle(palette.reference)
                    .frame(width: 28, height: 28)
                    .background(palette.reference.opacity(0.1), in: .rect(cornerRadius: 7))
                    .overlay(alignment: .topTrailing) {
                        if item.unread && status.symbol != "circle.fill" {
                            Circle().fill(.blue).frame(width: 7, height: 7).offset(x: 1, y: -1)
                                .accessibilityLabel(studioText("未读"))
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.displayTitle).font(.callout.weight(.medium)).lineLimit(1)
                        .truncationMode(.middle).help(item.displayTitle)
                    if let scope = item.scope {
                        Text(verbatim: scope.title).font(.caption).foregroundStyle(palette.muted)
                            .lineLimit(1).truncationMode(.middle).help(scope.title)
                    }
                }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 2) {
                    Label(status.label, systemImage: status.symbol).foregroundStyle(status.color)
                    timestamp(item)
                }
                .font(.caption).fixedSize()
            }
            .padding(.horizontal, 8).frame(height: Self.rowHeight)
            .background(hovered == item.id ? palette.reference.opacity(0.12) : .clear, in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = item.id }
            else if hovered == item.id { hovered = nil }
        }
        .accessibilityIdentifier("pulseAIResume")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.historyProbe(.pulseResume(item.id)).allowsHitTesting(false))
        #endif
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
