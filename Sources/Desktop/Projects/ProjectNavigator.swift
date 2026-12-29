import SwiftUI

extension ProjectWorkspace.Navigator {
    var title: String {
        switch self {
        case .files: studioText("项目文件")
        case .outline: studioText("文档结构")
        case .search: studioText("项目搜索")
        case .issues: studioText("问题")
        case .changes: studioText("与磁盘比较")
        }
    }

    var icon: String {
        switch self {
        case .files: "folder"
        case .outline: "list.bullet.indent"
        case .search: "magnifyingglass"
        case .issues: "exclamationmark.triangle"
        case .changes: "square.split.2x1"
        }
    }
}

struct ProjectNavigator: View {
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    @Environment(\.colorScheme) private var scheme
    @State private var folded = Set<Int>()
    @State private var issueID: String?
    @State private var windowsVisible = false
    @ObservedObject var projects: ProjectWindows

    var body: some View {
        let ink: Color = scheme == .dark ? .white : .black
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(ProjectWorkspace.Navigator.allCases, id: \.self) { page in
                    let selected = workspace.navigator == page
                    Button { workspace.navigate(to: page) } label: {
                        Image(systemName: page.icon).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ink.opacity(selected ? 0.96 : 0.78))
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .background(selected ? ink.opacity(scheme == .dark ? 0.18 : 0.11) : .clear, in: Capsule())
                            .overlay(alignment: .topTrailing) {
                                if page == .issues && !workspace.issues.isEmpty {
                                    Circle().fill(workspace.issues.contains { $0.severity == .error } ? Color.red : .orange)
                                        .frame(width: 5, height: 5).padding(3)
                                }
                                if page == .changes && !files.dirtyPaths.isEmpty {
                                    Circle().fill(.tint).frame(width: 5, height: 5).padding(3)
                                }
                            }.contentShape(Rectangle())
                    }
                    .accessibilityLabel(page.title).accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("project.navigator.\(page)")
                    .help(page.title + (page == .search ? " ⇧⌘F" : ""))
                }
            }
            .padding(2)
            .modifier(ProjectGlass())
            .padding(.horizontal, ProjectMetrics.inset).frame(height: ProjectMetrics.rail)
            Group {
                switch workspace.navigator {
                case .files: ProjectFilesSidebar(files: files, workspace: workspace)
                case .outline: outline
                case .search: ProjectSearch(workspace: workspace)
                case .issues: issues
                case .changes: changes
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if windowsVisible {
                Divider()
                HStack {
                    Text(studioText("项目窗口")).fontWeight(.medium)
                    Spacer()
                    Button { windowsVisible = false } label: { Image(systemName: "chevron.down") }
                        .help(studioText("收起"))
                }.padding(.horizontal, 12).frame(height: 25)
                ScrollView {
                    ForEach(projects.windows) { window in
                        Button(action: window.activate) {
                            Label(window.workspace.root.lastPathComponent, systemImage: "macwindow")
                                .foregroundStyle(workspace === window.workspace ? Color.accentColor : .primary)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.help(window.workspace.root.path)
                    }
                }.padding(.horizontal, 12).frame(height: min(135, CGFloat(projects.windows.count) * 25))
            }
        }
        .contextMenu { Toggle(studioText("项目窗口"), isOn: $windowsVisible) }
        .onAppear { windowsVisible = workspace.preferences.pane(workspace.root, field: "windows", fallback: false) }
        .onChange(of: windowsVisible) { workspace.preferences.setPane(windowsVisible, workspace.root, field: "windows") }
        .onChange(of: files.selected) { folded.removeAll() }
        .font(.callout).buttonStyle(.plain)
    }

    private func heading(_ title: String) -> some View {
        Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            .help(title).accessibilityAddTraits(.isHeader)
    }

    private func placeholder(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 24)
    }

    private func visible(_ symbols: [ProjectSymbol]) -> [Int] {
        var skip: Int?
        return symbols.indices.filter { i in
            let depth = symbols[i].depth
            if let skip, depth > skip { return false }
            skip = folded.contains(i) ? depth : nil
            return true
        }
    }

    private var outline: some View {
        let path = files.selected ?? ""
        let symbols = workspace.isChecked(path) ? workspace.analysis.symbols[path] ?? [] : []
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if symbols.isEmpty { placeholder(workspace.indexing ? studioText("检查中…") : studioText("无可用结构")) }
                ForEach(visible(symbols), id: \.self) { i in
                    let item = symbols[i]
                    let expandable = i + 1 < symbols.count && symbols[i + 1].depth > item.depth
                    HStack(spacing: 4) {
                        if expandable {
                            Button {
                                if folded.contains(i) { folded.remove(i) } else { folded.insert(i) }
                            } label: {
                                Image(systemName: folded.contains(i) ? "chevron.right" : "chevron.down")
                                    .font(.caption2).frame(width: 14, height: 22)
                            }.help(item.title)
                        } else { Color.clear.frame(width: 14, height: 1) }
                        Button { workspace.reveal(path, position: item.position) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: item.depth == 0 ? "cube" : "number")
                                    .font(.caption).foregroundStyle(item.depth == 0 ? Color.purple : Color.secondary)
                                Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                                    .fontWeight(item.depth == 0 ? .semibold : .regular)
                            }.frame(maxWidth: .infinity, minHeight: 23, alignment: .leading).contentShape(Rectangle())
                        }.help(item.title)
                    }
                    .padding(.leading, CGFloat(min(6, item.depth)) * 10)
                    .background(item.position.line == workspace.cursor.line ? Color.accentColor.opacity(0.12) : .clear,
                                in: .rect(cornerRadius: 5))
                }
            }.padding(8)
        }
    }

    private func jump(_ item: ProjectIssue) {
        issueID = item.id
        workspace.reveal(item.path, position: item.position, range: item.range)
    }

    private func step(_ list: [ProjectIssue], by delta: Int) {
        guard !list.isEmpty else { return }
        let start = list.firstIndex { $0.id == issueID } ?? (delta > 0 ? -1 : 0)
        jump(list[(start + delta + list.count) % list.count])
    }

    private var issues: some View {
        let list = workspace.issues
        let grouped = Dictionary(grouping: list, by: \.path)
        let warnings = files.messages + (workspace.output?.warnings ?? [])
        return VStack(spacing: 0) {
            HStack {
                heading(studioText("问题"))
                Spacer()
                Button { step(list, by: -1) } label: { Image(systemName: "chevron.up") }
                    .help(studioText("上一处问题")).disabled(list.isEmpty)
                Button { step(list, by: 1) } label: { Image(systemName: "chevron.down") }
                    .help(studioText("下一处问题")).disabled(list.isEmpty)
            }.padding(.horizontal, 12).frame(height: 29)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if list.isEmpty && warnings.isEmpty && workspace.error == nil {
                            placeholder(workspace.indexing ? studioText("检查中…") : studioText("当前检查范围内未发现问题"))
                        }
                        ForEach(grouped.keys.sorted(), id: \.self) { path in
                            heading(path).padding(.top, 4)
                            ForEach(grouped[path] ?? []) { item in
                                issue(item).id(item.id)
                            }
                        }
                        if let error = workspace.error {
                            heading(studioText("上次构建"))
                            Button(action: workspace.revealError) {
                                Label(error, systemImage: "xmark.octagon").foregroundStyle(.red)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        ForEach(warnings.indices, id: \.self) { i in
                            Label(warnings[i], systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 10)
                }.onChange(of: issueID) { if let issueID { proxy.scrollTo(issueID) } }
            }
        }
    }

    private func issue(_ item: ProjectIssue) -> some View {
        Button { jump(item) } label: {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: item.severity == .error ? "xmark.octagon.fill" :
                      item.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(item.severity == .error ? Color.red : item.severity == .warning ? .orange : .blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.message).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Text("\(item.position.line):\(item.position.column)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(5).frame(maxWidth: .infinity, alignment: .leading)
            .background(issueID == item.id ? Color.accentColor.opacity(0.13) : .clear, in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
    }

    private var changes: some View {
        let drafts = files.tabs.filter(\.dirty)
        return VStack(alignment: .leading, spacing: 5) {
            heading(studioText("与磁盘比较")).padding(.horizontal, 12).frame(height: 28)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if drafts.isEmpty { placeholder(studioText("没有未保存的改动")) }
                    ForEach(drafts) { tab in
                        Button { files.open(tab.path); workspace.showEditor() } label: {
                            Label { heading(tab.path) } icon: { Image(systemName: "doc.text").foregroundStyle(.tint) }
                        }
                        if tab.conflicted {
                            Button(studioText("比较版本")) { files.resolve(tab.path) }.foregroundStyle(.orange)
                        } else {
                            ProjectChangedLines(workspace: workspace, tab: tab)
                            HStack {
                                Button(studioText("还原")) { files.revert(tab.path) }
                                Spacer()
                                Button(studioText("保存")) { files.save(tab.path) }.foregroundStyle(.tint)
                            }
                        }
                        Divider()
                    }
                }.padding(.horizontal, 12)
            }
            if !drafts.isEmpty {
                Divider()
                Button(studioText("全部保存")) { _ = files.saveAll() }.buttonStyle(.bordered)
                    .padding(8).help(studioText("全部保存") + " ⌥⌘S")
            }
        }
    }
}

private struct ProjectChangedLines: View {
    @ObservedObject var workspace: ProjectWorkspace
    let tab: ProjectFileTab
    @State private var lines = [Int]()
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(lines.prefix(100), id: \.self) { line in
                Button {
                    workspace.reveal(tab.path, position: .init(line: line, column: 1))
                } label: {
                    HStack {
                        Rectangle().fill(.tint).frame(width: 2, height: 14)
                        Text(studioText("第 \(line) 行")).monospacedDigit()
                        Spacer()
                        Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }
            }
            if lines.count > 100 { Text(studioText("仅显示前 100 行改动")).foregroundStyle(.secondary) }
            Button(studioText("比较版本")) { workspace.files.dialog = .compare(tab.path) }.foregroundStyle(.tint)
        }.task(id: tab.text) {
            let (old, new) = (tab.baseline, tab.text)
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let task = Task.detached(priority: .utility) { Array(YAMLLineChanges.compare(old, new).prefix(101)) }
            let next = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if !Task.isCancelled { lines = next }
        }
    }
}

