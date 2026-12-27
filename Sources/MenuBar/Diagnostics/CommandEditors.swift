import SwiftUI

struct PresetEditor: View {
    let action: CommandPreset
    @ObservedObject var model: WorkbenchModel
    let back: () -> Void
    let shortcut: QuickActionItem?
    let openMaintenance: ((CommandPreset, KubernetesResource, MaintenanceInput, KubernetesLookupScope) -> Void)?
    let openDesktopLog: ((MenuDesktopLogSelection) -> Void)?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resource = ""
    @State private var container = ""
    @State private var number = ""
    @State private var forwardLocalPort: String
    @State private var kind: KubernetesResourceKind?
    @State private var formScope: KubernetesLookupScope?
    @State private var refreshGeneration = 0
    @State private var resources: LookupResult<KubernetesResourceKind>?
    @State private var containers: LookupResult<KubernetesResource>?
    @State private var copied = false
    @State private var logTarget: KubernetesResource?

    private struct Lookup<Item: Hashable>: Hashable {
        let scope: KubernetesLookupScope
        let item: Item
        let generation: Int
    }

    private struct LookupResult<Item: Hashable> {
        let lookup: Lookup<Item>
        let choices: Choices
    }

    private enum Choices {
        case loading, unavailable, failed
        case loaded([String])
    }

    init(action: CommandPreset, model: WorkbenchModel, back: @escaping () -> Void,
         shortcut: QuickActionItem? = nil,
         openMaintenance: ((CommandPreset, KubernetesResource, MaintenanceInput, KubernetesLookupScope) -> Void)? = nil,
         openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil) {
        self.action = action
        self.model = model
        self.back = back
        self.shortcut = shortcut
        self.openMaintenance = openMaintenance
        self.openDesktopLog = openDesktopLog
        _forwardLocalPort = State(initialValue: shortcut?.localPort.map(String.init) ?? "")
        _kind = State(initialValue: action.resourceKinds.first)
        _formScope = State(initialValue: model.kubernetesLookupScope)
    }

    private var target: KubernetesResource? { action.target(for: resource, defaultKind: kind) }
    private var commandInput: String {
        action == .forward ? forwardLocalPort.trimmed + ":" + number.trimmed : number.trimmed
    }

    private func lookup<Item: Hashable>(for item: Item?) -> Lookup<Item>? {
        guard let scope = model.kubernetesLookupScope, let item else { return nil }
        return Lookup(scope: scope, item: item, generation: refreshGeneration)
    }

    private var resourceLookup: Lookup<KubernetesResourceKind>? { lookup(for: kind) }
    private var containerLookup: Lookup<KubernetesResource>? { action.acceptsContainer ? lookup(for: target) : nil }

    private func choices<Item>(for lookup: Lookup<Item>?, result: LookupResult<Item>?) -> Choices {
        guard let lookup else { return .unavailable }
        guard let result, result.lookup == lookup else { return .loading }
        return result.choices
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var command: String? {
        if kind != nil, (target == nil || formScope != model.kubernetesLookupScope) { return nil }
        let reference = target?.argument ?? ""
        if action.showsLogs, let target {
            return model.logCommand(for: target, container: container, previous: action == .previousLogs, range: shortcut?.logRange)?.preview
        }
        if action.runsInApp {
            return model.command(for: action, resource: reference, container: container, number: commandInput)?.preview
        }
        return model.terminalCommand(action, resource: reference, container: container, number: commandInput)
    }

    var body: some View {
        Group {
            if let logTarget, let scope = formScope, scope == model.kubernetesLookupScope {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        CommandEditorHeading(title: action.title, back: { self.logTarget = nil })
                        Spacer()
                        Button { model.toggleResultsSize() } label: {
                            Image(systemName: model.resultsExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        }
                        .accessibilityLabel(model.resultsExpanded ? studioText("收起面板") : studioText("展开面板"))
                    }
                    Text(model.kubernetesScope() + " / " + logTarget.argument)
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(palette.muted)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    LiveLogView(model: model, scope: scope, target: logTarget, containers: availableContainers,
                                initialContainer: container, previous: action == .previousLogs, range: shortcut?.logRange)
                }
                .padding(14)
            } else {
                form
            }
        }
        .onChange(of: model.kubernetesLookupScope) { _, scope in
            logTarget = nil
            resource = ""
            container = ""
            copied = false
            formScope = scope
        }
    }

