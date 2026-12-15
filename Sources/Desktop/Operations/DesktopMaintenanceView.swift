import AppKit
import SwiftUI

struct DesktopMaintenanceSheet: View {
    let request: MaintenanceRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var preview: MaintenancePreview?
    @State private var error: String?
    @State private var submitting = false
    @State private var attempt = 0
    @State private var initialized = false
    @State private var replicas = ""
    @State private var revision: Int64?
    @State private var automaticLocalPort = true
    @State private var localPort = ""
    @State private var remotePort = ""
    @State private var browserScheme: ForwardBrowserScheme?
    @State private var startingForward: ForwardSession?
    @State private var failedForwardID: ForwardSession.ID?
    @State private var workloadUID: String?
    @State private var selectedForwardPod: DesktopResourceReference?
    @State private var forwardPodChoices: [DesktopResourceReference]?
    @State private var forwardPodLookupAttempt = 0
    @State private var loadingForwardPods = false
    @State private var forwardPodLookupError: String?
    @State private var selectedPreset: UUID?
    @State private var editingPreset = false
    @State private var presetName = ""
    @State private var presetMessage: String?
    @State private var resolvedRestart: MaintenanceRequest?

    private var target: MaintenanceTarget { resolvedRestart?.target ?? request.target }
    private var action: MaintenanceAction { request.action }
    private var restartsPodWorkload: Bool { action == .restart && request.target.resource.kind == .pods }
    private var title: String { restartsPodWorkload ? studioText("重启所属工作负载") : action.title }
    private var forwardTarget: MaintenanceTarget {
        selectedForwardPod.map { MaintenanceTarget(connection: target.connection, resource: $0) } ?? target
    }
    private var current: Bool {
        workspace.maintenanceRequest?.id == request.id && workspace.matches(target.connection, workbench: workbench)
            && (request.workspaceNamespace == nil || request.workspaceNamespace == workspace.namespace)
    }
    private var presets: [DesktopForwardPreset] {
        (workbench.preferences.forwardPresets ?? []).filter { $0.matches(forwardTarget) }.sorted { $0.title < $1.title }
    }
    private var ports: ForwardPorts? {
        guard let preview, automaticLocalPort || !localPort.trimmed.isEmpty else { return nil }
        let allowed = forwardTarget.resource.kind == .services ? preview.availableForwardPorts.map(\.number) : nil
        return ForwardPorts(local: automaticLocalPort ? "" : localPort, remote: remotePort,
                            namedPorts: preview.namedPorts, allowedRemotePorts: allowed, browserScheme: browserScheme)
    }

    private var canSubmit: Bool {
        guard let preview, !submitting, !workbench.isReadOnly(target.connection),
              current else { return false }
        switch action {
        case .restart: return true
        case .scale: return Int32(replicas.trimmed).map { $0 >= 0 && Int($0) != preview.replicas } ?? false
        case .rollback: return revision != nil && revision != preview.currentRevision
        case .forward:
            if let selectedForwardPod, forwardPodChoices?.contains(selectedForwardPod) != true { return false }
            return ports != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: action.preset.icon).font(.headline)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace)
            if restartsPodWorkload {
                LabeledContent(studioText("Pod"), value: request.target.resource.name)
                if resolvedRestart != nil { LabeledContent(studioText("所属工作负载"), value: target.argument) }
            } else {
                LabeledContent(studioText("资源"), value: target.argument)
            }
            if current, let authentication = workbench.awsAuthentication(for: target.connection.context) {
                LabeledContent(authentication.pinnedProfile == nil ? "AWS Profile" : studioText("kubeconfig 固定的 AWS Profile"),
                               value: authentication.label)
            }

            Divider()
            if action == .forward {
                ScrollView {
                    reviewFields
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(2)
                }
                .frame(height: 280)
            } else {
                reviewFields
            }

