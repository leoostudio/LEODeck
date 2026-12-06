import CryptoKit
import Foundation
import Security

enum ConfigurationOperation {
    case create, edit, delete
}

struct ConfigurationInventory {
    static let kinds: [KubernetesResourceKind] = [.configMap, .secret]

    let names: [KubernetesResourceKind: [String]]

    func matching(_ search: String, kind: KubernetesResourceKind) -> [KubernetesResource] {
        let query = search.trimmed
        return (names[kind] ?? [])
            .filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
            .map { KubernetesResource(kind: kind, name: $0) }
    }
}

enum ConfigurationSection: String, CaseIterable, Hashable {
    case data, binaryData
}

struct ConfigurationKey: Hashable {
    let section: ConfigurationSection
    let name: String

    var syntax: ConfigurationValueSyntax {
        guard section == .data else { return .base64 }
        switch (name as NSString).pathExtension.lowercased() {
        case "yaml", "yml": return .yaml
        case "json": return .json
        default: return .text
        }
    }
}

enum ConfigurationValueSyntax {
    case text, yaml, json, base64

    var title: String {
        switch self {
        case .text: studioText("文本")
        case .yaml: "YAML"
        case .json: "JSON"
        case .base64: "Base64"
        }
    }
}

enum ConfigurationFormat: String, Hashable {
    case text = "文本"
    case base64 = "Base64"
}

struct ConfigurationEntry: Identifiable {
    let id = UUID()
    let section: ConfigurationSection
    let format: ConfigurationFormat
    var key: String
    var value: String

    var configurationKey: ConfigurationKey { .init(section: section, name: key) }

    var supportsInlineEditing: Bool {
        format == .text && configurationKey.syntax == .text
            && value.prefix(121).count <= 120 && !value.contains(where: \.isNewline)
    }
}

struct ConfigurationChange: Identifiable {
    enum Operation: String {
        case add = "新增"
        case update = "修改"
        case remove = "删除"
    }

    var id: String { section.rawValue + "/" + key }
    let section: ConfigurationSection
    let key: String
    let old: String?
    let new: String?
    var operation: Operation { old == nil ? .add : new == nil ? .remove : .update }
}

struct KubernetesConfiguration: Decodable {
    struct Metadata: Decodable {
        let name: String
        let namespace: String
        let uid: String
        let resourceVersion: String
    }

    let kind: String
    let metadata: Metadata
    let type: String?
    let data: [String: String]?
    let binaryData: [String: String]?
    let immutable: Bool?

    static func newDraft(for resource: KubernetesResource, in scope: KubernetesLookupScope, immutable: Bool? = nil) -> Self {
        Self(kind: resource.kind.title, metadata: Metadata(name: resource.name, namespace: scope.namespace,
              uid: "", resourceVersion: ""), type: nil, data: nil, binaryData: nil, immutable: immutable)
    }

    static func validObjectName(_ name: String) -> Bool {
        name.count <= 253 && name.range(
            of: #"\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\z"#,
            options: .regularExpression
        ) != nil
    }

    var isSecret: Bool { kind == "Secret" }

    func matches(_ resource: KubernetesResource, scope: KubernetesLookupScope) -> Bool {
        resource.kind.title == kind && metadata.name == resource.name && metadata.namespace == scope.namespace
            && !metadata.uid.isEmpty && !metadata.resourceVersion.isEmpty
    }

    var entries: [ConfigurationEntry] {
        ConfigurationSection.allCases.flatMap { section in
            values(in: section).sorted { $0.key < $1.key }.map { key, value in
                let shown = display(value, section: section)
                return ConfigurationEntry(section: section, format: shown.format, key: key, value: shown.value)
            }
        }
    }

    func display(_ value: String, section: ConfigurationSection) -> (value: String, format: ConfigurationFormat) {
        if isSecret { return Self.displaySecretValue(value) }
        return (value, section == .data ? .text : .base64)
    }

