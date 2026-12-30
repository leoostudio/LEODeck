import SwiftUI
import UniformTypeIdentifiers

private typealias Review = AIVerificationLedger

private struct GoalHandoffPreview: View {
    let summary: String
    @State private var copied: String?

    var body: some View {
        DisclosureGroup(studioText("预览交接摘要")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: summary).textSelection(.enabled)
                Button(copied == summary ? studioText("已复制") : studioText("复制脱敏摘要")) {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(summary, forType: .string) { copied = summary }
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private extension DesktopAIAssistant {
    var reviewPolicy: AIPrivacyPolicy {
        .init(strict: strictPrivacy, offlineOnly: offlineOnly, confirmExternal: confirmExternal)
    }
}

/// The workspace owns navigation and revalidates UID and session after its asynchronous
/// read. This view can request only a typed, read-only destination.
struct AIVerificationRow: View {
    let assistant: DesktopAIAssistant
    let turn: AIDiagnosisTurn
    let kind: AIVerificationLedger.Kind
    let index: Int
    var open: ((PodCheck, AIVerificationLedger.Key) -> Void)? = nil
    @State private var confirm: UUID?

    private var key: Review.Key { .init(turnID: turn.id, kind: kind, index: index) }
    private var active: Bool {
        guard assistant.scope?.isPod == true, !assistant.expired, assistant.phase == .idle,
              !assistant.current.hasTask, !turn.historical,
              !turn.relatedEvidence, !assistant.omitted.contains(turn.id),
              turn.sources.isDisjoint(with: assistant.omitted), turn.privacy == assistant.reviewPolicy,
              turn.customKeys == (UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? "")
        else { return false }
        return true
    }

    var body: some View {
        if assistant.scope?.isPod == true, !assistant.expired, !turn.relatedEvidence, let text = key.text(in: turn) {
            let topic = Review.Topic(text)
            let record = assistant.current.verification.records[key]
            let sessionID = assistant.current.id
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions(topic, record, sessionID) }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { actions(topic, record, sessionID) }
                }
                if let record {
                    if active && !record.summary.isEmpty {
                        Text(verbatim: record.summary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if record.revision != assistant.current.revision {
                            Label(studioText("历史核对结果"), systemImage: "clock")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let verdict = record.verdict {
                        Label(verdict.title + " · " + studioText("人工核对"), systemImage: verdict.symbol)
                            .fontWeight(.medium)
                    }
                    let date = record.checkedAt ?? record.openedAt
                    Text(verbatim: "V\(record.revision) · " + record.check.title + " · " + date.formatted(date: .abbreviated, time: .standard))
                        .foregroundStyle(.secondary)
                    if record.verdict == nil {
                        Text(studioText("查看证据后请手动记录结果，仅保留在本会话中。"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(DesktopAIAssistantPane.Typography.detail)
            .alert(studioText("标记为已推翻并排除此轮？"),
                   isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { id in
                Button(studioText("推翻并排除"), role: .destructive) { save(.refuted, id, sessionID) }
                Button(studioText("取消"), role: .cancel) {}
            } message: { _ in
                Text(studioText("所有分支将停止引用这轮及其衍生内容。已发送的内容无法撤回。"))
            }
        }
    }

    @ViewBuilder private func actions(_ topic: Review.Topic, _ record: Review.Record?, _ session: UUID) -> some View {
        if let open, active {
            Button {
                guard eligible(session) else { return }
                open(topic.target, key)
            } label: {
                Label(studioText("核对 \(topic.title)"), systemImage: "magnifyingglass")
            }
            .buttonStyle(.link)
            .help(studioText("只读核对，不调用模型。"))
            .accessibilityIdentifier("aiVerificationOpen.\(turn.number).\(kind.rawValue).\(index)")
            #if DESKTOP_GUI_REGRESSION
            .background {
                DesktopGUIRegression.probe(.aiVerification(kind.rawValue, index), message: turn.id.uuidString) {
                    guard eligible(session) else { return }
                    open(topic.target, key)
                }
            }
            #endif
        }
        if let record, active {
            Menu {
                ForEach(Review.Verdict.allCases, id: \.rawValue) { verdict in
                    Button {
                        if verdict == .refuted { confirm = record.id }
                        else { save(verdict, record.id, session) }
                    } label: { Label(verdict.title, systemImage: verdict.symbol) }
                }
            } label: {
                Text(studioText("记录核对结果"))
            }
            .fixedSize()
            .accessibilityIdentifier("aiVerificationRecord.\(turn.number).\(kind.rawValue).\(index)")
        }
    }

    private func eligible(_ session: UUID) -> Bool {
        active && assistant.current.id == session && assistant.turns.contains { $0.id == turn.id }
    }

    private func save(_ verdict: Review.Verdict, _ opened: UUID, _ session: UUID) {
        guard eligible(session), assistant.current.verification.record(verdict, for: key, opened: opened) else { return }
        if verdict == .refuted { assistant.excludeTurn(turn.id) }
    }
}

/// A projection of the current case, never a cross-session index. Generate a handoff
/// only on explicit request and invalidate a preview if its authorization or data changes.
struct AICaseChecklist: View {
    @ObservedObject var assistant: DesktopAIAssistant
    let locate: (UUID) -> Void
    @AppStorage(AIEvidenceText.customKeysDefaultsKey) private var customKeys = ""
    @State private var showCompleted = false
    @State private var preview: Preview?
    @State private var failed = false

    private struct Preview: Identifiable {
        let id: UUID
        let keys: String
        let policy: AIPrivacyPolicy
        let text: String
    }

    private var checklist: [Review.Item] {
        let unavailable = assistant.turns.filter { turn in
            turn.input.evidence.contains { assistant.excluded.contains($0.kind) } ||
                (turn.log != nil && turn.input.logCapturedAt != assistant.log?.capturedAt)
        }
        return assistant.current.verification.checklist(turns: assistant.turns,
                                                omitted: assistant.omitted.union(unavailable.map(\.id)),
                                                policy: assistant.reviewPolicy, customKeys: customKeys,
                                                expired: assistant.expired)
    }

    private var facts: Review.Facts? {
        guard assistant.scope?.isPod == true, !assistant.expired, let snapshot = assistant.snapshot else { return nil }
        return .init(revision: assistant.current.revision, capturedAt: snapshot.capturedAt,
                     restarts: assistant.excluded.contains(.status) ? nil : snapshot.restarts,
                     warningCount: assistant.excluded.contains(.event) ? nil : snapshot.warningCount)
    }

    var body: some View {
        if assistant.scope?.isPod == true, !assistant.expired, !assistant.turns.isEmpty {
            let items = checklist
            let pending = items.filter(\.unresolved)
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if assistant.current.recoveryConfirmed && assistant.current.investigation?.recovery == nil {
                        Label(studioText("本次快照已手动确认恢复"), systemImage: "checkmark.circle")
                            .font(.callout.weight(.medium))
                    }
                    Label(studioText("待核验 \(pending.count) 项"), systemImage: "checklist")
                        .font(.callout.weight(.medium))
                    Button {
                        preview = Preview(id: assistant.current.id, keys: customKeys, policy: assistant.reviewPolicy,
                                          text: Review.handoff(items: items, facts: facts))
                    } label: {
                        Label(studioText("生成交接摘要"), systemImage: "doc.text")
                    }
                    .disabled(assistant.phase != .idle || assistant.current.hasTask)
                    .accessibilityIdentifier("aiHandoffPreview")
                    DisclosureGroup(studioText("本会话排查清单")) {
                        recoveryControls
                        Toggle(studioText("显示已核对项"), isOn: $showCompleted)
                            .toggleStyle(.checkbox)
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(showCompleted ? items : pending) { item in
                                checklistItem(item)
                            }
                        }
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 9))
                .accessibilityIdentifier("aiCaseChecklist")
                .sheet(item: $preview) { value in handoffPreview(value) }
                .onChange(of: assistant.current.id) { preview = nil }
                .onChange(of: assistant.reviewPolicy) { preview = nil }
                .onChange(of: assistant.omitted) { preview = nil }
                .onChange(of: customKeys) { preview = nil }
                .alert(studioText("保存失败"), isPresented: $failed) { Button(studioText("完成")) {} }
            }
        }
    }

    @ViewBuilder private var recoveryControls: some View {
        if !assistant.current.hasTask, assistant.phase == .idle, assistant.current.investigation?.recovery == nil,
           !assistant.historicalMode, assistant.snapshot != nil, !assistant.excluded.contains(.status) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if assistant.needsReview || assistant.isStale {
                    Button(studioText("重新核对"), action: assistant.refresh)
                        .help(studioText("重新读取并保留草稿，不调用模型。"))
                } else {
                    Button(assistant.current.recoveryConfirmed ? studioText("重新打开排障") : studioText("手动确认已恢复")) {
                        assistant.current.toggleRecovery()
                    }
                }
            }
        }
    }

    private func checklistItem(_ item: Review.Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            Text(verbatim: item.reference)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(verbatim: item.text).font(.callout).lineLimit(3)
            if let record = item.record {
                let status = record.verdict?.title ?? studioText("已打开，待核对")
                Text(verbatim: status + " · V\(record.revision) · " + record.check.title)
                Text((record.checkedAt ?? record.openedAt), format: .dateTime.month().day().hour().minute().second())
                    .foregroundStyle(.secondary)
            }
            Button(studioText("定位到对话")) { locate(item.id.turnID) }
                .buttonStyle(.link)
        }
        .font(.caption)
    }

    private func current(_ value: Preview) -> Bool {
        guard !assistant.expired, assistant.current.id == value.id, value.policy == assistant.reviewPolicy,
              value.keys == (UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? ""),
              assistant.phase == .idle, !assistant.current.hasTask else { return false }
        return Review.handoff(items: checklist, facts: facts) == value.text
    }

    private func handoffPreview(_ value: Preview) -> some View {
        let valid = current(value)
        return VStack(alignment: .leading, spacing: 12) {
            Text(studioText("预览交接摘要")).font(.headline)
            Text(studioText("仅包含本地计数、核对记录、待查主题和只读操作。省略资源名、问答原文和日志。"))
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                if valid {
                    Text(verbatim: value.text).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else { Text(studioText("会话已变化，请重新生成。")) }
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { preview = nil }.keyboardShortcut(.cancelAction)
                Button(studioText("保存交接摘要…")) { save(value) }
                    .disabled(!valid).buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("aiHandoffSave")
            }
        }
        .padding(18)
        .frame(minWidth: 340, idealWidth: 490, minHeight: 280, idealHeight: 420)
    }

    private func save(_ value: Preview) {
        guard current(value), let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [AIDiagnosisReport.contentType]
        panel.nameFieldStringValue = "LEO-Deck-Handoff.md"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            guard preview?.id == value.id, current(value) else { preview = nil; failed = true; return }
            do { try Data(value.text.utf8).write(to: url, options: .atomic) }
            catch { failed = true }
            preview = nil
        }
    }
}

extension DesktopAIAssistantPane {
    @ViewBuilder func goalHeader(_ run: AIInvestigation) -> some View {
        if let scope = assistant.scope {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(run.guidedRepair ? studioText("引导修复") : studioText("仅定位原因"), systemImage: "scope")
                    .fontWeight(.medium).fixedSize()
                Button { locate(scope) } label: {
                    Text(verbatim: scope.resourceTitle + " · " + scope.title)
                        .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                }
                .buttonStyle(.link).disabled(!workspace.canRevealAIScope(scope))
                .help(scope.title + " · " + (scope.pod.uid ?? ""))
            }
            if run.guidedRepair {
                let recovery = run.recovery
                let index = run.active ? 1 : recovery?.stable == true ? 4 :
                    recovery?.busy == true || recovery?.reset != nil ? 3 : 2
                let phases = [studioText("授权"), studioText("排查"), studioText("处理"), studioText("验证"), studioText("业务验收")]
                if run.active || run.phase == .completed || run.phase == .partial {
                    WorkloadFilterLayout {
                        ForEach(phases.indices, id: \.self) { position in
                            Text(verbatim: "\(position + 1) " + phases[position])
                                .fontWeight(position == index ? .semibold : .regular)
                                .foregroundStyle(position == index ? palette.reference : palette.muted)
                                .accessibilityAddTraits(position == index ? .isSelected : [])
                        }
                    }
                    .font(Typography.chatDetail)
                    .accessibilityIdentifier("aiGoalStages")
                }
            }
        }
    }

    func goalResultCard(_ run: AIInvestigation) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            goalHeader(run)
            if !assistant.expired, run.calls > 0, let summary = run.relationSummary {
                Label(studioText("关联资源"), systemImage: "link").fontWeight(.medium)
                Text(verbatim: summary).textSelection(.enabled)
            }
            investigationTrace(run)
            if !assistant.expired, run.phase == .completed || run.phase == .partial {
                if run.guidedRepair { goalRepairControls(run) }
                if let recovery = run.recovery {
                    Divider()
                    goalVerification(run, recovery: recovery)
                }
                if run.guidedRepair {
                    GoalHandoffPreview(summary: run.goalHandoff).id(run.id)
                }
            }
        }
        .font(Typography.detail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(palette.reference.opacity(0.06), in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiGoalResult")
    }

    @ViewBuilder private func goalRepairControls(_ run: AIInvestigation) -> some View {
        if let guidance = run.repairGuidance, run.repairReceipt == nil, run.recovery?.stable != true {
            Label(studioText("处理建议"), systemImage: "list.clipboard").fontWeight(.medium)
            Text(verbatim: guidance).textSelection(.enabled)
        }
        if let receipt = run.repairReceipt {
            Text(receipt.kind.title).fontWeight(.medium)
            let title = receipt.status == .submitted && run.recovery?.observation.last != nil
                ? studioText("已提交") : receipt.status.title
            Label(title, systemImage: "doc.plaintext").fontWeight(.medium)
                .accessibilityIdentifier("aiGoalReceipt")
            Text(verbatim: receipt.date.formatted(date: .abbreviated, time: .standard)
                 + " · " + studioText("提交尝试 \(receipt.attempted ? 1 : 0) 次"))
                .foregroundStyle(.secondary)
        } else if let signal = run.repairSignal, run.recovery?.busy != true && run.recovery?.stable != true {
            let restriction = workspace.goalRepairRestriction(run, workbench: workbench)
            if let restriction {
                Label(restriction, systemImage: "lock").foregroundStyle(palette.warning)
            } else {
                Text(signal.kind.title).fontWeight(.medium)
                Text(signal.kind == .reference
                     ? studioText("仅本机读取所属 Deployment、修订模板与同属副本。只有唯一匹配的配置引用可进入原生确认。")
                     : studioText("在本机核对告警、所属 Deployment、修订模板和同属副本。仅预检单项差异，提交前再次核对。"))
                Button(studioText("核对修订并预览")) {
                    guard assistant.current.investigation?.id == run.id else { return }
                    workspace.previewGoalRepair(run, workbench: workbench)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("aiGoalPreviewRepair")
            }
        } else if run.repairGuidance == nil && run.recovery?.busy != true && run.recovery?.stable != true {
            Label(studioText("没有可直接确认的变更。请按排查结果在配置源或维护入口处理。"), systemImage: "list.clipboard")
                .foregroundStyle(.secondary)
        }
    }

    private func goalVerification(_ run: AIInvestigation, recovery: AIGoalRecovery) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(recovery.targetLabel, systemImage: "heart.text.square")
                .fontWeight(.medium).textSelection(.enabled)
            Text(verbatim: recovery.stage).fontWeight(.medium)
                .accessibilityIdentifier("aiGoalRecoveryStage")
            if recovery.busy || recovery.stable {
                ProgressView(value: Double(min(recovery.seconds, 300)), total: 300)
                    .accessibilityLabel(studioText("连续稳定时间"))
                    .accessibilityIdentifier("aiGoalStability")
            }
            Text(verbatim: recovery.summary).monospacedDigit().textSelection(.enabled)
            if recovery.busy {
                Button(studioText("停止观察")) { assistant.stopGoalVerification(run.id) }
                    .accessibilityIdentifier("aiGoalStopVerification")
            } else if recovery.stable {
                if !recovery.businessConfirmed { businessReview(run, recovery: recovery) }
            } else {
                Text(recovery.target.kind == .services
                     ? studioText("允许每 15 秒核对 Service、EndpointSlice 与匹配 Pod。连续稳定 5 分钟达标，最多观察 15 分钟，不调用模型。")
                     : recovery.target.kind == .deployments
                     ? studioText("允许每 15 秒只读核对 Deployment、ReplicaSet 和所属 Pod。连续稳定 5 分钟达标，最多观察 15 分钟，不调用模型。")
                     : studioText("允许每 15 秒只读核对此 Pod。连续稳定 5 分钟达标，最多观察 15 分钟，不调用模型。"))
                    .foregroundStyle(.secondary)
                Button(verificationTitle(run)) { assistant.startGoalVerification(run.id) }
                    .disabled(assistant.phase != .idle || assistant.current.hasTask)
                    .accessibilityIdentifier("aiGoalStartVerification")
            }
        }
        .accessibilityIdentifier("aiGoalRecovery")
    }

