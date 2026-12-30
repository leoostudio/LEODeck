import Foundation

struct ProjectRenderDetail: Equatable, Sendable {
    let label: String
    let value: String
}

struct ProjectRenderedResource: Identifiable, Sendable {
    let id: Int
    let kind, apiVersion, name, namespace: String
    let details: [ProjectRenderDetail]
    let containsSecrets: Bool
    let yaml: String
    /// Only for explicit export. Never pass this to the inspector, logs or preferences.
    let rawYAML: String
    /// Stable, non-localized lookup for verifying saved inputs against the actual render.
    let replicas: String
    let imagesByContainer: [String: String]
}

struct ProjectRenderResult: Sendable {
    let resources: [ProjectRenderedResource]
    let yaml: String
    let rawYAML: String
    let containsSecrets: Bool
    let warnings: [String]
    let version: String
    let elapsed: TimeInterval
}

struct ProjectRenderFailure: LocalizedError, Sendable {
    let message: String
    let file: URL?
    let line: Int?
    let column: Int?
    var errorDescription: String? { message }

    init(_ message: String, file: URL? = nil, line: Int? = nil, column: Int? = nil) {
        self.message = message
        self.file = file
        self.line = line
        self.column = column
    }
}

/// Local, credential-free rendering. This never constructs a KubernetesConnection.
enum ProjectRenderer {
    private static var isolationError: ProjectRenderFailure {
        .init(studioText("无法启用本地渲染隔离。"))
    }
    private static var sizeError: ProjectRenderFailure {
        .init(studioText("YAML 超过 16 MB。请分批导入或导出。"))
    }
    private static var invalidYAML: String {
        studioText("YAML 语法错误。请检查缩进和分隔符。")
    }

    static func preview(_ source: String) async throws -> ProjectRenderResult {
        try await parse(source, version: "YAML", warnings: [], started: ProcessInfo.processInfo.systemUptime)
    }