    static func displaySecretValue(_ value: String) -> (value: String, format: ConfigurationFormat) {
        if let display = Data(base64Encoded: value).flatMap({ String(data: $0, encoding: .utf8) }),
           display.unicodeScalars.allSatisfy({ $0.value >= 32 || [9, 10, 13].contains($0.value) }) {
            return (display, .text)
        }
        return (value, .base64)
    }

    func review(_ entries: [ConfigurationEntry], operation: ConfigurationOperation = .edit,
                secretType: String = "Opaque") throws -> ConfigurationReview {
        guard operation == .create || operation == .edit else { throw ConfigurationFailure.write }
        guard operation == .create ? Self.validObjectName(metadata.name) : !metadata.uid.isEmpty && !metadata.resourceVersion.isEmpty
        else { throw ConfigurationFailure.invalidName }
        let maps = try encodedData(entries)

        var changes: [ConfigurationChange] = []
        var operations = [
            PatchOperation(op: "test", path: "/metadata/uid", value: .string(metadata.uid)),
            PatchOperation(op: "test", path: "/metadata/resourceVersion", value: .string(metadata.resourceVersion))
        ]
        for section in ConfigurationSection.allCases {
            let old = values(in: section)
            let new = maps[section] ?? [:]
            let edits = Set(old.keys).union(new.keys).sorted().compactMap { key -> ConfigurationChange? in
                if let before = old[key], let after = new[key], before.utf8.elementsEqual(after.utf8) { return nil }
                return ConfigurationChange(section: section, key: key, old: old[key], new: new[key])
            }
            if !edits.isEmpty {
                changes.append(contentsOf: edits)
                operations.append(PatchOperation(op: "add", path: "/" + section.rawValue, value: .map(new)))
            }
        }
        let input: Data
        let type: String?
        if operation == .create {
            type = isSecret ? (secretType.trimmed.isEmpty ? "Opaque" : secretType.trimmed) : nil
            let manifest = ConfigurationManifest(kind: kind, metadata: .init(name: metadata.name, namespace: metadata.namespace),
                                                  type: type, immutable: immutable, data: maps[.data], binaryData: maps[.binaryData])
            input = try JSONEncoder().encode(manifest)
        } else {
            guard !changes.isEmpty else { throw ConfigurationFailure.unchanged }
            guard immutable != true else { throw ConfigurationFailure.immutable }
            type = nil
            input = try JSONEncoder().encode(operations)
        }
        return ConfigurationReview(changes: changes, operation: operation, secretType: type,
                                   kind: kind, name: metadata.name, namespace: metadata.namespace, input: input)
    }

    func encodedData(_ entries: [ConfigurationEntry],
                     invalidEntry: ((ConfigurationFailure, ConfigurationEntry) -> any Error)? = nil) throws -> [ConfigurationSection: [String: String]] {
        var maps: [ConfigurationSection: [String: String]] = [:]
        var keys: Set<String> = []
        for entry in entries {
            guard entry.key.count <= 253, entry.key != ".", !entry.key.hasPrefix(".."),
                  entry.key.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil else {
                throw invalidEntry?(.invalidKey, entry) ?? ConfigurationFailure.invalidKey
            }
            guard keys.insert(entry.key).inserted else {
                throw invalidEntry?(.duplicateKey, entry) ?? ConfigurationFailure.duplicateKey
            }
            let value: String
            if entry.format == .base64 {
                guard let bytes = Data(base64Encoded: entry.value) else {
                    throw invalidEntry?(.invalidBase64, entry) ?? ConfigurationFailure.invalidBase64
                }
                value = bytes.base64EncodedString()
            } else {
                value = isSecret ? Data(entry.value.utf8).base64EncodedString() : entry.value
            }
            maps[entry.section, default: [:]][entry.key] = value
        }
        return maps
    }

