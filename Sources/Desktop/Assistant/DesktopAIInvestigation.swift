import SwiftUI

extension DesktopAIAssistantPane {
    @ViewBuilder func investigationSheet(_ scope: AIPodScope) -> some View {
        if let configuration, configuration.isReady {
            AIInvestigationSetup(assistant: assistant, sessionID: assistant.current.id, scope: scope,
                                 provider: configuration, onStart: {
                followSubmission = true
                showingInvestigation = false
            }) {
                destinationDetails(configuration)
                if usesHTTP(configuration) { StudioHTTPWarning() }
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text(studioText("请先选择 AI 服务。")).font(.headline)
                HStack {
                    Button(studioText("取消")) { showingInvestigation = false }
                        .keyboardShortcut(.cancelAction)
                    Button(studioText("前往 AI 设置")) {
                        showingInvestigation = false
                        openSettings()
                    }
                }
            }
            .padding(20)
        }
    }

    func investigationCard(_ run: AIInvestigation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(verbatim: run.stage)
                } icon: {
                    if run.phase == .awaitingApproval {
                        Image(systemName: "lock.open").foregroundStyle(palette.warning)
                    } else {
                        AIActivityWave(stage: run.phase == .invoking ? .waiting : .checking, active: activityVisible)
                    }
                }
                    .font(Typography.conversation.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(studioText("停止调查")) {
                    guard assistant.current.investigation?.id == run.id else { return }
                    assistant.cancel()
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .help(studioText("停止本地等待后，原请求仍可能计费。"))
                .accessibilityIdentifier("aiInvestigationStop")
            }
            investigationTrace(run)
            if let request = run.requested {
                investigationRead(run, action: request).id(run.approvalID)
            } else if let draft = run.approval {
                investigationSend(run, draft: draft).id(run.approvalID)
            }
        }
        .font(Typography.detail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.reference.opacity(0.06), in: .rect(cornerRadius: 9))
        .accessibilityIdentifier("aiInvestigationCard")
    }

    private func investigationRead(_ run: AIInvestigation, action: AIDecisionAction) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            switch action {
            case .podWarnings:
                Label(studioText("告警事件 · 核对异常和时间"), systemImage: "exclamationmark.triangle")
            case .previousLog, .currentLog:
                Label(action == .previousLog
                      ? studioText("读取上次日志（最多 100 行）")
                      : studioText("读取当前日志（最近 5 分钟，最多 100 行）"), systemImage: "doc.text")
                if let label = run.logLabel { Text(verbatim: label) }
                Text(studioText("目标模式的日志和本机提取结果保留在这台 Mac。"))
            case .relatedSummary:
                Text(studioText("关联资源"))
            }
            if let purpose = run.purpose {
                Text(studioText("检查原因 · \(purpose)")).foregroundStyle(.secondary)
            }
            WorkloadFilterLayout {
                Button(studioText("允许本次读取")) { assistant.approveInvestigation(run.approvalID) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("aiInvestigationAllowRead")
                Button(studioText("跳过本次读取")) { assistant.skipInvestigation(run.approvalID) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("aiInvestigationSkipRead")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("aiInvestigationRead")
    }

    private func investigationSend(_ run: AIInvestigation, draft: AIRequestPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(studioText("确认发送内容")).fontWeight(.medium)
            destinationDetails(draft.configuration)
            if usesHTTP(draft.configuration) { StudioHTTPWarning() }
            Text(verbatim: studioText("\(draft.input.evidence.count) 项证据") + " · " + draft.plan.label
                 + " · " + String(format: "%.1f KiB", Double(draft.byteCount) / 1024))
                .foregroundStyle(.secondary).monospacedDigit()
            if let log = draft.input.evidence.first(where: { $0.kind == .log }) {
                Label(studioText("本次将附带以下日志片段"), systemImage: "doc.text")
                    .foregroundStyle(palette.warning)
                ScrollView {
                    Text(verbatim: log.text).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 96).padding(6)
                .background(palette.well, in: .rect(cornerRadius: 6))
            }
            requestNotices(draft)
            DisclosureGroup(studioText("预览完整请求")) {
                requestMessages(draft).padding(.top, 6)
            }
            .accessibilityIdentifier("aiInvestigationPreview")
            WorkloadFilterLayout {
                Button(draft.configuration.mode == .cli ? studioText("运行本地诊断") : studioText("确认发送")) {
                    assistant.approveInvestigation(run.approvalID)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!draft.canSend)
                .accessibilityIdentifier("aiInvestigationConfirm")
                Button(studioText("不再发送，结束调查")) { assistant.skipInvestigation(run.approvalID) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("aiInvestigationDeclineSend")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The launch sheet only approves actions for the resource and service displayed here.
/// A capability check uses synthetic inputs and never submits the current draft.
private struct AIInvestigationSetup<Destination: View>: View {
    @ObservedObject var assistant: DesktopAIAssistant
    let sessionID: UUID
    let scope: AIPodScope
    let provider: AIProviderConfiguration
    let onStart: () -> Void
    @ViewBuilder let destination: () -> Destination

    @Environment(\.dismiss) private var dismiss
    @State private var events = false
    @State private var approvedLog: AIGoalLogTarget?
    @State private var automatic = false
    @State private var probing: Task<Void, Never>?
    @State private var issue: String?

    private var destinationAllowed: Bool {
        assistant.current.id == sessionID && assistant.scope == scope && !assistant.expired &&
        assistant.provider(for: assistant.current) == provider && (!assistant.offlineOnly || provider.mode == .cli)
    }

    private var previewRequired: Bool { assistant.confirmExternal && provider.mode != .cli }

    private var plan: AITaskPlan {
        AITaskPlan(question: assistant.question, scope: scope, snapshot: assistant.snapshot,
                   excluded: assistant.excluded, refreshRequired: true)
    }

    private var canReadMore: Bool { !AITaskPlan.existingOnly(assistant.question) && !AIWorkRequest.primaryOnly(assistant.question) }

    private var plannedLog: AIGoalLogTarget? {
        guard canReadMore, !assistant.excluded.contains(.log),
              !AITaskPlan.exclusions(in: assistant.question).contains(.log),
              let snapshot = assistant.snapshot else { return nil }
        return AIGoalLogTarget(snapshot)
    }

    private var restriction: String? {
        guard destinationAllowed else { return studioText("请先核对目标和 AI 服务，问题已保留。") }
        let state = assistant.current
        guard assistant.phase == .idle, !state.hasTask, state.queue.isEmpty,
              assistant.failedTarget == nil, state.recoverySource == nil, !state.unfinishedLimitReached else {
            return studioText("请先处理队列或未完成的问题。")
        }
        guard assistant.snapshot != nil, !assistant.excluded.contains(.status) else {
            return studioText("请先更新证据并附加资源状态。")
        }
        if assistant.questionTooLong { return studioText("问题太长，请缩短后再发送。") }
        guard !assistant.question.trimmed.isEmpty else { return studioText("请先在输入框中填写调查目标。") }
        guard !assistant.historicalMode, assistant.related.isEmpty, !assistant.compare,
              plan.intent == .diagnose || plan.intent == .compare else {
            return studioText("调查仅支持单个 Pod 的实时排障，其他问题请用常规发送。")
        }
        return nil
    }

    var body: some View {
        let verified = assistant.canInvestigate(provider)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(studioText("目标模式"), systemImage: "scope").font(.headline)
                Spacer()
                DesktopLocalGuide(label: studioText("确认材料"), lines: [
                    studioText("本次将核对资源状态，最多调用模型 3 次、补充读取 2 次。"),
                    canReadMore && events ? studioText("允许按需读取一次告警事件") : studioText("新增读取需另行确认。"),
                    studioText("按故障类型核对日志，并在结束前列出证据缺口。")
                ])
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: scope.resourceTitle + " · " + scope.title).fontWeight(.medium)
                    if !assistant.questionPreview.isEmpty {
                        Text(verbatim: assistant.questionPreview).textSelection(.enabled)
                    }
                    destination()
                    if !destinationAllowed && assistant.offlineOnly && provider.mode != .cli {
                        Label(studioText("仅允许离线 CLI"), systemImage: "lock").foregroundStyle(.orange)
                    } else if verified {
                        permissions
                    } else {
                        probeControls
                    }
                    if let warning = issue ?? restriction {
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button(studioText("取消")) {
                    probing?.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(studioText("开始排查")) { start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!verified || probing != nil || restriction != nil)
                    .accessibilityIdentifier("aiInvestigationStart")
            }
        }
        .padding(18)
        .frame(width: 460, height: 480)
        .onDisappear { probing?.cancel() }
        .onChange(of: destinationAllowed) {
            if !destinationAllowed { probing?.cancel(); dismiss() }
        }
        .onChange(of: previewRequired) { automatic = false }
        .onChange(of: plannedLog) { approvedLog = nil }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            Text(studioText("只读排查 · 最多调用模型 3 次、补充读取 2 次。"))
                .fontWeight(.medium)
            if canReadMore {
                let selection = plan.selection
                if selection.events {
                    Toggle(studioText("允许按需读取一次告警事件"), isOn: $events)
                        .accessibilityIdentifier("aiInvestigationEvents")
                }
                logPermission
                Text(studioText("沿用已选材料。未勾选的新增读取会单独询问。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if previewRequired {
                Label(studioText("联网发送前逐次确认"), systemImage: "lock")
            } else {
                Toggle(studioText("本次自动发送问题、状态和已授权的脱敏告警"), isOn: $automatic)
                    .accessibilityIdentifier("aiInvestigationAutomatic")
            }
            Text(studioText("目标模式的日志和本机提取结果保留在这台 Mac。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .toggleStyle(.checkbox)
    }

    @ViewBuilder private var logPermission: some View {
        if let target = plannedLog {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(studioText("允许本机核对本次容器日志"), isOn: Binding(
                    get: { approvedLog == target },
                    set: { approvedLog = $0 ? target : nil }
                ))
                .accessibilityIdentifier("aiInvestigationLocalLog")
                Text(verbatim: target.label)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var probeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(studioText("首次使用需用模拟数据验证模型能否选择工具并提交诊断。最多调用模型 2 次，联网服务可能计费。"))
            if probing == nil {
                Button(studioText("测试调查能力"), action: probe)
                    .disabled(!destinationAllowed)
                    .accessibilityIdentifier("aiInvestigationProbe")
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(studioText("等待模型响应"))
                }
            }
        }
    }

    private func probe() {
        guard probing == nil, destinationAllowed else { return }
        issue = nil
        probing = Task { @MainActor in
            defer { probing = nil }
            do {
                try await assistant.probeInvestigation(provider)
            } catch {
                guard !Task.isCancelled else { return }
                issue = (error as? AIModelError)?.localizedDescription ?? studioText("调查能力测试未通过，可继续使用常规发送。")
            }
        }
    }

    private func start() {
        guard restriction == nil, probing == nil, assistant.canInvestigate(provider) else { return }
        let selection = plan.selection
        assistant.startInvestigation(provider, events: canReadMore && selection.events && events,
                                     automatic: !previewRequired && automatic, goalMode: true,
                                     goalLogGrant: plannedLog == approvedLog ? approvedLog : nil)
        if assistant.current.investigation?.active == true { onStart() }
        else { issue = assistant.issue ?? studioText("请先核对目标和 AI 服务，问题已保留。") }
    }
}
