import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    static let projectCanvas = projectSurface(0x26, light: .textBackgroundColor)
    static let projectPanel = projectSurface(0x29, light: .controlBackgroundColor)

    private static func projectSurface(_ component: CGFloat, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            guard appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua else { return light }
            let gray = component / 255
            return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
        })
    }
}

private struct ProjectRootReview: View {
    let plan: ProjectRootSuggestion
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var projects: ProjectWindows
    @Environment(\.dismiss) private var dismiss
    @State private var scan: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(studioText("调整项目根目录"), systemImage: "folder.badge.gearshape")
                .font(.title3.weight(.semibold))
            Text(verbatim: "\(plan.source):\(plan.line)  →  \(plan.reference)")
                .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                row(studioText("当前目录"), plan.original.path)
                row(studioText("建议根目录"), plan.proposed.path, highlight: true)
                Divider()
                row(studioText("渲染目标"), workspace.entry.map(plan.rebased) ?? workspace.entryLabel)
                row("Context", workspace.context?.context ?? studioText("未关联"))
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 10))
            if workspace.root == plan.original && workspace.suggestedRoot != plan {
                Text(studioText("项目或引用已变化，请重新检查根目录。")).foregroundStyle(.orange)
            } else if projects.openParent(plan) != nil {
                Text(studioText("建议目录已在另一个窗口打开。切换窗口会保留两边的草稿和设置。"))
            } else {
                Text(studioText("确认后将扫描建议目录，保留打开的文件和未保存的修改。下次运行 Kustomize 时需重新授权。"))
                if let saved = projects.preferences.association(plan.proposed), saved != workspace.context {
                    Text(studioText("将替换该目录原有关联的 Context") + " · " + saved.context)
                        .foregroundStyle(.orange).lineLimit(2).truncationMode(.middle)
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            HStack {
                if scan != nil {
                    ProgressView().controlSize(.small)
                    Text(studioText("正在检查目录…")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(studioText("取消")) { scan?.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.projectRootCancel) }
                    #endif
                if let opened = projects.openParent(plan) {
                    Button(studioText("切换到已有窗口")) { dismiss(); opened.activate() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(studioText("调整根目录")) { confirm() }
                        .buttonStyle(.borderedProminent)
                        .disabled(scan != nil || workspace.indexing || workspace.suggestedRoot != plan)
                        .accessibilityIdentifier("project.root.confirm")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.projectRootConfirm) }
                        #endif
                }
            }
        }
        .padding(22).frame(width: 500).fixedSize(horizontal: false, vertical: true)
        .background(Color.projectPanel)
        .onDisappear { scan?.cancel() }
    }

    private func row(_ label: String, _ value: String, highlight: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: value).fontWeight(highlight ? .semibold : .regular)
                .lineLimit(2).truncationMode(.middle).help(value).textSelection(.enabled)
        }
    }

    private func confirm() {
        failure = nil
        scan = Task { @MainActor in
            defer { scan = nil }
            do {
                try await projects.expandRoot(plan, in: workspace)
                dismiss()
            } catch is CancellationError { return }
            catch { failure = error.localizedDescription }
        }
    }
}

/// Both the SwiftUI split view and the AppKit title bar use the actual visible widths.
struct ProjectColumns: Equatable {
    let compact, drawer: Bool
    let tree, preview, leftMax, rightMax: CGFloat

    @MainActor init(width: CGFloat, workspace: ProjectWorkspace) {
        compact = width < 750
        drawer = width < 960
        let right = !drawer && workspace.showPreview
        leftMax = min(320, width - 482 - (right ? 280 : 0))
        tree = !compact && workspace.showSidebar ? min(leftMax, workspace.treeWidth) : 0
        rightMax = min(480, width - tree - 482)
        preview = right ? min(rightMax, workspace.previewWidth) : 0
    }
}

