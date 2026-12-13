import SwiftUI

struct KubernetesConfigurationList: View {
    @ObservedObject var model: WorkbenchModel
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let saveYAMLFile: (String, @escaping (URL?) -> Void) -> Void
    let back: () -> Void
    @Binding var activity: ConfigurationEditorActivity

    @Environment(\.colorScheme) private var scheme
    @State private var search = ""
    @State private var newName = ""
    @State private var destination: Destination?
    @State private var completion: String?
    @State private var generation = 0
    @State private var loaded: LoadedInventory?
    @State private var selecting = false
    @State private var selected: Set<KubernetesResource> = []

    private struct Request: Hashable {
        let scope: KubernetesLookupScope
        let generation: Int
    }

    private struct LoadedInventory {
        let request: Request
        let inventory: ConfigurationInventory
    }

    private struct Action {
        let id = UUID()
        let operation: ConfigurationOperation
        let resource: KubernetesResource
        let scope: KubernetesLookupScope
        var imported: ConfigurationYAMLImport?
    }

    private enum Destination {
        case newResource(KubernetesResourceKind, KubernetesLookupScope)
        case action(Action)
        case importYAML(UUID, KubernetesLookupScope)
        case exportYAML(UUID, [KubernetesResource], KubernetesLookupScope)
        case batchReview(UUID, ConfigurationYAMLBatch)
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var request: Request? {
        guard let scope = model.kubernetesLookupScope else { return nil }
        return Request(scope: scope, generation: generation)
    }

