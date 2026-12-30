import SwiftUI

private extension AIMessageMode {
    var composerTitle: String {
        switch self {
        case .supplement: studioText("补充本轮")
        case .redirect: studioText("改方向")
        case .next: studioText("下一问")
        }
    }

    var composerIcon: String {
        switch self {
        case .supplement: "text.bubble"
        case .redirect: "arrow.triangle.branch"
        case .next: "text.line.first.and.arrowtriangle.forward"
        }
    }
}

extension DesktopAIAssistantPane {
    var draftEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: assistant.current.displayTitle).font(.headline).lineLimit(1)
            TextEditor(text: $assistant.question)
                .font(Typography.message).lineSpacing(Typography.lineSpacing)
                .frame(minHeight: 175)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border))
            if isWorking { messageControls }
            HStack {
                Text(verbatim: "\(assistant.question.utf8.count) / 2048 B")
                    .font(.caption.monospacedDigit()).foregroundStyle(assistant.questionTooLong ? palette.warning : palette.muted)
                Spacer()
                Button(studioText("完成")) { expandedEditor = false; questionFocused = true }.keyboardShortcut(.cancelAction)
                Button(submitTitle, action: submitMessage)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSubmit)
            }
        }.padding().frame(minWidth: 400, idealWidth: 520, idealHeight: 310)
    }

    // Measure the editor and current controls in one layout pass. Moving the controls
    // to another row must not change the width used to decide whether they fit.
    private struct ComposerLayout: Layout {
        let draftWidth: CGFloat
        let spacious: Bool
        private let gap: CGFloat = 6

        init(question: String, font: NSFont, spacious: Bool) {
            self.spacious = spacious
            // A hard line break always needs the full-width editor. Reserve space for the caret.
            draftWidth = question.contains(where: \.isNewline) ? .infinity
                : ceil((question as NSString).size(withAttributes: [.font: font]).width) + 2
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = proposal.width ?? 0
            let frames = arrange(width: width.isFinite ? width : 0, subviews: subviews)
            return frames.editor.union(frames.tools).size
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let frames = arrange(width: bounds.width, subviews: subviews)
            for (view, frame) in zip(subviews, [frames.editor, frames.accessory, frames.service, frames.tools]) {
                view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
            }
        }

        private func arrange(width: CGFloat, subviews: Subviews) -> (editor: CGRect, accessory: CGRect, service: CGRect, tools: CGRect) {
            let tools = subviews[3].sizeThatFits(.unspecified)
            let serviceEnd = width - tools.width - gap
            let required = max(120, draftWidth)
            let inlineBudget = serviceEnd - required - 2 * gap - 1
            func serviceSize(_ budget: CGFloat) -> CGSize {
                subviews[2].sizeThatFits(.init(width: max(0, budget), height: 28))
            }
            // Give up the service name before moving the controls below the draft.
            let inlineService = serviceSize(inlineBudget)
            let stacked = spacious || inlineService.width > inlineBudget
            let service = stacked ? serviceSize(serviceEnd - 24 - gap) : inlineService
            let serviceX = spacious ? 24 + gap : serviceEnd - service.width
            // Match the editor's trailing inset to its 13pt leading inset.
            let editorWidth = max(120, stacked ? width - (spacious ? 5 : 8) : serviceX - 2 * gap - 1)
            let editor = subviews[0].sizeThatFits(.init(width: editorWidth, height: nil))
            let toolsY = stacked ? editor.height + 2 : (editor.height - tools.height) / 2
            let accessory = stacked
                ? CGRect(x: 0, y: toolsY, width: 24, height: 28)
                : CGRect(x: editorWidth + gap, y: (editor.height - 16) / 2, width: 1, height: 16)
            return (CGRect(origin: .zero, size: editor), accessory,
                    CGRect(x: serviceX, y: toolsY + (tools.height - service.height) / 2, width: service.width, height: service.height),
                    CGRect(x: max(0, width - tools.width), y: toolsY, width: tools.width, height: tools.height))
        }
    }

    func composer(_ scroll: ScrollViewProxy) -> some View {
        let draft = preview
        let inputFont = Typography.inputFont
        let placeholder = messagePlaceholder
        let spacious = tallPane && columns > 1
        let inputShape = RoundedRectangle(cornerRadius: spacious ? 15 : 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            if let run = assistant.current.investigation, let recovery = run.recovery, recovery.busy {
                HStack(spacing: 6) {
                    Label(recovery.stage + " · " + recovery.targetLabel + " · \(recovery.seconds)/300 s",
                          systemImage: "heart.text.square")
                        .lineLimit(2).truncationMode(.middle).monospacedDigit()
                    Spacer(minLength: 0)
                    Button(studioText("停止观察")) { assistant.stopGoalVerification(run.id) }
                        .buttonStyle(.link).fixedSize()
                }
                .font(Typography.detail)
                .accessibilityIdentifier("aiGoalObservationStatus")
            }
            if let handoff = workspace.currentAIHandoff, !handoff.previewsPage, let scope = assistant.scope {
                let target = scope.pod.aiDisplayTarget
                Label(studioText("本轮提问对象 · \(target)"), systemImage: "scope")
                    .font(.callout.weight(.medium)).foregroundStyle(palette.warning)
                    .lineLimit(2).truncationMode(.middle).help(scope.title)
                    .accessibilityIdentifier("aiComposerTarget")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiComposerTarget, message: target))
                    #endif
            }
            if let focus = assistant.resolvedPageFocus(for: assistant.question) {
                HStack(spacing: 6) {
                    Label(focus.label, systemImage: "scope")
                        .lineLimit(2).accessibilityIdentifier("aiPageFocus")
                    if focus.isLogSelection && !focus.matches(assistant.log) {
                        Button(studioText("附加所选日志")) { workspace.attachAISelection(focus) }
                            .buttonStyle(.link).disabled(isWorking)
                    }
                }.font(.caption).foregroundStyle(palette.reference)
            }
            if unreadBelow {
                Button(assistant.failures.isEmpty && !isWorking && assistant.current.queue.isEmpty
                       ? studioText("查看新回复 ↓") : studioText("查看新动态 ↓")) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        scroll.scrollTo("aiConversationEnd", anchor: .bottom)
                    }
                }
                .buttonStyle(.borderless).foregroundStyle(palette.reference)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("aiJumpToLatest")
            }
            if !isWorking, let plan = draft?.plan, plan.choices.count > 1 {
                Menu {
                    ForEach(plan.choices) { choice in
                        Button(choice.label + " · " + String(choice.text.prefix(72))) {
                            assistant.current.itemID = choice.id
                        }
                    }
                } label: {
                    Label(plan.item?.label ?? studioText("请选择要追问的具体内容。"), systemImage: "quote.bubble")
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("aiFollowUpTarget")
            }
            if assistant.reference != nil || !assistant.remember || !assistant.includeHistory || !assistant.related.isEmpty {
                WorkloadFilterLayout {
                    if let id = assistant.reference, let turn = assistant.turns.first(where: { $0.id == id }) {
                        Button { assistant.reference = nil } label: {
                            Label("#\(turn.number)", systemImage: "xmark.circle")
                        }
                        .accessibilityLabel(studioText("取消引用") + " #\(turn.number)")
                        .help(studioText("取消引用") + " · " + turn.input.question)
                    }
                    if !assistant.includeHistory { Text(studioText("不附带历史")) }
                    if !assistant.remember { Label(studioText("仅本轮可见"), systemImage: "eye.slash") }
                    if !assistant.related.isEmpty {
                        Label(studioText("关联资源") + " \(assistant.related.count)", systemImage: "link")
                    }
                }.font(Typography.detail).foregroundStyle(.secondary).lineLimit(1)
            }
            if isWorking {
                messageControls
            } else if assistant.current.mode != .general && (assistant.needsReview || assistant.historicalMode || assistant.isStale || (staleCapture != nil && assistant.snapshot?.capturedAt == staleCapture)) {
                WorkloadFilterLayout {
                    Label(assistant.historicalMode ? studioText("分析原快照") :
                            (assistant.needsReview ? studioText("资源状态有变化") : studioText("提交时按需更新")),
                          systemImage: assistant.historicalMode ? "clock.arrow.circlepath" : "arrow.triangle.2.circlepath")
                        .foregroundStyle(assistant.needsReview ? palette.warning : palette.muted)
                        .help(studioText("询问当前状态时将重新核对。"))
                    Button(studioText("更新证据")) {
                        assistant.refresh()
                        questionFocused = true
                    }
                    .help(studioText("刷新资源状态，不重新读取告警、日志或关联资源。"))
                    .accessibilityIdentifier("aiReviewRefresh")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiRefreshStale, action: assistant.refresh))
                    #endif
                    if assistant.locked {
                        Button(studioText("解除快照锁定")) { assistant.locked = false }
                    } else {
                        Toggle(studioText("分析原快照一次"), isOn: $assistant.oneShot)
                    }
                }.font(Typography.detail)
            }
            if let delta = assistant.current.refreshSummary, !isWorking, !assistant.isStale {
                HStack(spacing: 6) {
                    Label(delta.first ?? studioText("已更新，未检测到状态变化"), systemImage: "arrow.triangle.2.circlepath")
                        .lineLimit(1).truncationMode(.middle)
                    if !delta.isEmpty {
                        Button(studioText("查看变化") + " (\(delta.count))") { showChanges = true }
                            .fixedSize().popover(isPresented: $showChanges) {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 8) {
                                        steps("与上次采集相比", symbol: "arrow.left.arrow.right", values: delta)
                                    }.padding()
                                }.frame(width: 310, height: min(280, 84 + CGFloat(delta.count) * 40))
                            }
                    }
                    Spacer(minLength: 0)
                    Button { assistant.current.refreshSummary = nil } label: {
                        Label(studioText("关闭"), systemImage: "xmark").labelStyle(.iconOnly).frame(width: 22,height: 22)
                    }
                }.font(Typography.detail).foregroundStyle(palette.muted).buttonStyle(.borderless)
            }
            if let warning = composerWarning(draft), !isWorking || assistant.questionTooLong {
                Button { assistant.page = .evidence } label: {
                    Label(warning, systemImage: "exclamationmark.triangle").lineLimit(2)
                        .multilineTextAlignment(.leading).foregroundStyle(palette.warning)
                }
                .font(Typography.detail).buttonStyle(.plain).help(warning)
                .accessibilityIdentifier("aiRequestWarning")
            }
            ComposerLayout(question: assistant.question, font: inputFont, spacious: spacious) {
                TextField(placeholder, text: $assistant.question,
                          prompt: Text(verbatim: placeholder).foregroundStyle(palette.muted), axis: .vertical)
                    .lineLimit(1...(shortPane ? 2 : 5))
                    .font(Font(inputFont)).lineSpacing(Typography.lineSpacing)
                    .textFieldStyle(.plain)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: spacious ? 40 : 28, alignment: .topLeading)
                    .focused($questionFocused)
                    .accessibilityIdentifier("aiQuestion")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiComposer, message: String(assistant.question.utf8.count)))
                    #endif
                ViewThatFits(in: .horizontal) {
                    Button { expandedEditor = true } label: {
                        Label(studioText("展开输入框"), systemImage: "arrow.up.left.and.arrow.down.right")
                            .labelStyle(.iconOnly).frame(width: 24, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(studioText("展开输入框")).accessibilityIdentifier("aiExpandDraft")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiExpandDraft))
                    #endif
                    Rectangle().fill(palette.border).frame(width: 1, height: 16)
                }
                serviceButton(draft?.configuration ?? configuration)
                composerActions(draft)
            }
            .controlSize(.regular)
            .font(Typography.control)
            .padding(.leading, 13).padding(.trailing, spacious ? 8 : 5).padding(.vertical, spacious ? 8 : 5)
            .background(scheme == .dark ? palette.well : palette.surface, in: inputShape)
            .overlay { inputShape.strokeBorder(questionFocused ? palette.reference : palette.border) }
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiComposerRow))
            #endif
        }
        .padding(.horizontal, 12).padding(.vertical, shortPane ? 4 : 8)
        .background(palette.background)
    }

    private var isWorking: Bool { assistant.current.hasTask || assistant.phase != .idle }

    private var messagePlaceholder: String {
        guard isWorking else { return questionPlaceholder }
        switch assistant.current.messageMode {
        case .supplement: return studioText("补充信息或限制条件…")
        case .redirect: return studioText("输入新的目标…")
        case .next: return studioText("先写下一问…")
        }
    }

    private var interventionHint: String {
        switch assistant.current.messageMode {
        case .supplement:
            if let run = assistant.current.investigation, run.active, run.calls > 0 {
                return studioText("原请求已发出，补充用于下一次分析。")
            }
            if let stage = assistant.pending?.stage, stage.rawValue >= AIConversationAttempt.Stage.waiting.rawValue {
                return studioText("原请求已发出，补充用于下一次分析。")
            }
            return studioText("可继续补充信息。")
        case .redirect: return studioText("停止当前任务，按新目标重新规划。")
        case .next: return studioText("本轮完成后处理，可撤回。")
        }
    }

    private var messageControls: some View {
        let selected = assistant.current.messageMode
        let hint = interventionHint
        return HStack(spacing: 8) {
            Menu {
                ForEach([AIMessageMode.supplement, .redirect, .next], id: \.composerTitle) { mode in
                    Button {
                        assistant.current.messageMode = mode
                        questionFocused = true
                    } label: {
                        Label(mode.composerTitle, systemImage: mode == selected ? "checkmark" : mode.composerIcon)
                    }
                }
            } label: {
                Label(selected.composerTitle, systemImage: selected.composerIcon)
                    .frame(minHeight: 22).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityIdentifier("aiMessageMode")
            .accessibilityHint(hint)
            Text(verbatim: hint).foregroundStyle(.secondary).lineLimit(2).help(hint)
        }
        .font(Typography.detail)
    }

    private func composerActions(_ draft: AIRequestPreview?) -> some View {
        HStack(spacing: 6) {
            contextControls(draft).frame(height: 28)
            if assistant.scope?.supportsGoalMode == true && !isWorking && !assistant.expired {
                Button { showingInvestigation = true } label: {
                    if tallPane && columns > 1 {
                        Label(studioText("目标模式"), systemImage: "scope")
                            .frame(height: 28).contentShape(Rectangle())
                    } else {
                        Image(systemName: "scope").frame(width: 24, height: 28)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(palette.reference)
                .disabled(assistant.current.investigation?.recovery?.busy == true)
                .accessibilityIdentifier("aiInvestigation")
                .accessibilityLabel(studioText("目标模式…"))
                .help(studioText("目标模式…"))
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiInvestigation))
                #endif
            }
            sendButton
        }
    }

    private func toggleContextPanel() {
        if columns == 1 { showingMemory = true }
        else { rightPanel.toggle() }
    }

    private func contextControls(_ draft: AIRequestPreview?) -> some View {
        let count = draft?.input.evidence.count ?? assistant.evidence.count
        let pairs = draft?.plan.full.count ?? 0
        let summaries = draft?.plan.summarized.count ?? 0
        let revision = assistant.current.mode == .general ? "" : studioText("快照") + " V\(assistant.current.revision) · "
        let info = revision + "\(pairs) " + studioText("轮原文") + " · \(summaries) " + studioText("条摘要")
        let history = assistant.includeHistory ? studioText("历史 \(pairs + summaries) 轮") : studioText("不附带历史")
        let total = pairs + summaries
        return HStack(spacing: 6) {
            if assistant.current.mode != .general {
                Button { showingAttachments.toggle() } label: {
                    contextIcon(Image(systemName: "paperclip"), count: "\(count)")
                }
                .accessibilityLabel(studioText("\(count) 项证据"))
                .help(studioText("\(count) 项证据"))
                .disabled(assistant.snapshot == nil)
                .popover(isPresented: $showingAttachments, arrowEdge: .top) { attachments }
                .accessibilityIdentifier("aiAttachments")
                .fixedSize()
            }
            if draft?.input.logCapturedAt != nil || (draft == nil && assistant.log != nil && !assistant.excluded.contains(.log)) {
                Label {
                    Text(studioText("日志") + " ×1").font(Typography.chatDetail)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(palette.warning).fixedSize()
            }
            Button(action: toggleContextPanel) {
                contextIcon(assistant.locked ? Image(systemName: "lock") : Image("AIMemory"),
                            count: assistant.includeHistory ? (total > 0 ? String(total) : nil) : "–")
            }
            .fixedSize()
            .accessibilityLabel(studioText("本轮上下文"))
            .accessibilityValue(assistant.includeHistory ? info : history)
            .accessibilityIdentifier("aiMemory")
            .help(studioText("本轮上下文") + " · " + history + " · " + info)
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiMemory, message: String(columns), action: toggleContextPanel))
            #endif
            if let configuration, let draft {
                previewButton(configuration, preview: draft, presentation: .composer)
            }
        }
        .buttonStyle(.borderless).font(Typography.detail).lineLimit(1)
        .foregroundStyle(palette.reference)
        .fixedSize()
    }

    private func contextIcon(_ icon: Image, count: String?) -> some View {
        HStack(spacing: 3) {
            icon
            if let count { Text(count).font(Typography.chatDetail).monospacedDigit() }
        }
        .frame(minWidth: 24, minHeight: 24)
        .contentShape(Rectangle())
    }

    private var questionPlaceholder: String {
        switch assistant.current.mode {
        case .general: studioText("输入问题…")
        case .cluster: studioText("询问当前集群…")
        case .resource: if let name = assistant.scope?.pod.name { studioText("询问 \(name)…") } else { studioText("询问当前资源…") }
        }
    }

    func composerWarning(_ draft: AIRequestPreview?) -> String? {
        if assistant.offlineOnly && configuration?.mode != .cli { return studioText("仅允许离线 CLI") }
        if assistant.questionTooLong { return studioText("问题太长，请缩短后再发送。") }
        if let issue = draft?.issue { return issue }
        if let draft, draft.input.question != assistant.question.trimmed {
            return studioText("问题中的敏感内容已遮盖：\(draft.input.question)")
        }
        if draft?.input.chatMode == AIChatMode.general.rawValue { return nil }
        if assistant.current.mode != .general, let draft, draft.input.evidence.isEmpty { return studioText("请至少选择一项证据。") }
        if let draft, draft.input.evidence.count < assistant.evidence.count {
            return studioText("已精简请求，请核对完整预览。")
        }
        if !assistant.excluded.contains(.log), let warning = assistant.snapshot?.logNotices.first { return warning }
        if let draft, let notice = draft.notices.last(where: { $0 != studioText("包含上次快照与本次状态的对比。") }),
           (draft.input.logCapturedAt != nil || draft.historyCount < assistant.turns.count) {
            return notice
        }
        return nil
    }

    private struct ComposerActionStyle: ButtonStyle {
        let palette: WorkbenchPalette
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .labelStyle(.iconOnly)
                .frame(width: 28, height: 28)
                .foregroundStyle(palette.filledText)
                .background(palette.ink, in: Circle())
                .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.36)
                .contentShape(Circle())
        }
    }

    private var submitTitle: String {
        if isWorking { return assistant.current.messageMode.composerTitle }
        if assistant.historicalMode { return studioText("分析原快照") }
        return studioText(configuration?.mode == .cli ? "本地运行" : "发送")
    }

    private var canSubmit: Bool {
        assistant.current.investigation?.recovery?.busy != true &&
            !assistant.question.trimmed.isEmpty && !assistant.questionTooLong && !assistant.expired && assistant.failedTarget == nil
    }

    private func submitMessage() {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return }
        let handoff = workspace.currentAIHandoff
        guard canSubmit, handoff?.previewsPage != true else { return }
        assistant.submit(configuration, mode: isWorking ? assistant.current.messageMode : .next,
                         reviewTarget: handoff != nil)
        followSubmission = assistant.question.isEmpty && (isWorking || !assistant.current.queue.isEmpty)
        expandedEditor = false
        questionFocused = true
    }

    private var sendButton: some View {
        let title = submitTitle
        return Button(action: submitMessage) {
            Label(title, systemImage: "arrow.up").font(.system(size: 15, weight: .semibold))
        }
        .buttonStyle(ComposerActionStyle(palette: palette))
        .help(title + " · ⌘↩")
        .keyboardShortcut(expandedEditor ? nil : KeyboardShortcut(.return, modifiers: .command))
        .disabled(!canSubmit)
        .accessibilityIdentifier("aiSend")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiSend, message: title))
        #endif
    }

    /// Submitted questions and the confirmation belong to the conversation, not the editor.
    /// Keep the composer reachable even if a request fills the entire conversation viewport.
    @ViewBuilder var pendingSubmissions: some View {
        let state = assistant.current
        if !state.expired {
            if state.phase != .sending, state.taskPlan == nil, let question = state.submittedQuestion {
                questionBubble(state.approval?.input.question ?? question)
            }
            if let draft = state.approval {
                submissionReview(draft)
            }
            if !state.queue.isEmpty {
                queuedMessages(state)
            }
        }
    }

    private func queuedMessages(_ state: AIConversationSession) -> some View {
        let queue = state.queue
        let canReplan = state.phase == .sending && state.investigation?.active != true && queue.contains { $0.mode == .supplement }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(studioText("待处理") + " · \(queue.count)", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                if canReplan {
                    Button(studioText("停止并重查")) {
                        guard state === assistant.current else { return }
                        assistant.replan()
                    }
                    .accessibilityIdentifier("aiReplan")
                } else if !isWorking {
                    Button(studioText("继续处理")) {
                        guard state === assistant.current else { return }
                        assistant.processQueue()
                    }
                    .accessibilityIdentifier("aiProcessQueue")
                }
            }
            if canReplan {
                Text(studioText("原请求未包含补充。停止本地等待后，原请求仍可能计费。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if queue.count > 2 {
                DisclosureGroup(studioText("更早的消息") + " (\(queue.count - 2))") {
                    ForEach(queue.dropLast(2)) { queuedMessage($0) }
                }
            }
            ForEach(queue.suffix(2)) { queuedMessage($0) }
        }
        .font(Typography.detail)
        .buttonStyle(.borderless)
        .padding(9)
        .background(palette.reference.opacity(0.05), in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiQueuedMessages")
    }

    private func queuedMessage(_ message: AIQueuedMessage) -> some View {
        let text = AIEvidenceText.redact(message.text)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: message.mode.composerTitle).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: text).lineLimit(2).help(text).textSelection(.enabled)
            Spacer(minLength: 0)
            Button(studioText(assistant.question.isEmpty ? "撤回并编辑" : "撤回")) {
                let editing = assistant.question.isEmpty
                assistant.withdraw(message.id)
                if editing && isWorking { assistant.current.messageMode = message.mode }
                questionFocused = true
            }
            .fixedSize()
            .accessibilityIdentifier("aiWithdraw.\(message.id)")
        }
    }

    private func submissionReview(_ draft: AIRequestPreview) -> some View {
        let state = assistant.current
        let hasLog = draft.input.evidence.contains { $0.kind == .log }
        return VStack(alignment: .leading, spacing: 7) {
            Text(studioText(draft.canSend ? "确认发送内容" : "请核对本次请求"))
                .font(Typography.conversation.weight(.medium))
            if let scope = state.scope, scope.mode == .resource {
                Text(verbatim: scope.pod.aiDisplayTarget).font(.callout.weight(.medium))
            }
            destinationDetails(draft.configuration)
            if usesHTTP(draft.configuration) { StudioHTTPWarning() }
            if draft.plan.historical {
                Label(studioText("分析原快照"), systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(palette.warning)
            }
            if let delta = state.refreshSummary, !delta.isEmpty {
                Label(delta.joined(separator: " · "), systemImage: "arrow.left.arrow.right")
                    .foregroundStyle(palette.warning).fixedSize(horizontal: false, vertical: true)
            }
            WorkloadFilterLayout {
                Text(studioText("\(draft.input.evidence.count) 项证据"))
                if hasLog {
                    Button {
                        guard state === assistant.current, state.approval?.id == draft.id else { return }
                        assistant.excluded.insert(.log)
                        rebuildApproval()
                    } label: {
                        Label(studioText("移除日志"), systemImage: "xmark.circle")
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("aiRemoveSubmittedLog")
                }
                Text(verbatim: draft.plan.label)
                Text(verbatim: String(format: "%.1f KiB", Double(draft.byteCount) / 1024)).monospacedDigit()
            }.foregroundStyle(.secondary)
            requestNotices(draft)
            DisclosureGroup(studioText("预览完整请求")) {
                requestMessages(draft).padding(.top, 6)
            }
            .accessibilityIdentifier("aiInlineRequestPreview")
            grantSendPicker(draft)
            WorkloadFilterLayout {
                if draft.canSend {
                    Button(studioText(draft.configuration.mode == .cli ? "运行本地诊断" : "确认发送")) {
                        guard state === assistant.current else { return }
                        assistant.confirmApproval(draft)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.phase != .idle)
                    .accessibilityIdentifier("aiConfirmSend")
                } else {
                    Button(studioText("重新预览"), action: rebuildApproval)
                        .accessibilityIdentifier("aiRebuildApproval")
                }
                Button(studioText("取消")) {
                    guard state === assistant.current, state.approval?.id == draft.id else { return }
                    assistant.cancelApproval()
                    questionFocused = true
                }
                .accessibilityIdentifier("aiCancelSubmission")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiCancelReview))
                #endif
            }
        }
        .font(Typography.detail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.reference.opacity(0.06), in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiInlineConfirmation")
    }

    /// Rebuild the pending question only. An attachment edit must never invoke the model,
    /// reuse an old approval or consume whatever is now being typed in the composer.
    private func rebuildApproval() {
        let state = assistant.current
        guard let work = state.submission, state.approval != nil, state.phase == .idle,
              let target = work.configuration else { return }
        guard let updated = assistant.preview(for: target, historical: work.historical, work: work) else {
            assistant.cancelApproval()
            return
        }
        state.approval = updated
    }

    func requestMessages(_ draft: AIRequestPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(draft.messages.enumerated()), id: \.offset) { entry in
                Text(verbatim: entry.element.role.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                Text(verbatim: entry.element.content).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Divider()
            }
        }
    }

    enum PreviewPresentation { case composer, attachments, evidence }

    func previewButton(_ configuration: AIProviderConfiguration, preview: AIRequestPreview, presentation: PreviewPresentation) -> some View {
        let budget = String(format: "%.1f / %d KiB", Double(preview.byteCount) / 1024, AIModelLimits.request / 1024)
        let tint = preview.fits ? palette.reference : palette.critical
        return Button {
            showingAttachments = false
            request = .init(configuration: configuration, preview: preview, historical: assistant.historicalMode, confirmation: false)
        } label: {
            switch presentation {
            case .composer:
                Image(systemName: "eye").frame(width: 24, height: 24)
            case .attachments:
                Label(studioText("预览完整请求"), systemImage: "eye")
                    .lineLimit(1).monospacedDigit()
            case .evidence:
                Label(studioText("预览完整请求"), systemImage: "eye")
                    .font(Typography.chatTitle)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 26)
                    .background(tint.opacity(0.11), in: .rect(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(tint)
        .buttonStyle(.borderless)
        .fixedSize()
        .help(studioText("预览完整请求") + " · " + budget)
        .accessibilityLabel(studioText("预览完整请求"))
        .accessibilityValue(budget)
        .accessibilityIdentifier("aiRequestPreview")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiPreview))
        #endif
    }

    func requestView(_ item: Request) -> some View {
        let draft = item.preview
        return VStack(alignment: .leading, spacing: 10) {
            Text(studioText(item.confirmation ? "确认发送内容" : "预览完整请求")).font(.headline)
            if usesHTTP(draft.configuration) { StudioHTTPWarning() }
            if item.confirmation && item.retryID == nil, let delta = assistant.current.refreshSummary, !delta.isEmpty {
                Label(delta.joined(separator: " · "), systemImage: "arrow.left.arrow.right")
                    .font(.caption).foregroundStyle(palette.warning).lineLimit(3)
            }
            HStack {
                Text(studioText("\(draft.input.evidence.count) 项证据"))
                Text(verbatim: draft.plan.label)
                Spacer()
                Text(verbatim: "\(draft.byteCount) / \(AIModelLimits.request) B").monospacedDigit()
                    .foregroundStyle(draft.fits ? palette.muted : palette.critical)
            }
            .font(.caption)
            if item.historical {
                Label(studioText("分析原快照"), systemImage: "clock.badge.exclamationmark").foregroundStyle(palette.warning)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    // A valid endpoint or CLI path can span more than the entire sheet.
                    destinationDetails(draft.configuration)
                    Divider()
                    requestNotices(draft)
                    requestMessages(draft)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .background(palette.surface, in: .rect(cornerRadius: 7))
            HStack {
                Spacer()
                Button(studioText(item.confirmation ? "取消" : "完成")) { request = nil }
                    .keyboardShortcut(.cancelAction)
                if item.confirmation {
                    Button(studioText(item.configuration.mode == .cli ? "运行本地诊断" : "确认发送")) {
                        request = nil
                        guard configuration == item.configuration else { return }
                        if let id = item.retryID {
                            assistant.retryFailed(id, configuration: item.configuration)
                        } else {
                            assistant.sendConfirmed(configuration: item.configuration, historical: item.historical, preview: draft)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSend || assistant.phase != .idle || configuration != item.configuration
                              || (item.retryID != nil && item.retryID != assistant.retry?.id))
                    .accessibilityIdentifier("aiConfirmSend")
                }
            }
        }
        .padding(16)
        .frame(width: 540, height: 420)
        .accessibilityIdentifier("aiCompleteRequest")
    }

    func usesHTTP(_ configuration: AIProviderConfiguration?) -> Bool {
        switch configuration {
        case .api(let api): api.endpoint.scheme?.lowercased() == "http"
        case .agentCLI(let cli): cli.options.service?.address.hasPrefix("http://") == true
        default: false
        }
    }

    private func connectAgent(_ installation: AIAgentCLIInstallation, previous: AIAgentCLIConfiguration? = nil) {
        guard assistant.canConnectAgent else { return }
        agentConnection = AIQuickConnection(installation: installation, sessionID: assistant.current.id, previous: previous)
    }

    @ViewBuilder private func serviceMenu() -> some View {
        let choices = assistant.providerChoices
        let discovered = assistant.newAgents
        let selected = assistant.current
        let active = configuration
        let baseline = assistant.defaultProvider
        ForEach(AIConnectionMode.allCases) { mode in
            let group = choices.filter { $0.mode == mode }
            if !group.isEmpty || (mode == .agentCLI && !discovered.isEmpty) {
                Section(mode.title + " · " + studioText("仅当前会话")) {
                    ForEach(group.indices, id: \.self) { index in
                        let choice = group[index]
                        let suffix = assistant.changedAgents.contains(choice) ? " · " + studioText("重新验证…")
                            : choice == baseline ? "  (" + studioText("默认") + ")" : ""
                        Toggle(isOn: Binding(get: { active == choice }, set: { _ in
                            guard assistant.current === selected else { return }
                            if case .agentCLI(let cli) = choice, (try? cli.validate()) == nil {
                                let samePath = AIAgentCLIInstallation(tool: cli.tool, path: cli.path)
                                let fallback = assistant.discoveredAgents?.first { $0.tool == cli.tool }
                                if let item = samePath?.canConnect == true ? samePath : fallback {
                                    connectAgent(item, previous: cli)
                                } else { openSettings() }
                                return
                            }
                            assistant.switchProvider(to: choice)
                            questionFocused = true
                        })) { Text(verbatim: choice.menuTitle + suffix) }
                        .disabled(!assistant.canSelectProvider(choice))
                    }
                    if mode == .agentCLI {
                        ForEach(discovered) { installation in
                            let state = loginRequired.contains(installation.tool) ? studioText("需要登录…") : studioText("首次连接…")
                            Button(installation.tool.title + " · " + state) {
                                guard assistant.current === selected else { return }
                                connectAgent(installation)
                            }
                            .disabled(!assistant.canConnectAgent)
                        }
                    }
                }
            }
        }
        if selected.providerOverride != nil {
            Divider()
            Button(studioText("跟随默认设置")) { assistant.switchProvider(to: nil) }
                .disabled(!assistant.canFollowDefault)
            if let active, assistant.canSelectProvider(active), active != baseline {
                Menu(studioText("更改默认服务")) {
                    if let connection = workspace.connection {
                        Button(studioText("设为本集群默认")) {
                            guard assistant.current === selected, configuration == active, workspace.connection == connection else { return }
                            if workbench.preferences.aiChoices.contains(active) {
                                selectionFailed = !workbench.selectAIProvider(active.selectionID, for: connection)
                            } else {
                                selectionFailed = !workbench.applyAIProvider(active, to: connection)
                            }
                            if selectionFailed { assistant.page = .evidence }
                            else { assistant.switchProvider(to: nil) }
                        }
                    }
                    Button(studioText("设为全局默认")) {
                        guard assistant.current === selected, configuration == active else { return }
                        selectionFailed = !workbench.saveAIProvider(active, retainAPI: true)
                        if selectionFailed { assistant.page = .evidence }
                        else if assistant.defaultProvider == active { assistant.switchProvider(to: nil) }
                    }.disabled(workbench.preferences.aiProvider == active)
                }
            }
        }
        Divider()
        Button { assistant.scanAgents(refresh: true) } label: {
            Label(studioText(assistant.scanningAgents ? "正在检测 CLI…" : "重新检测本机 CLI"), systemImage: "arrow.clockwise")
        }
        .disabled(assistant.scanningAgents)
        Button { assistant.page = .evidence } label: {
            Label(studioText("证据与隐私"), systemImage: "lock.shield")
        }
        Button(action: openSettings) {
            Label(studioText(choices.isEmpty ? "添加 AI 服务…" : "管理 AI 服务…"), systemImage: "gearshape")
        }
    }

    private func serviceButton(_ provider: AIProviderConfiguration?) -> some View {
        let title = provider?.shortTitle ?? (assistant.current.providerOverride == nil
            ? studioText("尚未配置模型") : studioText("原配置已不可用"))
        let details: String
        let fallback: String
        switch provider {
        case .api(let api):
            details = studioText("联网") + " · " + api.origin + " · " + api.model
            fallback = "network"
        case .agentCLI(let cli):
            details = [studioText("通过 \(cli.tool.title) 联网"), cli.options.service?.origin, cli.options.model]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            fallback = "network"
        case .cli(let cli):
            details = [title, cli.executable.path, cli.modelFile?.lastPathComponent].compactMap { $0 }.joined(separator: " · ")
            fallback = "terminal"
        case nil:
            details = title
            fallback = "gearshape"
        }
        let insecure = usesHTTP(provider)
        let help = studioText("切换 AI 服务") + " · " + studioText("仅当前会话") + "\n" + details
            + (insecure ? "\n" + AICodexIssue.httpNotice : "")
        return Menu { serviceMenu() } label: {
            HStack(spacing: 4) {
                if insecure {
                    Label("HTTP", systemImage: "exclamationmark.triangle").foregroundStyle(palette.warning).fixedSize()
                }
                ViewThatFits(in: .horizontal) {
                    Label {
                        Text(title).font(Typography.chatDetail)
                    } icon: {
                        AIProviderMark(brand: provider?.brand, fallback: fallback)
                    }
                    .fixedSize()
                    AIProviderMark(brand: provider?.brand, fallback: fallback).frame(width: 24, height: 24)
                }
                .accessibilityIdentifier("aiDestination")
                Image(systemName: "chevron.down").imageScale(.small).fixedSize()
            }
            .frame(minHeight: 24).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .font(Typography.detail).foregroundStyle(palette.muted)
        .disabled(assistant.phase != .idle)
        .help(help).accessibilityLabel(details).accessibilityHint(studioText("切换 AI 服务"))
        .accessibilityIdentifier("aiServiceMenu")
        .onAppear { assistant.scanAgents() }
        .sheet(item: $agentConnection) { target in
            AIQuickConnectionSheet(target: target, assistant: assistant, workbench: workbench,
                                   loginRequired: $loginRequired, openSettings: openSettings)
        }
        .onChange(of: assistant.canConnectAgent) {
            if !assistant.canConnectAgent { agentConnection = nil }
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiServiceMenu, message: title))
        .background(DesktopGUIRegression.probe(.aiDiscoveredAgent, message: assistant.newAgents.map(\.tool.rawValue).joined(separator: ",")) {
            if let claude = assistant.newAgents.first(where: { $0.tool == .claude }) { connectAgent(claude) }
        })
        #endif
    }

    @ViewBuilder func destinationDetails(_ configuration: AIProviderConfiguration) -> some View {
        switch configuration {
        case .api(let api):
            Label(studioText("发送至 \(api.endpoint.absoluteString) · \(api.model)"), systemImage: "network").textSelection(.enabled)
        case .cli(let cli):
            Text(studioText("交给本地 CLI \(cli.executable.path)")).textSelection(.enabled)
            if let model = cli.modelFile {
                Text(studioText("本地模型 \(model.lastPathComponent)")).help(model.path)
            }
        case .agentCLI(let cli):
            Label(studioText("通过 \(cli.tool.title) 发送给模型服务"), systemImage: "network")
            if let service = cli.options.service {
                Text(verbatim: service.address + " · " + cli.options.model).textSelection(.enabled)
            }
            Text(verbatim: cli.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    var attachments: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let destination = preview?.configuration ?? configuration {
                    if usesHTTP(destination) { StudioHTTPWarning() }
                    destinationDetails(destination)
                }
                Button {
                    showingAttachments = false
                    assistant.page = .evidence
                } label: { Label(studioText("证据与隐私"), systemImage: "lock.shield") }
                .buttonStyle(.link)
                attachmentOptions(onEvidencePage: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(width: 340)
        .frame(idealHeight: 235, maxHeight: 320)
    }

    @ViewBuilder func attachment(_ kind: AIEvidence.Kind, onEvidencePage: Bool) -> some View {
        let active = !assistant.excluded.contains(kind)
        let evidence = active ? preview?.input.evidence ?? assistant.evidence : assistant.snapshot?.evidence ?? []
        let items = evidence.filter { $0.kind == kind }
        if !items.isEmpty {
            HStack {
                sourceIcon(kind)
                Toggle(isOn: Binding(get: { !assistant.excluded.contains(kind) }, set: {
                    if $0 { assistant.excluded.remove(kind) } else { assistant.excluded.insert(kind) }
                    rebuildApproval()
                })) {
                    let label = kind == .event ? kind.title : items.map(\.title).joined(separator: " · ")
                    Text(label).lineLimit(2).help(label)
                }
                .font(onEvidencePage ? Typography.detail : nil)
                .toggleStyle(.checkbox)
                .disabled(assistant.phase != .idle)
                .accessibilityIdentifier("aiIncludeEvidence.\(kind.rawValue)")
                Spacer(minLength: 0)
                if kind == .event { Text(studioText("\(items.count) 条")).foregroundStyle(.secondary) }
                let choices = {
                    ForEach(items) { item in
                        Button("\(item.id) · \(item.title)") {
                            showingAttachments = false
                            citation = .init(source: item, unavailable: false, log: item.kind == .log ? assistant.log : nil)
                        }
                    }
                }
                Group {
                    if onEvidencePage {
                        Menu(content: choices) {
                            HStack(spacing: 6) {
                                Text(studioText("预览"))
                                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
                            }
                        }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(EvidenceActionStyle())
                    } else {
                        Menu(studioText("预览"), content: choices)
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("aiPreviewEvidence.\(kind.rawValue)")
            }
        }
    }
}

struct AIQuickConnection: Identifiable {
    let id = UUID()
    let installation: AIAgentCLIInstallation
    let sessionID: UUID
    let previous: AIAgentCLIConfiguration?

    var destination: String {
        if let service = previous?.options.service { return service.origin }
        return installation.tool == .codex ? studioText("OpenAI 官方服务") : "Anthropic"
    }
}

struct AIQuickConnectionSheet: View {
    let target: AIQuickConnection
    @ObservedObject var assistant: DesktopAIAssistant
    let workbench: WorkbenchModel
    @Binding var loginRequired: Set<AIAgentCLI>
    let openSettings: () -> Void
    @StateObject private var test = AIConnectionTest()
    @AppStorage("aiVerifiedConnections.v1") private var verificationData = Data()
    @State private var remember = true
    @Environment(\.dismiss) private var dismiss

    private var tool: AIAgentCLI { target.installation.tool }
    private var canStart: Bool {
        assistant.current.id == target.sessionID && assistant.canConnectAgent && !test.busy
    }
    private var actionTitle: String {
        switch test.state {
        case .failed(.save, _): studioText("重试保存")
        case .failed: studioText("重试")
        default: studioText("连接并切换")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(studioText("连接 \(tool.title)"), systemImage: "terminal").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: target.destination).fontWeight(.medium)
                Text(verbatim: target.installation.executable.path)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(target.installation.executable.path)
            }
            Text(studioText("将使用模拟数据验证连接，可能消耗额度。不会发送当前草稿、历史消息或集群数据。"))
                .fixedSize(horizontal: false, vertical: true)
            if target.previous?.options.service?.address.hasPrefix("http://") == true {
                StudioHTTPWarning()
            }
            if tool == .codex && target.previous?.options.service == nil {
                Text(studioText("将使用 Codex 官方登录。如需自定义服务，请前往 AI 设置。"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if target.previous == nil {
                Toggle(studioText("记住此服务"), isOn: $remember).toggleStyle(.checkbox).disabled(test.busy)
                Text(studioText("验证通过后仅切换当前会话，不更改默认服务。"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text(studioText("CLI 安装已变化，重新验证后仅用于当前会话。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            switch test.state {
            case .running(let stage):
                HStack {
                    ProgressView().controlSize(.small)
                    Text(stage.title)
                }
            case .failed(let stage, let error):
                VStack(alignment: .leading, spacing: 4) {
                    Label(stage.failureTitle, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error.localizedDescription).font(.callout).textSelection(.enabled)
                }.fixedSize(horizontal: false, vertical: true)
            default: EmptyView()
            }
            HStack {
                Button(studioText("前往 AI 设置")) { dismiss(); openSettings() }
                    .buttonStyle(.link).disabled(test.busy)
                Spacer()
                Button(studioText("取消")) { test.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle, action: start)
                    .keyboardShortcut(.defaultAction).disabled(!canStart)
                    .accessibilityIdentifier("aiConnectAgent")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiConnectAgent, message: tool.rawValue, action: start))
                    #endif
            }
        }
        .padding(20).frame(width: 430)
        .interactiveDismissDisabled(test.busy)
        .onDisappear { test.cancel() }
        .onChange(of: test.state) {
            switch test.state {
            case .enabled:
                if remember, target.previous == nil, let identity = test.verifiedIdentity {
                    verificationData = identity.record(in: verificationData, at: test.finishedAt ?? Date())
                }
                loginRequired.remove(tool)
                dismiss()
            case .failed(.login, _), .failed(_, .codex(.missing)), .failed(_, .codex(.rejected)):
                loginRequired.insert(tool)
            default: break
            }
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.agentStatusProbe(test.state))
        #endif
    }

    private func start() {
        guard canStart else { return }
        let persist = remember && target.previous == nil
        let save: (AIAgentCLIConfiguration) -> Bool = { config in
            assistant.useVerifiedAgent(config, sessionID: target.sessionID, remember: persist, workbench: workbench)
        }
        #if DESKTOP_GUI_REGRESSION
        guard let fixture = DesktopGUIRegression.agentFixture, fixture.configuration.path == target.installation.path else { return }
        test.run(fixture, save: save)
        #else
        test.start(target.installation, options: target.previous?.options ?? .init(), save: save)
        #endif
    }
}
