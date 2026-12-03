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
    @State private var startingForward: ForwardSession?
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

    private var target: MaintenanceTarget { request.target }
    private var action: MaintenanceAction { request.action }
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
                            namedPorts: preview.namedPorts, allowedRemotePorts: allowed)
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
            Label(action.title, systemImage: action.preset.icon).font(.headline)
            LabeledContent("Context", value: target.connection.context.name)
            LabeledContent("Namespace", value: target.resource.namespace)
            LabeledContent(studioText("资源"), value: target.argument)
            if current, let authentication = workbench.awsAuthentication(for: target.connection.context) {
                LabeledContent(authentication.pinnedProfile == nil ? "AWS Profile" : studioText("kubeconfig 固定的 AWS Profile"),
                               value: authentication.label)
            }

            Divider()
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

            HStack {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(studioText("取消")) {
                    cancelPendingForward()
                    dismiss()
                }
                .disabled(submitting && startingForward == nil)
                .keyboardShortcut(.cancelAction)
                Button(action == .forward ? studioText("开始转发") : studioText("确认") + action.title, role: action == .forward ? nil : .destructive) {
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

    @ViewBuilder private func inputs(_ preview: MaintenancePreview) -> some View {
        switch action {
        case .restart:
            Text(studioText("更新 Pod 模板的重启时间戳，按工作负载的更新策略重新创建 Pod。"))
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
                    setForwardPorts(local: item.local, remote: item.remote)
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

    private func setForwardPorts(local: String, remote: String) {
        automaticLocalPort = local.trimmed.isEmpty
        localPort = local
        remotePort = remote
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
        let lookup = selectedForwardPod == nil ? request : MaintenanceRequest(action: .forward, target: forwardTarget)
        preview = nil
        error = nil
        do {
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
                case .forward(let local, let remote):
                    setForwardPorts(local: local, remote: remote)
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
            workspace.maintenance.record(action.title, target: lookup.target, detail: error.localizedDescription, failed: true)
        }
    }

    private func submit() {
        guard canSubmit, let preview else { return }
        if action == .forward, let ports {
            startForward(ports, uid: preview.uid)
            return
        }
        let desired = action == .scale ? replicas.trimmed : revision.map(String.init) ?? ""
        submitting = true
        error = nil
        Task {
            do {
                guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
                guard current else { throw ResourceMutationFailure.changedScope }
                try await WorkloadMaintenance.execute(request, preview: preview, value: desired)
                workspace.maintenance.record(action.title, target: target, detail: success(desired), failed: false)
                workspace.maintenance.workloadChanged.send(target)
                workspace.showSessions(.activity)
                submitting = false
                dismiss()
            } catch {
                submitting = false
                self.preview = nil
                self.error = error.localizedDescription
                workspace.maintenance.record(action.title, target: target, detail: error.localizedDescription, failed: true)
            }
        }
    }

    private func startForward(_ ports: ForwardPorts, uid: String) {
        submitting = true
        error = nil
        do {
            startingForward = try workspace.maintenance.start(forwardTarget, uid: uid, ports: ports, onStartup: finishForwardStartup)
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
        guard current, !workbench.isReadOnly(target.connection) else {
            session.stop()
            return
        }
        if session.state == .bindingFailed {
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

enum DesktopSessionLaunch {
    case forward
    case container(DesktopContainerOperation)

    var title: String {
        switch self {
        case .forward: studioText("新建转发")
        case .container(.shell): studioText("打开 Shell")
        case .container(.attach): DesktopContainerOperation.attach.title
        }
    }

    var kinds: [DesktopResourceKind] {
        switch self {
        case .forward: [.pods, .services, .deployments, .statefulsets, .daemonsets]
        case .container: [.pods]
        }
    }

    func supports(_ row: DesktopResourceRow) -> Bool {
        guard row.reference.uid != nil, kinds.contains(row.reference.kind) else { return false }
        if case .container = self { return row.pod?.containers.isEmpty == false }
        return true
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
    let choose: (DesktopResourceRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = DesktopResourceKind.pods
    @State private var rows: [DesktopResourceRow] = []
    @State private var search = ""
    @State private var loading = true
    @State private var attempt = 0
    @State private var error: String?

    private var scopeIssue: String? {
        if workbench.isReadOnly(choice.connection) { return ConfigurationFailure.readOnly.localizedDescription }
        guard workspace.namespace == choice.namespace, workspace.matches(choice.connection, workbench: workbench) else {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    private var matchingRows: [DesktopResourceRow] {
        let query = search.trimmed
        return query.isEmpty ? rows : rows.filter {
            $0.name.localizedStandardContains(query) || $0.namespace.localizedStandardContains(query)
        }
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
                            choose(row)
                            dismiss()
                        } label: {
                            HStack {
                                Text(row.name)
                                Spacer()
                                Text(row.namespace).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.bordered)
                    .accessibilityIdentifier("desktopSessionTargets")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 210)
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 500)
        .task(id: kind.rawValue + ":" + String(attempt)) { await load(kind) }
    }

    private func load(_ kind: DesktopResourceKind) async {
        loading = true
        error = nil
        rows = []
        defer { if !Task.isCancelled { loading = false } }
        guard scopeIssue == nil else { return }
        do {
            let resources = try await DesktopResourceReader.list(kind, in: choice.connection, namespace: choice.namespace)
            try Task.checkCancellation()
            guard scopeIssue == nil else { return }
            rows = resources.filter(choice.launch.supports).sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

struct DesktopSessionPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var maintenance: MaintenanceSessions
    var expandedPane = false
    @State private var choosingTarget: DesktopSessionTargetChoice?
    @State private var pendingTarget: (DesktopSessionTargetChoice, DesktopResourceRow)?
    @State private var launchError: String?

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
        VStack(spacing: 0) {
            HStack {
                ViewThatFits(in: .horizontal) {
                    sessionPicker.pickerStyle(.segmented).fixedSize()
                    sessionPicker.pickerStyle(.menu)
                }
                Spacer(minLength: 0)
                Button {
                    workspace.sessionPaneExpanded.toggle()
                } label: {
                    Image(systemName: workspace.sessionPaneExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel(workspace.sessionPaneExpanded ? studioText("还原会话区") : studioText("展开会话区"))
                Button(action: workspace.hideSessions) {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel(studioText("收起会话区"))
            }
            .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            switch workspace.sessionTab {
            case .terminal:
                launchBar([.container(.shell), .container(.attach)])
                DesktopContainerPane(workspace: workspace)
            case .localTerminal:
                DesktopLocalTerminalPane(workspace: workspace)
            case .logs:
                if workspace.logs.isEmpty {
                    ContentUnavailableView(studioText("暂无容器日志"), systemImage: "text.alignleft",
                                           description: Text(studioText("从 Pod 检查器打开当前或上次容器日志。")))
                } else { DesktopLogPane(workspace: workspace, colorMode: Binding(
                    get: { workbench.podLogColor }, set: workbench.setPodLogColor
                )) }
            case .forwards:
                launchBar([.forward])
                DesktopForwardPresets(workspace: workspace, workbench: workbench)
                if maintenance.forwards.isEmpty {
                    ContentUnavailableView(studioText("暂无转发会话"), systemImage: "arrow.left.arrow.right")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(maintenance.forwards) { session in
                                ForwardSessionRow(session: session, retryIssue: workspace.sessionLaunchIssue(for: session.target),
                                                  retry: { workspace.retryForwardSession(session) },
                                                  remove: { maintenance.remove(session) })
                                Divider()
                            }
                        }
                    }
                }
            case .activity:
                MaintenanceActivity(maintenance: maintenance, findRequest: workspace.activityFindRequest,
                                    searchFocusChanged: { workspace.activitySearchFocused = $0 })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: workspace.sessionTab) { launchError = nil }
        .onChange(of: workspace.connection) { launchError = nil }
        .onChange(of: workspace.namespace) { launchError = nil }
        .sheet(item: $choosingTarget, onDismiss: presentChosenTarget) { choice in
            DesktopSessionTargetPicker(choice: choice, workspace: workspace, workbench: workbench) { row in
                pendingTarget = (choice, row)
            }
        }
    }

    private var sessionPicker: some View {
        Picker(studioText("会话"), selection: $workspace.sessionTab) {
            ForEach(DesktopSessionTab.allCases) { tab in
                let title = StudioTranslations.lookup(tab.rawValue)
                Text(tab == .forwards && maintenance.activeCount > 0 ? title + " (\(maintenance.activeCount))" : title)
                    .tag(tab)
            }
        }
        .labelsHidden()
    }

    private func launchBar(_ launches: [DesktopSessionLaunch]) -> some View {
        let issue = workspace.sessionLaunchIssue()
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                ForEach(launches, id: \.title) { launch in
                    Button(launch.title + "…") { start(launch) }
                        .disabled(issue != nil)
                }
                Spacer()
            }
            if let detail = issue ?? launchError {
                Text(detail).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func start(_ launch: DesktopSessionLaunch) {
        launchError = nil
        guard workspace.sessionLaunchIssue() == nil, let connection = workspace.connection else { return }
        let namespace = workspace.namespace
        if let row = workspace.selectedSessionTarget(for: launch),
           workspace.presentSession(launch, for: row, connection: connection, namespace: namespace) { return }
        choosingTarget = .init(launch: launch, connection: connection, namespace: namespace)
    }

    private func presentChosenTarget() {
        guard let (choice, row) = pendingTarget else { return }
        pendingTarget = nil
        guard workspace.matches(choice.connection, workbench: workbench),
              workspace.presentSession(choice.launch, for: row, connection: choice.connection, namespace: choice.namespace) else {
            launchError = ResourceMutationFailure.changedScope.localizedDescription
            return
        }
    }
}

private struct ForwardSessionRow: View {
    @ObservedObject var session: ForwardSession
    let retryIssue: String?
    let retry: () -> Void
    let remove: () -> Void
    @State private var showingDetails = false

    private var status: StudioStatus {
        let severity: StudioStatusSeverity
        switch session.state {
        case .starting, .stopping: severity = .attention
        case .listening: severity = .healthy
        case .stopped: severity = .neutral
        case .bindingFailed, .failed: severity = .failure
        }
        return StudioStatus(title: session.state.text, severity: severity)
    }

    private var mapping: String {
        let local = session.address ?? session.ports.local.map { "127.0.0.1:\($0)" } ?? studioText("自动端口")
        let remote = session.binding.map { String($0.remote) } ?? session.ports.remote
        if session.target.resource.kind == .pods {
            return local + " → " + session.target.argument + ":" + remote
        }
        return local + " → " + (session.binding == nil ? remote : studioText("Pod 端口 \(remote)"))
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.target.title).font(.callout.bold()).textSelection(.enabled)
                Text(mapping).font(.caption.monospaced()).textSelection(.enabled)
            }
            Spacer()
            StudioStatusLabel(status).font(.caption)
            if session.state == .listening, let address = session.address {
                Button(studioText("复制地址")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            }
            if !session.diagnostics.isEmpty {
                Button(studioText("详情")) { showingDetails.toggle() }
                    .popover(isPresented: $showingDetails) {
                        ScrollView {
                            Text(session.diagnostics).font(.caption.monospaced()).textSelection(.enabled).padding()
                        }
                        .frame(minWidth: 380, maxHeight: 260)
                    }
            }
            if session.active {
                Button(studioText("停止"), role: .destructive) { session.stop() }.disabled(session.state == .stopping)
            } else {
                if session.state.failed {
                    Button(studioText("重试"), action: retry)
                        .disabled(retryIssue != nil)
                        .help(retryIssue ?? studioText("重试"))
                }
                Button(studioText("移除"), action: remove)
            }
        }
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8)
    }
}

private struct MaintenanceActivity: View {
    @ObservedObject var maintenance: MaintenanceSessions
    let findRequest: Int
    let searchFocusChanged: (Bool) -> Void
    @FocusState private var searchFocused: Bool
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            TextField(studioText("搜索操作、Context、资源或结果"), text: $query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .accessibilityIdentifier("desktopMaintenanceSearch")
            let filtered = maintenance.records.filter { item in
                query.trimmed.isEmpty || [item.action, item.target, item.detail].contains { $0.localizedStandardContains(query.trimmed) }
            }
            if filtered.isEmpty {
                ContentUnavailableView(studioText("暂无匹配记录"), systemImage: "clock.arrow.circlepath")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filtered) { item in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.action + " · " + item.target).font(.callout.bold())
                                    StudioStatusLabel(StudioStatus(title: item.detail, severity: item.failed ? .failure : .neutral),
                                                      icon: item.failed ? nil : "clock")
                                        .font(.caption).textSelection(.enabled)
                                }
                                Spacer()
                                Text(item.date, style: .time).font(.caption).foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(10)
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onDisappear { searchFocusChanged(false) }
    }
}
