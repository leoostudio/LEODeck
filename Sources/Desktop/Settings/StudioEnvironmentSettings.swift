import SwiftUI
import UniformTypeIdentifiers

struct StudioEnvironmentSettings: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var railWidth: CGFloat = 0
    @State private var rail = ScrollPosition(idType: DesktopContextKey.self)
    @State private var railGeometry = RailGeometry()

    private struct RailGeometry: Equatable {
        var offset: CGFloat = 0
        var width: CGFloat = 0
        var contentWidth: CGFloat = 0
    }

    private var selectedContext: KubernetesContext? {
        model.contexts.first { model.contextScope(for: $0) == navigation.environmentSelection }
            ?? model.activeContext ?? model.contexts.first
    }

    private var filteredContexts: [KubernetesContext] {
        let search = query.trimmed
        guard !search.isEmpty else { return model.contexts }
        return model.contexts.filter { context in
            context.name.localizedStandardContains(search) || context.label.localizedStandardContains(search)
                || model.contextAlias(for: context)?.localizedStandardContains(search) == true
        }
    }

    private var selectedScope: DesktopContextKey? { selectedContext.map(model.contextScope) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            contextChooser
            if let context = selectedContext {
                let scope = model.contextScope(for: context)
                StudioEnvironmentDetail(model: model, navigation: navigation, context: context, scope: scope)
                    .id(scope)
            }
        }
        .onChange(of: navigation.environmentSelection) { _, selection in
            if selection == nil, let selectedScope { navigation.resolveEnvironmentSelection(selectedScope) }
            if let selection = selectedScope, !filteredContexts.contains(where: { model.contextScope(for: $0) == selection }) {
                query = ""
            }
            revealSelection()
        }
        .onChange(of: selectedScope, initial: true) { _, scope in
            if let scope { navigation.resolveEnvironmentSelection(scope) }
            revealSelection()
        }
    }

    private var contextChooser: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("Context").font(.headline).accessibilityAddTraits(.isHeader)
                    if !model.contexts.isEmpty {
                        Text(filteredContexts.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        searchField
                        if !filteredContexts.isEmpty && railGeometry.contentWidth > railGeometry.width + 2 { railControls }
                    } else {
                        Spacer(minLength: 0)
                        Button(studioText("打开集群连接")) { navigation.request(.section(.tools)) }
                            .controlSize(.small)
                            .accessibilityIdentifier("settingsEnvironmentTools")
                    }
                }
                if model.contexts.isEmpty {
                    if model.refreshing {
                        ProgressView().controlSize(.small).accessibilityLabel(studioText("正在重新检测"))
                    }
                    Text(studioText("配置 kubeconfig 后可管理 Context 的显示名称和只读状态。"))
                        .font(.callout).foregroundStyle(.secondary)
                    if let issue = model.kubeconfigIssue {
                        Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } else if filteredContexts.isEmpty {
                    Text(studioText("没有匹配的 Context。")).font(.callout).foregroundStyle(.secondary)
                } else {
                    contextRail
                }
            }
            .padding(10)
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(studioText("搜索 Context"), text: $query)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("settingsEnvironmentSearch")
        }
        .font(.callout)
        .padding(5)
        .frame(idealWidth: 126, maxWidth: 152)
        .background(WorkbenchPalette(scheme: scheme).well, in: RoundedRectangle(cornerRadius: 6))
    }

    private var contextRail: some View {
        let columns = min(filteredContexts.count, 3)
        let cardWidth = max(156, (railWidth - CGFloat(columns - 1) * 7) / CGFloat(columns))
        return ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(filteredContexts) { context in
                    let scope = model.contextScope(for: context)
                    contextCard(context, scope: scope)
                        .frame(width: cardWidth)
                        .id(scope)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.never)
        .scrollPosition($rail)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { railWidth = $0 }
        .onScrollGeometryChange(for: RailGeometry.self) { geometry in
            RailGeometry(offset: geometry.contentOffset.x, width: geometry.containerSize.width,
                         contentWidth: geometry.contentSize.width)
        } action: { _, geometry in railGeometry = geometry }
        .accessibilityIdentifier("settingsEnvironmentContextRail")
    }

    private var railControls: some View {
        HStack(spacing: 3) {
            Button { moveRail(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(railGeometry.offset < 2)
                .accessibilityLabel(studioText("查看前面的 Context"))
            Button { moveRail(1) } label: { Image(systemName: "chevron.right") }
                .disabled(railGeometry.offset + railGeometry.width >= railGeometry.contentWidth - 2)
                .accessibilityLabel(studioText("查看后面的 Context"))
        }
        .controlSize(.small)
    }

    private func moveRail(_ direction: CGFloat) {
        rail.scrollTo(x: max(0, min(railGeometry.contentWidth - railGeometry.width,
                                    railGeometry.offset + direction * railGeometry.width * 0.8)))
    }

    private func revealSelection() {
        guard let selectedScope, filteredContexts.count > 1 else { return }
        rail.scrollTo(id: selectedScope, anchor: .center)
    }

    private func contextCard(_ context: KubernetesContext, scope: DesktopContextKey) -> some View {
        let label = model.contextAlias(for: context) ?? context.label
        let appearance = model.preferences.contextAppearance(in: scope)
        let active = model.activeContext.map(model.contextScope) == scope
        let selected = selectedScope == scope
        let shape = RoundedRectangle(cornerRadius: 8)
        let palette = WorkbenchPalette(scheme: scheme)
        let tint = appearance.color?.foreground ?? palette.muted
        return Button {
            if !selected { navigation.request(.environment(scope)) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: (appearance.icon ?? .server).rawValue)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: label).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if label != context.name {
                        Text(verbatim: context.name).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if active {
                        Label(studioText("工作台当前"), systemImage: "circle.fill")
                            .font(.caption2).foregroundStyle(tint).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold))
                        .foregroundStyle(tint).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 61)
            .background(selected ? tint.opacity(scheme == .dark ? 0.15 : 0.10) : palette.well.opacity(0.58), in: shape)
            .overlay { shape.strokeBorder(selected ? tint.opacity(0.75) : palette.border).allowsHitTesting(false) }
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(context.name)
        .accessibilityIdentifier("settingsEnvironmentContext." + context.name)
    }
}

private struct StudioEnvironmentDetail: View {
    @Environment(\.desktopGuidanceEnabled) private var guidance
    private enum Pane: String, CaseIterable {
        case identity, namespaces

        var title: String { self == .identity ? studioText("身份与权限") : "Namespace" }
    }

    private struct ContextDraft: Equatable {
        var alias: String
        var readOnly: Bool
        var operationPolicy: ResourceOperationPolicy
        var appearance: DesktopScopeAppearance
    }

    private enum NamespaceEditorTarget: Identifiable {
        case existing(String)
        case add

        var namespace: String? {
            if case .existing(let name) = self { return name }
            return nil
        }
        var id: String { namespace ?? "" }
    }

    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @Environment(\.colorScheme) private var scheme
    let context: KubernetesContext
    let scope: DesktopContextKey

    @State private var draft: ContextDraft
    @State private var grouping: DesktopNamespaceGrouping
    @State private var showGroups = false
    @State private var selectedGroup: UUID?
    @State private var memberQuery = ""
    @State private var confirmGroupDeletion = false
    @State private var pendingRemoval: String?
    @State private var onlyMembers = false
    @FocusState private var groupNameFocused: Bool
    @State private var defaultNamespaceDraft: String?
    @State private var namespaceChanges: [String: DesktopNamespaceSettingsChange] = [:]
    @State private var namespaceEditor: NamespaceEditorTarget?
    @State private var refreshRequest: UUID?
    @State private var loadedNamespaces: [String] = []
    @State private var loadingNamespaces = false
    @State private var namespaceIssue: String?
    @State private var enteringDefaultNamespace = false
    @State private var pane = Pane.identity
    @State private var width: CGFloat = 0
    @State private var savedFeedback = false
    @State private var choosingNamespaceFile = false
    @State private var exportingNamespaceFile = false
    @State private var namespaceExport: NamespaceConfigurationFile?
    @State private var namespaceImport: NamespaceConfigurationFile?
    @State private var namespaceFileIssue: String?
    @FocusState private var defaultNamespaceFocused: Bool

