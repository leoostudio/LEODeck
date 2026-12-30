import AppKit
import CoreServices
import Darwin
import Foundation

struct ProjectFileTab: Identifiable {
    var id: String { path }
    var path: String
    var text: String
    var baseline: String
    let session: YAMLEditorSession
    var conflicted = false
    var dirty: Bool { conflicted || !text.utf8.elementsEqual(baseline.utf8) }
}

struct ProjectFileNode: Identifiable, Sendable {
    let path: String
    let directory: Bool
    let identity: ProjectDisk.Identity
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { ProjectDisk.parent(path) }
}

enum ProjectDisk {
    // Foundation can abbreviate /private/var to /var even after resolving links.
    // FSEvents, directory enumeration and O_NOFOLLOW_ANY need the physical path.
    static func canonical(_ root: URL) -> URL {
        guard let resolved = realpath(root.path, nil) else { return root.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: root.hasDirectoryPath)
    }

    static let filenames = ["kustomization.yaml", "kustomization.yml", "Kustomization"]
    static let skipped: Set<String> = [".git", ".build", ".svn", ".hg", "node_modules", ".venv"]
    static func parent(_ path: String) -> String {
        let value = (path as NSString).deletingLastPathComponent
        return value.isEmpty ? "." : value
    }

    static func child(_ name: String, in parent: String) -> String {
        parent == "." ? name : parent + "/" + name
    }

    static func editable(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == "Kustomization" || ["yaml", "yml", "json"].contains((name as NSString).pathExtension.lowercased())
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
            && !skipped.contains(name.lowercased()) && name != "DerivedData"
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let changed: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    // Walk the entire parent path without following links, then anchor reads and
    // atomic replacements to that descriptor even if the directory is renamed.
    private static func withParent<T>(_ root: URL, _ path: String, _ body: (Int32, String) throws -> T) throws -> T {
        let parts = path.components(separatedBy: "/")
        guard let name = parts.last, parts.allSatisfy(validName) else { throw CocoaError(.fileReadInvalidFileName) }
        let parent = root.appendingPathComponent(parts.dropLast().joined(separator: "/"), isDirectory: true)
        let fd = Darwin.open(parent.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw error() }
        defer { Darwin.close(fd) }
        return try body(fd, name)
    }

    private static func read(_ directory: Int32, _ name: String) throws -> (String, stat) {
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw error() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        let limit = ConfigurationYAMLFile.maximumBytes
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ConfigurationFailure.yamlTooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return (text, info)
    }

    static func read(_ root: URL, _ path: String) throws -> String {
        try withParent(root, path) { try read($0, $1).0 }
    }

    static func save(_ tab: ProjectFileTab, in root: URL) throws {
        guard tab.text.utf8.count <= ConfigurationYAMLFile.maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
        try withParent(root, tab.path) { directory, name in
            let temporary = ".leodeck-" + UUID().uuidString
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw error() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                try? handle.close()
                unlinkat(directory, temporary, 0)
            }
            try handle.write(contentsOf: Data(tab.text.utf8))
            try handle.synchronize()
            let (current, info) = try read(directory, name)
            guard current.utf8.elementsEqual(tab.baseline.utf8) else { throw CocoaError(.fileWriteFileExists) }
            guard info.st_mode & 0o222 != 0, faccessat(directory, name, W_OK, 0) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
            guard fchmod(fd, info.st_mode & 0o777) == 0,
                  renameat(directory, temporary, directory, name) == 0 else { throw error() }
        }
    }

    static func create(_ root: URL, path: String, directory: Bool) throws {
        try withParent(root, path) { fd, name in
            if directory {
                guard mkdirat(fd, name, 0o700) == 0 else { throw error() }
            } else {
                let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw error() }
                Darwin.close(file)
            }
        }
    }

    // The confirmation sheet refers to the scanned item, not whatever a checkout
    // or external editor may have put at the same path while the sheet was open.
    static func change(_ node: ProjectFileNode, in root: URL, to newName: String?) throws {
        try withParent(root, node.path) { fd, name in
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == (node.directory ? S_IFDIR : S_IFREG),
                  node.identity == Identity(info) else { throw ProjectFileError.changed }
            if let newName {
                guard validName(newName), node.directory || editable(newName) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                guard renameatx_np(fd, name, fd, newName, UInt32(RENAME_EXCL)) == 0 else { throw error() }
            } else {
                let url = root.appendingPathComponent(node.path, isDirectory: node.directory)
                guard let reference = (url as NSURL).fileReferenceURL(),
                      lstat(reference.path, &info) == 0, Identity(info) == node.identity else {
                    throw ProjectFileError.changed
                }
                try FileManager.default.trashItem(at: reference, resultingItemURL: nil)
            }
        }
    }
}

