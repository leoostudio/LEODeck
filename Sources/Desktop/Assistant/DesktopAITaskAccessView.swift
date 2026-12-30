import SwiftUI

struct AIGrantPicker: View {
    let sending: Bool
    let persistent: Bool
    @Binding var duration: AIGrantDuration

    var body: some View {
        Picker(sending ? studioText("发送授权") : studioText("读取授权"), selection: $duration) {
            ForEach(AIGrantDuration.allCases.filter { persistent || $0 != .sevenDays }, id: \.self) { choice in
                Text(choice.title).tag(choice)
            }
        }
        .pickerStyle(.menu).controlSize(.small).fixedSize()
        .accessibilityIdentifier(sending ? "aiSendGrantDuration" : "aiReadGrantDuration")
    }
}

extension DesktopAIAssistantPane {
    @ViewBuilder var grantPanel: some View {
        let rows = assistant.activeGrants(assistant.current)
        if !rows.isEmpty {
            DisclosureGroup(studioText("已授权范围 · \(rows.count)")) {
                ForEach(rows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((row.recipient == nil ? studioText("读取授权") : studioText("发送授权")) +
                                 " · " + row.field.title)
                            Text(row.expires?.formatted(date: .abbreviated, time: .shortened) ?? row.duration.title)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(studioText("撤销")) { assistant.revokeGrants([row]) }.buttonStyle(.link)
                    }
                }
                Button(studioText("撤销当前对象的全部授权")) { assistant.revokeGrants(rows) }
                    .buttonStyle(.link).accessibilityIdentifier("aiRevokeGrants")
            }.font(.caption)
        }
    }

    @ViewBuilder func grantSendPicker(_ draft: AIRequestPreview) -> some View {
        if let scope = assistant.scope, assistant.sendRecipient(assistant.current, draft: draft) != nil {
            AIGrantPicker(sending: true, persistent: AIGrant.canPersist(scope),
                          duration: Binding(get: { assistant.current.approvalDuration },
                                            set: { assistant.current.approvalDuration = $0 }))
            Text(studioText("仅复用同一对象、模型和脱敏字段的授权，不含日志和历史问答。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func taskAccess(_ plan: AITaskPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            questionBubble(assistant.current.submittedQuestion ?? "")
            AITaskAccessView(plan: plan, persistent: assistant.scope.map(AIGrant.canPersist) == true,
                             reused: assistant.current.submission?.reusedReads ?? []) { selection, duration in
                guard assistant.current.taskPlan?.id == plan.id else { return }
                assistant.approveMaterials(selection, duration: duration)
            } useExisting: {
                guard assistant.current.taskPlan?.id == plan.id else { return }
                assistant.useExistingMaterials()
            } cancel: {
                guard assistant.current.taskPlan?.id == plan.id else { return }
                assistant.cancelApproval()
            }
            .id(plan.id)
        }
    }

    func followUpPlan(_ turn: AIDiagnosisTurn) -> AITaskPlan? {
        guard let scope = assistant.scope, let snapshot = assistant.snapshot,
              scope.mode == .resource, assistant.current.canSupplement, assistant.current.investigation?.active != true,
              latest?.id == turn.id, turn.allowedForMemory, !turn.relatedEvidence, !turn.historical,
              turn.input.capturedAt == snapshot.capturedAt, !assistant.historicalMode,
              turn.input.chatMode != AIChatMode.general.rawValue,
              !assistant.omitted.contains(turn.id), turn.sources.isDisjoint(with: assistant.omitted),
              turn.privacy == assistant.policy, turn.customKeys == assistant.customKeys,
              !workspace.changingContext, !workspace.batchMode,
              turn.diagnosis.missingInformation != nil || turn.diagnosis.checks?.isEmpty == false else { return nil }
        let plan = AITaskPlan(question: turn.input.question, scope: scope, snapshot: snapshot,
                              excluded: assistant.excluded.union(turn.excluded), latest: turn)
        guard plan.needsApproval,
              turn.configuration == (try? assistant.provider(for: assistant.current)?.resolvedForConversation()) else { return nil }
        return plan
    }

    @ViewBuilder func materialFollowUp(_ turn: AIDiagnosisTurn) -> some View {
        if let plan = followUpPlan(turn) {
            Button {
                guard let current = followUpPlan(turn) else { return }
                assistant.supplementMaterials(current)
            } label: {
                Label(plan.selection.exit != nil ? studioText("补充上次日志…") :
                      plan.offerRelations ? studioText("补充关联状态…") : studioText("补充告警事件…"),
                      systemImage: "plus.circle")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("aiSupplementMaterials")
        }
    }
}

private struct AITaskAccessView: View {
    let plan: AITaskPlan
    let persistent: Bool
    let reused: Set<AIDecisionAction>
    let approve: (AITaskPlan.Selection, AIGrantDuration) -> Void
    let useExisting: () -> Void
    let cancel: () -> Void
    @State private var selection: AITaskPlan.Selection
    @State private var duration = AIGrantDuration.once

    init(plan: AITaskPlan, persistent: Bool, reused: Set<AIDecisionAction>,
         approve: @escaping (AITaskPlan.Selection, AIGrantDuration) -> Void,
         useExisting: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.plan = plan
        self.persistent = persistent
        self.reused = reused
        self.approve = approve
        self.useExisting = useExisting
        self.cancel = cancel
        _selection = State(initialValue: plan.selection)
    }

    private var selected: Bool {
        (plan.offerEvents && selection.events) || (plan.offerRelations && selection.relations) || selection.previousLog
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(plan.goal, systemImage: "checklist").font(.callout.weight(.medium))
            Text(studioText("本次只读，联网发送前可核对内容。"))
                .font(DesktopAIAssistantPane.Typography.detail).foregroundStyle(.secondary)
            if plan.selection.events {
                Toggle(studioText("告警事件 · 核对异常和时间"), isOn: $selection.events)
                    .accessibilityIdentifier("aiReadEvents")
                if reused.contains(.podWarnings) { Text(studioText("已授权告警读取")).font(.caption) }
            }
            if let relation = plan.relationLabel {
                Toggle(relation, isOn: $selection.relations)
                    .accessibilityIdentifier("aiReadRelations")
                if reused.contains(.relatedSummary) { Text(studioText("已授权关联状态读取")).font(.caption) }
            }
            if let exit = plan.selection.exit {
                Toggle(studioText("\(exit.container) 的上次日志 · 最多 100 行"), isOn: $selection.previousLog)
                    .accessibilityIdentifier("aiReadPreviousLog")
            }
            if selection.events || selection.relations {
                AIGrantPicker(sending: false, persistent: persistent, duration: $duration)
                Text(studioText("只记住状态和勾选的摘要，日志仅限本次。")).font(.caption).foregroundStyle(.secondary)
            }
            WorkloadFilterLayout {
                Button(duration == .once ? studioText("允许本次读取") : studioText("允许所选读取")) { approve(selection, duration) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!selected)
                    .accessibilityIdentifier("aiApproveMaterials")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiGrant))
                    #endif
                Button(studioText("仅用已有信息"), action: useExisting)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("aiUseExistingMaterials")
                Button(studioText("取消"), action: cancel)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("aiCancelMaterials")
            }
        }
        .toggleStyle(.checkbox)
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}