    private var availableContainers: [String] {
        if case .loaded(let names) = choices(for: containerLookup, result: containers) { return names }
        return []
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                CommandEditorHeading(title: action.title, back: back)
                if action != .login, let context = model.activeContext {
                    Text(context.name + " / " + (model.activeNamespace ?? "default"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.muted)
                        .textSelection(.enabled)
                    if let pinned = model.activeAWSAuthentication?.pinnedProfile {
                        Label(studioText("EKS 认证 Profile：\(pinned)"), systemImage: "lock")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.muted)
                    }
                }

                if let kind { resourceField(kind) }
                if action.acceptsContainer {
                    namePicker(studioText("容器"), prompt: studioText("容器名称（可选）"), value: $container,
                               choices: choices(for: containerLookup, result: containers), optional: true)
                }
                if action == .forward {
                    field(studioText("本机端口，留空自动分配"), text: $forwardLocalPort)
                    let prompt = target?.kind == .service ? studioText("Service 端口号或名称") : studioText("目标端口或端口名称")
                    field(prompt, text: $number)
                } else if let prompt = action.numberPrompt {
                    field(prompt, text: $number)
                }

                commandControls
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(PanelMotion.feedback(reduceMotion), value: copied)
        .task(id: resourceLookup) {
            guard let request = resourceLookup else { return }
            let choices = await fetchChoices { try await model.resourceNames(request.item, in: request.scope) }
            if !Task.isCancelled, resourceLookup == request {
                resources = LookupResult(lookup: request, choices: choices)
            }
        }
        .task(id: containerLookup) {
            guard let request = containerLookup else { return }
            // Avoid queries for each intermediate name while entering a Pod manually.
            await fetchContainers(request)
        }
        .onChange(of: target) { container = "" }
        .onChange(of: resource) { copied = false }
        .onChange(of: container) { copied = false }
        .onChange(of: number) { copied = false }
        .onChange(of: forwardLocalPort) { copied = false }
    }

    private var commandControls: some View {
        Group {
            CodeBox(text: command ?? studioText("填写有效的目标和所需参数后会生成命令。"), panel: palette.well)
                .frame(height: 89)

            if action == .k9s && model.tools.k9s == nil {
                Text(studioText("需要在终端中安装 K9s。")).font(.system(size: 11)).foregroundStyle(palette.muted)
            }
            if let scope = formScope, action.changesResource || !action.runsInApp {
                DesktopLocalGuide(label: studioText("预览执行目标"), lines: [
                    "Context · " + scope.context.name, "Namespace · " + scope.namespace,
                    action.changesResource ? studioText("此命令会修改上方所示环境中的资源。")
                        : studioText("切换环境或写入可能改变后续操作的范围。预览不会执行命令。")
                ])
            }
            if model.isReadOnly(formScope?.context.name) && !action.runsInApp && action != .k9s && action != .login {
                Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary)
            }
            if action.changesResource {
                Label(studioText("此命令会修改上方所示环境中的资源。"), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.warning)
            }
            if !action.runsInApp {
                Text(copied ? studioText("命令已复制。到终端粘贴，可先编辑再执行。") : studioText("在终端粘贴后执行。"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.muted)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                if copied, let issue = model.terminalIssue {
                    Text(issue).font(.system(size: 11)).foregroundStyle(palette.warning)
                }
            }
            if prefersDesktop { desktopButton.buttonStyle(.borderedProminent) }
            if prefersDesktop {
                performButton.buttonStyle(.bordered)
            } else {
                performButton.buttonStyle(.borderedProminent)
                desktopButton.buttonStyle(.bordered)
            }
        }
    }

    private var prefersDesktop: Bool {
        guard let shortcut else { return false }
        let destination = shortcut.destination ?? .desktop
        return destination == .desktop
            && (MaintenanceAction(action) != nil || (action.showsLogs && kind == .pod))
    }

    private var performButton: some View {
        Button(action: perform) {
            if action.runsInApp {
                Label(studioText("在应用内运行"), systemImage: "play")
            } else {
                Label(copied ? studioText("再次打开终端") : studioText("复制并打开终端"),
                      systemImage: copied ? "checkmark" : "terminal")
            }
        }
        .disabled(command == nil)
    }

    @ViewBuilder private var desktopButton: some View {
        if let openMaintenance, !model.isReadOnly(formScope?.context.name), MaintenanceAction(action) != nil,
           let target, let scope = formScope, scope == model.kubernetesLookupScope {
            Button {
                let input: MaintenanceInput = action == .forward ? .forward(local: forwardLocalPort, remote: number)
                    : .value(number.trimmed)
                openMaintenance(action, target, input, scope)
            } label: {
                Label(studioText("在桌面工作台中确认…"), systemImage: "macwindow")
            }
        }
        if let openDesktopLog, action.showsLogs, let target, target.kind == .pod,
           let scope = formScope, scope == model.kubernetesLookupScope {
            Button {
                openDesktopLog(.init(scope: scope, target: target, container: container.trimmed,
                                     previous: action == .previousLogs, range: shortcut?.logRange))
            } label: {
                Label(studioText("在桌面查看日志"), systemImage: "macwindow")
            }
            .disabled(command == nil)
        }
    }

