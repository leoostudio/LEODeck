import Foundation

/// An immutable, project-local snapshot. Only non-sensitive resource identity
/// and navigation data reaches the editor's synchronous completion path.
struct ProjectAnalysis: Sendable {
    var issues = [ProjectIssue]()
    var symbols = [String: [ProjectSymbol]]()
    var coverage = [String: String]()
    struct Object: Sendable {
        let kind: ProjectSchema
        let name: String
        let namespace: String
        let path: String
    }

    fileprivate(set) var objects = [Object]()
    private var entries = [String]()
    private var components = [String]()
    private var files = [String]()
    private var parents = [String: Set<String>]()
    private var dependencies = [String: Set<String>]()
    private var external = [String: [ProjectReference]]()

    /// Restrict the suggestion to the selected build graph, including nested bases.
    /// No filesystem lookup outside the current project occurs until confirmation.
    func suggestedRoot(for root: URL, entry: String) -> ProjectRootSuggestion? {
        guard !external.isEmpty else { return nil }
        var seen = Set<String>(), pending = [entry]
        var best: ProjectRootSuggestion?
        while let directory = pending.popLast() {
            guard seen.insert(directory).inserted else { continue }
            for ref in external[directory] ?? [] {
                if let suggestion = ProjectRootSuggestion(root: root, reference: ref),
                   suggestion.proposed.pathComponents.count < (best?.proposed.pathComponents.count ?? Int.max) {
                    best = suggestion
                }
            }
            pending += (dependencies[directory] ?? []).sorted()
        }
        return best
    }

    private func ancestors(of entry: String) -> Set<String> {
        var blocked = Set<String>()
        var pending = [entry]
        while let next = pending.popLast() {
            if blocked.insert(next).inserted, let more = parents[next] { pending += more }
        }
        return blocked
    }

    fileprivate mutating func link(paths: [String], roots: [String], componentRoots: Set<String>, references: [ProjectReference]) {
        components = componentRoots.sorted()
        entries = roots.filter { !componentRoots.contains($0) }.sorted()
        files = paths.filter { !ProjectDisk.filenames.contains(($0 as NSString).lastPathComponent) }.sorted()
        let known = Set(paths)
        let directories = Set(entries)
        func validDirectory(_ target: String, _ role: ProjectReference.Role) -> Bool {
            (role == .component && componentRoots.contains(target)) || (role == .resource && directories.contains(target))
        }
        for ref in references {
            if let target = ref.target, validDirectory(target, ref.role) {
                parents[target, default: []].insert(ref.directory)
                dependencies[ref.directory, default: []].insert(target)
            }
        }
        var blocked = [String: Set<String>]()
        for ref in references {
            var message: String?
            if ref.remote {
                message = studioText("仅检查本地路径，未读取远程引用。")
            } else if let target = ref.target {
                if validDirectory(target, ref.role) {
                    if blocked[ref.directory] == nil { blocked[ref.directory] = ancestors(of: ref.directory) }
                    if blocked[ref.directory]?.contains(target) == true { message = studioText("Kustomize 目录之间存在循环引用。") }
                } else if ref.role == .component && (directories.contains(target) || known.contains(target)) {
                    message = studioText("components 需要引用包含 kind: Component 的目录。")
                } else if ref.role == .resource && componentRoots.contains(target) {
                    message = studioText("请在 components 中引用此组件目录。")
                } else if target == ref.path || ProjectDisk.filenames.contains((target as NSString).lastPathComponent) {
                    message = studioText("请引用其他 Kustomize 目录或资源文件。")
                } else if !known.contains(target) {
                    message = studioText("在项目中找不到此路径。")
                } else if !ProjectReference.allowsFile(target, in: ref.directory) {
                    message = ProjectReference.fileRestriction
                }
            } else if ProjectReference.escapesProject(ref.value, in: ref.directory) {
                message = ProjectReference.outsideProject
                if ref.role != .patch && ProjectDisk.filenames.contains((ref.path as NSString).lastPathComponent) {
                    external[ref.directory, default: []].append(ref)
                }
            } else { message = studioText("路径超出项目目录或格式无效。") }
            if let message {
                issues.append(ProjectIssue(path: ref.path, position: ref.position, range: ref.range, message: message,
                                           severity: ref.remote ? .info : .error))
            }
        }
        issues.sort { $0.path == $1.path ? $0.range.location < $1.range.location : $0.path < $1.path }
    }

