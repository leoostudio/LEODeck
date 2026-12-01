import AppKit
import SwiftUI

struct DesktopResourceMutationSheet: View {
    let request: ResourceMutationRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var preview: ResourceMutationPreview?
    @State private var review: ResourceYAMLReview?
    @State private var draft = ""
    @State private var yamlIssue: YAMLDiagnostic?
    @State private var problem: String?
    @State private var working = false
    @State private var requiresReload = false
    @State private var attempt = 0

    private var target: MaintenanceTarget { request.target }
    private var action: ResourceMutation { request.action }
    private var readOnly: Bool { workbench.isReadOnly(target.connection.context.name) }
    private var current: Bool {
        workspace.isCurrent(request)
            && workbench.tools.kubectl == target.connection.executable
            && workbench.tools.environment(preferences: workbench.preferences) == target.connection.environment
            && workbench.contexts.contains(target.connection.context)
            && workbench.config.authenticationProfile(for: target.connection.context) == target.connection.pinnedProfile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(action.title, systemImage: action.icon).font(.headline)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace.isEmpty ? studioText("集群级") : target.resource.namespace)
            LabeledContent(studioText("资源"), value: target.argument)
            if let profile = target.connection.pinnedProfile ?? target.connection.profile {
                LabeledContent("AWS Profile", value: profile)
            }
            if let preview {
                LabeledContent(studioText("资源版本"), value: preview.identity.version)
                    .accessibilityIdentifier("resourceMutationVersion")
            }
            Divider()
            if readOnly {
                Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary)
            } else if !current {
                Label(ResourceMutationFailure.changedScope.localizedDescription, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let problem {
                Text(problem)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("resourceMutationError")
            }
            if let preview {
                input(preview)
            } else if problem == nil, current, !readOnly {
                ProgressView(studioText("正在核对资源与权限…")).controlSize(.small)
            }
            HStack {
                if requiresReload {
                    Button(studioText("重新读取并核对")) { attempt += 1 }
                        .disabled(working || readOnly || !current)
                        .accessibilityIdentifier("resourceMutationReload")
                } else if review != nil {
                    Button(studioText("继续编辑")) { review = nil; problem = nil }
                        .disabled(working)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(working)
                if action == .editYAML, review == nil {
                    Button(studioText("预览改动")) { prepareReview() }
                        .buttonStyle(.borderedProminent)
                        .disabled(preview == nil || working || requiresReload || !current || readOnly)
                        .accessibilityIdentifier("resourceMutationReview")
                } else {
                    Button(confirmLabel, role: action == .delete ? .destructive : nil) { confirm() }
                        .buttonStyle(.borderedProminent)
                        .disabled(preview == nil || working || requiresReload || !current || readOnly)
                        .accessibilityIdentifier("resourceMutationConfirm")
                }
            }
        }
        .padding(20)
        .frame(minWidth: action == .editYAML ? 700 : 470,
               minHeight: action == .editYAML ? 540 : nil)
        .interactiveDismissDisabled(working)
        .task(id: attempt) { await load() }
    }

    private var confirmLabel: String {
        switch action {
        case .editYAML: studioText("确认保存")
        case .delete: studioText("确认删除")
        case .triggerCronJob: studioText("确认创建 Job")
        case .suspendCronJob: studioText("确认暂停")
        case .resumeCronJob: studioText("确认恢复")
        }
    }

    @ViewBuilder private func input(_ preview: ResourceMutationPreview) -> some View {
        switch action {
        case .editYAML:
            if let review {
                Text(studioText("改动字段")).font(.headline)
                Text(review.fields.joined(separator: " · ")).font(.caption.monospaced()).textSelection(.enabled)
                HStack(spacing: 12) {
                    manifest(studioText("原始 YAML"), text: review.before)
                    manifest(studioText("修改后 YAML"), text: review.after)
                }
            } else {
                Text(studioText("可编辑资源字段、标签和注解。资源身份与状态字段受保护。"))
                    .font(.caption).foregroundStyle(.secondary)
                YAMLCodeEditor(text: Binding(get: { draft }, set: { source in
                    draft = source
                    yamlIssue = nil
                }), editable: !working && !requiresReload && !readOnly && current,
                label: studioText("资源 YAML"), submittedIssue: yamlIssue) { source in
                    try await ResourceMutations.validateYAML(source, preview: preview)
                }
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("resourceMutationYAML")
                    .frame(minHeight: 270)
            }
        case .delete:
            Text(studioText("由集群按普通删除流程处理此资源及其依赖对象。"))
                .foregroundStyle(.secondary)
        case .triggerCronJob:
            if let jobName = preview.jobName {
                LabeledContent(studioText("将创建 Job"), value: jobName)
                    .accessibilityIdentifier("resourceMutationJob")
            }
            Text(studioText("使用已核对的 Job 模板创建一次性任务，CronJob 的调度配置会保留。"))
                .foregroundStyle(.secondary)
        case .suspendCronJob, .resumeCronJob:
            if let schedule = preview.schedule { LabeledContent(studioText("调度表达式"), value: schedule) }
            let suspending = action == .suspendCronJob
            Text(studioText(suspending ? "暂停后停止后续调度，已启动的 Job 继续运行。"
                          : "恢复后，集群可能立即补跑符合条件的错过任务。"))
                .foregroundStyle(.secondary)
        }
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
        guard current else { throw ResourceMutationFailure.changedScope }
    }

    private func load() async {
        preview = nil
        review = nil
        problem = nil
        yamlIssue = nil
        requiresReload = false
        do {
            try validate()
            let result = try await ResourceMutations.prepare(request)
            try Task.checkCancellation()
            try validate()
            preview = result
            draft = result.yaml ?? ""
        } catch is CancellationError {
            return
        } catch {
            showFailure(error, record: true)
        }
    }

    private func prepareReview() {
        guard let preview, !working else { return }
        let source = draft
        working = true
        problem = nil
        yamlIssue = nil
        Task {
            defer { working = false }
            do {
                try validate()
                let prepared = try await ResourceMutations.review(source, preview: preview)
                try validate()
                guard draft.utf8.elementsEqual(source.utf8) else { return }
                review = prepared
            } catch let diagnostic as YAMLDiagnostic {
                if draft.utf8.elementsEqual(source.utf8) { yamlIssue = diagnostic }
            } catch {
                showFailure(error, record: false)
            }
        }
    }

    private func confirm() {
        guard let preview, !working, !requiresReload else { return }
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                let detail = try await ResourceMutations.execute(request, preview: preview, review: review, validate: validate)
                workspace.maintenance.record(action.title, target: target, detail: detail, failed: false)
                workspace.maintenance.workloadChanged.send(target)
                workspace.showSessions(.activity)
                dismiss()
            } catch {
                showFailure(error, record: true)
            }
        }
    }

    private func showFailure(_ error: any Error, record: Bool) {
        problem = error.localizedDescription
        if record {
            requiresReload = true
            workspace.maintenance.record(action.title, target: target, detail: error.localizedDescription.split(separator: "\n", maxSplits: 1).first.map(String.init)
                                             ?? studioText("提交失败。"), failed: true)
        }
    }
}
