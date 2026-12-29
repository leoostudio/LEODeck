import SwiftUI

struct ProjectJumpBar: View {
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    let tab: ProjectFileTab
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(files.tabs) { item in
                                tabButton(item).id(item.path)
                                Divider()
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: files.selected, initial: true) { proxy.scrollTo(tab.path) }
                }
                Menu {
                    Button(studioText("后退")) { files.navigate(-1) }.disabled(!files.canGoBack)
                    Button(studioText("前进")) { files.navigate(1) }.disabled(!files.canGoForward)
                    Divider()
                    ForEach(files.tabs) { item in
                        Button(item.path) { files.open(item.path) }
                    }
                } label: { Image(systemName: "chevron.down") }
                .menuIndicator(.hidden).fixedSize().padding(.horizontal, 8).help(studioText("打开的标签"))
            }.frame(height: ProjectMetrics.rail).background(Color.projectPanel)
            Divider()
            HStack(spacing: 6) {
                crumbs
                Spacer(minLength: 0)
                ProjectModeSwitch(kind: .editor, first: studioText("源码"), second: studioText("表单"),
                                  selection: $workspace.showForm)
                    .frame(width: 132).accessibilityIdentifier("project.mode")
                Menu {
                    Button(studioText("显示补全") + "  ⌥Esc") { tab.session.projectComplete() }.disabled(workspace.showForm)
                    Button(studioText("粘贴并匹配缩进")) { pasteIndented() }.disabled(workspace.showForm)
                    Button(studioText("查找") + "  ⌘F") { tab.session.projectFind() }.disabled(workspace.showForm)
                    Button { tab.session.projectWrap() } label: {
                        Label(studioText("自动换行"), systemImage: tab.session.projectWraps ? "checkmark" : "text.alignleft")
                    }.disabled(workspace.showForm)
                    Divider()
                    Button(studioText("与磁盘比较")) { workspace.navigate(to: .changes) }
                    Button(studioText("还原")) { files.revert(tab.path) }.disabled(!tab.dirty || tab.conflicted)
                    Button(studioText("全部保存") + "  ⌥⌘S") { _ = files.saveAll() }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(scheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.84))
                        .frame(width: ProjectMetrics.control, height: ProjectMetrics.control).contentShape(Circle())
                }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .modifier(ProjectGlass(interactive: true))
                .accessibilityLabel(studioText("项目文件操作")).help(studioText("项目文件操作"))
            }.padding(.horizontal, ProjectMetrics.inset).frame(height: ProjectMetrics.rail).controlSize(.small)
        }
        .buttonStyle(.plain).menuStyle(.borderlessButton).font(.callout).lineLimit(1).truncationMode(.middle)
    }

    /// Explicit command only. Ordinary paste preserves the clipboard verbatim.
    private func pasteIndented() {
        guard let view = tab.session.view, !view.hasMarkedText(),
              let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty, text.utf8.count <= ConfigurationYAMLFile.maximumBytes else { return }
        let source = view.string as NSString
        let selection = view.selectedRange()
        let line = source.lineRange(for: NSRange(location: selection.location, length: 0))
        let prefix = source.substring(with: NSRange(location: line.location, length: selection.location - line.location))
        let indentation = String(prefix.prefix { $0 == " " })
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let common = lines.filter { !$0.isEmpty }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
        let newline = tab.text.contains("\r\n") ? "\r\n" : "\n"
        var replacement = ""
        for (index, row) in lines.enumerated() {
            if index > 0 { replacement += newline }
            if index > 0 && !row.isEmpty { replacement += indentation }
            replacement += row.dropFirst(common)
            guard replacement.utf8.count <= ConfigurationYAMLFile.maximumBytes else { return }
        }
        view.window?.makeFirstResponder(view)
        view.apply(YAMLTextEdit(range: selection, replacement: replacement))
    }

    private func tabButton(_ item: ProjectFileTab) -> some View {
        let current = item.path == files.selected
        let error = workspace.diagnostics(for: item).contains { $0.severity == .error }
        return HStack(spacing: 6) {
            Button {
                files.open(item.path)
                if NSApp.currentEvent?.type == .leftMouseUp, NSApp.currentEvent?.clickCount == 2 { files.pin(item.path) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: error ? "xmark.octagon.fill" : "doc.text")
                        .foregroundStyle(error ? Color.red : current ? Color.accentColor : .secondary)
                    Text(verbatim: files.tabLabel(item.path)).italic(item.path == files.previewPath)
                    if item.dirty { Circle().fill(.tint).frame(width: 6, height: 6) }
                }.frame(height: ProjectMetrics.rail - 1).contentShape(Rectangle())
            }.help(item.path)
            Button { files.close(item.path) } label: {
                Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary).frame(width: 15, height: 22)
            }.help(studioText("关闭") + " " + item.path)
        }
        .frame(maxWidth: 242).padding(.horizontal, 10).frame(height: ProjectMetrics.rail)
        .background(current ? Color.projectCanvas : .clear)
        .overlay(alignment: .top) { if current { Color.accentColor.frame(height: 2) } }
        .contextMenu {
            if files.previewPath == item.path { Button(studioText("固定标签")) { files.pin(item.path) } }
            Button(studioText("在访达中显示")) { files.reveal(item.path) }
            Button(studioText("关闭")) { files.close(item.path) }
        }
    }

    private var crumbs: some View {
        let path = tab.path
        let parent = ProjectDisk.parent(path)
        let symbols = workspace.isChecked(path) ? workspace.analysis.symbols[path] ?? [] : []
        let previous = symbols.prefix { $0.position.line <= workspace.cursor.line }
        let document = previous.last { $0.depth == 0 } ?? symbols.first
        let field = previous.last
        return HStack(spacing: 4) {
            if parent != "." {
                Menu {
                    ForEach(files.entries, id: \.self) { entry in
                        if let file = files.entryPath(entry) { Button(entry) { files.preview(file) } }
                    }
                    Divider()
                    ForEach(files.children(of: ProjectDisk.parent(parent)).filter(\.directory)) { folder in
                        Menu(folder.name) {
                            ForEach(files.children(of: folder.path).filter { !$0.directory }) { file in
                                Button(file.name) { files.preview(file.path) }
                            }
                        }
                    }
                } label: { Label(parent, systemImage: "folder.fill") }.help(parent)
                separator
            }
            Menu {
                ForEach(files.children(of: parent).filter { !$0.directory }) { file in
                    Button(file.name) { files.preview(file.path) }
                }
            } label: { Text(verbatim: (path as NSString).lastPathComponent) }
            .help(path).layoutPriority(1)
            if let document {
                separator
                symbolMenu(symbols.filter { $0.depth == 0 }, title: document.title)
            }
            if let field, field.depth > 0 {
                separator
                symbolMenu(symbols, title: field.title)
            }
        }.menuIndicator(.hidden).font(.caption)
    }

    private var separator: some View {
        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
    }

    private func symbolMenu(_ symbols: [ProjectSymbol], title: String) -> some View {
        Menu {
            ForEach(symbols.indices, id: \.self) { i in
                Button(String(repeating: "  ", count: symbols[i].depth) + symbols[i].title) {
                    workspace.reveal(tab.path, position: symbols[i].position)
                }
            }
        } label: { Text(verbatim: title) }.help(title)
    }
}
