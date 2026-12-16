import AppKit
import SwiftUI

struct WorkbenchView: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var maintenance: MaintenanceSessions
    @ObservedObject var betaPreferences: DesktopBetaPreferences
    let editorSession: StudioEditorSession
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let saveYAMLFile: (String, @escaping (URL?) -> Void) -> Void
    let openSettings: () -> Void
    let openToolsSettings: () -> Void
    let openMenuBarSettings: () -> Void
    let openEnvironmentSettings: () -> Void
    let health: HealthMonitor
    let openMonitoringSettings: () -> Void
    var openDesktop: (() -> Void)? = nil
    var openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)? = nil
    var chooseMaintenanceTarget: ((MenuBarMaintenanceChoice) -> Void)? = nil
    var openCommandHistory: (() -> Void)? = nil
    var editQuickActions: (() -> Void)? = nil
    var openSessions: (() -> Void)? = nil
    var openMaintenance: ((CommandPreset, KubernetesResource, MaintenanceInput, KubernetesLookupScope) -> Void)? = nil
    var openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editor: Editor?
    @State private var configurationActivity = ConfigurationEditorActivity()
    @State private var configurationSessionID = UUID()
    @State private var pendingNavigation: (() -> Void)?
    @State private var namespace = ""
    @State private var quickDraft: QuickActionLayout?
    @State private var quickBaseline: QuickActionLayout?
    @State private var commandGroup = CommandGroup.kubernetes
    @State private var commandSearch = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var namespaceFocused: Bool

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var muted: Color { palette.muted }

    private enum CommandGroup: CaseIterable, Identifiable {
        case kubernetes, local, favorites

        var id: Self { self }

        var title: String {
            switch self {
            case .kubernetes: "Kubernetes"
            case .local: studioText("本机与 AWS")
            case .favorites: studioText("我的命令")
            }
        }
    }

    private enum Editor {
        case configuration
        case terminal(CommandPreset, QuickActionItem?)
        case favorite(SavedCommand)
    }

    private struct NamespaceLookup: Equatable {
        let connection: KubernetesConnection?
        let visible: Bool
    }

    private enum Screen: Hashable {
        case configuration
        case page(WorkbenchPage)
        case output(UUID)
        case terminal(CommandPreset, UUID?)
        case favorite(UUID)
    }

    private var screen: Screen {
        if configurationActivity.protected { return .configuration }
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
        .disabled(pendingNavigation != nil)
        .overlay {
            if let action = pendingNavigation {
                ConfigurationDiscardPrompt(cancel: { pendingNavigation = nil }) {
                    pendingNavigation = nil
                    guard !configurationActivity.busy else { return }
                    closeEditor()
                    action()
                }
            }
        }
        .onChange(of: configurationActivity.protected) {
            editorSession.protect(configurationSessionID, active: configurationActivity.protected)
        }
        .onChange(of: model.page) {
            if !configurationActivity.protected { editor = nil }
            quickDraft = nil
        }
        .onChange(of: model.panelVisible) { _, visible in
            if !visible {
                quickDraft = nil
                pendingNavigation = nil
                commandSearch = ""
            }
        }
        .onChange(of: model.kubernetesLookupScope) {
            pendingNavigation = nil
            model.refreshOutputAfterScopeChange()
        }
        .onChange(of: model.output?.id) { _, id in
            if id != nil && !configurationActivity.protected { editor = nil }
        }
        .task(id: NamespaceLookup(connection: model.kubernetesLookupScope?.connection, visible: model.panelVisible)) {
            if model.panelVisible, model.kubernetesLookupScope != nil { await model.refreshNamespaces() }
        }
    }

    @ViewBuilder private var content: some View {
        if model.page != .environment, let output = model.output, !configurationActivity.protected {
            CommandResultsView(output: output, model: model, back: closeEditor)
        } else if let editor, model.page != .environment || configurationActivity.protected {
            editorView(editor)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch model.page {
                    case .health, .alerts: healthPage
                    case .environment: environmentPage
                    case .commands:
                        if let quickDraft { inlineQuickEditor(quickDraft) }
                        else { commandsPage }
                    }
                    if let issue = model.storageIssue {
                        message(studioText("保存失败"), detail: issue, icon: "exclamationmark.triangle")
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(model.page == .environment ? .never : .automatic)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(nsImage: DeckBrand.statusIcon)
                    .renderingMode(.template)
                    .accessibilityHidden(true)
                Text(verbatim: DeckBrand.name).font(.system(size: 17, weight: .semibold))
                Spacer()
                if model.panelVisible, let scope = model.kubernetesLookupScope {
                    MenuBarMonitoringStatus(health: health, scope: scope, settings: openMonitoringSettings)
                }
                if model.refreshing {
                    ProgressView().controlSize(.small).frame(width: 30, height: 28)
                        .accessibilityLabel(studioText("正在重新检测"))
                } else {
                    iconButton("arrow.clockwise", label: studioText("刷新环境和健康状态")) {
                        Task {
                            let scope = model.kubernetesLookupScope
                            await model.refresh()
                            if model.kubernetesLookupScope == scope, health.scope == scope {
                                health.refresh()
                            }
                        }
                    }
                }
                iconButton("gearshape", label: studioText("监控与通知"), action: openMonitoringSettings)
                    .accessibilityIdentifier("quickOpenSettings")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.monitoringSettings) }
                    #endif
            }
            HStack(spacing: 6) {
                contextControl
                namespaceControl
            }
            if model.kubernetesLookupScope == nil || model.activeAWSAuthentication != nil ||
                model.isReadOnly(model.activeContext?.name) || model.namespaceDiagnosis == .authentication {
                scopeStatus
            }
            if model.panelVisible {
                MenuBarHealthTabs(health: health, scope: model.kubernetesLookupScope, page: model.page, select: selectPage)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(studioText("菜单栏导航"))
                    .accessibilityIdentifier("quickNavigation")
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 9).padding(.bottom, 8)
    }

    private var contextControl: some View {
        let current = model.activeContext
        let appearance = current.map { model.preferences.contextAppearance(in: model.contextScope(for: $0)) }
        let value = current.map { model.contextAlias(for: $0) ?? $0.label } ?? studioText("选择 Context")
        return scopeControl("Context", value: value, appearance: appearance ?? .init(), defaultIcon: .server,
                            id: "quickContext", help: current?.name) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(NativeMenuActionItem(studioText("跟随 kubeconfig"), checked: model.preferences.contextName == nil) {
                requestNavigation {
                    model.selectContext(nil)
                    namespace = ""
                }
            })
            if !model.contexts.isEmpty { menu.addItem(.separator()) }
            for context in model.contexts {
                let alias = model.contextAlias(for: context)
                let title = alias.map { $0 == context.name ? $0 : $0 + " · " + context.name } ?? context.name
                let checked = model.activeContext == context && model.preferences.contextName != nil
                let item = NativeMenuActionItem(title, checked: checked) {
                    guard context != model.activeContext || model.preferences.contextName == nil else { return }
                    requestNavigation {
                        model.selectContext(context)
                        namespace = ""
                    }
                }
                item.setScopeAppearance(model.preferences.contextAppearance(in: model.contextScope(for: context)), defaultIcon: .server)
                menu.addItem(item)
            }
            menu.addItem(.separator())
            menu.addItem(NativeMenuActionItem(studioText("环境详情…")) { selectPage(.environment) })
            menu.addItem(NativeMenuActionItem(studioText("环境设置…"), perform: openEnvironmentSettings))
            menu.addItem(NativeMenuActionItem(studioText("集群连接…"), perform: openToolsSettings))
            return menu
        }
    }

    private var namespaceControl: some View {
        let current = model.menuBarNamespacePresentation
        let value = current?.title ?? studioText("请先选择 Context")
        let appearance = model.activeContext.map {
            model.preferences.namespaceAppearance(for: current?.name, in: model.contextScope(for: $0))
        }
        return scopeControl("Namespace", value: value, appearance: appearance ?? .init(), defaultIcon: .grid,
                            id: "quickNamespace", help: current?.help) {
            let menu = model.makeMenuBarNamespaceMenu { name in
                guard name != model.activeNamespace else { return }
                requestNavigation {
                    model.selectNamespace(name)
                    namespace = ""
                }
            }
            menu.addItem(.separator())
            menu.addItem(NativeMenuActionItem(studioText("从集群读取 namespaces"), enabled: !model.loadingNamespaces && model.kubernetesLookupScope != nil) {
                Task { await model.refreshNamespaces() }
            })
            menu.addItem(NativeMenuActionItem(studioText("手动输入 namespace…")) {
                selectPage(.environment)
                namespaceFocused = true
            })
            return menu
        }
        .disabled(model.activeContext == nil)
    }

    private func scopeControl(_ title: String, value: String, appearance: DesktopScopeAppearance,
                              defaultIcon: DesktopScopeIcon, id: String, help: String?, makeMenu: @escaping () -> NSMenu) -> some View {
        let tint = appearance.color?.foreground
        let detail = appearance.color.map { (help ?? value) + "\n" + studioText("环境颜色：\($0.title)") } ?? help
        let shape = RoundedRectangle(cornerRadius: 7)
        return NativeMenuButton(makeMenu: makeMenu, accessibilityLabel: title, accessibilityIdentifier: id, help: detail) {
            HStack(spacing: 7) {
                Image(systemName: (appearance.icon ?? defaultIcon).rawValue)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(tint ?? muted).font(.system(size: 13))
                Text(value).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8).frame(height: 36)
        }
        .padding(.trailing, 8)
        .background {
            shape.fill(palette.well)
            if let tint {
                shape.fill(tint.opacity(scheme == .dark ? 0.15 : 0.10))
                shape.strokeBorder(tint.opacity(scheme == .dark ? 0.40 : 0.34))
            }
        }
    }

    private var scopeStatus: some View {
        let current = model.activeContext
        let trustRequired = model.kubeconfigTrustRequest(for: current?.name) != nil
        let readOnly = model.isReadOnly(current?.name)
        let scopeReady = model.kubernetesLookupScope != nil
        let needsCredentials = scopeReady && model.namespaceDiagnosis == .authentication
        let name = if trustRequired { studioText("需要确认 kubeconfig 信任") }
            else if !scopeReady { studioText("未连接") }
            else if needsCredentials { studioText("认证待处理") }
            else if readOnly { studioText("只读模式") }
            else { studioText("已配置") }
        let symbol = !scopeReady || needsCredentials ? "exclamationmark.circle" : readOnly ? "lock" : "checkmark.circle"
        return HStack(spacing: 6) {
            Label {
                Text(name).foregroundStyle(!scopeReady || needsCredentials ? palette.warning : readOnly ? palette.muted : palette.positive)
            } icon: {
                Image(systemName: symbol).foregroundStyle(muted)
            }
            .lineLimit(1)
            .help(needsCredentials ? model.namespaceIssue ?? name : name)
            if let auth = model.activeAWSAuthentication {
                Divider().frame(height: 10)
                Text("AWS · " + auth.label).foregroundStyle(muted).lineLimit(1).truncationMode(.middle).help(auth.label)
                Button(studioText("SSO 登录")) { openShortcut(.init(action: .preset(.login))) }
                    .buttonStyle(.link).disabled(model.awsLoginCommand(for: current) == nil)
            }
            Spacer(minLength: 0)
            if !scopeReady {
                Button(studioText("集群连接…"), action: openToolsSettings).buttonStyle(.link)
            }
        }
        .font(.caption2)
        .accessibilityIdentifier("quickScopeStatus")
    }

    private func requestNavigation(_ action: @escaping () -> Void) {
        guard !configurationActivity.busy else { return }
        if configurationActivity.hasChanges || (quickDraft != nil && quickDraft != quickBaseline) {
            pendingNavigation = {
                quickDraft = nil
                action()
            }
        }
        else { action() }
    }

    private func selectPage(_ page: WorkbenchPage) {
        requestNavigation {
            editor = nil
            quickDraft = nil
            model.navigate(to: page)
            if page == .commands { searchFocused = true }
        }
    }

    @ViewBuilder private var healthPage: some View {
        if model.panelVisible {
            if let scope = model.kubernetesLookupScope {
                MenuBarHealthView(health: health, scope: scope, page: model.page, select: selectPage,
                                  openSettings: openMonitoringSettings, openResource: openResource,
                                  clusterEnabled: clusterRoutesAvailable, openLog: openDesktopLog) {
                    let items = Array(model.quickActions.groups.flatMap(\.items).prefix(4))
                    HStack {
                        sectionTitle(studioText("常用操作"))
                        Spacer()
                        Button(studioText("全部命令")) { selectPage(.commands) }.buttonStyle(.link)
                    }
                    if !items.isEmpty {
                        QuickActionGrid(layout: QuickActionLayout(columns: model.quickActions.columns,
                            groups: [QuickActionGroup(items: items)]), showsGroupTitles: false, tile: actionTile)
                    }
                }
                .id(scope)
            } else if model.refreshing {
                ProgressView().controlSize(.small)
            } else {
                environmentPage
                if model.kubeconfigTrustRequest(for: model.activeContext?.name) == nil {
                    Button(studioText("打开集群连接"), action: openToolsSettings).buttonStyle(.bordered)
                }
            }
        }
    }

    private var quickGrid: some View {
        let groups = model.quickActions.groups.filter { !$0.items.isEmpty }
        let usesDefaultHeading = groups.count == 1 && groups.first?.name.trimmed.isEmpty == true && groups.first?.defaultTitle == "排障"
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle(studioText("固定操作"))
                Spacer()
                Button(studioText("编辑")) {
                    quickBaseline = model.quickActions
                    quickDraft = model.quickActions
                }
                .buttonStyle(.link).accessibilityIdentifier("quickEditLayout")
            }
            if !groups.isEmpty {
                QuickActionGrid(layout: model.quickActions, showsGroupTitles: !usesDefaultHeading) { item in
                    actionTile(item)
                }
            }
        }
        .accessibilityIdentifier("quickHome")
    }

    private func inlineQuickEditor(_ layout: QuickActionLayout) -> some View {
        let pinned = Set(layout.groups.flatMap(\.items).map(\.action))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(studioText("固定操作"))
                Spacer()
                if let editQuickActions {
                    Button(studioText("编辑完整布局…")) { requestNavigation(editQuickActions) }
                        .buttonStyle(.link)
                }
            }
            if quickBaseline != model.quickActions {
                Text(studioText("布局已在其他位置更新。取消当前修改后可载入最新布局。"))
                    .font(.caption).foregroundStyle(palette.warning)
            }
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
        guard shortcutAvailable(item.action) else { return }
        if configurationActivity.protected {
            requestNavigation { openShortcut(item) }
            return
        }
        switch item.action {
        case .query(let query):
            if let route = desktopRoute(for: query), let scope = model.kubernetesLookupScope { openResource?(route, scope) }
            else { model.run(query) }
        case .preset(let preset):
            if MaintenanceAction(preset) != nil, item.destination != .terminal,
               let chooseMaintenanceTarget, let scope = model.kubernetesLookupScope, !model.isReadOnly(scope.connection) {
                chooseMaintenanceTarget(.init(preset: preset, scope: scope, localPort: item.localPort))
            } else { editor = .terminal(preset, item) }
        case .favorite(let id):
            if let favorite = model.preferences.favorites.first(where: { $0.id == id }) { editor = .favorite(favorite) }
        case .configuration: editor = .configuration
        case .sessions: openSessions?()
        }
    }

    private var clusterRoutesAvailable: Bool { openResource != nil && betaPreferences.enabled.contains(.cluster) }

    private func desktopRoute(for query: Query) -> MenuBarResourceRoute? {
        guard openResource != nil, let route = MenuBarResourceRoute(query),
              route.kind.group.betaFeature.map({ betaPreferences.enabled.contains($0) }) ?? true else { return nil }
        return route
    }

    private func openResourceKind(_ kind: DesktopResourceKind) {
        guard let scope = model.kubernetesLookupScope else { return }
        openResource?(.init(kind: kind), scope)
    }

    private func resourceTile(_ kind: DesktopResourceKind) -> some View {
        commandTile(kind.clusterTitle, icon: kind.symbol, indicator: "arrow.up.right") { openResourceKind(kind) }
            .disabled(model.kubernetesLookupScope == nil)
            .accessibilityIdentifier("quickResource-" + kind.rawValue)
    }

    private func actionTile(_ item: QuickActionItem) -> some View {
        let action = item.action
        let desktop: Bool = switch action {
        case .query(let query): desktopRoute(for: query) != nil
        case .preset(let preset): MaintenanceAction(preset) != nil && item.destination != .terminal && chooseMaintenanceTarget != nil
        default: false
        }
        return commandTile(action.title(in: model), icon: action.decoration.icon,
                           indicator: desktop ? "arrow.up.right" : action.indicator) { openShortcut(item) }
            .disabled(!shortcutAvailable(action))
            .help(actionHelp(action))
    }

    private func actionHelp(_ action: QuickAction) -> String {
        if case .query(let query) = action { return queryHelp(query) }
        if shortcutAvailable(action) { return action.title(in: model) }
        if model.kubeconfigTrustRequest(for: model.activeContext?.name) != nil { return studioText("需要确认 kubeconfig 信任") }
        return model.kubernetesLookupScope == nil ? studioText("先配置 kubectl 和 context") : studioText("当前操作不可用")
    }

    private var environmentPage: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Kubernetes")
                PanelCard {
                    if model.activeContext != nil {
                        HStack(spacing: 8) {
                            TextField(studioText("手动输入 namespace"), text: $namespace)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .focused($namespaceFocused)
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
                            detail: studioText("请在集群连接中核对配置来源和凭据命令，再允许连接。"),
                            icon: "exclamationmark.triangle")
                    Button(studioText("打开集群连接"), action: openToolsSettings)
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
        .task(id: model.activeAWSAuthentication != nil) {
            guard model.activeAWSAuthentication != nil else { return }
            await CommandHistory.$source.withValue(.backgroundRefresh) { await model.refreshAWSProfiles() }
        }
    }

    private var categories: [QuickActionCategory] { [.resources, .troubleshooting, .maintenance, .local, .aws, .favorites] }

    private func categoryActions(_ category: QuickActionCategory) -> [QuickAction] {
        category == .favorites ? model.preferences.favorites.map { QuickAction.favorite($0.id) } : category.builtIns
    }

    private var searchResults: [QuickAction] {
        categories.flatMap(categoryActions).filter { MenuBarCommandSearch.matches(commandSearch, in: searchTerms($0)) }
    }

    private var matchesNamespaces: Bool {
        clusterRoutesAvailable && MenuBarCommandSearch.matches(commandSearch,
            in: ["Namespace", "namespaces", "ns", DesktopResourceKind.namespaces.clusterTitle])
    }

    private func searchTerms(_ action: QuickAction) -> [String] {
        let terms = [action.title(in: model), action.decoration.title]
        switch action {
        case .query(let query):
            let aliases: [String] = switch query {
            case .warnings: ["warnings", "alerts", "events", "告警", "警告"]
            case .containers: ["docker ps", "Docker", "containers", "容器"]
            case .ports: ["lsof", "ports", "端口"]
            case .identity: ["aws sts get-caller-identity", "identity", "身份"]
            case .nodeMetrics: ["kubectl top nodes", "node metrics", "CPU"]
            case .podMetrics: ["kubectl top pods", "pod metrics", "CPU"]
            default: []
            }
            let kind = MenuBarResourceRoute(query)?.kind
            return terms + [query.rawValue, kind?.title ?? "", kind?.clusterTitle ?? ""] + (kind?.aliases ?? []) + aliases
        case .preset(let preset):
            let aliases: [String] = switch preset {
            case .forward: ["port-forward", "forward", "转发"]
            case .previousLogs: ["logs previous", "logs --previous"]
            case .scale: ["scale replicas", "扩缩容"]
            case .login: ["aws sso login", "登录"]
            default: []
            }
            return terms + [preset.rawValue] + aliases
        case .favorite(let id):
            return terms + [model.preferences.favorites.first(where: { $0.id == id })?.command ?? ""]
        case .configuration:
            return terms + ["configmaps", "secrets", "配置"]
        case .sessions: return terms
        }
    }

    private var commandsPage: some View {
        let searching = !commandSearch.trimmed.isEmpty
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(muted)
                TextField(studioText("搜索命令"), text: $commandSearch)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onSubmit {
                        guard searching else { return }
                        if let first = searchResults.first(where: shortcutAvailable) { runCommand(first) }
                        else if matchesNamespaces { openResourceKind(.namespaces) }
                    }
                    .accessibilityIdentifier("quickCommandSearch")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.commandSearch) }
                    #endif
                if searching {
                    Button { commandSearch = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(muted)
                        .accessibilityLabel(studioText("清除搜索"))
                }
            }
            .padding(7).background(palette.well, in: .rect(cornerRadius: 6))
            if searching {
                let results = searchResults
                if results.isEmpty && !matchesNamespaces {
                    Text(studioText("无匹配命令")).font(.caption).foregroundStyle(muted)
                } else {
                    let count = results.count + (matchesNamespaces ? 1 : 0)
                    sectionTitle(studioText("搜索结果") + " · " + count.formatted())
                    commandRows(results, namespaces: matchesNamespaces)
                }
            } else {
                quickGrid
                PanelTabs(items: CommandGroup.allCases, active: commandGroup, title: \.title, icon: nil, prominent: false) {
                    commandGroup = $0
                }
                switch commandGroup {
                case .kubernetes:
                    ForEach([QuickActionCategory.resources, .troubleshooting, .maintenance]) { category in
                        sectionTitle(category.title)
                        commandRows(categoryActions(category), namespaces: category == .resources && clusterRoutesAvailable)
                    }
                case .local:
                    ForEach([QuickActionCategory.local, .aws]) { category in
                        sectionTitle(category.title)
                        commandRows(categoryActions(category))
                    }
                case .favorites:
                    HStack {
                        sectionTitle(studioText("收藏"))
                        Spacer()
                        iconButton("plus", label: studioText("添加自定义命令")) {
                            editor = .favorite(SavedCommand(title: "", command: ""))
                        }
                    }
                    if model.preferences.favorites.isEmpty {
                        Text(studioText("添加常用脚本或命令，随时复制到终端。"))
                            .font(.caption).foregroundStyle(muted)
                    } else {
                        commandRows(categoryActions(.favorites))
                    }
                }
            }
        }
    }

    private func pinnedItem(_ action: QuickAction) -> QuickActionItem? {
        model.quickActions.groups.lazy.flatMap(\.items).first { $0.action == action }
    }

    private func runCommand(_ action: QuickAction) {
        // Search, Return, the catalog and the pinned tile must use the same destination and parameters.
        openShortcut(pinnedItem(action) ?? QuickActionItem(action: action))
    }

    private func togglePin(_ action: QuickAction) {
        var layout = model.quickActions
        if let existing = pinnedItem(action) {
            for index in layout.groups.indices {
                layout.groups[index].items.removeAll { $0.id == existing.id }
            }
        } else {
            if layout.groups.isEmpty { layout.groups = [QuickActionGroup(defaultTitle: "排障")] }
            layout.groups[0].items.append(QuickActionItem(action: action))
        }
        _ = model.saveQuickActions(layout)
    }

    private func commandRows(_ actions: [QuickAction], namespaces: Bool = false) -> some View {
        let pinned = Set(model.quickActions.groups.flatMap(\.items).map(\.action))
        return LazyVStack(spacing: 0) {
            ForEach(actions, id: \.self) { action in
                let title = action.title(in: model)
                let isPinned = pinned.contains(action)
                let pinLabel = isPinned ? studioText("取消固定") : studioText("固定")
                if action != actions.first { Divider().padding(.leading, 32) }
                HStack(spacing: 4) {
                    Button { runCommand(action) } label: {
                        HStack {
                            Image(systemName: action.decoration.icon).foregroundStyle(muted).frame(width: 16)
                            Text(title).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 10).frame(height: 36).contentShape(Rectangle())
                    }
                    .buttonStyle(PanelPressStyle())
                    .disabled(!shortcutAvailable(action)).help(actionHelp(action))
                    Button { togglePin(action) } label: {
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                            .foregroundStyle(isPinned ? Color.accentColor : muted)
                            .frame(width: 34, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(PanelPressStyle()).accessibilityLabel(pinLabel + " " + title).help(pinLabel)
                }
            }
            if namespaces { resourceTile(.namespaces) }
        }
        .font(.system(size: 12))
        .background(palette.surface, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func editorView(_ editor: Editor) -> some View {
        switch editor {
        case .configuration:
            KubernetesConfigurationList(model: model, chooseFile: chooseFile, saveYAMLFile: saveYAMLFile,
                                        back: closeEditor, activity: $configurationActivity)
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
        HStack(spacing: 8) {
            if let openDesktop {
                Button(studioText("打开工作台"), systemImage: "macwindow", action: openDesktop)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("quickOpenDesktop")
            }
            Spacer(minLength: 4)
            if quickDraft != nil, model.page == .commands, model.output == nil, editor == nil {
                Button(studioText("取消")) { quickDraft = nil }.buttonStyle(.borderless)
                Button(studioText("应用")) {
                    if let quickDraft, quickBaseline == model.quickActions, model.saveQuickActions(quickDraft) { self.quickDraft = nil }
                }
                .disabled(quickBaseline != model.quickActions || quickDraft == quickBaseline)
                .buttonStyle(.borderedProminent).accessibilityIdentifier("quickInlineApply")
            } else if let openSessions {
                let scope = model.kubernetesLookupScope
                let count = maintenance.forwards.count { session in
                    session.state.isActive && scope.map { session.target.connection == $0.connection && session.target.resource.namespace == $0.namespace } == true
                }
                let title = count == 0 ? studioText("会话") : studioText("会话") + " " + count.formatted()
                Button(title, systemImage: "rectangle.bottomthird.inset", action: openSessions)
                    .buttonStyle(.borderless).accessibilityIdentifier("quickOpenSessions")
            }
            Menu {
                Button(studioText("设置…"), action: openSettings)
                Button(studioText("监控与通知"), action: openMonitoringSettings)
                Divider()
                if let openCommandHistory { Button(studioText("命令记录"), action: openCommandHistory) }
                if let editQuickActions { Button(studioText("编辑完整布局…"), action: editQuickActions) }
                Button(studioText("状态栏显示字段…"), action: openMenuBarSettings)
                Divider()
                Button(studioText("退出 \(DeckBrand.name)")) { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(studioText("更多操作"))
        }
        .font(.system(size: 11, weight: .medium)).controlSize(.small)
        .padding(.horizontal, 13).padding(.vertical, 8)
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
        configurationActivity = .init()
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
    func makeMenuBarNamespaceMenu(onSelection: ((String?) -> Void)? = nil) -> NSMenu {
        let menu = NSMenu()
        let select = onSelection ?? { self.selectNamespace($0) }
        menu.autoenablesItems = false
        guard let context = activeContext, let current = menuBarNamespacePresentation else { return menu }
        menu.addNamespaceHeader(current)
        let scope = contextScope(for: context)
        let aliases = namespaceDisplayNames(in: scope)
        let defaultName = menuBarDefaultNamespace
        let target = defaultName.flatMap { name in
            name == current.name ? nil : NamespacePresentation(name: name, alias: aliases[name], source: nil).title
        }
        let reset = NativeMenuActionItem(NamespacePresentation.resetTitle(target: target)) {
            select(nil)
        }
        reset.setScopeAppearance(preferences.namespaceAppearance(for: defaultName, in: scope), defaultIcon: .grid)
        menu.addItem(reset)
        menu.addItem(.separator())
        let choices = Set(namespaceChoices).union(preferences.styledNamespaceNames(in: scope))
        for name in choices.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let title = NamespacePresentation(name: name, alias: aliases[name], source: nil).title
            let item = NativeMenuActionItem(title, checked: current.name == name) {
                select(name)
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
