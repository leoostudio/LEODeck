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
        if session.state == .stopped {
            error = session.statusText
            return
        }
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
    @State private var pendingTarget: (DesktopSessionTargetChoice, DesktopResourceRow)?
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
            DesktopSessionTargetPicker(choice: choice, workspace: workspace, workbench: workbench) { row in
                pendingTarget = (choice, row)
            }
        }
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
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
                } else {
                    DesktopLogPane(workspace: workspace, assistant: workspace.aiAssistant, aiBrand: workbench.preferences.aiProvider?.brand, colorMode: Binding(
                        get: { workbench.podLogColor }, set: workbench.setPodLogColor
                    ))
                }
            case .forwards:
                launchBar([.forward])
                DesktopForwardPresets(workspace: workspace, workbench: workbench)
                DesktopForwardSessionList(workspace: workspace, maintenance: maintenance)
            case .activity:
                MaintenanceActivity(maintenance: maintenance, findRequest: workspace.activityFindRequest,
                                    requestedDetail: requestedActivityDetail,
                                    searchFocusChanged: { workspace.activitySearchFocused = $0 })
            }
        }
    }

    private var assistantBar: some View {
        HStack {
            AIProviderLabel(title: workbench.preferences.aiProvider?.providerName ?? studioText("AI 助手"),
                            brand: workbench.preferences.aiProvider?.brand)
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

    private var requestedActivityDetail: MaintenanceRecord.ID? {
        guard case .activity(let id)? = workspace.sessionIssueDetail else { return nil }
        return id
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
                        if tab == .activity, failedRecords > 0 {
                            DesktopSessionStatusMark(title: studioText("失败记录（\(failedRecords)）"), tint: palette.critical,
                                                     symbol: "exclamationmark.octagon.fill", count: failedRecords, compact: true)
                        }
                    }
                    .foregroundStyle(selected ? palette.ink : palette.muted)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, titles == .all ? 7 : 5)
                }
                .buttonStyle(DesktopSessionBarButtonStyle(selected: selected))
                .help(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("desktopSessionTab.\(tab.symbol)")
                .id(tab.rawValue)
            }
            if showsAssistantTab {
                let selected = workspace.assistantTabSelected
                Button(action: workspace.selectAssistantTab) {
                    AIProviderLabel(title: studioText("AI 助手"), brand: workbench.preferences.aiProvider?.brand)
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

private struct DesktopForwardSessionList: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var maintenance: MaintenanceSessions
    @State private var scrollPosition = ScrollPosition(idType: ForwardSession.ID.self)

    private var visibleDetailID: ForwardSession.ID? {
        workspace.sessionsVisible && !workspace.showingCommandHistory ? workspace.forwardDetailID : nil
    }

    var body: some View {
        if maintenance.forwards.isEmpty {
            ContentUnavailableView(studioText("暂无转发会话"), systemImage: "arrow.left.arrow.right")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(maintenance.forwards) { session in
                        ForwardSessionRow(
                            session: session,
                            retryIssue: workspace.sessionLaunchIssue(for: session.target),
                            showingDetails: workspace.forwardDetailID == session.id,
                            toggleDetails: {
                                workspace.forwardDetailID = workspace.forwardDetailID == session.id ? nil : session.id
                            },
                            retry: { workspace.retryForwardSession(session) },
                            remove: { maintenance.remove(session) }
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
            .accessibilityIdentifier("desktopForwardSessionList")
        }
    }
}

private struct ForwardSessionRow: View {
    @ObservedObject var session: ForwardSession
    let retryIssue: String?
    let showingDetails: Bool
    let toggleDetails: () -> Void
    let retry: () -> Void
    let remove: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var status: (symbol: String, tint: Color) {
        switch session.state {
        case .starting: ("circle.dotted", palette.reference)
        case .listening: ("checkmark.circle", palette.positive)
        case .stopping: ("clock", palette.reference)
        case .stopped where session.stopReason != nil: ("exclamationmark.triangle", palette.warning)
        case .stopped: ("stop.circle", palette.muted)
        case .bindingFailed, .failed: ("exclamationmark.octagon", palette.critical)
        }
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                let status = status
                DesktopSessionStatusMark(title: session.statusText, tint: status.tint, symbol: status.symbol)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        target.frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
                        portMapping.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        target
                        portMapping
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                actions
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(minHeight: 42)
            if showingDetails {
                VStack(alignment: .leading, spacing: 6) {
                    Text(session.statusText).font(.callout.weight(.medium)).foregroundStyle(status.tint)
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
                .padding(.leading, 44).padding(.trailing, 12).padding(.bottom, 8)
                .accessibilityIdentifier("desktopForwardDetails")
            }
            Divider()
        }
        .background(session.state.failed ? palette.critical.opacity(0.05) : .clear)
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
        Text(mapping).font(.caption.monospaced()).foregroundStyle(palette.ink)
            .textSelection(.enabled)
            .help(mapping)
    }

    private var actions: some View {
        HStack(spacing: 3) {
            if session.state == .listening, let address = session.address {
                action(studioText("复制地址"), symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            }
            action(showingDetails ? studioText("收起转发详情") : studioText("查看详情"),
                   symbol: showingDetails ? "chevron.up" : "info.circle", perform: toggleDetails)
            if session.active {
                action(studioText("停止"), symbol: "stop.fill", role: .destructive) { session.stop() }
                    .disabled(session.state == .stopping)
            } else {
                if session.state.failed {
                    action(studioText("重试"), symbol: "arrow.clockwise", hint: retryIssue, perform: retry)
                        .disabled(retryIssue != nil)
                }
                action(studioText("移除"), symbol: "xmark", perform: remove)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
    }

    private func action(_ title: String, symbol: String, role: ButtonRole? = nil,
                        hint: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .help(hint ?? title)
        .accessibilityHint(hint ?? "")
    }
}

private struct MaintenanceActivity: View {
    @ObservedObject var maintenance: MaintenanceSessions
    let findRequest: Int
    let requestedDetail: MaintenanceRecord.ID?
    let searchFocusChanged: (Bool) -> Void
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var expandedRecordID: MaintenanceRecord.ID?
    @State private var scrollPosition = ScrollPosition(idType: MaintenanceRecord.ID.self)

    var body: some View {
        let term = query.trimmed
        let filtered = maintenance.records.filter { item in
            term.isEmpty || [item.action, item.target, item.detail].contains { $0.localizedStandardContains(term) }
        }
        VStack(alignment: .leading, spacing: 5) {
            TextField(studioText("搜索操作、Context、资源或结果"), text: $query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .accessibilityIdentifier("desktopMaintenanceSearch")
                .padding(.horizontal, 12).padding(.top, 6)
            if filtered.isEmpty {
                ContentUnavailableView(studioText("暂无匹配记录"), systemImage: "clock.arrow.circlepath")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { item in
                            MaintenanceActivityRow(item: item, expanded: expandedRecordID == item.id) {
                                expandedRecordID = expandedRecordID == item.id ? nil : item.id
                            }
                            .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollPosition($scrollPosition)
                .onChange(of: expandedRecordID, initial: true) { _, id in
                    if let id { scrollPosition.scrollTo(id: id, anchor: .center) }
                }
            }
        }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: requestedDetail, initial: true) { _, id in
            if let id {
                query = ""
                expandedRecordID = id
            }
        }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onDisappear { searchFocusChanged(false) }
    }
}

private struct MaintenanceActivityRow: View {
    let item: MaintenanceRecord
    let expanded: Bool
    let toggleDetails: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let (title, symbol, tint) = appearance(in: palette)
        let disclosure = expanded ? studioText("收起操作详情") : studioText("查看详情")
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: toggleDetails) {
                    DesktopSessionStatusMark(title: title + " · " + disclosure, tint: tint, symbol: symbol)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(title)
                .accessibilityHint(disclosure)
                .accessibilityIdentifier("desktopActivityStatus")
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.action).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
                    Text(item.target).font(.caption.monospaced()).foregroundStyle(palette.muted)
                        .lineLimit(1).truncationMode(.middle).help(item.target)
                }
                .textSelection(.enabled)
                Spacer(minLength: 0)
                Text(item.date, style: .time).font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(minHeight: 42)
            if expanded {
                Text(item.detail).font(.callout).foregroundStyle(tint)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 44).padding(.trailing, 12).padding(.bottom, 8)
                    .accessibilityIdentifier("desktopActivityDetail")
            }
            Divider()
        }
        .background(item.outcome == .failed || item.outcome == .attention ? tint.opacity(0.05) : .clear)
    }

    private func appearance(in palette: WorkbenchPalette) -> (String, String, Color) {
        switch item.outcome {
        case .succeeded: (studioText("成功"), "checkmark.circle", palette.positive)
        case .inProgress: (studioText("进行中"), "circle.dotted", palette.reference)
        case .stopped: (studioText("已停止"), "stop.circle", palette.muted)
        case .attention: (studioText("需要关注"), "exclamationmark.triangle", palette.warning)
        case .failed: (studioText("失败"), "exclamationmark.octagon", palette.critical)
        }
    }
}