    func reviewEntry(_ entry: ConfigurationEntry, replacing key: ConfigurationKey?) throws -> ConfigurationReview {
        guard !metadata.uid.isEmpty, !metadata.resourceVersion.isEmpty else { throw ConfigurationFailure.conflict }
        guard immutable != true else { throw ConfigurationFailure.immutable }
        guard !isSecret || entry.section == .data else { throw ConfigurationFailure.invalidKey }
        if let key {
            guard key == entry.configurationKey, values(in: key.section)[key.name] != nil else {
                throw ConfigurationFailure.conflict
            }
        } else if data?[entry.key] != nil || binaryData?[entry.key] != nil {
            throw ConfigurationFailure.duplicateKey
        }
        let newValue = try encodedData([entry])[entry.section]?[entry.key]
        guard let newValue else { throw ConfigurationFailure.invalidKey }
        let oldValue = values(in: entry.section)[entry.key]
        if let oldValue, oldValue.utf8.elementsEqual(newValue.utf8) { throw ConfigurationFailure.unchanged }

        let sectionPath = "/" + entry.section.rawValue
        let sectionExists = entry.section == .data ? data != nil : binaryData != nil
        let change = sectionExists
            ? PatchOperation(op: key == nil ? "add" : "replace", path: sectionPath + "/" + entry.key, value: .string(newValue))
            : PatchOperation(op: "add", path: sectionPath, value: .map([entry.key: newValue]))
        let operations = [
            PatchOperation(op: "test", path: "/metadata/uid", value: .string(metadata.uid)),
            PatchOperation(op: "test", path: "/metadata/resourceVersion", value: .string(metadata.resourceVersion)),
            change
        ]
        // Preserve the operation in the review while keeping Secret values out of the diff.
        let diff = ConfigurationChange(section: entry.section, key: entry.key,
                                       old: isSecret ? oldValue.map { _ in "" } : oldValue, new: isSecret ? "" : newValue)
        return ConfigurationReview(changes: [diff], operation: .edit, secretType: nil, kind: kind,
                                   name: metadata.name, namespace: metadata.namespace, input: try JSONEncoder().encode(operations))
    }

    private func values(in section: ConfigurationSection) -> [String: String] {
        (section == .data ? data : binaryData) ?? [:]
    }
}

struct ConfigurationReview {
    let changes: [ConfigurationChange]
    let operation: ConfigurationOperation
    let secretType: String?
    fileprivate let kind: String
    fileprivate let name: String
    fileprivate let namespace: String
    fileprivate let input: Data

    func hidingSecretValues() -> Self {
        .init(changes: changes.map {
            .init(section: $0.section, key: $0.key, old: $0.old.map { _ in "" }, new: $0.new.map { _ in "" })
        }, operation: operation, secretType: secretType, kind: kind, name: name, namespace: namespace, input: input)
    }
}

enum ConfigurationTLSMaterial {
    static let type = "kubernetes.io/tls"
    static let certificate = ConfigurationKey(section: .data, name: "tls.crt")
    static let privateKey = ConfigurationKey(section: .data, name: "tls.key")
    static let maximumFileSize = 1024 * 1024