private enum ProjectFileError: LocalizedError {
    case dirty, changed
    var errorDescription: String? {
        switch self {
        case .dirty: studioText("请先保存或关闭相关草稿。")
        case .changed: studioText("文件已变更，请刷新项目后重试。")
        }
    }
}

private struct ProjectFileIndex: Sendable {
    var stamps: [String: ProjectDisk.Identity] = [:]
    var children: [String: [ProjectFileNode]] = [:]
    var manifests: [String: String] = [:]
    var components: Set<String> = []
    var warnings: [String] = []
    var paths: [String] = []

    static func scan(_ root: URL) -> Self {
        var index = Self()
        var candidates = [String: [String]]()
        var unreadable = false
        let stream = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [],
                                                   options: [.skipsPackageDescendants]) { _, _ in
            unreadable = true
            return true
        }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        while let url = stream?.nextObject() as? URL {
            if Task.isCancelled { return index }
            let name = url.lastPathComponent
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            let folder = info.st_mode & S_IFMT == S_IFDIR
            guard url.path.hasPrefix(prefix), ProjectDisk.validName(name),
                  !name.hasPrefix(".leodeck-"), name != ".DS_Store" else {
                // Calling skipDescendants on a regular file or symlink can
                // unintentionally skip the next directory in Foundation.
                if folder { stream?.skipDescendants() }
                continue
            }
            let path = String(url.path.dropFirst(prefix.count))
            let identity = ProjectDisk.Identity(info)
            if folder {
                if name.hasPrefix(".") && name != ".github" && name != ".config" {
                    stream?.skipDescendants()
                    continue
                }
            } else {
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                // Even non-YAML files can supply a configMapGenerator or secretGenerator.
                index.stamps[path] = identity
                guard ProjectDisk.editable(name) else { continue }
                index.paths.append(path)
            }
            let node = ProjectFileNode(path: path, directory: folder, identity: identity)
            index.children[node.parent, default: []].append(node)
            if !folder && ProjectDisk.filenames.contains(name) { candidates[node.parent, default: []].append(path) }
        }
        if stream == nil || unreadable { index.warnings.append(studioText("部分目录无法读取。")) }
        for parent in index.children.keys {
            index.children[parent]?.sort {
                $0.directory == $1.directory ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.directory
            }
        }
        index.paths.sort()
        for (parent, matches) in candidates.sorted(by: { $0.key < $1.key }) {
            guard matches.count == 1 else {
                index.warnings.append(studioText("此目录有多个 Kustomize 入口文件，请只保留一个。") + " " + parent)
                continue
            }
            guard let text = try? ProjectDisk.read(root, matches[0]) else {
                index.warnings.append(studioText("无法读取文件。") + " " + matches[0])
                continue
            }
            if text.range(of: #"(?m)^kind[ \t]*:[ \t]*["']?Component["']?(?:\s|#|$)"#, options: .regularExpression) == nil {
                index.manifests[parent] = matches[0]
            } else {
                index.components.insert(parent)
            }
        }
        return index
    }
}

// Coalesced FSEvents covers both in-place writes and editor/Git atomic replacements.
// The context owns no window: cancellation releases it along with the stream.
private final class ProjectFileWatch {
    private final class Callback {
        let changed: () -> Void
        init(_ changed: @escaping () -> Void) { self.changed = changed }
    }

    private var stream: FSEventStreamRef?

