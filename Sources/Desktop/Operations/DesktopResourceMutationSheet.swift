import AppKit
import SwiftUI

struct DesktopResourceMutationSheet: View {
    let request: ResourceMutationRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var preview: ResourceMutationPreview?
    @State private var review: ResourceYAMLReview?
    @State private var draft = ""
    @State private var yamlIssue: YAMLDiagnostic?
    @State private var problem: String?
    @State private var working = false
    @State private var requiresReload = false
    @State private var attempt = 0
    @State private var ingressDraft: IngressDraft?
    @State private var ingressForm = DesktopIngressMutationForm.State()
    @State private var ingressServices: [DesktopResourceRow] = []
    @State private var showsIngressYAML = false
    @State private var cadence: DesktopCronCadenceDraft?
    @State private var metadataForm = DesktopResourceMetadataForm.Draft()
    @State private var clusterDraft: ClusterResourceDraft?
    @State private var customDraftForCopy: String?
    @State private var recovery: DesktopYAMLDraftRecovery?
    @State private var choices = YAMLMergeChoices()
    @State private var resolving = false
    @State private var yamlSession = YAMLEditorSession()
    @State private var yamlCache = YAMLParseCache()
    @State private var fieldChanges: [YAMLMergeChange] = []
    @State private var touchesRemote = false
    @State private var overwriteApproved = false
    @State private var notice: String?
    @State private var confirmingDiscard = false
    @State private var riskInput = ""
    @State private var impact: ResourceOperationImpact?
    @State private var reviewedPolicy: ResourceOperationPolicy?

    private var policy: ResourceOperationPolicy { workbench.operationPolicy(for: target.connection) }
    private var deletionBlock: String? {
        action == .delete ? policy.deletionBlock(for: target.resource, impact: impact) : nil
    }
    private var needsConfirmation: Bool {
        policy.requiresConfirmation(for: target.resource, deleting: action == .delete,
                                    scalingToZero: ResourceOperationPolicy.scalesToZero(review?.patch))
    }
    private var riskApproved: Bool {
        reviewedPolicy == policy && (action != .delete || (impact != nil && deletionBlock == nil))
            && (!needsConfirmation || riskInput == target.resource.name)
    }

    private var target: MaintenanceTarget { request.target }
    private var action: ResourceMutation { request.action }
    private var editsMetadata: Bool { request.customResourceEditMode == .metadata }
    private var editsYAML: Bool { action == .editYAML && request.clusterEditMode == nil && !editsMetadata }
    private var hasYAMLChanges: Bool {
        guard editsYAML, let original = preview?.yaml else { return false }
        return resolving || !draft.utf8.elementsEqual(original.utf8)
    }
    // A merge may currently show only remote values. The original draft
    // and previous attempts are still only available in this sheet.
    private var protectsDraft: Bool { hasYAMLChanges || recovery != nil }
    private var needsApproval: Bool { touchesRemote && !overwriteApproved }
    private var readOnly: Bool { workbench.isReadOnly(target.connection) }
    private var current: Bool {
        workspace.isCurrent(request) && workbench.connection(for: target.connection.context) == target.connection
            && (!request.fromCrashLoop || workspace.canSubmitCrashLoop(request.id))
    }

    var body: some View {
        Group {
            if editsYAML {
                yamlSheet
            } else if request.clusterEditMode != nil {
                clusterSheet
            } else {
                standardSheet
            }
        }
        .interactiveDismissDisabled(working || protectsDraft || review != nil)
        .onChange(of: protectsDraft, initial: true) { _, active in
            guard workspace.dialogs.resourceMutation?.id == request.id else { return }
            workspace.dialogs.editorSession.protect(request.id, active: active)
        }
        .alert(studioText("放弃未保存的修改？"), isPresented: $confirmingDiscard) {
            Button(studioText("继续编辑"), role: .cancel) {}
            Button(studioText("放弃修改"), role: .destructive) { dismiss() }
        } message: {
            Text(verbatim: target.argument)
        }
        .onChange(of: review == nil) { riskInput = "" }
        .onChange(of: policy) {
            riskInput = ""
            requiresReload = true
            problem = studioText("操作保护已更改，请重新核对。")
        }
        .task(id: attempt) { await load() }
        .task(id: preview?.requestID) { await loadIngressServices() }
    }

    @ViewBuilder private var localCheck: some View {
        if workspace.shows(.aiAssistant) {
            if action == .delete {
                let advice = target.resource.kind == .persistentvolumeclaims
                    ? studioText("核对 PV 回收策略、挂载、备份及恢复条件。")
                    : studioText("核对控制器是否会重建资源，并确认依赖方和中断窗口。")
                DesktopLocalGuide(label: studioText("检查删除影响"), lines: [
                    target.argument, advice, impact == nil || impact?.unknown == true
                        ? studioText("依赖信息不完整，不能据此断定删除安全。")
                        : studioText("按下方已读取的影响逐项确认，另查集群外依赖。")
                ] + (impact?.messages ?? []))
            } else if requiresReload || resolving || needsApproval {
                let count = recovery?.engine.conflicts.count ?? 0
                DesktopLocalGuide(label: studioText("核对版本差异"), lines: [
                    resolving ? studioText("发现 \(count) 个冲突字段。逐项比较原值、本地与集群版本后选择。")
                        : studioText("保留草稿并核对最新版本，再确认是否覆盖远端改动。")
                ] + (recovery?.engine.conflicts.map(\.path) ?? []),
                    actionTitle: count > 0 && resolving && review == nil ? studioText("定位待核对项") : nil,
                    action: { if let first = recovery?.engine.conflicts.first { locateField(first) } })
            } else if action == .editIngress, let ingressDraft {
                DesktopIngressCheck(ingress: ingressDraft.configuration, draft: true)
            } else if let timing = preview?.cronTiming {
                let active = timing.activeJobUIDs.count
                DesktopLocalGuide(label: studioText("查看冲突运行"), lines: [
                    timing.expression + " · " + (timing.timeZoneName ?? "—"),
                    studioText("上次调度") + " · " + (timing.lastScheduled?.formatted() ?? "—"),
                    studioText("活跃运行 \(active) · 并发策略 \(timing.concurrencyPolicy)"),
                    action == .triggerCronJob ? studioText("手动任务可能与现有运行重叠。提交后先核对 Job 名称，不要重复创建。")
                        : action == .suspendCronJob ? studioText("暂停后已有运行仍会继续。")
                        : studioText("恢复或改期前核对截止时间和错过的周期，可能触发补跑。")
                ])
            } else if let clusterDraft, let preview, clusterDraft.mode != .labels {
                DesktopLocalGuide(label: studioText("预览变更影响"), lines: limitImpact(clusterDraft, preview))
            } else {
                DesktopLocalGuide(label: studioText("核对改动影响"), lines: [
                    studioText("预览变更字段，核对选择器、模板发布及标签使用方。差异预览不包含全部外部依赖。")
                ] + DesktopChangeChecklist.paths(fieldChanges.map(\.path)))
            }
        }
    }