    func pathsForCompletion(from path: String, role: ProjectReference.Role, excluding used: Set<String>,
                            prefix: String) -> [String] {
        let directory = ProjectDisk.parent(path)
        let existing = Set(used.compactMap { ProjectReference.resolve($0, in: directory) })
        let excluded = role == .patch ? existing : existing.union(ancestors(of: directory))
        let base = directory == "." ? [] : directory.split(separator: "/")
        let targets: [String]
        switch role {
        case .resource: targets = entries
        case .component: targets = components
        case .patch: targets = []
        }
        // Keep an explicit ascent even when the shortest route shares a parent
        // with the target (e.g. ../../../apps/base from apps/overlays/prod).
        let ascent = prefix.split(separator: "/").prefix { $0 == ".." }.count
        guard ascent <= base.count else { return [] }
        var results = [String]()
        for (isFile, choices) in [(false, targets), (true, role == .component ? [] : files)] {
            for candidate in choices where candidate != path && !excluded.contains(candidate) {
                if isFile && !ProjectReference.allowsFile(candidate, in: directory) { continue }
                let parts = candidate == "." ? [] : candidate.split(separator: "/")
                var common = 0
                while common < min(parts.count, base.count - ascent), parts[common] == base[common] { common += 1 }
                let relative = (Array(repeating: "..", count: base.count - common) + parts.dropFirst(common)).joined(separator: "/")
                guard !relative.isEmpty, relative.lowercased().hasPrefix(prefix) else { continue }
                results.append(relative)
                if results.count == 64 { return results }
            }
        }
        return results
    }
}

struct ProjectReference: Sendable {
    enum Role: Sendable {
        case resource, component, patch
        init?(_ path: String) {
            switch path {
            case "resources", "bases": self = .resource
            case "components": self = .component
            case "patches.path", "patchesStrategicMerge", "patchesJson6902.path": self = .patch
            default: return nil
            }
        }
    }

    let path: String
    let role: Role
    let value: String
    let position: YAMLPosition
    let range: NSRange
    var directory: String { ProjectDisk.parent(path) }
    var remote: Bool { value.contains("://") || value.hasPrefix("git@") || value.hasPrefix("github.com/") }
    var target: String? { Self.resolve(value, in: directory) }

    static var fileRestriction: String {
        studioText("Kustomize 只能直接读取当前入口目录及其子目录中的文件。共享资源请引用含 kustomization.yaml 的目录，补丁请放在当前入口目录内。")
    }
    static var outsideProject: String {
        studioText("相对路径超出已打开的项目。请打开同时包含入口和依赖的上级目录。")
    }
    static func allowsFile(_ path: String, in directory: String) -> Bool {
        directory == "." || path.hasPrefix(directory + "/")
    }

    // Only diagnose a project escape when a parent step actually crosses the root.
    // Invalid names and ignored directories need a different remedy.
    static func escapesProject(_ value: String, in directory: String) -> Bool {
        requiredParents(value, in: directory) > 0
    }

    static func requiredParents(_ value: String, in directory: String) -> Int {
        guard !value.hasPrefix("/") else { return 0 }
        var depth = directory == "." ? 0 : directory.split(separator: "/").count
        var required = 0
        for part in value.split(separator: "/") where part != "." {
            depth += part == ".." ? -1 : 1
            required = max(required, -depth)
        }
        return required
    }

