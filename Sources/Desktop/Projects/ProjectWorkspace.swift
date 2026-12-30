import AppKit
import Combine
import SwiftUI

@MainActor
final class ProjectWorkspace: ObservableObject {
    enum Panel { case issues, output }
    enum Navigator: CaseIterable { case files, outline, search, issues, changes }
    @Published private(set) var root: URL
    @Published private(set) var suggestedRoot: ProjectRootSuggestion?
    @Published var rootReview: ProjectRootSuggestion?
    @Published var dismissedRoot: URL?
    let files: ProjectFiles
    let preferences: ProjectPreferences
    let model: WorkbenchModel
    @Published private(set) var context: DesktopContextKey?
    @Published private(set) var entry: String?
    @Published private(set) var needsTarget = false
    @Published private(set) var authorizedTool: String?
    @Published private(set) var output: ProjectRenderResult?
    @Published private(set) var provenance = ProjectProvenance()
    private var selections = [String: [String]]()
    @Published private(set) var rendering = false
    @Published private(set) var renderCancelled = false
    @Published private(set) var error: String?
    @Published private(set) var location: (path: String, position: YAMLPosition)?
    @Published var showForm = false
    @Published var showYAML = false
    @Published var resourceID: Int?
    @Published var panel: Panel?
    @Published var compactPreview = false
    @Published var compactTree = false
    @Published var navigator = Navigator.files
    @Published var cursor = YAMLPosition(line: 1, column: 1)
    @Published var searchQuery = ""
    @Published var focusSearch = 0
    @Published private(set) var analysis = ProjectAnalysis()
    @Published private(set) var indexing = false
    @Published private(set) var analysisID = 0
    private var analyzedRevision = -1
    private var analyzedDraft = -1
    let index = ProjectIndex()
    private var analysisTask: Task<Void, Never>?
    private var observations: Set<AnyCancellable> = []
    var usesDrawer = false
    var usesCompactTree = false
    @Published var showPreview = true
    @Published var showSidebar = true
    @Published var treeWidth: CGFloat
    @Published var previewWidth: CGFloat
    @Published var contextPicker = false
    @Published var showingExport = false
    private var initial = true
    private var lastTarget: String?
    private var lastRevision = -1
    private var lastSource = ""
    private var renderTask: Task<Void, Never>?
    private var stopped = false
    private var generation = UUID()
    private var dependencies: Set<String>?
    @Published private(set) var references: [String] = []

    init(root: URL, model: WorkbenchModel, preferences: ProjectPreferences) {
        self.root = ProjectDisk.canonical(root)
        self.model = model
        self.preferences = preferences
        treeWidth = preferences.width(root, field: "sidebar", fallback: 288)
        previewWidth = preferences.width(root, field: "preview", fallback: 320)
        showPreview = preferences.pane(root, field: "showPreview")
        showSidebar = preferences.pane(root, field: "showSidebar")
        context = preferences.association(root)
        files = ProjectFiles(root: root)
        Publishers.CombineLatest3(files.$revision, files.$draftRevision, files.$selected)
            .dropFirst().sink { [weak self] _, _, _ in self?.scheduleAnalysis() }
            .store(in: &observations)
    }

    /// The editor may only offer fixes against the exact draft that was checked.
    func isChecked(_ path: String) -> Bool {
        files.revision == analyzedRevision && (files.edits[path] ?? 0) <= analyzedDraft
    }

    var issues: [ProjectIssue] {
        analysis.issues.filter { isChecked($0.path) }
    }

    func diagnostics(for tab: ProjectFileTab) -> [ProjectIssue] {
        guard isChecked(tab.path) else { return [] }
        return analysis.issues.filter { $0.path == tab.path }.map {
            var issue = $0
            if tab.conflicted { issue.fix = nil }
            return issue
        }
    }