    // DER contents of the Ed25519 and DSA object identifiers.
    private static let ed25519OID: [UInt8] = [0x2b, 0x65, 0x70]
    private static let dsaOID: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x38, 0x04, 0x01]

    static func validate(certificate: Data, key: Data) async throws {
        guard certificate.count + key.count <= maximumFileSize else { throw ConfigurationFailure.tlsMaterialTooLarge }
        try Task.checkCancellation()
        let privatePEM = PEMBlock.first(in: key) { $0 == "PRIVATE KEY" || $0.hasSuffix(" PRIVATE KEY") }
        if privatePEM?.label == "DSA PRIVATE KEY" { throw ConfigurationFailure.unsupportedTLSDSAKey }
        if let privatePEM, let pkcs8 = PKCS8Key(privatePEM.der) {
            if pkcs8.algorithm.elementsEqual(dsaOID) { throw ConfigurationFailure.unsupportedTLSDSAKey }
            if pkcs8.algorithm.elementsEqual(ed25519OID) {
                try validateEd25519(certificate: certificate, key: pkcs8)
                return
            }
        }

        async let certificatePublicKey = publicKey(arguments: ["x509", "-inform", "PEM", "-pubkey", "-noout"],
                                                   input: certificate, failure: .invalidTLSCertificate)
        async let privatePublicKey = publicKey(arguments: ["pkey", "-inform", "PEM", "-pubout", "-passin", "pass:"],
                                               input: key, failure: .invalidTLSPrivateKey)
        let exportedKey = try await privatePublicKey
        // LibreSSL can also read DSA keys under other PEM labels.
        if let pem = PEMBlock.first(in: exportedKey, matching: { $0 == "PUBLIC KEY" }),
           let algorithm = publicKeyAlgorithm(pem.der), algorithm.elementsEqual(dsaOID) {
            throw ConfigurationFailure.unsupportedTLSDSAKey
        }
        guard try await certificatePublicKey == exportedKey else { throw ConfigurationFailure.mismatchedTLSKey }
    }

    private static func validateEd25519(certificate: Data, key: PKCS8Key) throws {
        // RFC 8410 wraps the 32-byte seed in a second OCTET STRING and omits algorithm parameters.
        var privateKey = DERReader(key.privateKey)
        guard !key.hasParameters, let seed = privateKey.read(0x04), privateKey.isEmpty, seed.count == 32,
              let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(seed)) else {
            throw ConfigurationFailure.invalidTLSPrivateKey
        }
        guard let leaf = PEMBlock.first(in: certificate, matching: { $0 == "CERTIFICATE" }),
              let certificate = SecCertificateCreateWithData(nil, Data(leaf.der) as CFData) else {
            throw ConfigurationFailure.invalidTLSCertificate
        }
        let algorithmField = kSecOIDX509V1SubjectPublicKeyAlgorithm as String
        let publicKeyField = kSecOIDX509V1SubjectPublicKey as String
        let fields = [algorithmField, publicKeyField] as CFArray
        let value = kSecPropertyKeyValue as String
        guard let properties = SecCertificateCopyValues(certificate, fields, nil) as? [String: [String: Any]],
              let algorithm = properties[algorithmField]?[value] as? [[String: Any]],
              let oid = algorithm.first?[value] as? String,
              let publicKey = properties[publicKeyField]?[value] as? Data else {
            throw ConfigurationFailure.invalidTLSCertificate
        }
        guard oid == "1.3.101.112", publicKey == signingKey.publicKey.rawRepresentation else {
            throw ConfigurationFailure.mismatchedTLSKey
        }
    }

    private static func publicKeyAlgorithm(_ der: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        var document = DERReader(der)
        guard let sequence = document.read(0x30) else { return nil }
        var info = DERReader(sequence)
        guard let identifier = info.read(0x30) else { return nil }
        var algorithm = DERReader(identifier)
        return algorithm.read(0x06)
    }

    private static func publicKey(arguments: [String], input: Data, failure: ConfigurationFailure) async throws -> Data {
        let command = Command(executable: "/usr/bin/openssl", arguments: arguments, environment: [:])
        let result = try await CommandRunner.runInMemory(command, input: input, timeout: 5, outputLimit: 16 * 1024)
        if !result.succeeded {
            let detail = result.errorText.lowercased()
            if ["unsupported algorithm", "unsupported public key algorithm", "unsupported private key algorithm"]
                .contains(where: detail.contains) {
                throw ConfigurationFailure.unsupportedTLSAlgorithm
            }
            throw failure
        }
        guard !result.truncated, !result.stdout.isEmpty else { throw failure }
        return result.stdout
    }

    private struct PEMBlock {
        private static let pattern = try! NSRegularExpression(
            pattern: #"(?m)^-----BEGIN ([A-Z0-9]+(?: [A-Z0-9]+)*)-----[ \t]*\r?\n([A-Za-z0-9+/= \t\r\n]+)^-----END \1-----[ \t]*\r?$"#
        )

        let label: String
        let der: ArraySlice<UInt8>

        static func first(in data: Data, matching: (String) -> Bool) -> Self? {
            let text = String(decoding: data, as: UTF8.self)
            let source = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                let label = source.substring(with: match.range(at: 1))
                guard matching(label), let der = Data(base64Encoded: source.substring(with: match.range(at: 2))
                    .filter { !$0.isWhitespace }) else { continue }
                return .init(label: label, der: Array(der)[...])
            }
            return nil
        }
    }

    private struct PKCS8Key {
        let algorithm: ArraySlice<UInt8>
        let privateKey: ArraySlice<UInt8>
        let hasParameters: Bool

        init?(_ der: ArraySlice<UInt8>) {
            var document = DERReader(der)
            guard let sequence = document.read(0x30), document.isEmpty else { return nil }
            var fields = DERReader(sequence)
            guard let version = fields.read(0x02), version.count == 1, let value = version.first, value <= 1,
                  let identifier = fields.read(0x30), let privateKey = fields.read(0x04) else { return nil }
            var algorithm = DERReader(identifier)
            guard let oid = algorithm.read(0x06) else { return nil }
            self.algorithm = oid
            self.privateKey = privateKey
            hasParameters = !algorithm.isEmpty
        }
    }

    private struct DERReader {
        private var bytes: ArraySlice<UInt8>

        init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes }

        var isEmpty: Bool { bytes.isEmpty }

        mutating func read(_ tag: UInt8) -> ArraySlice<UInt8>? {
            guard bytes.popFirst() == tag, let lengthByte = bytes.popFirst() else { return nil }
            var length = Int(lengthByte)
            if lengthByte >= 0x80 {
                let width = Int(lengthByte & 0x7f)
                guard (1...4).contains(width), bytes.count >= width, bytes.first != 0 else { return nil }
                length = bytes.prefix(width).reduce(0) { ($0 << 8) | Int($1) }
                guard length >= 128 else { return nil }
                bytes = bytes.dropFirst(width)
            }
            guard length <= bytes.count else { return nil }
            let content = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return content
        }
    }
}