    /// Normalize component by component, rejecting any escape even if later
    /// components happen to lead back to the project. Never resolve a URL.
    static func resolve(_ value: String, in directory: String) -> String? {
        guard !value.isEmpty, !value.hasPrefix("/") else { return nil }
        var parts = directory == "." ? [] : directory.split(separator: "/")
        for part in value.split(separator: "/") {
            switch part {
            case "..": guard parts.popLast() != nil else { return nil }
            case ".": continue
            default:
                guard ProjectDisk.validName(String(part)) else { return nil }
                parts.append(part)
            }
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
}

struct ProjectRootSuggestion: Equatable, Identifiable, Sendable {
    let original: URL
    let proposed: URL
    let prefix: String
    let source: String
    let line: Int
    let reference: String
    let dependency: String
    let component: Bool
    var id: String { original.path + "/" + source + "\n" + reference }

    init?(root: URL, reference ref: ProjectReference) {
        let count = ProjectReference.requiredParents(ref.value, in: ref.directory)
        guard count > 0, count < root.pathComponents.count - 1, !ref.remote, ref.role != .patch else { return nil }
        var parent = root
        for _ in 0..<count { parent.deleteLastPathComponent() }
        // Never offer a whole home folder, one of its ancestors, or a volume root.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard parent.pathComponents.count > 2, parent.path != home, !home.hasPrefix(parent.path + "/"),
              !(parent.path.hasPrefix("/Volumes/") && parent.pathComponents.count == 3) else { return nil }
        let parts = root.pathComponents.suffix(count)
        guard parts.allSatisfy(ProjectDisk.validName) else { return nil }
        let prefix = parts.joined(separator: "/")
        let owner = ref.directory == "." ? prefix : prefix + "/" + ref.directory
        guard let target = ProjectReference.resolve(ref.value, in: owner),
              !ProjectDisk.editable(target), target != prefix, !target.hasPrefix(prefix + "/") else { return nil }
        original = root
        proposed = parent
        self.prefix = prefix
        source = ref.path
        line = ref.position.line
        reference = ref.value
        dependency = target
        component = ref.role == .component
    }

    func rebased(_ path: String) -> String { path == "." ? prefix : prefix + "/" + path }
}

/// Cached parses live only as long as this project's window. A newer update
/// can supersede a suspended parser without publishing a partial result.
actor ProjectIndex {
    private struct File {
        let text: String
        let draft: Bool
        let result: ProjectDocumentAnalysis
    }
    private var files = [String: File]()
    private var redacted = Set<String>()
    private var lastRoot: URL?
    private var revision: Int?
    private var generation = 0

    func update(root: URL, paths: [String], entries: [String], drafts: [String: String], active: String?,
                revision: Int? = nil) async -> ProjectAnalysis {
        generation &+= 1
        let request = generation
        if root != lastRoot {
            files.removeAll()
            lastRoot = root
            self.revision = nil
        }
        let reuseDisk = revision != nil && revision == self.revision
        var next = [String: File]()
        var pending = [(String, String)]()
        var snapshot = ProjectAnalysis()
        let names = Set(paths).union(drafts.keys).filter { ProjectDisk.editable($0) }.sorted()
        let order = (active.map { names.contains($0) ? [$0] : [] } ?? []) + names.filter { $0 != active }
        var budget = 16 * 1024 * 1024
        for path in order {
            if Task.isCancelled { return .init() }
            let draft = drafts[path]
            if reuseDisk, draft == nil, let file = files[path], !file.draft, file.text.utf8.count <= budget {
                next[path] = file
                budget -= file.text.utf8.count
                continue
            }
            guard budget > 0, next.count + pending.count < 2048,
                  let text = draft ?? (try? ProjectDisk.read(root, path)),
                  text.utf8.count <= min(budget, 512 * 1024) else {
                snapshot.coverage[path] = studioText("未检查")
                continue
            }
            budget -= text.utf8.count
            if let old = files[path], old.text.utf8.elementsEqual(text.utf8) {
                next[path] = File(text: text, draft: draft != nil, result: old.result)
            } else { pending.append((path, text)) }
        }
        var index = 0
        while index < pending.count {
            let first = index
            var bytes = 0
            while index < pending.count && index - first < 48 && bytes < 512 * 1024 {
                bytes += pending[index].1.utf8.count
                index += 1
            }
            let batch = pending[first..<index]
            let parsed = await ProjectParse.batch(batch.map { $0.1 })
            guard request == generation, !Task.isCancelled else { return .init() }
            for (offset, file) in batch.enumerated() {
                let (path, text) = file
                guard let parse = parsed?[offset], !parse.skipped else {
                    snapshot.coverage[path] = studioText("未检查")
                    continue
                }
                let analysis = ProjectDocumentAnalysis(path: path, text: text, parse: parse)
                next[path] = File(text: text, draft: drafts[path] != nil, result: analysis)
            }
        }
        var references = [ProjectReference]()
        var sensitive = Set<String>()
        var componentRoots = Set<String>()
        let manifests = Dictionary(grouping: names.filter {
            ProjectDisk.filenames.contains(($0 as NSString).lastPathComponent)
        }, by: ProjectDisk.parent)
        for name in names {
            guard let result = next[name]?.result else { continue }
            if result.isComponent, manifests[ProjectDisk.parent(name)]?.count == 1 {
                componentRoots.insert(ProjectDisk.parent(name))
            }
            snapshot.coverage[name] = result.coverage
            snapshot.symbols[name] = result.symbols
            snapshot.issues += result.issues
            snapshot.objects += result.objects
            references += result.references
            sensitive.formUnion(result.redacted)
        }
        snapshot.link(paths: names, roots: entries, componentRoots: componentRoots, references: references)
        guard !Task.isCancelled else { return .init() }
        files = next
        redacted = sensitive
        self.revision = revision
        return snapshot
    }

    /// Search is opt-in. Never produce a match, even a hit count, for a
    /// Secret, secretGenerator input, or an unclassifiable document.
    func search(_ query: String) async -> [ProjectMatch] {
        guard !query.isEmpty else { return [] }
        var matches = [ProjectMatch]()
        for path in files.keys.sorted() where !redacted.contains(path) {
            guard let file = files[path] else { continue }
            for (index, line) in file.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                if Task.isCancelled { return [] }
                guard let range = line.range(of: query, options: [.caseInsensitive, .literal]) else { continue }
                let before = line[..<range.lowerBound]
                let excerpt = (before.count > 48 ? "…" : "") + String(before.suffix(48)) + line[range.lowerBound...].prefix(112)
                let position = YAMLPosition(line: index + 1, column: before.unicodeScalars.count + 1)
                matches.append(ProjectMatch(path: path, position: position, excerpt: String(excerpt)))
                if matches.count == 200 { return matches }
            }
        }
        return matches
    }
}

/// Use the same Psych syntax nodes as ProjectForm, but collect locations for
/// many files in one pass. Input stays in pipes; there is no object loading,
/// alias expansion, shell interpolation, temporary file or command history.
private struct ProjectParse: Decodable {
    struct Field: Decodable {
        let path: [String]
        let key: YAMLPosition
        let value: YAMLPosition
        let width: Int
        let style: Int
        let text: String?
        var name: String { path.last ?? "" }
        var normalized: String { path.filter { Int($0) == nil }.joined(separator: ".") }
    }

