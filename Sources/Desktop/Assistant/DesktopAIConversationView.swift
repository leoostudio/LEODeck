import SwiftUI

/// Keep the disclosure local to this answer. A new reply never inherits the
/// preceding turn's open panel, even when a session is restored.
private struct AIAnswerDetails<Evidence: View, Suggestions: View>: View {
    let turnID: UUID
    @Binding var revealedDetail: UUID?
    let hasEvidence: Bool
    let stepCount: Int
    let hasAction: Bool
    @ViewBuilder let evidence: () -> Evidence
    @ViewBuilder let suggestions: () -> Suggestions
    private enum Section { case evidence, suggestions }
    @State private var section: Section?

    private func toggle(_ target: Section, title: String) -> some View {
        let expanded = section == target
        return Button {
            section = expanded ? nil : target
            if !expanded { revealedDetail = turnID }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2).frame(width: 10)
                Text(verbatim: title)
            }
            .frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(expanded ? Color.primary : .secondary)
        .accessibilityValue(expanded ? studioText("展开") : studioText("收起"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 16) {
                if hasEvidence { toggle(.evidence, title: studioText("依据与核验")) }
                if stepCount > 0 || hasAction {
                    toggle(.suggestions, title: studioText("下一步") + (stepCount > 0 ? " · \(stepCount)" : ""))
                        .accessibilityIdentifier("aiNextStep")
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.aiNextStep, message: section == .suggestions ? "open" : "closed"))
                        #endif
                }
            }
            .font(DesktopAIAssistantPane.Typography.detail)
            .id("aiDetails-\(turnID)")
            if section == .evidence && hasEvidence {
                evidence()
            } else if section == .suggestions && (stepCount > 0 || hasAction) {
                suggestions()
            }
        }
    }
}

extension DesktopAIAssistantPane {
    private var isDiagnosticConversation: Bool {
        assistant.page == .conversation && assistant.current.mode != .general
    }

    private var conversationFont: Font {
        assistant.page == .conversation ? Typography.conversation : Typography.message
    }

    private var acceptingQuestion: Bool {
        assistant.phase == .idle && !assistant.current.hasTask && assistant.current.queue.isEmpty
    }