private struct ConfigurationManifest: Encodable {
    struct Metadata: Encodable {
        let name: String
        let namespace: String
    }

    let apiVersion = "v1"
    let kind: String
    let metadata: Metadata
    let type: String?
    let immutable: Bool?
    let data: [String: String]?
    let binaryData: [String: String]?
}

struct ConfigurationDeletion {
    fileprivate let resource: KubernetesResource
    fileprivate let scope: KubernetesLookupScope
    fileprivate let uid: String
    fileprivate let resourceVersion: String
}

private struct ConfigurationDeleteOptions: Encodable {
    struct Preconditions: Encodable {
        let uid: String
        let resourceVersion: String
    }

    let apiVersion = "v1"
    let kind = "DeleteOptions"
    let preconditions: Preconditions
}

private struct PatchOperation: Encodable {
    enum Value: Encodable {
        case string(String)
        case map([String: String])

        func encode(to encoder: Encoder) throws {
            var field = encoder.singleValueContainer()
            switch self {
            case .string(let value): try field.encode(value)
            case .map(let value): try field.encode(value)
            }
        }
    }

    let op: String
    let path: String
    let value: Value
}

enum ConfigurationFailure: LocalizedError {
    case environmentChanged, immutable, invalidName, invalidKey, duplicateKey, invalidBase64, unchanged
    case read, conflict, alreadyExists, permission, readOnly, write, uncertainWrite
    case invalidYAML, yamlFields, yamlTargetChanged, yamlIdentityReadOnly, yamlParserUnavailable
    case yamlImportKind, yamlImportNamespace, yamlDuplicateResource, yamlTooLarge
    case invalidTLSCertificate, invalidTLSPrivateKey, unsupportedTLSAlgorithm, unsupportedTLSDSAKey, mismatchedTLSKey
    case invalidTLSFile, tlsMaterialTooLarge, missingSecretValue

