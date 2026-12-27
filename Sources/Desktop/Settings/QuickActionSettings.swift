import AppKit
import SwiftUI

@MainActor
final class StudioQuickActionWindowController: NSWindowController, NSWindowDelegate {
    private let didClose: () -> Void

    init(model: WorkbenchModel, didClose: @escaping () -> Void) {
        self.didClose = didClose
        let size = NSSize(width: 980, height: 600)
        let minimum = NSSize(width: 780, height: 470)
        let frameName = "LEOStudioQuickActionLayoutWindow"
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        let host = NSHostingController(rootView: QuickActionSettings(model: model)
            .padding(18)
            .frame(minWidth: minimum.width, minHeight: minimum.height)
            .studioLocalized())
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.contentMinSize = minimum
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(size)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        updateLocalizedLabels()
    }

    required init?(coder: NSCoder) { nil }

    func updateLocalizedLabels() { window?.title = studioText("快捷操作布局") }

    func windowWillClose(_ notification: Notification) { didClose() }
}

struct QuickActionSettings: View {
    @ObservedObject var model: WorkbenchModel
    @State private var draft: QuickActionLayout
    @State private var savedLayout: QuickActionLayout
    @State private var search = ""
    @State private var selectedGroup: UUID?
    @State private var selectedItem: UUID?
    @State private var dropFrames: [QuickLayoutDropTarget: CGRect] = [:]
    @State private var activeDrop: QuickLayoutDropTarget?
    @State private var scrollHeight: CGFloat = 0

