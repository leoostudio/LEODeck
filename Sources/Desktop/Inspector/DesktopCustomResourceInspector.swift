import SwiftUI

struct DesktopCatalogInspectorGuide: View {
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        Group {
            if workspace.connection == nil {
                panel(Self.catalogGuidance(initialScope), state: .noContext)
            } else {
                switch workspace.catalogGuide ?? .catalog(initialScope, .loading) {
                case .catalog(let scope, let state):
                    panel(Self.catalogGuidance(scope), state: guidanceState(state),
                          detail: catalogRecovery(scope, state: state))
                case .instances(let entry, let version, let state):
                    let guidance = guidanceState(state)
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 8) {
                            typeSummary(entry, version: version)
                            DesktopInspectorGuidanceView(guide: Self.instanceGuidance(entry), state: guidance,
                                                         stateDetail: instanceRecovery(entry, version: version, state: state))
                        }
                        .inspectorGuidancePlacement(for: guidance)
                        if entry.definition != nil {
                            Divider()
                            schemaButton(entry, version: version)
                                .padding(12)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopCatalogInspectorGuide")
    }

    private func panel(_ guide: DesktopInspectorGuidance, state: DesktopInspectorGuidanceState,
                       detail: String? = nil) -> some View {
        DesktopInspectorGuidanceView(guide: guide, state: state, stateDetail: detail)
            .inspectorGuidancePlacement(for: state)
    }

    private var initialScope: DesktopCustomResourceCatalogScope {
        guard case .customResources(let request) = workspace.auxiliaryPage else { return .custom }
        return request.scope
    }

    static func catalogGuidance(_ scope: DesktopCustomResourceCatalogScope) -> DesktopInspectorGuidance {
        let custom = scope == .custom
        return .init(
            title: studioText("选择资源类型"), icon: "list.bullet.rectangle",
            what: studioText(custom
                             ? "自定义资源定义（CRD）为集群增加资源类型，并声明字段和验证规则。"
                             : "API 资源目录汇总当前集群公开的内置资源与扩展资源类型。"),
            can: studioText(custom
                            ? "查看资源定义、API 版本和字段 Schema，也可以浏览该类型的实例。"
                            : "查看 API Group、支持的版本和资源范围，并浏览该类型的实例。"),
            start: studioText(custom
                              ? "点击资源名称查看定义，或点击「查看实例」浏览对象。"
                              : "点击资源名称查看类型详情，或点击「查看实例」浏览对象。")
        )
    }

    static func instanceGuidance(_ entry: DesktopCustomResourceCatalog.Entry) -> DesktopInspectorGuidance {
        .init(title: studioText("选择一个实例"), icon: "cube",
              what: studioText("实例是此资源类型在集群中创建的具体对象。"),
              can: studioText(entry.source == .builtIn
                              ? "查看对象详情、状态和可用的相关资源。"
                              : "查看实例状态、元数据、关联事件和 YAML。"),
              start: studioText("选择一条实例，或聚焦列表行后按 Return。"))
    }

    private func guidanceState(_ state: DesktopCatalogGuideState.ListState) -> DesktopInspectorGuidanceState {
        switch state {
        case .ready: .ready
        case .loading: .loading
        case .empty: .empty
        case .filtered: .filtered
        case .unavailable(let detail): .unavailable(detail)
        case .permissionDenied(let detail): .permissionDenied(detail)
        }
    }

    private func catalogRecovery(_ scope: DesktopCustomResourceCatalogScope,
                                 state: DesktopCatalogGuideState.ListState) -> String? {
        switch state {
        case .empty where scope == .custom:
            studioText("当前 Context 没有自定义资源定义。可打开「全部 API」浏览其他资源类型。")
        case .empty:
            studioText("当前 Context 的 API 目录为空。") + " " + studioText("可以刷新列表，确认集群中的最新结果。")
        case .filtered:
            studioText("请调整 Kind、API Group 或资源名称的搜索条件。")
        case .permissionDenied where scope == .custom:
            studioText("可打开「全部 API」浏览当前可见的类型，或请管理员检查 CRD 读取权限。")
        default: nil
        }
    }

    private func instanceRecovery(_ entry: DesktopCustomResourceCatalog.Entry, version: DesktopCustomResourceCatalog.Version?,
                                  state: DesktopCatalogGuideState.ListState) -> String? {
        switch state {
        case .empty:
            if entry.namespaced || (entry.plural == "namespaces" && workspace.namespace.configuredNames != nil) {
                return studioText("可以在顶部环境栏切换命名空间，或刷新列表。")
            }
            return studioText("可以刷新列表，确认集群中的最新结果。")
        case .filtered:
            return studioText("当前范围内有实例。请调整搜索条件或状态筛选。")
        case .unavailable where version?.served != true:
            return studioText("此资源类型没有提供查询服务的 API 版本。请查看定义中的版本配置。")
        case .permissionDenied:
            return studioText("请确认当前身份是否有此类型的实例列表读取权限。")
        default: return nil
        }
    }

    private func typeSummary(_ entry: DesktopCustomResourceCatalog.Entry,
                             version: DesktopCustomResourceCatalog.Version?) -> some View {
        let group = entry.group.isEmpty ? studioText("核心 API") : entry.group
        let apiVersion = version.map { $0.served ? $0.name : studioText("\($0.name)（未提供服务）") }
        let scope = studioText(entry.namespaced ? "命名空间级" : "集群级")
        let metadata = [group, apiVersion, scope].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 3) {
            Text(entry.kind).font(.callout.weight(.semibold))
            Text(metadata).font(.caption).foregroundStyle(.secondary)
            if let summary = version?.schemaDescription, !summary.isEmpty {
                Text(summary).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(summary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private func schemaButton(_ entry: DesktopCustomResourceCatalog.Entry,
                              version: DesktopCustomResourceCatalog.Version?) -> some View {
        Button {
            guard let connection = workspace.connection else { return }
            let target = DesktopCustomResourceInspectorTarget.definition(entry, version)
            workspace.inspectCatalogResource(target, in: connection, namespace: workspace.namespace, allowEditing: false)
            if workspace.catalogInspection?.target.identity == target.identity {
                workspace.inspectorTab = .schema
            }
        } label: {
            Label(studioText("定义与 Schema"), systemImage: "doc.text")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("desktopCatalogGuideInspectDefinition")
    }
}

struct DesktopCustomResourceInspector: View {
    let target: DesktopCustomResourceInspectorTarget
    let connection: DesktopConnection
    let eventNamespace: DesktopNamespace
    @ObservedObject var workbench: WorkbenchModel
    let allowEditing: Bool
    @Binding var selectedTab: DesktopInspectorTab
    let onEdit: (DesktopResourceRow, CustomResourceEditMode) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @State private var detail: Loaded<InstanceRequest, DesktopCustomResourceDetail>?
    @State private var events: Loaded<EventRequest, [DesktopResourceRow]>?
    @State private var definitionYAML: Loaded<DefinitionRequest, String>?
    @State private var permission: Loaded<PermissionRequest, Bool>?
    @State private var detailReload = 0
    @State private var fieldJump: (request: InstanceRequest, path: [String])?
    @State private var eventReload = 0
    @State private var schemaQuery = ""
    @State private var yamlReload = 0
    @State private var permissionReload = 0

    private struct InstanceRequest: Hashable {
        let connection: DesktopConnection
        let reference: DesktopResourceReference
        let version: String?
        let columns: [DesktopCustomResourceCatalog.PrinterColumn]
        let reload: Int
    }

    private struct EventRequest: Hashable {
        let connection: DesktopConnection
        let reference: DesktopResourceReference
        let namespace: DesktopNamespace
        let reload: Int
    }

    private struct DefinitionRequest: Hashable {
        let connection: DesktopConnection
        let name: String
        let resourceVersion: String?
        let reload: Int
    }

    private struct PermissionRequest: Hashable {
        let connection: DesktopConnection
        let reference: DesktopResourceReference
        let reload: Int
    }

    private struct Loaded<Request: Equatable, Value> {
        let request: Request
        let result: Result<Value, Error>

        func result(for current: Request?) -> Result<Value, Error>? {
            request == current ? result : nil
        }
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var tabs: [DesktopInspectorTab] {
        if target.row != nil { return [.overview, .metadata, .events, .yaml] }
        if target.entry.definition != nil { return [.overview, .versions, .schema, .yaml] }
        return [.overview, .versions]
    }

    private var tab: DesktopInspectorTab { tabs.contains(selectedTab) ? selectedTab : .overview }

    private var instanceVersion: DesktopCustomResourceCatalog.Version? {
        guard let row = target.row else { return nil }
        return target.entry.versions.first { $0.name == row.reference.kind.apiVersion }
    }

    private var instanceRequest: InstanceRequest? {
        target.row.map { .init(connection: connection, reference: $0.reference,
                               version: $0.resourceVersion, columns: instanceVersion?.columns ?? [], reload: detailReload) }
    }

    private var eventRequest: EventRequest? {
        guard tab == .events, let row = target.row else { return nil }
        return .init(connection: connection, reference: row.reference, namespace: eventNamespace, reload: eventReload)
    }

    private var definitionRequest: DefinitionRequest? {
        guard tab == .yaml, target.row == nil, let definition = target.entry.definition else { return nil }
        return .init(connection: connection, name: definition.name,
                     resourceVersion: definition.resourceVersion, reload: yamlReload)
    }

    private var permissionRequest: PermissionRequest? {
        guard allowEditing, target.entry.source == .customDefinition, !workbench.isReadOnly(connection),
              let row = target.row, row.reference.uid?.isEmpty == false else { return nil }
        return .init(connection: connection, reference: row.reference, reload: permissionReload)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if tab == .yaml { yamlPane }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch tab {
                        case .overview: overview
                        case .metadata: instancePane { metadata($0) }
                        case .events: eventPane
                        case .versions: versions
                        case .schema: schema
                        case .yaml, .data, .describe, .rollout, .relations, .ingressSettings: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopCustomResourceInspector")
        .onChange(of: tab) { if tab != .yaml { fieldJump = nil } }
        .onChange(of: instanceRequest) { fieldJump = nil }
        .onChange(of: target.definitionVersion?.api) { schemaQuery = "" }
        .task(id: instanceRequest) { [request = instanceRequest] in
            guard let request else { return }
            let result = await attempt {
                try await DesktopCustomResourceCatalog.detail(for: request.reference, in: request.connection, columns: request.columns)
            }
            if !Task.isCancelled { detail = .init(request: request, result: result) }
        }
        .task(id: eventRequest) { [request = eventRequest] in
            guard let request else { return }
            let result = await attempt {
                try await DesktopResourceReader.eventOutput(for: request.reference, in: request.connection,
                                                             crossNamespaceScope: request.namespace).rows
            }
            if !Task.isCancelled { events = .init(request: request, result: result) }
        }
        .task(id: definitionRequest) { [request = definitionRequest, definition = target.entry.definition] in
            guard let request, let definition else { return }
            let result = await attempt { try await DesktopCustomResourceCatalog.definitionYAML(definition) }
            if !Task.isCancelled { definitionYAML = .init(request: request, result: result) }
        }
        .task(id: permissionRequest) { [request = permissionRequest] in
            guard let request else { return }
            let result = await attempt {
                try await ResourceMutations.canEditCustomResource(.init(connection: request.connection, resource: request.reference))
            }
            if !Task.isCancelled { permission = .init(request: request, result: result) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(contextLine)
                    .font(.caption)
                    .foregroundStyle(palette.muted)
                Text(target.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .help(target.name)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
            }
            Picker(studioText("资源详情"), selection: Binding(get: { tab }, set: { selectedTab = $0 })) {
                ForEach(tabs) { tab in Text(tab.title()).tag(tab) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .accessibilityIdentifier("desktopCustomResourceInspectorTabs")
            if target.row != nil, target.entry.source == .customDefinition { editAction }
        }
        .padding(12)
    }

    private var contextLine: String {
        if let row = target.row {
            return target.entry.kind + " / " + (row.namespace.isEmpty ? studioText("集群级") : row.namespace)
        }
        if target.entry.definition != nil { return studioText("资源定义") + " · " + studioText("只读") }
        return studioText("API 资源类型")
    }

    @ViewBuilder private var editAction: some View {
        if workbench.isReadOnly(connection) || !allowEditing {
            Label(studioText("只读模式"), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
        } else if let permissionRequest {
            switch permission?.result(for: permissionRequest) {
            case .success(true):
                if let row = target.row,
                   case .success? = detail?.result(for: instanceRequest) {
                    let mode: CustomResourceEditMode = tab == .metadata ? .metadata : .yaml
                    Button { onEdit(row, mode) } label: {
                        Label(mode == .metadata ? studioText("编辑标签与注解") : studioText("编辑 YAML"),
                              systemImage: mode == .metadata ? "tag" : "pencil")
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("desktopEditCustomResource")
                }
            case .success(false):
                Label(studioText("没有修改权限"), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
            case .failure(let error):
                Button { permissionReload += 1 } label: {
                    Label(studioText("重试权限检查"), systemImage: "exclamationmark.circle")
                }
                .controlSize(.small)
                .help(error.localizedDescription)
            case nil:
                Label(studioText("正在检查修改权限…"), systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var overview: some View {
        if target.row != nil {
            instancePane { details in
                let row = details.row
                section(studioText("实例摘要")) {
                    LabeledContent {
                        StudioStatusLabel(details.health.presentation, icon: details.health.symbol)
                    } label: {
                        Text(studioText("状态")).foregroundStyle(palette.muted)
                    }
                    .font(.caption)
                    fact(studioText("API 版本"), instanceVersion?.api.groupVersion ?? target.entry.group)
                    fact(studioText("命名空间"), row.namespace.isEmpty ? studioText("集群级") : row.namespace)
                    fact(studioText("创建时间"), row.created)
                }
                Divider()
                section(studioText("条件")) { conditions(details.conditions, health: details.health) }
                DesktopLocalGuide(label: studioText("核对实例条件"), lines: [
                    studioText("只按控制器报告的类型、状态和变化时间核对。缺少通用健康条件时，健康状态未知。")
                ] + details.generationNotes + details.conditions.map { [$0.type, $0.status, $0.lastTransitionTime].filter { !$0.isEmpty }.joined(separator: " · ") },
                actionTitle: studioText("事件"), action: { selectedTab = .events })
                if let version = instanceVersion, !version.columns.isEmpty {
                    Divider()
                    section(studioText("关键字段")) {
                        ForEach(version.columns) { column in
                            fact(column.name, details.columnValues[column.id] ?? "")
                                .help(column.description)
                        }
                    }
                }
                if !details.owners.isEmpty {
                    Divider()
                    section(studioText("上级对象")) {
                        ForEach(details.owners) { owner in
                            VStack(alignment: .leading, spacing: 3) {
                                Label(owner.kind + " / " + owner.name, systemImage: owner.controller ? "link.circle" : "link")
                                    .font(.callout)
                                    .textSelection(.enabled)
                                if !owner.apiVersion.isEmpty {
                                    Text(owner.apiVersion).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        } else {
            let entry = target.entry
            if let explanation = target.definitionVersion?.schemaDescription, !explanation.isEmpty {
                Text(explanation).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            section(studioText("资源详情")) {
                fact("Kind", entry.kind)
                fact("API Group", entry.group.isEmpty ? "core" : entry.group)
                fact(studioText("资源复数名"), entry.plural)
                fact(studioText("范围"), entry.namespaced ? studioText("命名空间级") : studioText("集群级"))
                if !entry.shortNames.isEmpty { fact(studioText("短名称"), entry.shortNames.joined(separator: ", ")) }
                if let definition = entry.definition {
                    fact(studioText("创建时间"), definition.created)
                }
            }
            if let definition = entry.definition {
                section(studioText("条件")) { conditions(definition.conditions) }
            }
        }
    }

    private func metadata(_ details: DesktopCustomResourceDetail) -> some View {
        let row = details.row
        return Group {
            instanceGuide(details)
            section(studioText("标识")) {
                fact("UID", row.reference.uid ?? "")
                fact("resourceVersion", row.resourceVersion ?? "")
            }
            section(studioText("标签")) { pairs(row.labels, emptyMessage: studioText("暂无标签")) }
            section(studioText("注解")) { pairs(row.annotations, emptyMessage: studioText("暂无注解")) }
        }
    }

    @ViewBuilder private func instanceGuide(_ details: DesktopCustomResourceDetail) -> some View {
        let hasOwners = !details.owners.isEmpty
        if hasOwners || tab != .events {
            DesktopLocalGuide(label: studioText("查看上级与事件"), lines: details.owners.map {
                $0.kind + " / " + $0.name + ($0.controller ? " · controller" : "")
            } + [studioText("先核对控制器与 Warning 事件。仅在本机定位事件给出的 spec 或 status 路径，不发送实例和注解。")],
            actionTitle: tab == .events ? studioText("上级对象") : studioText("事件"),
            action: { selectedTab = tab == .events ? .overview : .events })
        }
    }

    @ViewBuilder private var eventPane: some View {
        switch events?.result(for: eventRequest) {
        case .success(let rows):
            if case .success(let details)? = detail?.result(for: instanceRequest) { instanceGuide(details) }
            if rows.isEmpty {
                Text(studioText("当前查询范围内没有相关事件。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                let event = row.eventDetail
                VStack(alignment: .leading, spacing: 4) {
                    StudioStatusLabel(row.presentationStatus, prominent: true).font(.caption)
                    Text(event?.reason?.isEmpty == false ? event?.reason ?? row.name : row.name)
                        .font(.callout.bold()).textSelection(.enabled)
                    let time = event?.lastObserved?.formatted(.dateTime.year().month().day().hour().minute().locale(locale)) ?? row.created
                    let metadata = [event?.source ?? "", time].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !metadata.isEmpty { Text(metadata).font(.caption).foregroundStyle(.secondary) }
                    if let message = event?.message, !message.isEmpty { Text(message).textSelection(.enabled) }
                    if row.warning, let request = instanceRequest, let uid = request.reference.uid, !uid.isEmpty,
                       event?.involvedUID == uid, case .success(let details)? = detail?.result(for: request),
                       details.row.reference == request.reference, let version = request.version, !version.isEmpty,
                       details.row.resourceVersion == version, let field = event?.containerField,
                       let path = DesktopCustomEventField.path(field) {
                        DesktopLocalGuide(label: studioText("定位事件字段"), lines: [field],
                                          actionTitle: studioText("跳转到字段"), action: {
                            guard request == instanceRequest, case .success(let current)? = detail?.result(for: request),
                                  current.row.resourceVersion == version else { return }
                            fieldJump = (request, path)
                            selectedTab = .yaml
                        })
                    }
                    if let count = event?.count, count > 1 { Text(studioText("发生 \(count.formatted()) 次")).font(.caption) }
                }
                Divider()
            }
        case .failure(let error):
            failure(error, retry: { eventReload += 1 })
        case nil:
            loading(studioText("正在读取事件…"))
        }
    }

    @ViewBuilder private var versions: some View {
        let served = target.entry.versions.filter(\.served).map(\.name)
        let storage = target.entry.versions.filter(\.storage).map(\.name)
        DesktopLocalGuide(label: studioText("对比可用版本"), lines: [
            "Served · " + (served.isEmpty ? "—" : served.joined(separator: ", ")),
            target.entry.definition == nil ? studioText("仅有发现结果，无法确认存储版本。") :
                "Storage · " + (storage.isEmpty ? "—" : storage.joined(separator: ", ")),
            studioText("查询需使用提供服务的版本。存储版本与查询版本可以不同。")
        ])
        if target.entry.versions.isEmpty {
            Text(studioText("没有发现可用版本")).foregroundStyle(.secondary)
        } else {
            ForEach(target.entry.versions, id: \.name) { version in
                HStack(alignment: .firstTextBaseline) {
                    Text(version.name).font(.callout.monospaced().bold()).textSelection(.enabled)
                    Spacer(minLength: 3)
                    if version.storage { badge("Storage", symbol: "internaldrive") }
                    badge(version.served ? "Served" : studioText("未提供服务"),
                          symbol: version.served ? "checkmark.circle" : "minus.circle")
                }
                Divider()
            }
        }
    }

    @ViewBuilder private var schema: some View {
        if let version = target.definitionVersion {
            Label(version.api.groupVersion, systemImage: "list.bullet.rectangle")
                .font(.caption).foregroundStyle(.secondary)
            if let explanation = version.schemaDescription, !explanation.isEmpty {
                Text(explanation).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            let lookup = DesktopCustomResourceCatalog.SchemaField.lookup(schemaQuery, in: version.schema)
            if !version.schema.isEmpty {
                TextField("spec.items[0].name", text: $schemaQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(studioText("字段路径"))
                    .accessibilityIdentifier("desktopSchemaLookup")
                if !schemaQuery.trimmed.isEmpty, lookup?.exact != true {
                    Text(lookup == nil ? studioText("当前版本未找到该路径。") : studioText("未找到精确字段，显示最近的父级。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            let fields = schemaQuery.trimmed.isEmpty ? version.schema : [lookup?.field].compactMap { $0 }
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.path).font(.callout.monospaced().bold()).textSelection(.enabled)
                    HStack(spacing: 8) {
                        if !field.type.isEmpty { Text(field.type).font(.caption.monospaced()) }
                        if field.required { badge(studioText("必填"), symbol: "asterisk") }
                    }
                    if let value = field.defaultValue { fact(studioText("默认值"), value) }
                    if !field.description.isEmpty {
                        Text(field.description).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Divider()
            }
        }
        if target.definitionVersion?.schema.isEmpty != false {
            Text(studioText("此版本没有可显示的 Schema 字段。"))
                .font(.callout).foregroundStyle(.secondary)
            Button(studioText("查看定义 YAML")) { selectedTab = .yaml }.controlSize(.small)
        }
    }

    @ViewBuilder private var yamlPane: some View {
        Group {
            if target.row != nil {
                instancePane { details in yamlDocument(details.yaml) }
            } else {
                switch definitionYAML?.result(for: definitionRequest) {
                case .success(let text): yamlDocument(text)
                case .failure(let error): failure(error, retry: { yamlReload += 1 })
                case nil: loading(studioText("正在读取 YAML…"))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func yamlDocument(_ text: String) -> some View {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(studioText("没有可显示的 YAML 内容。"))
                .font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                if target.row == nil, let version = target.definitionVersion {
                    DesktopLocalGuide(label: studioText("定位 Schema 字段"), lines: [
                        version.api.groupVersion,
                        studioText("对照当前版本的路径、类型、必填标志和默认值。控制器行为需另行核实。")
                    ], actionTitle: "Schema", action: { selectedTab = .schema })
                }
                if case .success(let details)? = detail?.result(for: instanceRequest) { instanceGuide(details) }
                Button { workbench.copy(text) } label: {
                    Label(studioText("复制 YAML"), systemImage: "document.on.document")
                }
                .controlSize(.small)
                if let fieldJump, fieldJump.request == instanceRequest {
                    Button(studioText("返回事件")) { selectedTab = .events }.controlSize(.small)
                }
                YAMLDocumentView(text: text, fieldPath: fieldJump?.request == instanceRequest ? fieldJump?.path : nil)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                    .clipShape(.rect(cornerRadius: 6))
                    .accessibilityIdentifier("desktopCustomResourceYAML")
            }
        }
    }

    @ViewBuilder private func instancePane<Content: View>(
        @ViewBuilder content: (DesktopCustomResourceDetail) -> Content
    ) -> some View {
        switch detail?.result(for: instanceRequest) {
        case .success(let details): content(details)
        case .failure(let error): failure(error, retry: { detailReload += 1 })
        case nil: loading(studioText("正在读取资源详情…"))
        }
    }

    @ViewBuilder private func conditions(_ conditions: [DesktopCustomResourceCondition], health: DesktopCustomResourceHealth? = nil) -> some View {
        if conditions.isEmpty {
            Text(studioText("没有可用的状态条件")).foregroundStyle(.secondary)
        }
        ForEach(conditions) { condition in
            VStack(alignment: .leading, spacing: 4) {
                if let parent = condition.parent {
                    Label(parent, systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption).foregroundStyle(palette.muted)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(condition.type).font(.callout.bold())
                    Text(condition.status).font(.caption.monospaced())
                        .foregroundStyle(conditionColor(condition, health: health))
                }
                if !condition.reason.isEmpty {
                    Text(condition.reason).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if !condition.message.isEmpty { Text(condition.message).textSelection(.enabled) }
                if !condition.lastTransitionTime.isEmpty {
                    fact(studioText("上次状态转换"), condition.lastTransitionTime)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.well, in: .rect(cornerRadius: 6))
        }
    }

    private func conditionColor(_ condition: DesktopCustomResourceCondition, health: DesktopCustomResourceHealth?) -> Color {
        let readiness = ["ready", "available", "accepted", "programmed", "resolvedrefs", "established", "namesaccepted"]
        switch (condition.type.lowercased(), condition.status.lowercased()) {
        case (let type, "true") where readiness.contains(type):
            return palette.positive
        case (let type, "false") where readiness.contains(type):
            return health.map { palette.color(for: $0.presentation.severity) } ?? palette.warning
        case ("progressing", "true"), ("reconciling", "true"), ("terminating", "true"):
            return palette.warning
        case ("degraded", "true"), ("failed", "true"), ("stalled", "true"):
            return palette.critical
        default:
            return palette.muted
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(value.isEmpty ? "—" : value)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.trailing)
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    private func pairs(_ entries: [String: String], emptyMessage: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if entries.isEmpty { Text(emptyMessage).font(.callout).foregroundStyle(.secondary) }
            ForEach(entries.keys.sorted(), id: \.self) { key in
                VStack(alignment: .leading, spacing: 2) {
                    Text(key).font(.caption.monospaced().weight(.semibold))
                    Text(entries[key, default: ""]).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func badge(_ label: String, symbol: String) -> some View {
        Label(label, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(palette.reference)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(palette.well, in: .rect(cornerRadius: 5))
    }

    private func loading(_ message: String) -> some View {
        ProgressView(message).controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failure(_ error: Error, retry: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .textSelection(.enabled)
            Button(studioText("重试"), action: retry).controlSize(.small)
        }
    }

    private func attempt<Value>(_ operation: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await operation()) }
        catch { return .failure(error) }
    }
}