    var errorDescription: String? {
        switch self {
        case .environmentChanged: studioText("环境已切换，请重新选择资源。")
        case .immutable: studioText("此资源设为 immutable，无法修改键值。")
        case .invalidName: studioText("资源名称必须使用小写字母、数字、点或连字符，并以字母或数字开头和结尾。")
        case .invalidKey: studioText("请输入有效的键名，只能使用字母、数字、点、下划线或连字符。")
        case .duplicateKey: studioText("键名重复，请给每个条目使用不同的键名。")
        case .invalidBase64: studioText("有字段包含无效的 Base64 值。")
        case .unchanged: studioText("没有需要保存的改动。")
        case .read: studioText("读取资源失败。请检查资源名称、连接和权限。")
        case .conflict: studioText("资源已被修改、替换或删除。请重新加载并核对后再提交。")
        case .alreadyExists: studioText("此命名空间已有同名资源。请返回修改名称，或选择编辑已有资源。")
        case .permission: studioText("当前身份缺少所需的 Kubernetes 权限。")
        case .readOnly: studioText("此 Context 已启用只读模式。")
        case .write: studioText("集群拒绝了本次修改。请检查字段格式或集群策略。")
        case .uncertainWrite: studioText("未能确认操作结果。请先重新读取资源并核对。")
        case .invalidYAML: studioText("YAML 无法读取。请检查缩进、重复字段，并将数值或布尔值加引号作为字符串。")
        case .yamlFields: studioText("此编辑器支持 data、binaryData、Secret 的 stringData，以及新建时的 Secret 类型。")
        case .yamlTargetChanged: studioText("请保留原来的 apiVersion、kind、资源名称和 Namespace。")
        case .yamlIdentityReadOnly: studioText("已有资源的 Secret 类型和 immutable 属性为只读。")
        case .yamlParserUnavailable: studioText("无法启动系统 YAML 解析器。请使用键值表单。")
        case .yamlImportKind: studioText("清单只支持 v1 ConfigMap 和 Secret。")
        case .yamlImportNamespace: studioText("YAML 中的 Namespace 与当前 Namespace 不一致。")
        case .yamlDuplicateResource: studioText("清单中同一个资源出现多次。请合并后重新导入。")
        case .yamlTooLarge: studioText("YAML 超过 16 MB。请分批导入或导出。")
        case .invalidTLSCertificate: studioText("证书必须是有效的 PEM 文件。")
        case .invalidTLSPrivateKey: studioText("私钥必须是有效且未加密的 PEM 文件。")
        case .unsupportedTLSAlgorithm: studioText("macOS 的 OpenSSL 无法验证此 TLS 密钥算法。")
        case .unsupportedTLSDSAKey: studioText("Go TLS 不支持 DSA 私钥。请选择使用其他算法的证书和私钥。")
        case .mismatchedTLSKey: studioText("证书与私钥不匹配。请选择同一对文件。")
        case .invalidTLSFile: studioText("无法读取文件。请选择不超过 1 MiB 的 PEM 文件。")
        case .tlsMaterialTooLarge: studioText("证书和私钥的总大小不能超过 1 MiB。")
        case .missingSecretValue: studioText("请输入 Secret 值，或选择保存为空值。")
        }
    }
}

@MainActor
extension WorkbenchModel {
    func configurationInventory(in scope: KubernetesLookupScope) async -> ConfigurationInventory {
        async let configMaps = try? resourceNames(.configMap, in: scope)
        async let secrets = try? resourceNames(.secret, in: scope)
        let (configMapNames, secretNames) = await (configMaps, secrets)
        let results: [KubernetesResourceKind: [String]?] = [.configMap: configMapNames, .secret: secretNames]
        return ConfigurationInventory(names: results.compactMapValues { $0 })
    }

    func loadConfiguration(_ resource: KubernetesResource, in scope: KubernetesLookupScope,
                           validate: (() -> Bool)? = nil) async throws -> KubernetesConfiguration {
        guard let document = try await readConfiguration(resource, in: scope, allowMissing: false, validate: validate) else {
            throw ConfigurationFailure.read
        }
        return document
    }

