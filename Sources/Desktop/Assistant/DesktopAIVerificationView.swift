import SwiftUI
import UniformTypeIdentifiers

private typealias Review = AIVerificationLedger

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
                    if assistant.current.recoveryConfirmed {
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
        if !assistant.current.hasTask, assistant.phase == .idle,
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
