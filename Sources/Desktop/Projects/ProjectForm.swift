import Foundation

/// A project file is not necessarily an API object. Parse the YAML stream without
/// instantiating objects or resolving aliases. Keep the source as the authority:
/// an edit replaces one scalar token, never a re-serialized document.
struct ProjectForm: Sendable {
    struct Document: Identifiable, Sendable {
        let id: Int
        let kind: String
        let name: String
        let complex: Bool
        let partial: Bool
        var start: Int
        var fields: [Field]
    }

    struct Field: Identifiable, Sendable {
        enum Role: String, Decodable, Sendable {
            case replicas, containerName, image, containerPort, port, targetPort, data, namespace, newTag, patch
        }

        let id: Int
        let role: Role
        let key: String
        let group: Int
        var value: String
        var keyStart: Int
        var range: NSRange
        fileprivate let style: Int
        fileprivate var literal: Literal?

        var bounds: ClosedRange<Int>? {
            switch role {
            case .replicas: return 0...Int(Int32.max)
            case .port, .containerPort: return 1...65535
            case .targetPort where style == 1 && Int(value) != nil: return 1...65535
            default: return nil
            }
        }

        var multiline: Bool { literal != nil }

        fileprivate func encode(_ newValue: String) throws -> String {
            if let bounds {
                guard let number = Int(newValue), bounds.contains(number), String(number) == newValue else {
                    throw YAMLDiagnostic(message: studioText("请输入 \(bounds.lowerBound) 至 \(bounds.upperBound) 之间的整数。"))
                }
                return newValue
            }
            if let literal { return try literal.encode(newValue) }
            // Avoid plain tokens that YAML could interpret as booleans, dates,
            // numbers, nulls or control characters. Preserve existing quote styles.
            if style == 1, !newValue.hasSuffix(":"),
               newValue.range(of: #"^[A-Za-z_][A-Za-z0-9_./:@-]*\z"#, options: .regularExpression) != nil,
               !["true", "false", "null", "on", "off", "yes", "no", "y", "n"].contains(newValue.lowercased()) {
                return newValue
            }
            if style == 2 && !newValue.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.newlines).contains($0) }) {
                return "'" + newValue.replacingOccurrences(of: "'", with: "''") + "'"
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try encoder.encode(newValue), as: UTF8.self)
                .replacingOccurrences(of: "\u{85}", with: "\\u0085")
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        }
    }

    /// Keep literal-block indicators, comments, indentation and line separators
    /// intact. Folded or irregular blocks stay in the source editor.
    fileprivate struct Literal: Sendable {
        let header: String
        let newline: String
        let indentation: String
        let suffix: String

        init?(raw: String, value: inout String) {
            guard raw.first == "|", let first = raw.firstIndex(where: \.isNewline) else { return nil }
            header = String(raw[...first])
            newline = String(raw[first])
            let body = raw[raw.index(after: first)...]
            suffix = body.hasSuffix(newline) ? newline : ""
            let rows = body.dropLast(suffix.count).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard let line = rows.first(where: { !$0.isEmpty }) else { return nil }
            indentation = String(line.prefix(while: { $0 == " " }))
            guard !indentation.isEmpty else { return nil }
            value = rows.map { String($0.dropFirst(indentation.count)) }.joined(separator: "\n")
            guard let check = try? encode(value), check.utf8.elementsEqual(raw.utf8) else { return nil }
        }

        func encode(_ text: String) throws -> String {
            let rows = text.components(separatedBy: "\n")
            guard rows.first(where: { !$0.isEmpty })?.first != " ",
                  !text.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && CharacterSet.controlCharacters.union(.newlines).contains($0) }) else {
                throw YAMLDiagnostic(message: studioText("请在源码中编辑复杂的多行文本。"))
            }
            return header + rows.map { $0.isEmpty ? "" : indentation + $0 }.joined(separator: newline) + suffix
        }
    }

    private(set) var source: String
    private(set) var documents: [Document]

    /// Use syntax node boundaries, including when several fields share one
    /// flow-mapping line. An unsupported key must not select a nearby control.
    func selection(at offset: Int) -> (document: Int, field: Field?)? {
        guard offset >= 0, offset <= source.utf16.count, !documents.isEmpty else { return nil }
        let document = documents.last { $0.start <= offset } ?? documents[0]
        let field = document.fields.first {
            $0.keyStart <= offset && (offset < NSMaxRange($0.range) ||
                (!($0.multiline) && offset == NSMaxRange($0.range)))
        }
        return (document.id, field)
    }

    func position(of field: Field) -> YAMLPosition {
        let text = source as NSString
        let lines = YAMLSourceLines(text)
        let line = lines.number(at: field.keyStart)
        let start = lines.starts[line - 1]
        let prefix = text.substring(with: NSRange(location: start, length: field.keyStart - start))
        return .init(line: line, column: prefix.unicodeScalars.count + 1)
    }

    /// The caller checks the bound revision before applying this UTF-16 edit.
    /// Offsets stay valid after successive edits, even in flow mappings.
    @discardableResult
    mutating func replace(document: Int, field: Int, with value: String) throws -> YAMLTextEdit {
        let current = documents[document].fields[field]
        let replacement = try current.encode(value)
        let next = (source as NSString).replacingCharacters(in: current.range, with: replacement)
        guard next.utf8.count <= ConfigurationYAMLFile.maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
        let delta = replacement.utf16.count - current.range.length
        documents[document].fields[field].value = value
        documents[document].fields[field].range.length += delta
        if delta != 0 {
            for d in documents.indices {
                if documents[d].start > current.range.location { documents[d].start += delta }
                for i in documents[d].fields.indices where documents[d].fields[i].range.location > current.range.location {
                    documents[d].fields[i].keyStart += delta
                    documents[d].fields[i].range.location += delta
                }
            }
        }
        source = next
        return YAMLTextEdit(range: current.range, replacement: replacement)
    }

    static func validate(_ source: String) async throws {
        _ = try await analyze(source, fields: false)
    }

    static func parse(_ source: String, path: String) async throws -> Self {
        let result = try await analyze(source, fields: true)
        let text = source as NSString
        let lines = YAMLSourceLines(text)
        let isEntry = ProjectDisk.filenames.contains((path as NSString).lastPathComponent)
        let docs = try result.enumerated().map { index, document -> Document in
            try Task.checkCancellation()
            var fields: [Field] = []
            for scalar in document.fields where !document.kind.isEmpty || isEntry {
                guard let key = lines.range(at: scalar.keyStart, in: text)?.location,
                      let start = lines.range(at: scalar.start, in: text)?.location, start >= key,
                      let end = lines.range(at: scalar.end, in: text)?.location, end > start else { continue }
                let range = NSRange(location: start, length: end - start)
                let token = text.substring(with: range)
                var value = scalar.value
                var literal: Literal?
                switch scalar.style {
                case 1: guard token.utf8.elementsEqual(value.utf8) else { continue }
                case 2: guard token.first == "'", token.last == "'" else { continue }
                case 3: guard token.first == "\"", token.last == "\"" else { continue }
                case 4:
                    literal = Literal(raw: token, value: &value)
                    guard literal != nil else { continue }
                default: continue
                }
                let field = Field(id: fields.count, role: scalar.role, key: scalar.key, group: scalar.group,
                                  value: value, keyStart: key, range: range, style: scalar.style, literal: literal)
                // A numeric control must not silently convert a quoted YAML string
                // or an implicit octal token into a different scalar type.
                if field.bounds != nil, scalar.style != 1 || (try? field.encode(value)) != value { continue }
                fields.append(field)
            }
            let kind = document.kind.isEmpty && isEntry ? "Kustomization" : document.kind
            let start = lines.range(at: document.start, in: text)?.location ?? 0
            return Document(id: index, kind: kind, name: document.name, complex: document.complex,
                            partial: fields.count != document.fields.count, start: start, fields: fields)
        }
        return Self(source: source, documents: docs)
    }

    private struct Parsed: Decodable {
        let start: YAMLPosition
        let kind: String
        let name: String
        let complex: Bool
        let fields: [Scalar]
    }

    private struct Scalar: Decodable {
        let role: Field.Role
        let key: String
        let group: Int
        let keyStart: YAMLPosition
        let start: YAMLPosition
        let end: YAMLPosition
        let style: Int
        let value: String
    }

    private struct Problem: Decodable {
        let code: String
        let position: YAMLPosition
    }

    private static func analyze(_ source: String, fields: Bool) async throws -> [Parsed] {
        guard source.utf8.count <= ConfigurationYAMLFile.maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
        let ruby = "/usr/bin/ruby"
        guard FileManager.default.isExecutableFile(atPath: ruby) else { throw ConfigurationFailure.yamlParserUnavailable }
        let command = Command(executable: ruby, arguments: ["--disable=gems", "-rpsych", "-rjson", "-e", script, "--", fields ? "form" : "check"],
                              environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let result = try await CommandRunner.runInMemory(command, input: Data(source.utf8), timeout: 10,
                                                        outputLimit: 2 * ConfigurationYAMLFile.maximumBytes)
        try Task.checkCancellation()
        guard !result.truncated else { throw ConfigurationFailure.yamlTooLarge }
        guard result.succeeded else {
            guard let problem = try? JSONDecoder().decode(Problem.self, from: result.stderr) else {
                throw ConfigurationFailure.yamlParserUnavailable
            }
            let message: String
            switch problem.code {
            case "duplicate": message = studioText("键重复定义。")
            case "deep": message = studioText("此编辑器不支持该 YAML 节点、锚点、别名或标签。")
            default: message = studioText("YAML 语法错误。请检查缩进和分隔符。")
            }
            throw YAMLDiagnostic(message: message, position: problem.position)
        }
        return try JSONDecoder().decode([Parsed].self, from: result.stdout)
    }

    // Walk syntax nodes only. Never expand references or deserialize tagged YAML.
    // Only an allow-list of fields in known API groups is returned to the form.
    private static let script = #"""
    def pos(line, col)
      {line: line + 1, column: col + 1}
    end

    def fail_at(code, node)
      STDERR.write(JSON.generate(code: code, position: pos(node.start_line, node.start_column)))
      exit 1
    end

    def walk(node, depth = 0)
      fail_at('deep', node) if depth > 80
      @complex = true if node.anchor || node.tag
      case node
      when Psych::Nodes::Mapping
        hash = {}
        node.children.each_slice(2) do |k, v|
          unless k.scalar?
            @complex = true
            next
          end
          @complex = true if k.anchor || k.tag || k.value == '<<'
          fail_at('duplicate', k) if hash.key?(k.value)
          @keys[v.object_id] = k if v.scalar? && ARGV.first == 'form'
          hash[k.value] = walk(v, depth + 1)
        end
        hash
      when Psych::Nodes::Sequence
        node.children.map { |child| walk(child, depth + 1) }
      when Psych::Nodes::Scalar
        node
      else
        @complex = true
        nil
      end
    end

    def at(object, *keys)
      keys.reduce(object) { |h, k| h.is_a?(Hash) ? h[k] : nil }
    end

    def text(v)
      v.is_a?(Psych::Nodes::Scalar) ? v.value : ''
    end

    def each_item(list, &block)
      list.each_with_index(&block) if list.is_a?(Array)
    end

    def add(role, node, group = 0, key = '')
      return unless node.is_a?(Psych::Nodes::Scalar)
      return if @fields.length >= 1024
      origin = @keys[node.object_id] || node
      @fields << {role: role, key: key, group: group, value: node.value, style: node.style,
                  keyStart: pos(origin.start_line, origin.start_column),
                  start: pos(node.start_line, node.start_column), end: pos(node.end_line, node.end_column)}
    end

    def extract(root, kind, api)
      case kind
      when 'Deployment'
        return unless api.empty? || api == 'apps/v1'
        add('replicas', at(root, 'spec', 'replicas'))
        each_item(at(root, 'spec', 'template', 'spec', 'containers')) do |container, i|
          add('containerName', at(container, 'name'), i)
          add('image', at(container, 'image'), i)
          each_item(at(container, 'ports')) do |port, j|
            add('containerPort', at(port, 'containerPort'), i, (j + 1).to_s)
          end
        end
      when 'Service'
        return unless api.empty? || api == 'v1'
        each_item(at(root, 'spec', 'ports')) do |port, i|
          add('port', at(port, 'port'), i)
          add('targetPort', at(port, 'targetPort'), i)
        end
      when 'ConfigMap'
        return unless api.empty? || api == 'v1'
        data = at(root, 'data')
        data.each { |key, value| add('data', value, 0, key) } if data.is_a?(Hash)
      when 'Kustomization', ''
        return unless api.empty? || api.start_with?('kustomize.config.k8s.io/')
        add('namespace', at(root, 'namespace'))
        each_item(at(root, 'images')) do |img, i|
          add('newTag', at(img, 'newTag'), i, text(at(img, 'name')))
        end
        each_item(at(root, 'patches')) { |p, i| add('patch', at(p, 'path'), i) }
      end
    end

    begin
      documents = []
      # Psych 3 only attaches the document marker position to a completed tree.
      Psych.parse_stream(STDIN.read).children.each do |doc|
        next unless doc.root
        @complex = false
        @keys = {}
        root = walk(doc.root)
        next if ARGV.first == 'check'
        kind = text(at(root, 'kind'))
        @fields = []
        extract(root, kind, text(at(root, 'apiVersion'))) unless @complex
        documents << {kind: kind, name: text(at(root, 'metadata', 'name')), complex: @complex, fields: @fields,
                      start: pos(doc.start_line, doc.start_column)}
      end
      STDOUT.write(JSON.generate(documents))
    rescue Psych::SyntaxError => error
      STDERR.write(JSON.generate(code: 'syntax', position: {line: error.line, column: error.column}))
      exit 1
    end
    """#
}