    private func scheduleAnalysis(immediate: Bool = false) {
        guard !stopped else { return }
        analysisTask?.cancel()
        if !indexing { indexing = true }
        analysisTask = Task { [weak self, files, root, index] in
            if !immediate {
                let large = (files.active?.text.utf8.count ?? 0) > 512 * 1024
                try? await Task.sleep(for: .milliseconds(large ? 850 : 390))
            }
            guard !Task.isCancelled else { return }
            let revision = files.revision, draft = files.draftRevision
            let drafts = Dictionary(uniqueKeysWithValues: files.tabs.filter(\.dirty).map { ($0.path, $0.text) })
            let result = await index.update(root: root, paths: files.paths, entries: files.entries,
                                            drafts: drafts, active: files.selected, revision: revision)
            guard !Task.isCancelled, let self, !self.stopped,
                  revision == files.revision, draft == files.draftRevision else { return }
            self.analyzedRevision = revision
            self.analyzedDraft = draft
            self.analysis = result
            self.updateRootSuggestion()
            self.indexing = false
            self.analysisID &+= 1
        }
    }

    private func updateRootSuggestion() {
        let active = files.selected.flatMap { path in
            ProjectDisk.filenames.contains((path as NSString).lastPathComponent) ? ProjectDisk.parent(path) : nil
        }
        let next = (entry ?? active).flatMap { analysis.suggestedRoot(for: root, entry: $0) }
        if next != suggestedRoot { suggestedRoot = next }
    }

    func expandRoot(_ plan: ProjectRootSuggestion, canAdopt: () -> Bool) async throws {
        let previousEntry = entry
        let previousContext = context
        func valid() -> Bool {
            !stopped && root == plan.original && suggestedRoot == plan && entry == previousEntry &&
            context == previousContext && files.revision == analyzedRevision &&
            files.draftRevision == analyzedDraft && canAdopt()
        }
        guard valid() else { throw ProjectRenderFailure(studioText("项目或引用已变化，请重新检查根目录。")) }
        try await files.expand(to: plan, entry: previousEntry, validate: valid)

        // This is still the same editor window, but permission to run a tool
        // against the old directory must never follow it into a broader scope.
        cancelRender()
        authorizedTool = nil
        selections.removeAll()
        lastTarget = nil
        lastRevision = -1
        root = files.root
        entry = previousEntry.map(plan.rebased)
        preferences.setEntry(needsTarget ? nil : entry ?? "", for: root)
        preferences.associate(context, with: root)
        preferences.remember(root)
        suggestedRoot = nil
        dismissedRoot = nil
        analysis = ProjectAnalysis()
        analyzedRevision = -1
        analyzedDraft = -1
        if panel == .issues { panel = nil }
        scheduleAnalysis(immediate: true)
        synchronize(force: true)
    }

    func navigate(to page: Navigator) {
        navigator = page
        compactPreview = false
        if usesCompactTree { compactTree = true } else { showSidebar = true }
        if page == .search { focusSearch &+= 1 }
    }

    func showEditor() {
        compactTree = false
        compactPreview = false
    }

    func associate(_ value: DesktopContextKey?) {
        context = value
        preferences.associate(value, with: root)
    }

    var linked: Bool { context.map { model.contexts.map(model.contextScope(for:)).contains($0) } ?? true }

    func scanCompleted() {
        guard !files.scanning, !stopped else { return }
        if initial {
            initial = false
            let preferred = preferences.entry(root)
            if preferred != "" {
                if let preferred, files.entries.contains(preferred) {
                    entry = preferred
                } else if preferred == nil, files.entries.count == 1 {
                    entry = files.entries.first
                } else {
                    needsTarget = !files.entries.isEmpty
                }
            }
            if files.active == nil, let path = entry.flatMap(files.entryPath) ?? files.paths.first { files.preview(path) }
            scheduleAnalysis(immediate: true)
        } else if let entry, !files.entries.contains(entry) {
            self.entry = nil
            needsTarget = true
        } else if entry == nil, preferences.entry(root) == nil, !files.entries.isEmpty {
            needsTarget = true
        }
        synchronize()
    }