    private func limitImpact(_ draft: ClusterResourceDraft, _ preview: ResourceMutationPreview) -> [String] {
        var lines = [studioText("按本次读取与当前草稿估算。另查工作负载需求和服务端校验结果。")]
        if draft.mode == .quota {
            lines += draft.fields.map { field in
                let used = preview.clusterQuotaUsage[field.id] ?? "—"
                let summary = field.label + " · " + studioText("已用 \(used) / 新上限 \(field.value)")
                if let current = Int(used), let limit = Int(field.value), current > limit {
                    return summary + " · " + studioText("低于当前用量")
                }
                return summary
            }
        } else if let hpa = preview.autoscaler {
            let current = hpa.current.map(String.init) ?? "—"
            let desired = hpa.desired.map(String.init) ?? "—"
            lines.append(studioText("当前副本 \(current) · 建议副本 \(desired)"))
            if let value = draft.fields.first(where: { $0.id == "maxReplicas" })?.value,
               let maximum = Int(value), let target = hpa.desired, target > maximum {
                lines.append(studioText("新上限低于当前建议副本，请核对指标和扩容需求。"))
            }
            lines += draft.fields.map { $0.label + " · " + $0.value + $0.unit }
        }
        return lines
    }

    private var yamlSheet: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(request.title, systemImage: action.icon).font(.headline)
                localCheck
                Text(verbatim: target.argument).font(.callout.monospaced())
                    .lineLimit(1).truncationMode(.middle).help(target.argument).textSelection(.enabled)
                Spacer()
                if let preview {
                    clusterScope(studioText("资源版本"), value: preview.identity.version)
                        .accessibilityIdentifier("resourceMutationVersion")
                }
            }
            HStack(spacing: 14) {
                clusterScope("Context", value: target.connection.context.name)
                clusterScope("Namespace", value: target.resource.namespace.isEmpty ? studioText("集群级") : target.resource.namespace)
                if current, let authentication = workbench.awsAuthentication(for: target.connection.context) {
                    clusterScope("AWS Profile", value: authentication.label)
                }
            }
            Divider()
            mutationContent
            Spacer(minLength: 0)
            Divider()
            footer.padding(.trailing, 14)
        }
        .padding(16)
        .modifier(YAMLSheetLayout())
    }

    private var standardSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(editsMetadata ? studioText("编辑标签与注解") :
                          action == .delete && target.resource.kind == .pods ? studioText("删除 Pod") : request.title,
                      systemImage: action.icon).font(.headline)
                Spacer()
                localCheck
            }
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace.isEmpty ? studioText("集群级") : target.resource.namespace)
            LabeledContent(studioText("资源"), value: target.argument)
            if current, let authentication = workbench.awsAuthentication(for: target.connection.context) {
                LabeledContent("AWS Profile", value: authentication.label)
            }
            if let preview {
                LabeledContent(studioText("资源版本"), value: preview.identity.version)
                    .accessibilityIdentifier("resourceMutationVersion")
            }
            Divider()
            mutationContent
            footer
        }
        .padding(20)
        .frame(minWidth: action.editsManifest ? 700 : 470,
               minHeight: action.editsManifest ? 540 : nil)
    }

    private var clusterSheet: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(request.title, systemImage: action.icon).font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    localCheck
                }
                Text(target.argument)
                    .font(.callout.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                    .help(target.argument).textSelection(.enabled)
                HStack(spacing: 14) {
                    clusterScope("Context", value: target.connection.context.name)
                    clusterScope(studioText("命名空间"), value: target.resource.namespace.isEmpty ? studioText("集群级") : target.resource.namespace)
                    if current, let authentication = workbench.awsAuthentication(for: target.connection.context) {
                        clusterScope("AWS Profile", value: authentication.label)
                    }
                    if let preview {
                        clusterScope(studioText("资源版本"), value: preview.identity.version)
                            .accessibilityIdentifier("resourceMutationVersion")
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        mutationContent
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .id("clusterMutationContent")
                }
                .id(review != nil)
                .onChange(of: problem) {
                    if problem != nil { proxy.scrollTo("clusterMutationContent", anchor: .top) }
                }
            }
            Divider()
            footer
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 540, height: 400)
        .foregroundStyle(palette.ink)
        .background(palette.surface)
    }

    private func clusterScope(_ title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Text(value).monospacedDigit().lineLimit(1).truncationMode(.middle)
        }
        .font(.caption)
        .help(title + " " + value)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var mutationContent: some View {
        if readOnly {
            Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary)
        } else if !current {
            Label(ResourceMutationFailure.changedScope.localizedDescription, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        if let notice, problem == nil, review == nil {
            Label(notice, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        }
        if let problem {
            Group {
                if editsYAML {
                    ViewThatFits(in: .vertical) {
                        Text(problem).fixedSize(horizontal: false, vertical: true)
                        ScrollView { Text(problem).frame(maxWidth: .infinity, alignment: .leading) }
                    }.frame(maxHeight: 56, alignment: .topLeading).font(.callout)
                } else { Text(problem) }
            }
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .accessibilityIdentifier("resourceMutationError")
                #if DESKTOP_GUI_REGRESSION
                .background { if request.clusterEditMode != nil || editsYAML { DesktopGUIRegression.probe(.mutationError, message: problem) } }
                #endif
        }
        if let preview {
            input(preview)
            if (!action.editsManifest || review != nil), needsConfirmation, deletionBlock == nil {
                DesktopRiskConfirmation(expected: target.resource.name, input: $riskInput)
                    .disabled(working || requiresReload || readOnly || !current)
            }
        } else if problem == nil, current, !readOnly {
            ProgressView(studioText("正在核对资源与权限…")).controlSize(.small)
        }
    }

    private var footer: some View {
        HStack {
            if editsYAML && (requiresReload || !current || readOnly) && hasYAMLChanges {
                Button(studioText("复制未保存的草稿")) { workbench.copy(resolving ? recovery?.local ?? draft : draft) }
            } else if let customDraftForCopy, !editsYAML, requiresReload || attempt > 0 {
                Button(studioText("复制未保存的草稿")) { workbench.copy(customDraftForCopy) }
            }
            if requiresReload {
                Button(studioText("重新读取并核对")) { attempt += 1 }
                    .disabled(working || readOnly || !current)
                    .accessibilityIdentifier("resourceMutationReload")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.yamlReload) }
                    #endif
            }
            if review != nil && !(editsYAML && requiresReload) {
                Button(studioText("继续编辑")) {
                    review = nil
                    if !requiresReload { problem = nil }
                }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                    #if DESKTOP_GUI_REGRESSION
                    .background { if request.clusterEditMode != nil || editsYAML { DesktopGUIRegression.probe(.mutationBack) } }
                    #endif
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button(studioText("取消")) {
                if protectsDraft { confirmingDiscard = true }
                else { dismiss() }
            }
                .keyboardShortcut(review == nil ? .cancelAction : nil)
                .disabled(working)
                #if DESKTOP_GUI_REGRESSION
                .background { if request.clusterEditMode != nil || editsYAML { DesktopGUIRegression.probe(.mutationCancel) } }
                #endif
            if let preview, let command = ResourceMutations.configurationDeletionTerminalCommand(request, preview: preview) {
                Button(studioText("复制删除命令")) { workbench.copy(command) }
                    .disabled(working || !riskApproved || requiresReload || !current || readOnly || problem != nil)
                    .accessibilityIdentifier("resourceMutationCopyDeletionCommand")
            }
            if action == .editIngress, review == nil, ingressDraft?.changed == true {
                Label(studioText("有待预览的草稿"), systemImage: "circle.dotted")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if action.editsManifest, review == nil {
                Button(studioText(action == .editIngress ? "预览变更" : "预览改动")) { prepareReview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(preview == nil || working || requiresReload || !current || readOnly ||
                              (action == .editIngress && (ingressDraft?.changed != true || ingressForm.input != nil)))
                    .disabled(resolving || (editsYAML && !hasYAMLChanges))
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityIdentifier("resourceMutationReview")
                    #if DESKTOP_GUI_REGRESSION
                    .background { if request.clusterEditMode != nil || editsYAML { DesktopGUIRegression.probe(.mutationReview) } }
                    #endif
            } else {
                Button(confirmLabel, role: action == .delete ? .destructive : nil) { confirm() }
                    .buttonStyle(.borderedProminent)
                    .disabled(preview == nil || working || !riskApproved || requiresReload || needsApproval || !current || readOnly ||
                              (action == .configureCronSchedule && scheduleChange == nil))
                    .accessibilityIdentifier("resourceMutationConfirm")
                    #if DESKTOP_GUI_REGRESSION
                    .background { if request.clusterEditMode != nil || editsYAML { DesktopGUIRegression.probe(.mutationConfirm) } }
                    .background { DesktopGUIRegression.probe(.namespaceApproval, message: riskApproved ? "ready" : "blocked") }
                    #endif
            }
        }
    }

    private var confirmLabel: String {
        switch action {
        case .editYAML: studioText("确认保存")
        case .editIngress: studioText("应用到集群")
        case .delete: studioText("确认删除")
        case .triggerCronJob: studioText("确认创建 Job")
        case .configureCronSchedule: studioText("保存周期")
        case .suspendCronJob: studioText("确认暂停")
        case .resumeCronJob: studioText("确认恢复")
        }
    }

    @ViewBuilder private func input(_ preview: ResourceMutationPreview) -> some View {
        switch action {
        case .editYAML, .editIngress:
            if let review {
                if action == .editIngress { ingressReview(review) }
                else if request.clusterEditMode != nil { clusterReview(review, preview: preview) }
                else { YAMLReviewView(review: review, changes: fieldChanges, touchesRemote: touchesRemote,
                                      overwriteApproved: $overwriteApproved)
                    .disabled(working || requiresReload) }
            } else if action == .editIngress, let loadedDraft = ingressDraft {
                let binding = Binding(get: { ingressDraft ?? loadedDraft }, set: { value in
                    if ingressDraft?.original == loadedDraft.original { ingressDraft = value }
                })
                DesktopIngressMutationForm(draft: binding, state: $ingressForm, services: ingressServices,
                                            editable: !working && !requiresReload && !readOnly && current)
            } else if let form = clusterDraft {
                clusterForm(Binding(get: { clusterDraft ?? form }, set: { clusterDraft = $0 }))
                    .disabled(working || requiresReload || readOnly || !current)
            } else if editsMetadata {
                DesktopResourceMetadataForm(draft: $metadataForm)
                    .disabled(working || requiresReload || readOnly || !current)
            } else if action == .editYAML {
                if let recovery {
                    Label(studioText("资源版本 \(recovery.previousVersion) → \(preview.identity.version)"), systemImage: "arrow.triangle.merge")
                        .font(.callout).foregroundStyle(.secondary)
                    HSplitView {
                        YAMLRecoveryPane(recovery: recovery, choices: $choices, resolved: !resolving,
                                         locked: working || requiresReload || !current || readOnly, locate: locateField) {
                            applyChoices(recovery)
                        }
                        .id(preview.identity.version)
                        .frame(minWidth: 255, idealWidth: 360)
                        .padding(.trailing, 5)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(resolving ? studioText("合并预览（冲突项暂用集群值）") : studioText("合并结果")).font(.headline)
                            yamlEditor(preview)
                        }
                        .frame(minWidth: 264, maxWidth: .infinity)
                        .padding(.leading, 5)
                    }
                } else {
                    Text(studioText("可编辑资源字段、标签和注解。资源身份与状态字段受保护。"))
                        .font(.caption).foregroundStyle(.secondary)
                    yamlEditor(preview)
                }
            }
        case .delete:
            Text(studioText("由集群按普通删除流程处理此资源及其依赖对象。"))
                .foregroundStyle(.secondary)
            if let impact { DesktopImpactPreview(impact: impact) }
            if ResourceMutations.configurationDeletionTerminalCommand(request, preview: preview) != nil {
                DesktopTerminalRiskWarning()
            }
            if let deletionBlock {
                Text(deletionBlock).foregroundStyle(.red)
                Button(studioText("重新读取并核对")) { attempt += 1 }.disabled(working || !current || readOnly)
            }
            if let controller = preview.podController {
                LabeledContent(studioText("上级控制器"), value: controller)
                Text(studioText("控制器可能创建替代 Pod。"))
                    .foregroundStyle(.secondary)
            }
        case .triggerCronJob:
            if let jobName = preview.jobName {
                LabeledContent(studioText("将创建 Job"), value: jobName)
                    .accessibilityIdentifier("resourceMutationJob")
            }
            Text(studioText("使用已核对的 Job 模板创建一次性任务，CronJob 的调度配置会保留。"))
                .foregroundStyle(.secondary)
            Text(studioText("创建后自动归档关联 Pod 的日志到当前 Mac。"))
                .foregroundStyle(.secondary)
        case .configureCronSchedule:
            if let timing = preview.cronTiming, let loadedCadence = cadence {
                DesktopCronCadenceForm(timing: timing, draft: Binding(get: { cadence ?? loadedCadence }, set: { cadence = $0 }))
                    .disabled(working || requiresReload || !current || readOnly)
            }
        case .suspendCronJob, .resumeCronJob:
            if let schedule = preview.schedule { LabeledContent(studioText("调度表达式"), value: schedule) }
            let suspending = action == .suspendCronJob
            Text(studioText(suspending ? "暂停期间停止自动创建新 Job，已创建的 Job 保持原有执行流程。"
                          : "恢复后，集群可能立即补跑符合条件的错过任务。"))
                .foregroundStyle(.secondary)
        }
    }

    private func yamlEditor(_ preview: ResourceMutationPreview) -> some View {
        YAMLCodeEditor(text: Binding(get: { draft }, set: { source in
            draft = source
            notice = nil
            yamlIssue = nil
        }), editable: !working && !requiresReload && !readOnly && current && !resolving,
        label: studioText("资源 YAML"), submittedIssue: yamlIssue, baseline: preview.yaml, session: yamlSession) { source in
            try await ResourceMutations.validateYAML(source, preview: preview, cache: yamlCache)
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("resourceMutationYAML")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.yamlText, message: draft) }
        #endif
        .frame(minHeight: 205, maxHeight: .infinity)
    }

    private func locateField(_ change: YAMLMergeChange) {
        let source = draft
        Task {
            guard let parsed = try? await yamlCache.parse(source), draft.utf8.elementsEqual(source.utf8),
                  let position = parsed.position(forChangeID: change.id) else { return }
            yamlSession.reveal(position)
        }
    }

    private func applyChoices(_ recovery: DesktopYAMLDraftRecovery) {
        guard resolving, !working, !requiresReload else { return }
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                let merged = try await recovery.resolve(choices)
                try validate()
                draft = merged
                resolving = false
                notice = merged.utf8.elementsEqual(recovery.latest.utf8) ? studioText("与集群最新版本一致，无需保存。") : nil
            } catch { showFailure(error, record: false) }
        }
    }

    private var scheduleChange: String? {
        guard let expression = cadence?.expression, let timing = preview?.cronTiming,
              expression != timing.expression, DesktopCronJobTiming.isValidExpression(expression) else { return nil }
        return expression
    }

    @ViewBuilder private func ingressReview(_ review: ResourceYAMLReview) -> some View {
        if !review.ingressChanges.isEmpty {
            Picker(studioText("预览变更"), selection: $showsIngressYAML) {
                Text(studioText("变更摘要")).tag(false)
                Text("YAML").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented)
        }
        if showsIngressYAML || review.ingressChanges.isEmpty {
            manifestReview(review)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(review.ingressChanges) { change in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(change.title).font(.headline)
                            ForEach(change.removed.indices, id: \.self) { index in
                                ingressChangeLine(change.removed[index], added: false)
                            }
                            ForEach(change.added.indices, id: \.self) { index in
                                ingressChangeLine(change.added[index], added: true)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkbenchPalette(scheme: scheme).well, in: .rect(cornerRadius: 8))
                    }
                }
            }
            .frame(minHeight: 275)
            .accessibilityIdentifier("ingressMutationChangeSummary")
        }
    }

    private func ingressChangeLine(_ value: String, added: Bool) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let color = added ? palette.positive : palette.critical
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: added ? "plus" : "minus")
                .accessibilityLabel(added ? studioText("新值") : studioText("原值"))
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout.monospaced())
        .foregroundStyle(color)
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.10), in: .rect(cornerRadius: 5))
    }

    private func manifestReview(_ review: ResourceYAMLReview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if review.customResourcePreflightPassed {
                Label(studioText("服务端校验通过"), systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(WorkbenchPalette(scheme: scheme).positive)
            }
            Text(studioText("改动字段")).font(.headline)
            Text(review.fields.joined(separator: " · ")).font(.caption.monospaced()).textSelection(.enabled)
            HStack(spacing: 12) {
                manifest(studioText("原始 YAML"), text: review.before)
                manifest(studioText("修改后 YAML"), text: review.after)
            }
        }
    }

    private func clusterForm(_ draft: Binding<ClusterResourceDraft>) -> some View {
        let value = draft.wrappedValue
        let palette = WorkbenchPalette(scheme: scheme)
        return VStack(alignment: .leading, spacing: 8) {
            if value.mode == .labels {
                Text(studioText("标签 · 每行一个 key=value")).font(.caption.weight(.semibold))
                TextEditor(text: draft.labelText)
                    .font(.callout.monospaced())
                    .frame(height: 108)
                    .accessibilityLabel(studioText("标签 · 每行一个 key=value"))
                    .accessibilityIdentifier("desktopClusterLabelInput")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.mutationField("labels")) }
                    #endif
                    .clipShape(.rect(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(palette.border).allowsHitTesting(false) }
                if !value.reservedLabels.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(studioText("系统标签"), systemImage: "lock").font(.caption.weight(.semibold))
                        Text(value.reservedLabels.sorted(by: { $0.key < $1.key }).map { $0.key + "=" + $0.value }
                            .joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(palette.well, in: .rect(cornerRadius: 5))
                }
            } else {
                if value.mode == .autoscaler {
                    Text(studioText("留空使用默认最少副本或默认缩容窗口。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(draft.fields) { $field in
                        GridRow {
                            Text(field.label)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 200, alignment: .leading)
                            HStack(spacing: 5) {
                                let usesDefault = field.id == "minReplicas" || field.id == "stabilizationWindowSeconds"
                                TextField(field.label, text: $field.value,
                                          prompt: Text(usesDefault ? studioText("控制器默认") : ""))
                                    .font(.callout.monospacedDigit())
                                    .accessibilityIdentifier("desktopClusterEdit-" + field.id)
                                    #if DESKTOP_GUI_REGRESSION
                                    .background { DesktopGUIRegression.probe(.mutationField(field.id)) }
                                    #endif
                                if !field.unit.isEmpty {
                                    Text(field.unit).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func clusterReview(_ review: ResourceYAMLReview, preview: ResourceMutationPreview) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        return VStack(alignment: .leading, spacing: 10) {
            if review.serverPreflightPassed {
                Label(studioText("服务端校验通过"), systemImage: "checkmark.circle")
                    .font(.callout.weight(.semibold)).foregroundStyle(palette.positive)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.mutationDifferences, differences: review.clusterDifferences) }
                    #endif
            }
            if review.clusterDifferences.contains(where: { diff in
                guard let usage = preview.clusterQuotaUsage[diff.id].flatMap(DesktopCompute.quantity),
                      let limit = diff.after.flatMap(DesktopCompute.quantity) else { return false }
                return limit < usage
            }) {
                Label(studioText("新配额低于部分资源的当前用量。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.quotaWarning) }
                    #endif
            }
            VStack(spacing: 0) {
                clusterDiffRow(
                    field: Text(studioText("改动字段")), before: Text(studioText("原值")), after: Text(studioText("新值"))
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.muted)
                .background(palette.well)
                ForEach(review.clusterDifferences) { diff in
                    Divider()
                    clusterDiffRow(
                        field: Text(diff.label ?? diff.id),
                        before: Text(diff.before.map { $0 + diff.unit } ?? "—").font(.callout.monospaced())
                            .foregroundColor(palette.muted),
                        after: Text(diff.after.map { $0 + diff.unit } ?? "—").font(.callout.monospaced())
                            .foregroundColor(diff.after == nil ? palette.muted : palette.positive)
                    )
                    .font(.callout)
                }
            }
            .textSelection(.enabled)
            .clipShape(.rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border).allowsHitTesting(false) }
        }
        .accessibilityIdentifier("desktopClusterEditPreview")
    }

    private func clusterDiffRow(field: Text, before: Text, after: Text) -> some View {
        HStack(alignment: .top, spacing: 12) {
            field.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            before.fixedSize(horizontal: false, vertical: true).frame(width: 124, alignment: .leading)
            after.fixedSize(horizontal: false, vertical: true).frame(width: 124, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func manifest(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.bold())
            YAMLCodeView(text: text)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, minHeight: 255)
    }

    private func validate() throws {
        guard !readOnly else { throw ConfigurationFailure.readOnly }
        guard current, reviewedPolicy == policy else { throw ResourceMutationFailure.changedScope }
    }

    private func load() async {
        riskInput = ""
        reviewedPolicy = policy
        impact = nil
        let previous = editsYAML ? preview : nil
        if previous == nil { preview = nil }
        // A first read is cancellable. Lock an existing draft only while a
        // replacement baseline is being read and compared with its contents.
        if previous != nil { working = true }
        defer { if previous != nil { working = false } }
        let reviewedJSON = review?.editedJSON
        review = nil
        problem = nil
        notice = nil
        yamlIssue = nil
        requiresReload = false
        ingressDraft = nil
        clusterDraft = nil
        ingressServices = []
        showsIngressYAML = false
        do {
            try validate()
            let result = try await ResourceMutations.prepare(request)
            try validate()
            if action == .delete { impact = try await ResourceOperationImpact.analyze(target, scope: workspace.crossNamespaceScope) }
            try Task.checkCancellation()
            try validate()
            if let previous, protectsDraft {
                let comparison = try await DesktopYAMLDraftRecovery.reconcile(previous: previous, local: draft,
                    updated: result, prior: recovery, reviewedJSON: reviewedJSON)
                try Task.checkCancellation()
                try validate()
                if let comparison {
                    recovery = comparison
                    choices = YAMLMergeChoices()
                    resolving = !comparison.engine.conflicts.isEmpty
                    draft = comparison.proposed
                    if !resolving && draft.utf8.elementsEqual(comparison.latest.utf8) {
                        notice = studioText("与集群最新版本一致，无需保存。")
                    }
                }
                preview = result
                return
            }
            if action == .editIngress, let original = result.original {
                let ingress = try IngressDraft(original: original)
                ingressForm = .init(focus: request.ingressFocus, configuration: ingress.configuration)
                ingressDraft = ingress
            }
            if let timing = result.cronTiming, action == .configureCronSchedule, cadence == nil {
                cadence = .init(expression: timing.expression)
            }
            if let mode = request.clusterEditMode {
                clusterDraft = try ResourceMutations.clusterDraft(mode, preview: result)
            } else if editsMetadata {
                metadataForm = .init(try ResourceMutations.editableMetadata(in: result))
            }
            if let session = workspace.crashLoop, session.matches(request.id), previous == nil,
               let prepared = try await session.draft(result) {
                try Task.checkCancellation()
                try validate()
                draft = prepared
                notice = studioText("已按选择补入一条引用。请核对容器、来源及差异后再提交。")
            } else {
                draft = result.yaml ?? ""
            }
            preview = result
        } catch is CancellationError {
            return
        } catch ResourceMutationFailure.noChanges where action.scheduleSuspended != nil {
            do {
                let row = try await DesktopResourceReader.row(target.resource, in: target.connection)
                try Task.checkCancellation()
                try validate()
                guard row.cronSuspended == action.scheduleSuspended else { throw ResourceMutationFailure.conflict }
                workspace.applyVerifiedCronSchedule(row, in: target.connection)
                workspace.maintenance.workloadChanged.send(target)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                showFailure(error, record: true)
            }
        } catch {
            showFailure(error, record: true)
        }
    }

    private func loadIngressServices() async {
        guard action == .editIngress, preview != nil, current, !readOnly,
              workspace.showsResource(.services) else { return }
        let namespace = DesktopNamespace.named(target.resource.namespace)
        let result = try? await workspace.sharedResources(.services, in: target.connection,
                                                          namespace: namespace, revision: workspace.revision)
        guard !Task.isCancelled, current, !readOnly else { return }
        ingressServices = (result?.value ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func prepareReview() {
        guard let preview, !working, !resolving, !requiresReload else { return }
        guard action != .editIngress || (ingressDraft?.changed == true && ingressForm.input == nil) else { return }
        let source = draft
        let ingress = ingressDraft
        let metadata = metadataForm
        let cluster = clusterDraft
        working = true
        problem = nil
        overwriteApproved = false
        yamlIssue = nil
        Task {
            defer { working = false }
            do {
                try validate()
                var prepared: ResourceYAMLReview
                if let ingress { prepared = try await ResourceMutations.review(ingress, preview: preview) }
                else if let cluster { prepared = try ResourceMutations.review(cluster, preview: preview) }
                else if editsMetadata { prepared = try await ResourceMutations.review(metadata.value(), preview: preview) }
                else { prepared = try await ResourceMutations.review(source, preview: preview, cache: yamlCache) }
                if let before = preview.original, let after = prepared.editedJSON {
                    let previous = recovery
                    let result = try await Task.detached(priority: .userInitiated) {
                        let changes = try YAMLMergeEngine.differences(from: before, to: after)
                        return (changes, previous?.touchesRemote(changes) == true)
                    }.value
                    fieldChanges = result.0
                    touchesRemote = result.1
                }
                if request.needsServerPreflight {
                    if request.customResourceEditMode != nil { customDraftForCopy = editsMetadata ? prepared.after : source }
                    prepared = try await ResourceMutations.validateOnServer(prepared, request: request,
                                                                             preview: preview, validate: validate)
                }
                try validate()
                guard draft.utf8.elementsEqual(source.utf8), ingress?.document == ingressDraft?.document,
                      cluster == clusterDraft, !editsMetadata || metadata == metadataForm else { return }
                showsIngressYAML = false
                review = prepared
            } catch let diagnostic as YAMLDiagnostic {
                if editsMetadata { showFailure(diagnostic, record: false) }
                else if draft.utf8.elementsEqual(source.utf8) { yamlIssue = diagnostic }
            } catch {
                if request.needsServerPreflight,
                   let failure = error as? ResourceMutationFailure, failure == .conflict || failure == .targetChanged {
                    requiresReload = true
                }
                showFailure(error, record: false)
            }
        }
    }

    private func confirm() {
        guard let preview, !working, !requiresReload, !resolving else { return }
        guard riskApproved, !needsApproval, !action.editsManifest || review != nil else { return }
        let expression = scheduleChange
        guard action != .configureCronSchedule || expression != nil else { return }
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                if request.fromCrashLoop {
                    try validate()
                    guard let session = workspace.crashLoop else { throw ResourceMutationFailure.changedScope }
                    try await session.revalidate(request.id)
                    try validate()
                }
                let detail = try await ResourceMutations.execute(request, preview: preview, review: review, scheduleExpression: expression,
                    onVerifiedSchedule: { row in
                        if current { workspace.applyVerifiedCronSchedule(row, in: target.connection) }
                    }, onCreatedJob: { job, source in
                        workbench.batchLogArchive.registerManualJob(job, cron: source.resource, connection: source.connection)
                    }, validate: validate)
                workspace.crashLoop?.submitted(id: request.id, action: request.title, manifest: review?.editedJSON, uncertain: false)
                workspace.maintenance.record(request.title, target: target, detail: detail,
                                             outcome: action == .delete ? .submitted : .succeeded)
                workspace.maintenance.workloadChanged.send(target)
                if !action.changesCronSchedule, request.clusterEditMode == nil, request.customResourceEditMode == nil { workspace.showSessions(.activity) }
                dismiss()
            } catch {
                if (error as? ResourceMutationFailure) == .manifestUnverified {
                    workspace.crashLoop?.submitted(id: request.id, action: request.title, manifest: review?.editedJSON, uncertain: true)
                }
                if action.changesCronSchedule {
                    if case ResourceMutationFailure.scheduleUnverified = error { workspace.cronScheduleChangeUnverified(target) }
                    else { workspace.resourceDidChange(target) }
                }
                if request.clusterEditMode != nil { workspace.resourceDidChange(target) }
                showFailure(error, record: true)
            }
        }
    }

    private func showFailure(_ error: any Error, record: Bool) {
        problem = error.localizedDescription
        if action.changesCronSchedule,
           (error as? ResourceMutationFailure) == .schedulePermissionDenied || (error as? DesktopReadError)?.accessDenial == .forbidden {
            workspace.denyCronScheduleChange(target)
        }
        if record {
            let failure = error as? ResourceMutationFailure
            // An explicit server rejection can be corrected on the original
            // baseline. Any ambiguous outcome must be verified before retry.
            if editsYAML, review != nil, error is DesktopReadError {
                review = nil
            } else {
                requiresReload = true
            }
            if failure == .manifestUnverified { workspace.resourceDidChange(target) }
            let outcome = BatchAction.failureOutcome(error)
            workspace.maintenance.record(request.title, target: target, detail: error.localizedDescription.split(separator: "\n", maxSplits: 1).first.map(String.init)
                                             ?? studioText("提交失败。"), outcome: outcome)
        }
    }
}

private struct DesktopResourceMetadataForm: View {
    struct Draft: Equatable {
        struct Field: Identifiable, Equatable {
            let id = UUID()
            var key = ""
            var value = ""
        }

        var labels: [Field] = []
        var annotations: [Field] = []

        init() {}

        init(_ value: ResourceMetadataDraft) {
            labels = value.labels.sorted(by: { $0.key < $1.key }).map { .init(key: $0.key, value: $0.value) }
            annotations = value.annotations.sorted(by: { $0.key < $1.key }).map { .init(key: $0.key, value: $0.value) }
        }

        func value() throws -> ResourceMetadataDraft {
            try .init(labels: dictionary(labels), annotations: dictionary(annotations))
        }

        private func dictionary(_ fields: [Field]) throws -> [String: String] {
            var result: [String: String] = [:]
            for field in fields where !field.key.isEmpty || !field.value.isEmpty {
                guard !field.key.isEmpty, result[field.key] == nil else { throw ResourceMutationFailure.invalidMetadataKeys }
                result[field.key] = field.value
            }
            return result
        }
    }

    @Binding var draft: Draft

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                fields(studioText("标签"), rows: $draft.labels, add: studioText("添加标签"))
                fields(studioText("注解"), rows: $draft.annotations, add: studioText("添加注解"))
            }
            .padding(2)
        }
        .frame(minHeight: 280)
        .accessibilityIdentifier("customResourceMetadataEditor")
    }

    private func fields(_ title: String, rows: Binding<[Draft.Field]>, add: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            ForEach(rows) { $row in
                HStack(spacing: 8) {
                    TextField(studioText("键"), text: $row.key)
                        .font(.callout.monospaced())
                    TextField(studioText("值"), text: $row.value)
                    Button {
                        rows.wrappedValue.removeAll { $0.id == row.id }
                    } label: {
                        Label(studioText("移除键值"), systemImage: "minus.circle")
                            .labelStyle(.iconOnly)
                    }
                    .help(studioText("移除键值"))
                }
            }
            Button {
                rows.wrappedValue.append(.init())
            } label: {
                Label(add, systemImage: "plus")
            }
        }
    }
}

private struct DesktopCronCadenceDraft {
    enum Frequency: CaseIterable {
        case minutes, hourly, daily, weekly, custom

        var title: String {
            switch self {
            case .minutes: studioText("按分钟")
            case .hourly: studioText("每小时")
            case .daily: studioText("每天")
            case .weekly: studioText("每周")
            case .custom: studioText("自定义 Cron")
            }
        }
    }

    static let intervals = [1, 5, 10, 15, 20, 30]
    var frequency: Frequency = .custom
    var interval = 15
    var minute = 0
    var hour = 9
    var weekday = 1
    var customExpression: String

    init(expression: String) {
        customExpression = expression
        let fields = expression.split(separator: " ")
        guard fields.count == 5, fields[2...3] == ["*", "*"] else { return }
        if fields[1...4].allSatisfy({ $0 == "*" }) {
            let step = fields[0] == "*" ? 1 : fields[0].hasPrefix("*/") ? Int(fields[0].dropFirst(2)) : nil
            if let step, Self.intervals.contains(step) {
                frequency = .minutes
                interval = step
            }
        }
        if let minute = Int(fields[0]), (0...59).contains(minute) {
            self.minute = minute
            if fields[1] == "*", fields[4] == "*" {
                frequency = .hourly
            } else if let hour = Int(fields[1]), (0...23).contains(hour) {
                self.hour = hour
                if fields[4] == "*" { frequency = .daily }
                else if let day = Int(fields[4]), (0...6).contains(day) {
                    weekday = day
                    frequency = .weekly
                }
            }
        }
        if self.expression != expression { frequency = .custom }
    }

    var expression: String {
        switch frequency {
        case .minutes: (interval == 1 ? "*" : "*/\(interval)") + " * * * *"
        case .hourly: "\(minute) * * * *"
        case .daily: "\(minute) \(hour) * * *"
        case .weekly: "\(minute) \(hour) * * \(weekday)"
        case .custom: DesktopCronJobTiming.normalizedExpression(customExpression)
        }
    }
}

private struct DesktopCronCadenceForm: View {
    let timing: DesktopCronJobTiming
    @Binding var draft: DesktopCronCadenceDraft
    @Environment(\.locale) private var locale

    var body: some View {
        let expression = draft.expression
        let valid = DesktopCronJobTiming.isValidExpression(expression)
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent(studioText("当前表达式"), value: timing.expression.isEmpty ? "—" : timing.expression)
                .monospacedDigit()
            LabeledContent(studioText("调度时区"), value: timing.timeZoneName ?? studioText("控制器本地时区"))
            Picker(studioText("调用频率"), selection: $draft.frequency) {
                ForEach(DesktopCronCadenceDraft.Frequency.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("desktopCronCadenceFrequency")
            frequencyFields
            if valid {
                if draft.frequency != .custom {
                    LabeledContent(studioText("调度表达式"), value: expression).monospaced()
                }
                upcoming(timing.replacingExpression(expression, suspended: false))
            } else {
                Label(ResourceMutationFailure.invalidCronExpression.localizedDescription, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var frequencyFields: some View {
        switch draft.frequency {
        case .minutes:
            Picker(studioText("间隔"), selection: $draft.interval) {
                ForEach(DesktopCronCadenceDraft.intervals, id: \.self) { value in
                    Text(studioText("每 \(value.formatted()) 分钟")).tag(value)
                }
            }
        case .hourly, .daily, .weekly:
            if draft.frequency == .weekly {
                let days = locale.calendar.weekdaySymbols
                Picker(studioText("星期"), selection: $draft.weekday) {
                    ForEach(days.indices, id: \.self) { day in Text(days[day]).tag(day) }
                }
            }
            HStack(spacing: 16) {
                if draft.frequency != .hourly { numberPicker("小时", selection: $draft.hour, range: 0..<24) }
                numberPicker("分钟", selection: $draft.minute, range: 0..<60)
            }
        case .custom:
            TextField(studioText("调度表达式"), text: $draft.customExpression, prompt: Text("*/15 * * * *"))
                .font(.body.monospaced())
                .accessibilityIdentifier("desktopCronCadenceExpression")
            Text(studioText("分钟 · 小时 · 日 · 月 · 星期"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func numberPicker(_ title: StudioMessage, selection: Binding<Int>, range: Range<Int>) -> some View {
        Picker(studioText(title), selection: selection) {
            ForEach(range, id: \.self) { value in Text(String(format: "%02d", value)).tag(value) }
        }
    }

    private func upcoming(_ draftTiming: DesktopCronJobTiming) -> some View {
        TimelineView(.periodic(from: .now, by: draftTiming.refreshInterval)) { context in
            let dates = draftTiming.upcoming(after: context.date, limit: 3)
            let time = DesktopBatchDisplayTime(timeZone: draftTiming.timeZone ?? .gmt, locale: locale)
            VStack(alignment: .leading, spacing: 5) {
                Label(studioText("预计调度时间"), systemImage: "clock").font(.callout.weight(.medium))
                if dates.isEmpty {
                    Text(draftTiming.prediction(after: context.date).unavailableTitle)
                } else {
                    ForEach(dates, id: \.self) { date in Text(time.full(date)).monospacedDigit() }
                }
                if timing.suspended { Text(studioText("调度已暂停，恢复后才会自动运行。")) }
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 7))
            .accessibilityIdentifier("desktopCronCadencePreview")
        }
    }
}

/// A fixed, locally constructed edit. Never render arbitrary YAML, server
/// diagnostics, log lines or values from the rest of the Pod template.
struct DesktopGoalRepairSheet: View {
    let panel: AIGoalRepairPanel
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var assistant: DesktopAIAssistant
    @Environment(\.dismiss) private var dismiss
    @State private var acknowledged = false
    @State private var riskInput = ""
    @FocusState private var backFocused: Bool

    private var current: Bool { panel.current(workspace, workbench) }
    private var canSubmit: Bool {
        current && !panel.submitting && acknowledged && panel.plan?.request.target.resource.name == riskInput
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(panel.signal.kind.title, systemImage: "exclamationmark.shield").font(.headline)
            if let issue = panel.issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !current && !panel.submitting {
                Text(studioText("目标、证据或操作状态已变化，请重新核对。")).foregroundStyle(.orange)
            } else if let plan = panel.plan {
                let comparison = plan.comparison
                Text(verbatim: plan.request.target.title).font(.body.bold()).textSelection(.enabled)
                Text(verbatim: "UID \(plan.preview.identity.uid) · resourceVersion \(plan.preview.identity.version)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text(comparison.summary)
                Divider()
                if panel.signal.kind == .reference {
                    Text(studioText("上次退出日志报告的缺失变量与当前修订移除的必需引用一致。"))
                } else {
                    Text(studioText("已核对故障实例和相邻修订。此变更将触发重新发布，期间可用容量可能下降。"))
                }
                Text(verbatim: "\(panel.signal.exit.container) · \(plan.change)")
                    .font(.body.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(panel.signal.kind.risk)
                Label(studioText("服务端预检通过") + " · " + plan.checkedAt.formatted(), systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary)
                Toggle(panel.signal.kind.acknowledgement, isOn: $acknowledged)
                    .disabled(panel.submitting)
                DesktopRiskConfirmation(expected: plan.request.target.resource.name, input: $riskInput)
                    .disabled(panel.submitting)
            } else {
                ProgressView(studioText("正在核对资源与权限…")).controlSize(.small)
            }
            Text(studioText("如由 GitOps 管理，请优先在配置源修复，再返回验证恢复。"))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if panel.submitting { ProgressView().controlSize(.small) }
                if panel.plan != nil && current {
                    Button(studioText("拒绝变更")) { panel.reject(in: workspace); dismiss() }
                        .disabled(panel.submitting)
                }
                Spacer()
                Button(studioText("返回")) { panel.cancel(); dismiss() }
                    .disabled(panel.submitting).keyboardShortcut(.cancelAction).focused($backFocused)
                if panel.plan != nil && current {
                    Button(studioText("确认本次变更"), role: .destructive) {
                        Task {
                            guard canSubmit else { return }
                            await panel.submit(in: workspace, workbench: workbench, acknowledged: acknowledged, name: riskInput)
                            dismiss()
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("goalRepair.confirm")
                }
            }
        }
        .padding(20).frame(width: 530)
        .interactiveDismissDisabled(panel.submitting)
        .task { backFocused = true; await panel.prepare(in: workspace, workbench: workbench) }
        .onChange(of: current) {
            if !current { riskInput = ""; acknowledged = false; panel.cancel() }
        }
        .onDisappear { panel.cancel() }
    }
}
