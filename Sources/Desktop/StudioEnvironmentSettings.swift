import SwiftUI

struct StudioEnvironmentSettings: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var navigation: StudioSettingsNavigation
    @State private var query = ""

    private var selectedContext: KubernetesContext? {
        model.contexts.first { model.contextScope(for: $0) == navigation.environmentSelection }
    }

    private var filteredContexts: [KubernetesContext] {
        let search = query.trimmed
        guard !search.isEmpty else { return model.contexts }
        return model.contexts.filter { context in
            context.name.localizedStandardContains(search) || context.label.localizedStandardContains(search)
                || model.contextAlias(for: context)?.localizedStandardContains(search) == true
        }
    }

    var body: some View {
        if let context = selectedContext {
            let scope = model.contextScope(for: context)
            StudioEnvironmentDetail(model: model, navigation: navigation, context: context, scope: scope)
                .id(scope)
        } else {
            contextList
        }
    }

    private var contextList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Context").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                toolsLink
            }

            if model.contexts.isEmpty {
                PanelCard {
                    VStack(alignment: .leading, spacing: 8) {
                        if model.refreshing {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel(studioText("正在重新检测"))
                        }
                        Text(studioText("配置 kubeconfig 后可管理 Context 的显示名称和只读状态。"))
                            .font(.callout).foregroundStyle(.secondary)
                        if let issue = model.kubeconfigIssue {
                            Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .padding(12)
                }
            } else {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(studioText("搜索 Context"), text: $query)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("settingsEnvironmentSearch")
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))

                if filteredContexts.isEmpty {
                    Text(studioText("没有匹配的 Context。")).font(.callout).foregroundStyle(.secondary)
                } else {
                    PanelCard {
                        ForEach(filteredContexts) { context in
                            if context.id != filteredContexts.first?.id { Divider().padding(.horizontal, 12) }
                            contextRow(context)
                        }
                    }
                }
            }
        }
    }

    private var toolsLink: some View {
        Button(studioText("打开工具设置")) { navigation.section = .tools }
            .controlSize(.small)
            .accessibilityIdentifier("settingsEnvironmentTools")
    }

    private func contextRow(_ context: KubernetesContext) -> some View {
        let scope = model.contextScope(for: context)
        let displayName = model.contextAlias(for: context) ?? context.label

        return Button {
            navigation.environmentSelection = scope
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: displayName).font(.callout.weight(.medium))
                    if displayName != context.name {
                        Text(verbatim: context.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(2)
                .truncationMode(.middle)
                Spacer(minLength: 5)
                if model.preferences.isContextReadOnly(scope) {
                    Label(studioText("只读模式"), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(context.name)
        .accessibilityIdentifier("settingsEnvironmentContext." + context.name)
    }
}

private struct StudioEnvironmentDetail: View {
    private struct ContextDraft: Equatable {
        var alias: String
        var readOnly: Bool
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
    let context: KubernetesContext
    let scope: DesktopContextKey

    @State private var draft: ContextDraft
    @State private var namespaceEditor: NamespaceEditorTarget?
    @State private var refreshRequest: UUID?
    @State private var loadedNamespaces: [String] = []
    @State private var loadingNamespaces = false
    @State private var namespaceIssue: String?
    @State private var defaultNamespaceDraft: String?
    @State private var enteringDefaultNamespace = false
    @FocusState private var defaultNamespaceFocused: Bool

    init(model: WorkbenchModel, navigation: StudioSettingsNavigation, context: KubernetesContext, scope: DesktopContextKey) {
        self.model = model
        self.navigation = navigation
        self.context = context
        self.scope = scope
        _draft = State(initialValue: ContextDraft(alias: model.preferences.contextAlias(for: scope) ?? "",
                                                  readOnly: model.preferences.isContextReadOnly(scope)))
        _defaultNamespaceDraft = State(initialValue: model.preferences.contextSettings?[scope]?.defaultNamespace)
    }

    private var saved: ContextDraft {
        ContextDraft(alias: model.preferences.contextAlias(for: scope) ?? "", readOnly: model.preferences.isContextReadOnly(scope))
    }

    private var connection: KubernetesConnection? { model.connection(for: context) }
    private var savedDefaultNamespace: String? { model.preferences.contextSettings?[scope]?.defaultNamespace }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Button {
                navigation.environmentSelection = nil
            } label: {
                Label(studioText("Context 列表"), systemImage: "chevron.left")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("settingsEnvironmentBack")
            contextCard
            namespacesCard
        }
        .onChange(of: saved) { old, new in
            if draft.alias == old.alias { draft.alias = new.alias }
            if draft.readOnly == old.readOnly { draft.readOnly = new.readOnly }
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
            StudioNamespaceAliasEditor(workbench: model, scope: scope, namespace: target.namespace) {
                namespaceEditor = nil
            }
        }
    }

    private var contextCard: some View {
        let authentication = model.awsAuthentication(for: context)
        return PanelCard {
            VStack(alignment: .leading, spacing: 9) {
                Text(verbatim: context.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settingsEnvironmentContextName")
                Text(studioText("集群 \(context.context.cluster) · 用户 \(context.context.user)"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                LabeledContent(studioText("显示名称")) {
                    TextField(studioText("显示名称"), text: $draft.alias, prompt: Text(verbatim: context.label))
                        .labelsHidden()
                        .accessibilityIdentifier("settingsEnvironmentContextAlias")
                }
                Toggle(studioText("此 Context 只读"), isOn: $draft.readOnly)
                    .accessibilityIdentifier("settingsEnvironmentReadOnly")
                HStack(spacing: 10) {
                    Button {
                        navigation.awsContextName = context.name
                        navigation.section = .aws
                    } label: {
                        Text(authentication.map { "AWS / EKS · \($0.label)" } ?? studioText("AWS / EKS 集成"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help(studioText("打开此 Context 的 AWS 认证设置"))
                    .accessibilityIdentifier("settingsEnvironmentAWS")
                    Spacer()
                    Button(studioText("保存")) { saveContext() }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.alias.trimmed == saved.alias && draft.readOnly == saved.readOnly)
                        .accessibilityIdentifier("settingsEnvironmentSaveContext")
                }
                .controlSize(.small)
            }
            .padding(12)
        }
    }

    private var namespacesCard: some View {
        let aliases = model.namespaceDisplayNames(in: scope)
        let inherited = model.preferences.workspaceNamespace(for: context, kubeconfig: scope.kubeconfig)
        let names = Set(loadedNamespaces + [context.context.namespace ?? "default", inherited.name])
            .union(aliases.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return PanelCard {
            HStack(spacing: 8) {
                Text("Namespace").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if loadingNamespaces {
                    ProgressView().controlSize(.small).accessibilityLabel(studioText("正在读取 Namespace"))
                }
                Button(studioText("读取 Namespace")) {
                    loadingNamespaces = true
                    refreshRequest = UUID()
                }
                .disabled(connection == nil || loadingNamespaces)
                .accessibilityIdentifier("settingsEnvironmentLoadNamespaces")
                Button {
                    namespaceEditor = .add
                } label: {
                    Image(systemName: "plus")
                }
                .help(studioText("为已知 Namespace 添加别名"))
                .accessibilityLabel(studioText("为已知 Namespace 添加别名"))
                .accessibilityIdentifier("settingsEnvironmentAddNamespace")
            }
            .controlSize(.small)
            .padding(12)

            Divider().padding(.horizontal, 12)
            defaultNamespaceSettings(names: names, aliases: aliases, resolved: inherited)

            if let namespaceIssue {
                Text(namespaceIssue)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.bottom, 8)
                    .accessibilityIdentifier("settingsEnvironmentNamespaceIssue")
            }

            ForEach(names, id: \.self) { name in
                Divider().padding(.horizontal, 12)
                Button {
                    namespaceEditor = .existing(name)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            if let alias = aliases[name], alias != name {
                                Text(verbatim: alias).font(.callout.weight(.medium))
                                Text(verbatim: name).font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text(verbatim: name).font(.callout)
                            }
                        }
                        .lineLimit(2)
                        .truncationMode(.middle)
                        Spacer(minLength: 5)
                        Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityIdentifier("settingsEnvironmentNamespace." + name)
            }
        }
    }

    private func defaultNamespaceSettings(names: [String], aliases: [String: String], resolved: NamespaceDefault) -> some View {
        let proposed = defaultNamespaceDraft?.trimmed
        let valid = proposed.map(KubernetesResourceKind.validNamespace) ?? true
        let source = resolved.source.title
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(studioText("默认 Namespace")).font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Menu {
                    Button(studioText("继承")) {
                        defaultNamespaceDraft = nil
                        enteringDefaultNamespace = false
                    }
                    Divider()
                    ForEach(names, id: \.self) { name in
                        Button(namespaceTitle(name, aliases: aliases)) {
                            defaultNamespaceDraft = name
                            enteringDefaultNamespace = false
                        }
                    }
                    Divider()
                    Button(studioText("指定 Namespace…")) {
                        defaultNamespaceDraft = defaultNamespaceDraft ?? ""
                        enteringDefaultNamespace = true
                        defaultNamespaceFocused = true
                    }
                } label: {
                    Text(defaultNamespaceDraft.flatMap { $0.isEmpty ? nil : namespaceTitle($0, aliases: aliases) }
                         ?? (enteringDefaultNamespace ? studioText("指定 Namespace…") : studioText("继承")))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityIdentifier("settingsEnvironmentDefaultNamespace")
                Button(studioText("保存")) {
                    if model.saveDefaultNamespace(proposed, for: scope) {
                        defaultNamespaceDraft = proposed
                        enteringDefaultNamespace = false
                    }
                }
                .disabled(!valid || proposed == savedDefaultNamespace)
                .accessibilityIdentifier("settingsEnvironmentSaveDefaultNamespace")
            }
            .controlSize(.small)
            if enteringDefaultNamespace {
                TextField(studioText("命名空间名称"), text: Binding(get: { defaultNamespaceDraft ?? "" },
                                                                  set: { defaultNamespaceDraft = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .focused($defaultNamespaceFocused)
                    .accessibilityIdentifier("settingsEnvironmentDefaultNamespaceName")
            }
            Text(studioText("新工作台将使用 \(namespaceTitle(resolved.name, aliases: aliases)) · \(source)"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settingsEnvironmentNamespaceSource")
        }
        .padding(12)
    }

    private func namespaceTitle(_ name: String, aliases: [String: String]) -> String {
        guard let alias = aliases[name], alias != name else { return name }
        return "\(alias) (\(name))"
    }

    private func saveContext() {
        let alias = draft.alias.trimmed
        let nameChange = alias == saved.alias ? nil : alias
        let policyChange = draft.readOnly == saved.readOnly ? nil : draft.readOnly
        if model.saveContextSettings(displayName: nameChange, readOnly: policyChange, for: scope) { draft.alias = alias }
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

struct StudioNamespaceAliasEditor: View {
    @ObservedObject var workbench: WorkbenchModel
    let scope: DesktopContextKey
    let namespace: String?
    let close: () -> Void
    private let savedDisplayName: String
    @State private var enteredName = ""
    @State private var displayName: String

    init(workbench: WorkbenchModel, scope: DesktopContextKey, namespace: String?, close: @escaping () -> Void) {
        self.workbench = workbench
        self.scope = scope
        self.namespace = namespace
        self.close = close
        let aliases = workbench.namespaceDisplayNames(in: scope)
        savedDisplayName = namespace.flatMap { aliases[$0] } ?? ""
        _displayName = State(initialValue: savedDisplayName)
    }

    private var target: String { namespace ?? enteredName.trimmed }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(namespace == nil ? studioText("为已知 Namespace 添加别名") : studioText("编辑显示名称"))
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
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("显示名称")).font(.callout.weight(.medium))
                TextField(studioText("显示名称"), text: $displayName, prompt: Text(verbatim: target))
                    .accessibilityIdentifier("namespaceEditorDisplayName")
                if namespace != nil {
                    Text(studioText("留空时显示命名空间的真实名称。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let issue = workbench.storageIssue {
                StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
            }
            HStack {
                Spacer()
                Button(studioText("取消"), action: close).keyboardShortcut(.cancelAction)
                Button(studioText("保存")) {
                    if workbench.saveNamespaceDisplayName(displayName, for: target, in: scope) { close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!KubernetesResourceKind.validNamespace(target) || displayName.trimmed == savedDisplayName)
                .accessibilityIdentifier("namespaceEditorSave")
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .frame(width: 360)
    }
}