    init(root: URL, changed: @escaping () -> Void) {
        let callback = Callback(changed)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
                                           retain: { raw in
                                               if let raw { _ = Unmanaged<Callback>.fromOpaque(raw).retain() }
                                               return raw
                                           }, release: { raw in
                                               if let raw { Unmanaged<Callback>.fromOpaque(raw).release() }
                                           }, copyDescription: nil)
        stream = withExtendedLifetime(callback) {
            FSEventStreamCreate(nil, { _, info, _, _, _, _ in
                if let info { Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().changed() }
            }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
        }
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        if !FSEventStreamStart(stream) {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    var started: Bool { stream != nil }
    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

enum ProjectFileDialog: Identifiable {
    case search
    case create(String, Bool)
    case rename(ProjectFileNode)
    case trash(ProjectFileNode)
    case compare(String)
    case conflict(String)
    case revert(String)
    case close(String)
    var id: String { String(describing: self) }
}

@MainActor
final class ProjectFiles: ObservableObject {
    @Published private(set) var root: URL
    @Published private(set) var tabs = [ProjectFileTab]()
    @Published private(set) var selected: String?
    @Published private(set) var paths = [String]()
    @Published private(set) var entries = [String]()
    @Published private(set) var scanning = false
    @Published private(set) var revision = 0
    @Published private(set) var draftRevision = 0
    @Published private(set) var previewPath: String?
    private(set) var edits: [String: Int] = [:]
    private var history = [String]()
    @Published private(set) var historyIndex = -1
    @Published private(set) var messages = [String]()
    @Published var expanded = Set<String>()
    @Published var dialog: ProjectFileDialog?
    @Published var failure: String?
    @Published var notice: String?

    private var index = ProjectFileIndex()
    private var watch: ProjectFileWatch?
    private var fallback: Task<Void, Never>?
    private var worker: Task<ProjectFileIndex, Never>?
    private var rescan = false
    private var initialized = false

    init(root: URL) {
        self.root = ProjectDisk.canonical(root)
        startWatching()
    }

    private func startWatching() {
        watch = ProjectFileWatch(root: self.root) { [weak self] in
            guard let self, self.watch != nil else { return }
            self.scan()
        }
        if watch?.started != true {
            fallback = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    guard let self else { break }
                    if !self.scanning { self.scan() }
                }
            }
        }
        scan()
    }

    /// Stage the wider index before touching any open tab. A failed or cancelled
    /// scan leaves the existing watch, history and editor sessions in place.
    func expand(to plan: ProjectRootSuggestion, entry: String?, validate: () -> Bool) async throws {
        let task = Task.detached(priority: .userInitiated) { () throws -> ProjectFileIndex in
            let parent = plan.proposed
            guard ProjectDisk.canonical(parent).path == parent.path,
                  ProjectDisk.canonical(plan.original).path == plan.original.path,
                  FileManager.default.isReadableFile(atPath: parent.path) else {
                throw ProjectRenderFailure(studioText("无法读取项目目录，请检查路径和访问权限。"))
            }
            // ProjectDisk rejects symlinks at every level. Verify the dependency
            // before starting a potentially large recursive scan.
            guard ProjectDisk.filenames.contains(where: { name in
                (try? ProjectDisk.read(parent, ProjectDisk.child(name, in: plan.dependency))) != nil
            }) else { throw ProjectRenderFailure(studioText("未找到可读取的 Kustomize 依赖目录，请检查引用路径。")) }
            try Task.checkCancellation()
            let prepared = ProjectFileIndex.scan(parent)
            try Task.checkCancellation()
            guard plan.component ? prepared.components.contains(plan.dependency) : prepared.manifests[plan.dependency] != nil else {
                if prepared.components.contains(plan.dependency) {
                    throw ProjectRenderFailure(studioText("请在 components 中引用此组件目录。"))
                }
                if prepared.manifests[plan.dependency] != nil {
                    throw ProjectRenderFailure(studioText("components 需要引用包含 kind: Component 的目录。"))
                }
                throw ProjectRenderFailure(studioText("未找到可读取的 Kustomize 依赖目录，请检查引用路径。"))
            }
            return prepared
        }
        let prepared = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard root == plan.original, validate(),
              let stamp = prepared.stamps[plan.rebased(plan.source)], stamp == index.stamps[plan.source],
              entry.map({ prepared.manifests[plan.rebased($0)] != nil }) ?? true,
              tabs.allSatisfy({ $0.conflicted || prepared.stamps[plan.rebased($0.path)] != nil }) else {
            throw ProjectRenderFailure(studioText("项目或引用已变化，请重新检查根目录。"))
        }
        stop()
        rescan = false
        root = plan.proposed
        history = history.map(plan.rebased)
        edits = Dictionary(uniqueKeysWithValues: edits.map { (plan.rebased($0.key), $0.value) })
        expanded = Set(expanded.map(plan.rebased))
        var parent = plan.prefix
        while parent != "." { expanded.insert(parent); parent = ProjectDisk.parent(parent) }
        tabs = tabs.map { tab in
            var next = tab
            next.path = plan.rebased(tab.path)
            return next
        }
        previewPath = previewPath.map(plan.rebased)
        selected = selected.map(plan.rebased)
        index = ProjectFileIndex()
        accept(prepared)
        // Reconcile any events between enumeration and installing the new watch.
        startWatching()
    }

    var active: ProjectFileTab? { tabs.first { $0.path == selected } }
    var dirtyPaths: [String] { tabs.filter(\.dirty).map(\.path) }
    func entryPath(_ entry: String) -> String? { index.manifests[entry] }
    func children(of parent: String) -> [ProjectFileNode] { index.children[parent] ?? [] }

    func scan() {
        guard !scanning else { rescan = true; return }
        scanning = true
        let task = Task.detached(priority: .utility) { [root] in ProjectFileIndex.scan(root) }
        worker = task
        Task { [weak self] in
            let result = await task.value
            guard !task.isCancelled, let self else { return }
            if !self.rescan { self.accept(result) }
            self.scanning = false
            if self.rescan { self.rescan = false; self.scan() }
        }
    }

    func stop() {
        watch = nil
        fallback?.cancel()
        worker?.cancel()
        scanning = false
    }

    private func accept(_ current: ProjectFileIndex) {
        let changes = initialized && index.stamps != current.stamps
        if !initialized {
            expanded = Set(["base", "overlays"] + current.manifests.keys.filter { $0 != "." }.sorted().prefix(4))
        }
        let old = index
        index = current
        initialized = true
        if paths != current.paths { paths = current.paths }
        let roots = current.manifests.keys.sorted()
        if entries != roots { entries = roots }
        if messages != current.warnings { messages = current.warnings }
        for i in tabs.indices {
            let path = tabs[i].path
            guard old.stamps[path] != current.stamps[path] || tabs[i].conflicted else { continue }
            do {
                let text = try ProjectDisk.read(root, path)
                if text.utf8.elementsEqual(tabs[i].text.utf8) {
                    if tabs[i].dirty { tabs[i].baseline = text; tabs[i].conflicted = false }
                } else if text.utf8.elementsEqual(tabs[i].baseline.utf8) {
                    if tabs[i].conflicted { tabs[i].conflicted = false }
                } else if tabs[i].dirty {
                    tabs[i].conflicted = true
                } else {
                    tabs[i] = .init(path: path, text: text, baseline: text, session: YAMLEditorSession())
                    notice = studioText("已重新载入") + " " + path
                }
            } catch {
                tabs[i].conflicted = true
            }
        }
        if changes { revision &+= 1 }
    }

    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex + 1 < history.count }