    func readConfiguration(_ resource: KubernetesResource, in scope: KubernetesLookupScope, allowMissing: Bool,
                           validate: (() -> Bool)? = nil) async throws
        -> KubernetesConfiguration? {
        try Task.checkCancellation()
        let arguments = ["get", resource.argument, "-o", "json"] + (allowMissing ? ["--ignore-not-found=true"] : [])
        guard resource.kind == .configMap || resource.kind == .secret,
              let command = configurationCommand(arguments, scope: scope, validate: validate) else {
            throw ConfigurationFailure.environmentChanged
        }
        let result = try await CommandRunner.runInMemory(command)
        try Task.checkCancellation()
        guard configurationScopeIsCurrent(scope, validate: validate) else { throw ConfigurationFailure.environmentChanged }
        if configurationPermissionDenied(result.errorText) { throw ConfigurationFailure.permission }
        guard result.succeeded, !result.truncated else { throw ConfigurationFailure.read }
        if allowMissing && result.stdout.isEmpty { return nil }
        guard let document = try? JSONDecoder().decode(KubernetesConfiguration.self, from: result.stdout),
              document.matches(resource, scope: scope) else { throw ConfigurationFailure.read }
        return document
    }

    func saveConfiguration(_ review: ConfigurationReview, resource: KubernetesResource, in scope: KubernetesLookupScope,
                           validate: (() -> Bool)? = nil) async throws -> KubernetesConfiguration {
        guard resource.kind == .configMap || resource.kind == .secret, configurationScopeIsCurrent(scope, validate: validate),
              review.name == resource.name, review.kind == resource.kind.title, review.namespace == scope.namespace else {
            throw ConfigurationFailure.environmentChanged
        }
        let arguments: [String]
        switch review.operation {
        case .create:
            let path = try configurationCollectionPath(resource.kind, in: scope)
            arguments = ["create", "--raw", path, "-f", "-"]
        case .edit: arguments = ["patch", resource.argument, "--type=json", "--patch-file=/dev/stdin", "-o", "json"]
        case .delete: throw ConfigurationFailure.write
        }
        let output = try await configurationWrite(arguments, input: review.input, in: scope, validate: validate)
        guard let document = try? JSONDecoder().decode(KubernetesConfiguration.self, from: output),
              document.matches(resource, scope: scope) else { throw ConfigurationFailure.uncertainWrite }
        return document
    }