private struct ProjectSearch: View {
    @ObservedObject var workspace: ProjectWorkspace
    @State private var hits = [ProjectMatch]()
    @State private var searching = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProjectSearchField(prompt: studioText("在项目中搜索文本"), text: $workspace.searchQuery,
                               focus: $focused, identifier: "project.find")
                .onChange(of: workspace.focusSearch, initial: true) { focused = true }
                .onSubmit { if let hit = hits.first { workspace.reveal(hit.path, position: hit.position) } }
                .onExitCommand {
                    if workspace.searchQuery.isEmpty { workspace.navigator = .files }
                    else { workspace.searchQuery = "" }
                }
            Text(studioText("项目内容 · 跳过 Secret 正文")).font(.caption).foregroundStyle(.secondary)
            if searching { ProgressView().controlSize(.small) }
            else if hits.isEmpty && !workspace.searchQuery.isEmpty { Text(studioText("无匹配结果")).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(hits.indices, id: \.self) { i in
                        let hit = hits[i]
                        Button { workspace.reveal(hit.path, position: hit.position) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: "\(hit.path):\(hit.position.line)").fontWeight(.medium).lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: hit.excerpt).lineLimit(2).font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.help(hit.path)
                    }
                }
            }
        }
        .padding(ProjectMetrics.inset)
        .task(id: "\(workspace.indexing)-\(workspace.analysisID)-" + workspace.searchQuery) {
            hits = []
            searching = !workspace.searchQuery.isEmpty
            guard searching, !workspace.indexing else { return }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let results = await workspace.index.search(workspace.searchQuery)
            guard !Task.isCancelled else { return }
            hits = results
            searching = false
        }
    }
}
