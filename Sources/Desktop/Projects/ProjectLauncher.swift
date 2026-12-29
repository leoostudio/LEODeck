import SwiftUI

extension EnvironmentValues {
    @Entry var projectWindows: ProjectWindows?
}

struct ProjectOpenControls: View {
    @ObservedObject var projects: ProjectWindows
    @AppStorage("desktop.sidebarHiddenItems") private var hidden = ""
    @State private var showing = false
    private var pinned: Binding<Bool> {
        let id = DesktopBetaPreferences.projectID
        return Binding(get: { !hidden.split(separator: ",").contains(Substring(id)) }, set: { value in
            var ids = Set(hidden.split(separator: ",").map(String.init))
            if value { ids.remove(id) } else { ids.insert(id) }
            hidden = ids.sorted().joined(separator: ",")
        })
    }
    var body: some View {
        HStack {
            Button(action: projects.choose) { Label(studioText("打开项目目录…"), systemImage: "folder") }
                .accessibilityIdentifier("project.open")
            if projects.showOpenShortcut { Text("⌘O").foregroundStyle(.secondary) }
            if projects.hasHistory {
                Button(studioText("打开最近项目")) { showing = true }
                    .popover(isPresented: $showing) {
                        ProjectLauncher(projects: projects, current: nil) { showing = false }
                    }
            }
        }
        Toggle(studioText("在工作台侧栏显示"), isOn: pinned)
            .accessibilityIdentifier("project.pin")
    }
}

struct ProjectLauncher: View {
    @ObservedObject var projects: ProjectWindows
    let current: ProjectWorkspace?
    let close: () -> Void
    @State private var expanded = false
    @State private var missing: Set<String> = []

    private func perform(_ action: @escaping @MainActor () -> Void) {
        close()
        DispatchQueue.main.async { action() }
    }

    var body: some View {
        let recent = projects.unopened
        VStack(alignment: .leading, spacing: 6) {
            Button { perform(projects.choose) } label: {
                HStack {
                    Label(studioText("打开项目目录…"), systemImage: "folder.badge.plus")
                    Spacer()
                    if projects.showOpenShortcut { Text("⌘O").foregroundStyle(.secondary) }
                }.padding(.horizontal, 9).frame(height: 29).contentShape(Rectangle())
            }
            .accessibilityIdentifier("project.choose")
            if projects.hasHistory {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !projects.windows.isEmpty {
                            heading(studioText("已打开"))
                            ForEach(projects.windows) { window in
                                ProjectOpenRow(project: window.workspace, files: window.workspace.files,
                                               selected: current === window.workspace) {
                                    perform(window.activate)
                                }
                            }
                        }
                        if !recent.isEmpty {
                            heading(studioText("最近项目"))
                            ForEach(recent.prefix(expanded ? 10 : 5), id: \.path) { url in
                                recentRow(url)
                            }
                            if recent.count > 5 {
                                Button(expanded ? studioText("收起") : studioText("查看更多")) { expanded.toggle() }
                                    .foregroundStyle(.tint).padding(8)
                            }
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                .frame(height: min(440, CGFloat(projects.windows.count + min(recent.count, expanded ? 10 : 5)) * 53 +
                    (recent.isEmpty || projects.windows.isEmpty ? 26 : 52) + (recent.count > 5 ? 36 : 0)))
                if !projects.recent.isEmpty {
                    Divider()
                    Button(studioText("清除最近项目记录"), action: projects.clearRecent)
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 9).frame(height: 24)
                }
            }
        }
        .buttonStyle(.plain).padding(10).frame(width: 324)
        .accessibilityIdentifier("project.launcher")
        .task(id: recent) {
            let task = Task.detached(priority: .utility) {
                Set(recent.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true ||
                    !FileManager.default.isReadableFile(atPath: $0.path)
                }.map(\.path))
            }
            let paths = await task.value
            if !Task.isCancelled { missing = paths }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 9).frame(height: 22).accessibilityAddTraits(.isHeader)
    }

    private func recentRow(_ url: URL) -> some View {
        let lost = missing.contains(url.path)
        return HStack(spacing: 4) {
            Button {
                if lost { perform { projects.choose(replacing: url) } }
                else { perform { projects.open(url) } }
            } label: {
                ProjectLocation(root: url, context: projects.preferences.association(url)?.context,
                                selected: false, dirty: false, missing: lost)
            }
            Menu {
                if lost { Button(studioText("重新定位…")) { perform { projects.choose(replacing: url) } } }
                Button(studioText("移出最近项目")) { projects.forget(url) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(studioText("项目文件操作"))
        }.padding(.trailing, 7)
    }
}

private struct ProjectOpenRow: View {
    @ObservedObject var project: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    let selected: Bool
    let activate: () -> Void

    var body: some View {
        Button(action: activate) {
            ProjectLocation(root: project.root, context: project.context?.context, selected: selected,
                            dirty: !files.dirtyPaths.isEmpty, missing: false)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.historyProbe(.projectOpenRow(project.root.path)) }
        #endif
    }
}

private struct ProjectLocation: View {
    let root: URL
    let context: String?
    let selected, dirty, missing: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: missing ? "folder.badge.questionmark" : "folder.fill")
                .foregroundStyle(missing ? Color.orange : Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(verbatim: root.lastPathComponent).fontWeight(.medium)
                    if dirty { Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel(studioText("未保存")) }
                    Spacer(minLength: 2)
                    if missing { Text(studioText("重新定位…")).foregroundStyle(.orange).font(.caption) }
                    else {
                        Text(verbatim: context ?? studioText("未关联")).foregroundStyle(.secondary)
                            .font(.caption).frame(maxWidth: 105, alignment: .trailing)
                    }
                }
                Text(verbatim: (root.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
        .lineLimit(1).truncationMode(.middle).padding(.horizontal, 9).frame(height: 50)
        .background(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(hovering ? 0.06 : 0),
                    in: .rect(cornerRadius: 7))
        .contentShape(Rectangle()).onHover { hovering = $0 }.help(root.path)
    }
}
