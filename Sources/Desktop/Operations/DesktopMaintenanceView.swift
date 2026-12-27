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
    @State private var rollbackFields: [String] = []
    @State private var acknowledgedRollback = false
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
    @State private var riskInput = ""
    private var policy: ResourceOperationPolicy { workbench.operationPolicy(for: target.connection) }
    private var needsConfirmation: Bool {
        action != .forward && policy.requiresConfirmation(for: target.resource,
            scalingToZero: action == .scale && Int32(replicas.trimmed) == 0)
    }

    private var target: MaintenanceTarget { resolvedRestart?.target ?? request.target }
    private var action: MaintenanceAction { request.action }
    private var restartsPodWorkload: Bool { action == .restart && request.target.resource.kind == .pods }
    private var title: String { restartsPodWorkload ? studioText("重启所属工作负载") : action.title }
    private var forwardTarget: MaintenanceTarget {
        selectedForwardPod.map { MaintenanceTarget(connection: target.connection, resource: $0) } ?? target
    }
    private var current: Bool {
        workspace.dialogs.maintenanceRequest?.id == request.id && workspace.matches(target.connection, workbench: workbench)
            && (request.workspaceNamespace == nil || request.workspaceNamespace == workspace.namespace)
            && (!request.fromCrashLoop || workspace.canSubmitCrashLoop(request.id))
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
        guard !needsConfirmation || riskInput == target.resource.name,
              let preview, !submitting, !workbench.isReadOnly(target.connection),
              current else { return false }
        switch action {
        case .restart: return true
        case .scale: return Int32(replicas.trimmed).map { $0 >= 0 && Int($0) != preview.replicas } ?? false
        case .rollback:
            return revision != nil && revision != preview.currentRevision && (!request.fromCrashLoop || acknowledgedRollback)
        case .forward:
            if let selectedForwardPod, forwardPodChoices?.contains(selectedForwardPod) != true { return false }
            return ports != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(title, systemImage: action.preset.icon).font(.headline)
                Spacer()
                if workspace.shows(.aiAssistant), let preview {
                    switch action {
                    case .scale:
                        let current = preview.replicas.map(String.init) ?? "—"
                        DesktopLocalGuide(label: studioText("查看容量影响"), lines: [
                            current + " → " + (Int32(replicas.trimmed).map(String.init) ?? "—"),
                            Int32(replicas.trimmed) == 0 ? studioText("缩至零会移除全部期望副本，先确认流量和恢复方案。")
                                : studioText("核对 HPA、资源配额与调度容量。当前数据不足以推荐副本数。")
                        ] + capacityChecks(preview))
                    case .restart:
                        DesktopLocalGuide(label: studioText("查看替代路径"), lines: [
                            preview.replicas == 1 ? studioText("当前仅一个期望副本，重启可能中断服务。")
                                : studioText("核对可用副本、就绪探针和滚动更新限制。"),
                            preview.updateStrategy == "OnDelete" ? studioText("OnDelete 策略需要另行替换旧 Pod。")
                                : studioText("检查分区与更新策略，操作后验证新实例。")
                        ] + restartChecks(preview))
                    case .rollback:
                        let from = preview.currentRevision.map(String.init) ?? "—"
                        let to = revision.map(String.init) ?? "—"
                        DesktopLocalGuide(label: studioText("对比目标修订"), lines: [
                            "Revision \(from) → \(to)",
                            studioText("对照历史镜像与模板。回滚不会同步恢复外部配置、数据或依赖。")
                        ] + (preview.revisions.first { $0.id == revision }?.images ?? []))
                    case .forward:
                        DesktopLocalGuide(label: studioText("预览映射"), lines: [
                            ports.map { "127.0.0.1:" + ($0.local.map(String.init) ?? studioText("自动端口"))
                                + " → " + forwardTarget.resource.name + ":" + $0.remote }
                                ?? studioText("映射尚未通过本机校验，请核对端口或重新选择预设。"),
                            forwardTarget.resource.kind == .services
                                ? studioText("先核对 Service 端口，再沿 targetPort 检查就绪端点和容器监听。")
                                : studioText("按当前 Pod 核对实际监听端口。旧预设不能证明当前实例仍可用。")
                        ] + forwardChecks(preview))
                    }
                }
            }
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
        .onChange(of: replicas) { riskInput = "" }
        .onChange(of: revision) { riskInput = "" }
        .onChange(of: policy) { riskInput = "" }
        .task(id: attempt) { riskInput = ""; await load() }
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
                if needsConfirmation {
                    DesktopRiskConfirmation(expected: target.resource.name, input: $riskInput).disabled(submitting)
                }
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
                .disabled(submitting || request.fromCrashLoop)
                if let chosen = candidates.first(where: { $0.id == revision }), !chosen.images.isEmpty {
                    LabeledContent(studioText("历史容器镜像")) {
                        Text(chosen.images.joined(separator: "\n")).textSelection(.enabled)
                    }
                }
                if request.fromCrashLoop {
                    Text(studioText("回滚仅替换 Pod 模板。以下字段会变更，已隐藏具体值。"))
                    ScrollView {
                        Text(verbatim: rollbackFields.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 84)
                    Toggle(studioText("已核对影响范围和外部配置兼容性"), isOn: $acknowledgedRollback)
                        .disabled(submitting)
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.crashRollback) }
                        #endif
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

    private func capacityChecks(_ preview: MaintenancePreview) -> [String] {
        let ref = target.resource
        guard current, let desired = Int32(replicas.trimmed), desired >= 0, let initial = preview.replicas else { return [] }
        var lines = [String]()
        let query = workspace.resourceQuery(.horizontalpodautoscalers, in: target.connection, namespace: workspace.namespace)
        if workspace.showsResource(.horizontalpodautoscalers),
           workspace.inventoryAccess.allows(.list(.horizontalpodautoscalers, namespace: query.namespace)),
           let snapshot = workspace.listSnapshots[query], snapshot.issue == nil, !snapshot.isExpired(at: .now) {
            for item in snapshot.rows where item.namespace == ref.namespace {
                guard let hpa = item.autoscaler, let candidate = hpa.target(in: ref.namespace),
                      candidate.name == ref.name, candidate.kind == ref.kind else { continue }
                let bounds = (hpa.minimum.map(String.init) ?? "—") + "…" + (hpa.maximum.map(String.init) ?? "—")
                lines.append(studioText("缓存中的 HPA \(item.name) 指向同名目标，范围 \(bounds)。请核对 UID 和控制器是否仍在调节。"))
            }
        }
        let extra = Int(desired) - initial
        if extra > 0, let quotas = workspace.clusterData?.quotasByNamespace?[ref.namespace] {
            for quota in quotas {
                guard let forecast = quota.podHeadroom(adding: extra) else { continue }
                let scope = quota.scopeDescription
                lines.append([quota.metadata.name, scope, studioText("若适用，新增 \(extra) 个 Pod 后缺口 \(forecast.deficit)。另查发布额外副本。")]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
            }
        }
        if lines.isEmpty { lines.append(studioText("未取得可用的配额或 HPA 对照，不能确认容量充足。")) }
        return lines
    }

    private func restartChecks(_ preview: MaintenancePreview) -> [String] {
        if let partition = preview.updatePartition, partition > 0, preview.updateStrategy == "RollingUpdate" {
            return [studioText("先验证序号不低于 \(partition) 的新实例，再决定是否调整分区。")]
        }
        if preview.replicas == 1 {
            return [studioText("先核对配额和存储能否支持临时副本。无法并行服务时，安排维护窗口。")]
        }
        if target.resource.kind == .daemonsets {
            return [studioText("先选一个节点池核对可用性，检查节点级服务是否有替代路径。")]
        }
        return []
    }

    private func forwardChecks(_ preview: MaintenancePreview) -> [String] {
        guard let selected = request.sourcePort, forwardTarget.resource == request.target.resource,
              selected.number == Int(remotePort.trimmed) else { return [] }
        let label = selected.container + " · " + String(selected.number) + "/" + selected.transport
        guard preview.forwardPorts.contains(where: { $0.number == selected.number && $0.container == selected.container }) else {
            return [label, studioText("当前预览未匹配原容器声明，请重新核对端口。")]
        }
        return [label, studioText("转发到 Pod 网络。启动后请连接本机端口并核对应用响应，监听成功不代表业务可用。")]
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
            if request.fromCrashLoop {
                acknowledgedRollback = false
                guard current, let comparison = workspace.crashLoop?.comparison else { throw ResourceMutationFailure.changedScope }
                let fields = try await Task.detached(priority: .userInitiated) {
                    try comparison.rollbackFields(result)
                }.value
                guard current, !Task.isCancelled, generation == attempt else { return }
                rollbackFields = fields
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
        let approvedPolicy = policy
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
                if request.fromCrashLoop {
                    guard let session = workspace.crashLoop else { throw ResourceMutationFailure.changedScope }
                    try await session.revalidate(request.id, rollback: preview, revision: Int64(desired))
                    guard current, !workbench.isReadOnly(target.connection) else { throw ResourceMutationFailure.changedScope }
                }
                guard current, !workbench.isReadOnly(target.connection), policy == approvedPolicy else {
                    throw ResourceMutationFailure.changedScope
                }
                try await WorkloadMaintenance.execute(operation, preview: preview, value: desired)
                if action == .rollback {
                    workspace.crashLoop?.submitted(id: request.id, action: success(desired),
                        manifest: preview.revisions.first { $0.id == Int64(desired) }?.template, uncertain: false)
                }
                let detail = action == .restart && preview.updateStrategy == "OnDelete"
                    ? studioText("已更新 Pod 模板，等待手动替换现有 Pod。") : success(desired)
                workspace.maintenance.record(title, target: target, detail: detail, outcome: .submitted)
                workspace.maintenance.workloadChanged.send(target)
                workspace.showSessions(.activity)
                submitting = false
                dismiss()
            } catch {
                submitting = false
                if action == .rollback, error is WorkloadMaintenance.WriteUnverified {
                    workspace.crashLoop?.submitted(id: request.id, action: studioText("回滚目标修订 \(desired)"),
                        manifest: preview.revisions.first { $0.id == Int64(desired) }?.template, uncertain: true)
                }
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
    @State private var riskInput = ""
    private var policy: ResourceOperationPolicy { workbench.operationPolicy(for: target.connection) }
    private var needsConfirmation: Bool { policy.requiresConfirmation(for: target.resource, deleting: true) }
    @State private var problem: String?
    @State private var progress: String?
    @State private var submitting = false
    @State private var accepted = false
    @State private var unverified = false
    @State private var attempt = 0

    private var title: String { studioText("重建此 Pod") }
    private var target: MaintenanceTarget { request.target }
    private var scopeIsCurrent: Bool {
        workspace.dialogs.podRebuild?.id == request.id && workspace.namespace == request.workspaceNamespace
            && workspace.matches(target.connection, workbench: workbench)
    }
    private var canConfirm: Bool {
        preview != nil && !submitting && !accepted && !unverified && (try? validate()) != nil
            && (!needsConfirmation || riskInput == target.resource.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(title, systemImage: "arrow.clockwise").font(.headline)
                Spacer()
                if workspace.shows(.aiAssistant) {
                    DesktopLocalGuide(label: studioText("查看替代路径"), lines: [
                        studioText("核对控制器、可用副本和驱逐限制。独立 Pod 删除后可能不会补建。"),
                        studioText("重建后确认新实例已就绪，并核对流量是否恢复。")
                    ])
                }
            }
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
                    if needsConfirmation {
                        DesktopRiskConfirmation(expected: target.resource.name, input: $riskInput).disabled(submitting)
                    }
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
        .onChange(of: policy) { riskInput = "" }
        .task(id: attempt) { riskInput = ""; await load() }
    }

    private func count(_ current: Int, _ desired: Int?) -> String {
        desired.map { "\(current)/\($0)" } ?? String(current)
    }

    private func validate() throws {
        guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
        guard scopeIsCurrent, !submitting || !needsConfirmation || riskInput == target.resource.name else {
            throw ResourceMutationFailure.changedScope
        }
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
        workspace.dialogs.menuBarMaintenanceChoice?.id == choice.id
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
