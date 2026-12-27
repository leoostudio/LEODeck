import Darwin
import Foundation

struct ConfigurationYAMLDraft {
    let entries: [ConfigurationEntry]
    let secretType: String
}

extension KubernetesConfiguration {
    func yaml(_ entries: [ConfigurationEntry], operation: ConfigurationOperation, secretType: String) throws -> String {
        let maps = try encodedData(entries)
        var lines = [
            "apiVersion: v1", "kind: " + kind, "metadata:",
            "  name: " + (try Self.yamlString(metadata.name)),
            "  namespace: " + (try Self.yamlString(metadata.namespace))
        ]
        if isSecret {
            let value = operation == .create ? secretType.trimmed : (type ?? "")
            lines.append("type: " + (try Self.yamlString(value.isEmpty ? "Opaque" : value)))
        }
        if let immutable { lines.append("immutable: \(immutable)") }
        for section in ConfigurationSection.allCases where section == .data || !isSecret {
            let values = maps[section] ?? [:]
            if values.isEmpty {
                if section == .data { lines.append("data: {}") }
            } else {
                lines.append(section.rawValue + ":")
                for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                    lines.append("  " + (try Self.yamlString(key)) + ": " + (try Self.yamlString(value)))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func parseYAML(_ source: String, operation: ConfigurationOperation) async throws -> ConfigurationYAMLDraft {
        let yaml = try await ConfigurationYAMLParser.parseEditing(source, resource: false)
        let parsed = try YAMLManifest.read(yaml)
        let identity: [(String?, String, [String])] = [
            (parsed.apiVersion, "v1", ["apiVersion"]), (parsed.kind, kind, ["kind"]),
            (parsed.metadata.name, metadata.name, ["metadata", "name"]),
            (parsed.metadata.namespace, metadata.namespace, ["metadata", "namespace"])
        ]
        if let (_, _, path) = identity.first(where: { $0.0 != $0.1 }) {
            throw yaml.diagnostic(ConfigurationFailure.yamlTargetChanged, at: path)
        }
        return try draft(from: parsed, operation: operation, yaml: yaml)
    }

    fileprivate func draft(from parsed: YAMLManifest, operation: ConfigurationOperation,
                           yaml: ParsedYAML? = nil) throws -> ConfigurationYAMLDraft {
        func issue(_ error: ConfigurationFailure, at path: [String]) -> any Error {
            if let yaml { return yaml.diagnostic(error, at: path) }
            return error
        }

        let expectedType = type ?? "Opaque"
        if let requestedImmutable = parsed.immutable, requestedImmutable != (immutable ?? false) {
            throw issue(.yamlIdentityReadOnly, at: ["immutable"])
        }
        if operation == .edit, let requestedType = parsed.type, requestedType != expectedType {
            throw issue(.yamlIdentityReadOnly, at: ["type"])
        }
        let suppliedType = parsed.type?.trimmed ?? ""
        let draftType = operation == .create ? (suppliedType.isEmpty ? "Opaque" : suppliedType) : expectedType

        var values = parsed.data ?? [:]
        if isSecret {
            if let invalid = values.keys.sorted().first(where: { Data(base64Encoded: values[$0] ?? "") == nil }) {
                throw issue(.invalidBase64, at: ["data", invalid])
            }
            for (key, value) in parsed.stringData ?? [:] {
                values[key] = Data(value.utf8).base64EncodedString()
            }
        }
        let draft = KubernetesConfiguration(kind: kind, metadata: metadata, type: type, data: values,
                                            binaryData: parsed.binaryData, immutable: immutable)
        let entries = draft.entries
        _ = try encodedData(entries) { error, entry in
            let section = isSecret && parsed.stringData?[entry.key] != nil ? "stringData" : entry.section.rawValue
            return issue(error, at: [section, entry.key])
        }
        return ConfigurationYAMLDraft(entries: entries, secretType: draftType)
    }

    private static func yamlString(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

private struct YAMLManifest: Decodable {
    struct Metadata: Decodable {
        let name: String?
        let namespace: String?
    }

    let apiVersion: String?
    let kind: String?
    let metadata: Metadata
    let type: String?
    let immutable: Bool?
    let data: [String: String]?
    let binaryData: [String: String]?
    let stringData: [String: String]?

    static func read(_ yaml: ParsedYAML) throws -> YAMLManifest {
        guard let fields = (try? JSONSerialization.jsonObject(with: yaml.data)) as? [String: Any] else {
            throw ConfigurationFailure.invalidYAML
        }
        return try decode(fields, yaml: yaml)
    }

    static func readBatch(_ source: String) async throws -> [YAMLManifest] {
        let bytes = try await ConfigurationYAMLParser.parseBatch(source)
        guard let documents = (try? JSONSerialization.jsonObject(with: bytes)) as? [[String: Any]], !documents.isEmpty else {
            throw ConfigurationFailure.invalidYAML
        }
        return try documents.map { try decode($0) }
    }

    private static func decode(_ fields: [String: Any], yaml: ParsedYAML? = nil) throws -> YAMLManifest {
        func issue(_ error: ConfigurationFailure, at path: [String]) -> any Error {
            if let yaml { return yaml.diagnostic(error, at: path) }
            return error
        }

        guard fields["apiVersion"] as? String == "v1" else {
            throw issue(.yamlImportKind, at: ["apiVersion"])
        }
        guard let kind = fields["kind"] as? String, ConfigurationInventory.kinds.contains(where: { $0.title == kind }) else {
            throw issue(.yamlImportKind, at: ["kind"])
        }
        var allowed: Set<String> = ["apiVersion", "kind", "metadata", "data", "immutable"]
        allowed.formUnion(kind == "Secret" ? ["type", "stringData"] : ["binaryData"])
        if let field = fields.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw issue(.yamlFields, at: [field])
        }
        let metadata = fields["metadata"] as? [String: Any] ?? [:]
        if let field = metadata.keys.sorted().first(where: { $0 != "name" && $0 != "namespace" }) {
            throw issue(.yamlFields, at: ["metadata", field])
        }
        let bytes = try JSONSerialization.data(withJSONObject: fields)
        do {
            return try JSONDecoder().decode(YAMLManifest.self, from: bytes)
        } catch let DecodingError.typeMismatch(type, context) {
            let path = context.codingPath.map(\.stringValue)
            if type == String.self, let yaml {
                throw yaml.diagnostic(studioText("字段需要字符串。请给数字或布尔值加引号。"), at: path)
            }
            throw issue(.invalidYAML, at: path)
        } catch let DecodingError.valueNotFound(_, context) {
            throw issue(.invalidYAML, at: context.codingPath.map(\.stringValue))
        } catch let DecodingError.keyNotFound(key, context) {
            throw issue(.invalidYAML, at: context.codingPath.map(\.stringValue) + [key.stringValue])
        } catch {
            throw ConfigurationFailure.invalidYAML
        }
    }
}

struct YAMLPosition: Decodable, Equatable, Sendable {
    let line: Int
    let column: Int
}

struct YAMLDiagnostic: LocalizedError, Equatable, Sendable {
    let message: String
    var position: YAMLPosition? = nil
    var field: [String] = []

    var errorDescription: String? {
        guard !field.isEmpty else { return message }
        let path = field.joined(separator: ".")
        return studioText("字段 \(path) · \(message)")
    }
}

/// One parsed revision per resource editing session. Never cache a server
/// verdict or share documents between editors, resources or connections.
actor YAMLParseCache {
    private var last: (source: String, parsed: ParsedYAML)?

    func parse(_ source: String) async throws -> ParsedYAML {
        try Task.checkCancellation()
        if let last, last.source.utf8.elementsEqual(source.utf8) { return last.parsed }
        let parsed = try await ConfigurationYAMLParser.parseEditing(source, resource: true)
        try Task.checkCancellation()
        last = (source, parsed)
        return parsed
    }
}

struct ParsedYAML: Sendable {
    struct Field: Decodable {
        let path: [String]
        let position: YAMLPosition
        let implicit: YAMLPosition?
    }

    let data: Data
    let fields: [[String]: YAMLPosition]
    let implicit: YAMLPosition?

    func position(forChangeID id: String) -> YAMLPosition? {
        var path = id.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
        while !path.isEmpty {
            if let position = fields[path] { return position }
            path.removeLast()
        }
        return nil
    }

    func diagnostic(_ error: any Error, at path: [String]) -> YAMLDiagnostic {
        diagnostic(error.localizedDescription, at: path)
    }

    func diagnostic(_ message: String, at path: [String]) -> YAMLDiagnostic {
        var prefix = path
        while !prefix.isEmpty {
            if let position = fields[prefix] {
                return YAMLDiagnostic(message: message, position: position, field: path)
            }
            prefix.removeLast()
        }
        return YAMLDiagnostic(message: message, position: fields[[]], field: path)
    }
}

enum ConfigurationYAMLParser {
    /// Keep resource manifests separate from the configuration import format.
    /// Preserve source positions before expanding List items and document streams.
    static func manifests(_ source: String) async throws -> [ParsedYAML] {
        let bytes = try await convert(Data(source.utf8), mode: "manifests")
        let lines = bytes.split(separator: 0x0A)
        guard !lines.isEmpty, lines.count.isMultiple(of: 2) else { throw ConfigurationFailure.invalidYAML }
        return try stride(from: 0, to: lines.count, by: 2).map { index in
            let fields = try JSONDecoder().decode([ParsedYAML.Field].self, from: lines[index])
            return ParsedYAML(data: Data(lines[index + 1]),
                              fields: Dictionary(fields.map { ($0.path, $0.position) }, uniquingKeysWith: { first, _ in first }),
                              implicit: fields.first?.implicit)
        }
    }

    static func parseBatch(_ source: String) async throws -> Data {
        try await convert(Data(source.utf8), mode: "batch")
    }

    static func parseEditing(_ source: String, resource: Bool) async throws -> ParsedYAML {
        let bytes = try await convert(Data(source.utf8), mode: resource ? "resource" : "single")
        guard let separator = bytes.firstIndex(of: 0x0A) else { throw ConfigurationFailure.invalidYAML }
        let fields = try JSONDecoder().decode([ParsedYAML.Field].self, from: bytes.prefix(upTo: separator))
        return ParsedYAML(data: Data(bytes.suffix(from: bytes.index(after: separator))),
                          fields: Dictionary(fields.map { ($0.path, $0.position) }, uniquingKeysWith: { first, _ in first }),
                          implicit: fields.first?.implicit)
    }

    /// Events refer to array indices. Editing uses stable named entries for merge conflicts.
    static func eventPosition(_ path: [String], in source: String) async throws -> YAMLPosition? {
        let bytes = try await convert(Data(source.utf8), mode: "event")
        let fields = try JSONDecoder().decode([ParsedYAML.Field].self, from: bytes)
        return fields.first { $0.path == path }?.position
    }

    static func renderResource(_ json: Data) async throws -> String {
        String(decoding: try await convert(json, mode: "render"), as: UTF8.self)
    }

    private static func convert(_ input: Data, mode: String) async throws -> Data {
        let executable = "/usr/bin/ruby"
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ConfigurationFailure.yamlParserUnavailable
        }
        guard input.count <= ConfigurationYAMLFile.maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
        let command = Command(executable: executable, arguments: ["--disable=gems", "-rpsych", "-rjson", "-e", script, "--", mode],
                              environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, input: input, timeout: 10,
                                                         outputLimit: 2 * ConfigurationYAMLFile.maximumBytes)
        } catch {
            throw ConfigurationFailure.yamlParserUnavailable
        }
        try Task.checkCancellation()
        guard !result.truncated else { throw ConfigurationFailure.invalidYAML }
        if !result.succeeded {
            if mode == "single" || mode == "resource" || mode == "render" || mode == "manifests",
               let diagnostic = try? JSONDecoder().decode(ParserDiagnostic.self, from: result.stderr) {
                throw diagnostic.localized
            }
            throw ConfigurationFailure.invalidYAML
        }
        return result.stdout
    }

    private struct ParserDiagnostic: Decodable {
        let code: String
        let position: YAMLPosition?
        let previous: YAMLPosition?

        var localized: YAMLDiagnostic {
            let message: String
            switch code {
            case "duplicate":
                if let previous {
                    message = studioText("键重复定义，首次出现在第 \(previous.line) 行第 \(previous.column) 列。")
                } else {
                    message = studioText("键重复定义。")
                }
            case "documents": message = studioText("编辑器需要一份 YAML 文档。")
            case "mapping": message = studioText("YAML 文档的根节点必须是字段映射。")
            case "key": message = studioText("此编辑器要求使用字符串作为键。")
            case "precision": message = studioText("转换 YAML 会改变数值精度，已停止处理。")
            case "roundtrip": message = studioText("转换 YAML 会改变资源内容，已停止处理。")
            case "scalar": message = studioText("此处的值无法转换为 Kubernetes 支持的类型。需要文本时请加引号。")
            case "unsupported": message = studioText("此编辑器不支持该 YAML 节点、锚点、别名或标签。")
            case "quoted": message = studioText("请检查字符串的引号是否完整，以及转义是否合法。")
            case "flow": message = studioText("请检查行内列表或映射的括号、逗号和字段。")
            default: message = studioText("YAML 语法错误。请检查缩进和分隔符。")
            }
            return YAMLDiagnostic(message: message, position: position ?? YAMLPosition(line: 1, column: 1))
        }
    }

    // Psych handles YAML syntax. The node check rejects ambiguous duplicate keys and alias expansion.
    private static let script = #"""
    require 'bigdecimal'

    class ValidationError < StandardError
      attr_reader :diagnostic

      def initialize(code, node, previous)
        @diagnostic = {code: code, position: position(node), previous: position(previous)}
      end
    end

    def position(node)
      return nil unless node && node.start_line && node.start_column
      {line: node.start_line + 1, column: node.start_column + 1}
    end

    def reject_node(code, node, previous = nil)
      raise ValidationError.new(code, node, previous)
    end

    def scalar_value(node, scanner, code)
      value = scanner.tokenize(node.value)
      reject_node(code, node) if value.is_a?(Float) && !value.finite?
      value
    rescue Psych::DisallowedClass
      reject_node(code, node)
    end

    def validate(node, scanner, depth = 0, resource = false)
      reject_node('unsupported', node) if depth > (resource ? 40 : 12)
      reject_node('unsupported', node) if node.anchor || (node.tag && !node.tag.start_with?('tag:yaml.org,2002:'))
      if node.is_a?(Psych::Nodes::Mapping)
        seen = {}
        node.children.each_slice(2) do |key, value|
          reject_node('key', key) unless key.is_a?(Psych::Nodes::Scalar) && (key.tag.nil? || key.tag == 'tag:yaml.org,2002:str')
          reject_node('key', key) if key.tag.nil? && key.plain && !scalar_value(key, scanner, 'key').is_a?(String)
          reject_node('unsupported', key) if key.value == '<<'
          reject_node('duplicate', key, seen[key.value]) if seen.key?(key.value)
          seen[key.value] = key
          validate(key, scanner, depth + 1, resource)
          validate(value, scanner, depth + 1, resource)
        end
      elsif resource && node.is_a?(Psych::Nodes::Sequence)
        node.children.each { |child| validate(child, scanner, depth + 1, true) }
      elsif !node.is_a?(Psych::Nodes::Scalar)
        reject_node('unsupported', node)
      elsif resource && node.tag == 'tag:yaml.org,2002:float'
        check_precision(node, Float(node.value.delete('_')))
      elsif node.tag.nil? && node.plain && node.value.match?(/\A(?:[0-9.+-]|yes$|no$|on$|off$)/i)
        parsed = scalar_value(node, scanner, 'scalar')
        check_precision(node, parsed) if resource && parsed.is_a?(Float)
        if resource && !parsed.is_a?(String) && node.value.match?(/\A(?:yes|no|on|off|[+-]?0[0-9_]+|[+-]?[0-9]+:[0-9:.]+)\z/i)
          @implicit ||= position(node)
        end
      end
    end

    def check_precision(node, value)
      raw = node.value.delete('_')
      return if raw.include?(':') # sexagesimal, already flagged as implicit
      reject_node('precision', node) unless value.finite? && BigDecimal(raw) == BigDecimal(value.to_s)
    rescue ArgumentError
      reject_node('scalar', node)
    end

    def source_fields(root, resource)
      locations = [{path: [], position: position(root), implicit: @implicit}]
      # Prioritize fields used by validation. Index remaining nested resource
      # fields for conflict navigation within a bounded path budget.
      record = lambda do |node, path|
        next unless node.is_a?(Psych::Nodes::Mapping)
        node.children.each_slice(2) do |key, value|
          break if locations.size >= 8192
          next if key.value.bytesize > 512
          field = path + [key.value]
          locations << {path: field, position: position(key)}
          if path.empty? && (resource ? key.value == 'metadata' : %w[metadata data binaryData stringData].include?(key.value))
            record.call(value, field)
          elsif resource && path == ['metadata'] && %w[labels annotations].include?(key.value)
            record.call(value, field)
          end
        end
      end
      record.call(root, [])
      if resource
        nested = lambda do |node, path|
          return if locations.size >= 8192 || path.sum(&:bytesize) > 512
          if node.is_a?(Psych::Nodes::Mapping)
            node.children.each_slice(2) do |key, value|
              break if locations.size >= 8192
              next if key.value.bytesize > 512 || (path.empty? && key.value == 'metadata')
              field = path + [key.value]
              locations << {path: field, position: position(key)} unless path.empty?
              nested.call(value, field) unless value.is_a?(Psych::Nodes::Scalar)
            end
          elsif node.is_a?(Psych::Nodes::Sequence)
            node.children.each_with_index do |item, index|
              break if locations.size >= 8192
              if ARGV.first == 'event'
                field = path + [index.to_s]
                locations << {path: field, position: position(item)}
                nested.call(item, field) unless item.is_a?(Psych::Nodes::Scalar)
                next
              end
              next unless item.is_a?(Psych::Nodes::Mapping)
              pair = item.children.each_slice(2).find { |key, _| key.value == 'name' }
              next unless pair && pair.last.is_a?(Psych::Nodes::Scalar) && pair.last.value.bytesize <= 512
              field = path + ['@name=' + pair.last.value]
              locations << {path: field, position: position(item)}
              nested.call(item, field)
            end
          end
        end
        nested.call(root, [])
      end
      locations
    end

    def edit_document(tree, scanner, source, resource)
      reject_node('documents', tree.children[1] || tree.children.first) unless tree.children.size == 1
      root = tree.children.first.root
      reject_node('mapping', root || tree.children.first) unless root.is_a?(Psych::Nodes::Mapping)
      validate(root, scanner, 0, resource)
      if ARGV.first == 'event'
        STDOUT.write(JSON.generate(source_fields(root, true)))
        return
      end
      values = JSON.generate(Psych.safe_load(source))
      STDOUT.write(JSON.generate(source_fields(root, resource)), "\n", values)
    end

    def fields(node)
      raise unless node.is_a?(Psych::Nodes::Mapping) && node.anchor.nil? && node.tag.nil?
      entries = {}
      node.children.each_slice(2) do |key, value|
        raise unless key.is_a?(Psych::Nodes::Scalar) && key.tag.nil? && key.anchor.nil?
        raise if entries.key?(key.value)
        entries[key.value] = value
      end
      entries
    end

    def resources(node)
      entries = fields(node)
      kind = entries['kind']
      return [node] unless kind.is_a?(Psych::Nodes::Scalar) && kind.value == 'List'
      version = entries['apiVersion']
      raise unless version.is_a?(Psych::Nodes::Scalar) && version.value == 'v1'
      raise unless (entries.keys - %w[apiVersion kind items metadata]).empty?
      items = entries['items']
      raise unless items.is_a?(Psych::Nodes::Sequence) && items.anchor.nil? && items.tag.nil?
      items.children
    end

    def import_resource(node, scanner)
      metadata = fields(node)['metadata']
      if metadata.is_a?(Psych::Nodes::Mapping)
        ignored = %w[creationTimestamp resourceVersion uid managedFields generation selfLink]
        keep = metadata.children.each_slice(2).reject { |key, _| key.is_a?(Psych::Nodes::Scalar) && ignored.include?(key.value) }
        metadata.children.replace(keep.flatten)
      end
      validate(node, scanner)
      document = Psych::Nodes::Document.new
      document.children << node
      stream = Psych::Nodes::Stream.new
      stream.children << document
      Psych.safe_load(stream.yaml)
    end

    begin
      source = STDIN.read
      if ARGV.first == 'render'
        # A rounded server value would otherwise become an unrelated edit on
        # the next save, even if the user only changed a different field.
        object = JSON.parse(source)
        original = JSON.parse(source, decimal_class: BigDecimal)
        reject_node('precision', nil) unless JSON.parse(JSON.generate(object), decimal_class: BigDecimal) == original
        rendered = Psych.dump(object)
        reject_node('roundtrip', nil) unless Psych.safe_load(rendered) == object
        STDOUT.write(rendered)
        exit
      end
      tree = Psych.parse_stream(source)
      scanner = Psych::ScalarScanner.new(Psych::ClassLoader::Restricted.new([], []))
      if ARGV.first == 'manifests'
        tree.children.each do |doc|
          root = doc.root
          next if root.nil? || (root.is_a?(Psych::Nodes::Scalar) && root.plain && root.value.empty?)
          reject_node('mapping', root) unless root.is_a?(Psych::Nodes::Mapping)
          @implicit = nil
          validate(root, scanner, 0, true)
          nodes = resources(root)
          reject_node('mapping', root) if nodes.empty?
          nodes.each do |node|
            reject_node('mapping', node) unless node.is_a?(Psych::Nodes::Mapping)
            document = Psych::Nodes::Document.new
            document.children << node
            stream = Psych::Nodes::Stream.new
            stream.children << document
            STDOUT.write(JSON.generate(source_fields(node, true)), "\n", JSON.generate(Psych.safe_load(stream.yaml)), "\n")
          end
        end
      elsif ARGV.first == 'batch'
        roots = tree.children.map(&:root).reject { |node| node.nil? || (node.is_a?(Psych::Nodes::Scalar) && node.plain && node.value.empty?) }
        nodes = roots.flat_map { |root| resources(root) }
        raise if nodes.empty?
        STDOUT.write(JSON.generate(nodes.map { |node| import_resource(node, scanner) }))
      else
        edit_document(tree, scanner, source, %w[resource event].include?(ARGV.first))
      end
    rescue ValidationError => error
      STDERR.write(JSON.generate(error.diagnostic))
      exit 1
    rescue Psych::SyntaxError => error
      code = case error.context
             when 'while scanning a quoted scalar' then 'quoted'
             when /flow/ then 'flow'
             else 'syntax'
             end
      STDERR.write(JSON.generate({code: code, position: {line: error.line, column: error.column}}))
      exit 1
    rescue StandardError
      exit 1
    end
    """#
}

struct ConfigurationYAMLImport {
    let resource: KubernetesResource
    let document: KubernetesConfiguration
    let draft: ConfigurationYAMLDraft
    let review: ConfigurationReview
}

struct ConfigurationYAMLBatch {
    enum Item {
        case change(ConfigurationYAMLImport)
        case unchanged(KubernetesResource)

        var resource: KubernetesResource {
            switch self {
            case .change(let change): change.resource
            case .unchanged(let resource): resource
            }
        }
    }

    let scope: KubernetesLookupScope
    let items: [Item]

    var changedCount: Int {
        items.reduce(0) { count, item in
            if case .change = item { return count + 1 }
            return count
        }
    }

    var singleChange: ConfigurationYAMLImport? {
        guard items.count == 1, case .change(let change) = items[0] else { return nil }
        return change
    }
}

struct ConfigurationYAMLBatchResult {
    enum Outcome {
        case saved, unchanged, failed(String)
    }

    let resource: KubernetesResource
    let outcome: Outcome
}

private struct ConfigurationYAMLResourceError: LocalizedError {
    let resource: KubernetesResource
    let failure: ConfigurationFailure

    var errorDescription: String? { resource.kind.title + " " + resource.name + " · " + (failure.errorDescription ?? "") }
}

@MainActor
extension WorkbenchModel {
    func prepareConfigurationBatch(_ source: String, in scope: KubernetesLookupScope) async throws -> ConfigurationYAMLBatch {
        guard scope == kubernetesLookupScope else { throw ConfigurationFailure.environmentChanged }
        let manifests = try await YAMLManifest.readBatch(source)
        var targets: Set<KubernetesResource> = []
        let resources = try manifests.map { manifest -> KubernetesResource in
            guard let kind = ConfigurationInventory.kinds.first(where: { $0.title == manifest.kind }) else {
                throw ConfigurationFailure.yamlImportKind
            }
            guard let name = manifest.metadata.name, KubernetesConfiguration.validObjectName(name) else {
                throw ConfigurationFailure.invalidName
            }
            let target = KubernetesResource(kind: kind, name: name)
            if let namespace = manifest.metadata.namespace, !namespace.isEmpty, namespace != scope.namespace {
                throw ConfigurationYAMLResourceError(resource: target, failure: .yamlImportNamespace)
            }
            guard targets.insert(target).inserted else {
                throw ConfigurationYAMLResourceError(resource: target, failure: .yamlDuplicateResource)
            }
            return target
        }

        var items: [ConfigurationYAMLBatch.Item] = []
        for (manifest, resource) in zip(manifests, resources) {
            try Task.checkCancellation()
            do {
                let current = try await readConfiguration(resource, in: scope, allowMissing: true)
                let operation: ConfigurationOperation = current == nil ? .create : .edit
                let document = current ?? .newDraft(for: resource, in: scope, immutable: manifest.immutable)
                let draft = try document.draft(from: manifest, operation: operation)
                let review = try document.review(draft.entries, operation: operation, secretType: draft.secretType)
                items.append(.change(ConfigurationYAMLImport(resource: resource, document: document, draft: draft, review: review)))
            } catch ConfigurationFailure.unchanged {
                items.append(.unchanged(resource))
            } catch let failure as ConfigurationFailure {
                throw ConfigurationYAMLResourceError(resource: resource, failure: failure)
            }
        }
        return ConfigurationYAMLBatch(scope: scope, items: items)
    }

    func applyConfigurationBatch(_ batch: ConfigurationYAMLBatch) async -> [ConfigurationYAMLBatchResult] {
        var results: [ConfigurationYAMLBatchResult] = []
        let reviewedPolicy = operationPolicy(for: batch.scope.connection)
        for item in batch.items {
            let outcome: ConfigurationYAMLBatchResult.Outcome
            switch item {
            case .unchanged:
                outcome = .unchanged
            case .change(let change):
                do {
                    guard operationPolicy(for: batch.scope.connection) == reviewedPolicy else {
                        throw ConfigurationFailure.environmentChanged
                    }
                    _ = try await saveConfiguration(change.review, resource: change.resource, in: batch.scope)
                    outcome = .saved
                } catch {
                    let description = (error as? ConfigurationFailure)?.errorDescription
                        ?? ConfigurationFailure.uncertainWrite.errorDescription ?? studioText("提交失败。")
                    outcome = .failed(description)
                }
            }
            results.append(ConfigurationYAMLBatchResult(resource: item.resource, outcome: outcome))
        }
        return results
    }

    func configurationYAML(for resources: [KubernetesResource], in scope: KubernetesLookupScope) async throws -> String {
        var documents: [String] = []
        var size = 0
        for resource in resources {
            do {
                let document = try await loadConfiguration(resource, in: scope)
                let yaml = try document.yaml(document.entries, operation: .edit, secretType: "")
                size += yaml.utf8.count + (documents.isEmpty ? 0 : 4)
                guard size <= ConfigurationYAMLFile.maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
                documents.append(yaml)
            } catch let failure as ConfigurationFailure {
                throw ConfigurationYAMLResourceError(resource: resource, failure: failure)
            }
        }
        return documents.joined(separator: "---\n")
    }
}

enum ConfigurationYAMLFile {
    static let maximumBytes = 16 * 1024 * 1024

    static func read(_ url: URL) throws -> String {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw ConfigurationFailure.yamlTooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw ConfigurationFailure.invalidYAML }
        return text
    }

    static func write(_ yaml: String, to destination: URL) throws {
        // Stage beside the destination so renaming is atomic and sensitive bytes are private from the first write.
        let privateDirectory = destination.deletingLastPathComponent()
            .appendingPathComponent(".leostudio-" + UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: privateDirectory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: privateDirectory) }
        let temporary = privateDirectory.appendingPathComponent("resource.yaml")
        try Data(yaml.utf8).write(to: temporary)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if rename(temporary.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