            HStack {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(studioText("取消")) {
                    cancelPendingForward()
                    dismiss()
                }
                .disabled(submitting && startingForward == nil)
                .keyboardShortcut(.cancelAction)
                Button(action == .forward ? studioText("开始转发") :
                       restartsPodWorkload ? studioText("确认重启工作负载") : studioText("确认") + action.title,
                       role: action == .forward ? nil : .destructive) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .accessibilityIdentifier("desktopMaintenanceConfirm")
            }
        }
        .padding(20).frame(width: 470)
        .interactiveDismissDisabled(submitting)
        .task(id: attempt) { await load() }
        .task(id: forwardPodLookupAttempt) { await loadForwardPods() }
        .onChange(of: ports) {
            if action == .forward, preview != nil, !submitting { error = nil }
        }
        .onDisappear(perform: cancelPendingForward)
    }

    private var reviewFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            if workbench.isReadOnly(target.connection) {
                Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock")
                    .foregroundStyle(.secondary)
            } else if !current {
                Text(ResourceMutationFailure.changedScope.localizedDescription).foregroundStyle(.orange)
            }
            if action == .forward, workloadUID != nil {
                forwardPodPicker.disabled(submitting || !current || workbench.isReadOnly(target.connection))
            }
            if let preview {
                inputs(preview)
            } else if error == nil {
                ProgressView(studioText("正在核对资源与权限…")).controlSize(.small)
            }

            if let error {
                ScrollView {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).textSelection(.enabled)
                }
                .frame(minHeight: 30, maxHeight: 100)
                if preview == nil {
                    Button(studioText("重新读取并核对")) { attempt += 1 }
                        .disabled(submitting)
                }
            }
        }
    }

    @ViewBuilder private func inputs(_ preview: MaintenancePreview) -> some View {
        switch action {
        case .restart:
            if let replicas = preview.replicas {
                LabeledContent(studioText("当前期望副本数"), value: String(replicas))
            }
            if let strategy = preview.updateStrategy { LabeledContent(studioText("更新策略"), value: strategy) }
            if preview.updateStrategy == "OnDelete" {
                Text(studioText("OnDelete 仅更新模板。手动替换现有 Pod 后，新 Pod 才会使用更新后的模板。"))
                    .foregroundStyle(.orange)
            } else {
                Text(studioText("更新 Pod 模板的重启时间戳，按工作负载的更新策略重新创建 Pod。"))
            }
            if preview.updateStrategy == "RollingUpdate", let partition = preview.updatePartition, partition > 0 {
                Text(studioText("更新分区为 \(partition)，只有序号达到分区值的 Pod 才会自动更新。"))
                    .foregroundStyle(.orange)
            }
        case .scale:
            LabeledContent(studioText("当前期望副本数"), value: preview.replicas.map(String.init) ?? studioText("未知"))
            TextField(studioText("目标副本数"), text: $replicas).textFieldStyle(.roundedBorder)
        case .rollback:
            if let current = preview.currentRevision { LabeledContent(studioText("当前 Revision"), value: String(current)) }
            let candidates = preview.revisions.filter { $0.id != preview.currentRevision }
            if candidates.isEmpty {
                Text(studioText("没有可用的历史 Revision。")).foregroundStyle(.secondary)
            } else {
                Picker(studioText("目标 Revision"), selection: $revision) {
                    Text(studioText("选择版本")).tag(nil as Int64?)
                    ForEach(candidates) { item in
                        Text("\(item.id) · \(item.title)").tag(Optional(item.id))
                    }
                }
                if let chosen = candidates.first(where: { $0.id == revision }), !chosen.images.isEmpty {
                    LabeledContent(studioText("历史容器镜像")) {
                        Text(chosen.images.joined(separator: "\n")).textSelection(.enabled)
                    }
                }
            }
        case .forward:
            forwardInputs(preview)
                .disabled(submitting)
        }
    }

    @ViewBuilder private func forwardInputs(_ preview: MaintenancePreview) -> some View {
        if !presets.isEmpty {
            Picker(studioText("转发预设"), selection: $selectedPreset) {
                Text(studioText("手动输入")).tag(nil as UUID?)
                ForEach(presets) { item in Text(item.title).tag(Optional(item.id)) }
            }
            .onChange(of: selectedPreset) {
                if let item = presets.first(where: { $0.id == selectedPreset }) {
                    setForwardPorts(local: item.local, remote: item.remote, browserScheme: item.browserScheme)
                }
            }
        }
        let isPod = forwardTarget.resource.kind == .pods
        let isService = forwardTarget.resource.kind == .services
        let heading = isPod ? studioText("Pod 声明的 TCP 端口")
            : isService ? studioText("Service 端口 → Pod 端口") : studioText("模板声明的 TCP 端口")
        Text(heading).font(.subheadline.bold())
        if preview.forwardPorts.isEmpty {
            Text(isPod ? studioText("此 Pod 未声明 TCP 端口，可手动输入。") : studioText("暂无已声明的 TCP 端口。"))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            forwardPortOptions(preview.forwardPorts)
        }
        if preview.forwardPorts.contains(where: \.hasConflictingTarget) {
            Label(studioText("此 Service 的同号端口指向不同的目标。请直接选择 Pod 转发这些端口。"),
                  systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary)
        }
        TextField(isService ? studioText("Service 端口号或名称") : studioText("目标端口或端口名称"), text: $remotePort)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("desktopForwardRemotePort")
        Picker(studioText("本机端口"), selection: $automaticLocalPort) {
            Text(studioText("自动分配")).tag(true)
            Text(studioText("指定端口")).tag(false)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("desktopForwardLocalPortMode")
        if !automaticLocalPort {
            TextField(studioText("本机端口"), text: $localPort)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopForwardLocalPort")
        }
        Picker(studioText("浏览器协议"), selection: $browserScheme) {
            Text(studioText("自动识别")).tag(nil as ForwardBrowserScheme?)
            ForEach(ForwardBrowserScheme.allCases, id: \.self) { scheme in
                Text(verbatim: scheme.rawValue.uppercased()).tag(Optional(scheme))
            }
        }
        .accessibilityIdentifier("desktopForwardBrowserScheme")
        if ports == nil {
            Text(forwardInputHint)
                .font(.caption).foregroundStyle(.secondary)
        }
        Text(studioText("监听地址 127.0.0.1")).foregroundStyle(.secondary)
        if editingPreset {
            HStack {
                TextField(studioText("预设名称"), text: $presetName).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("desktopForwardPresetName")
                Button(studioText("保存"), action: savePreset)
                    .disabled(presetName.trimmed.isEmpty || presetName.trimmed.count > 64 || !canSubmit)
                    .accessibilityIdentifier("desktopForwardSavePreset")
            }
        } else {
            Button(studioText("保存为转发预设…")) { editingPreset = true }
                .disabled(!canSubmit)
        }
        if let presetMessage { Text(presetMessage).font(.caption).textSelection(.enabled) }
    }

    private var forwardInputHint: String {
        let remote = remotePort.trimmed
        if forwardTarget.resource.kind == .services,
           let preview, !preview.availableForwardPorts.contains(where: { $0.matches(remote) }) {
            return studioText("请选择或输入 Service 声明的 TCP 端口号或名称。")
        }
        if remote.isEmpty { return studioText("请选择或输入目标 TCP 端口。") }
        if !automaticLocalPort, Int(localPort.trimmed).map({ (1...65535).contains($0) }) != true {
            return studioText("本机端口须为 1–65535。")
        }
        return studioText("端口须为 1–65535，或使用已声明的 TCP 端口名称。")
    }

    @ViewBuilder private var forwardPodPicker: some View {
        if let choices = forwardPodChoices, !choices.isEmpty || selectedForwardPod != nil {
            HStack {
                Picker(studioText("目标 Pod"), selection: Binding(get: { selectedForwardPod }, set: selectForwardPod)) {
                    Text(studioText("自动选择 Pod")).tag(nil as DesktopResourceReference?)
                    if let selectedForwardPod, !choices.contains(selectedForwardPod) {
                        Text(studioText("Pod 已不在列表中：\(selectedForwardPod.name)")).tag(Optional(selectedForwardPod))
                    }
                    ForEach(choices, id: \.self) { Text($0.name).tag(Optional($0)) }
                }
                .accessibilityIdentifier("desktopForwardPodPicker")
                Button { forwardPodLookupAttempt += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help(studioText("刷新资源列表"))
                    .accessibilityLabel(studioText("刷新资源列表"))
                    .disabled(loadingForwardPods)
            }
        } else if !loadingForwardPods {
            HStack {
                Text(studioText("自动选择 Pod")).foregroundStyle(.secondary)
                Spacer()
                Button(studioText("选择具体 Pod…")) { forwardPodLookupAttempt += 1 }
                    .accessibilityIdentifier("desktopForwardChoosePod")
            }
        }
        if loadingForwardPods {
            ProgressView(studioText("正在读取匹配的 Pod…")).controlSize(.small)
        } else if let forwardPodLookupError {
            Text(forwardPodLookupError).font(.caption).foregroundStyle(.orange).lineLimit(3)
        } else if forwardPodChoices?.isEmpty == true {
            Text(studioText("没有匹配的运行中 Pod。")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func loadForwardPods() async {
        let lookup = forwardPodLookupAttempt
        guard lookup > 0, let workloadUID, current else { return }
        loadingForwardPods = true
        forwardPodLookupError = nil
        defer { if lookup == forwardPodLookupAttempt { loadingForwardPods = false } }
        do {
            let choices = try await WorkloadMaintenance.runningForwardPods(for: target, uid: workloadUID)
            guard !Task.isCancelled, current, lookup == forwardPodLookupAttempt else { return }
            forwardPodChoices = choices
        } catch {
            guard !Task.isCancelled, current, lookup == forwardPodLookupAttempt else { return }
            forwardPodLookupError = error.localizedDescription
        }
    }

    private func selectForwardPod(_ pod: DesktopResourceReference?) {
        guard selectedForwardPod != pod else { return }
        selectedForwardPod = pod
        selectedPreset = nil
        editingPreset = false
        presetMessage = nil
        remotePort = ""
        preview = nil
        error = nil
        attempt += 1
    }

    private func forwardPortOptions(_ options: [ForwardPortOption]) -> some View {
        let selection = remotePort.trimmed
        let matching = options.filter { !$0.hasConflictingTarget && $0.matches(selection) }
        let selectedOption = Set(matching.map(\.number)).count == 1 ? matching.first : nil
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(options, id: \.self) { option in
                    let selected = option == selectedOption
                    Button { remotePort = option.argument(for: forwardTarget.resource.kind) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: option.hasConflictingTarget ? "exclamationmark.triangle"
                                  : selected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: "\(option.number)/TCP").monospacedDigit()
                            if let name = option.name { Text(name).foregroundStyle(.secondary) }
                            if let container = option.container {
                                Text(studioText("容器 \(container)")).foregroundStyle(.secondary)
                            }
                            if let targetPort = option.targetPort {
                                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                                Text(targetPort).monospacedDigit()
                            }
                            Spacer(minLength: 0)
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(option.hasConflictingTarget)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .frame(height: CGFloat(min(options.count, 5) * 28))
        .scrollBounceBehavior(.basedOnSize)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("desktopForwardPortOptions")
    }

    private func setForwardPorts(local: String, remote: String, browserScheme: ForwardBrowserScheme?) {
        automaticLocalPort = local.trimmed.isEmpty
        localPort = local
        remotePort = remote
        self.browserScheme = browserScheme
    }

    private func savePreset() {
        guard canSubmit, let ports else { return }
        let item = DesktopForwardPreset(target: forwardTarget, title: presetName.trimmed, ports: ports)
        if workbench.saveForwardPreset(item) {
            selectedPreset = item.id
            presetMessage = studioText("已保存转发预设")
            editingPreset = false
        } else { presetMessage = workbench.storageIssue ?? studioText("保存失败") }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        let generation = attempt
        var lookup = selectedForwardPod == nil ? request : MaintenanceRequest(action: .forward, target: forwardTarget)
        preview = nil
        error = nil
        resolvedRestart = nil
        do {
            if restartsPodWorkload {
                try validatePodWorkloadScope()
                let workload = try await PodMaintenance.workload(for: request.target)
                try Task.checkCancellation()
                try validatePodWorkloadScope()
                lookup = .init(action: .restart, target: .init(connection: request.target.connection, resource: workload),
                               workspaceNamespace: request.workspaceNamespace)
                resolvedRestart = lookup
            }
            let result = try await WorkloadMaintenance.prepare(lookup)
            guard !Task.isCancelled, generation == attempt else { return }
            if action == .forward, lookup.target.forwardsThroughWorkload {
                guard workloadUID == nil || workloadUID == result.uid else {
                    throw DesktopReadError(studioText("同名资源已经被替换，请重新选择。"))
                }
                workloadUID = result.uid
            }
            preview = result
            if !initialized {
                initialized = true
                switch request.input {
                case .value(let initialValue):
                    replicas = initialValue.isEmpty ? result.replicas.map(String.init) ?? "" : initialValue
                    revision = Int64(initialValue).flatMap { desired in
                        result.revisions.contains(where: { $0.id == desired }) ? desired : nil
                    }
                case .forward(let local, let remote, let browserScheme):
                    setForwardPorts(local: local, remote: remote, browserScheme: browserScheme)
                }
            } else if let revision, !result.revisions.contains(where: { $0.id == revision }) {
                self.revision = nil
            }
            if action == .forward, remotePort.trimmed.isEmpty {
                let available = result.availableForwardPorts
                if available.count == 1 { remotePort = available[0].argument(for: lookup.target.resource.kind) }
            }
        } catch {
            guard !Task.isCancelled, generation == attempt else { return }
            self.error = error.localizedDescription
            workspace.maintenance.record(title, target: lookup.target, detail: error.localizedDescription, failed: true)
        }
    }

    private func submit() {
        guard canSubmit, let preview else { return }
        if action == .forward, let ports {
            startForward(ports, preview: preview)
            return
        }
        let desired = action == .scale ? replicas.trimmed : revision.map(String.init) ?? ""
        let operation = resolvedRestart ?? request
        submitting = true
        error = nil
        Task {
            do {
                guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
                guard current else { throw ResourceMutationFailure.changedScope }
                if restartsPodWorkload {
                    let workload = try await PodMaintenance.workload(for: request.target)
                    guard workload == operation.target.resource else { throw ResourceMutationFailure.conflict }
                    try validatePodWorkloadScope()
                }
                try await WorkloadMaintenance.execute(operation, preview: preview, value: desired)
                let detail = action == .restart && preview.updateStrategy == "OnDelete"
                    ? studioText("已更新 Pod 模板，等待手动替换现有 Pod。") : success(desired)
                workspace.maintenance.record(title, target: target, detail: detail, outcome: .submitted)
                workspace.maintenance.workloadChanged.send(target)
                workspace.showSessions(.activity)
                submitting = false
                dismiss()
            } catch {
                submitting = false
                self.preview = nil
                self.error = error.localizedDescription
                workspace.maintenance.record(title, target: target, detail: error.localizedDescription,
                                             outcome: error is WorkloadMaintenance.WriteUnverified ? .attention : .failed)
            }
        }
    }

    private func validatePodWorkloadScope() throws {
        guard !workbench.isReadOnly(request.target.connection) else { throw ConfigurationFailure.readOnly }
        guard current else { throw ResourceMutationFailure.changedScope }
    }

    private func startForward(_ ports: ForwardPorts, preview: MaintenancePreview) {
        submitting = true
        error = nil
        do {
            startingForward = try workspace.maintenance.start(
                forwardTarget, uid: preview.uid, ports: ports,
                inferredBrowserScheme: preview.browserScheme(for: ports.remote),
                replacingFailed: failedForwardID ?? request.replacingFailedForward, onStartup: finishForwardStartup
            )
        } catch {
            submitting = false
            self.error = error.localizedDescription
            workspace.maintenance.record(action.title, target: forwardTarget, detail: error.localizedDescription, failed: true)
        }
    }

    private func finishForwardStartup(_ session: ForwardSession) {
        guard startingForward?.id == session.id else { return }
        startingForward = nil
        submitting = false
        if session.state == .stopped {
            error = session.statusText
            return
        }
        guard current, !workbench.isReadOnly(target.connection) else {
            session.stop()
            return
        }
        if session.state == .bindingFailed {
            failedForwardID = session.id
            error = studioText("无法绑定本机端口，请更换端口或选择自动分配。")
            return
        }
        workspace.showSessions(.forwards)
        dismiss()
    }

    private func cancelPendingForward() {
        guard let session = startingForward else { return }
        startingForward = nil
        session.stop()
    }

    private func success(_ desired: String) -> String {
        switch action {
        case .restart: studioText("已提交滚动重启")
        case .scale: studioText("已提交目标副本数 \(desired)")
        case .rollback: studioText("已提交回滚到 Revision \(desired)")
        case .forward: studioText("已提交端口转发")
        }
    }
}

struct DesktopPodRebuildSheet: View {
    let request: PodRebuildRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var preview: PodMaintenance.RebuildPreview?
    @State private var problem: String?
    @State private var progress: String?
    @State private var submitting = false
    @State private var accepted = false
    @State private var unverified = false
    @State private var attempt = 0

    private var title: String { studioText("重建此 Pod") }
    private var target: MaintenanceTarget { request.target }
    private var scopeIsCurrent: Bool {
        workspace.podRebuild?.id == request.id && workspace.namespace == request.workspaceNamespace
            && workspace.matches(target.connection, workbench: workbench)
    }
    private var canConfirm: Bool {
        preview != nil && !submitting && !accepted && !unverified && (try? validate()) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "arrow.clockwise").font(.headline)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace)
            LabeledContent("Pod", value: target.resource.name)
            if workbench.isReadOnly(target.connection) {
                Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary)
            } else if !scopeIsCurrent {
                Text(ResourceMutationFailure.changedScope.localizedDescription).foregroundStyle(.orange)
            }
            if let preview {
                LabeledContent(studioText("所属工作负载"), value: preview.workload.kind.rawValue + "/" + preview.workload.name)
                LabeledContent(studioText("就绪副本"), value: count(preview.replicas.ready, preview.replicas.desired))
                if !accepted {
                    Text(studioText("驱逐此 Pod，由控制器补充副本。"))
                    if preview.replicas.ready <= 1 {
                        Text(studioText("当前就绪副本不足两个，驱逐可能中断服务。")).foregroundStyle(.orange)
                    }
                }
            } else if problem == nil {
                ProgressView(studioText("正在核对资源与权限…")).controlSize(.small)
            }
            if let progress { Text(progress).accessibilityIdentifier("desktopPodRebuildStatus") }
            if let problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
                    .accessibilityIdentifier("desktopPodRebuildError")
            }
            HStack {
                if problem != nil, !accepted, !unverified {
                    Button(studioText("重新读取并核对")) { attempt += 1 }
                        .disabled(submitting || (try? validate()) == nil)
                }
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                Button(accepted || unverified ? studioText("关闭") : studioText("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(submitting)
                if !accepted && !unverified {
                    Button(studioText("确认重建"), role: .destructive) { submit() }
                        .buttonStyle(.borderedProminent).disabled(!canConfirm)
                        .accessibilityIdentifier("desktopPodRebuildConfirm")
                }
            }
        }
        .padding(20).frame(width: 470)
        .interactiveDismissDisabled(submitting)
        .task(id: attempt) { await load() }
    }

    private func count(_ current: Int, _ desired: Int?) -> String {
        desired.map { "\(current)/\($0)" } ?? String(current)
    }

    private func validate() throws {
        guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
        guard scopeIsCurrent else { throw ResourceMutationFailure.changedScope }
    }

    private func load() async {
        preview = nil
        problem = nil
        do {
            try validate()
            let result = try await PodMaintenance.prepare(request)
            try Task.checkCancellation()
            try validate()
            preview = result
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func submit() {
        guard let preview, canConfirm else { return }
        submitting = true
        Task {
            do {
                try await PodMaintenance.rebuild(request, preview: preview, validate: validate)
                let detail = studioText("驱逐已接受，等待旧 Pod 终止。")
                progress = detail
                accepted = true
                workspace.maintenance.record(title, target: target, detail: detail, outcome: .submitted)
                workspace.maintenance.workloadChanged.send(target)
                if scopeIsCurrent { workspace.showSessions(.activity) }
            } catch {
                self.preview = nil
                problem = error.localizedDescription
                unverified = error is WorkloadMaintenance.WriteUnverified
                workspace.maintenance.record(title, target: target, detail: error.localizedDescription,
                                             outcome: unverified ? .attention : .failed)
                if unverified { workspace.maintenance.workloadChanged.send(target) }
            }
            submitting = false
            if accepted { await monitor(preview) }
        }
    }

    private func monitor(_ preview: PodMaintenance.RebuildPreview) async {
        let waiting = studioText("旧 Pod 已终止，等待副本就绪。")
        let detail: String
        let outcome: MaintenanceRecord.Outcome
        do {
            let replicas = try await PodMaintenance.waitForRecovery(request, preview: preview) { progress = waiting }
            try Task.checkCancellation()
            if preview.workload.kind == .statefulsets, replicas != nil {
                detail = studioText("同名替代 Pod 已就绪。")
                outcome = .succeeded
            } else if let replicas {
                let availability = count(replicas.available, replicas.desired)
                detail = studioText("旧 Pod 已终止，工作负载可用副本为 \(availability)。")
                outcome = .succeeded
            } else {
                detail = progress == waiting ? studioText("旧 Pod 已终止，仍在等待副本就绪。")
                    : studioText("驱逐已接受，仍在等待旧 Pod 终止。")
                outcome = .attention
            }
        } catch {
            guard !Task.isCancelled else { return }
            detail = studioText("驱逐已接受，暂时无法核实恢复状态。")
            problem = error.localizedDescription
            outcome = .attention
        }
        progress = detail
        workspace.maintenance.record(title, target: target, detail: detail, outcome: outcome)
        workspace.maintenance.workloadChanged.send(target)
    }
}

struct DesktopMenuBarMaintenancePicker: View {
    let choice: MenuBarMaintenanceChoice
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let review: (MaintenanceRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind: DesktopResourceKind?
    @State private var rows: [DesktopResourceRow] = []
    @State private var search = ""
    @State private var selection: DesktopResourceRow.ID?
    @State private var issue: String?
    @State private var loading = true
    @State private var attempt = 0

    private struct Lookup: Equatable {
        let kind: DesktopResourceKind?
        let revision: Int
        let attempt: Int
        let current: Bool
    }

    private var current: Bool {
        workspace.menuBarMaintenanceChoice?.id == choice.id
            && workspace.matches(choice.scope.connection, workbench: workbench)
            && workspace.namespace == .named(choice.scope.namespace)
            && !workbench.isReadOnly(choice.scope.connection)
    }

    private var selectedKind: DesktopResourceKind? { kind ?? choice.kinds.first }
    private var lookup: Lookup { .init(kind: selectedKind, revision: workspace.revision, attempt: attempt, current: current) }
    private var filteredRows: [DesktopResourceRow] {
        current ? rows.filter { MenuBarCommandSearch.matches(search, in: [$0.reference.name]) } : []
    }
    private var request: MaintenanceRequest? {
        filteredRows.first { $0.id == selection && $0.reference.kind == selectedKind }
            .flatMap { choice.request(for: $0.reference) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MaintenanceScopeHeader(title: choice.preset.title, context: choice.scope.connection.context.name,
                                   scope: choice.scope.namespace, resource: studioText("选择目标资源"))
            HStack {
                if choice.kinds.count > 1 {
                    Picker(studioText("资源类型"), selection: $kind) {
                        ForEach(choice.kinds) { resource in Text(resource.title).tag(Optional(resource)) }
                    }
                    .accessibilityIdentifier("desktopMenuBarMaintenanceKind")
                }
                TextField(studioText("筛选名称"), text: $search)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("desktopMenuBarMaintenanceSearch")
            }
            .disabled(!current)
            Group {
                if !current {
                    Text(ResourceMutationFailure.changedScope.localizedDescription).foregroundStyle(.secondary)
                } else if loading {
                    ProgressView(studioText("正在读取资源…")).controlSize(.small)
                } else if let issue {
                    VStack(alignment: .leading) {
                        Text(issue).foregroundStyle(.red).textSelection(.enabled)
                        Button(studioText("重新读取并核对")) { attempt += 1 }
                    }
                } else if filteredRows.isEmpty {
                    Text(studioText("没有匹配的资源")).foregroundStyle(.secondary)
                } else {
                    List(filteredRows, selection: $selection) { row in
                        HStack {
                            Text(row.reference.name).font(.callout.monospaced())
                            Spacer()
                            Text(row.status).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(row.id)
                        .accessibilityIdentifier("desktopMenuBarMaintenanceTarget-" + row.reference.name)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 180, alignment: .leading)
            HStack {
                Spacer()
                Button(studioText("取消"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(studioText("预览操作")) {
                    if !loading, current, let request { review(request) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(loading || request == nil || !current)
                .accessibilityIdentifier("desktopMenuBarMaintenanceReview")
            }
        }
        .padding(16).frame(width: 470)
        .task(id: lookup) { [plan = lookup] in await load(plan) }
        .onAppear { kind = choice.kinds.first }
    }

    private func load(_ plan: Lookup) async {
        guard plan == lookup, plan.current, let kind = plan.kind else { return }
        rows = []
        selection = nil
        issue = nil
        loading = true
        do {
            let result = try await workspace.readResourceRows(kind, in: choice.scope.connection,
                                                               namespace: .named(choice.scope.namespace), revision: plan.revision)
            guard !Task.isCancelled, plan == lookup else { return }
            rows = result.filter { choice.request(for: $0.reference) != nil }
                .sorted { $0.reference.name.localizedStandardCompare($1.reference.name) == .orderedAscending }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, plan == lookup else { return }
            issue = error.localizedDescription
        }
        loading = false
    }
}

struct DesktopSessionSheets: ViewModifier {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    var expanded = false

    func body(content: Content) -> some View {
        content
            .sheet(item: presented($workspace.maintenanceRequest)) { request in
                DesktopMaintenanceSheet(request: request, workspace: workspace, workbench: workbench)
            }
            .sheet(item: presented($workspace.containerRequest)) { request in
                DesktopContainerSheet(request: request, workspace: workspace, workbench: workbench)
            }
    }

    private func presented<Request>(_ request: Binding<Request?>) -> Binding<Request?> {
        Binding(get: { workspace.sessionPaneExpanded == expanded ? request.wrappedValue : nil },
                set: { value in
                    if workspace.sessionPaneExpanded == expanded { request.wrappedValue = value }
                })
    }
}

private struct DesktopSessionTargetChoice: Identifiable {
    let id = UUID()
    let launch: DesktopSessionLaunch
    let connection: DesktopConnection
    let namespace: DesktopNamespace
}

private struct DesktopSessionTargetPicker: View {
    let choice: DesktopSessionTargetChoice
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let choose: (DesktopSessionLaunch, DesktopResourceRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = DesktopResourceKind.pods
    @State private var rows: [DesktopResourceRow] = []
    @State private var search = ""
    @State private var loading = true
    @State private var attempt = 0
    @State private var error: String?
    @State private var logTarget: DesktopResourceRow?
    @State private var logContainer = ""
    @State private var previousLog = false

    private var choosesLog: Bool {
        if case .logs = choice.launch { return true }
        return false
    }

    private var scopeIssue: String? {
        if choice.launch.requiresWritableContext, workbench.isReadOnly(choice.connection) {
            return ConfigurationFailure.readOnly.localizedDescription
        }
        guard workspace.namespace == choice.namespace, workspace.matches(choice.connection, workbench: workbench) else {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    private var matchingRows: [DesktopResourceRow] {
        let query = search.trimmed
        return query.isEmpty ? rows : rows.filter { matchesFilter($0, query: query) }
    }

    private var visibleLogTarget: DesktopResourceRow? {
        guard let logTarget, matchesFilter(logTarget, query: search.trimmed) else { return nil }
        return logTarget
    }

    private func matchesFilter(_ row: DesktopResourceRow, query: String) -> Bool {
        query.isEmpty || row.name.localizedStandardContains(query) || row.namespace.localizedStandardContains(query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(choice.launch.title).font(.headline)
            LabeledContent("Context", value: choice.connection.context.name)
            LabeledContent("Namespace", value: choice.namespace.title)
            if choice.launch.kinds.count > 1 {
                Picker(studioText("资源类型"), selection: $kind) {
                    ForEach(choice.launch.kinds) { item in Text(item.title).tag(item) }
                }
                .accessibilityIdentifier("desktopSessionTargetKind")
            }
            TextField(studioText("筛选名称"), text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopSessionTargetSearch")
            Group {
                if let problem = scopeIssue ?? error {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
                        if scopeIssue == nil {
                            Button(studioText("重试")) { attempt += 1 }
                        }
                    }
                } else if loading {
                    ProgressView().controlSize(.small)
                } else if matchingRows.isEmpty {
                    ContentUnavailableView(studioText("没有可选资源"), systemImage: "magnifyingglass")
                } else {
                    List(matchingRows) { row in
                        Button {
                            if choosesLog { selectLogTarget(row) }
                            else {
                                choose(choice.launch, row)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                if choosesLog {
                                    Image(systemName: logTarget?.id == row.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(logTarget?.id == row.id ? Color.accentColor : .secondary)
                                        .accessibilityHidden(true)
                                }
                                Text(row.name)
                                Spacer()
                                Text(row.namespace).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(logTarget?.id == row.id ? .isSelected : [])
                    }
                    .listStyle(.bordered)
                    .accessibilityIdentifier("desktopSessionTargets")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 210)
            if choosesLog, let pod = visibleLogTarget?.pod {
                HStack {
                    Picker(studioText("容器"), selection: $logContainer) {
                        if !previousLog, pod.containers.count > 1 { Text(studioText("所有容器")).tag("") }
                        ForEach(pod.containers, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .accessibilityIdentifier("desktopLogTargetContainer")
                    Picker(studioText("实例"), selection: $previousLog) {
                        Text(studioText("当前")).tag(false)
                        Text(studioText("上次")).tag(true)
                    }
                    .accessibilityIdentifier("desktopLogTargetInstance")
                    .onChange(of: previousLog) {
                        if previousLog && logContainer.isEmpty { logContainer = pod.defaultContainer ?? pod.containers.first?.name ?? "" }
                    }
                }
                .disabled(scopeIssue != nil)
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                if choosesLog {
                    Button(studioText("打开日志会话")) {
                        guard let logTarget = visibleLogTarget, scopeIssue == nil else { return }
                        choose(.logs(container: logContainer, previous: previousLog), logTarget)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(visibleLogTarget == nil || loading || error != nil || scopeIssue != nil)
                    .accessibilityIdentifier("desktopLogTargetConfirm")
                }
            }
        }
        .padding(20).frame(width: 500)
        .task(id: kind.rawValue + ":" + String(attempt)) { await load(kind) }
    }

    private func load(_ kind: DesktopResourceKind) async {
        loading = true
        error = nil
        rows = []
        logTarget = nil
        defer { if !Task.isCancelled { loading = false } }
        guard scopeIssue == nil else { return }
        do {
            let resources = try await DesktopResourceReader.list(kind, in: choice.connection, namespace: choice.namespace)
            try Task.checkCancellation()
            guard scopeIssue == nil else { return }
            rows = resources.filter(choice.launch.supports).sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
            if choosesLog, let preferred = workspace.selectedSessionTarget(for: choice.launch),
               let row = rows.first(where: { $0.reference == preferred.reference }) { selectLogTarget(row) }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func selectLogTarget(_ row: DesktopResourceRow) {
        guard logTarget?.reference != row.reference, let pod = row.pod else { return }
        logTarget = row
        logContainer = pod.defaultContainer ?? pod.containers.first?.name ?? ""
        previousLog = false
    }
}

struct DesktopSessionPane: View {
    private enum TabTitles { case all, selected, compact }

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var maintenance: MaintenanceSessions
    let openAISettings: () -> Void
    var expandedPane = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.pixelLength) private var pixelLength
    @State private var choosingTarget: DesktopSessionTargetChoice?
    @State private var pendingTarget: (DesktopSessionTargetChoice, DesktopSessionLaunch, DesktopResourceRow)?
    @State private var launchError: String?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var showsAssistantTab: Bool { workspace.isAssistantOpen && workspace.compactSessionLayout }
    private var selectedTabID: String {
        showsAssistantTab && workspace.assistantTabSelected ? "aiAssistant" : workspace.sessionTab.rawValue
    }

    var body: some View {
        if workspace.sessionPaneExpanded == expandedPane {
            if expandedPane {
                content.modifier(DesktopSessionSheets(workspace: workspace, workbench: workbench, expanded: true))
            } else {
                content
            }
        }
    }

    private var content: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width)
            let sideBySide = workspace.isAssistantOpen && !workspace.compactSessionLayout
            let sessionWidth = sideBySide ? floor(width / 2) : width
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    sessionBar.frame(width: sessionWidth)
                    if sideBySide { assistantBar }
                }
                ZStack(alignment: .leading) {
                    // Keep the log view mounted when switching tabs so its selection and scroll position survive.
                    sessionContent
                        .frame(width: sessionWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .opacity(workspace.isSessionContentVisible ? 1 : 0)
                        .disabled(!workspace.isSessionContentVisible)
                        .allowsHitTesting(workspace.isSessionContentVisible)
                        .accessibilityHidden(!workspace.isSessionContentVisible)
                    if workspace.isAssistantOpen {
                        DesktopAIAssistantPane(assistant: workspace.aiAssistant, workspace: workspace, workbench: workbench,
                                               openSettings: openAISettings)
                            .frame(width: sideBySide ? width - sessionWidth : width)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .opacity(workspace.isAssistantVisible ? 1 : 0)
                            .disabled(!workspace.isAssistantVisible)
                            .allowsHitTesting(workspace.isAssistantVisible)
                            .accessibilityHidden(!workspace.isAssistantVisible)
                    }
                }
            }
            .overlay(alignment: .leading) {
                if sideBySide {
                    Rectangle()
                        .fill(contrast == .increased ? palette.muted : palette.border)
                        .frame(width: pixelLength)
                        .offset(x: sessionWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: workspace.sessionTab) { launchError = nil }
        .onChange(of: workspace.connection) { launchError = nil }
        .onChange(of: workspace.namespace) { launchError = nil }
        .sheet(item: $choosingTarget, onDismiss: presentChosenTarget) { choice in
            DesktopSessionTargetPicker(choice: choice, workspace: workspace, workbench: workbench) { launch, row in
                pendingTarget = (choice, launch, row)
            }
        }
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
            switch workspace.sessionTab {
            case .terminal:
                DesktopContainerPane(workspace: workspace, launchError: launchError) { start(.container($0)) }
            case .localTerminal:
                DesktopLocalTerminalPane(workspace: workspace)
            case .logs:
                DesktopLogPane(workspace: workspace, assistant: workspace.aiAssistant, aiBrand: workbench.preferences.aiProvider(for: workspace.connection)?.brand,
                               colorMode: Binding(get: { workbench.podLogColor }, set: workbench.setPodLogColor),
                               launchIssue: workspace.sessionLaunchIssue(requiresWritableContext: false), launchError: launchError,
                               open: { start(.logs(), alwaysChooseTarget: true) })
            case .forwards:
                DesktopForwardToolbar(workspace: workspace, workbench: workbench, launchError: launchError) { start(.forward) }
                DesktopForwardSessionList(workspace: workspace, maintenance: maintenance)
            case .activity:
                MaintenanceActivity(maintenance: maintenance, findRequest: workspace.activityFindRequest,
                                    requestedDetail: workspace.activityDetailRequest,
                                    searchFocusChanged: { workspace.activitySearchFocused = $0 })
            }
        }
    }

    private var assistantBar: some View {
        HStack {
            AIProviderLabel(title: workbench.preferences.aiProvider(for: workspace.connection)?.providerName ?? studioText("AI 助手"),
                            brand: workbench.preferences.aiProvider(for: workspace.connection)?.brand)
                .font(.caption.weight(.semibold))
            Spacer(minLength: 0)
            Button(action: workspace.hideAssistant) {
                Label(studioText("收起 AI 助手"), systemImage: "xmark").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(studioText("收起 AI 助手"))
            .accessibilityIdentifier("desktopAssistantCollapse")
        }
        .padding(.horizontal, 12)
        .frame(height: DesktopSessionBarButtonStyle.controlSize + 10)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Divider().accessibilityHidden(true) }
    }

    private var sessionBar: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                sessionTabs(.all).fixedSize(horizontal: true, vertical: false)
                sessionTabs(.selected).fixedSize(horizontal: true, vertical: false)
                sessionTabs(.compact).fixedSize(horizontal: true, vertical: false)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        sessionTabs(.compact)
                    }
                    .frame(height: DesktopSessionBarButtonStyle.controlSize)
                    .onChange(of: selectedTabID, initial: true) { _, tab in
                        proxy.scrollTo(tab)
                    }
                }
            }
            Spacer(minLength: 0)
            sessionBarActions
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            ZStack {
                if reduceTransparency {
                    palette.surface
                } else {
                    Rectangle().fill(.regularMaterial)
                }
                LinearGradient(colors: [palette.well.opacity(0.68), palette.surface.opacity(0.28)],
                               startPoint: .top, endPoint: .bottom)
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? palette.muted : palette.border)
                .frame(height: pixelLength)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopSessionBar")
    }

    private var sessionBarActions: some View {
        HStack(spacing: 2) {
            let expandTitle = expandedPane ? studioText("还原会话区") : studioText("展开会话区")
            Button {
                if !workspace.sessionsVisible { workspace.sessionsVisible = true }
                workspace.sessionPaneExpanded.toggle()
            } label: {
                Label(expandTitle, systemImage: expandedPane ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.iconOnly)
            }
            .help(expandTitle)
            .accessibilityIdentifier("desktopSessionExpand")
            Button(action: workspace.hideSessions) {
                Label(studioText("收起会话区"), systemImage: "chevron.down").labelStyle(.iconOnly)
            }
            .help(studioText("收起会话区"))
            .accessibilityIdentifier("desktopSessionCollapse")
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(palette.muted)
        .buttonStyle(DesktopSessionBarButtonStyle())
        .fixedSize()
    }

    private func sessionTabs(_ titles: TabTitles) -> some View {
        let failedCount = maintenance.failedForwards.count
        let failedRecords = maintenance.records.count(where: \.failed)
        return HStack(spacing: 2) {
            ForEach(DesktopSessionTab.allCases) { tab in
                let selected = workspace.sessionTab == tab && !(showsAssistantTab && workspace.assistantTabSelected)
                let showsTitle = titles == .all || selected || (showsAssistantTab && tab == .logs)
                let hasFailureBadge = tab == .activity && failedRecords > 0
                HStack(spacing: 0) {
                    Button { workspace.sessionTab = tab } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.symbol)
                                .foregroundStyle(tab.tint(in: palette))
                                .accessibilityLabel(tab.title)
                                .accessibilityHidden(showsTitle)
                            if showsTitle {
                                Text(titles == .compact ? tab.compactTitle : tab.shortTitle)
                                    .accessibilityLabel(tab.title)
                            }
                            if tab == .logs, let log = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                                DesktopLogConnectionMark(session: log, compact: true)
                            }
                            if tab == .terminal,
                               let terminal = workspace.containerSessions.first(where: { $0.id == workspace.activeContainerSession }) {
                                DesktopTerminalTabMark(session: terminal, status: { $0.presentationStatus })
                            }
                            if tab == .localTerminal, let terminal = workspace.localTerminal {
                                DesktopTerminalTabMark(session: terminal, status: { $0.scopeWarning ?? $0.presentationStatus })
                            }
                            if tab == .forwards {
                                if maintenance.activeCount > 0 {
                                    DesktopSessionStatusMark(title: studioText("活动转发（\(maintenance.activeCount)）"),
                                                             tint: palette.reference, count: maintenance.activeCount, compact: true)
                                }
                                if failedCount > 0 { DesktopForwardFailureMark(count: failedCount) }
                            }
                        }
                        .foregroundStyle(selected ? palette.ink : palette.muted)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, titles == .all ? 7 : 5)
                    }
                    .buttonStyle(DesktopSessionBarButtonStyle(selected: selected && !hasFailureBadge))
                    .help(tab.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("desktopSessionTab.\(tab.symbol)")
                    if hasFailureBadge { activityFailureBadge(count: failedRecords) }
                }
                .background {
                    if hasFailureBadge && selected {
                        let outline = RoundedRectangle(cornerRadius: 7)
                        outline.fill(palette.reference.opacity(0.13))
                            .overlay {
                                outline.strokeBorder(palette.reference.opacity(contrast == .increased ? 0.8 : 0.32))
                            }
                            .allowsHitTesting(false)
                    }
                }
                .id(tab.rawValue)
            }
            if showsAssistantTab {
                let selected = workspace.assistantTabSelected
                Button(action: workspace.selectAssistantTab) {
                    AIProviderLabel(title: studioText("AI 助手"), brand: workbench.preferences.aiProvider(for: workspace.connection)?.brand)
                        .foregroundStyle(selected ? palette.ink : palette.muted)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                }
                .buttonStyle(DesktopSessionBarButtonStyle(selected: selected))
                .help(studioText("AI 助手"))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("desktopSessionTab.aiAssistant")
                .id("aiAssistant")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("会话"))
    }

    private func activityFailureBadge(count: Int) -> some View {
        let title = studioText("定位最近一次失败")
        let countLabel = studioText("失败记录（\(count)）")
        return Button(action: workspace.showLatestActivityFailure) {
            DesktopSessionStatusMark(title: title, tint: palette.critical, symbol: "exclamationmark.octagon.fill",
                                     count: count, compact: true)
                .accessibilityHidden(true)
                .padding(.horizontal, 4)
        }
        .buttonStyle(DesktopSessionBarButtonStyle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(countLabel)
        .accessibilityIdentifier("desktopActivityLatestFailure")
    }

    private func start(_ launch: DesktopSessionLaunch, alwaysChooseTarget: Bool = false) {
        launchError = nil
        guard workspace.sessionLaunchIssue(requiresWritableContext: launch.requiresWritableContext) == nil,
              let connection = workspace.connection else { return }
        let namespace = workspace.namespace
        if !alwaysChooseTarget, let row = workspace.selectedSessionTarget(for: launch),
           workspace.presentSession(launch, for: row, connection: connection, namespace: namespace) { return }
        choosingTarget = .init(launch: launch, connection: connection, namespace: namespace)
    }

    private func presentChosenTarget() {
        guard let (choice, launch, row) = pendingTarget else { return }
        pendingTarget = nil
        guard workspace.matches(choice.connection, workbench: workbench),
              workspace.presentSession(launch, for: row, connection: choice.connection, namespace: choice.namespace) else {
            launchError = ResourceMutationFailure.changedScope.localizedDescription
            return
        }
    }
}

private struct DesktopSessionBarButtonStyle: ButtonStyle {
    static let controlSize: CGFloat = 28
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, selected: selected)
    }

    private struct ButtonBody: View {
        let configuration: Configuration
        let selected: Bool
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        private var palette: WorkbenchPalette { .init(scheme: scheme) }

        private var fill: Color {
            if selected {
                return palette.reference.opacity(configuration.isPressed ? 0.26 : hovered ? 0.19 : 0.13)
            }
            return palette.ink.opacity(configuration.isPressed ? 0.13 : hovered ? 0.07 : 0)
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 7)
            configuration.label
                .frame(minWidth: DesktopSessionBarButtonStyle.controlSize, minHeight: DesktopSessionBarButtonStyle.controlSize)
                .background(fill, in: shape)
                .overlay {
                    if selected {
                        shape.strokeBorder(palette.reference.opacity(contrast == .increased ? 0.8 : 0.32))
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

private extension DesktopSessionTab {
    var title: String { self == .terminal ? studioText("容器终端") : StudioTranslations.lookup(rawValue) }

    var shortTitle: String {
        switch self {
        case .logs: studioText("日志")
        case .forwards: studioText("转发")
        case .activity: studioText("记录")
        default: title
        }
    }

    var compactTitle: String {
        switch self {
        case .terminal: studioText("容器")
        case .localTerminal: studioText("本地")
        default: shortTitle
        }
    }

    var symbol: String {
        switch self {
        case .logs: "doc.text"
        case .terminal: "terminal"
        case .localTerminal: "macwindow"
        case .forwards: "arrow.left.arrow.right"
        case .activity: "clock.arrow.circlepath"
        }
    }

    func tint(in palette: WorkbenchPalette) -> Color {
        switch self {
        case .logs: palette.reference
        case .forwards: palette.network
        default: palette.muted
        }
    }
}

struct DesktopCollapsedSessionIssues: View {
    let workspace: DesktopWorkspace
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focusedBadge: DesktopSessionTab?
    @State private var issues: [DesktopSessionIssue] = []
    @State private var showingTab: DesktopSessionTab?
    @State private var badgeToRestore: DesktopSessionTab?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(DesktopSessionTab.allCases) { tab in
                let group = issues.filter { $0.target.tab == tab }
                if let first = group.first {
                    let title = studioText("查看\(tab.title)异常（\(group.count)）")
                    let palette = WorkbenchPalette(scheme: scheme)
                    let tint = palette.color(for: first.severity)
                    Button { open(tab) } label: {
                        HStack(spacing: 2) {
                            DesktopSessionStatusMark(title: title, tint: tint, symbol: tab.symbol, count: group.count, compact: true)
                            if group.count > 1 {
                                Image(systemName: "chevron.up").font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(tint).accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 3)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                        .overlay {
                            if focusedBadge == tab, showingTab == nil {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(palette.reference)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .focusable()
                    .focusEffectDisabled()
                    .focused($focusedBadge, equals: tab)
                    .onKeyPress(.return) {
                        open(tab)
                        return .handled
                    }
                    .help(title)
                    .accessibilityLabel(title)
                    .accessibilityHint(studioText(group.count > 1 ? "打开异常列表" : "定位并展开原因"))
                    .accessibilityIdentifier(tab == .forwards ? "desktopForwardFailure" : "desktopSessionIssues.\(tab.symbol)")
                    .popover(isPresented: listPresented(for: tab), arrowEdge: .top) {
                        DesktopSessionIssueList(tab: tab, issues: group, select: select) {
                            badgeToRestore = tab
                            showingTab = nil
                        }
                    }
                }
            }
        }
        .fixedSize()
        .onReceive(workspace.sessionIssueUpdates, perform: update)
    }

    private func listPresented(for tab: DesktopSessionTab) -> Binding<Bool> {
        Binding(get: { showingTab == tab }, set: { presented in
            guard !presented else { return }
            if showingTab == tab { showingTab = nil }
            restoreFocus(afterClosing: tab)
        })
    }

    private func open(_ tab: DesktopSessionTab) {
        if showingTab == tab {
            showingTab = nil
            return
        }
        let latest = workspace.sessionIssues
        update(latest)
        let group = latest.filter { $0.target.tab == tab }
        if group.count == 1, let issue = group.first { select(issue) }
        else if group.count > 1 {
            focusedBadge = tab
            showingTab = tab
        }
    }

    private func restoreFocus(afterClosing tab: DesktopSessionTab) {
        guard badgeToRestore == tab else { return }
        badgeToRestore = nil
        focusedBadge = nil
        // SwiftUI reports the native dismissal through the presentation binding.
        DispatchQueue.main.async {
            guard showingTab == nil, issues.contains(where: { $0.target.tab == tab }) else { return }
            focusedBadge = tab
        }
    }

    private func select(_ issue: DesktopSessionIssue) {
        if workspace.showSessionIssue(issue.target) { showingTab = nil }
        else { update(workspace.sessionIssues) }
    }

    private func update(_ latest: [DesktopSessionIssue]) {
        issues = latest
        if let showingTab, !latest.contains(where: { $0.target.tab == showingTab }) {
            self.showingTab = nil
        }
    }
}

private struct DesktopSessionIssueList: View {
    let tab: DesktopSessionTab
    let issues: [DesktopSessionIssue]
    let select: (DesktopSessionIssue) -> Void
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focusedIssue: DesktopSessionIssue.ID?
    @State private var hoveredIssue: DesktopSessionIssue.ID?

    private let rowHeight: CGFloat = 64

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let ordinals = DesktopSessionIssue.duplicateOrdinals(in: issues)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label(studioText("\(tab.title)异常"), systemImage: tab.symbol)
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Text(issues.count, format: .number).monospacedDigit().foregroundStyle(palette.muted)
                    .accessibilityLabel(studioText("\(issues.count) 条异常"))
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(issues) { issue in
                            issueButton(issue, ordinal: ordinals[issue.id], palette: palette).id(issue.id)
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(CGFloat(issues.count), 4.25) * rowHeight + 8)
                .defaultScrollAnchor(.top)
                .onChange(of: focusedIssue) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
                .onChange(of: issues.map(\.id), initial: true) { _, ids in
                    if let focusedIssue, ids.contains(focusedIssue) { return }
                    focusedIssue = ids.first
                }
            }
        }
        .frame(width: 360)
        .background(palette.surface)
        .onExitCommand(perform: dismiss)
        .accessibilityIdentifier("desktopSessionIssueList")
    }

    private func issueButton(_ issue: DesktopSessionIssue, ordinal: Int?, palette: WorkbenchPalette) -> some View {
        let tint = palette.color(for: issue.severity)
        let severityTitle = studioText(issue.severity == .failure ? "失败" : "需要关注")
        let date = issue.date.map { date in
            let time = Date.FormatStyle().hour().minute().second()
            return date.formatted(Calendar.current.isDateInToday(date) ? time : time.month().day())
        }
        let ordinalLabel = ordinal.map { studioText("同秒重复异常第 \($0) 条") }
        let label = [severityTitle, issue.title, issue.scope, issue.reason, date, ordinalLabel]
            .compactMap { $0 }.joined(separator: " · ")
        let emphasized = hoveredIssue == issue.id || focusedIssue == issue.id
        return Button { select(issue) } label: {
            HStack(spacing: 8) {
                Image(systemName: issue.severity == .failure ? "exclamationmark.octagon" : "exclamationmark.triangle")
                    .font(.callout.weight(.semibold)).foregroundStyle(tint)
                    .frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(issue.title).font(.callout.weight(.medium)).truncationMode(.middle)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let date {
                            Text(date).font(.caption2.monospacedDigit()).lineLimit(1)
                                .foregroundStyle(palette.muted).fixedSize()
                        }
                        if let ordinal {
                            Text("#" + ordinal.formatted()).font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(palette.muted)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(palette.well, in: .rect(cornerRadius: 3))
                                .fixedSize()
                        }
                    }
                    if let scope = issue.scope {
                        Text(scope).font(.caption).foregroundStyle(palette.muted).truncationMode(.middle).lineLimit(1)
                    }
                    Text(issue.reason).font(.caption).foregroundStyle(tint).lineLimit(2)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: rowHeight)
            .background(emphasized ? palette.reference.opacity(0.12) : .clear, in: .rect(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(palette.reference.opacity(focusedIssue == issue.id ? 0.55 : 0))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .focusable()
        .focusEffectDisabled()
        .focused($focusedIssue, equals: issue.id)
        .onHover { hoveredIssue = $0 ? issue.id : (hoveredIssue == issue.id ? nil : hoveredIssue) }
        .onKeyPress(.upArrow) { moveFocus(from: issue.id, by: -1) }
        .onKeyPress(.downArrow) { moveFocus(from: issue.id, by: 1) }
        .onKeyPress(.return) {
            select(issue)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .help(label)
        .accessibilityLabel(label)
    }

    private func moveFocus(from id: DesktopSessionIssue.ID, by offset: Int) -> KeyPress.Result {
        if let index = issues.firstIndex(where: { $0.id == id }) {
            let next = min(max(index + offset, 0), issues.count - 1)
            focusedIssue = issues[next].id
        }
        return .handled
    }
}

private struct DesktopForwardFailureMark: View {
    let count: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DesktopSessionStatusMark(title: studioText("转发失败（\(count)）"), tint: WorkbenchPalette(scheme: scheme).critical,
                                 symbol: "exclamationmark.octagon.fill", compact: true)
    }
}

private enum ForwardSessionColumns {
    static let mapping: CGFloat = 174
    static let status: CGFloat = 105
    static let actions: CGFloat = 172
    static let spacing: CGFloat = 12
    static let wideThreshold: CGFloat = 655
}

private struct DesktopForwardSessionList: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var maintenance: MaintenanceSessions
    @Environment(\.colorScheme) private var scheme
    @State private var scrollPosition = ScrollPosition(idType: ForwardSession.ID.self)
    @State private var stopConfirmationID: ForwardSession.ID?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var visibleDetailID: ForwardSession.ID? {
        workspace.sessionsVisible && !workspace.showingCommandHistory ? workspace.forwardDetailID : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if maintenance.forwards.isEmpty {
                ContentUnavailableView(studioText("暂无转发会话"), systemImage: "arrow.left.arrow.right")
                    .frame(maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    let wide = geometry.size.width >= ForwardSessionColumns.wideThreshold
                    VStack(spacing: 0) {
                        if wide { tableHeader }
                        list(wide: wide)
                    }
                }
            }
            Divider()
            footer
        }
    }

    private var tableHeader: some View {
        HStack(spacing: ForwardSessionColumns.spacing) {
            Text(studioText("资源")).frame(maxWidth: .infinity, alignment: .leading)
            Text(studioText("本机地址 → 目标端口")).frame(width: ForwardSessionColumns.mapping, alignment: .leading)
            Text(studioText("状态")).frame(width: ForwardSessionColumns.status, alignment: .leading)
            Text(studioText("操作")).frame(width: ForwardSessionColumns.actions, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityHidden(true)
    }

    private func list(wide: Bool) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(maintenance.forwards) { session in
                    ForwardSessionRow(
                        session: session, wide: wide, retryIssue: workspace.sessionLaunchIssue(for: session.target),
                        showingDetails: workspace.forwardDetailID == session.id,
                        stopConfirmationID: $stopConfirmationID,
                        toggleDetails: {
                            workspace.forwardDetailID = workspace.forwardDetailID == session.id ? nil : session.id
                        },
                        retry: { workspace.retryForwardSession(session) },
                        remove: {
                            if workspace.forwardDetailID == session.id { workspace.forwardDetailID = nil }
                            maintenance.remove(session)
                        }
                    )
                    .id(session.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scrollPosition)
        .onChange(of: visibleDetailID, initial: true) { _, id in
            if let id { scrollPosition.scrollTo(id: id, anchor: .top) }
        }
        .onChange(of: stopConfirmationID) { _, id in
            if let id { scrollPosition.scrollTo(id: id, anchor: .bottom) }
        }
        .accessibilityIdentifier("desktopForwardSessionList")
    }

    private var footer: some View {
        let active = maintenance.activeCount
        let failed = maintenance.failedForwards.count
        let stopped = maintenance.forwards.count - active - failed
        return HStack(spacing: 6) {
            Text(studioText("\(active) 活动"))
            Text("·").accessibilityHidden(true)
            Text(studioText("\(failed) 失败"))
                .foregroundStyle(failed > 0 ? palette.critical : palette.muted)
            Text("·").accessibilityHidden(true)
            Text(studioText("\(stopped) 已停止"))
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(palette.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.surface)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopForwardCounts")
    }
}

private struct ForwardSessionRow: View {
    @ObservedObject var session: ForwardSession
    let wide: Bool
    let retryIssue: String?
    let showingDetails: Bool
    @Binding var stopConfirmationID: ForwardSession.ID?
    let toggleDetails: () -> Void
    let retry: () -> Void
    let remove: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var browserOpenFailed = false

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var confirmingStop: Bool { stopConfirmationID == session.id }

    private var status: (title: String, symbol: String, tint: Color) {
        switch session.state {
        case .starting: (studioText("启动中"), "circle.dotted", palette.reference)
        case .listening: (session.state.text, "checkmark.circle", palette.positive)
        case .stopping: (session.state.text, "clock", palette.reference)
        case .stopped where session.stopReason != nil: (session.state.text, "exclamationmark.triangle", palette.warning)
        case .stopped: (session.state.text, "stop.circle", palette.muted)
        case .bindingFailed, .failed: (studioText("失败"), "exclamationmark.octagon", palette.critical)
        }
    }

    private var mapping: String {
        let local = session.address ?? session.ports.local.map { "127.0.0.1:\($0)" } ?? studioText("自动端口")
        let remote = session.binding.map { String($0.remote) } ?? session.ports.remote
        return local + " → " + remote
    }

    private var issue: String? {
        if browserOpenFailed { return studioText("无法打开默认浏览器，可复制地址后手动打开。") }
        if session.state == .bindingFailed {
            return studioText("无法绑定本机端口，请更换端口或选择自动分配。")
        }
        return session.state.failed ? session.statusText : session.stopReason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            rowContent
                .padding(.horizontal, 12).padding(.vertical, 7)
            if let issue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(session.state.failed || browserOpenFailed ? palette.critical : palette.warning)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.bottom, 8)
                    .accessibilityIdentifier("desktopForwardIssue")
            }
            if showingDetails { details }
            if confirmingStop, session.active, session.state != .stopping { stopConfirmation }
            Divider()
        }
        .onChange(of: session.state) {
            if confirmingStop, !session.active || session.state == .stopping { stopConfirmationID = nil }
            browserOpenFailed = false
        }
    }

    @ViewBuilder private var rowContent: some View {
        if wide {
            HStack(spacing: ForwardSessionColumns.spacing) {
                target.frame(maxWidth: .infinity, alignment: .leading)
                portMapping.frame(width: ForwardSessionColumns.mapping, alignment: .leading)
                statusLabel.frame(width: ForwardSessionColumns.status, alignment: .leading)
                actions.frame(width: ForwardSessionColumns.actions, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    target
                    Spacer(minLength: 0)
                    statusLabel
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        portMapping.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        actions
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        portMapping
                        actions.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
    }

    private var statusLabel: some View {
        let status = status
        return Label(status.title, systemImage: status.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.tint)
            .fixedSize()
            .help(session.statusText)
            .accessibilityIdentifier("desktopForwardState")
    }

    private var target: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.target.argument).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
            Text([session.target.connection.context.name, session.target.resource.namespace]
                .filter { !$0.isEmpty }.joined(separator: " / "))
                .font(.caption).foregroundStyle(palette.muted)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .textSelection(.enabled)
        .help(session.target.title)
    }

    private var portMapping: some View {
        Text(mapping).font(.caption.monospacedDigit()).foregroundStyle(palette.ink)
            .textSelection(.enabled)
            .help(mapping)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if issue != session.statusText {
                Text(session.statusText).font(.callout.weight(.medium)).foregroundStyle(status.tint)
            }
            if !session.diagnostics.isEmpty {
                let diagnostics = Text(session.diagnostics).font(.caption.monospaced()).foregroundStyle(palette.ink)
                ViewThatFits(in: .vertical) {
                    diagnostics.fixedSize(horizontal: false, vertical: true)
                    ScrollView { diagnostics.frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxHeight: 132)
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .accessibilityIdentifier("desktopForwardDetails")
    }

    private var actions: some View {
        HStack(spacing: 3) {
            if let url = session.browserURL {
                action(studioText("在默认浏览器中打开"), symbol: "arrow.up.right.square", hint: url.absoluteString) {
                    guard let currentURL = session.browserURL else { return }
                    openURL(currentURL) { accepted in browserOpenFailed = !accepted && session.state == .listening }
                }
                .accessibilityIdentifier("desktopForwardOpenBrowser")
            }
            if session.state == .listening, let address = session.address {
                action(studioText("复制地址"), symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            }
            action(showingDetails ? studioText("收起转发详情") : studioText("查看详情"),
                   symbol: showingDetails ? "chevron.up" : "chevron.down", perform: toggleDetails)
            if session.active {
                action(studioText("停止"), symbol: "stop.fill", iconOnly: false, role: .destructive) {
                    stopConfirmationID = session.id
                }
                    .foregroundStyle(confirmingStop || session.state == .stopping ? palette.muted : palette.critical)
                    .disabled(confirmingStop || session.state == .stopping)
                    .accessibilityIdentifier("desktopForwardStop")
            } else {
                if session.state.failed {
                    action(studioText("重试"), symbol: "arrow.clockwise", iconOnly: false, hint: retryIssue, perform: retry)
                        .disabled(retryIssue != nil)
                        .accessibilityIdentifier("desktopForwardRetry")
                }
                action(studioText("移除转发记录"), symbol: "xmark", perform: remove)
                    .accessibilityIdentifier("desktopForwardRemove")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    private var stopConfirmation: some View {
        let message = Text(studioText("停止 \(mapping) 的转发？使用此转发的连接将断开。"))
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                message.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                confirmationActions
            }
            VStack(alignment: .leading, spacing: 6) {
                message
                confirmationActions.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.critical.opacity(0.07))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopForwardStopConfirmation")
    }

    private var confirmationActions: some View {
        HStack(spacing: 6) {
            Button(studioText("取消"), role: .cancel) { stopConfirmationID = nil }
                .keyboardShortcut(.cancelAction)
            Button(role: .destructive) {
                stopConfirmationID = nil
                session.stop()
            } label: {
                Label(studioText("停止转发"), systemImage: "stop.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(palette.critical)
            }
            .accessibilityIdentifier("desktopForwardConfirmStop")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    private func action(_ title: String, symbol: String, iconOnly: Bool = true, role: ButtonRole? = nil,
                        hint: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            if iconOnly {
                Label(title, systemImage: symbol)
                    .labelStyle(.iconOnly)
            } else {
                Label(title, systemImage: symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
        .help(hint.map { title + " · " + $0 } ?? title)
        .accessibilityHint(hint ?? "")
    }
}

private enum MaintenanceActivityColumns {
    static let status: CGFloat = 96
    static let time: CGFloat = 85
    static let disclosure: CGFloat = 16
    static let spacing: CGFloat = 12
}

private struct MaintenanceActivity: View {
    private enum Filter: Hashable { case all, failed }

    @ObservedObject var maintenance: MaintenanceSessions
    let findRequest: Int
    let requestedDetail: DesktopActivityDetailRequest?
    let searchFocusChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var expandedRecordID: MaintenanceRecord.ID?
    @State private var scrollPosition = ScrollPosition(idType: MaintenanceRecord.ID.self)
    @State private var copyFeedback: String?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        let filtered = maintenance.records
            .filter { (filter == .all || $0.failed) && $0.matches(query) }
            .sorted { $0.date > $1.date }
        GeometryReader { geometry in
            let wide = geometry.size.width >= 485
            VStack(spacing: 0) {
                toolbar(stacked: geometry.size.width < 355)
                Divider()
                if wide { tableHeader }
                if filtered.isEmpty {
                    ContentUnavailableView(studioText("暂无匹配记录"), systemImage: "clock.arrow.circlepath")
                        .frame(maxHeight: .infinity)
                } else {
                    list(filtered, wide: wide)
                }
                Divider()
                footer(count: filtered.count, failed: filtered.count(where: \.failed))
            }
        }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: requestedDetail, initial: true) { _, request in
            if let request { reveal(request.recordID) }
        }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onChange(of: query) { copyFeedback = nil }
        .onChange(of: filter) { copyFeedback = nil }
        .onDisappear { searchFocusChanged(false) }
    }

    private func toolbar(stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
                TextField(studioText("搜索操作、Context、资源或结果"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("desktopMaintenanceSearch")
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(palette.well, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(searchFocused ? palette.reference : palette.border)
                    .allowsHitTesting(false)
            }
            Picker(studioText("结果"), selection: $filter) {
                Text(studioText("全部")).tag(Filter.all)
                Text(studioText("仅失败")).tag(Filter.failed)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("desktopActivityFilter")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var tableHeader: some View {
        HStack(spacing: MaintenanceActivityColumns.spacing) {
            Text(studioText("操作与目标")).frame(maxWidth: .infinity, alignment: .leading)
            Text(studioText("结果")).frame(width: MaintenanceActivityColumns.status, alignment: .leading)
            Text(studioText("时间")).frame(width: MaintenanceActivityColumns.time, alignment: .leading)
            Color.clear.frame(width: MaintenanceActivityColumns.disclosure, height: 1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityHidden(true)
    }

    private func list(_ records: [MaintenanceRecord], wide: Bool) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(records) { item in
                    MaintenanceActivityRow(item: item, wide: wide, expanded: expandedRecordID == item.id,
                                           toggleDetails: { toggle(item.id) }, copyDetails: { copyDetails(item) })
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scrollPosition)
        .accessibilityIdentifier("desktopActivityList")
    }

    private func footer(count: Int, failed: Int) -> some View {
        HStack(spacing: 8) {
            Text(studioText("显示 \(count) 条 · \(failed) 失败"))
                .foregroundStyle(palette.muted)
                .monospacedDigit()
                .accessibilityIdentifier("desktopActivityCounts")
            Spacer(minLength: 0)
            if let copyFeedback {
                Text(copyFeedback).foregroundStyle(palette.ink)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.surface)
    }

    private func reveal(_ id: MaintenanceRecord.ID) {
        guard let item = maintenance.records.first(where: { $0.id == id }) else { return }
        if filter == .failed, !item.failed { filter = .all }
        if !item.matches(query) { query = "" }
        searchFocused = false
        copyFeedback = nil
        expandedRecordID = id
        scrollPosition.scrollTo(id: id, anchor: .center)
    }

    private func toggle(_ id: MaintenanceRecord.ID) {
        copyFeedback = nil
        if expandedRecordID == id {
            expandedRecordID = nil
        } else {
            expandedRecordID = id
            scrollPosition.scrollTo(id: id, anchor: .center)
        }
    }

    private func copyDetails(_ item: MaintenanceRecord) {
        let timestamp = item.date.formatted(date: .abbreviated, time: .standard)
        let summary = [timestamp, item.action, item.outcome.title].joined(separator: " · ")
        let content = [summary, item.scope, item.resource, item.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFeedback = pasteboard.setString(content, forType: .string) ? studioText("已复制详情") : studioText("无法复制详情")
    }
}

private struct MaintenanceActivityRow: View {
    let item: MaintenanceRecord
    let wide: Bool
    let expanded: Bool
    let toggleDetails: () -> Void
    let copyDetails: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggleDetails) {
                VStack(alignment: .leading, spacing: 4) {
                    rowContent
                    if let reason = item.failureReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(palette.critical)
                            .lineLimit(expanded ? nil : 1)
                            .accessibilityIdentifier("desktopActivityFailureReason")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(expanded ? palette.reference.opacity(0.12) : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? studioText("收起操作详情") : studioText("查看详情"))
            .accessibilityIdentifier("desktopActivityStatus")
            if expanded { details }
            Divider()
        }
    }

    @ViewBuilder private var rowContent: some View {
        if wide {
            HStack(spacing: MaintenanceActivityColumns.spacing) {
                identity.frame(maxWidth: .infinity, alignment: .leading)
                statusLabel.frame(width: MaintenanceActivityColumns.status, alignment: .leading)
                timeLabel.frame(width: MaintenanceActivityColumns.time, alignment: .leading)
                disclosure
            }
        } else {
            HStack(spacing: 8) {
                identity.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 2) {
                    statusLabel
                    timeLabel
                }
                disclosure
            }
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            layout {
                Text(item.action)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: wide, vertical: false)
                Text(item.resource)
                    .font(.caption.monospaced())
                    .truncationMode(.middle)
            }
            .foregroundStyle(palette.ink)
            Text(item.scope).font(.caption).foregroundStyle(palette.muted)
        }
        .lineLimit(1)
        .help(item.target)
    }

    private var statusLabel: some View {
        let (symbol, tint): (String, Color) = switch item.outcome {
        case .submitted: ("paperplane", palette.reference)
        case .succeeded: ("checkmark.circle", palette.positive)
        case .inProgress: ("circle.dotted", palette.reference)
        case .stopped: ("stop.circle", palette.muted)
        case .skipped: ("forward.end", palette.muted)
        case .attention: ("exclamationmark.triangle", palette.warning)
        case .failed: ("exclamationmark.octagon", palette.critical)
        }
        return Label(item.outcome.title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .fixedSize()
    }

    private var timeLabel: some View {
        let format = Date.FormatStyle().hour().minute().second()
        return Text(item.date, format: format)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.muted)
            .help(item.date.formatted(date: .abbreviated, time: .standard))
    }

    private var disclosure: some View {
        Image(systemName: expanded ? "chevron.up" : "chevron.down")
            .font(.caption)
            .foregroundStyle(palette.muted)
            .frame(width: MaintenanceActivityColumns.disclosure)
            .accessibilityHidden(true)
    }

    private var details: some View {
        let detail = item.detail.trimmed
        let body = item.failureReason.map { String(detail.dropFirst($0.count)).trimmed } ?? detail
        return VStack(alignment: .leading, spacing: 6) {
            if !body.isEmpty {
                Text(body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.failed {
                Button(action: copyDetails) {
                    Label(studioText("复制详情"), systemImage: "doc.on.doc")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("desktopActivityCopyDetail")
            }
        }
        .font(.caption)
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.surface)
        .accessibilityIdentifier("desktopActivityDetail")
    }
}