    init(model: WorkbenchModel, navigation: StudioSettingsNavigation, context: KubernetesContext, scope: DesktopContextKey) {
        self.model = model
        self.navigation = navigation
        self.context = context
        self.scope = scope
        _draft = State(initialValue: ContextDraft(alias: model.preferences.contextAlias(for: scope) ?? "",
                                                  readOnly: model.isReadOnly(scope),
                                                  operationPolicy: model.preferences.contextSettings?[scope]?.operationPolicy ?? .init(),
                                                  appearance: model.preferences.contextAppearance(in: scope)))
        _grouping = State(initialValue: model.preferences.contextSettings?[scope]?.namespaceGrouping ?? .init())
        _defaultNamespaceDraft = State(initialValue: model.preferences.contextSettings?[scope]?.defaultNamespace)
    }

    private var saved: ContextDraft {
        ContextDraft(alias: model.preferences.contextAlias(for: scope) ?? "", readOnly: model.isReadOnly(scope),
                     operationPolicy: model.preferences.contextSettings?[scope]?.operationPolicy ?? .init(),
                     appearance: model.preferences.contextAppearance(in: scope))
    }
    private var connection: KubernetesConnection? { model.connection(for: context) }
    private var savedGrouping: DesktopNamespaceGrouping {
        model.preferences.contextSettings?[scope]?.namespaceGrouping ?? .init()
    }
    private var currentGroup: DesktopNamespaceGroup? {
        selectedGroup.flatMap(grouping.group) ?? grouping.groups.first
    }
    private var defaultGroup: DesktopNamespaceGroup? {
        guard case .group(let id) = grouping.defaultScope else { return nil }
        return grouping.group(id)
    }
    private var aggregateTitle: String? {
        if let defaultGroup { return defaultGroup.title }
        if grouping.defaultScope == .configured { return DesktopNamespace.configured(namespaceChoices).title }
        return nil
    }
    private var validEnvironment: Bool {
        validDefaultNamespace && grouping.isValid(in: Set(namespaceChoices))
    }
    private var savedDefaultNamespace: String? { model.preferences.contextSettings?[scope]?.defaultNamespace }
    private var proposedDefaultNamespace: String? { defaultNamespaceDraft?.trimmed }
    private var validDefaultNamespace: Bool { proposedDefaultNamespace.map(KubernetesResourceKind.validNamespace) ?? true }
    private var hasChanges: Bool {
        draft.alias.trimmed != saved.alias || draft.readOnly != saved.readOnly
            || draft.operationPolicy != saved.operationPolicy || draft.appearance != saved.appearance
            || proposedDefaultNamespace != savedDefaultNamespace || !namespaceChanges.isEmpty || grouping != savedGrouping
    }
    private var namespaceDefault: NamespaceDefault {
        model.preferences.workspaceNamespace(for: context, scope: scope,
                                              defaultUpdate: .set(validDefaultNamespace ? proposedDefaultNamespace : savedDefaultNamespace),
                                              configuredNamespaces: namespaceChoices)
    }
    private var namespaceChoices: [String] {
        var names = model.preferences.contextSettings?[scope]?.configuredNamespaces ?? []
        for (name, change) in namespaceChanges {
            if change.includeInSettings == true { names.insert(name) }
            if change.includeInSettings == false { names.remove(name) }
        }
        if let name = validDefaultNamespace ? proposedDefaultNamespace : savedDefaultNamespace { names.insert(name) }
        return names.sorted()
    }
    private var namespaceCandidates: [String] {
        Set(loadedNamespaces)
            .union(model.namespaceDisplayNames(in: scope).keys)
            .union(model.preferences.styledNamespaceNames(in: scope))
            .subtracting(namespaceChoices)
            .sorted()
    }
    private var displayName: String { draft.alias.trimmed.isEmpty ? context.label : draft.alias.trimmed }
    private var capsulePreview: StudioScopeCapsulePreview {
        let name = namespaceDefault.name
        return StudioScopeCapsulePreview(contextName: displayName, namespaceName: aggregateTitle ?? namespaceAlias(name) ?? name,
                                         contextAppearance: draft.appearance,
                                         namespaceAppearance: defaultGroup?.appearance ?? (aggregateTitle == nil ? namespaceAppearance(name).inheriting(draft.appearance) : draft.appearance))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if width < 650 {
                Picker(studioText("环境配置"), selection: $pane) {
                    ForEach(Pane.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("settingsEnvironmentPane")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if width >= 650 {
                        scopePreview
                        if showGroups {
                            namespacePane
                        } else {
                            HStack(alignment: .top, spacing: 11) {
                                identityPane.frame(maxWidth: .infinity)
                                namespacePane.frame(maxWidth: .infinity)
                            }
                        }
                    } else {
                        if pane == .identity || !showGroups { compactScopePreview }
                        if pane == .identity { identityPane } else { namespacePane }
                    }
                }
            }
            .scrollIndicators(.visible)
            saveBar
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: hasChanges, initial: true) { _, changed in
            navigation.updateDraftStatus(changed, in: .environment)
            if changed { savedFeedback = false }
        }
        .onDisappear { navigation.updateDraftStatus(false, in: .environment) }
        .onChange(of: saved) { old, new in
            if draft.alias == old.alias { draft.alias = new.alias }
            if draft.operationPolicy == old.operationPolicy { draft.operationPolicy = new.operationPolicy }
            if draft.readOnly == old.readOnly { draft.readOnly = new.readOnly }
            if draft.appearance.color == old.appearance.color { draft.appearance.color = new.appearance.color }
            if draft.appearance.icon == old.appearance.icon { draft.appearance.icon = new.appearance.icon }
        }
        .onChange(of: navigation.groupRoute?.id, initial: true) { _, _ in
            guard let route = navigation.groupRoute, navigation.environmentSelection == scope else { return }
            pane = .namespaces
            showGroups = true
            memberQuery = ""
            selectedGroup = route.workspace?.activeNamespaceGroup?.id
            if route.create && !namespaceChoices.isEmpty {
                navigation.groupRoute?.create = false
                addGroup()
            }
        }
        .onChange(of: savedGrouping) { old, new in
            if grouping == old { grouping = new }
        }
        .onChange(of: currentGroup?.id) { _, _ in
            memberQuery = ""
            onlyMembers = false
        }
        .onChange(of: namespaceChoices) { old, names in
            // Changing an implicit default must not silently discard a group member.
            for name in Set(old).subtracting(names) where grouping.groups.contains(where: { $0.members.contains(name) }) {
                namespaceChanges[name, default: .init()].includeInSettings = true
            }
            if names.isEmpty && grouping.defaultScope == .configured { grouping.defaultScope = nil }
        }
        .onChange(of: savedDefaultNamespace) { old, new in
            if defaultNamespaceDraft == old { defaultNamespaceDraft = new }
        }
        .onChange(of: connection) { _, _ in
            refreshRequest = nil
            loadedNamespaces = []
            namespaceIssue = nil
            loadingNamespaces = false
        }
        .task(id: refreshRequest) {
            if let refreshRequest { await loadNamespaces(request: refreshRequest) }
        }
        .sheet(item: $namespaceEditor) { target in
            StudioNamespaceAliasEditor(workbench: model, scope: scope, namespace: target.namespace,
                                       staging: namespaceStaging) { namespaceEditor = nil }
        }
        .sheet(item: $namespaceImport) { file in
            NamespaceConfigurationImport(model: model, incoming: file.configuration)
        }
        .fileImporter(isPresented: $choosingNamespaceFile, allowedContentTypes: [.json]) { result in
            do { namespaceImport = try NamespaceConfigurationFile(url: result.get()) }
            catch { namespaceFileIssue = error.localizedDescription }
        }
        .fileExporter(isPresented: $exportingNamespaceFile, document: namespaceExport, contentType: .json,
                      defaultFilename: "namespace-configuration.json") { result in
            if case .failure(let error) = result { namespaceFileIssue = error.localizedDescription }
        }
        .alert(studioText("无法共享 Namespace 配置"), isPresented: Binding(get: {
            namespaceFileIssue != nil
        }, set: { if !$0 { namespaceFileIssue = nil } })) {
            Button(studioText("好")) { namespaceFileIssue = nil }
        } message: {
            Text(namespaceFileIssue ?? "")
        }
        .alert(studioText("保存环境修改？"), isPresented: Binding(get: {
            navigation.pendingDeparture != nil
        }, set: { if !$0 { navigation.pendingDeparture = nil } }), presenting: navigation.pendingDeparture) { destination in
            Button(studioText("保存")) {
                if saveEnvironment() { navigation.confirmDeparture(to: destination) }
            }
            .disabled(!validEnvironment)
            Button(studioText("放弃修改"), role: .destructive) {
                resetDraft()
                navigation.confirmDeparture(to: destination)
            }
            Button(studioText("继续编辑"), role: .cancel) {}
        } message: { _ in
            Text(studioText("Context \(context.name) 有未保存的修改。"))
        }
    }