    func prepareConfigurationDeletion(_ resource: KubernetesResource, in scope: KubernetesLookupScope)
        async throws -> ConfigurationDeletion {
        try Task.checkCancellation()
        let fields = [".metadata.name", ".metadata.namespace", ".metadata.uid", ".metadata.resourceVersion"]
        let expression = fields.map { "{\($0)}" }.joined(separator: #"{"\n"}"#)
        guard resource.kind == .configMap || resource.kind == .secret, scope == kubernetesLookupScope,
              KubernetesConfiguration.validObjectName(resource.name),
              let command = kubectlCommand(["get", resource.argument, "-o", "jsonpath=" + expression]) else {
            throw ConfigurationFailure.environmentChanged
        }
        let result = try await CommandRunner.runInMemory(command)
        try Task.checkCancellation()
        guard scope == kubernetesLookupScope else { throw ConfigurationFailure.environmentChanged }
        if configurationPermissionDenied(result.errorText) { throw ConfigurationFailure.permission }
        let parts = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard result.succeeded, !result.truncated, parts.count == 4,
              parts[0] == resource.name, parts[1] == scope.namespace,
              !parts[2].isEmpty, !parts[3].isEmpty else { throw ConfigurationFailure.read }
        return ConfigurationDeletion(resource: resource, scope: scope, uid: String(parts[2]), resourceVersion: String(parts[3]))
    }

    func deleteConfiguration(_ deletion: ConfigurationDeletion) async throws {
        let resource = deletion.resource
        let scope = deletion.scope
        guard scope == kubernetesLookupScope,
              KubernetesConfiguration.validObjectName(resource.name) else { throw ConfigurationFailure.environmentChanged }
        let options = ConfigurationDeleteOptions(preconditions: .init(uid: deletion.uid, resourceVersion: deletion.resourceVersion))
        let path = try configurationCollectionPath(resource.kind, in: scope) + "/" + resource.name
        _ = try await configurationWrite(["delete", "--raw", path, "-f", "-"],
                                         input: JSONEncoder().encode(options), in: scope)
    }

    private func configurationCollectionPath(_ kind: KubernetesResourceKind, in scope: KubernetesLookupScope) throws -> String {
        guard KubernetesConfiguration.validObjectName(scope.namespace) else {
            throw ConfigurationFailure.environmentChanged
        }
        return "/api/v1/namespaces/\(scope.namespace)/\(kind.rawValue)s"
    }

    func verifyConfigurationPatchPermission(_ resource: KubernetesResource, in scope: KubernetesLookupScope,
                                            validate: (() -> Bool)?) async throws {
        guard !isReadOnly(scope.connection) else { throw ConfigurationFailure.readOnly }
        let args = ["auth", "can-i", "patch", resource.argument, "--quiet"]
        guard let command = configurationCommand(args, scope: scope, validate: validate) else {
            throw ConfigurationFailure.environmentChanged
        }
        let result = try await CommandRunner.runInMemory(command)
        try Task.checkCancellation()
        guard configurationScopeIsCurrent(scope, validate: validate) else { throw ConfigurationFailure.environmentChanged }
        guard !isReadOnly(scope.connection) else { throw ConfigurationFailure.readOnly }
        guard result.succeeded, !result.truncated else { throw ConfigurationFailure.permission }
    }

    private func configurationScopeIsCurrent(_ scope: KubernetesLookupScope, validate: (() -> Bool)?) -> Bool {
        if let validate { return validate() && scope == lookupScope(for: scope.context, namespace: scope.namespace) }
        return scope == kubernetesLookupScope
    }

    private func configurationCommand(_ arguments: [String], scope: KubernetesLookupScope,
                                      validate: (() -> Bool)?) -> Command? {
        guard configurationScopeIsCurrent(scope, validate: validate) else { return nil }
        return scope.connection.command(arguments, namespace: DesktopNamespace.named(scope.namespace).listArguments)
    }

    private func configurationWrite(_ arguments: [String], input: Data, in scope: KubernetesLookupScope,
                                    validate: (() -> Bool)? = nil) async throws -> Data {
        guard !isReadOnly(scope.connection) else { throw ConfigurationFailure.readOnly }
        guard let command = configurationCommand(arguments, scope: scope, validate: validate) else {
            throw ConfigurationFailure.environmentChanged
        }
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, input: input)
        } catch {
            throw ConfigurationFailure.uncertainWrite
        }
        // The API may have accepted the write even when the client loses or truncates the response.
        if result.timedOut || result.truncated { throw ConfigurationFailure.uncertainWrite }
        if !result.succeeded {
            let message = result.errorText.lowercased()
            if message.contains("alreadyexists") || message.contains("already exists") { throw ConfigurationFailure.alreadyExists }
            if message.contains("test failed") || message.contains("test operation") || message.contains("conflict")
                || message.contains("precondition") || message.contains("object has been modified") || message.contains("notfound") {
                throw ConfigurationFailure.conflict
            }
            if configurationPermissionDenied(message) { throw ConfigurationFailure.permission }
            if message.contains("immutable") { throw ConfigurationFailure.immutable }
            if message.contains("timeout") || message.contains("timed out") || message.contains("connection reset") {
                throw ConfigurationFailure.uncertainWrite
            }
            throw ConfigurationFailure.write
        }
        return result.stdout
    }

    private func configurationPermissionDenied(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("forbidden") || message.localizedCaseInsensitiveContains("unauthorized")
    }
}
