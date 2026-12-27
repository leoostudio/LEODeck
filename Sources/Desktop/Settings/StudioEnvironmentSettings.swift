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
        _defaultNamespaceDraft = State(initialValue: model.preferences.contextSettings?[scope]?.defaultNamespace)
    }

    private var saved: ContextDraft {
        ContextDraft(alias: model.preferences.contextAlias(for: scope) ?? "", readOnly: model.isReadOnly(scope),
                     operationPolicy: model.preferences.contextSettings?[scope]?.operationPolicy ?? .init(),
                     appearance: model.preferences.contextAppearance(in: scope))
    }
    private var connection: KubernetesConnection? { model.connection(for: context) }
    private var savedDefaultNamespace: String? { model.preferences.contextSettings?[scope]?.defaultNamespace }
    private var proposedDefaultNamespace: String? { defaultNamespaceDraft?.trimmed }
    private var validDefaultNamespace: Bool { proposedDefaultNamespace.map(KubernetesResourceKind.validNamespace) ?? true }
    private var hasChanges: Bool {
        draft.alias.trimmed != saved.alias || draft.readOnly != saved.readOnly
            || draft.operationPolicy != saved.operationPolicy || draft.appearance != saved.appearance
            || proposedDefaultNamespace != savedDefaultNamespace || !namespaceChanges.isEmpty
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
        return StudioScopeCapsulePreview(contextName: displayName, namespaceName: namespaceAlias(name) ?? name,
                                         contextAppearance: draft.appearance,
                                         namespaceAppearance: namespaceAppearance(name).inheriting(draft.appearance))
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
                        HStack(alignment: .top, spacing: 11) {
                            identityPane.frame(maxWidth: .infinity)
                            namespacePane.frame(maxWidth: .infinity)
                        }
                    } else {
                        compactScopePreview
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
            .disabled(!validDefaultNamespace)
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
            PanelCard { defaultNamespaceSettings }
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
                        Button { removeNamespace(name) } label: {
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
                if configured && name == namespaceDefault.name {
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
            } else {
                Text(studioText("新工作台将使用 \(namespaceTitle(namespaceDefault.name)) · \(namespaceDefault.source.title)"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settingsEnvironmentNamespaceSource")
            }
        }
        .padding(10)
    }

    private var defaultNamespaceLabel: some View {
        Text(studioText("默认 Namespace")).font(.callout.weight(.medium))
    }

    private var defaultNamespaceMenu: some View {
        Menu {
            Button(studioText("继承配置")) {
                defaultNamespaceDraft = nil
                enteringDefaultNamespace = false
            }
            Divider()
            ForEach(namespaceChoices, id: \.self) { name in
                Button {
                    defaultNamespaceDraft = name
                    enteringDefaultNamespace = false
                } label: {
                    DesktopScopeLabel(title: namespaceTitle(name), appearance: namespaceAppearance(name).inheriting(draft.appearance), defaultIcon: .folder)
                }
            }
            Divider()
            Button(studioText("指定 Namespace…")) {
                defaultNamespaceDraft = defaultNamespaceDraft ?? ""
                enteringDefaultNamespace = true
                defaultNamespaceFocused = true
            }
        } label: {
            Text(proposedDefaultNamespace.flatMap { $0.isEmpty ? nil : namespaceTitle($0) }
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
                if hasChanges { Text(studioText("有未保存的修改。")).font(.caption).foregroundStyle(.secondary) }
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
                    .buttonStyle(.borderedProminent).disabled(!hasChanges || !validDefaultNamespace)
                    .accessibilityIdentifier("settingsEnvironmentSaveContext")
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
        guard validDefaultNamespace else { return false }
        let name = draft.alias.trimmed
        let defaultUpdate: DesktopDefaultNamespaceUpdate = proposedDefaultNamespace == savedDefaultNamespace
            ? .unchanged : .set(proposedDefaultNamespace)
        guard model.saveContextSettings(displayName: name == saved.alias ? nil : name,
                                        readOnly: draft.readOnly == saved.readOnly ? nil : draft.readOnly,
                                        appearance: draft.appearance == saved.appearance ? nil : draft.appearance,
                                        operationPolicy: draft.operationPolicy == saved.operationPolicy ? nil : draft.operationPolicy,
                                        defaultNamespace: defaultUpdate, namespaceChanges: namespaceChanges,
                                        for: scope) else { return false }
        resetDraft()
        savedFeedback = true
        return true
    }

    private func resetDraft() {
        draft = saved
        defaultNamespaceDraft = savedDefaultNamespace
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
