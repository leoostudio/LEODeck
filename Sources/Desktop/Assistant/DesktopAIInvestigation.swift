import SwiftUI

/// Use the same disclosure at launch and when a missing permission is requested.
private func relationScope(_ scope: AIPodScope, path: AIPodRelationPath?, guided: Bool) -> String {
    switch scope.pod.kind {
    case .pods:
        if path == .services {
            return studioText("列出同命名空间的 Service，最多核对 4 个匹配服务的 EndpointSlice。仅本次在本机核对。")
        }
        return studioText("读取所属控制器和上级 Deployment，列出同命名空间的 Pod，统计同组副本就绪数。仅本次在本机核对。")
    case .deployments:
        return studioText("列出同命名空间的 ReplicaSet 和 Pod，按所属关系统计状态。")
    case .ingresses:
        return studioText("列出同命名空间的 Service，统计后端与端口匹配数。")
    case .services:
        if guided {
            return studioText("核对 EndpointSlice。有选择器时，同时读取同命名空间匹配的 Pod，检查就绪与命名端口。仅本次在本机核对。")
        }
        return studioText("读取关联 EndpointSlice，统计就绪端点数。")
    case .cronjobs:
        return studioText("列出同命名空间的 Job，统计所属任务状态。")
    default:
        return studioText("列出同命名空间的 Pod，统计所属副本状态。")
    }
}

