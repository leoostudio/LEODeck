import SwiftUI

extension DesktopAIAssistantPane {
    func taskAccess(_ plan: AITaskPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            questionBubble(assistant.current.submittedQuestion ?? "")
            AITaskAccessView(plan: plan) { selection in
                guard assistant.current.taskPlan?.id == plan.id else { return }
                assistant.approveMaterials(selection)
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
    let approve: (AITaskPlan.Selection) -> Void
    let useExisting: () -> Void
    let cancel: () -> Void
    @State private var selection: AITaskPlan.Selection

    init(plan: AITaskPlan, approve: @escaping (AITaskPlan.Selection) -> Void,
         useExisting: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.plan = plan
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
            }
            if let relation = plan.relationLabel {
                Toggle(relation, isOn: $selection.relations)
                    .accessibilityIdentifier("aiReadRelations")
            }
            if let exit = plan.selection.exit {
                Toggle(studioText("\(exit.container) 的上次日志 · 最多 100 行"), isOn: $selection.previousLog)
                    .accessibilityIdentifier("aiReadPreviousLog")
            }
            WorkloadFilterLayout {
                Button(studioText("允许本次读取")) { approve(selection) }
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