    private func resourceField(_ kind: KubernetesResourceKind) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if action.resourceKinds.count > 1 {
                    Menu {
                        ForEach(action.resourceKinds, id: \.self) { candidate in
                            Button(candidate.title) { selectKind(candidate) }
                        }
                    } label: {
                        Text(kind.title)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(studioText("资源类型，\(kind.title)"))
                } else {
                    Text(kind.title).font(.system(size: 12, weight: .medium))
                }
                Spacer()
                Button {
                    refreshGeneration += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(resourceLookup == nil)
                .accessibilityLabel(studioText("刷新资源列表"))
                .help(studioText("刷新资源列表"))
            }
            namePicker(kind.title, prompt: kind.title + studioText(" 名称"), value: $resource,
                       choices: choices(for: resourceLookup, result: resources))
        }
    }

    private func namePicker(_ label: String, prompt: String, value: Binding<String>, choices: Choices,
                            optional: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                field(prompt, text: value)
                switch choices {
                case .loading:
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(studioText("正在读取 \(label) 列表"))
                case .loaded(let names):
                    let typed = value.wrappedValue.trimmed.split(separator: "/").last.map(String.init) ?? ""
                    let matching = typed.isEmpty || names.contains(typed) ? names : names.filter {
                        $0.localizedCaseInsensitiveContains(typed)
                    }
                    Menu {
                        if optional { Button(studioText("自动选择")) { value.wrappedValue = "" } }
                        ForEach(matching.prefix(100), id: \.self) { name in
                            Button {
                                value.wrappedValue = name
                            } label: {
                                if typed == name {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                        if matching.count > 100 { Text(studioText("输入名称筛选更多结果")) }
                        if matching.isEmpty { Text(names.isEmpty ? studioText("没有资源") : studioText("没有匹配的名称")) }
                    } label: {
                        Text(studioText("选择"))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(studioText("选择 \(label)"))
                case .unavailable, .failed:
                    EmptyView()
                }
            }
            if case .failed = choices {
                Text(studioText("列表读取失败，可刷新或手动输入。"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.warning)
            }
        }
    }

    private func selectKind(_ selection: KubernetesResourceKind) {
        guard kind != selection else { return }
        kind = selection
        resource = ""
        container = ""
    }

    private func fetchContainers(_ request: Lookup<KubernetesResource>) async {
        let choices = await fetchChoices {
            try await Task.sleep(for: .milliseconds(220))
            return try await model.containerNames(for: request.item, in: request.scope)
        }
        if !Task.isCancelled, containerLookup == request {
            containers = LookupResult(lookup: request, choices: choices)
        }
    }

    private func fetchChoices(_ fetch: () async throws -> [String]) async -> Choices {
        do {
            return .loaded(try await fetch())
        } catch {
            return .failed
        }
    }

    private func field(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .accessibilityLabel(prompt)
    }

    private func perform() {
        guard let command else { return }
        if action.showsLogs {
            logTarget = target
        } else if action.runsInApp {
            model.run(action, resource: target?.argument ?? "", container: container, number: commandInput)
        } else {
            model.copy(command)
            copied = true
            model.openTerminal()
        }
    }
}

struct FavoriteEditor: View {
    @State var favorite: SavedCommand
    let isSaved: Bool
    @ObservedObject var model: WorkbenchModel
    let back: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var confirmingDelete = false

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CommandEditorHeading(title: isSaved ? studioText("编辑命令") : studioText("添加命令"), back: back)
            TextField(studioText("显示名称"), text: $favorite.title)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(studioText("命令显示名称"))
            TextEditor(text: $favorite.command)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(5)
                .frame(height: 132)
                .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(studioText("命令内容"))

            HStack {
                Button(studioText("保存")) {
                    favorite.title = favorite.title.trimmed
                    favorite.command = favorite.command.trimmed
                    if model.saveFavorite(favorite) { back() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(favorite.title.trimmed.isEmpty || favorite.command.trimmed.isEmpty)

                Button {
                    guard !model.isReadOnly(model.activeContext?.name) else { return }
                    model.copy(favorite.command)
                    copied = true
                    model.openTerminal()
                } label: {
                    Label(studioText("复制并打开终端"), systemImage: "terminal")
                }
                .buttonStyle(.bordered)
                .disabled(favorite.command.trimmed.isEmpty || model.isReadOnly(model.activeContext?.name))

                Spacer()
                if isSaved {
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(studioText("删除自定义命令"))
                    .confirmationDialog(studioText("删除这条命令？"), isPresented: $confirmingDelete) {
                        Button(studioText("删除"), role: .destructive) {
                            if model.deleteFavorite(favorite.id) { back() }
                        }
                    }
                }
            }
            if copied {
                Text(model.terminalIssue ?? studioText("命令已复制。到终端粘贴，可先编辑再执行。"))
                    .font(.system(size: 11)).foregroundStyle(model.terminalIssue == nil ? palette.muted : palette.warning)
                    .transition(PanelMotion.transition(reduceMotion))
            }
            if let issue = model.storageIssue {
                Text(issue).font(.system(size: 11)).foregroundStyle(palette.warning)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .animation(PanelMotion.feedback(reduceMotion), value: copied)
    }
}

private struct CommandEditorHeading: View {
    let title: String
    let back: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: back) {
                Label(studioText("命令"), systemImage: "chevron.left")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WorkbenchPalette(scheme: scheme).ink)
            }
            .buttonStyle(.plain)
            Text(title).font(.system(size: 17, weight: .semibold))
        }
    }
}