    func select(_ next: String?) {
        guard next != entry || needsTarget, next.map(files.entries.contains) ?? true else { return }
        needsTarget = false
        entry = next
        updateRootSuggestion()
        preferences.setEntry(next ?? "", for: root)
        if usesDrawer { compactTree = false; compactPreview = true } else { showPreview = true }
        synchronize()
    }

    var entryLabel: String {
        if needsTarget { return studioText("选择渲染目标") }
        if let entry { return entry == "." ? root.lastPathComponent + " /" : entry }
        return studioText("单文件预览")
    }

    var authorized: Bool {
        !needsTarget && (entry == nil || (authorizedTool != nil && authorizedTool == model.tools.kubectl))
    }

    var unsaved: [String] {
        if entry == nil { return files.active.map { $0.dirty ? [$0.path] : [] } ?? [] }
        guard let dependencies else { return files.dirtyPaths }
        return files.dirtyPaths.filter { dependencies.contains($0) }
    }

    func excluded(_ path: String) -> Bool {
        entry != nil && dependencies?.contains(path) == false && !rendering && error == nil
    }

    private var target: String? { needsTarget ? nil : entry.map { "dir/" + $0 } ?? files.selected.map { "file/" + $0 } }
    var stale: Bool { renderCancelled || lastTarget != target || files.revision != lastRevision || !unsaved.isEmpty }
    var exportable: Bool {
        output != nil && !rendering && error == nil && !files.scanning && !stale && authorized
    }

    /// Only accept the exact tool shown in this window's confirmation prompt.
    func approveRender(using tool: String) -> Bool {
        guard !stopped, tool == model.tools.kubectl else { return false }
        authorizedTool = tool
        return true
    }

    func cancelRender() {
        guard rendering else { return }
        generation = UUID()
        renderTask?.cancel()
        renderTask = nil
        rendering = false
        renderCancelled = true
    }