    var conversation: some View {
        VStack(alignment: .leading, spacing: shortPane ? 7 : 13) {
            if let last = assistant.current.restoredEntries.last {
                Label(studioText("已恢复本机存档 · 历史摘要不会自动发送给模型"), systemImage: "lock.open")
                    .font(Typography.detail).foregroundStyle(.secondary)
                if assistant.current.restoredEntries.count > 1 {
                    DisclosureGroup(studioText("查看更早的问答")) {
                        ForEach(assistant.current.restoredEntries.dropLast()) { entry in
                            archivedAnswer(entry)
                        }
                    }
                }
                archivedAnswer(last).id(last.id)
                Divider()
            } else if let analysis = assistant.current.inspectionAnalysis {
                Label(studioText("自动巡检 · 本机建议"), systemImage: "waveform.path.ecg").font(.headline)
                if let summary = assistant.current.clusterSummary {
                    DesktopLocalGuide(label: studioText("查看巡检范围"), lines: [
                        summary.capturedAt.formatted(),
                        studioText("仅在发现新增或变化的异常时记录。未收到新提示不能证明已经恢复。")
                    ] + summary.notices)
                }
                Text(verbatim: analysis).font(conversationFont).lineSpacing(Typography.lineSpacing).textSelection(.enabled)
            } else if assistant.turns.isEmpty && assistant.current.localAnswers.isEmpty && acceptingQuestion && assistant.failures.isEmpty {
                conversationStart
            }
            if !assistant.expired && assistant.current.mode == .cluster {
                HStack {
                    if !assistant.turns.isEmpty { Button(studioText("查看证据")) { assistant.page = .evidence } }
                    if let summary = assistant.current.clusterSummary, workspace.validAISummary(summary), !summary.targets.isEmpty {
                        Menu(studioText("诊断异常资源")) {
                            ForEach(summary.targets, id: \.self) { resource in
                                Button(resource.kind.title + " / " + resource.name) { workspace.openAIResource(resource) }
                                    .disabled(!workspace.showsResource(resource.kind))
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                    if assistant.snapshot == nil && acceptingQuestion {
                        Button(studioText("重新读取证据"), action: assistant.refresh)
                    }
                }.font(.callout)
            }
            ForEach(assistant.current.conversationEntries) { entry in
                switch entry {
                case .local(let answer):
                    VStack(alignment: .leading, spacing: 6) {
                        if !answer.isSupplement { questionBubble(answer.question) }
                        Label(studioText("本机核对") + " · " + evidenceTime(answer.date), systemImage: "desktopcomputer")
                            .font(Typography.chatDetail).foregroundStyle(.secondary).help(answer.date.formatted())
                        Text(verbatim: answer.summary)
                            .font(conversationFont).lineSpacing(Typography.lineSpacing).textSelection(.enabled)
                    }.id(answer.id)
                case .answer(let turn):
                    if assistant.current.folded(turn.id) {
                        Button {
                            assistant.current.collapsedTurns.remove(turn.id)
                            assistant.current.expandedTurns.insert(turn.id)
                        } label: {
                            Label("#\(turn.number)  " + turn.input.question, systemImage: "chevron.right")
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.borderless).id(turn.id)
                    } else {
                        questionBubble(turn.input.question)
                        answer(turn).id(turn.id)
                    }
                case .failed(let failure): failureCard(failure)
                case .previous(let attempt):
                    Button {
                        timelineFocus = attempt.id
                        assistant.page = .timeline
                    } label: {
                        Label("#\(attempt.question) · " + (attempt.outcome == .stopped ? studioText("已停止等待") : studioText("上次尝试未完成"))
                              + " · " + evidenceTime(attempt.date), systemImage: "clock.arrow.circlepath")
                    }.font(Typography.detail).buttonStyle(.borderless)
                }
            }
            if let run = assistant.current.investigation, run.active {
                questionBubble(run.question)
                investigationCard(run)
            } else if assistant.phase == .sending {
                questionBubble(assistant.pending?.preview.input.question ?? assistant.questionPreview)
                if !dockProgress { progress }
            } else if acceptingQuestion, assistant.snapshot != nil, !assistant.expired &&
                        (assistant.failures.isEmpty || assistant.current.conversationEntries.last?.id == latest?.id),
                      assistant.current.restoredEntries.isEmpty || !assistant.turns.isEmpty {
                if let snapshot = assistant.snapshot, hasNewerStatus(snapshot) {
                    HStack(spacing: 8) {
                        Label(studioText("工作台中的资源状态已变化"), systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(palette.warning)
                        Button(studioText("重新核对")) { assistant.refresh() }.buttonStyle(.link)
                            .help(studioText("重新读取并保留草稿，不调用模型。"))
                    }
                    .font(Typography.detail)
                    .accessibilityIdentifier("aiWorkspaceStatusChanged")
                } else if assistant.turns.isEmpty && assistant.current.localAnswers.isEmpty {
                    suggestions
                }
            }
            if let run = assistant.current.investigation, !run.active {
                if run.localLogOnly {
                    goalResultCard(run)
                } else {
                    investigationTrace(run)
                }
            }
            if let plan = assistant.current.taskPlan { taskAccess(plan) }
            pendingSubmissions
            if assistant.phase == .collecting && !dockProgress { progress }
            Color.clear.frame(height: 1).accessibilityHidden(true).id("aiConversationEnd")
        }
        .scrollTargetLayout()
        .accessibilityIdentifier("aiConversation")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiConversation))
        #endif
    }

    // Observe the visible inventory only. Never fetch or replace a snapshot while
    // the user is reading, and never match a recreated resource by name.
    private func hasNewerStatus(_ snapshot: AIPodSnapshot) -> Bool {
        guard let scope = assistant.scope, scope.mode == .resource,
              !assistant.historicalMode, !assistant.excluded.contains(.status),
              workspace.matchesAIEnvironment(scope), workspace.kind == scope.pod.kind,
              workspace.canRevealAIScope(scope), workspace.listError == nil,
              let update = workspace.updatedAt, update > snapshot.capturedAt,
              let row = workspace.rows.first(where: { $0.reference == scope.pod }) else { return false }
        return snapshot.differs(from: row)
    }

    @ViewBuilder private var conversationStart: some View {
        switch assistant.current.mode {
        case .resource:
            if let snapshot = assistant.snapshot {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        StudioStatusLabel(snapshot.status)
                        if isPod {
                            Text(studioText("就绪容器") + " " + snapshot.ready)
                            Text(studioText("重启次数") + " \(snapshot.restarts)")
                                .foregroundStyle(snapshot.restarts > 0 ? palette.warning : palette.muted)
                        }
                        Spacer(minLength: 0)
                        Button(studioText("概览")) { assistant.page = .overview }
                            .buttonStyle(.link).fixedSize()
                    }
                    .font(.callout).monospacedDigit()
                    if let guide = snapshot.guide {
                        Text(guide.instructions.meaning).font(.body.weight(.medium))
                    } else if !isPod, let status = snapshot.evidence.first(where: { $0.kind == .status }) {
                        Text(verbatim: status.text).font(.callout).lineLimit(2).help(status.text)
                    }
                    if let count = snapshot.warningCount, count > 0 {
                        Button { assistant.page = .evidence } label: {
                            Label(studioText("Warning 事件：\(count) 条"), systemImage: "exclamationmark.triangle")
                        }.buttonStyle(.link).foregroundStyle(palette.warning)
                    }
                    if let notice = snapshot.notices.first(where: { $0 != studioText("没有 Warning 事件。") }) {
                        Label(notice, systemImage: "info.circle").font(Typography.detail).foregroundStyle(palette.warning)
                    }
                }
                .accessibilityIdentifier("aiResourceSummary")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiOverview))
                #endif
            } else if !assistant.expired {
                Button(studioText("重新读取证据"), action: assistant.refresh)
            }
        case .general:
            EmptyView()
        case .cluster:
            if let summary = assistant.current.clusterSummary {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        if summary.alerts.isEmpty && !summary.notices.isEmpty {
                            Label(studioText("已检查项未见异常，部分数据缺失"), systemImage: "exclamationmark.circle")
                                .foregroundStyle(palette.warning)
                        } else if summary.alerts.isEmpty {
                            Label(studioText("已读取的状态中未发现异常"), systemImage: "checkmark.circle")
                                .foregroundStyle(palette.positive)
                        } else {
                            Label(summary.alerts.joined(separator: " · "), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(palette.critical)
                        }
                        Spacer(minLength: 2)
                        Button(studioText("查看证据")) { assistant.page = .evidence }
                            .buttonStyle(.link).fixedSize()
                    }.font(.callout.weight(.semibold))
                    Text(studioText("仅汇总节点和所选命名空间的状态，不附加日志或资源名称。"))
                        .font(Typography.chatDetail).foregroundStyle(palette.muted)
                    ForEach(summary.notices, id: \.self) { notice in
                        Label(notice, systemImage: "info.circle").font(Typography.detail).foregroundStyle(palette.warning)
                    }
                }
            }
        }
    }

    private func archivedAnswer(_ entry: AIConversationArchive.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            questionBubble(entry.question)
            HStack {
                Text(entry.capturedAt.formatted(.dateTime.year().month().day().hour().minute().locale(StudioLanguage.preference.locale)))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(studioText("引用摘要到草稿")) {
                    let excerpt = AIEvidenceText.clip(entry.summary, bytes: 1400)
                    useSuggestion(studioText("历史回答摘要（仅供参考）") + "\n" + excerpt + "\n\n")
                }
                .disabled(!assistant.question.isEmpty || assistant.phase != .idle)
            }.font(Typography.detail)
            Text(verbatim: entry.summary).font(conversationFont).lineSpacing(Typography.lineSpacing).textSelection(.enabled)
        }.accessibilityIdentifier("aiRestoredAnswer")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiRestoredAnswer))
        #endif
    }

    func reviewRetry(_ id: UUID) {
        guard let retry = assistant.retry, retry.id == id, let configuration else { return }
        request = .init(configuration: configuration, preview: retry.preview,
                        historical: retry.historical, confirmation: true, retryID: id)
    }

    private func copyAnswer(_ turn: AIDiagnosisTurn, summaryOnly: Bool) {
        guard let text = assistant.report(for: turn, summaryOnly: summaryOnly) else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { copiedTurn = turn.id }
    }

    @ViewBuilder private func copyFeedback(_ turn: AIDiagnosisTurn) -> some View {
        if copiedTurn == turn.id {
            Image(systemName: "checkmark").foregroundStyle(palette.positive)
                .accessibilityLabel(studioText("已复制"))
                .task {
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled && copiedTurn == turn.id { copiedTurn = nil }
                }
        }
    }

    func turnMenu(_ turn: AIDiagnosisTurn) -> some View {
        Menu {
            if !assistant.omitted.contains(turn.id) && turn.sources.isDisjoint(with: assistant.omitted) {
                Button(studioText("复制结论")) { copyAnswer(turn, summaryOnly: true) }
                Button(studioText("复制完整回答")) { copyAnswer(turn, summaryOnly: false) }
                if !assistant.expired && turn.allowedForMemory && !turn.relatedEvidence && assistant.receipt(for: turn) != nil {
                    Button(studioText("选中文字追问…")) { quoting = turn }.disabled(assistant.phase != .idle)
                }
            }
            if turn.id == latest?.id && acceptingQuestion && !assistant.expired && !assistant.current.suggestedQuestions.isEmpty {
                Menu(studioText("建议问题")) {
                    ForEach(assistant.current.suggestedQuestions, id: \.self) { suggestion in
                        Button(suggestion) { propose(suggestion) }
                    }
                }
            }
            if turn.id != latest?.id {
                Button(studioText("折叠这轮问答")) {
                    assistant.current.expandedTurns.remove(turn.id)
                    assistant.current.collapsedTurns.insert(turn.id)
                }
            }
            Divider()
            if turn.id == latest?.id {
                Button(studioText("仅导出最近一次诊断文本…")) {
                    guard turn.id == latest?.id, let text = assistant.report() else { return }
                    report = AIDiagnosisReport(text: text)
                    exporting = true
                }
                .accessibilityIdentifier("aiExportReport")
            }
            if !assistant.expired {
                if turn.allowedForMemory && !assistant.omitted.contains(turn.id) && !turn.relatedEvidence {
                    Button(studioText("引用")) {
                        assistant.includeHistory = true
                        assistant.reference = turn.id
                        questionFocused = true
                    }.disabled(assistant.phase != .idle)
                    Button(assistant.pinnedTurns.contains(turn.id) ? studioText("取消固定") : studioText("固定")) {
                        assistant.togglePin(turn.id)
                    }.disabled(assistant.phase != .idle)
                }
                if let receipt = assistant.receipt(for: turn) {
                    Button(studioText("查看本次输入")) {
                        request = .init(configuration: receipt.configuration, preview: receipt,
                                        historical: turn.historical, confirmation: false)
                    }
                }
                Button(studioText("从这里新建分支")) { assistant.fork(at: turn) }
                Button(studioText("在分支中编辑并重问")) {
                    assistant.fork(at: turn, editing: true)
                    questionFocused = true
                }
            }
            if let attempt = assistant.timeline.attempts.last(where: { $0.turnID == turn.id }) {
                Button(studioText("时间线")) { timelineFocus = attempt.id; assistant.page = .timeline }
            }
            if !assistant.expired {
                Button(studioText("删除问答"), role: .destructive) { removingTurn = turn.id }
            }
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(studioText("问答操作"))
    }

    func questionBubble(_ question: String) -> some View {
        Text(verbatim: question)
            .font(conversationFont).lineSpacing(Typography.lineSpacing)
            .textSelection(.enabled)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(palette.reference.opacity(0.085), in: .rect(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder func answer(_ turn: AIDiagnosisTurn) -> some View {
        if turn.input.chatMode == AIChatMode.general.rawValue || assistant.current.mode == .general {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    findingLabel(turn.configuration)
                    Spacer()
                    copyFeedback(turn)
                    turnMenu(turn)
                }
                Text(verbatim: turn.diagnosis.summary)
                    .font(conversationFont).lineSpacing(Typography.lineSpacing)
                    .textSelection(.enabled).accessibilityIdentifier("aiDiagnosisSummary")
            }
        } else if let session = workspace.crashLoop, session.scope == assistant.scope, turn.input.capturedAt >= session.started {
            InvestigationAnswer(session: session, assistant: assistant, turn: turn) { check in
                answer(turn, check: check)
            }
        } else if turn.failure?.status == "CrashLoopBackOff" {
            EvidenceExpiryView(turn: turn) { now in
                answer(turn, check: assistant.crossCheck(turn, now: now))
            }
        } else {
            answer(turn, check: nil)
        }
    }

    func answer(_ turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?) -> some View {
        let diagnosis = turn.diagnosis
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                findingLabel(turn.configuration)
                Text(verbatim: "#\(turn.number)").font(Typography.chatDetail).foregroundStyle(.secondary)
                    .help("V\(turn.revision)")
                Spacer(minLength: 0)
                Text(evidenceTime(turn.input.capturedAt)).font(Typography.detail.monospacedDigit()).foregroundStyle(.secondary)
                    .help(turn.input.capturedAt.formatted())
                copyFeedback(turn)
                turnMenu(turn)
            }
            if check == nil && assistant.current.mode != .general &&
               (turn.historical || turn.input.capturedAt != assistant.snapshot?.capturedAt || assistant.isStale) {
                Label(studioText("结论来自较早的证据"), systemImage: "clock")
                    .font(Typography.detail).foregroundStyle(palette.muted)
            }
            Text(verbatim: diagnosis.summary)
                .font(conversationFont.weight(assistant.current.mode == .general ? .regular : .medium))
                .lineSpacing(Typography.lineSpacing)
                .accessibilityIdentifier("aiDiagnosisSummary")
            if let item = check?.items.first(where: { $0.kind == .summary }) { verdict(item) }
            if !diagnosis.evidenceIDs.isEmpty {
                references(turn, ids: Array(diagnosis.evidenceIDs.prefix(3)))
            }
            if let missing = diagnosis.missingInformation, !missing.isEmpty {
                Label(missing, systemImage: "info.circle").font(.callout).foregroundStyle(palette.warning)
            }
            answerActions(turn, check: check)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func answerActions(_ turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?) -> some View {
        let diagnosis = turn.diagnosis
        let allowed = !assistant.expired && !turn.historical && !turn.relatedEvidence
            && !turn.input.evidence.contains { assistant.excluded.contains($0.kind) }
            && !assistant.omitted.contains(turn.id) && turn.sources.isDisjoint(with: assistant.omitted)
            && turn.privacy == assistant.policy && turn.customKeys == assistant.customKeys
        let current = allowed && latest?.id == turn.id && acceptingQuestion
            && assistant.current.conversationEntries.last?.id == turn.id
        let disputed = check?.items.contains(where: { $0.verdict == .conflict || $0.verdict == .stale }) == true
        let showFindings = check != nil || turn.input.comparison == true
        if showFindings {
            // A conflicting finding must never be hidden behind a successful summary.
            supportingFindings(turn, check: check)
        }
        let snapshot = assistant.snapshot
        let actionable = current && !disputed && snapshot.map { !hasNewerStatus($0) } == true
        let supplement = actionable && followUpPlan(turn) != nil
        let checkable = actionable && !supplement && !assistant.isStale && snapshot.map { snapshot in
            guard let scope = assistant.scope, canCheck(scope, snapshot: snapshot, turn: turn) else { return false }
            return !suggestedChecks(snapshot, turn: turn).isEmpty ||
                (snapshot.supportsInvestigation && workspace.hasResourceBrowser && !workspace.showingCrashLoop)
        } == true
        let findings = !showFindings && (diagnosis.observations?.isEmpty == false || diagnosis.hypotheses?.isEmpty == false)
        let hasEvidence = findings || diagnosis.evidenceIDs.count > 3 || diagnosis.recoveryChecks?.isEmpty == false
            || (allowed && isPod && !diagnosis.nextSteps.isEmpty)
        AIAnswerDetails(turnID: turn.id, revealedDetail: $revealedDetail, hasEvidence: hasEvidence,
                        stepCount: diagnosis.nextSteps.count, hasAction: supplement || checkable) {
            VStack(alignment: .leading, spacing: 7) {
                if diagnosis.evidenceIDs.count > 3 {
                    references(turn, ids: Array(diagnosis.evidenceIDs.dropFirst(3)))
                }
                if findings { supportingFindings(turn, check: check) }
                if allowed && isPod && !diagnosis.nextSteps.isEmpty {
                    AIVerificationRow(assistant: assistant, turn: turn, kind: .nextStep, index: 0, open: verificationAction(turn))
                }
                if let recovery = diagnosis.recoveryChecks, !recovery.isEmpty {
                    steps("怎么确认恢复", symbol: "checkmark.circle", values: recovery, turn: turn, recovery: true)
                }
                if current && isPod && turn.allowedForMemory && assistant.page == .conversation {
                    AICaseChecklist(assistant: assistant) { assistant.current.anchor = $0 }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } suggestions: {
            VStack(alignment: .leading, spacing: 7) {
                if let first = diagnosis.nextSteps.first {
                    Text(verbatim: (diagnosis.nextSteps.count > 1 ? "1. " : "") + first)
                        .font(conversationFont).lineSpacing(Typography.lineSpacing)
                }
                if supplement {
                    materialFollowUp(turn)
                } else if checkable, let scope = assistant.scope, let snapshot {
                    primaryCheck(turn, scope: scope, snapshot: snapshot)
                }
                if diagnosis.nextSteps.count > 1 {
                    steps("其余步骤", symbol: "arrow.turn.down.right", values: Array(diagnosis.nextSteps.dropFirst()),
                          turn: turn, heading: false, startingAt: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(palette.border).frame(width: 2) }
        }
    }

    /// Promote one typed action. When it also verifies step 1, reuse that visit for
    /// the checklist, leaving the verdict for the operator.
    @ViewBuilder private func primaryCheck(_ turn: AIDiagnosisTurn, scope: AIPodScope, snapshot: AIPodSnapshot) -> some View {
        let checks = suggestedChecks(snapshot, turn: turn)
        let investigate = snapshot.supportsInvestigation && workspace.hasResourceBrowser
            && !workspace.showingCrashLoop && !checks.contains(.compare)
        if let first = checks.first {
            let key = AIVerificationLedger.Key(turnID: turn.id, kind: .nextStep, index: 0)
            let verifies = key.text(in: turn).map { AIVerificationLedger.Topic($0).target == first } == true
            let visit = {
                runPodCheck(first, scope: scope, snapshot: snapshot, turn: turn, verification: verifies ? key : nil)
            }
            WorkloadFilterLayout {
                Button(first.title, action: visit)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("aiCheck.\(first.rawValue)")
                    #if DESKTOP_GUI_REGRESSION
                    .background {
                        DesktopGUIRegression.probe(.aiCheck(first.rawValue), action: visit)
                        if verifies {
                            DesktopGUIRegression.probe(.aiVerification(key.kind.rawValue, key.index), message: turn.id.uuidString, action: visit)
                        }
                    }
                    #endif
                if checks.count > 1 || investigate {
                    Menu {
                        ForEach(checks.dropFirst(), id: \.rawValue) { other in
                            Button(other.title) { runPodCheck(other, scope: scope, snapshot: snapshot, turn: turn) }
                        }
                        if investigate {
                            Button(studioText("开始排查")) {
                                runPodCheck(nil, scope: scope, snapshot: snapshot, turn: turn)
                            }
                        }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(studioText("更多"))
                }
                if sourceTask != nil { ProgressView().controlSize(.small) }
            }
            .font(Typography.detail)
            .disabled(sourceTask != nil)
            if verifies, assistant.current.verification.records[key] != nil {
                AIVerificationRow(assistant: assistant, turn: turn, kind: .nextStep, index: 0)
            }
        } else if investigate {
            Button(studioText("开始排查")) { runPodCheck(nil, scope: scope, snapshot: snapshot, turn: turn) }
                .buttonStyle(.link).disabled(sourceTask != nil)
        }
    }

    @ViewBuilder func supportingFindings(_ turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?) -> some View {
        findings("AI 观察", symbol: "eye", entries: turn.diagnosis.observations, turn: turn, check: check, kind: .observation)
        findings("可能原因", symbol: "questionmark.circle", entries: turn.diagnosis.hypotheses, turn: turn, check: check, kind: .hypothesis)
    }

    func verdict(_ item: CrashLoopCrossCheck.Item) -> some View {
        let style: (String, Color) = switch item.verdict {
        case .supported: ("checkmark.circle", palette.reference)
        case .conflict: ("exclamationmark.triangle.fill", palette.critical)
        case .insufficient: ("questionmark.circle", palette.warning)
        case .stale: ("clock", palette.muted)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label(item.verdict.label, systemImage: style.0)
                .fontWeight(.semibold).foregroundStyle(style.1).layoutPriority(1)
            Text(verbatim: item.reason).foregroundStyle(.secondary)
        }
        .font(Typography.detail).fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("aiCheck.\(item.id)")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.aiCheck(item.id), message: String(describing: item.verdict)) }
        #endif
    }

    private func diagnosisHeading(_ title: StudioMessage, symbol: String, compact: Bool) -> some View {
        Label {
            Text(studioText(title)).font(compact ? Typography.chatTitle : Typography.control.weight(.medium))
        } icon: {
            Image(systemName: symbol).font(Typography.control.weight(.medium))
        }
        .foregroundStyle(palette.reference)
    }

    @ViewBuilder func findings(_ title: StudioMessage, symbol: String, entries: [AIDiagnosis.Finding]?,
                                        turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?, kind: CrashLoopCrossCheck.Kind) -> some View {
        if let entries, !entries.isEmpty {
            Divider().accessibilityHidden(true)
            diagnosisHeading(title, symbol: symbol, compact: isDiagnosticConversation)
            ForEach(Array(entries.enumerated()), id: \.offset) { finding in
                Text(verbatim: finding.element.text).font(conversationFont).lineSpacing(Typography.lineSpacing)
                if let item = check?.items.first(where: { $0.kind == kind && $0.index == finding.offset }) {
                    verdict(item)
                }
                references(turn, ids: finding.element.evidenceIDs)
                AIVerificationRow(assistant: assistant, turn: turn, kind: kind == .hypothesis ? .hypothesis : .observation,
                                  index: finding.offset, open: verificationAction(turn))
            }
        }
    }

    @ViewBuilder func steps(_ title: StudioMessage, symbol: String, values: [String], turn: AIDiagnosisTurn? = nil, recovery: Bool = false, heading: Bool = true, startingAt: Int = 0) -> some View {
        if !values.isEmpty {
            if heading {
                diagnosisHeading(title, symbol: symbol, compact: turn != nil && isDiagnosticConversation)
            }
            ForEach(Array(values.enumerated()), id: \.offset) { step in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if values.count > 1 || startingAt > 0 { Text(verbatim: "\(step.offset + startingAt + 1).").foregroundStyle(.secondary).monospacedDigit() }
                    Text(verbatim: step.element)
                }
                .font(conversationFont).lineSpacing(Typography.lineSpacing)
                if let turn {
                    AIVerificationRow(assistant: assistant, turn: turn, kind: recovery ? .recovery : .nextStep,
                                      index: step.offset + startingAt, open: verificationAction(turn))
                }
            }
        }
    }

    func verificationAction(_ turn: AIDiagnosisTurn) -> ((PodCheck, AIVerificationLedger.Key) -> Void)? {
        guard let scope = assistant.scope, let snapshot = assistant.snapshot,
              !turn.historical, !assistant.isStale, !hasNewerStatus(snapshot), !assistant.omitted.contains(turn.id),
              canCheck(scope, snapshot: snapshot, turn: nil) else { return nil }
        let origin = assistant.current
        return { check, key in
            guard assistant.current === origin, key.turnID == turn.id, !assistant.omitted.contains(turn.id),
                  assistant.turns.contains(where: { $0.id == turn.id }),
                  check == .resources || check == .events else { return }
            runPodCheck(check, scope: scope, snapshot: snapshot, turn: nil, verification: key)
        }
    }

    func references(_ turn: AIDiagnosisTurn, ids: [String]? = nil) -> some View {
        let sources = (ids ?? turn.diagnosis.evidenceIDs).compactMap { id in turn.input.evidence.first { $0.id == id } }
        // Keep the small set of citations mounted when the conversation scrolls to a new answer.
        return WorkloadFilterLayout {
            ForEach(sources) { item in
                Button { openCitation(item, log: turn.log) } label: {
                    HStack(spacing: 4) {
                        sourceIcon(item.kind)
                        Text((item.id == "R1" && isPod ? studioText("修订") : (item.kind == .status && !isPod ? item.title : item.kind.title)) + " " + item.id)
                            .font(isDiagnosticConversation ? Typography.chatDetail : Typography.detail)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .font(Typography.detail).lineLimit(1).frame(maxWidth: 180)
                    .padding(.horizontal, 5).padding(.vertical, 4)
                    .background(sourceTint(item.kind).opacity(0.12), in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(sourceTint(item.kind))
                .help(item.title)
                .accessibilityIdentifier("aiCitation.\(item.id)")
                #if DESKTOP_GUI_REGRESSION
                .background {
                    DesktopGUIRegression.probe(.aiCitation(turn.id, item.id)) { openCitation(item, log: turn.log) }
                }
                #endif
            }
        }
    }
}

struct AIQuoteSheet: View {
    let answer: String
    let append: (String) -> Void
    @State private var selection: ConsoleTextView.Selection?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(studioText("选择回答中的文字，追加到当前草稿。")).font(.headline)
            ConsoleTextView(text: answer, search: "", wraps: true, selectionChanged: { selection = $0 })
                .frame(minHeight: 180)
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("追加到草稿")) {
                    if let selected = selection?.text.trimmed, !selected.isEmpty { append(selected) }
                }.disabled(selection?.text.trimmed.isEmpty != false).keyboardShortcut(.defaultAction)
            }
        }.padding().frame(minWidth: 420, idealWidth: 540, idealHeight: 350)
    }
}