    struct Document: Decodable {
        let start: YAMLPosition
        let fields: [Field]
        let complex: Bool
    }

    struct Failure: Decodable {
        let position: YAMLPosition
        let previous: Int?
        let width: Int?
    }

    let documents: [Document]
    let failure: Failure?
    let sensitive: Bool
    let skipped: Bool

    static func batch(_ texts: [String]) async -> [Self]? {
        let command = Command(executable: "/usr/bin/ruby", arguments: ["--disable=gems", "-rpsych", "-rjson", "-e", script],
                              environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        guard let input = try? JSONEncoder().encode(texts),
              let result = try? await CommandRunner.runInMemory(command, input: input, timeout: 10, outputLimit: 8 * 1024 * 1024),
              !Task.isCancelled, result.succeeded, !result.truncated,
              let parsed = try? JSONDecoder().decode([Self].self, from: result.stdout), parsed.count == texts.count else { return nil }
        return parsed
    }

    private static let script = #"""
    def pos(node)
      {line: node.start_line + 1, column: node.start_column + 1}
    end

    def width(node)
      node.start_line == node.end_line ? node.end_column - node.start_column : 1
    end

    def collect(key, node, path)
      # Do not export unneeded scalars or the contents of opaque maps.
      return if path.length > 16 || path.any? { |part| part.bytesize > 256 }
      return if path.size > 1 && %w[data binaryData stringData annotations literals].any? { |name| path[0...-1].include?(name) }
      scalar = node.scalar?
      select = %w[kind apiVersion name namespace replicas revisionHistoryLimit containerPort port
                  imagePullPolicy protocol path resources bases components patchesStrategicMerge]
      public_value = select.include?(path.last) || select.include?(path[-2]) ||
                     path.include?('matchLabels') || path.include?('labels') ||
                     (path.first == 'secretGenerator' && (path & %w[files env envs]).any?)
      value = node.value if scalar && public_value && node.value.bytesize <= 1024 && node.style <= 3
      @size += 150 + path.sum(&:bytesize) + (value || '').bytesize
      throw :stop, {skipped: true} if @size > 1024 * 1024
      @fields << {path: path, key: pos(key), value: pos(node), width: width(node),
                  style: scalar ? node.style : 0, text: value}
    end

    def walk(node, path)
      throw :stop, {skipped: true} if path.size > 80
      @complex = true if node.anchor || node.tag
      case node
      when Psych::Nodes::Mapping
        seen = {}
        node.children.each_slice(2) do |key, value|
          unless key.scalar?
            @complex = true
            next
          end
          name = key.value
          @complex = true if key.anchor || key.tag || name == '<<'
          if seen.key?(name)
            throw :stop, {failure: {position: pos(key), previous: seen[name], width: width(key)}}
          end
          seen[name] = key.start_line + 1
          @sensitive = true if name == 'secretGenerator' || name == 'stringData' ||
                                (name == 'kind' && value.scalar? && value.value.end_with?('Secret', 'SecretList'))
          at = path + [name]
          collect(key, value, at)
          walk(value, at)
        end
      when Psych::Nodes::Sequence
        node.children.each_with_index do |child, i|
          at = path + [i.to_s]
          collect(child, child, at) if child.scalar?
          walk(child, at)
        end
      end
    end

    def analyze(source)
      documents = []
      @size = 0
      @sensitive = false
      Psych.parse_stream(source) do |doc|
        next unless doc.root
        @fields = []
        @complex = false
        walk(doc.root, [])
        @sensitive ||= @complex
        documents << {start: pos(doc.root), fields: @fields, complex: @complex}
        throw :stop, {skipped: true} if documents.size > 512
      end
      {documents: documents, sensitive: @sensitive || source.include?('kind: Secret')}
    rescue Psych::SyntaxError => e
      {failure: {position: {line: e.line, column: e.column}}}
    rescue StandardError
      {skipped: true}
    end

    output = JSON.parse(STDIN.read).map do |source|
      result = catch(:stop) { analyze(source) }
      {documents: [], skipped: false, sensitive: true}.merge(result)
    end
    STDOUT.write(JSON.generate(output))
    """#
}

private struct ProjectDocumentAnalysis {
    private typealias Field = ProjectParse.Field
    var coverage = studioText("仅语法检查")
    var symbols = [ProjectSymbol]()
    var issues = [ProjectIssue]()
    var references = [ProjectReference]()
    var objects = [ProjectAnalysis.Object]()
    var redacted = Set<String>()
    var isComponent = false

    init(path: String, text: String, parse: ProjectParse) {
        let source = text as NSString
        let lines = YAMLSourceLines(source)
        if parse.sensitive { redacted.insert(path) }

        func range(_ position: YAMLPosition, _ width: Int = 1) -> NSRange {
            guard let start = lines.range(at: position, in: source) else { return NSRange(location: source.length, length: 0) }
            guard width > 1, let end = lines.range(at: YAMLPosition(line: position.line, column: position.column + width),
                                                   in: source) else { return start }
            return NSRange(location: start.location, length: end.location - start.location)
        }

        if let failure = parse.failure {
            let message = failure.previous.map { studioText("键重复定义，首次出现在第 \($0) 行。") } ?? studioText("YAML 语法错误。请检查缩进和分隔符。")
            let pos = failure.position.line > lines.starts.count
                ? YAMLPosition(line: lines.starts.count, column: 1) : failure.position
            issues = [ProjectIssue(path: path, position: pos, range: range(pos, failure.width ?? 1), message: message)]
            return
        }
        var labels = Set<String>()
        for (index, document) in parse.documents.enumerated() {
            let fields = Dictionary(document.fields.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            let kind = fields[["kind"]]?.text ?? ""
            let api = fields[["apiVersion"]]?.text ?? ""
            let name = fields[["metadata", "name"]]?.text ?? ""
            let namespace = fields[["metadata", "namespace"]]?.text ?? ""
            let schema = ProjectSchema.matching(kind: kind, api: api, path: path)
            isComponent = schema == .component && parse.documents.count == 1
            let type = schema?.rawValue ?? (kind.isEmpty ? "YAML" : kind)
            let identity = [type, namespace, name].filter { !$0.isEmpty }.joined(separator: "/")
            symbols.append(ProjectSymbol(title: "\(index + 1) · " + identity, position: document.start, depth: 0))
            guard let schema, !document.complex else {
                labels.insert(studioText("仅语法检查"))
                continue
            }
            labels.insert(schema.label)
            if [.configMap, .secret].contains(schema), !name.isEmpty, name.utf8.count <= 253,
               name.range(of: #"^[a-z0-9][a-z0-9.-]*\z"#, options: .regularExpression) != nil {
                objects.append(.init(kind: schema, name: name, namespace: namespace, path: path))
            }
            for item in document.fields {
                let key = item.name
                let normalized = item.normalized
                if let symbol = Self.symbol(for: item, in: schema) { symbols.append(symbol) }
                if schema.isKustomize {
                    if let role = ProjectReference.Role(normalized), let value = item.text, !value.isEmpty, item.style > 0 {
                        references.append(.init(path: path, role: role, value: value, position: item.value,
                                                range: range(item.value, item.width)))
                    }
                    if ["secretGenerator.files", "secretGenerator.envs", "secretGenerator.env"].contains(normalized),
                       let value = item.text, let target = value.split(separator: "=", maxSplits: 1).last,
                       let hidden = ProjectReference.resolve(String(target), in: ProjectDisk.parent(path)) {
                        redacted.insert(hidden)
                    }
                }
                if issues.count >= 128 || item.path.contains(where: { $0.contains(".") }) && !item.path.contains("matchLabels") {
                    continue
                }
                func report(_ message: String, severity: ProjectIssue.Severity = .error) {
                    issues.append(ProjectIssue(path: path, position: item.value, range: range(item.value, item.width),
                                               message: message, severity: severity))
                }
                if let bounds = schema.numericRange(at: normalized) {
                    if item.style != 1 || item.text.flatMap(Int.init).map(bounds.contains) != true {
                        report(studioText("\(key) 应为 \(bounds.lowerBound) 至 \(bounds.upperBound) 之间的整数。"))
                    }
                } else if let value = item.text, ["imagePullPolicy", "protocol"].contains(key) {
                    let allowed = schema.values(at: normalized)
                    if !allowed.isEmpty && !allowed.contains(value) {
                        report(studioText("\(key) 可选值为 \(allowed.joined(separator: ", "))。"))
                    }
                } else if schema == .deployment, item.path.count == 4,
                          item.path.prefix(3) == ["spec", "selector", "matchLabels"],
                          let value = item.text, let actual = fields[["spec", "template", "metadata", "labels", key]]?.text,
                          value != actual {
                    report(studioText("选择器与当前 Pod 模板中的同名标签不匹配。"), severity: .warning)
                }
                guard key.utf8.count >= 4 && key.utf8.count <= 64, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { continue }
                let parent = item.path.dropLast().filter { Int($0) == nil }.joined(separator: ".")
                let keys = schema.keys(at: parent)
                guard !keys.isEmpty, !keys.contains(key) else { continue }
                let near = keys.filter { Self.oneTypo(key, $0) }
                guard near.count == 1, let correct = near.first else { continue }
                let location = range(item.key, key.utf16.count)
                guard source.substring(with: location) == key else { continue }
                let sibling = Array(item.path.dropLast()) + [correct]
                let edit = fields[sibling] == nil ? YAMLTextEdit(range: location, replacement: correct) : nil
                issues.append(ProjectIssue(path: path, position: item.key, range: location,
                                           message: studioText("可能的字段拼写错误：\(key) → \(correct)"), severity: .warning, fix: edit))
            }
        }
        if labels.count == 1, let label = labels.first { coverage = label }
        else if labels.count > 1 { coverage = studioText("部分本地规则 v1") }
    }

    /// Only a single insertion, deletion or substitution in a known field
    /// name can qualify. Ambiguity and sibling collisions disable auto-fix.
    private static func oneTypo(_ key: String, _ candidate: String) -> Bool {
        guard abs(key.utf8.count - candidate.utf8.count) <= 1 else { return false }
        let a = key.utf8, b = candidate.utf8
        let common = zip(a, b).prefix { $0 == $1 }.count
        return a.dropFirst(common + (a.count >= b.count ? 1 : 0))
            .elementsEqual(b.dropFirst(common + (b.count >= a.count ? 1 : 0)))
    }

    private static func symbol(for field: Field, in schema: ProjectSchema) -> ProjectSymbol? {
        let key = field.name
        var title = key
        var depth = 1
        if schema.isKustomize {
            if let _ = ProjectReference.Role(field.normalized), let value = field.text {
                title = value
                depth = 2
            } else if !["resources", "bases", "patches", "patchesStrategicMerge", "patchesJson6902", "components", "images"].contains(key) {
                return nil
            }
        } else {
            let path = field.normalized
            switch path {
            case "metadata", "spec", "data", "spec.selector", "spec.replicas", "spec.template", "spec.ports":
                depth = path.contains(".") ? 2 : 1
            case let value where value.hasSuffix(".containers.name") || value.hasSuffix(".initContainers.name"):
                title = (value.hasSuffix(".initContainers.name") ? "initContainer" : "container") + " · " + (field.text ?? "")
                depth = schema == .deployment ? 3 : 2
            case let value where value.hasSuffix(".ports.port") || value.hasSuffix(".ports.containerPort"):
                title = key + " · " + (field.text ?? "")
                depth = schema == .deployment ? 4 : 3
            case let value where value.hasSuffix("Probe") || value.hasSuffix(".image"):
                depth = schema == .deployment ? 4 : 3
            default: return nil
            }
        }
        return ProjectSymbol(title: title, position: field.key, depth: depth, path: field.path)
    }
}