    init(model: WorkbenchModel) {
        self.model = model
        let layout = model.quickActions
        _draft = State(initialValue: layout)
        _savedLayout = State(initialValue: layout)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                library.frame(width: 174)
                Divider()
                editor.frame(minWidth: 228, maxWidth: .infinity)
                Divider()
                preview.frame(minWidth: 250, idealWidth: 300, maxWidth: 360)
            }
            if let issue = model.storageIssue {
                StudioStatusLabel(StudioStatus(title: issue, severity: .attention))
            }
            if savedLayout != model.quickActions {
                StudioStatusLabel(StudioStatus(title: studioText("布局已在其他位置更新。取消当前修改后可载入最新布局。"), severity: .attention))
            }
            HStack {
                Button(studioText("恢复默认")) {
                    draft = .standard
                    selectedGroup = draft.groups.first?.id
                    selectedItem = nil
                }
                .accessibilityIdentifier("quickRestore")
                Spacer()
                Button(studioText("取消"), action: discardDraft)
                    .disabled(draft == savedLayout && savedLayout == model.quickActions)
                    .accessibilityIdentifier("quickCancel")
                Button(studioText("应用")) {
                    guard savedLayout == model.quickActions, model.saveQuickActions(draft) else { return }
                    savedLayout = model.quickActions
                    draft = savedLayout
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft == savedLayout || savedLayout != model.quickActions)
                .accessibilityIdentifier("quickApply")
            }
        }
        .controlSize(.small)
        .onChange(of: model.quickActions) { _, layout in
            if layout != savedLayout, draft == savedLayout || draft == layout { discardDraft() }
        }
    }

    private func discardDraft() {
        savedLayout = model.quickActions
        draft = savedLayout
        selectedGroup = nil
        selectedItem = nil
    }

    private var library: some View {
        let pinned = Set(draft.groups.flatMap(\.items).map(\.action))
        return VStack(alignment: .leading, spacing: 8) {
            Text(studioText("操作库")).font(.headline)
            TextField(studioText("搜索操作"), text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("quickLibrarySearch")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(QuickActionCategory.allCases) { category in
                        let actions = category == .favorites
                            ? model.preferences.favorites.map { QuickAction.favorite($0.id) } : category.builtIns
                        let available = actions.filter { action in
                            !pinned.contains(action)
                                && (search.trimmed.isEmpty || action.title(in: model).localizedStandardContains(search.trimmed))
                        }
                        if !available.isEmpty {
                            Text(category.title).font(.caption.bold()).foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(available, id: \.self) { action in
                                libraryAction(action)
                            }
                        }
                    }
                }
            }
        }
    }

    private func libraryAction(_ action: QuickAction) -> some View {
        let title = action.title(in: model)
        return Button { add(action) } label: {
            HStack(spacing: 5) {
                Image(systemName: action.decoration.icon).frame(width: 16)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "plus")
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(studioText("添加 \(title)"))
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(studioText("当前布局")).font(.headline)
                Spacer()
                Picker(studioText("布局"), selection: $draft.columns) {
                    Text(studioText("单列")).tag(1)
                    Text(studioText("双列")).tag(2)
                }
                .labelsHidden()
                .accessibilityLabel(studioText("布局"))
                .accessibilityIdentifier("quickColumns")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($draft.groups) { $group in groupEditor($group) }
                    if !draft.groups.isEmpty {
                        Text(studioText("拖到此处移至最后"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 22)
                            .modifier(dropRegion(.end))
                    }
                }
                .padding(1)
            }
            .coordinateSpace(name: QuickLayoutRegion.space)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scrollHeight = $0 }
            if let group = draft.groups.firstIndex(where: { $0.id == selectedGroup }),
               let item = draft.groups[group].items.firstIndex(where: { $0.id == selectedItem }) {
                itemOptions($draft.groups[group].items[item])
            } else {
                Text(studioText("从操作库添加快捷入口，或点选当前布局中的操作来编辑。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                let group = QuickActionGroup()
                draft.groups.append(group)
                selectedGroup = group.id
                selectedItem = nil
            } label: {
                Label(studioText("添加分组"), systemImage: "plus")
            }
            .accessibilityIdentifier("quickAddGroup")
        }
    }

    private func groupEditor(_ binding: Binding<QuickActionGroup>) -> some View {
        let group = binding.wrappedValue
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                dragHandle(.group(group.id), label: studioText("拖动分组 \(group.title)"))
                TextField(studioText("分组名称"), text: binding.name, prompt: Text(group.title))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("quickGroupName")
                Menu {
                    Button(studioText("选择分组")) { selectedGroup = group.id; selectedItem = nil }
                    Button(studioText("上移")) { nudgeGroup(group.id, by: -1) }
                        .disabled(draft.groups.first?.id == group.id)
                    Button(studioText("下移")) { nudgeGroup(group.id, by: 1) }
                        .disabled(draft.groups.last?.id == group.id)
                    Divider()
                    Button(studioText("移除分组"), role: .destructive) { remove(group: group.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(studioText("分组选项 \(group.title)"))
            }
            .modifier(dropRegion(.group(group.id)))
            ForEach(group.items) { item in itemRow(item, in: group) }
            if group.items.isEmpty {
                Button(studioText("添加或拖入操作")) {
                    selectedGroup = group.id
                    selectedItem = nil
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 24)
                .modifier(dropRegion(.emptyGroup(group.id)))
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selectedGroup == group.id ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.07)))
    }

    private func itemRow(_ item: QuickActionItem, in group: QuickActionGroup) -> some View {
        let name = item.action.title(in: model)
        return HStack(spacing: 5) {
            dragHandle(.item(item.id), label: studioText("拖动操作 \(name)"))
            Button {
                selectedGroup = group.id
                selectedItem = item.id
            } label: {
                Label(name, systemImage: item.action.decoration.icon)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(studioText("配置 \(name)"))
            .accessibilityAddTraits(selectedItem == item.id ? [.isSelected] : [])
            Menu {
                Button(studioText("上移")) { nudgeItem(item.id, in: group.id, by: -1) }
                    .disabled(group.items.first?.id == item.id)
                Button(studioText("下移")) { nudgeItem(item.id, in: group.id, by: 1) }
                    .disabled(group.items.last?.id == item.id)
                if draft.groups.count > 1 {
                    Menu(studioText("移到分组")) {
                        ForEach(draft.groups.filter { $0.id != group.id }) { destination in
                            Button(destination.title) { move(item.id, to: destination.id) }
                        }
                    }
                }
                Divider()
                Button(studioText("移除操作"), role: .destructive) {
                    guard let groupIndex = draft.groups.firstIndex(where: { $0.id == group.id }) else { return }
                    draft.groups[groupIndex].items.removeAll { $0.id == item.id }
                    if selectedItem == item.id { selectedItem = nil }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(studioText("操作选项 \(name)"))
        }
        .padding(.vertical, 3)
        .padding(.leading, 8)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(selectedItem == item.id ? Color.accentColor.opacity(0.17) : .clear))
        .modifier(dropRegion(.item(group: group.id, item: item.id)))
    }

    @ViewBuilder private func itemOptions(_ item: Binding<QuickActionItem>) -> some View {
        let action = item.wrappedValue.action
        if !action.destinations.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Picker(studioText("优先打开"), selection: item.destination) {
                    Text(studioText("默认")).tag(nil as QuickActionDestination?)
                    ForEach(action.destinations) { Text($0.title).tag(Optional($0)) }
                }
                if case .preset(let preset) = action, preset.showsLogs {
                    Picker(studioText("时间范围"), selection: item.logRange) {
                        Text(studioText("默认")).tag(nil as PodLogRange?)
                        ForEach(PodLogRange.allCases) { Text($0.title).tag(Optional($0)) }
                    }
                    .accessibilityIdentifier("quickLogRange")
                } else if action == .preset(.forward) {
                    TextField(studioText("默认本机端口"), text: Binding(
                        get: { item.wrappedValue.localPort.map(String.init) ?? "" },
                        set: { value in
                            if value.isEmpty { item.wrappedValue.localPort = nil }
                            else if let port = Int(value), (1...65535).contains(port) {
                                item.wrappedValue.localPort = port
                            }
                        }
                    ), prompt: Text(studioText("自动分配")))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("quickLocalPort")
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(studioText("实时预览")).font(.headline)
            DesktopLocalGuide(label: studioText("预览执行目标"), lines: [
                studioText("此处为示例环境。实际运行前核对 Context、命名空间、只读状态和命令中的显式目标。"),
                studioText("切换环境或写入可能改变后续操作的范围。预览不会执行命令。")
            ])
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label("demo-cluster  /  demo", systemImage: "switch.2")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1)
                    Divider()
                    QuickActionGrid(layout: draft) { item in
                        Button {
                            selectedGroup = draft.groups.first { $0.items.contains { $0.id == item.id } }?.id
                            selectedItem = item.id
                        } label: {
                            QuickActionTileLabel(title: item.action.title(in: model), icon: item.action.decoration.icon,
                                                 indicator: item.action.indicator)
                        }
                        .buttonStyle(PanelPressStyle())
                        .overlay {
                            if selectedItem == item.id {
                                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor)
                                    .allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel(studioText("预览 \(item.action.title(in: model))"))
                    }
                    Divider()
                    HStack {
                        Label(studioText("打开工作台"), systemImage: "macwindow")
                        Spacer()
                        Text(studioText("全部操作"))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityIdentifier("quickPreview")
        }
    }

    private func dragHandle(_ entry: QuickLayoutDrag, label: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .foregroundStyle(.secondary)
            .frame(width: 19, height: 24)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(QuickLayoutRegion.space))
                .onChanged { drag in activeDrop = dropTarget(for: entry, at: drag.location) }
                .onEnded { drag in
                    defer { activeDrop = nil }
                    if let target = dropTarget(for: entry, at: drag.location) { drop(entry, at: target) }
                })
            .accessibilityLabel(label)
            .help(label)
    }

    private func dropRegion(_ target: QuickLayoutDropTarget) -> QuickLayoutRegion {
        QuickLayoutRegion(highlighted: activeDrop == target) { dropFrames[target] = $0 }
    }

    private func dropTarget(for entry: QuickLayoutDrag, at point: CGPoint) -> QuickLayoutDropTarget? {
        guard (0..<scrollHeight).contains(point.y) else { return nil }
        return dropFrames.first { target, frame in
            frame.contains(point) && target.accepts(entry)
        }?.key
    }

    private func add(_ action: QuickAction) {
        if draft.groups.isEmpty { draft.groups = [QuickActionGroup(defaultTitle: "排障")] }
        let index = draft.groups.firstIndex(where: { $0.id == selectedGroup }) ?? 0
        let item = QuickActionItem(action: action)
        draft.groups[index].items.append(item)
        selectedGroup = draft.groups[index].id
        selectedItem = item.id
    }

    private func remove(group: UUID) {
        draft.groups.removeAll { $0.id == group }
        if selectedGroup == group { selectedGroup = nil; selectedItem = nil }
    }

    private func drop(_ entry: QuickLayoutDrag, at target: QuickLayoutDropTarget) {
        switch (entry, target) {
        case (.item(let id), .item(let group, let item)):
            move(id, to: group, before: item)
        case (.item(let id), .group(let group)), (.item(let id), .emptyGroup(let group)):
            move(id, to: group)
        case (.group(let id), .group(let group)), (.group(let id), .emptyGroup(let group)):
            draft.moveGroup(id, before: group)
            selectedGroup = id
            selectedItem = nil
        case (.group(let id), .end):
            guard let index = draft.groups.firstIndex(where: { $0.id == id }) else { return }
            let group = draft.groups.remove(at: index)
            draft.groups.append(group)
            selectedGroup = id
            selectedItem = nil
        case (.group, .item), (.item, .end):
            break
        }
    }

    private func move(_ id: UUID, to group: UUID, before item: UUID? = nil) {
        draft.move(id, to: group, before: item)
        selectedGroup = group
        selectedItem = id
    }

    private func nudgeGroup(_ id: UUID, by offset: Int) {
        guard let index = draft.groups.firstIndex(where: { $0.id == id }),
              draft.groups.indices.contains(index + offset) else { return }
        draft.groups.swapAt(index, index + offset)
    }

    private func nudgeItem(_ id: UUID, in group: UUID, by offset: Int) {
        guard let index = draft.groups.firstIndex(where: { $0.id == group }),
              let item = draft.groups[index].items.firstIndex(where: { $0.id == id }),
              draft.groups[index].items.indices.contains(item + offset) else { return }
        draft.groups[index].items.swapAt(item, item + offset)
    }
}

private enum QuickLayoutDrag {
    case group(UUID)
    case item(UUID)
}

private enum QuickLayoutDropTarget: Hashable {
    case item(group: UUID, item: UUID)
    case group(UUID)
    case emptyGroup(UUID)
    case end

    func accepts(_ drag: QuickLayoutDrag) -> Bool {
        switch (drag, self) {
        case (.item(let source), .item(_, let target)): source != target
        case (.item, .group), (.item, .emptyGroup), (.group, .end): true
        case (.group(let source), .group(let target)), (.group(let source), .emptyGroup(let target)): source != target
        case (.group, .item), (.item, .end): false
        }
    }
}

private struct QuickLayoutRegion: ViewModifier {
    static let space = "QuickLayoutEditor"

    let highlighted: Bool
    let recordFrame: (CGRect?) -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if highlighted {
                    Capsule().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { recordFrame($0) }
            .onDisappear { recordFrame(nil) }
    }
}