    func navigate(_ delta: Int) {
        let index = historyIndex + delta
        guard history.indices.contains(index) else { return }
        let path = history[index]
        open(path, recording: false)
        if selected == path { historyIndex = index }
    }

    func preview(_ path: String) {
        let previous = previewPath
        let wasOpen = tabs.contains { $0.path == path }
        open(path)
        guard selected == path, !wasOpen else { return }
        if let previous, tabs.contains(where: { $0.path == previous && !$0.dirty }) {
            discardTab(previous)
        }
        previewPath = path
    }

    func pin(_ path: String) {
        if previewPath == path { previewPath = nil }
    }

    func tabLabel(_ path: String) -> String {
        let components = path.split(separator: "/")
        for length in 1...max(1, components.count) {
            let suffix = components.suffix(length).joined(separator: "/")
            if !tabs.contains(where: { $0.path != path && ($0.path == suffix || $0.path.hasSuffix("/" + suffix)) }) {
                return suffix
            }
        }
        return path
    }

    func open(_ path: String) { open(path, recording: true) }

    private func open(_ path: String, recording: Bool) {
        do {
            guard ProjectDisk.editable(path) else { throw CocoaError(.fileReadUnsupportedScheme) }
            if !tabs.contains(where: { $0.path == path }) {
                let text = try ProjectDisk.read(root, path)
                tabs.append(.init(path: path, text: text, baseline: text, session: YAMLEditorSession()))
            }
            if recording, historyIndex < 0 || history[historyIndex] != path {
                history = Array(history.prefix(historyIndex + 1).suffix(99)) + [path]
                historyIndex = history.count - 1
            }
            if selected != path { selected = path }
            var parent = ProjectDisk.parent(path)
            while parent != "." { expanded.insert(parent); parent = ProjectDisk.parent(parent) }
        } catch { failure = error.localizedDescription }
    }

