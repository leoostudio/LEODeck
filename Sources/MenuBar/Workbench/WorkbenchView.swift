import AppKit
import SwiftUI

struct WorkbenchView: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var maintenance: MaintenanceSessions
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let saveYAMLFile: (String, @escaping (URL?) -> Void) -> Void
    let openSettings: () -> Void
    let openToolsSettings: () -> Void
    var openDesktop: (() -> Void)? = nil
    var editQuickActions: (() -> Void)? = nil
    var openSessions: (() -> Void)? = nil
    var openMaintenance: ((CommandPreset, KubernetesResource, MaintenanceInput, KubernetesLookupScope) -> Void)? = nil
    var openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editor: Editor?
    @State private var namespace = ""
    @State private var quickDraft: QuickActionLayout?
    @State private var commandGroup = CommandGroup.kubernetes

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var muted: Color { palette.muted }

    private enum CommandGroup: CaseIterable, Identifiable {
        case kubernetes, local, favorites

        var id: Self { self }

        var title: String {
            switch self {
            case .kubernetes: "Kubernetes"
            case .local: studioText("本机")
            case .favorites: studioText("我的命令")
            }
        }
    }

    private enum Editor {
        case configuration
        case terminal(CommandPreset, QuickActionItem?)
        case favorite(SavedCommand)
    }

    private enum Screen: Hashable {
        case configuration
        case page(WorkbenchPage)
        case output(UUID)
        case terminal(CommandPreset, UUID?)
        case favorite(UUID)
    }

    private var screen: Screen {
        guard model.page != .environment else { return .page(model.page) }
        if let output = model.output { return .output(output.id) }
        switch editor {
        case .configuration: return .configuration
        case .terminal(let action, let shortcut): return .terminal(action, shortcut?.id)
        case .favorite(let favorite): return .favorite(favorite.id)
        case nil: return .page(model.page)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(palette.border)
            ZStack(alignment: .top) {
                content
                    .id(screen)
                    .transition(PanelMotion.transition(reduceMotion))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .animation(PanelMotion.page(reduceMotion), value: screen)
            Divider().overlay(palette.border)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(palette.border).allowsHitTesting(false) }
        .foregroundStyle(palette.ink)
        .animation(PanelMotion.page(reduceMotion), value: scheme)
        .onChange(of: model.page) {
            editor = nil
            quickDraft = nil
        }
        .onChange(of: model.panelVisible) { _, visible in
            if !visible { quickDraft = nil }
        }
        .onChange(of: model.kubernetesLookupScope) { model.refreshOutputAfterScopeChange() }
        .onChange(of: model.output?.id) { _, id in
            if id != nil { editor = nil }
        }
    }

    @ViewBuilder private var content: some View {
        if model.page != .environment, let output = model.output {
            CommandResultsView(output: output, model: model, back: closeEditor)
        } else if model.page != .environment, let editor {
            editorView(editor)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    switch model.page {
                    case .quick: quickPage
                    case .environment: environmentPage
                    case .commands: commandsPage
                    }
                    if let issue = model.storageIssue {
                        message(studioText("保存失败"), detail: issue, icon: "exclamationmark.triangle")
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(model.page == .environment ? .never : .automatic)
        }
    }

    private var header: some View {
        VStack(spacing: 13) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: DeckBrand.name)
                        .font(.system(size: 18, weight: .semibold))
                    Text(verbatim: DeckBrand.credit)
                        .font(.system(size: 10))
                        .foregroundStyle(palette.muted)
                }
                Spacer()
                Group {
                    if model.refreshing {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(studioText("正在重新检测"))
                    } else {
                        iconButton("arrow.clockwise", label: studioText("重新检测本机环境")) {
                            Task { await model.refresh() }
                        }
                    }
                }
                .frame(width: 30, height: 28)
                Button(action: openSettings) {
                    Label(studioText("设置…"), systemImage: "gearshape")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(muted)
                        .padding(.horizontal, 7)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelPressStyle())
                .accessibilityIdentifier("quickOpenSettings")
            }

            PanelTabs(items: WorkbenchPage.allCases, active: model.page,
                      title: \.title, icon: \.symbol, select: selectPage)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(studioText("快操作导航"))
                .accessibilityIdentifier("quickNavigation")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 11)
    }

    private func selectPage(_ page: WorkbenchPage) {
        editor = nil
        quickDraft = nil
        model.navigate(to: page)
    }

    private var contextTitle: String? {
        model.activeContext.map { model.contextAlias(for: $0) ?? $0.label }
    }

    private var contextRow: some View {
        menuRow("Context", icon: "server.rack", value: contextTitle ?? studioText("选择 Context"),
                identifier: "quickContext", detail: model.activeContext?.name) {
            choice(studioText("跟随 kubeconfig"), selected: model.preferences.contextName == nil) {
                model.selectContext(nil)
                namespace = ""
            }
            Divider()
            ForEach(model.contexts) { context in
                choice(context.name, selected: model.preferences.contextName == context.name && model.activeContext == context) {
                    model.selectContext(context)
                    namespace = ""
                }
            }
            if model.contexts.isEmpty { Text(studioText("未找到 context")) }
        }
    }

    private var namespaceRow: some View {
        let current = model.menuBarNamespacePresentation
        let value = current?.name ?? studioText("请先选择 Context")
        let help = current.map { [$0.help, model.namespaceIssue].compactMap { $0 }.joined(separator: "\n") } ?? value
        return scopeRow("Namespace", icon: "square.stack.3d.up") {
            NativeMenuButton(makeMenu: { model.makeMenuBarNamespaceMenu { namespace = "" } },
                             accessibilityLabel: "Namespace", accessibilityIdentifier: "quickNamespace", help: help) {
                Text(value).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12, weight: .medium))
            .frame(maxWidth: 227, alignment: .trailing)
            .disabled(model.activeContext == nil)
        }
    }

    @ViewBuilder private var quickPage: some View {
        if let quickDraft {
            inlineQuickEditor(quickDraft)
        } else {
            quickGrid
        }
    }

    private var quickGrid: some View {
        let groups = model.quickActions.groups
        return VStack(alignment: .leading, spacing: 12) {
            if !groups.contains(where: { !$0.items.isEmpty }) {
                Text(studioText("快操作首页还没有项目。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            QuickActionGrid(layout: model.quickActions) { item in
                commandTile(item.action.title(in: model), icon: item.action.decoration.icon,
                            indicator: item.action.indicator) { openShortcut(item) }
                    .disabled(!shortcutAvailable(item.action))
            }
        }
        .accessibilityIdentifier("quickHome")
    }

    private var quickFooter: some View {
        VStack(spacing: 6) {
            if maintenance.activeCount > 0, let openSessions {
                Button(action: openSessions) {
                    Label(studioText("活动转发（\(maintenance.activeCount)）"), systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(.link)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 11) {
                if let openDesktop {
                    Button(studioText("打开工作台"), action: openDesktop).buttonStyle(.link)
                }
                Spacer(minLength: 0)
                if quickDraft == nil {
                    Button(studioText("编辑快操作…")) { quickDraft = model.quickActions }
                        .buttonStyle(.link).accessibilityIdentifier("quickEditLayout")
                } else {
                    Button(studioText("取消")) { quickDraft = nil }.buttonStyle(.link)
                    Button(studioText("应用")) {
                        if let quickDraft, model.saveQuickActions(quickDraft) { self.quickDraft = nil }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("quickInlineApply")
                }
                Menu {
                    if let editQuickActions {
                        Button(studioText("编辑完整布局…"), action: editQuickActions)
                    }
                    Button(studioText("退出 \(DeckBrand.name)")) { NSApplication.shared.terminate(nil) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(studioText("更多操作"))
            }
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func inlineQuickEditor(_ layout: QuickActionLayout) -> some View {
        let pinned = Set(layout.groups.flatMap(\.items).map(\.action))
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(layout.groups) { group in
                sectionTitle(group.title)
                ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                    let name = item.action.title(in: model)
                    HStack(spacing: 8) {
                        Label(name, systemImage: item.action.decoration.icon)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            editItems(in: group.id) { $0.swapAt(index, index - 1) }
                        } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0).accessibilityLabel(studioText("上移 \(name)"))
                        Button {
                            editItems(in: group.id) { $0.swapAt(index, index + 1) }
                        } label: { Image(systemName: "chevron.down") }
                        .disabled(index == group.items.count - 1).accessibilityLabel(studioText("下移 \(name)"))
                        Button {
                            editItems(in: group.id) { $0.removeAll { $0.id == item.id } }
                        } label: { Image(systemName: "minus.circle") }
                        .accessibilityLabel(studioText("移除 \(name)"))
                    }
                    .buttonStyle(.borderless)
                }
            }
            Menu(studioText("固定操作…")) {
                ForEach(QuickActionCategory.allCases) { category in
                    let items = category == .favorites ? model.preferences.favorites.map { QuickAction.favorite($0.id) } : category.builtIns
                    let available = items.filter { !pinned.contains($0) }
                    if !available.isEmpty {
                        Menu(category.title) {
                            ForEach(available, id: \.self) { action in
                                Button(action.title(in: model)) {
                                    guard var next = quickDraft else { return }
                                    if next.groups.isEmpty { next.groups = [QuickActionGroup(defaultTitle: "排障")] }
                                    next.groups[0].items.append(QuickActionItem(action: action))
                                    quickDraft = next
                                }
                            }
                        }
                    }
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("quickInlineEditor")
    }

    private func editItems(in group: UUID, _ update: (inout [QuickActionItem]) -> Void) {
        guard var layout = quickDraft, let index = layout.groups.firstIndex(where: { $0.id == group }) else { return }
        update(&layout.groups[index].items)
        quickDraft = layout
    }

    private func shortcutAvailable(_ action: QuickAction) -> Bool {
        switch action {
        case .query(let query): model.command(for: query) != nil
        case .preset(.login): model.awsLoginCommand(for: model.activeContext) != nil
        case .preset(let preset):
            model.kubernetesLookupScope != nil
                && (!model.isReadOnly(model.activeContext?.name) || preset.runsInApp || preset == .k9s)
        case .favorite(let id): model.preferences.favorites.contains { $0.id == id }
        case .configuration: true
        case .sessions: openSessions != nil
        }
    }

    private func openShortcut(_ item: QuickActionItem) {
        switch item.action {
        case .query(let query): model.run(query)
        case .preset(let preset): editor = .terminal(preset, item)
        case .favorite(let id):
            if let favorite = model.preferences.favorites.first(where: { $0.id == id }) { editor = .favorite(favorite) }
        case .configuration: editor = .configuration
        case .sessions: openSessions?()
        }
    }

    private var environmentPage: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Kubernetes")
                PanelCard {
                    contextRow
                    rowDivider
                    namespaceRow
                    if model.activeContext != nil {
                        rowDivider
                        HStack(spacing: 8) {
                            TextField(studioText("手动输入 namespace"), text: $namespace)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .onSubmit(applyNamespace)
                                .accessibilityLabel(studioText("手动输入 namespace"))
                            Button(studioText("应用"), action: applyNamespace)
                                .buttonStyle(.bordered).controlSize(.small).disabled(!namespaceValid)
                            if model.loadingNamespaces {
                                ProgressView().controlSize(.small).frame(width: 29)
                            } else if model.kubernetesLookupScope != nil {
                                iconButton("list.bullet", label: studioText("从集群读取 namespaces")) {
                                    Task { await model.refreshNamespaces() }
                                }
                            }
                        }
                        .padding(.horizontal, 11).padding(.vertical, 7)
                    }
                }

                if let context = model.activeContext, context.label != context.name {
                    Text(context.name).font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(muted)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(context.name)
                }
                if let issue = model.kubeconfigIssue {
                    message(studioText("读取 kubeconfig"), detail: issue, icon: "exclamationmark.triangle")
                } else if model.kubeconfigTrustRequest(for: model.activeContext?.name) != nil {
                    message(studioText("需要确认 kubeconfig 信任"),
                            detail: studioText("在工具设置中核对配置来源，再允许此 Context 连接。"),
                            icon: "exclamationmark.triangle")
                    Button(studioText("打开工具设置"), action: openToolsSettings)
                        .buttonStyle(.bordered).controlSize(.small)
                } else if model.contexts.isEmpty && !model.refreshing {
                    Text(studioText("kubeconfig 中还没有 context。可在设置中指定配置文件。"))
                        .font(.system(size: 11)).foregroundStyle(muted)
                } else if model.preferences.contextName != nil && model.activeContext == nil && !model.refreshing {
                    Text(studioText("当前 kubeconfig 中找不到已选 context。请重新选择。"))
                        .font(.system(size: 11)).foregroundStyle(palette.warning)
                }
                if let issue = model.namespaceIssue {
                    message(studioText("无法列出 namespaces"), detail: issue, icon: "exclamationmark.triangle")
                }
            }

            if let context = model.activeContext, let authentication = model.activeAWSAuthentication {
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle(studioText("EKS 集成"))
                    PanelCard {
                        menuRow("AWS Profile", icon: authentication.pinnedProfile == nil ? "person.crop.rectangle" : "lock",
                                value: authentication.label) {
                            AWSContextProfileOptions(model: model, context: context, authentication: authentication)
                        }
                    }
                    if model.awsExecutable == nil {
                        Text(studioText("未找到 AWS CLI。可在设置中指定路径。"))
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                }
            }
        }
        .task(id: model.kubernetesLookupScope?.connection) { await model.refreshNamespaces() }
        .task(id: model.activeAWSAuthentication != nil) {
            guard model.activeAWSAuthentication != nil else { return }
            await CommandHistory.$source.withValue(.backgroundRefresh) { await model.refreshAWSProfiles() }
        }
    }

    private var commandsPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelTabs(items: CommandGroup.allCases, active: commandGroup, title: \.title, icon: nil, prominent: false) {
                commandGroup = $0
            }

            switch commandGroup {
            case .kubernetes:
                commandTile(studioText("配置管理"), icon: "square.stack", indicator: "chevron.right") {
                    editor = .configuration
                }
                commandSection(studioText("资源与指标")) {
                    queryTiles([.pods, .deployments, .services, .ingress, .autoscalers, .claims, .nodes, .podMetrics, .nodeMetrics])
                }
                commandSection(studioText("排障")) {
                    queryTiles([.events, .warnings])
                    presetTiles([.describePod, .previousLogs, .logs, .shell, .forward, .k9s])
                    if let openSessions {
                        let count = maintenance.activeCount > 0 ? " (\(maintenance.activeCount))" : ""
                        commandTile(studioText("打开桌面日志与会话") + count, icon: "rectangle.bottomthird.inset.filled",
                                    indicator: "arrow.up.right", action: openSessions)
                    }
                }
                commandSection(studioText("发布与维护")) {
                    presetTiles([.rolloutStatus, .rolloutHistory, .restart, .rollback, .scale])
                }
            case .local:
                commandSection(studioText("本机")) { queryTiles([.containers, .ports]) }
                if model.activeAWSAuthentication != nil {
                    commandSection(studioText("EKS 集成")) {
                        queryTiles([.identity])
                        presetTiles([.login])
                    }
                }
            case .favorites:
                favorites
            }
        }
    }

    private func commandSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(title)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7, content: content)
        }
    }

    private func queryTiles(_ queries: [Query]) -> some View {
        ForEach(queries) { query in
            commandTile(query.title, icon: query.icon, indicator: "arrow.right") { model.run(query) }
                .disabled(model.command(for: query) == nil)
                .help(queryHelp(query))
        }
    }

    private func presetTiles(_ presets: [CommandPreset]) -> some View {
        ForEach(presets) { preset in
            let help: String = if shortcutAvailable(.preset(preset)) { preset.title }
            else if model.kubeconfigTrustRequest(for: model.activeContext?.name) != nil { studioText("需要确认 kubeconfig 信任") }
            else if model.kubernetesLookupScope == nil { studioText("先配置 kubectl 和 context") }
            else { studioText("只读模式") }
            commandTile(preset.title, icon: preset.icon, indicator: "chevron.right") {
                editor = .terminal(preset, nil)
            }
            .disabled(!shortcutAvailable(.preset(preset)))
            .help(help)
        }
    }

    private var favorites: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(studioText("收藏"))
                Spacer()
                iconButton("plus", label: studioText("添加自定义命令")) {
                    editor = .favorite(SavedCommand(title: "", command: ""))
                }
            }
            if model.preferences.favorites.isEmpty {
                Text(studioText("添加常用脚本或命令，随时复制到终端。"))
                    .font(.system(size: 11)).foregroundStyle(muted)
            } else {
                ForEach(model.preferences.favorites) { favorite in
                    commandTile(favorite.title, icon: "bookmark", indicator: "chevron.right") {
                        editor = .favorite(favorite)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func editorView(_ editor: Editor) -> some View {
        switch editor {
        case .configuration:
            KubernetesConfigurationList(model: model, chooseFile: chooseFile, saveYAMLFile: saveYAMLFile, back: closeEditor)
        case .terminal(let action, let shortcut):
            PresetEditor(
                action: action,
                model: model,
                back: closeEditor,
                shortcut: shortcut,
                openMaintenance: openMaintenance,
                openDesktopLog: openDesktopLog
            )
        case .favorite(let favorite):
            FavoriteEditor(
                favorite: favorite,
                isSaved: model.preferences.favorites.contains { $0.id == favorite.id },
                model: model,
                back: closeEditor
            )
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if model.page == .quick, model.output == nil, editor == nil {
                quickFooter
            } else {
                HStack(spacing: 8) {
                    if let openDesktop {
                        Button(studioText("打开工作台"), action: openDesktop).buttonStyle(.link)
                    }
                    Spacer()
                    Menu {
                        Button(studioText("退出 \(DeckBrand.name)")) { NSApplication.shared.terminate(nil) }
                            .keyboardShortcut("q", modifiers: .command)
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(studioText("更多操作"))
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            Divider().overlay(palette.border)
            scopeSummary
        }
    }

    private var scopeSummary: some View {
        let context = model.activeContext
        let readOnly = model.isReadOnly(context?.name)
        let contextAndNamespace = [context?.name, model.activeNamespace].compactMap { $0 }.joined(separator: " / ")
        let scope = context == nil ? studioText("未选择 Context") : contextAndNamespace
        let status = readOnly ? " · " + studioText("只读模式") : ""
        let help = [scope + status, model.activeMenuBarNamespace?.source.helpLine].compactMap { $0 }.joined(separator: "\n")
        return Button { selectPage(.environment) } label: {
            HStack(spacing: 7) {
                Image(systemName: "server.rack").frame(width: 15)
                Text(contextTitle ?? studioText("未选择 Context"))
                    .lineLimit(1).truncationMode(.middle)
                if let namespace = model.activeNamespace {
                    Text("/")
                    Text(namespace)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 115, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                }
                if readOnly {
                    Label(studioText("只读模式"), systemImage: "lock")
                        .lineLimit(1).fixedSize()
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(muted)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(studioText("当前环境"))
        .accessibilityValue(help)
        .accessibilityIdentifier("quickScopeSummary")
        .help(help)
    }

    private var namespaceValid: Bool {
        let value = namespace.trimmed
        return value.count <= 63 && value.range(
            of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", options: .regularExpression
        ) != nil
    }

    private func applyNamespace() {
        guard namespaceValid else { return }
        model.selectNamespace(namespace.trimmed)
        namespace = ""
    }

    private func closeEditor() {
        editor = nil
        model.dismissOutput()
    }

    private func queryHelp(_ query: Query) -> String {
        if model.command(for: query) != nil { return query.title }
        if query.kubernetesArguments != nil { return studioText("先配置 kubectl 和 context") }
        if query == .identity { return studioText("需要 AWS CLI") }
        if query == .containers { return studioText("需要 Docker CLI") }
        return studioText("找不到执行此操作所需的工具")
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(muted)
            .accessibilityAddTraits(.isHeader)
    }

    private var rowDivider: some View {
        Rectangle().fill(palette.border).frame(height: 1).padding(.horizontal, 11)
    }

    private func menuRow<Content: View>(
        _ title: String, icon: String, value: String, identifier: String? = nil, detail: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        scopeRow(title, icon: icon) {
            Menu(content: content) {
                Text(value)
                    .lineLimit(1).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .font(.system(size: 12, weight: .medium))
            .frame(maxWidth: 227, alignment: .trailing)
            .accessibilityLabel(title)
            .accessibilityValue(detail ?? value)
            .accessibilityIdentifier(identifier ?? title)
            .help(detail ?? value)
        }
    }

    private func scopeRow<Content: View>(_ title: String, icon: String, @ViewBuilder control: () -> Content) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(muted)
                .frame(width: 17)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 12, weight: .medium))
            Spacer(minLength: 9)
            control()
        }
        .padding(.horizontal, 11)
        .frame(height: 39)
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func iconButton(
        _ icon: String, label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(muted)
                .frame(width: 30, height: 28)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(label)
        .help(label)
    }

    private func commandTile(
        _ title: String, icon: String, indicator: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            QuickActionTileLabel(title: title, icon: icon, indicator: indicator)
        }
        .buttonStyle(PanelPressStyle())
    }

    private func message(_ title: String, detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warning)
            Text(detail.prefix(900) + "").font(.system(size: 11)).foregroundStyle(muted)
                .textSelection(.enabled)
        }
    }
}

extension WorkbenchModel {
    func makeMenuBarNamespaceMenu(onSelection: @escaping () -> Void = {}) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let context = activeContext, let current = menuBarNamespacePresentation else { return menu }
        menu.addNamespaceHeader(current)
        let scope = contextScope(for: context)
        let defaultName = menuBarDefaultNamespace
        let target = defaultName.flatMap { name in
            let alias = preferences.namespaceAlias(for: name, in: scope)
            return name == current.name ? nil : NamespacePresentation(name: name, alias: alias, source: nil).title
        }
        let reset = NativeMenuActionItem(NamespacePresentation.resetTitle(target: target)) {
            self.selectNamespace(nil)
            onSelection()
        }
        reset.setScopeAppearance(preferences.namespaceAppearance(for: defaultName, in: scope), defaultIcon: .grid)
        menu.addItem(reset)
        menu.addItem(.separator())
        let choices = Set(namespaceChoices).union(preferences.styledNamespaceNames(in: scope))
        for name in choices.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let item = NativeMenuActionItem(name, checked: current.name == name) {
                self.selectNamespace(name)
                onSelection()
            }
            item.setScopeAppearance(preferences.namespaceAppearance(for: name, in: scope), defaultIcon: .grid)
            menu.addItem(item)
        }
        return menu
    }
}

struct CodeBox: View {
    let text: String
    let panel: Color

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Text(verbatim: text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 8))
    }
}