    static func render(root: URL, entry: URL, kubectl: String) async throws -> ProjectRenderResult {
        try Task.checkCancellation()
        let started = ProcessInfo.processInfo.systemUptime
        let project = ProjectDisk.canonical(root)
        let directory = ProjectDisk.canonical(entry)
        guard root.isFileURL, entry.isFileURL, project.path != "/",
              directory.path == project.path || directory.path.hasPrefix(project.path + "/"),
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ProjectRenderFailure(studioText("请选择项目内的渲染入口。"))
        }
        let tool = ProjectDisk.canonical(URL(fileURLWithPath: kubectl))
        guard kubectl.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: tool.path),
              (try? tool.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ProjectRenderFailure(studioText("找不到 kubectl。可以在设置里指定路径。"))
        }
        let response = try await run(["kustomize", directory.path], tool: tool, root: project)
        guard response.succeeded, response.exitedNormally else {
            throw diagnostic(response.stderr, project: project, directory: directory)
        }
        guard let source = String(data: response.stdout, encoding: .utf8) else {
            throw ProjectRenderFailure(invalidYAML)
        }
        let warnings = response.errorText.localizedCaseInsensitiveContains("deprecated")
            ? [studioText("Kustomize 报告了已弃用的配置项。")] : []
        let info = try? await run(["version", "--client", "-o", "json"], tool: tool, root: project)
        try Task.checkCancellation()
        var version = "Kustomize"
        if let info, info.succeeded, let object = try? JSONSerialization.jsonObject(with: info.stdout) as? [String: Any],
           let number = object["kustomizeVersion"] as? String,
           number.range(of: #"^v?[0-9.]{1,32}\z"#, options: .regularExpression) != nil {
            version += " " + number
        }
        return try await parse(source, version: version, warnings: warnings, started: started)
    }

    // LoadRestrictionsRootOnly limits individual file references, not remote URLs or bases.
    // Pass canonical paths as SBPL parameters, and fail closed if sandbox-exec cannot run.
    private static let profile = """
    (version 3)
    (deny default)
    (import "dyld-support.sb")
    (allow syscall*)
    (allow mach-bootstrap)
    (allow sysctl-read)
    (allow process-info* (target self))
    (allow system-fcntl (fcntl-command F_GETFD F_GETFL F_SETFL F_SETFD))
    (allow process-exec (literal (param "KUBE")))
    (allow file-read* file-map-executable file-test-existence
        (literal (param "KUBE")) (literal "/usr/lib/dyld"))
    (allow file-read* file-test-existence (literal "/dev/null") (subpath (param "ROOT")))
    (allow file-read-metadata file-test-existence (path-ancestors (param "ROOT")))
    (deny file-write*)
    (deny network*)
    (deny process-fork)
    """

    private static func run(_ args: [String], tool: URL, root: URL) async throws -> CommandResult {
        let sandbox = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: sandbox) else { throw isolationError }
        let command = Command(executable: sandbox, arguments: [
            "-p", profile, "-D", "KUBE=" + tool.path, "-D", "ROOT=" + root.path, tool.path
        ] + args, environment: ["KUBECTL_KUBERC": "false", "KUBECONFIG": "/dev/null", "HOME": "/var/empty",
                               "PATH": "/var/empty", "TMPDIR": "/var/empty", "LANG": "en_US.UTF-8"],
                              workingDirectory: URL(fileURLWithPath: "/", isDirectory: true))
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, timeout: 20, outputLimit: ConfigurationYAMLFile.maximumBytes)
        } catch is CancellationError { throw CancellationError() }
        catch { throw isolationError }
        try Task.checkCancellation()
        if result.timedOut { throw ProjectRenderFailure(studioText("命令执行超时。")) }
        if result.truncated { throw sizeError }
        if result.stderr.starts(with: Data("sandbox-exec:".utf8)) || !result.exitedNormally { throw isolationError }
        return result
    }

    /// Kustomize can echo literal secrets, inline patches and credentials in diagnostics.
    /// Use only known error categories, line numbers and validated project file locations.
    private static func diagnostic(_ data: Data, project: URL, directory: URL) -> ProjectRenderFailure {
        let text = String(decoding: data.prefix(32_768), as: UTF8.self)
        func last(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        func local(_ url: URL, directory: Bool = false) -> URL? {
            let path = ProjectDisk.canonical(url)
            guard path.path.hasPrefix(project.path + "/") || path.path == project.path,
                  let values = try? path.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]),
                  directory ? values.isDirectory == true : values.isRegularFile == true else { return nil }
            return path
        }
        var base = directory
        if let recursive = last(#"recursed accumulation of path '([^'\n]+)'"#), recursive.hasPrefix("/"),
           let nested = local(URL(fileURLWithPath: recursive), directory: true) { base = nested }
        let config = ProjectDisk.filenames.compactMap {
            local(base.appendingPathComponent($0))
        }.first
        let line = last(#"yaml: line ([0-9]{1,7})"#).flatMap(Int.init)
        if let relative = last(#"in File: ([^\r\n]+)"#),
           let source = local(base.appendingPathComponent(relative)) {
            return .init(invalidYAML, file: source, line: line)
        }
        let ref = last(#"patch file from path\(([^)\n]+)\)"#) ?? last(#"accumulating resources from '([^'\n]+)'"#)
        func referenceLine() -> Int? {
            guard let ref, !ref.isEmpty, let config,
                  let source = try? ProjectDisk.read(project, String(config.path.dropFirst(project.path.count + 1))) else { return nil }
            let matches = source.components(separatedBy: "\n").enumerated().filter { $0.element.contains(ref) }
            return matches.count == 1 ? matches[0].offset + 1 : nil
        }
        if let ref, ref.split(separator: "/").contains(".."), !ref.hasPrefix("/"), !ref.contains(":") {
            let owner = base.path == project.path ? "." : String(base.path.dropFirst(project.path.count + 1))
            if let target = ProjectReference.resolve(ref, in: owner) {
                if text.contains("security; file"), !ProjectReference.allowsFile(target, in: owner) {
                    return .init(ProjectReference.fileRestriction, file: config, line: referenceLine())
                }
            } else if ProjectReference.escapesProject(ref, in: owner) {
                return .init(ProjectReference.outsideProject, file: config, line: referenceLine())
            }
        }
        if ["operation not permitted", "permission denied", "security;", "outside", "enable-helm", "plugins",
            "http://", "https://", "git::", "git@"].contains(where: text.lowercased().contains) {
            return .init(studioText("本地渲染仅允许项目内的文件，不能使用远程依赖、外部插件或 Helm。"), file: config)
        }
        if text.contains("no such file or directory") {
            return .init(studioText("找不到引用的文件，请检查相对路径。"), file: config, line: referenceLine())
        }
        if text.contains("invalid Kustomization: yaml:") {
            return .init(invalidYAML, file: config, line: line)
        }
        return .init(studioText("Kustomize 渲染失败，请检查入口配置和补丁。"), file: config)
    }

    private struct Document: Decodable {
        var kind, apiVersion, name, namespace, raw: String
        var hidden: Bool
        var replicas, images, ports, portMap, serviceType, keys: String
        var imagesByContainer: [String: String]

        func resource(_ id: Int) -> ProjectRenderedResource {
            var details: [ProjectRenderDetail] = []
            func add(_ label: String, _ value: String) {
                guard !hidden, !value.isEmpty else { return }
                details.append(.init(label: label, value: value))
            }
            add(studioText("副本数"), replicas)
            add(studioText("容器镜像"), images)
            add(studioText("容器端口"), ports)
            add(studioText("类型"), serviceType)
            add(studioText("端口映射"), portMap)
            add(studioText("数据键"), keys)
            // Hide the entire document including annotations, comments and nested List items.
            let masked = "---\n# " + studioText("Secret YAML 已隐藏") + "\n"
            return .init(id: id, kind: kind.isEmpty ? "YAML" : kind, apiVersion: apiVersion,
                         name: name.isEmpty ? "#\(id + 1)" : name, namespace: namespace, details: details,
                         containsSecrets: hidden, yaml: hidden ? masked : raw, rawYAML: raw,
                         replicas: hidden ? "" : replicas, imagesByContainer: hidden ? [:] : imagesByContainer)
        }
    }

    private static func parse(_ source: String, version: String, warnings: [String], started: TimeInterval) async throws -> ProjectRenderResult {
        try Task.checkCancellation()
        guard source.utf8.count <= ConfigurationYAMLFile.maximumBytes else { throw sizeError }
        let command = Command(executable: "/usr/bin/ruby", arguments: ["--disable=gems", "-rpsych", "-rjson", "-e", parser],
                              environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
                              workingDirectory: URL(fileURLWithPath: "/", isDirectory: true))
        let response: CommandResult
        do {
            response = try await CommandRunner.runInMemory(command, input: Data(source.utf8), timeout: 10,
                                                            outputLimit: ConfigurationYAMLFile.maximumBytes * 2)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ProjectRenderFailure(studioText("无法启动本地 YAML 解析器。")) }
        try Task.checkCancellation()
        guard !response.truncated else { throw sizeError }
        if response.timedOut { throw ProjectRenderFailure(studioText("命令执行超时。")) }
        guard response.succeeded, response.exitedNormally,
              let documents = try? JSONDecoder().decode([Document].self, from: response.stdout) else {
            struct Issue: Decodable { let line, column: Int; let reason: String }
            let issue = try? JSONDecoder().decode(Issue.self, from: response.stderr)
            let message: String
            switch issue?.reason {
            case "duplicate": message = studioText("键重复定义。")
            case "unsupported": message = studioText("此编辑器不支持该 YAML 节点、锚点、别名或标签。")
            default: message = invalidYAML
            }
            throw ProjectRenderFailure(message, line: issue?.line, column: issue?.column)
        }
        guard !documents.isEmpty else { throw ProjectRenderFailure(studioText("没有可预览的 YAML 文档。")) }
        let resources = documents.enumerated().map { $1.resource($0) }
        let containsSecrets = resources.contains(where: \.containsSecrets)
        return .init(resources: resources, yaml: containsSecrets ? resources.map(\.yaml).joined() : source,
                     rawYAML: source, containsSecrets: containsSecrets, warnings: warnings,
                     version: version, elapsed: ProcessInfo.processInfo.systemUptime - started)
    }

    // Plain YAML can have sequence roots (JSON patches), arbitrary scalars and comments.
    // Read only Psych syntax nodes. Do not instantiate tagged objects, expand aliases, coerce
    // scalar values, or serialize an object back over the source bytes used for export.
    private static let parser = #"""
    def reject(node, reason = 'unsupported')
      STDERR.write(JSON.generate(reason: reason, line: node.start_line+1, column: node.start_column+1))
      exit 1
    end
    def visit(node, depth = 0)
      reject(node) if depth > 80
      case node
      when Psych::Nodes::Scalar
        node.value
      when Psych::Nodes::Sequence
        node.children.map { |child| visit(child, depth+1) }
      when Psych::Nodes::Mapping
        map = {}
        node.children.each_slice(2) do |key, child|
          reject(key) unless key.is_a?(Psych::Nodes::Scalar) && key.value != '<<'
          reject(key, 'duplicate') if map.key?(key.value)
          map[key.value] = visit(child, depth+1)
        end
        @hidden = true if %w[secret secretlist].include?(str(map['kind']).strip.downcase) ||
                          map.key?('secretGenerator') || map.key?('stringData') ||
                          (map['kind'] == 'Config' && map.key?('users'))
        map
      else
        reject(node)
      end
    end
    def str(x)
      x.is_a?(String) ? x : ''
    end
    def map(x)
      x.is_a?(Hash) ? x : {}
    end
    def rows(x)
      x.is_a?(Array) ? x.select { |v| v.is_a?(Hash) } : []
    end
    begin
      source = STDIN.read
      lines = source.scan(/[^\r\n\u0085\u2028\u2029]*(?:\r\n|[\r\n\u0085\u2028\u2029]|\z)/)
      docs = Psych.parse_stream(source).children
      result = []
      docs.each_with_index do |doc, index|
        root = doc.root
        next if root.nil? || (root.is_a?(Psych::Nodes::Scalar) && root.plain && root.value.empty?)
        @hidden = false
        obj = map(visit(root))
        meta = map(obj['metadata'])
        kind = str(obj['kind'])
        spec = map(obj['spec'])
        pod = kind == 'Pod' ? spec : map(map(spec['template'])['spec'])
        containers = rows(pod['containers'])
        names = containers.map { |c| str(c['name']) }
        named_images = {}
        if !@hidden && names.uniq.size == names.size && !names.include?('')
          containers.each { |c| named_images[c['name']] = str(c['image']) unless str(c['image']).empty? }
        end
        ports = containers.flat_map { |c| rows(c['ports']).map { |p| str(p['containerPort']) } }
        service = kind == 'Service'
        port_map = service ? rows(spec['ports']).map { |p| [str(p['port']),str(p['targetPort'])].reject(&:empty?).join(' → ') } : []
        keys = kind == 'ConfigMap' ? map(obj['data']).keys + map(obj['binaryData']).keys : []
        first = index == 0 ? 0 : doc.start_line
        last = docs[index+1]&.start_line || lines.length
        result << {kind: kind, apiVersion: str(obj['apiVersion']), name: str(meta['name']),
                   namespace: str(meta['namespace']), raw: lines[first...last].join, hidden: @hidden,
                   replicas: str(spec['replicas']), imagesByContainer: named_images,
                   images: containers.map { |c| str(c['image']) }.reject(&:empty?).join(', '),
                   ports: ports.reject(&:empty?).join(', '), serviceType: service ? str(spec['type']) : '',
                   portMap: port_map.join(', '), keys: keys.join(', ')}
      end
      STDOUT.write(JSON.generate(result))
    rescue Psych::SyntaxError => error
      STDERR.write(JSON.generate(reason: 'syntax', line: error.line, column: error.column))
      exit 1
    rescue StandardError
      exit 1
    end
    """#
}

/// Narrow the unsaved-file warning only for projects whose full dependency graph
/// is understood. Unknown transforms and generators keep the conservative warning.
struct ProjectInputs {
    let paths: Set<String>
    let patches: [String]
    let provenance: ProjectProvenance
    static func read(root: URL, entry: String, manifests: [String: String]) async -> Self? {
        let simple: Set<String> = ["apiVersion","kind","metadata","namespace","images","replicas","namePrefix",
                                   "nameSuffix","labels","commonLabels","commonAnnotations","resources","patches"]
        var queue = [entry]
        var found = Set<String>()
        var links = Set<String>()
        var layers = [String: ProjectProvenance.Layer]()
        while let dir = queue.popLast() {
            guard !Task.isCancelled, found.count < 512, let manifest = manifests[dir] else { return nil }
            guard found.insert(manifest).inserted else { continue }
            guard let text = try? ProjectDisk.read(root, manifest),
                  let parsed = try? await ConfigurationYAMLParser.parseEditing(text, resource: true),
                  let config = try? JSONSerialization.jsonObject(with: parsed.data) as? [String: Any],
                  Set(config.keys).isSubset(of: simple) else { return nil }
            let refs = config["resources"] as? [String] ?? []
            let patches = config["patches"] as? [[String: Any]] ?? []
            let patchPaths = patches.compactMap { $0["path"] as? String }
            guard config["patches"] == nil || config["patches"] is [[String: Any]],
                  config["resources"] == nil || config["resources"] is [String] else { return nil }
            var paths = [String]()
            for ref in refs + patchPaths {
                guard !ref.isEmpty, !ref.hasPrefix("/"), !ref.contains(":"),
                      !ref.contains("\0") else { return nil }
                let url = ProjectDisk.canonical(root.appendingPathComponent(dir).appendingPathComponent(ref))
                guard url.path.hasPrefix(root.path + "/") else { return nil }
                let path = String(url.path.dropFirst(root.path.count + 1))
                if patchPaths.contains(ref) && path != manifest { links.insert(path) }
                if let config = manifests[path] {
                    paths.append(config)
                    queue.append(path)
                } else {
                    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    else { return nil }
                    found.insert(path)
                    paths.append(path)
                }
            }
            layers[manifest] = .init(config: parsed, resources: Array(paths.prefix(refs.count)),
                                     patches: Array(paths.dropFirst(refs.count)))
        }
        guard let manifest = manifests[entry], !Task.isCancelled else { return nil }
        let provenance = await ProjectProvenance.read(root: root, manifest: manifest, layers: layers)
        return Self(paths: found, patches: links.sorted(), provenance: provenance)
    }
}
