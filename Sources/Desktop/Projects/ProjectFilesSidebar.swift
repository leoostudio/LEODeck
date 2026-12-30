import AppKit
import SwiftUI

struct ProjectFilesSidebar: View {
    @ObservedObject var files: ProjectFiles
    @ObservedObject var workspace: ProjectWorkspace
    @State private var filter = ""
    @FocusState private var filterFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var collapsed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button { collapsed.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.caption2.bold())
                        ProjectIcon(size: 16)
                        Text(verbatim: files.root.lastPathComponent).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                    }
                }.buttonStyle(.plain).help(files.root.path)
                if workspace.entry == "." { Image(systemName: "square.3.layers.3d").foregroundStyle(.purple) }
                Spacer()
                Menu {
                    if let plan = workspace.suggestedRoot {
                        Button(studioText("检查根目录…")) { workspace.rootReview = plan }
                        Divider()
                    }
                    folderActions(".")
                    Divider()
                    Button(studioText("刷新"), action: files.scan)
                } label: { Label(studioText("项目文件操作"), systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 6).frame(height: 30)

            if let notice = files.notice {
                HStack {
                    Text(notice).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button { files.notice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(studioText("关闭"))
                }
                .font(.caption).padding(6).background(.quaternary, in: .rect(cornerRadius: 6))
            }
            ScrollViewReader { proxy in
                let counts = issueCounts
                let nodes = visible
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(files.messages, id: \.self) { text in
                            Label(text, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange).padding(5)
                        }
                        if files.children(of: ".").isEmpty {
                            if files.scanning {
                                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                            } else {
                                Button(studioText("新建 YAML 文件…")) { files.create() }
                                Button(studioText("在访达中显示")) { files.reveal() }
                            }
                        }
                        if nodes.isEmpty && !filter.isEmpty && !files.scanning {
                            Text(studioText("没有匹配的文件。")).font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                        }
                        ForEach(nodes) { node in
                            row(node, count: counts[node.path] ?? 0).id(node.path)
                        }
                    }
                }
                .onChange(of: files.selected, initial: true) { _, path in
                    if let path {
                        if !filter.isEmpty, !path.localizedStandardContains(filter) { filter = "" }
                        collapsed = false
                        proxy.scrollTo(path)
                    }
                }
            }
            filterBar
                .padding(.horizontal, ProjectMetrics.inset - 6).padding(.bottom, ProjectMetrics.inset)
        }
        .padding(.horizontal, 6)
        .contextMenu { folderActions(".") }
        .accessibilityIdentifier("project.files")
        .onChange(of: files.root) { collapsed = false; filter = "" }
    }

    private var filterBar: some View {
        let ink = scheme == .dark ? Color.white : Color.black
        return GlassEffectContainer(spacing: 4) {
            HStack(spacing: ProjectMetrics.inset) {
                Menu { folderActions(".") } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ink.opacity(0.86))
                        .frame(width: ProjectMetrics.control, height: ProjectMetrics.control).contentShape(Circle())
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .modifier(ProjectGlass(interactive: true))
                .accessibilityLabel(studioText("项目文件操作")).help(studioText("项目文件操作"))
                .accessibilityIdentifier("project.files.add")

                HStack(spacing: 0) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .foregroundStyle(filter.isEmpty ? ink.opacity(0.62) : Color.accentColor)
                        .frame(width: 26, height: ProjectMetrics.control).contentShape(Rectangle())
                        .onTapGesture { filterFocused = true }
                        .accessibilityHidden(true)
                    TextField(studioText("筛选文件"), text: $filter)
                        .textFieldStyle(.plain).focused($filterFocused)
                        .onSubmit {
                            if !filter.isEmpty, let match = visible.first(where: { !$0.directory }) {
                                files.preview(match.path)
                                filterFocused = false
                                workspace.showEditor()
                            }
                        }
                        .onExitCommand {
                            if filter.isEmpty { filterFocused = false }
                            else { filter = "" }
                        }
                        .accessibilityIdentifier("project.files.filter")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.projectFilter, message: filter) }
                        #endif
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                            filterFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(ink.opacity(0.62))
                                .frame(width: 22, height: ProjectMetrics.control).contentShape(Rectangle())
                        }
                        .accessibilityLabel(studioText("清除筛选")).help(studioText("清除筛选"))
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.projectClearFilter) }
                        #endif
                    }
                    Button(action: files.search) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(ink.opacity(0.70))
                            .frame(width: 26, height: ProjectMetrics.control).contentShape(Rectangle())
                    }
                    .accessibilityLabel(studioText("快速打开文件"))
                    .help(studioText("快速打开文件") + " ⌘P").accessibilityIdentifier("project.files.quickOpen")
                }
                .font(.body).buttonStyle(.plain)
                .padding(.horizontal, 2)
                .modifier(ProjectGlass(focused: filterFocused))
            }
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.projectFilterBar) }
            #endif
        }
    }

    private var visible: [ProjectFileNode] {
        guard !collapsed || !filter.isEmpty else { return [] }
        let matches: Set<String> = filter.isEmpty ? [] : Set(files.paths.filter { $0.localizedStandardContains(filter) })
        var ancestors = Set<String>()
        for match in matches {
            var parent = ProjectDisk.parent(match)
            while parent != "." { ancestors.insert(parent); parent = ProjectDisk.parent(parent) }
        }
        var result = [ProjectFileNode]()
        func append(_ path: String) {
            for node in files.children(of: path) {
                if !filter.isEmpty && !matches.contains(node.path) && !ancestors.contains(node.path) { continue }
                result.append(node)
                if node.directory && (files.expanded.contains(node.path) || !filter.isEmpty) { append(node.path) }
            }
        }
        append(".")
        return result
    }

    private var issueCounts: [String: Int] {
        var result: [String: Int] = [:]
        for issue in workspace.issues where issue.severity == .error {
            var path = issue.path
            while path != "." {
                result[path, default: 0] += 1
                path = ProjectDisk.parent(path)
            }
        }
        return result
    }

    @ViewBuilder private func folderActions(_ path: String) -> some View {
        Button(studioText("新建 YAML 文件…")) { files.create(in: path) }
        Button(studioText("新建目录…")) { files.create(in: path, directory: true) }
        Button(studioText("在访达中显示")) { files.reveal(path) }
    }

    private func row(_ node: ProjectFileNode, count: Int) -> some View {
        let selected = node.path == files.selected
        let tab = files.tabs.first { $0.path == node.path }
        let expanded = files.expanded.contains(node.path)
        let isEntry = ProjectDisk.filenames.contains(node.name)
        let depth = node.path.filter { $0 == "/" }.count
        return Button {
            if node.directory {
                if expanded { files.expanded.remove(node.path) } else { files.expanded.insert(node.path) }
            } else {
                files.preview(node.path)
                if NSApp.currentEvent?.type == .leftMouseUp, NSApp.currentEvent?.clickCount == 2 { files.pin(node.path) }
                if files.selected == node.path { workspace.showEditor() }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: expanded || !filter.isEmpty ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 10).opacity(node.directory ? 1 : 0)
                if node.directory {
                    Image(systemName: "folder.fill").foregroundStyle(.secondary)
                } else {
                    Image(systemName: isEntry ? "slider.horizontal.3" : "doc.text")
                        .foregroundStyle(isEntry ? Color.purple : Color.secondary)
                }
                Text(verbatim: node.name).fontWeight(selected ? .medium : .regular)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if node.directory && node.path == workspace.entry {
                    Image(systemName: "square.3.layers.3d").foregroundStyle(.purple)
                }
                if count > 0 && (!node.directory || !expanded) {
                    Text(String(count)).font(.caption2.bold()).foregroundStyle(.red)
                        .padding(.horizontal, 4).background(.red.opacity(0.10), in: Capsule())
                }
                if tab?.conflicted == true {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if tab?.dirty == true {
                    Circle().fill(.tint).frame(width: 7, height: 7)
                }
            }
            .font(.callout).padding(.leading, CGFloat(5 + min(depth, 5) * 11))
            .padding(.trailing, 6).frame(maxWidth: .infinity, minHeight: 25)
            .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("project.file." + node.path)
        .accessibilityLabel(Text(verbatim: node.path))
        .accessibilityValue(tab?.conflicted == true ? studioText("外部修改") : tab?.dirty == true ? studioText("未保存") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(node.path)
        .contextMenu {
            let target = node.directory ? node.path : node.parent
            if files.entries.contains(target), node.directory || isEntry {
                Button(studioText("设为渲染目标")) { workspace.select(target) }
                    .disabled(workspace.entry == target)
                Divider()
            }
            if !node.directory {
                Button(studioText("在新标签中打开")) { files.open(node.path); files.pin(node.path); workspace.showEditor() }
            }
            if node.directory { folderActions(node.path) } else {
                Button(studioText("在访达中显示")) { files.reveal(node.path) }
                if tab?.conflicted == true { Button(studioText("比较版本")) { files.resolve(node.path) } }
            }
            Divider()
            Button(studioText("重命名…")) { files.dialog = .rename(node) }
            Button(studioText("移到废纸篓…"), role: .destructive) { files.dialog = .trash(node) }
        }
    }
}

struct ProjectFilesDialogs: ViewModifier {
    @ObservedObject var files: ProjectFiles

    func body(content: Content) -> some View {
        content
            .sheet(item: $files.dialog) { request in
                ProjectFileSheet(files: files, request: request)
            }
            .alert(studioText("文件操作失败"), isPresented: Binding(get: { files.failure != nil },
                                                               set: { if !$0 { files.failure = nil } })) {
                Button(studioText("确定")) { files.failure = nil }
            } message: { Text(files.failure ?? "") }
    }
}

private struct ProjectFileSheet: View {
    @ObservedObject var files: ProjectFiles
    let request: ProjectFileDialog
    @State private var value = ""
    @State private var highlightedPath: String?
    @State private var disk: String?
    @State private var error: String?
    @State private var references: [String]?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch request {
            case .search: search
            case let .create(parent, directory):
                title(directory ? studioText("新建目录") : studioText("新建 YAML 文件"), parent)
                nameField
                HStack {
                    Spacer()
                    cancel
                    Button(studioText("创建")) {
                        perform { try files.create(path: ProjectDisk.child(value, in: parent), directory: directory) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!validName(directory))
                }
            case .rename(let node): change(node, rename: true)
            case .trash(let node): change(node, rename: false)
            case .compare(let path):
                title(studioText("与磁盘比较"), path)
                if let tab = files.tabs.first(where: { $0.path == path }) {
                    HSplitView {
                        VStack { Text(studioText("磁盘版本")); YAMLCodeView(text: .constant(tab.baseline), changes: YAMLLineChanges.compare(tab.text, tab.baseline)) }
                        VStack { Text(studioText("本地草稿")); YAMLCodeView(text: .constant(tab.text), changes: YAMLLineChanges.compare(tab.baseline, tab.text)) }
                    }.frame(minWidth: 520, idealWidth: 860, minHeight: 260, idealHeight: 450)
                }
                HStack { Spacer(); Button(studioText("关闭")) { files.dialog = nil }.keyboardShortcut(.cancelAction) }
            case .conflict(let path): conflict(path)
            case .revert(let path):
                title(studioText("重新载入并放弃草稿？"), path)
                HStack {
                    Spacer()
                    cancel
                    Button(studioText("重新载入"), role: .destructive) { files.dialog = nil; files.reload(path) }
                }
            case .close(let path):
                title(studioText("保存对文件的修改？"), path)
                HStack {
                    Button(studioText("不保存"), role: .destructive) { files.discardTab(path); files.dialog = nil }
                    Spacer()
                    cancel
                    Button(studioText("保存")) {
                        files.dialog = nil
                        if files.save(path) { files.discardTab(path) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        }
        .padding(20)
        .frame(minWidth: 424)
        .onAppear { focused = true }
    }

    private func title(_ text: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text).font(.headline)
            Text(verbatim: path).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
        }
    }

    private var nameField: some View {
        TextField(studioText("名称"), text: $value).focused($focused)
    }

    private func validName(_ directory: Bool) -> Bool {
        ProjectDisk.validName(value) && (!value.hasPrefix(".") || value == ".github" || value == ".config")
            && (directory || ProjectDisk.editable(value))
    }

    private var cancel: some View {
        Button(studioText("取消")) { files.dialog = nil }.keyboardShortcut(.cancelAction)
    }

    private func perform(_ body: () throws -> Void) {
        do { try body(); files.dialog = nil }
        catch { self.error = error.localizedDescription }
    }

    private var search: some View {
        let results = files.paths.filter { value.isEmpty || $0.localizedStandardContains(value) }
        let index = highlightedPath.flatMap { results.firstIndex(of: $0) } ?? 0
        let selected = results.indices.contains(index) ? results[index] : nil
        return VStack(alignment: .leading, spacing: 10) {
            ProjectSearchField(prompt: studioText("按名称或路径查找文件"), text: $value,
                               focus: $focused, identifier: "project.quickOpen")
                .onChange(of: value) { highlightedPath = nil }
                .onSubmit { if let selected { open(selected) } }
                .onKeyPress(.downArrow) { move(1, from: index, in: results) }
                .onKeyPress(.upArrow) { move(-1, from: index, in: results) }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if results.isEmpty {
                            Text(studioText("没有匹配的文件。")).foregroundStyle(.secondary)
                        }
                        ForEach(results, id: \.self) { path in
                            Button { open(path) } label: {
                                Label(path, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                                    .background(path == selected ? Color.accentColor.opacity(0.16) : Color.clear,
                                                in: .rect(cornerRadius: 6)).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help(path).id(path)
                            .accessibilityAddTraits(path == selected ? .isSelected : [])
                        }
                    }
                }
                .onChange(of: selected) { if let selected { reader.scrollTo(selected) } }
            }
            .frame(height: 260)
            HStack {
                Text(results.count.formatted()).foregroundStyle(.secondary)
                Spacer()
                cancel
            }
        }
        .frame(minWidth: 300, idealWidth: 490, maxWidth: 490)
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.projectQuickOpen, message: selected) }
        #endif
    }

    private func move(_ delta: Int, from index: Int, in results: [String]) -> KeyPress.Result {
        guard focused, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
        if !results.isEmpty {
            highlightedPath = results[min(max(0, index + delta), results.count - 1)]
        }
        return .handled
    }

    private func open(_ path: String) {
        files.dialog = nil
        files.open(path)
    }

    @ViewBuilder private func change(_ node: ProjectFileNode, rename: Bool) -> some View {
        let dirty = files.dirtyPaths.contains { $0 == node.path || $0.hasPrefix(node.path + "/") }
        title(rename ? studioText("重命名") : studioText("移到废纸篓？"), node.path)
        if rename { nameField.onAppear { value = node.name } }
        if node.directory {
            Text(studioText("此目录中的所有文件都会一起移动，包括未显示的文件。")).foregroundStyle(.secondary)
        }
        if dirty {
            Text(studioText("请先保存或关闭相关草稿。")).foregroundStyle(.orange)
        } else if let references {
            Text(studioText("引用路径不会自动更新。")).foregroundStyle(.secondary)
            if !references.isEmpty {
                Text(studioText("可能引用此路径的配置")).font(.headline)
                ScrollView {
                    Text(verbatim: references.joined(separator: "\n")).textSelection(.enabled)
                }.frame(maxHeight: 160)
            }
        } else { ProgressView().controlSize(.small) }
        HStack {
            Spacer()
            cancel
            Button(rename ? studioText("重命名") : studioText("移到废纸篓"), role: rename ? nil : .destructive) {
                perform { try files.change(node, name: rename ? value : nil) }
            }
            .disabled(dirty || references == nil || (rename && (!validName(node.directory) || value == node.name)))
        }
        .task {
            let root = files.root
            let manifests = files.paths.filter { ProjectDisk.filenames.contains(($0 as NSString).lastPathComponent) }
            let work = Task.detached(priority: .utility) {
                manifests.filter { path in
                    guard !Task.isCancelled, let text = try? ProjectDisk.read(root, path) else { return false }
                    return text.contains(node.name)
                }
            }
            references = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
    }

    @ViewBuilder private func conflict(_ path: String) -> some View {
        let tab = files.tabs.first { $0.path == path }
        title(studioText("文件已在外部修改或删除"), path)
        HSplitView {
            VStack(alignment: .leading) {
                Text(studioText("本地草稿")).font(.headline)
                YAMLCodeView(text: tab?.text ?? "")
            }.frame(minWidth: 230)
            VStack(alignment: .leading) {
                Text(studioText("磁盘版本")).font(.headline)
                YAMLCodeView(text: disk ?? studioText("文件已删除或无法读取。"))
            }.frame(minWidth: 230)
        }
        .frame(minWidth: 510, idealWidth: 850, minHeight: 250, idealHeight: 400)
        .onAppear { disk = try? ProjectDisk.read(files.root, path) }
        HStack {
            Button(studioText("另存副本…")) {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = (path as NSString).lastPathComponent
                guard panel.runModal() == .OK, let destination = panel.url, let tab else { return }
                do {
                    let target = destination.standardizedFileURL.resolvingSymlinksInPath()
                    let existing = (try? target.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
                    guard !files.tabs.contains(where: { opened in
                        let original = files.root.appendingPathComponent(opened.path)
                        if target.path == original.path { return true }
                        guard let existing, let identity = (try? original.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier else { return false }
                        return existing.isEqual(identity)
                    })
                    else { throw CocoaError(.fileWriteFileExists) }
                    try ConfigurationYAMLFile.write(tab.text, to: destination)
                    files.dialog = nil
                    files.scan()
                } catch { self.error = error.localizedDescription }
            }
            Spacer()
            cancel
            Button(studioText("重新载入并放弃草稿"), role: .destructive) {
                files.dialog = nil
                files.reload(path)
            }
            .disabled(disk == nil)
        }
    }
}