extension DesktopAIAssistantPane {
    @ViewBuilder func investigationSheet(_ scope: AIPodScope) -> some View {
        if let configuration, configuration.isReady {
            AIInvestigationSetup(assistant: assistant, sessionID: assistant.current.id, scope: scope,
                                 provider: configuration, readOnly: workspace.readOnly || workbench.isReadOnly(scope.connection),
                                 onStart: {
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
            if run.localLogOnly { goalHeader(run) }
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
            if run.localLogOnly, let last = run.steps.last {
                Label(last.title, systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
            }
            if let request = run.requested {
                investigationRead(run, action: request).id(run.approvalID)
            } else if let draft = run.approval {
                investigationSend(run, draft: draft).id(run.approvalID)
            }
            investigationTrace(run)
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
                Label(studioText("核对关联资源"), systemImage: "link")
                if let scope = assistant.scope {
                    Text(relationScope(scope, path: run.relationPath, guided: run.guidedRepair))
                    if !scope.isPod && !(run.guidedRepair && scope.pod.kind == .services) {
                        Text(studioText("脱敏汇总需单独取得发送授权，可沿用本服务的有效授权。")).foregroundStyle(.secondary)
                    }
                }
            }
            if let purpose = run.purpose {
                Text(studioText("检查原因 · \(purpose)")).foregroundStyle(.secondary)
            }
            if run.localLogOnly && (action == .podWarnings || (action == .relatedSummary && !isPod &&
                    !(run.guidedRepair && assistant.scope?.pod.kind == .services))) {
                AIGrantPicker(sending: false, persistent: assistant.scope.map(AIGrant.canPersist) == true,
                              duration: Binding(get: { assistant.current.approvalDuration },
                                                set: { assistant.current.approvalDuration = $0 }))
            }
            WorkloadFilterLayout {
                Button(assistant.current.approvalDuration == .once ? studioText("允许本次读取") : studioText("允许所选读取")) {
                    assistant.approveInvestigation(run.approvalID, duration: assistant.current.approvalDuration)
                }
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
            if run.localLogOnly, let summary = draft.input.evidence.first(where: { $0.source == .related }) {
                Label(studioText("本次将发送关联状态的脱敏汇总"), systemImage: "link")
                Text(verbatim: summary.text).textSelection(.enabled)
            }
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
            if run.localLogOnly { grantSendPicker(draft) }
            WorkloadFilterLayout {
                Button(draft.configuration.mode == .cli ? studioText("运行本地诊断") : studioText("确认发送")) {
                    assistant.approveInvestigation(run.approvalID, duration: assistant.current.approvalDuration)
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
    let readOnly: Bool
    let onStart: () -> Void
    @ViewBuilder let destination: () -> Destination

    @Environment(\.dismiss) private var dismiss
    @State private var events = false
    @State private var related = false
    @State private var guidedRepair = false
    @State private var approvedLog: AIGoalLogTarget?
    @State private var automatic = false
    @State private var localOnly = false
    @State private var readDuration = AIGrantDuration.goal
    @State private var sendDuration = AIGrantDuration.goal
    @State private var reuseRead = true
    @State private var reuseSend = true
    @State private var probing: Task<Void, Never>?
    @State private var issue: String?

    private var destinationAllowed: Bool {
        assistant.current.id == sessionID && assistant.scope == scope && !assistant.expired &&
        assistant.provider(for: assistant.current) == provider && (!assistant.offlineOnly || provider.mode == .cli)
    }

    private var previewRequired: Bool { (assistant.confirmExternal || assistant.policy.strict) && provider.mode != .cli }

    private var rememberedWarnings: Bool {
        canReadMore && !AITaskPlan.readExclusions(in: assistant.question).contains(.event) &&
            assistant.allowsRead(assistant.current, action: .podWarnings, goal: sessionID)
    }

    private var relationPath: AIPodRelationPath? {
        scope.isPod && canReadMore ? (AIPodRelationPath.suggested(for: assistant.question) ?? .owner) : nil
    }

    private var offerRelation: Bool { canReadMore && !assistant.excluded.contains(.status) }

    private var rememberedRelation: Bool {
        !scope.isPod && !deepService && offerRelation && assistant.allowsRead(assistant.current, action: .relatedSummary, goal: sessionID)
    }

    private var rememberedSend: Set<AIGrant.Field> {
        guard let resolved = try? provider.resolvedForConversation(),
              let recipient = AIGrant.recipient(resolved, policy: assistant.policy, keys: assistant.customKeys,
                                                contract: .decisionV1(finalOnly: false)) else { return [] }
        return Set(assistant.activeGrants(assistant.current).compactMap { grant in
            guard grant.recipient == recipient, grant.goal == nil,
                  grant.field != .relations || (!scope.isPod && !deepService && offerRelation) else { return nil }
            return grant.field
        })
    }

    private var plan: AITaskPlan {
        AITaskPlan(question: assistant.question, scope: scope, snapshot: assistant.snapshot,
                   excluded: assistant.excluded, refreshRequired: true,
                   pageFocus: assistant.resolvedPageFocus(for: assistant.question))
    }

    private var canReadMore: Bool { !AITaskPlan.existingOnly(assistant.question) && !AIWorkRequest.primaryOnly(assistant.question) }
    private var deepService: Bool { guidedRepair && scope.pod.kind == .services }

    private var plannedLog: AIGoalLogTarget? {
        guard scope.isPod, canReadMore, !assistant.excluded.contains(.log),
              !AITaskPlan.readExclusions(in: assistant.question).contains(.log),
              let snapshot = assistant.snapshot else { return nil }
        let focus = assistant.resolvedPageFocus(for: assistant.question)
        guard let target = AIGoalLogTarget.planned(in: snapshot, question: assistant.question, focus: focus),
              !snapshot.focusingCurrentLog(on: focus?.container).hasMatchingLog(target.action) else { return nil }
        return target
    }

    private var restriction: String? {
        guard destinationAllowed else { return studioText("请先核对目标和 AI 服务，问题已保留。") }
        let state = assistant.current
        guard assistant.phase == .idle, !state.hasTask, state.queue.isEmpty,
              state.investigation?.recovery?.busy != true, assistant.failedTarget == nil,
              state.recoverySource == nil, !state.unfinishedLimitReached else {
            return studioText("请先处理队列或未完成的问题。")
        }
        guard assistant.snapshot != nil, !assistant.excluded.contains(.status) else {
            return studioText("请先更新证据并附加资源状态。")
        }
        if assistant.questionTooLong { return studioText("问题太长，请缩短后再发送。") }
        guard !assistant.question.trimmed.isEmpty else { return studioText("请先在输入框中填写调查目标。") }
        guard scope.supportsGoalMode, !assistant.historicalMode, assistant.related.isEmpty, !assistant.compare,
              plan.intent == .diagnose || plan.intent == .compare else {
            return studioText("目标模式仅支持单个资源的实时排障。其他问题请用普通问答。")
        }
        return nil
    }

    private var startTitle: String {
        if approvedLog != nil, plannedLog == approvedLog { return studioText("允许本次日志并开始") }
        if reuseRead && (rememberedWarnings || rememberedRelation) && !events && !related && !automatic {
            return studioText("沿用授权并开始")
        }
        return studioText("授权并开始排查")
    }

    var body: some View {
        let verified = localOnly || assistant.canInvestigate(provider)
        return VStack(alignment: .leading, spacing: 12) {
            Label(studioText("目标模式"), systemImage: "scope").font(.headline)
            Text(verbatim: scope.resourceTitle + " · " + scope.title)
                .fontWeight(.medium).textSelection(.enabled).help(scope.pod.uid ?? "")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    goalSelection
                    readPermissions
                    Divider()
                    Toggle(studioText("仅在本机检查，不调用模型"), isOn: $localOnly)
                        .toggleStyle(.checkbox).disabled(probing != nil)
                        .accessibilityIdentifier("aiInvestigationLocalOnly")
                    if !localOnly {
                        destination()
                        if !destinationAllowed && assistant.offlineOnly && provider.mode != .cli {
                            Label(studioText("仅允许离线 CLI"), systemImage: "lock").foregroundStyle(.orange)
                        } else if verified {
                            sendPermissions
                        } else {
                            probeControls
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let warning = issue ?? restriction {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(studioText("取消")) {
                    probing?.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(startTitle) { start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!verified || probing != nil || restriction != nil)
                    .accessibilityIdentifier("aiInvestigationStart")
            }
        }
        .padding(18)
        .frame(width: 490, height: 590)
        .onDisappear { probing?.cancel() }
        .onChange(of: destinationAllowed) {
            if !destinationAllowed { probing?.cancel(); dismiss() }
        }
        .onChange(of: previewRequired) { automatic = false }
        .onChange(of: plannedLog) { approvedLog = nil }
        .onChange(of: relationPath) { related = false }
        .onChange(of: deepService) { related = false }
        .onChange(of: offerRelation) { related = false }
        .onChange(of: assistant.question) { issue = nil }
        .onChange(of: localOnly) { issue = nil }
    }

    private var goalSelection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let focus = assistant.resolvedPageFocus(for: assistant.question) {
                Label(focus.label, systemImage: "scope").font(.caption)
            }
            TextField(studioText("本轮目标"), text: $assistant.question, axis: .vertical)
                .lineLimit(1...4).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("aiGoalQuestion")
            Picker(studioText("本轮目标"), selection: $guidedRepair) {
                Text(studioText("仅定位原因")).tag(false)
                Text(studioText("引导修复")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("aiGoalMode")
            if !guidedRepair {
                Text(studioText("核对原因、证据和缺口，给出下一步检查。不预检变更。"))
            } else if readOnly {
                Label(studioText("当前环境只读，仅提供处理步骤。"), systemImage: "lock")
            } else if scope.isPod {
                Text(studioText("先核对故障证据。可预览恢复配置引用、内存限制、镜像或探针参数。每项变更都须单独确认。"))
            } else if deepService {
                Text(studioText("定位无可用端点的原因，按引导在配置源处理后返回验证。不会自动更改流量目标。"))
            } else {
                Text(studioText("排查后提供处理步骤，请在发布平台或资源维护入口执行变更。"))
            }
        }
    }

    private var readPermissions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Label(studioText("本机核对"), systemImage: "desktopcomputer").fontWeight(.medium)
            if let snapshot = assistant.snapshot {
                Text(verbatim: studioText("资源状态") + " · " + snapshot.capturedAt.formatted(date: .abbreviated, time: .standard))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if canReadMore {
                if rememberedWarnings || rememberedRelation {
                    let label = rememberedWarnings && rememberedRelation ? studioText("沿用告警和关联状态读取授权")
                        : rememberedWarnings ? studioText("沿用告警读取授权") : studioText("沿用关联状态读取授权")
                    Toggle(label, isOn: $reuseRead)
                        .accessibilityIdentifier("aiInvestigationReuseRead")
                }
                if plan.selection.events && !rememberedWarnings {
                    Toggle(studioText("允许按需读取一次告警事件"), isOn: $events)
                        .accessibilityIdentifier("aiInvestigationEvents")
                }
                logPermission
                if offerRelation {
                    if !rememberedRelation {
                        Toggle(studioText("核对关联资源"), isOn: $related)
                            .accessibilityIdentifier("aiInvestigationRelated")
                    }
                    Text(relationScope(scope, path: relationPath, guided: guidedRepair)).font(.caption).foregroundStyle(.secondary)
                }
                AIGrantPicker(sending: false, persistent: AIGrant.canPersist(scope), duration: $readDuration)
                Text(studioText("按需补充读取，最多 2 次。未授权的新增读取会单独询问。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if scope.isPod {
                Text(studioText("目标模式的日志和本机提取结果保留在这台 Mac。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
    }

    private var sendPermissions: some View {
        let fields = rememberedSend
        return VStack(alignment: .leading, spacing: 6) {
            Text(studioText("最多调用模型 3 次，不附带历史问答。")).font(.caption).foregroundStyle(.secondary)
            if !scope.isPod && !deepService && (!reuseSend || !fields.contains(.relations)) {
                Text(studioText("如需向模型发送脱敏汇总，会另行确认。")).font(.caption).foregroundStyle(.secondary)
            }
            if previewRequired {
                Label(studioText("联网发送前逐次确认"), systemImage: "lock")
            } else {
                if !fields.isEmpty {
                    Toggle(studioText("沿用本服务已授权的脱敏字段"), isOn: $reuseSend)
                    Text(verbatim: fields.map(\.title).sorted().joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle(studioText("本次自动发送问题、状态和已授权的脱敏告警"), isOn: $automatic)
                    .accessibilityIdentifier("aiInvestigationAutomatic")
                if automatic && provider.mode != .cli {
                    AIGrantPicker(sending: true, persistent: AIGrant.canPersist(scope), duration: $sendDuration)
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    @ViewBuilder private var logPermission: some View {
        if let target = plannedLog {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(target.action == .previousLog ? studioText("读取上次日志（最多 100 行）")
                       : studioText("读取当前日志（最近 5 分钟，最多 100 行）"), isOn: Binding(
                    get: { approvedLog == target },
                    set: { approvedLog = $0 ? target : nil }
                ))
                .accessibilityIdentifier("aiInvestigationLocalLog")
                Text(verbatim: target.label)
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if scope.isPod, let log = assistant.log, !assistant.excluded.contains(.log),
                  !AITaskPlan.readExclusions(in: assistant.question).contains(.log) {
            Label(studioText("已附加日志") + " · " + log.container, systemImage: "doc.text")
                .font(.caption).foregroundStyle(.secondary)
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
        guard restriction == nil, probing == nil, localOnly || assistant.canInvestigate(provider) else { return }
        let selection = plan.selection
        assistant.startInvestigation(provider, events: canReadMore && selection.events && events && !rememberedWarnings,
                                     automatic: !localOnly && !previewRequired && automatic, goalMode: true,
                                     goalLogGrant: plannedLog == approvedLog ? approvedLog : nil,
                                     readDuration: readDuration, sendDuration: sendDuration,
                                     reuseRead: reuseRead && (rememberedWarnings || rememberedRelation),
                                     reuseSend: !localOnly && !previewRequired && reuseSend,
                                     localOnly: localOnly, related: offerRelation && related && !rememberedRelation,
                                     guidedRepair: guidedRepair)
        if assistant.current.investigation?.active == true { onStart() }
        else { issue = assistant.issue ?? studioText("请先核对目标和 AI 服务，问题已保留。") }
    }
}