    func update(_ path: String, text: String) {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        pin(path)
        tabs[i].text = text
        draftRevision &+= 1
        edits[path] = draftRevision
    }

    @discardableResult
    func save(_ path: String) -> Bool {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return false }
        if tabs[i].conflicted { resolve(path); return false }
        if !tabs[i].dirty { return true }
        do {
            try ProjectDisk.save(tabs[i], in: root)
            tabs[i].baseline = tabs[i].text
            revision &+= 1
            scan()
            return true
        } catch {
            let current = try? ProjectDisk.read(root, path)
            if current?.utf8.elementsEqual(tabs[i].baseline.utf8) != true {
                tabs[i].conflicted = true
                resolve(path)
            } else {
                failure = path + " · " + error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    func saveAll() -> Bool { dirtyPaths.allSatisfy { save($0) } }

    func close(_ path: String) {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        if tabs[i].dirty { dialog = .close(path); return }
        discardTab(path)
    }

    func discardTab(_ path: String) {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        pin(path)
        if tabs[i].dirty {
            draftRevision &+= 1
            edits[path] = draftRevision
        }
        tabs.remove(at: i)
        if selected == path {
            if tabs.isEmpty { selected = nil }
            else { open(tabs[min(i, tabs.count - 1)].path) }
        }
    }

    func revert(_ path: String) { dialog = .revert(path) }
    func resolve(_ path: String) { dialog = .conflict(path) }
    func search() { dialog = .search }
    func create(in parent: String = ".", directory: Bool = false) { dialog = .create(parent, directory) }
    func reveal(_ path: String = ".") {
        if path == "." { NSWorkspace.shared.open(root) }
        else { NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(path)]) }
    }

    func reload(_ path: String) {
        do {
            let text = try ProjectDisk.read(root, path)
            guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
            tabs[i] = .init(path: path, text: text, baseline: text, session: YAMLEditorSession())
            revision &+= 1
        } catch { failure = error.localizedDescription }
    }

    func create(path: String, directory: Bool) throws {
        guard directory || ProjectDisk.editable(path) else { throw CocoaError(.fileWriteInvalidFileName) }
        try ProjectDisk.create(root, path: path, directory: directory)
        expanded.insert(ProjectDisk.parent(path))
        if !directory { open(path) }
        revision &+= 1
        scan()
    }

    func change(_ node: ProjectFileNode, name: String?) throws {
        let affected = tabs.filter { $0.path == node.path || $0.path.hasPrefix(node.path + "/") }
        guard !affected.contains(where: \.dirty) else { throw ProjectFileError.dirty }
        if let name {
            let newPath = ProjectDisk.child(name, in: node.parent)
            guard !tabs.contains(where: { $0.path == newPath || $0.path.hasPrefix(newPath + "/") }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            try ProjectDisk.change(node, in: root, to: name)
            history = history.map { path in
                path == node.path || path.hasPrefix(node.path + "/") ? newPath + path.dropFirst(node.path.count) : path
            }
            for i in tabs.indices where affected.contains(where: { $0.path == tabs[i].path }) {
                let path = newPath + tabs[i].path.dropFirst(node.path.count)
                if previewPath == tabs[i].path { previewPath = path }
                if selected == tabs[i].path { selected = path }
                tabs[i].path = path
            }
            expanded = Set(expanded.map { path in
                path == node.path || path.hasPrefix(node.path + "/") ? newPath + path.dropFirst(node.path.count) : path
            })
        } else {
            try ProjectDisk.change(node, in: root, to: nil)
            for tab in affected { discardTab(tab.path) }
        }
        revision &+= 1
        scan()
    }
}