    func requestRender() {
        guard !rendering, target != nil else { return }
        if showForm, NSApp.keyWindow?.makeFirstResponder(nil) == false { return }
        if entry != nil, !authorized {
            guard let tool = model.tools.kubectl else { return }
            let alert = NSAlert()
            alert.messageText = studioText("允许本地渲染此项目？")
            alert.informativeText = [root.path, tool,
                studioText("在本窗口中使用此工具渲染项目内的配置。保存后自动更新预览。禁用网络、外部插件和 Helm。")
            ].joined(separator: "\n\n")
            alert.addButton(withTitle: studioText("仅编辑"))
            alert.addButton(withTitle: studioText("允许本次渲染"))
            guard alert.runModal() == .alertSecondButtonReturn, approveRender(using: tool) else { return }
        }
        let paths = unsaved
        if !paths.isEmpty {
            let alert = NSAlert()
            alert.messageText = studioText("保存后更新预览？")
            alert.informativeText = paths.joined(separator: "\n")
            alert.addButton(withTitle: studioText("保存并渲染"))
            alert.addButton(withTitle: studioText("仅使用已保存版本"))
            alert.addButton(withTitle: studioText("取消")).keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                for path in paths where !files.save(path) { return }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        if usesDrawer { compactTree = false; compactPreview = true } else { showPreview = true }
        synchronize(force: true)
    }

    func toolChanged() {
        authorizedTool = nil
        if entry != nil { synchronize(force: true) }
    }

    func synchronize(force: Bool = false) {
        guard !initial, !stopped else { return }
        let changed = lastTarget != target
        let source = entry == nil ? files.active?.baseline ?? "" : ""
        guard force || changed || lastRevision != files.revision || !lastSource.utf8.elementsEqual(source.utf8) else { return }
        renderTask?.cancel()
        generation = UUID()
        if changed || !authorized {
            if let lastTarget, output != nil {
                selections[lastTarget] = selectionIdentity
            }
            output = nil
            provenance = .init()
            resourceID = nil
            dependencies = nil
            references = []
        }
        lastTarget = target
        lastRevision = files.revision
        lastSource = source
        error = nil
        renderCancelled = false
        location = nil
        rendering = false
        guard authorized, target != nil else { return }
        rendering = true
        let directory = entry.map { root.appendingPathComponent($0, isDirectory: true) }
        let conflict = entry == nil ? files.active.flatMap { $0.conflicted ? $0.path : nil } : nil
        let tool = authorizedTool
        let manifests = Dictionary(uniqueKeysWithValues: files.entries.compactMap { dir in
            files.entryPath(dir).map { (dir, $0) }
        })
        renderTask = Task { [weak self, root, generation, entry] in
            do {
                if !force { try await Task.sleep(for: .milliseconds(220)) }
                let result: ProjectRenderResult
                var inputs: ProjectInputs?
                if let directory, let tool, let entry {
                    guard ProjectDisk.canonical(root).path == root.path else {
                        throw ProjectRenderFailure(studioText("无法读取项目目录，请检查路径和访问权限。"))
                    }
                    result = try await ProjectRenderer.render(root: root, entry: directory, kubectl: tool)
                    inputs = await ProjectInputs.read(root: root, entry: entry, manifests: manifests)
                } else {
                    let saved = try conflict.map { try ProjectDisk.read(root, $0) } ?? source
                    result = try await ProjectRenderer.preview(saved)
                }
                try Task.checkCancellation()
                guard let self, generation == self.generation else { return }
                self.dependencies = inputs?.paths
                self.references = inputs?.patches.filter { self.files.paths.contains($0) } ?? []
                let selected = self.output == nil ? self.lastTarget.flatMap { self.selections[$0] } : self.selectionIdentity
                self.output = result
                self.provenance = inputs?.provenance ?? .init()
                self.resourceID = selected == [] && self.showYAML ? nil : result.resources.first {
                    [$0.apiVersion, $0.kind, $0.namespace, $0.name] == selected
                }?.id ?? result.resources.first?.id
                self.rendering = false
                if self.panel == .issues { self.panel = nil }
            } catch {
                guard !Task.isCancelled, let self, generation == self.generation else { return }
                self.rendering = false
                self.dependencies = nil
                self.references = []
                self.error = error.localizedDescription
                if let failure = error as? ProjectRenderFailure {
                    let prefix = root.path + "/"
                    let path = failure.file.flatMap { $0.path.hasPrefix(prefix) ? String($0.path.dropFirst(prefix.count)) : nil }
                    if let file = path ?? entry.flatMap({ manifests[$0] }) ?? self.files.selected {
                        self.location = (file, .init(line: failure.line ?? 1, column: failure.column ?? 1))
                    }
                } else if let diagnostic = error as? YAMLDiagnostic, let path = self.files.selected {
                    self.location = (path, diagnostic.position ?? .init(line: 1, column: 1))
                }
                if self.navigator != .issues || !self.showSidebar { self.panel = .issues }
            }
        }
    }

    var resource: ProjectRenderedResource? { output?.resources.first { $0.id == resourceID } }

    private var selectionIdentity: [String] {
        resource.map { [$0.apiVersion, $0.kind, $0.namespace, $0.name] } ?? []
    }

    func revealError() {
        guard let location else { return }
        reveal(location.path, position: location.position)
    }

    func reveal(_ path: String, position: YAMLPosition, range: NSRange? = nil) {
        files.open(path)
        guard let tab = files.active, tab.path == path else { return }
        showEditor()
        showForm = false
        let source = tab.text as NSString
        if let target = range ?? YAMLSourceLines(source).range(at: position, in: source),
           NSMaxRange(target) <= source.length {
            tab.session.projectReveal(target)
        }
    }

    func stop() {
        preferences.setPane(showSidebar, root, field: "showSidebar")
        preferences.setPane(showPreview, root, field: "showPreview")
        preferences.saveWidths(root, sidebar: treeWidth, preview: previewWidth)
        stopped = true
        observations.removeAll()
        analysisTask?.cancel()
        renderTask?.cancel()
        files.stop()
        authorizedTool = nil
    }
}