    private var scopePreview: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let accent = draft.appearance.color?.foreground ?? palette.border
        return PanelCard {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    scopeHeading.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 7)
                    previewLabel.fixedSize()
                    capsulePreview
                }
                VStack(alignment: .leading, spacing: 5) {
                    scopeHeading
                    HStack(spacing: 8) { previewLabel.fixedSize(); capsulePreview }
                }
            }
            .padding(10)
            .background(accent.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .leading) {
                UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8)
                    .fill(accent).frame(width: 2).padding(.vertical, 7).allowsHitTesting(false)
            }
        }
    }

    private var scopeHeading: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let tint = draft.appearance.color?.foreground ?? palette.muted
        return HStack(spacing: 7) {
            Image(systemName: (draft.appearance.icon ?? .server).rawValue)
                .foregroundStyle(tint).frame(width: 30, height: 30)
                .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                if displayName != context.name {
                    Text(verbatim: context.name).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityIdentifier("settingsEnvironmentContextName")
                }
            }
            if guidance {
                DesktopLocalGuide(label: studioText("查看操作保护"), lines: [
                    draft.readOnly ? studioText("此环境仅允许读取。请核对目标环境与操作权限。")
                        : studioText("操作仍需通过集群权限、名称确认和风险保护。"),
                    context.name + " / " + namespaceDefault.name,
                    namespaceCheck
                ])
            }
            if draft.readOnly {
                Label(studioText("只读模式"), systemImage: "lock").font(.caption).foregroundStyle(palette.warning)
                    .fixedSize()
            }
        }
    }

    private var namespaceCheck: String {
        if !validDefaultNamespace { return studioText("请输入有效的 Namespace。") }
        if let aggregateTitle { return aggregateTitle }
        if loadingNamespaces { return studioText("正在读取 Namespace") }
        if namespaceIssue != nil { return studioText("读取失败，无法判断默认命名空间是否存在。") }
        guard connection != nil, refreshRequest != nil else {
            return studioText("默认范围尚未验证。可在 Namespace 页主动读取清单。")
        }
        return loadedNamespaces.contains(namespaceDefault.name)
            ? studioText("上次清单包含默认命名空间，仍需单独核对资源权限。")
            : studioText("上次清单未列出默认命名空间，请确认名称和可见范围。")
    }

    private var previewLabel: some View {
        Text(studioText("新工作台预览")).font(.caption).foregroundStyle(.secondary)
    }

    private var compactScopePreview: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    previewLabel
                    Spacer(minLength: 0)
                    if draft.readOnly {
                        Label(studioText("只读模式"), systemImage: "lock")
                            .font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).warning)
                    }
                }
                capsulePreview
            }
            .padding(7)
        }
    }

    private var identityPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            if width >= 650 { Text(Pane.identity.title).font(.headline).accessibilityAddTraits(.isHeader) }
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(studioText("工作台标识")).font(.callout.weight(.semibold))
                        Text(studioText("集群 \(context.context.cluster) · 用户 \(context.context.user)"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    LabeledContent(studioText("显示名称")) {
                        TextField(studioText("显示名称"), text: $draft.alias, prompt: Text(verbatim: context.label))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("settingsEnvironmentContextAlias")
                    }
                    StudioScopeAppearancePicker(appearance: $draft.appearance, defaultIcon: .server)
                }
                .padding(10)
            }
            PanelCard {
                Toggle(isOn: $draft.readOnly) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(studioText("此 Context 只读")).font(.callout.weight(.medium))
                        Text(studioText("限制工作台内的修改，并停止应用对该 Context 的现有端口转发。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch).controlSize(.small).padding(10)
                .accessibilityIdentifier("settingsEnvironmentReadOnly")
                Divider()
                DisclosureGroup(studioText("操作保护")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker(studioText("环境"), selection: $draft.operationPolicy.environment) {
                            Text(studioText("标准")).tag(ResourceOperationPolicy.Environment.standard)
                            Text(studioText("重要")).tag(ResourceOperationPolicy.Environment.important)
                            Text(studioText("生产")).tag(ResourceOperationPolicy.Environment.production)
                        }
                        .pickerStyle(.segmented)
                        Toggle(studioText("所有删除均确认名称"), isOn: $draft.operationPolicy.confirmDeletion)
                        Toggle(studioText("批量操作确认 Context"), isOn: $draft.operationPolicy.confirmBatch)
                        Toggle(studioText("缩容至零确认名称"), isOn: $draft.operationPolicy.confirmScaleZero)
                        Toggle(studioText("集群级修改确认名称"), isOn: $draft.operationPolicy.confirmCluster)
                        Toggle(studioText("禁止删除命名空间"), isOn: $draft.operationPolicy.prohibitNamespaceDeletion)
                        Text(studioText("重要环境加强删除、批量、缩容至零和集群级保护。生产环境写入及高风险删除始终确认名称。保护仅限应用内，无法限制外部终端。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.top, 6)
                }
                .controlSize(.small).padding(10)
                .accessibilityIdentifier("settingsOperationPolicy")
                if let authentication = model.awsAuthentication(for: context) {
                    Divider()
                    HStack(spacing: 7) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(studioText("AWS 认证")).font(.callout.weight(.medium))
                            Text(studioText("\(authentication.label) · \(authentication.profileSource)"))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .accessibilityIdentifier("settingsEnvironmentAWSProfileSummary")
                        }
                        Spacer(minLength: 0)
                        Button(studioText("管理认证")) { navigation.request(.aws(context.name)) }
                            .controlSize(.small).fixedSize()
                            .accessibilityIdentifier("settingsEnvironmentAWS")
                    }
                    .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var namespacePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            if width >= 650 { Text("Namespace").font(.headline).accessibilityAddTraits(.isHeader) }
            if !showGroups || width >= 650 || enteringDefaultNamespace {
                PanelCard { defaultNamespaceSettings }
            }
            HStack {
                Picker("Namespace", selection: $showGroups) {
                    Text(studioText("命名空间") + " \(namespaceChoices.count)").tag(false)
                    Text(studioText("分组") + " \(grouping.groups.count)").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("settingsNamespaceTabs")
                Spacer(minLength: 3)
                if showGroups {
                    Button(action: addGroup) { Label(studioText("新建分组"), systemImage: "plus") }
                        .controlSize(.small).disabled(namespaceChoices.isEmpty || !validEnvironment)
                        .accessibilityIdentifier("settingsNamespaceNewGroup")
                }
            }
            if showGroups {
                groupPane
                if width < 650 && !enteringDefaultNamespace { PanelCard { defaultNamespaceSettings } }
            } else { namespaceList }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func addGroup() {
        if let invalid = grouping.groups.first(where: { grouping.validationIssue(for: $0) != nil }) {
            selectedGroup = invalid.id
            return
        }
        let colors: [DesktopScopeColor] = [.blue, .purple, .green, .amber, .red]
        var members = Set<String>()
        if let workspace = navigation.groupRoute?.workspace, workspace.namespaceScope == scope,
           let name = workspace.namespace.name, namespaceChoices.contains(name) { members.insert(name) }
        let group = DesktopNamespaceGroup(name: "", color: colors[grouping.groups.count % colors.count], members: members)
        grouping.groups.append(group)
        selectedGroup = group.id
        memberQuery = ""
        groupNameFocused = true
    }

    private var groupPane: some View {
        PanelCard {
            if let group = currentGroup {
                if width >= 600 {
                    HStack(alignment: .top, spacing: 0) {
                        Group {
                            if grouping.groups.count > 5 {
                                ScrollViewReader { scroll in
                                    ScrollView { groupList }.frame(height: 252)
                                        .onChange(of: currentGroup?.id, initial: true) { _, id in
                                            if let id { scroll.scrollTo(id) }
                                        }
                                }
                            } else { groupList }
                        }
                        .frame(width: min(218, width * 0.3))
                        Divider()
                        groupDetails(group)
                    }
                } else {
                    Menu {
                        ForEach(grouping.groups) { item in
                            Button {
                                selectedGroup = item.id
                                memberQuery = ""
                            } label: {
                                DesktopScopeLabel(title: item.name.trimmed.isEmpty ? studioText("未命名分组") : item.title,
                                                  appearance: item.appearance, defaultIcon: .folders)
                            }
                        }
                    } label: {
                        DesktopScopeLabel(title: group.name.trimmed.isEmpty ? studioText("未命名分组") : group.title,
                                          appearance: group.appearance, defaultIcon: .folders)
                    }
                    .lineLimit(1).padding(8)
                    Divider()
                    groupDetails(group)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: DesktopScopeIcon.folders.rawValue).font(.title2).foregroundStyle(.secondary)
                    Text(studioText("还没有 Namespace 分组")).font(.headline)
                    if namespaceChoices.isEmpty {
                        Button(studioText("配置 Namespace…")) { showGroups = false }
                    } else {
                        Text(studioText("选择多个已配置的命名空间，在工作台一键切换。")).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity).padding(24)
            }
        }
        .alert(studioText("删除分组？"), isPresented: $confirmGroupDeletion, presenting: currentGroup) { group in
            Button(studioText("删除分组"), role: .destructive) { removeGroup(group.id) }
            Button(studioText("取消"), role: .cancel) {}
        } message: { group in
            Text(studioText("仅删除分组「\(group.name)」，命名空间和集群资源会保留。"))
        }
    }

    private func removeGroup(_ id: UUID) {
        let index = grouping.groups.firstIndex { $0.id == id } ?? 0
        grouping.remove(id)
        selectedGroup = grouping.groups.dropFirst(index).first?.id ?? grouping.groups.last?.id
        memberQuery = ""
    }

    private var groupList: some View {
        VStack(spacing: 3) {
            ForEach(grouping.groups) { group in
                let active = currentGroup?.id == group.id
                Button {
                    selectedGroup = group.id
                    memberQuery = ""
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: DesktopScopeIcon.folders.rawValue).foregroundStyle(group.color.foreground)
                            .frame(width: 26, height: 26)
                            .background(group.color.foreground.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: group.name.trimmed.isEmpty ? studioText("未命名分组") : group.name)
                                .font(.callout.weight(.medium)).lineLimit(1)
                            Text(studioText("\(group.members.count) 个命名空间")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        if grouping.validationIssue(for: group) != nil {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        } else if grouping.defaultScope == .group(group.id) {
                            Text(studioText("默认")).font(.caption).foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(8).background(Color.accentColor.opacity(active ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PanelPressStyle())
                .accessibilityAddTraits(active ? .isSelected : [])
                .help(group.title)
                .id(group.id)
            }
        }.padding(7)
    }

    private func groupDetails(_ group: DesktopNamespaceGroup) -> some View {
        let isNew = savedGrouping.group(group.id) == nil
        let binding = Binding<DesktopNamespaceGroup>(get: { grouping.group(group.id) ?? group }, set: { updated in
            if let index = grouping.groups.firstIndex(where: { $0.id == group.id }) {
                grouping.groups[index] = updated
            }
        })
        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(studioText("分组名称")).font(.callout.weight(.medium))
                    TextField(studioText("分组名称"), text: binding.name)
                        .textFieldStyle(.roundedBorder).focused($groupNameFocused)
                        .accessibilityIdentifier("settingsNamespaceGroupName")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.namespaceName, message: group.name) }
                        #endif
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(studioText("分组颜色")).font(.callout.weight(.medium))
                    HStack(spacing: 5) {
                        ForEach(DesktopScopeColor.allCases, id: \.self) { color in
                            Button { binding.color.wrappedValue = color } label: {
                                Circle().fill(color.foreground).frame(width: 16, height: 16)
                                    .overlay {
                                        if group.color == color {
                                            Circle().strokeBorder(color.foreground, lineWidth: 1.5).padding(-3)
                                        }
                                    }.frame(width: 22, height: 24)
                            }
                            .buttonStyle(.plain).help(color.title).accessibilityLabel(color.title)
                            .accessibilityAddTraits(group.color == color ? .isSelected : [])
                        }
                    }
                }
            }
            Divider()
            memberPicker(binding)
            if let issue = grouping.validationIssue(for: group) {
                let prompt = isNew && (group.name.trimmed.isEmpty || group.members.isEmpty)
                Label(issue, systemImage: prompt ? "info.circle" : "exclamationmark.circle")
                    .font(.caption).foregroundStyle(prompt ? WorkbenchPalette(scheme: scheme).muted : WorkbenchPalette(scheme: scheme).critical)
            }
            HStack {
                Text(studioText("同一 Namespace 可以加入多个分组。")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(isNew ? studioText("取消新建") : studioText("删除分组…")) {
                    if isNew { removeGroup(group.id) } else { confirmGroupDeletion = true }
                }.buttonStyle(.borderless).foregroundStyle(.red)
            }
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func memberPicker(_ group: Binding<DesktopNamespaceGroup>) -> some View {
        let choices = namespaceChoices
        let members = group.wrappedValue.members
        let term = memberQuery.trimmed
        let names = choices.filter { name in
            (!onlyMembers || members.contains(name)) && (term.isEmpty || namespaceTitle(name).localizedStandardContains(term))
        }
        let allSelected = !names.isEmpty && members.isSuperset(of: names)
        let action = term.isEmpty
            ? (allSelected ? studioText("取消全选") : studioText("全选"))
            : (allSelected ? studioText("取消选择匹配项") : studioText("全选匹配项"))
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(studioText("组内成员")).font(.callout.weight(.medium))
                Text("\(members.count) / \(choices.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(studioText("搜索名称或别名"), text: $memberQuery)
                        .textFieldStyle(.plain).accessibilityIdentifier("settingsNamespaceMemberSearch")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.namespaceMemberSearch) }
                        #endif
                    if !memberQuery.isEmpty {
                        Button { memberQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(studioText("清除搜索"))
                    }
                }.font(.callout).padding(.horizontal, 7).padding(.vertical, 5).frame(maxWidth: 190)
                .background(WorkbenchPalette(scheme: scheme).well, in: RoundedRectangle(cornerRadius: 6))
            }
            if choices.count > 4 || !term.isEmpty || onlyMembers {
                HStack {
                    Toggle(studioText("仅看已选"), isOn: $onlyMembers).toggleStyle(.checkbox)
                        .disabled(members.isEmpty && !onlyMembers)
                    Spacer()
                    if !onlyMembers && !names.isEmpty {
                        Button(action) {
                            if allSelected { group.wrappedValue.members.subtract(names) }
                            else { group.wrappedValue.members.formUnion(names) }
                        }
                        .buttonStyle(.borderless).accessibilityIdentifier("settingsNamespaceSelectMatches")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.namespaceMatches) }
                        #endif
                    }
                }.controlSize(.small)
            }
            if names.isEmpty {
                Text(studioText("没有匹配的命名空间")).foregroundStyle(.secondary).padding(.vertical, 7)
            } else {
                let grid = LazyVGrid(columns: [GridItem(.adaptive(minimum: 182), spacing: 8)], spacing: 3) {
                    ForEach(names, id: \.self) { name in groupMember(name, group: group) }
                }
                if names.count > 10 {
                    ScrollView { grid.padding(.trailing, 6) }.frame(height: 200).id(group.wrappedValue.id)
                } else { grid }
            }
        }
    }

    private func groupMember(_ name: String, group: Binding<DesktopNamespaceGroup>) -> some View {
        let included = Binding(get: { group.wrappedValue.members.contains(name) }, set: { selected in
            if selected { group.wrappedValue.members.insert(name) }
            else { group.wrappedValue.members.remove(name) }
        })
        return Toggle(isOn: included) {
            HStack(spacing: 5) {
                DesktopScopeLabel(title: name, appearance: namespaceAppearance(name).inheriting(draft.appearance), defaultIcon: .folder)
                Spacer(minLength: 0)
                if let alias = namespaceAlias(name), alias != name {
                    Text(verbatim: alias).font(.caption).foregroundStyle(.secondary)
                }
            }.lineLimit(1).truncationMode(.middle).contentShape(Rectangle())
        }
        .toggleStyle(.checkbox).font(.callout).help(namespaceTitle(name))
        .padding(7).background(Color.accentColor.opacity(included.wrappedValue ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("settingsNamespaceGroupMember." + name)
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.namespaceMember(name), message: included.wrappedValue ? "in" : "out") }
        #endif
    }

    private var namespaceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { namespaceListTitle.fixedSize(); Spacer(minLength: 3); namespaceActions.fixedSize() }
                VStack(alignment: .leading, spacing: 5) { namespaceListTitle; namespaceActions }
            }
            if let namespaceIssue {
                StudioStatusLabel(StudioStatus(title: namespaceIssue, severity: .attention))
                    .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settingsEnvironmentNamespaceIssue")
            }
            PanelCard {
                let names = namespaceChoices
                if names.isEmpty {
                    Text(studioText("添加命名空间以在工作台顶部选择。"))
                        .font(.caption).foregroundStyle(.secondary).padding(10)
                }
                ForEach(names, id: \.self) { name in
                    if name != names.first { Divider() }
                    HStack(spacing: 0) {
                        namespaceRow(name, configured: true)
                        Button {
                            if grouping.groups.contains(where: { $0.members.contains(name) }) { pendingRemoval = name }
                            else { removeNamespace(name) }
                        } label: {
                            Image(systemName: "minus.circle").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(studioText("从配置中移除命名空间"))
                        .accessibilityLabel(studioText("从配置中移除命名空间"))
                        .accessibilityIdentifier("settingsEnvironmentRemoveNamespace." + name)
                        .padding(.trailing, 9)
                    }
                }
            }
            let candidates = namespaceCandidates
            if !candidates.isEmpty {
                Text(studioText("可添加的命名空间")).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                PanelCard {
                    ForEach(candidates, id: \.self) { name in
                        if name != candidates.first { Divider() }
                        namespaceRow(name, configured: false)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert(studioText("从配置中移除命名空间？"), isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { name in
            Button(studioText("移除"), role: .destructive) { removeNamespace(name) }
            Button(studioText("取消"), role: .cancel) {}
        } message: { name in
            Text(removalMessage(name))
        }
    }

    private func removalMessage(_ name: String) -> String {
        let affected = grouping.groups.filter { $0.members.contains(name) }
        let empty = affected.filter { $0.members.count == 1 }
        let groups = affected.map(\.name).joined(separator: " · ")
        var message = studioText("保存后，\(name) 将从这些分组中移除：\(groups)。集群资源会保留。")
        if !empty.isEmpty {
            let titles = empty.map(\.name).joined(separator: " · ")
            message += "\n" + studioText("以下分组将因没有成员而删除：\(titles)。")
        }
        return message
    }

    private var namespaceListTitle: some View {
        Text(studioText("Namespace 配置")).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private var namespaceActions: some View {
        let savedConfiguration = model.namespaceConfiguration(in: scope)
        return HStack(spacing: 5) {
            if loadingNamespaces {
                ProgressView().controlSize(.small).accessibilityLabel(studioText("正在读取 Namespace"))
            }
            Button(studioText("读取 Namespace")) {
                loadingNamespaces = true
                refreshRequest = UUID()
            }
            .disabled(connection == nil || loadingNamespaces)
            .accessibilityIdentifier("settingsEnvironmentLoadNamespaces")
            Button { namespaceEditor = .add } label: {
                Label(studioText("配置 Namespace…"), systemImage: "plus")
            }
            .accessibilityIdentifier("settingsEnvironmentAddNamespace")
            Menu {
                Button(studioText("导出配置…")) {
                    namespaceExport = NamespaceConfigurationFile(configuration: savedConfiguration)
                    exportingNamespaceFile = true
                }
                .disabled(savedConfiguration.isEmpty)
                Button(studioText("导入配置…")) { choosingNamespaceFile = true }
                    .disabled(hasChanges)
            } label: {
                Label(studioText("共享 Namespace 配置"), systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
            }
            .help(hasChanges ? studioText("先保存环境修改，再导入配置。") : studioText("共享 Namespace 配置"))
            .accessibilityIdentifier("settingsEnvironmentShareNamespaces")
        }
        .controlSize(.small)
    }

    private func namespaceRow(_ name: String, configured: Bool) -> some View {
        let override = namespaceAppearance(name)
        let applied = override.inheriting(draft.appearance)
        let alias = namespaceAlias(name)
        let color = scopeAppearanceSource(applied.color?.title ?? studioText("无颜色"), inherited: override.color == nil)
        let icon = scopeAppearanceSource((applied.icon ?? .folder).title, inherited: override.icon == nil)
        return Button { namespaceEditor = .existing(name) } label: {
            HStack(spacing: 7) {
                let tint = applied.color?.foreground ?? Color.secondary
                Image(systemName: (applied.icon ?? .folder).rawValue)
                    .font(.callout).foregroundStyle(tint)
                    .frame(width: 25, height: 25).background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: alias ?? name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if let alias, alias != name {
                        Text(verbatim: name).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Text(studioText("颜色：\(color) · 图标：\(icon)"))
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if configured && grouping.defaultScope == nil && name == namespaceDefault.name {
                    Text(studioText("默认")).font(.caption2.weight(.medium)).foregroundStyle(WorkbenchPalette(scheme: scheme).reference)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(WorkbenchPalette(scheme: scheme).reference.opacity(0.10), in: Capsule())
                }
                Image(systemName: configured ? "pencil" : "plus").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .help(name)
        .accessibilityHint(configured ? studioText("编辑 Namespace") : studioText("添加命名空间"))
        .accessibilityIdentifier("settingsEnvironmentNamespace." + name)
    }

    private func removeNamespace(_ name: String) {
        grouping.removeMember(name)
        let wasExplicitlySaved = model.preferences.contextSettings?[scope]?.configuredNamespaces?.contains(name) == true
        namespaceChanges[name] = wasExplicitlySaved ? .init(includeInSettings: false) : nil
        if proposedDefaultNamespace == name { defaultNamespaceDraft = nil }
    }

    private var defaultNamespaceSettings: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack { defaultNamespaceLabel.fixedSize(); Spacer(minLength: 4); defaultNamespaceMenu.fixedSize() }
                VStack(alignment: .leading, spacing: 5) { defaultNamespaceLabel; defaultNamespaceMenu }
            }
            if enteringDefaultNamespace {
                TextField(studioText("命名空间名称"), text: Binding(get: { defaultNamespaceDraft ?? "" },
                                                                  set: { defaultNamespaceDraft = $0 }))
                    .textFieldStyle(.roundedBorder).focused($defaultNamespaceFocused)
                    .accessibilityIdentifier("settingsEnvironmentDefaultNamespaceName")
            }
            if !validDefaultNamespace {
                Text(studioText("使用 1–63 位小写字母、数字或连字符，首尾使用字母或数字。"))
                    .font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).critical)
            } else if let aggregateTitle {
                Text(studioText("新工作台将使用 \(aggregateTitle) · \(NamespaceSource.environment.title)"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(studioText("新工作台将使用 \(namespaceTitle(namespaceDefault.name)) · \(namespaceDefault.source.title)"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settingsEnvironmentNamespaceSource")
            }
        }
        .padding(10)
    }

    private var defaultNamespaceLabel: some View {
        Text(studioText("新工作台默认范围")).font(.callout.weight(.medium))
    }

    private var defaultNamespaceMenu: some View {
        Menu {
            Button(studioText("继承配置")) {
                grouping.defaultScope = nil
                defaultNamespaceDraft = nil
                enteringDefaultNamespace = false
            }
            if !namespaceChoices.isEmpty {
                Button(DesktopNamespace.configured(namespaceChoices).title) {
                    grouping.defaultScope = .configured
                    enteringDefaultNamespace = false
                }
            }
            if !grouping.groups.isEmpty {
                Section(studioText("Namespace 分组")) {
                    ForEach(grouping.groups) { group in
                        Button {
                            grouping.defaultScope = .group(group.id)
                            enteringDefaultNamespace = false
                        } label: {
                            DesktopScopeLabel(title: group.title, appearance: group.appearance, defaultIcon: .folders)
                        }.disabled(grouping.validationIssue(for: group) != nil)
                    }
                }
            }
            Divider()
            ForEach(namespaceChoices, id: \.self) { name in
                Button {
                    grouping.defaultScope = nil
                    defaultNamespaceDraft = name
                    enteringDefaultNamespace = false
                } label: {
                    DesktopScopeLabel(title: namespaceTitle(name), appearance: namespaceAppearance(name).inheriting(draft.appearance), defaultIcon: .folder)
                }
            }
            Divider()
            Button(studioText("指定 Namespace…")) {
                grouping.defaultScope = nil
                defaultNamespaceDraft = defaultNamespaceDraft ?? ""
                enteringDefaultNamespace = true
                defaultNamespaceFocused = true
            }
        } label: {
            Text(aggregateTitle ?? proposedDefaultNamespace.flatMap { $0.isEmpty ? nil : namespaceTitle($0) }
                 ?? (enteringDefaultNamespace ? studioText("指定 Namespace…") : studioText("继承配置")))
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
        }
        .controlSize(.small)
        .accessibilityIdentifier("settingsEnvironmentDefaultNamespace")
    }

    private var saveBar: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            HStack(spacing: 7) {
                if !validEnvironment && validDefaultNamespace {
                    Button(studioText("请检查分组")) {
                        pane = .namespaces
                        showGroups = true
                        selectedGroup = grouping.groups.first(where: { grouping.validationIssue(for: $0) != nil })?.id
                    }.buttonStyle(.borderless)
                } else if hasChanges && (!showGroups || width >= 650) {
                    Text(studioText("有未保存的修改。")).font(.caption).foregroundStyle(.secondary)
                }
                else if savedFeedback {
                    Label(studioText("环境设置已保存。"), systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).positive)
                }
                Spacer(minLength: 0)
                if hasChanges {
                    Button(studioText("还原修改"), action: resetDraft)
                        .accessibilityIdentifier("settingsEnvironmentRevertContext")
                }
                Button(studioText("保存环境")) { saveEnvironment() }
                    .buttonStyle(.borderedProminent).disabled(!hasChanges || !validEnvironment)
                    .accessibilityIdentifier("settingsEnvironmentSaveContext")
                if showGroups && (width >= 650 || pane == .namespaces), let group = currentGroup {
                    Button(hasChanges ? studioText("保存并使用") : studioText("在工作台使用")) {
                        guard !hasChanges || saveEnvironment() else { return }
                        navigation.useNamespaceGroup?(scope, group.id, navigation.groupRoute?.workspace)
                    }
                    .disabled(!validEnvironment || connection == nil || navigation.useNamespaceGroup == nil)
                    .accessibilityIdentifier("settingsNamespaceUseGroup")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.namespaceUse, message: group.name) }
                    #endif
                }
            }
            .controlSize(.small)
        }
    }

    private func namespaceAlias(_ name: String) -> String? {
        if let displayName = namespaceChanges[name]?.displayName { return displayName.isEmpty ? nil : displayName }
        return model.preferences.namespaceAlias(for: name, in: scope)
    }

    private func namespaceAppearance(_ name: String) -> DesktopScopeAppearance {
        let current = model.preferences.namespaceAppearanceOverride(for: name, in: scope)
        return namespaceChanges[name]?.appearance(over: current) ?? current
    }

    private func namespaceTitle(_ name: String) -> String {
        guard let alias = namespaceAlias(name), alias != name else { return name }
        return "\(alias) (\(name))"
    }

    private var namespaceStaging: StudioNamespaceAliasEditor.Staging {
        StudioNamespaceAliasEditor.Staging(contextName: displayName, contextAppearance: draft.appearance,
                                          names: Set(namespaceChoices), displayName: namespaceAlias,
                                          appearance: namespaceAppearance) { name, label, appearance, baselineName, baselineAppearance, isNew in
            let savedName = model.preferences.namespaceAlias(for: name, in: scope) ?? ""
            let savedAppearance = model.preferences.namespaceAppearanceOverride(for: name, in: scope)
            let desiredName = label == baselineName ? (namespaceAlias(name) ?? "") : label
            let desiredAppearance = namespaceAppearance(name).applyingChanges(from: baselineAppearance, to: appearance)
            let include = isNew || !namespaceChoices.contains(name) ? true : namespaceChanges[name]?.includeInSettings
            let change = DesktopNamespaceSettingsChange(displayName: desiredName == savedName ? nil : desiredName,
                                                        appearance: desiredAppearance == savedAppearance ? nil : desiredAppearance,
                                                        originalAppearance: desiredAppearance == savedAppearance ? nil : savedAppearance,
                                                        includeInSettings: include)
            namespaceChanges[name] = change == .init() ? nil : change
        }
    }

    @discardableResult private func saveEnvironment() -> Bool {
        guard validEnvironment else { return false }
        let name = draft.alias.trimmed
        let defaultUpdate: DesktopDefaultNamespaceUpdate = proposedDefaultNamespace == savedDefaultNamespace
            ? .unchanged : .set(proposedDefaultNamespace)
        guard model.saveContextSettings(displayName: name == saved.alias ? nil : name,
                                        readOnly: draft.readOnly == saved.readOnly ? nil : draft.readOnly,
                                        appearance: draft.appearance == saved.appearance ? nil : draft.appearance,
                                        operationPolicy: draft.operationPolicy == saved.operationPolicy ? nil : draft.operationPolicy,
                                        defaultNamespace: defaultUpdate, namespaceGrouping: grouping,
                                        namespaceChanges: namespaceChanges,
                                        for: scope) else { return false }
        resetDraft()
        savedFeedback = true
        return true
    }

    private func resetDraft() {
        draft = saved
        defaultNamespaceDraft = savedDefaultNamespace
        grouping = savedGrouping
        memberQuery = ""
        onlyMembers = false
        namespaceChanges = [:]
        enteringDefaultNamespace = false
        savedFeedback = false
        navigation.updateDraftStatus(false, in: .environment)
    }

    private func loadNamespaces(request: UUID) async {
        defer { if refreshRequest == request { loadingNamespaces = false } }
        guard let connection else { return }
        namespaceIssue = nil
        do {
            let values = try await DesktopResourceReader.namespaces(in: connection)
            guard !Task.isCancelled, refreshRequest == request, self.connection == connection else { return }
            loadedNamespaces = values
        } catch {
            guard !Task.isCancelled, refreshRequest == request, self.connection == connection else { return }
            namespaceIssue = error.localizedDescription
        }
    }
}

private struct NamespaceConfigurationFile: FileDocument, Identifiable {
    let id = UUID()
    let configuration: DesktopNamespaceConfiguration

    static var readableContentTypes: [UTType] { [.json] }

    init(configuration: DesktopNamespaceConfiguration) {
        self.configuration = configuration
    }

    init(url: URL) throws {
        let accessible = url.startAccessingSecurityScopedResource()
        defer { if accessible { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        configuration = try Self.decode(file.read(upToCount: DesktopNamespaceConfiguration.maximumFileSize + 1))
    }

    init(configuration: ReadConfiguration) throws {
        self.configuration = try Self.decode(configuration.file.regularFileContents)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard self.configuration.isValid else { throw InvalidConfiguration() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self.configuration)
        guard data.count <= DesktopNamespaceConfiguration.maximumFileSize else { throw InvalidConfiguration() }
        return FileWrapper(regularFileWithContents: data)
    }

    private static func decode(_ data: Data?) throws -> DesktopNamespaceConfiguration {
        guard let data, data.count <= DesktopNamespaceConfiguration.maximumFileSize,
              let configuration = try? JSONDecoder().decode(DesktopNamespaceConfiguration.self, from: data),
              configuration.isValid, !configuration.isEmpty else { throw InvalidConfiguration() }
        return configuration
    }

    private struct InvalidConfiguration: LocalizedError {
        var errorDescription: String? { studioText("文件过大，或不是有效的 Namespace 配置。") }
    }
}

private struct NamespaceConfigurationImport: View {
    @ObservedObject var model: WorkbenchModel
    let incoming: DesktopNamespaceConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var target: DesktopContextKey?
    @State private var replaceConflicts = false
    @State private var saveFailed = false

    var body: some View {
        let context = model.contexts.first { model.contextScope(for: $0) == target }
        let baseline = context.map { model.namespaceConfiguration(in: model.contextScope(for: $0)) }
        let merged = baseline.map { $0.merging(incoming, replacingConflicts: replaceConflicts) }
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("导入 Namespace 配置")).font(.headline)
            Picker(studioText("目标 Context"), selection: $target) {
                Text(studioText("请选择 Context")).tag(nil as DesktopContextKey?)
                ForEach(model.contexts) { context in
                    let label = model.contextAlias(for: context)
                    Text(verbatim: label.map { "\($0) (\(context.name))" } ?? context.name)
                        .tag(Optional(model.contextScope(for: context)))
                }
            }
            .accessibilityIdentifier("settingsNamespaceImportTarget")
            if let context, let target, let baseline, let merged {
                Toggle(studioText("用导入值覆盖冲突的本地设置"), isOn: $replaceConflicts)
                preview(merged, baseline: baseline, context: context, scope: target)
            }
            if saveFailed {
                Text(model.storageIssue ?? studioText("配置已变化，请核对预览后重试。"))
                    .foregroundStyle(.red).font(.callout)
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("导入配置")) {
                    guard let target, let baseline else { return }
                    if model.importNamespaceConfiguration(incoming, into: target, replacingConflicts: replaceConflicts,
                                                          reviewed: baseline) { dismiss() }
                    else { saveFailed = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(merged == nil || baseline == merged)
                .accessibilityIdentifier("settingsNamespaceImportApply")
            }
        }
        .padding(18)
        .frame(minWidth: 490)
        .onChange(of: target) { _, _ in
            replaceConflicts = false
            saveFailed = false
        }
        .onChange(of: replaceConflicts) { _, _ in saveFailed = false }
    }

    private func preview(_ merged: DesktopNamespaceConfiguration, baseline: DesktopNamespaceConfiguration,
                         context: KubernetesContext, scope: DesktopContextKey) -> some View {
        let names = merged.workspaceNames
        let workspaceNames = Set(names)
        let preferred = model.preferences.workspaceNamespace(for: context, scope: scope,
            defaultUpdate: .set(merged.defaultNamespace), configuredNamespaces: names).name
        let entries = Dictionary(uniqueKeysWithValues: merged.namespaces.map { ($0.name, $0) })
        let changes = merged.changes(from: baseline)
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent(studioText("导入后的默认 Namespace"), value: preferred)
            if merged == baseline {
                Text(studioText("没有需要导入的变更。")).font(.callout).foregroundStyle(.secondary)
            } else {
                List {
                    if !names.isEmpty {
                        Section(studioText("导入后工作台可选的 Namespace")) {
                            ForEach(names, id: \.self) { name in
                                namespaceRow(name, entry: entries[name], changed: changes[name] != nil)
                            }
                        }
                    }
                    let appearanceOnly = merged.namespaces.filter { !workspaceNames.contains($0.name) && changes[$0.name] != nil }
                    if !appearanceOnly.isEmpty {
                        Section(studioText("其他别名和样式")) {
                            ForEach(appearanceOnly) { entry in namespaceRow(entry.name, entry: entry, changed: true) }
                        }
                    }
                }
                .frame(height: 220)
                .accessibilityIdentifier("settingsNamespaceImportPreview")
            }
        }
    }

    private func namespaceRow(_ name: String, entry: DesktopNamespaceConfiguration.Entry?, changed: Bool) -> some View {
        let details = [entry?.alias, entry?.appearance?.color?.title, entry?.appearance?.icon?.title].compactMap { $0 }
        return HStack {
            Text(verbatim: name).font(.body.monospaced())
            if !details.isEmpty { Text(details.joined(separator: " · ")).foregroundStyle(.secondary) }
            Spacer()
            if changed { Text(studioText("有变更")).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

struct StudioNamespaceAliasEditor: View {
    struct Staging {
        let contextName: String
        let contextAppearance: DesktopScopeAppearance
        let names: Set<String>
        let displayName: (String) -> String?
        let appearance: (String) -> DesktopScopeAppearance
        let apply: (String, String, DesktopScopeAppearance, String, DesktopScopeAppearance, Bool) -> Void
    }

    @ObservedObject var workbench: WorkbenchModel
    let scope: DesktopContextKey
    let namespace: String?
    let staging: Staging?
    let close: () -> Void
    @State private var enteredName = ""
    @State private var displayName: String
    @State private var appearance: DesktopScopeAppearance
    @State private var initialDisplayName: String
    @State private var initialAppearance: DesktopScopeAppearance

    init(workbench: WorkbenchModel, scope: DesktopContextKey, namespace: String?, staging: Staging? = nil,
         close: @escaping () -> Void) {
        self.workbench = workbench
        self.scope = scope
        self.namespace = namespace
        self.staging = staging
        self.close = close
        let aliases = workbench.namespaceDisplayNames(in: scope)
        let initialName = namespace.flatMap { name in
            if let staging { return staging.displayName(name) }
            return aliases[name]
        } ?? ""
        let originalAppearance = namespace.map {
            staging?.appearance($0) ?? workbench.preferences.namespaceAppearanceOverride(for: $0, in: scope)
        } ?? DesktopScopeAppearance()
        _displayName = State(initialValue: initialName)
        _appearance = State(initialValue: originalAppearance)
        _initialDisplayName = State(initialValue: initialName)
        _initialAppearance = State(initialValue: originalAppearance)
    }

    private var target: String { namespace ?? enteredName.trimmed }
    private var savedDisplayName: String { workbench.preferences.namespaceAlias(for: target, in: scope) ?? "" }
    private var savedAppearance: DesktopScopeAppearance { workbench.preferences.namespaceAppearanceOverride(for: target, in: scope) }
    private var contextAppearance: DesktopScopeAppearance {
        staging?.contextAppearance ?? workbench.preferences.contextAppearance(in: scope)
    }
    private var nameChange: String? { displayName.trimmed == savedDisplayName ? nil : displayName.trimmed }
    private var appearanceChange: DesktopScopeAppearance? { appearance == savedAppearance ? nil : appearance }
    private var duplicate: Bool { namespace == nil && staging?.names.contains(target) == true }
    private var valid: Bool { KubernetesResourceKind.validNamespace(target) && !duplicate }
    private var editorTitle: String {
        guard let namespace else { return studioText("配置 Namespace…") }
        return staging?.names.contains(namespace) == false ? studioText("添加命名空间") : studioText("编辑 Namespace")
    }
    private var capsulePreview: StudioScopeCapsulePreview {
        let namespaceName = displayName.trimmed.isEmpty ? target : displayName.trimmed
        return StudioScopeCapsulePreview(contextName: staging?.contextName ?? workbench.preferences.contextAlias(for: scope) ?? scope.context,
                                         namespaceName: namespaceName.isEmpty ? studioText("命名空间") : namespaceName,
                                         contextAppearance: contextAppearance, namespaceAppearance: appearance.inheriting(contextAppearance))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editorTitle)
                .font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("命名空间名称")).font(.caption).foregroundStyle(.secondary)
                if let namespace {
                    Text(verbatim: namespace)
                        .font(.system(.body, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("namespaceEditorTarget")
                } else {
                    TextField(studioText("命名空间名称"), text: $enteredName)
                        .accessibilityIdentifier("namespaceEditorName")
                }
            }
            Divider()
            capsulePreview.frame(maxWidth: .infinity, alignment: .center)
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("显示名称")).font(.callout.weight(.medium))
                TextField(studioText("显示名称"), text: $displayName, prompt: Text(verbatim: target))
                    .accessibilityIdentifier("namespaceEditorDisplayName")
                if namespace != nil {
                    Text(studioText("留空时显示命名空间的真实名称。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            StudioScopeAppearancePicker(appearance: $appearance, defaultIcon: .folder, inherited: contextAppearance)
            if duplicate {
                Text(studioText("此 Namespace 已在列表中，可从对应行编辑。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if !target.isEmpty && !valid {
                Text(studioText("使用 1–63 位小写字母、数字或连字符，首尾使用字母或数字。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue = workbench.storageIssue {
                StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
            }
            HStack {
                if staging != nil {
                    Text(studioText("确认后加入当前环境草稿。")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(studioText("取消"), action: close).keyboardShortcut(.cancelAction)
                Button(staging == nil ? studioText("保存") : studioText("应用到草稿")) {
                    if let staging {
                        staging.apply(target, displayName.trimmed, appearance, initialDisplayName, initialAppearance, namespace == nil)
                        close()
                    } else if workbench.saveNamespaceSettings(displayName: nameChange, appearance: appearanceChange,
                                                              for: target, in: scope) { close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || (staging == nil && nameChange == nil && appearanceChange == nil))
                .accessibilityIdentifier("namespaceEditorSave")
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .frame(width: 472)
        .onChange(of: target) {
            guard staging == nil else { return }
            displayName = savedDisplayName
            appearance = savedAppearance
        }
        .onChange(of: savedDisplayName) { old, new in
            if staging == nil, displayName == old { displayName = new }
        }
        .onChange(of: savedAppearance) { old, new in
            guard staging == nil else { return }
            if appearance.color == old.color { appearance.color = new.color }
            if appearance.icon == old.icon { appearance.icon = new.icon }
        }
    }
}

private func scopeAppearanceSource(_ name: String, inherited: Bool) -> String {
    inherited ? studioText("继承 · \(name)") : studioText("自定义 · \(name)")
}

private struct StudioScopeOptionLayout: Layout {
    private let spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = arrange(subviews, width: proposal.width ?? .greatestFiniteMagnitude)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width + 0.5 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}

struct StudioScopeAppearancePicker: View {
    @Binding var appearance: DesktopScopeAppearance
    let defaultIcon: DesktopScopeIcon
    var inherited: DesktopScopeAppearance?
    @Environment(\.colorScheme) private var scheme

    private var applied: DesktopScopeAppearance { appearance.inheriting(inherited ?? DesktopScopeAppearance()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(studioText("颜色")).font(.callout.weight(.medium)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if inherited != nil {
                        Text(scopeAppearanceSource(applied.color?.title ?? studioText("无颜色"), inherited: appearance.color == nil))
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("settingsEnvironmentColorSource")
                    }
                }
                StudioScopeOptionLayout {
                    option(inherited == nil ? studioText("无颜色") : studioText("继承 Context"), selected: appearance.color == nil,
                           id: "settingsEnvironmentColor-default", action: { appearance.color = nil }) {
                        Image(systemName: inherited == nil ? "circle.slash" : "arrow.turn.down.right")
                            .foregroundStyle(inherited?.color?.foreground ?? .secondary)
                    }
                    ForEach(DesktopScopeColor.allCases, id: \.self) { color in
                        option(color.title, selected: appearance.color == color, id: "settingsEnvironmentColor-" + color.rawValue,
                               action: { appearance.color = color }) {
                            Circle().fill(color.foreground).frame(width: 12, height: 12)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settingsEnvironmentColor")
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(studioText("图标")).font(.callout.weight(.medium)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if inherited != nil {
                        Text(scopeAppearanceSource((applied.icon ?? defaultIcon).title, inherited: appearance.icon == nil))
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("settingsEnvironmentIconSource")
                    }
                }
                StudioScopeOptionLayout {
                    option(inherited == nil ? studioText("默认图标") : studioText("继承 Context"), selected: appearance.icon == nil,
                           id: "settingsEnvironmentIcon-default", action: { appearance.icon = nil }) {
                        Image(systemName: (inherited?.icon ?? defaultIcon).rawValue)
                            .foregroundStyle(applied.color?.foreground ?? .secondary)
                    }
                    ForEach(DesktopScopeIcon.allCases, id: \.self) { icon in
                        option(icon.title, selected: appearance.icon == icon, id: "settingsEnvironmentIcon-" + icon.rawValue,
                               action: { appearance.icon = icon }) {
                            Image(systemName: icon.rawValue).foregroundStyle(applied.color?.foreground ?? .secondary)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settingsEnvironmentIcon")
            }
        }
    }

    private func option<Glyph: View>(_ title: String, selected: Bool, id: String, action: @escaping () -> Void,
                                      @ViewBuilder glyph: () -> Glyph) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let tint = applied.color?.foreground ?? palette.muted
        return Button(action: action) {
            HStack(spacing: 4) {
                glyph().font(.caption).frame(width: 13).accessibilityHidden(true)
                Text(title).font(.caption2).fixedSize(horizontal: true, vertical: false)
                Image(systemName: "checkmark").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(tint).opacity(selected ? 1 : 0).accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 27)
            .background(selected ? tint.opacity(scheme == .dark ? 0.15 : 0.10) : palette.well.opacity(0.7),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? tint.opacity(0.8) : palette.border)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .help(title)
    }
}