    var body: some View {
        Group {
            switch destination {
            case .newResource(let kind, let scope):
                newResourceForm(kind, in: scope)
            case .action(let action):
                KubernetesConfigurationEditor(
                    model: model, resource: action.resource, scope: action.scope, operation: action.operation,
                    imported: action.imported, back: returnToList, onCompleted: { finish(action) },
                    activityChanged: { state in
                        guard case .action(let current) = destination, current.id == action.id else { return }
                        activity = state
                    }
                )
                .id(action.id)
            case .importYAML(let id, let scope):
                ConfigurationYAMLImportView(model: model, scope: scope, chooseFile: chooseFile, back: returnToList) { staged in
                    guard case .importYAML(let current, _) = destination, current == id,
                          scope == model.kubernetesLookupScope else { return }
                    if let change = staged.singleChange {
                        destination = .action(Action(operation: change.review.operation, resource: change.resource,
                                                     scope: scope, imported: change))
                    } else {
                        destination = .batchReview(UUID(), staged)
                    }
                }
                .id(id)
            case .exportYAML(let id, let resources, let scope):
                ConfigurationYAMLExportView(model: model, resources: resources, scope: scope, saveYAMLFile: saveYAMLFile,
                                            back: returnToList) {
                    guard case .exportYAML(let current, _, _) = destination, current == id else { return }
                    if resources.count == 1, let resource = resources.first {
                        completion = studioText("已导出 ") + resource.name
                    } else {
                        completion = studioText("已导出 \(resources.count) 个资源")
                    }
                    returnToList()
                }
                .id(id)
            case .batchReview(let id, let batch):
                ConfigurationYAMLBatchReviewView(model: model, batch: batch, back: returnToList) { results in
                    guard case .batchReview(let current, _) = destination, current == id else { return }
                    let counts = results.reduce(into: (saved: 0, attention: 0)) { counts, result in
                        switch result.outcome {
                        case .saved: counts.saved += 1
                        case .failed: counts.attention += 1
                        case .unchanged: break
                        }
                    }
                    completion = studioText("批量导入 · \(counts.saved) 项已提交")
                        + (counts.attention == 0 ? "" : studioText(" · \(counts.attention) 项需核对"))
                    generation += 1
                }
                .id(id)
            case nil:
                list
            }
        }
        .onChange(of: model.kubernetesLookupScope) {
            if !activity.protected { returnToList() }
            completion = nil
            loaded = nil
            selected.removeAll()
            selecting = false
            generation += 1
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            listHeader
                .padding(.horizontal, 16)
                .padding(.top, 15)
                .padding(.bottom, 10)
            Divider().overlay(palette.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if let completion {
                        Label(completion, systemImage: "checkmark.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.positive)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    listing
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .task(id: request) {
            guard let request else { return }
            let inventory = await model.configurationInventory(in: request.scope)
            guard !Task.isCancelled, request == self.request else { return }
            loaded = LoadedInventory(request: request, inventory: inventory)
            let available = ConfigurationInventory.kinds.flatMap { inventory.matching("", kind: $0) }
            selected.formIntersection(available)
        }
    }

    private var readOnly: Bool { model.isReadOnly(model.activeContext?.name) }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            backButton(studioText("命令"), action: back)
            HStack(spacing: 8) {
                Text(studioText("配置管理"))
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    completion = nil
                    generation += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(request == nil)
                .accessibilityLabel(studioText("刷新配置管理列表"))
                .help(studioText("刷新"))
                Button(selecting ? studioText("取消多选") : studioText("多选")) {
                    selecting.toggle()
                    if !selecting { selected.removeAll() }
                }
                .buttonStyle(.borderless)
                .disabled(request == nil)
                Button(studioText("导入 YAML")) {
                    guard !readOnly, let request else { return }
                    destination = .importYAML(UUID(), request.scope)
                }
                .buttonStyle(.borderless)
                .disabled(request == nil || readOnly)
                Menu {
                    ForEach(ConfigurationInventory.kinds, id: \.self) { kind in
                        Button(kind.title) { startNew(kind) }
                    }
                } label: {
                    Text(studioText("新建"))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(request == nil || readOnly)
                .accessibilityLabel(studioText("新建配置资源"))
            }
            if let scope = model.kubernetesLookupScope { scopeLabels(scope) }
            if readOnly { Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary) }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
                TextField(studioText("搜索名称"), text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .accessibilityIdentifier("configurationSearch")
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(studioText("清除名称搜索"))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(palette.well, in: RoundedRectangle(cornerRadius: 7))
            if selecting {
                HStack {
                    Text(studioText("已选 \(selected.count) 项"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.muted)
                    Spacer()
                    Button(studioText("导出所选")) {
                        guard let request else { return }
                        let resources = selected.sorted {
                            ($0.kind.rawValue, $0.name) < ($1.kind.rawValue, $1.name)
                        }
                        export(resources, in: request.scope)
                    }
                    .buttonStyle(.bordered)
                    .disabled(selected.isEmpty)
                }
            }
        }
    }

    @ViewBuilder
    private var listing: some View {
        if request == nil {
            Text(studioText("请先在「环境」中选择 Context 和 Namespace，并确认 kubectl 可用。"))
                .font(.system(size: 12))
                .foregroundStyle(palette.muted)
        } else if let loaded, loaded.request == request {
            ForEach(ConfigurationInventory.kinds, id: \.self) { kind in
                group(kind, inventory: loaded.inventory, scope: loaded.request.scope)
            }
        } else {
            ProgressView(studioText("正在读取配置资源…"))
                .controlSize(.small)
        }
    }

    private func group(_ kind: KubernetesResourceKind, inventory: ConfigurationInventory,
                       scope: KubernetesLookupScope) -> some View {
        let matches = inventory.matching(search, kind: kind)
        return VStack(alignment: .leading, spacing: 6) {
            Text(kind.title)
                .font(.system(size: 12, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if inventory.names[kind] == nil {
                Label(studioText("列表读取失败。请检查权限后刷新。"), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.warning)
            } else if matches.isEmpty {
                Text(search.trimmed.isEmpty ? studioText("当前 Namespace 中没有此类资源。") : studioText("没有匹配的名称。"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.muted)
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(matches, id: \.self) { resource in
                        row(resource, in: scope)
                    }
                }
            }
        }
    }

    private func row(_ resource: KubernetesResource, in scope: KubernetesLookupScope) -> some View {
        PanelCard {
            HStack(spacing: 6) {
                Button {
                    if selecting {
                        if selected.remove(resource) == nil { selected.insert(resource) }
                    } else {
                        open(.edit, resource: resource, in: scope)
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: rowIcon(resource))
                            .foregroundStyle(selecting && selected.contains(resource) ? palette.ink : palette.muted)
                            .accessibilityHidden(true)
                        Text(verbatim: resource.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(readOnly && !selecting)
                .accessibilityLabel((selecting ? studioText("选择 ") : studioText("编辑 ")) + resource.kind.title + " " + resource.name)
                .accessibilityAddTraits(selecting && selected.contains(resource) ? .isSelected : [])
                .help(resource.name)

                if !selecting {
                    Menu {
                        Button(studioText("编辑")) { open(.edit, resource: resource, in: scope) }.disabled(readOnly)
                        Button(studioText("导出 YAML")) { export([resource], in: scope) }
                        Button(studioText("删除"), role: .destructive) { open(.delete, resource: resource, in: scope) }.disabled(readOnly)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(resource.name + studioText(" 的操作"))
                    .help(studioText("资源操作"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
        }
    }

    private func rowIcon(_ resource: KubernetesResource) -> String {
        if selecting { return selected.contains(resource) ? "checkmark.square.fill" : "square" }
        return resource.kind == .secret ? "lock" : "doc.text"
    }

    private func export(_ resources: [KubernetesResource], in scope: KubernetesLookupScope) {
        guard !resources.isEmpty, scope == model.kubernetesLookupScope else { return }
        destination = .exportYAML(UUID(), resources, scope)
    }

    private func newResourceForm(_ kind: KubernetesResourceKind, in scope: KubernetesLookupScope) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            backButton(studioText("配置管理"), action: returnToList)
            Text(studioText("新建 ") + kind.title)
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            scopeLabels(scope)
            TextField(kind.title + studioText(" 名称"), text: $newName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .onSubmit { openDraft(kind, in: scope) }
            if !newName.trimmed.isEmpty && !KubernetesConfiguration.validObjectName(newName.trimmed) {
                Text(ConfigurationFailure.invalidName.errorDescription ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.warning)
            }
            Button(studioText("填写键值")) { openDraft(kind, in: scope) }
                .buttonStyle(.borderedProminent)
                .disabled(!KubernetesConfiguration.validObjectName(newName.trimmed))
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scopeLabels(_ scope: KubernetesLookupScope) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Context · \(scope.context.name)")
            Text("Namespace · \(scope.namespace)")
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(palette.muted)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func backButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: "chevron.left")
                .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(.plain)
    }

    private func startNew(_ kind: KubernetesResourceKind) {
        guard !readOnly, let request else { return }
        newName = ""
        destination = .newResource(kind, request.scope)
    }

    private func openDraft(_ kind: KubernetesResourceKind, in scope: KubernetesLookupScope) {
        let name = newName.trimmed
        guard KubernetesConfiguration.validObjectName(name) else { return }
        open(.create, resource: .init(kind: kind, name: name), in: scope)
    }

    private func open(_ operation: ConfigurationOperation, resource: KubernetesResource, in scope: KubernetesLookupScope) {
        guard !readOnly, scope == model.kubernetesLookupScope else { return }
        destination = .action(Action(operation: operation, resource: resource, scope: scope))
    }

    private func returnToList() {
        activity = .init()
        destination = nil
    }

    private func finish(_ action: Action) {
        guard case .action(let current) = destination, current.id == action.id else { return }
        guard action.scope == model.kubernetesLookupScope else {
            returnToList()
            return
        }
        let verb: String
        switch action.operation {
        case .create: verb = studioText("已创建")
        case .edit: verb = studioText("已保存")
        case .delete: verb = studioText("已提交删除")
        }
        completion = verb + " " + action.resource.kind.title + " " + action.resource.name
        generation += 1
        returnToList()
    }
}