    private func verificationTitle(_ run: AIInvestigation) -> String {
        switch run.repairReceipt?.status {
        case .submitted: studioText("允许并验证恢复")
        case .unknown: studioText("只读核对提交结果")
        case .conflict: studioText("只读核对新发布")
        default: studioText("外部已处理，验证恢复")
        }
    }

    @ViewBuilder private func businessReview(_ run: AIInvestigation, recovery: AIGoalRecovery) -> some View {
        Text(studioText("确认前将只读复核最新健康状态。请自行验证业务功能。"))
            .foregroundStyle(.secondary)
        WorkloadFilterLayout {
            Button(studioText("我已验证业务恢复")) { assistant.confirmGoalRecovery(run.id, recovered: true) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("aiGoalBusinessConfirmed")
            if !recovery.businessFailed {
                Button(studioText("业务仍异常")) { assistant.confirmGoalRecovery(run.id, recovered: false) }
                    .accessibilityIdentifier("aiGoalBusinessFailed")
            }
        }
        .disabled(assistant.phase != .idle || assistant.current.hasTask)
        if recovery.businessFailed, recovery.target.kind == .services {
            Text(studioText("端点就绪不能确认业务恢复，请核对网关、依赖和错误率。"))
        } else if recovery.businessFailed, recovery.endpoints.isEmpty {
            Text(studioText("列出同命名空间的 Service，在本机核对最多 5 个匹配服务的就绪端点覆盖。"))
                .foregroundStyle(.secondary)
            Button(studioText("允许本次核对端点")) { assistant.checkGoalEndpoints(run.id) }
                .disabled(assistant.phase != .idle || assistant.current.hasTask)
                .accessibilityIdentifier("aiGoalCheckEndpoints")
        }
    }
}