struct ProjectWorkspaceView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    @ObservedObject var projects: ProjectWindows
    @ObservedObject var model: WorkbenchModel

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let layout = ProjectColumns(width: width, workspace: workspace)
            let compact = layout.compact
            let drawer = layout.drawer
            VStack(spacing: 0) {
                columns(layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let plan = workspace.suggestedRoot, workspace.dismissedRoot != plan.proposed {
                    Divider()
                    rootBanner(plan)
                }
                if workspace.panel != nil { Divider(); console.frame(height: min(130, geo.size.height * 0.20)) }
                Divider()
                status(width: width)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .onChange(of: compact, initial: true) {
                workspace.usesCompactTree = compact
                if !compact { workspace.compactTree = false }
            }
            .onChange(of: drawer, initial: true) {
                workspace.usesDrawer = drawer
                if !drawer { workspace.compactPreview = false }
            }
        }
        .modifier(ProjectFilesDialogs(files: files))
        .sheet(item: $workspace.rootReview) { plan in
            ProjectRootReview(plan: plan, workspace: workspace, projects: projects)
        }
        .sheet(isPresented: $workspace.contextPicker) { ProjectContextSheet(workspace: workspace, model: model) }
        .sheet(isPresented: $workspace.showingExport) { ProjectExportSheet(workspace: workspace, files: files) }
        .onChange(of: files.scanning, initial: true) { workspace.scanCompleted() }
        .onChange(of: files.revision) { workspace.synchronize() }
        .onChange(of: files.selected.map { files.root.appendingPathComponent($0).path }) {
            workspace.showEditor()
            workspace.showForm = false
            workspace.synchronize()
        }
        .onChange(of: model.tools.kubectl) { workspace.toolChanged() }
    }

    private func rootBanner(_ plan: ProjectRootSuggestion) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.badge.questionmark").foregroundStyle(.orange)
            Text(studioText("依赖位于项目目录之外")).fontWeight(.medium)
            Button {
                workspace.reveal(plan.source, position: .init(line: plan.line, column: 1))
            } label: {
                Text(verbatim: plan.reference).font(.system(.callout, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
            }.buttonStyle(.link).help(plan.source + ":" + String(plan.line))
            Spacer(minLength: 0)
            Button { workspace.rootReview = plan } label: {
                Text(studioText("检查根目录…")).fontWeight(.medium)
                    .foregroundStyle(scheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.85))
                    .padding(.horizontal, 12).frame(height: 26).contentShape(Capsule())
            }
                .buttonStyle(.plain).modifier(ProjectGlass(interactive: true))
                .accessibilityIdentifier("project.root.review")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.projectRootReview) }
                #endif
            Button { workspace.dismissedRoot = plan.proposed } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help(studioText("关闭"))
                .accessibilityLabel(studioText("关闭"))
        }
        .font(.callout).padding(.horizontal, 12).frame(height: 38)
        .background(Color.projectPanel)
    }

    private var inspector: some View { ProjectInspector(workspace: workspace, files: files, projects: projects) }
    private var sidebar: some View { ProjectNavigator(workspace: workspace, files: files, projects: projects) }

    private func columns(_ layout: ProjectColumns) -> some View {
        let compact = layout.compact
        let drawer = layout.drawer
        return HStack(spacing: 0) {
            if layout.tree > 0 {
                sidebar.frame(width: layout.tree).background(Color.projectPanel)
                ProjectDivider(width: $workspace.treeWidth, limits: 190...max(190, layout.leftMax),
                               label: studioText("项目文件"), trailing: false)
            }
            if compact && workspace.compactPreview { inspector }
            else { editor.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.projectCanvas) }
            if layout.preview > 0 {
                ProjectDivider(width: $workspace.previewWidth, limits: 280...max(280, layout.rightMax),
                               label: studioText("渲染结果"), trailing: true)
                inspector.frame(width: layout.preview)
            }
        }
        .overlay {
            if compact && workspace.compactTree || drawer && !compact && workspace.compactPreview {
                ZStack(alignment: workspace.compactTree ? .leading : .trailing) {
                    Color.black.opacity(0.14).onTapGesture { workspace.showEditor() }
                    if workspace.compactTree {
                        sidebar.frame(width: 260).background(.regularMaterial)
                    } else {
                        inspector.frame(width: workspace.previewWidth)
                    }
                }
            }
        }
    }

    @ViewBuilder private var editor: some View {
        if let tab = files.active {
            VStack(spacing: 0) {
                ProjectJumpBar(workspace: workspace, files: files, tab: tab)
                Divider()
                let text = Binding(get: { files.tabs.first { $0.path == tab.path }?.text ?? tab.text },
                                   set: { files.update(tab.path, text: $0) })
                if workspace.showForm {
                    ProjectFormView(text: text, path: tab.path, entry: workspace.entry, session: tab.session,
                                    showSource: { workspace.showForm = false }, workspace: workspace)
                        .id(ObjectIdentifier(tab.session))
                } else {
                    ProjectEditor(text: text, path: tab.path, baseline: tab.baseline, session: tab.session,
                                  issues: workspace.diagnostics(for: tab), suggestions: { source, offset, manual in
                        workspace.analysis.suggestions(source: source, path: tab.path, offset: offset, manual: manual)
                    }, cursor: { value in
                        if files.active?.session === tab.session && workspace.cursor != value { workspace.cursor = value }
                    }).id(ObjectIdentifier(tab.session))
                }
            }
        } else {
            ContentUnavailableView {
                Label(studioText("项目工作台"), systemImage: "folder")
            } description: { Text(verbatim: workspace.root.path) } actions: {
                Button(studioText("快速打开文件"), action: files.search)
                Button(studioText("新建 YAML 文件…")) { files.create() }
            }
        }
    }

    private func status(width: CGFloat) -> some View {
        HStack(spacing: 10) {
            if let tab = files.active {
                if tab.conflicted {
                    Button(studioText("检查外部修改")) { files.resolve(tab.path) }.foregroundStyle(.orange)
                } else {
                    Button(tab.dirty ? studioText("未保存") : studioText("已保存")) { workspace.navigate(to: .changes) }
                        .foregroundStyle(tab.dirty ? Color.accentColor : .secondary)
                }
            }
            Divider().frame(height: 13)
            Button { workspace.panel = workspace.panel == .output ? nil : .output } label: {
                HStack(spacing: 5) {
                    Image(systemName: "terminal")
                    Text(studioText("构建输出"))
                    if let result = workspace.output, workspace.exportable {
                        Text(String(format: "%.0f ms", result.elapsed * 1000)).monospacedDigit()
                    }
                }
            }.help(studioText("构建输出"))
            if let path = files.selected, workspace.excluded(path), width > 900 {
                Text(studioText("当前文件不参与此入口的渲染。"))
            }
            Spacer(minLength: 0)
            if let path = files.selected {
                Text(workspace.isChecked(path) ? workspace.analysis.coverage[path] ?? studioText("未检查") :
                        workspace.indexing ? studioText("检查中…") : studioText("未检查"))
            }
            if !workspace.showForm && files.active != nil {
                Text(verbatim: "Ln \(workspace.cursor.line)   Col \(workspace.cursor.column)").monospacedDigit()
            }
            if width > 785 { Text(studioText("2 空格")); Text("UTF-8") }
            Image(systemName: "laptopcomputer").help(studioText("本地"))
        }
        .lineLimit(1).foregroundStyle(.secondary).buttonStyle(.plain).font(.caption)
        .padding(.horizontal, 12).frame(height: 28)
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(workspace.panel == .issues ? studioText("问题") : studioText("构建输出")).font(.headline)
                Spacer()
                Button { workspace.panel = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help(studioText("关闭"))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    if workspace.panel == .output {
                        Text(verbatim: workspace.entry.map { "kubectl kustomize " + Shell.quote($0) } ?? files.selected ?? "—")
                        if let result = workspace.output {
                            Text(verbatim: result.version + " · " + String(format: "%.0f ms", result.elapsed * 1000))
                        }
                    }
                    if let error = workspace.error {
                        Button(action: workspace.revealError) {
                            Label((workspace.location.map { "\($0.path):\($0.position.line) · " } ?? "") + error,
                                  systemImage: "exclamationmark.triangle")
                        }.foregroundStyle(.red).buttonStyle(.plain)
                    }
                    ForEach(files.messages + (workspace.output?.warnings ?? []), id: \.self) { warning in
                        Text(verbatim: warning).foregroundStyle(.orange)
                    }
                    if workspace.panel == .issues {
                        let diagnostics = workspace.issues
                        ForEach(diagnostics) { issue in
                            Button { workspace.reveal(issue.path, position: issue.position, range: issue.range) } label: {
                                Text(verbatim: "\(issue.path):\(issue.position.line) · " + issue.message)
                            }.buttonStyle(.plain)
                        }
                        if diagnostics.isEmpty && workspace.error == nil && files.messages.isEmpty &&
                            (workspace.output?.warnings.isEmpty ?? true) {
                            Text(workspace.indexing ? studioText("检查中…") : studioText("未发现问题"))
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }.font(.callout).padding(12)
    }
}

private struct ProjectContextSheet: View {
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var model: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: DesktopContextKey?
    @State private var query = ""
    @FocusState private var queryFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("关联 Context")).font(.title2.bold())
            Text(verbatim: workspace.root.path).font(.callout).foregroundStyle(.secondary)
            Text(studioText("关联仅保存在本机。切换渲染入口不会切换集群，预览不会访问集群。"))
            if !workspace.linked {
                Label(studioText("原关联不可用") + " · " + (workspace.context?.context ?? ""),
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            ProjectSearchField(prompt: studioText("查找 Context"), text: $query,
                               focus: $queryFocused, identifier: "project.contextSearch")
            ScrollView {
                LazyVStack(spacing: 4) {
                    option(nil)
                    ForEach(model.contexts.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { context in
                        option(model.contextScope(for: context))
                    }
                }
            }.frame(height: 210)
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selected == nil ? studioText("解除关联") : studioText("确认关联")) {
                    workspace.associate(selected)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(selected.map { !model.contexts.map(model.contextScope(for:)).contains($0) } ?? false)
            }
        }.padding(20).frame(width: 456).onAppear { selected = workspace.context }
    }

    private func option(_ scope: DesktopContextKey?) -> some View {
        Button { selected = scope } label: {
            HStack {
                Image(systemName: scope == nil ? "laptopcomputer" : "server.rack")
                VStack(alignment: .leading) {
                    Text(verbatim: scope?.context ?? studioText("未关联"))
                    if let scope {
                        Text(verbatim: [scope.cluster, scope.kubeconfig].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                }
                Spacer()
                if selected == scope { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(9).background(selected == scope ? Color.accentColor.opacity(0.12) : Color.clear,
                                   in: .rect(cornerRadius: 8)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct ProjectExportSheet: View {
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    @Environment(\.dismiss) private var dismiss
    @State private var single = false
    @State private var confirmed = false
    @State private var failure: String?
    @State private var revision: Int?

    private var sensitive: Bool {
        (single ? workspace.resource?.containsSecrets : workspace.output?.containsSecrets) ?? true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(studioText("导出 YAML")).font(.title2.bold())
            Text(verbatim: workspace.root.lastPathComponent + " · " + workspace.entryLabel)
            Picker(studioText("导出范围"), selection: $single) {
                Text(studioText("全部资源")).tag(false)
                if let item = workspace.resource {
                    Text(verbatim: item.kind + " / " + item.name).tag(true)
                }
            }.pickerStyle(.radioGroup).onChange(of: single) { confirmed = false }
            if sensitive {
                Toggle(studioText("我确认导出未遮挡的 Secret 内容。"), isOn: $confirmed).foregroundStyle(.orange)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            if revision != files.revision || !workspace.exportable {
                Text(studioText("预览已变更，请重新打开导出窗口。")).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("导出…"), action: save).keyboardShortcut(.defaultAction)
                    .disabled(!workspace.exportable || revision != files.revision || (sensitive && !confirmed))
            }
        }.frame(width: 382, alignment: .leading).padding(20).onAppear { revision = files.revision }
    }

    private func save() {
        guard let yaml = single ? workspace.resource?.rawYAML : workspace.output?.rawYAML else { return }
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.yaml]
        dialog.nameFieldStringValue = workspace.root.lastPathComponent + "-" +
            (single ? "resource" : (workspace.entryLabel as NSString).lastPathComponent) + ".yaml"
        guard dialog.runModal() == .OK, let destination = dialog.url else { return }
        guard revision == files.revision, workspace.exportable, !sensitive || confirmed else { return }
        do {
            try ConfigurationYAMLFile.write(yaml, to: destination)
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

/// Keep the preferred width when the window is temporarily too small to fit it.
private struct ProjectDivider: View {
    @Binding var width: CGFloat
    let limits: ClosedRange<CGFloat>
    let label: String
    let trailing: Bool
    @State private var initial: CGFloat?

    private func clamp(_ value: CGFloat) -> CGFloat { min(limits.upperBound, max(limits.lowerBound, value)) }

    var body: some View {
        Divider().frame(width: 1)
            .overlay {
                Color.clear.frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { event in
                            let origin = initial ?? clamp(width)
                            initial = origin
                            width = clamp(origin + event.translation.width * (trailing ? -1 : 1))
                        }
                        .onEnded { _ in initial = nil })
            }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(String(Int(clamp(width))))
            .accessibilityAdjustableAction { direction in
                width = clamp(clamp(width) + (direction == .increment ? 16 : -16))
            }
            .zIndex(1)
    }
}

/// One tint, with the folded document cut out of a Kubernetes-style badge.
/// A 20 pt grid keeps the two indented lines legible at both toolbar and tree sizes.
struct ProjectIcon: View {
    let size: CGFloat

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 9.2, y: 0.8))
            path.addQuadCurve(to: CGPoint(x: 10.8, y: 0.8), control: CGPoint(x: 10, y: 0.4))
            path.addLine(to: CGPoint(x: 17.2, y: 3.9))
            path.addQuadCurve(to: CGPoint(x: 18.1, y: 5), control: CGPoint(x: 17.9, y: 4.2))
            path.addLine(to: CGPoint(x: 19.7, y: 12))
            path.addQuadCurve(to: CGPoint(x: 19.4, y: 13.4), control: CGPoint(x: 19.9, y: 12.8))
            path.addLine(to: CGPoint(x: 15, y: 18.9))
            path.addQuadCurve(to: CGPoint(x: 13.8, y: 19.5), control: CGPoint(x: 14.5, y: 19.5))
            path.addLine(to: CGPoint(x: 6.2, y: 19.5))
            path.addQuadCurve(to: CGPoint(x: 5, y: 18.9), control: CGPoint(x: 5.5, y: 19.5))
            path.addLine(to: CGPoint(x: 0.6, y: 13.4))
            path.addQuadCurve(to: CGPoint(x: 0.3, y: 12), control: CGPoint(x: 0.1, y: 12.8))
            path.addLine(to: CGPoint(x: 1.9, y: 5))
            path.addQuadCurve(to: CGPoint(x: 2.8, y: 3.9), control: CGPoint(x: 2.1, y: 4.2))
            path.closeSubpath()

            path.move(to: CGPoint(x: 6.5, y: 5))
            path.addLine(to: CGPoint(x: 11.5, y: 5))
            path.addLine(to: CGPoint(x: 14.5, y: 8))
            path.addLine(to: CGPoint(x: 14.5, y: 15))
            path.addQuadCurve(to: CGPoint(x: 13.5, y: 16), control: CGPoint(x: 14.5, y: 16))
            path.addLine(to: CGPoint(x: 6.5, y: 16))
            path.addQuadCurve(to: CGPoint(x: 5.5, y: 15), control: CGPoint(x: 5.5, y: 16))
            path.addLine(to: CGPoint(x: 5.5, y: 6))
            path.addQuadCurve(to: CGPoint(x: 6.5, y: 5), control: CGPoint(x: 5.5, y: 5))
            path.closeSubpath()
            path.addLines([CGPoint(x: 11, y: 6), CGPoint(x: 13.5, y: 8.5), CGPoint(x: 11, y: 8.5)])
            path.closeSubpath()
            path.addRoundedRect(in: CGRect(x: 7, y: 10, width: 6, height: 1.4), cornerSize: CGSize(width: 0.7, height: 0.7))
            path.addRoundedRect(in: CGRect(x: 8.5, y: 12.6, width: 4.5, height: 1.4), cornerSize: CGSize(width: 0.7, height: 0.7))
        }
        .applying(CGAffineTransform(scaleX: size / 20, y: size / 20))
        .fill(style: FillStyle(eoFill: true))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ProjectIssueCounts {
    let errors: Int
    let warnings: Int

    @MainActor init(_ workspace: ProjectWorkspace) {
        let issues = workspace.issues
        errors = issues.count { $0.severity == .error } + (workspace.error == nil ? 0 : 1)
        warnings = issues.count { $0.severity == .warning } + workspace.files.messages.count +
            (workspace.output?.warnings.count ?? 0)
    }

    var width: CGFloat {
        let visible = [errors, warnings].filter { $0 > 0 }
        guard !visible.isEmpty else { return 0 }
        return 14 + visible.reduce(CGFloat.zero) { $0 + 29 + CGFloat(String($1).count) * 9 }
    }
}

/// Share the label measurements between the AppKit glass and the two SwiftUI controls.
struct ProjectDestinationLayout: Equatable {
    static let fontSize: CGFloat = 13
    static let icon: CGFloat = 17
    static let labelGap: CGFloat = 5
    static let separator: CGFloat = 8
    static let gap: CGFloat = 8
    static let padding: CGFloat = 12
    static let compactMenu: CGFloat = 23
    static let compactGap: CGFloat = 5
    static let compactPadding: CGFloat = 8
    let entry: String
    let context: String

    @MainActor init(_ workspace: ProjectWorkspace) {
        entry = workspace.entryLabel
        context = workspace.context?.context ?? studioText("未关联")
    }

    private func labelWidth(_ text: String, weight: NSFont.Weight) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Self.fontSize, weight: weight)
        return Self.icon + Self.labelGap + ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2
    }

    private var chrome: CGFloat { 2 * (Self.padding + Self.gap) + Self.separator }
    private var entryWidth: CGFloat { labelWidth(entry, weight: .medium) }
    private var contextWidth: CGFloat { labelWidth(context, weight: .regular) }
    var preferredWidth: CGFloat { min(320, chrome + entryWidth + contextWidth) }

    func isCompact(_ width: CGFloat) -> Bool {
        width < min(220, preferredWidth)
    }

    private var compactWidth: CGFloat {
        let fixed = Self.compactMenu + Self.separator + 2 * (Self.compactPadding + Self.compactGap)
        return fixed + contextWidth
    }

    func fittedWidth(in space: CGFloat) -> CGFloat {
        min(space, isCompact(space) ? compactWidth : preferredWidth)
    }

    func showsContext(in width: CGFloat) -> Bool {
        width >= min(112, compactWidth)
    }

    func menuWidth(in width: CGFloat) -> CGFloat {
        let available = width - chrome
        // Give unused space from a short label to its longer neighbour.
        return min(entryWidth, max(floor(available * 0.46), available - contextWidth))
    }
}

struct ProjectToolbarControl: View {
    enum Group { case project, destination, issues }
    let group: Group
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    @ObservedObject var projects: ProjectWindows
    @ObservedObject var model: WorkbenchModel
    @State private var launcher = false
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    private var ink: Color { scheme == .dark ? .white.opacity(0.90) : .black.opacity(0.84) }

    var body: some View {
        GeometryReader { geometry in
            groupContent(width: geometry.size.width)
                .buttonStyle(.plain).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if (hovering || launcher) && group != .destination {
                        Capsule().fill(ink.opacity(0.10)).padding(2).allowsHitTesting(false)
                    }
                }
                .onHover { hovering = $0 }
        }
    }

    private func renderStatus(short: Bool = false) -> String {
        if workspace.needsTarget { return short ? studioText("选择目标") : studioText("选择渲染目标") }
        if workspace.rendering { return studioText("正在渲染…") }
        if !workspace.authorized { return studioText("仅编辑") }
        if workspace.renderCancelled { return studioText("已停止") }
        if workspace.error != nil { return studioText("渲染失败") }
        if workspace.output == nil { return short ? studioText("工作台") : studioText("项目工作台") }
        if workspace.stale { return short ? studioText("已过期") : studioText("预览已过期") }
        return studioText("渲染成功")
    }

    @ViewBuilder private func groupContent(width: CGFloat) -> some View {
        switch group {
        case .project:
            projectSwitcher(width: width)
        case .destination:
            destination(width: width)
        case .issues:
            issueCounts
        }
    }

    private func projectSwitcher(width: CGFloat) -> some View {
        let compact = width < 140
        let name = workspace.root.lastPathComponent
        let status = renderStatus()
        return Button { launcher.toggle() } label: {
            HStack(spacing: compact ? 4 : 7) {
                Image(systemName: "folder")
                    .font(.system(size: compact ? 13 : 15, weight: .medium))
                    .frame(width: compact ? 15 : 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: name).font(.system(size: compact ? 12 : 13, weight: .semibold))
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: status).fixedSize()
                        Text(verbatim: renderStatus(short: true))
                    }
                    .font(.system(size: compact ? 10 : 11))
                    .foregroundStyle(workspace.error != nil ? Color.red : ink.opacity(0.74))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(ink.opacity(0.76))
            }
            .foregroundStyle(ink)
            .padding(.horizontal, compact ? 9 : 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .help(studioText("切换项目") + "\n" + workspace.root.path + "\n" + status)
        .accessibilityLabel(studioText("切换项目") + " · " + name)
        .accessibilityValue(status)
        .accessibilityIdentifier("project.switch")
        .popover(isPresented: $launcher, arrowEdge: .bottom) {
            ProjectLauncher(projects: projects, current: workspace) { launcher = false }
        }
    }

    private func destination(width: CGFloat) -> some View {
        typealias Metrics = ProjectDestinationLayout
        let metrics = Metrics(workspace)
        let context = metrics.context
        let compact = metrics.isCompact(width)
        let contextTint = workspace.context.flatMap { model.preferences.contextAppearance(in: $0).color }
        let linkColor = contextTint.map { Color(nsColor: $0.tint) } ?? ink.opacity(0.76)
        return HStack(spacing: compact ? Metrics.compactGap : Metrics.gap) {
            Menu {
                Button { workspace.select(nil) } label: {
                    Label(studioText("单文件预览"), systemImage: workspace.entry == nil && !workspace.needsTarget ? "checkmark" : "doc")
                }
                Divider()
                ForEach(files.entries, id: \.self) { dir in
                    Button { workspace.select(dir) } label: {
                        Label(dir == "." ? workspace.root.lastPathComponent + " /" : dir,
                              systemImage: workspace.entry == dir ? "checkmark" : "square.3.layers.3d")
                    }
                }
            } label: {
                HStack(spacing: Metrics.labelGap) {
                    Image(systemName: "square.3.layers.3d").frame(width: Metrics.icon).foregroundStyle(ink.opacity(0.78))
                    if !compact { Text(verbatim: metrics.entry).fontWeight(.medium) }
                }.foregroundStyle(ink)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: compact ? Metrics.compactMenu : metrics.menuWidth(in: width))
                .accessibilityLabel(metrics.entry).accessibilityIdentifier("project.entry").help(metrics.entry)
            Image(systemName: "chevron.right").font(.caption.bold()).frame(width: Metrics.separator).foregroundStyle(ink.opacity(0.72))
            Button { workspace.contextPicker = true } label: {
                HStack(spacing: Metrics.labelGap) {
                    Image(systemName: workspace.linked ? "link" : "exclamationmark.triangle.fill")
                        .frame(width: Metrics.icon)
                        .foregroundStyle(workspace.linked ? linkColor : .orange)
                    if metrics.showsContext(in: width) { Text(verbatim: context).foregroundStyle(ink) }
                }.frame(minWidth: 23, maxWidth: .infinity, minHeight: 30).contentShape(Rectangle())
            }
            .help((workspace.linked ? studioText("关联 Context") : studioText("原关联不可用")) + " " + context)
            .accessibilityLabel(studioText("关联 Context") + " " + context).accessibilityIdentifier("project.context")
        }.font(.system(size: Metrics.fontSize))
            .padding(.horizontal, compact ? Metrics.compactPadding : Metrics.padding)
    }

    private var issueCounts: some View {
        let counts = ProjectIssueCounts(workspace)
        return Button { workspace.navigate(to: .issues); workspace.panel = nil } label: {
            HStack(spacing: 10) {
                if counts.errors > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.red)
                        Text(String(counts.errors))
                    }
                }
                if counts.warnings > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(scheme == .dark ? Color.yellow : .orange)
                        Text(String(counts.warnings))
                    }
                }
            }
            .foregroundStyle(ink).monospacedDigit().minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, minHeight: 30).contentShape(Capsule())
        }.help(studioText("问题")).accessibilityIdentifier("project.issues")
    }
}
