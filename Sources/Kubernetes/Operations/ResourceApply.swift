import Foundation

/// A plan is bound to one connection and the exact bytes accepted at preview.
/// Its id is the 1-based source position, independent of dependency ordering.
enum ResourceApply {
    enum Mode: Hashable, Sendable { case create, apply }
    enum Action: Hashable, Sendable { case create, update, unchanged, blocked }

    struct Item: Identifiable, Sendable {
        let id: Int
        let line: Int
        let reference: DesktopResourceReference?
        let action: Action
        let before: String
        let after: String
        let changes: [YAMLMergeChange]
        let issue: String?
        let warnings: [String]
        let scalingToZero: Bool
        fileprivate let write: Write?

        var ready: Bool { write != nil && (action == .create || action == .update) }

        private var priority: Int {
            switch reference?.kind {
            case .namespaces: 0
            case .clusterroles, .roles, .serviceaccounts, .configmaps, .secrets: 1
            case .clusterrolebindings, .rolebindings, .persistentvolumeclaims: 2
            case .services: 3
            case .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs, .pods: 4
            default: reference?.kind.resourcePlural == "customresourcedefinitions" ? 0 : 5
            }
        }

        fileprivate static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
            (lhs.priority, lhs.id) < (rhs.priority, rhs.id)
        }
    }

    enum Outcome: Sendable {
        case verified(DesktopResourceReference), failed(String), unverified(String), skipped(String)
    }

    fileprivate struct Write: Sendable {
        let target: MaintenanceTarget
        let api: DesktopAPIResource
        let version: String?
        let input: Data
        let expected: Data
        let conditionalPatch: Bool

        var creating: Bool { version == nil }
        var resource: String { api.group.isEmpty ? api.name : api.name + "." + api.group }
        var arguments: [String] {
            let output = ["--field-manager=leo-deck", "-o", "json"]
            if creating { return ["create", "--validate=strict", "-f", "-"] + output }
            if conditionalPatch {
                return ["patch", target.resource.qualifiedName, "--type=json", "--patch-file=/dev/stdin"] + output
            }
            return ["apply", "--server-side", "--validate=strict", "-f", "-"] + output
        }

        func checkAccess() async throws {
            let subject = creating ? resource : resource + "/" + target.resource.name
            try await WorkloadMaintenance.requireAccess(creating ? "create" : "patch", resource: subject, target: target)
        }
    }

    private typealias Object = [String: Any]
    private static let applied = "kubectl.kubernetes.io/last-applied-configuration"
    private static let protectedMetadata = ["uid", "resourceVersion", "creationTimestamp", "deletionTimestamp",
                                            "deletionGracePeriodSeconds", "managedFields", "generation", "selfLink", "generateName"]

    private struct Document {
        let id: Int
        let yaml: ParsedYAML
        let object: Object
        let version: String
        let group: String
        let kind: String
        let name: String
        var line: Int { yaml.fields[[]]?.line ?? 1 }

        init(_ yaml: ParsedYAML, id: Int) throws {
            let value = try YAMLMergeEngine.object(yaml.data)
            let metadata = fields(value["metadata"])
            let invalid = studioText("请填写有效的资源标识。")
            guard let api = value["apiVersion"] as? String else { throw yaml.diagnostic(invalid, at: ["apiVersion"]) }
            let parts = api.components(separatedBy: "/")
            guard (1...2).contains(parts.count), parts.allSatisfy(KubernetesResourceKind.validName) else {
                throw yaml.diagnostic(invalid, at: ["apiVersion"])
            }
            guard let kind = value["kind"] as? String,
                  kind.range(of: #"^\p{L}[a-zA-Z0-9.-]*\z"#, options: .regularExpression) != nil else {
                throw yaml.diagnostic(invalid, at: ["kind"])
            }
            guard let name = metadata["name"] as? String, !name.isEmpty else {
                throw yaml.diagnostic(invalid, at: ["metadata", "name"])
            }
            if let key = protectedMetadata.first(where: { metadata[$0] != nil }) {
                throw yaml.diagnostic(ResourceMutationFailure.protectedFields, at: ["metadata", key])
            }
            if value["status"] != nil {
                throw yaml.diagnostic(ResourceMutationFailure.protectedFields, at: ["status"])
            }
            if fields(metadata["annotations"])[applied] != nil {
                throw yaml.diagnostic(ResourceMutationFailure.protectedFields, at: ["metadata", "annotations", applied])
            }
            if let key = ["annotations", "labels"].first(where: { metadata[$0] != nil && !(metadata[$0] is [String: String]) }) {
                throw yaml.diagnostic(ConfigurationFailure.invalidYAML, at: ["metadata", key])
            }
            self.id = id
            self.yaml = yaml
            self.object = value
            self.version = api
            self.group = parts.count == 2 ? parts[0] : ""
            self.kind = kind
            self.name = name
        }

        func resolve(in catalog: Catalog, namespace: DesktopNamespace) throws -> (DesktopAPIResource, DesktopResourceReference) {
            let matches = catalog.resources.filter { $0.kind == kind && KubernetesResourceKind.validName($0.name) }
            guard catalog.groupVersion == version, matches.count == 1, let match = matches.first,
                  match.verbs?.contains("get") == true,
                  match.verbs?.contains("create") == true || match.verbs?.contains("patch") == true else {
                throw yaml.diagnostic(studioText("当前 API 未提供可写入的资源类型。"), at: ["kind"])
            }
            let api = DesktopAPIResource(name: match.name, kind: kind, group: group,
                                         version: version.components(separatedBy: "/").last!, namespaced: match.namespaced)
            let known = DesktopResourceKind.allCases.first { $0.apiGroup == group && $0.resourcePlural == match.name }
            let resource = known ?? .discovered(api)
            guard resource.objectKind == kind, resource.clusterScoped != match.namespaced,
                  KubernetesResourceName.valid(name, kind: resource) else {
                throw yaml.diagnostic(ConfigurationFailure.invalidName, at: ["metadata", "name"])
            }
            let provided = fields(object["metadata"])["namespace"]
            let scope: String
            if match.namespaced {
                guard let resolved = provided == nil ? namespace.name : provided as? String,
                      KubernetesResourceKind.validNamespace(resolved), namespace.contains(resolved) else {
                    throw yaml.diagnostic(ConfigurationFailure.yamlImportNamespace, at: ["metadata", "namespace"])
                }
                scope = resolved
            } else {
                guard provided == nil, !(resource == .namespaces && namespace.configuredNames != nil) else {
                    throw yaml.diagnostic(ConfigurationFailure.yamlImportNamespace, at: ["metadata", "namespace"])
                }
                scope = ""
            }
            return (api, .init(kind: resource, name: name, namespace: scope, uid: nil))
        }
    }

    private struct Catalog: Decodable {
        struct Resource: Decodable {
            let name: String
            let kind: String
            let namespaced: Bool
            let verbs: [String]?
        }
        let groupVersion: String
        let resources: [Resource]
    }

    static func validateSyntax(_ source: String) async throws {
        _ = try await documents(source)
    }

    private static func documents(_ source: String) async throws -> [Document] {
        try await ConfigurationYAMLParser.manifests(source).enumerated().map { index, yaml in
            try Document(yaml, id: index + 1)
        }
    }

    @MainActor
    static func prepare(_ source: String, mode: Mode, connection: DesktopConnection, namespace: DesktopNamespace,
                        retryIDs: Set<Int>? = nil, validate: () throws -> Void) async throws -> [Item] {
        let documents = try await documents(source)
        var catalogs: [String: Result<Catalog, Error>] = [:]
        var targets = Set<[String]>()
        var items: [Item] = []
        for doc in documents where retryIDs?.contains(doc.id) != false {
            try Task.checkCancellation()
            try validate()
            var duplicate = false
            var reference: DesktopResourceReference?
            do {
                if catalogs[doc.version] == nil {
                    let path = (doc.group.isEmpty ? "/api/" : "/apis/") + doc.version
                    do {
                        let raw = try await DesktopResourceReader.read(connection.command(["get", "--raw", path]))
                        catalogs[doc.version] = .success(try JSONDecoder().decode(Catalog.self, from: raw))
                    } catch { catalogs[doc.version] = .failure(error) }
                }
                try validate()
                let catalog = try catalogs[doc.version]!.get()
                let (api, resource) = try doc.resolve(in: catalog, namespace: namespace)
                reference = resource
                // Different served versions may refer to the same persistent object.
                guard targets.insert([api.group, api.name, resource.namespace, resource.name]).inserted else {
                    duplicate = true
                    throw doc.yaml.diagnostic(ConfigurationFailure.yamlDuplicateResource, at: ["metadata", "name"])
                }
                let target = MaintenanceTarget(connection: connection, resource: resource)
                let item = try await preview(doc, target: target, api: api, mode: mode, validate: validate)
                items.append(item)
            } catch {
                try Task.checkCancellation()
                try validate()
                if duplicate { throw error }
                let position = (error as? YAMLDiagnostic)?.position?.line ?? doc.line
                items.append(Item(id: doc.id, line: position, reference: reference, action: .blocked,
                                  before: "", after: "", changes: [], issue: error.localizedDescription,
                                  warnings: [], scalingToZero: false, write: nil))
            }
        }
        try validate()
        return items.sorted(by: Item.ordered)
    }

    @MainActor
    private static func preview(_ doc: Document, target: MaintenanceTarget, api: DesktopAPIResource, mode: Mode,
                                validate: () throws -> Void) async throws -> Item {
        let existing = mode == .apply ? try await read(target, api: api) : nil
        try validate()
        let resource = target.resource
        let original = fields(existing?["metadata"])
        let reference = DesktopResourceReference(kind: resource.kind, name: resource.name,
                                                 namespace: resource.namespace, uid: original["uid"] as? String)
        let version = original["resourceVersion"] as? String
        var object = doc.object
        var metadata = fields(object["metadata"])
        if api.namespaced { metadata["namespace"] = reference.namespace }
        if reference.kind == .namespaces || reference.kind == .nodes {
            // Match the dedicated cluster editors. Server-added labels on create
            // are allowed, but a draft cannot set or take ownership of them.
            if reference.kind == .namespaces && reference.name.hasPrefix("kube-") && existing == nil {
                throw ResourceMutationFailure.protectedFields
            }
            if fields(metadata["labels"]).keys.contains(where: ClusterResourceDraft.reserved) {
                throw ResourceMutationFailure.protectedFields
            }
        }
        if existing != nil {
            metadata["uid"] = reference.uid
            metadata["resourceVersion"] = version
        }
        object["metadata"] = metadata
        let sensitive = reference.kind == .secrets
        if sensitive { object = try normalizeSecret(object, existing: existing) }
        let imagePatch = try deploymentImagePatch(object, existing: existing, api: api)
        let payload: Data
        if sensitive, let existing { payload = try secretPatch(object, old: existing) }
        else if let imagePatch { payload = imagePatch }
        else { payload = try json(object) }
        let write = Write(target: .init(connection: target.connection, resource: reference), api: api, version: version,
                          input: payload, expected: try json(object), conditionalPatch: sensitive || imagePatch != nil)
        try await write.checkAccess()
        try Task.checkCancellation()
        try validate()
        let returned = try await send(write, dryRun: true)
        try validate()
        let response = try YAMLMergeEngine.object(returned)
        try checkIdentity(response, target: write.target, api: api, persisted: false)
        if existing != nil, reference.kind == .namespaces || reference.kind == .nodes {
            // SSA can delete omitted labels. Inspect the effective result as well.
            let old = fields(original["labels"])
            let new = fields(fields(response["metadata"])["labels"])
            let system = reference.kind == .namespaces && reference.name.hasPrefix("kube-")
            for key in try YAMLMergeEngine.distinctKeys(old, new) where system || ClusterResourceDraft.reserved(key) {
                guard same(old[key], new[key]) else { throw ResourceMutationFailure.protectedFields }
            }
        }
        guard contains(object, in: response) else {
            throw DesktopReadError(studioText("服务端预检返回的字段与草稿不一致，请检查字段类型和默认值。"))
        }
        let current = display(existing ?? [:], sensitive: sensitive)
        let proposed = display(response, sensitive: sensitive)
        let old = try json(current)
        let new = try json(proposed)
        let changed = existing == nil || old != new || (sensitive &&
            !same(display(existing ?? [:], sensitive: false), display(response, sensitive: false)))
        let action: Action = !changed ? .unchanged : existing == nil ? .create : .update
        var changes = try YAMLMergeEngine.differences(from: old, to: new)
        if sensitive, existing != nil {
            let oldValues = fields(existing?["data"])
            for (key, value) in fields(response["data"]) where oldValues[key] != nil && !same(value, oldValues[key]) {
                changes.append(.init(id: "/data/" + key, path: "data." + key,
                                     base: "••••", local: "••••", remote: "••••"))
            }
        }
        var warnings: [String] = []
        if imagePatch != nil {
            warnings.append(studioText("镜像字段由 LEO Deck 创建并独占管理。仅使用带版本校验的 JSON Patch 更新镜像。"))
        }
        if doc.yaml.implicit != nil { warnings.append(studioText("请核对 YAML 自动识别的数值和布尔值。")) }
        if sensitive { warnings.append(studioText("Secret 值已隐藏。更新仅合并清单中指定的键。")) }
        if fields(original["labels"])["app.kubernetes.io/managed-by"] != nil ||
            fields(original["annotations"]).keys.contains(where: { $0.hasPrefix("argocd.argoproj.io/") || $0.hasPrefix("meta.helm.sh/") }) {
            warnings.append(studioText("此资源可能由其他工具管理。请核对配置源。"))
        }
        let spec = fields(response["spec"])
        let previous = fields(existing?["spec"])
        if existing != nil, reference.kind.hasReplicaWorkbench, !same(previous["template"], spec["template"]) {
            warnings.append(studioText("Pod 模板已改变，请核对工作负载更新策略。"))
        }
        let before = existing == nil ? "" : try await ConfigurationYAMLParser.renderResource(old)
        let after = try await ConfigurationYAMLParser.renderResource(new)
        return Item(id: doc.id, line: doc.line, reference: reference, action: action, before: before, after: after,
                    changes: changes, issue: nil, warnings: warnings,
                    scalingToZero: spec["replicas"] as? Int == 0 && previous["replicas"] as? Int != 0,
                    write: changed ? write : nil)
    }

    @MainActor
    static func execute(_ item: Item, in connection: DesktopConnection, validate: () throws -> Void) async throws -> Outcome {
        try Task.checkCancellation()
        try validate()
        guard let write = item.write, item.ready else { return .skipped(item.issue ?? studioText("无变化")) }
        guard write.target.connection == connection else { throw ResourceMutationFailure.changedScope }
        do {
            try await write.checkAccess()
            if let version = write.version {
                guard let now = try await read(write.target, api: write.api),
                      fields(now["metadata"])["resourceVersion"] as? String == version else {
                    return .failed(ResourceMutationFailure.conflict.localizedDescription)
                }
            }
        } catch {
            try Task.checkCancellation()
            return .failed(error.localizedDescription)
        }
        try Task.checkCancellation()
        try validate()
        let output: Data
        do {
            output = try await send(write, dryRun: false)
        } catch is WorkloadMaintenance.WriteUnverified {
            return .unverified(ResourceMutationFailure.manifestUnverified.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
        do {
            let response = try YAMLMergeEngine.object(output)
            try checkIdentity(response, target: write.target, api: write.api, persisted: true)
            let old = write.target.resource
            let uid = fields(response["metadata"])["uid"] as? String
            let reference = DesktopResourceReference(kind: old.kind, name: old.name, namespace: old.namespace, uid: uid)
            try validate()
            let target = MaintenanceTarget(connection: connection, resource: reference)
            guard let current = try await read(target, api: write.api),
                  contains(try YAMLMergeEngine.object(write.expected), in: current) else {
                throw ResourceMutationFailure.manifestUnverified
            }
            try validate()
            return .verified(reference)
        } catch {
            return .unverified(ResourceMutationFailure.manifestUnverified.localizedDescription)
        }
    }

    // Never surface kubectl stderr verbatim. Validation and admission failures
    // can echo entire objects including Secret bytes and literal env values.
    private static func send(_ write: Write, dryRun: Bool) async throws -> Data {
        let args = write.arguments + (dryRun ? ["--dry-run=server"] : [])
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(write.target.command(args), input: write.input,
                                                         outputLimit: ConfigurationYAMLFile.maximumBytes)
        } catch {
            if dryRun { throw error }
            throw WorkloadMaintenance.WriteUnverified()
        }
        if result.succeeded && !result.truncated && result.exitedNormally { return result.stdout }
        let error = result.errorText.lowercased()
        if !dryRun && (result.truncated || result.timedOut || !result.exitedNormally || WorkloadMaintenance.lostWriteReply(error)) {
            throw WorkloadMaintenance.WriteUnverified()
        }
        if error.contains("alreadyexists") || error.contains("already exists") {
            throw DesktopReadError(studioText("同名资源已存在，请重新核对目标。"))
        }
        if error.contains("conflict") {
            // Only conventional field paths are safe to display.
            let paths = result.errorText.split(separator: "\n").compactMap { line -> String? in
                let word = line.split(separator: " ").last.map(String.init) ?? ""
                guard word.range(of: #"\A\.(spec|metadata|data)(\.[a-zA-Z0-9_-]+(\[name="[a-zA-Z0-9._-]{1,253}"\])?){0,16}\z"#,
                                 options: .regularExpression) != nil else { return nil }
                return word
            }
            let summary = studioText("字段管理权或版本冲突。请核对配置源后重新预览。")
            throw DesktopReadError(([summary] + paths.prefix(5)).joined(separator: "\n"))
        }
        if let denial = DesktopAccessDenial(diagnostic: error) {
            throw DesktopReadError(denial == .forbidden ? studioText("权限不足") : studioText("认证失败"))
        }
        throw DesktopReadError(dryRun ? studioText("服务端校验失败。") : studioText("提交失败。"))
    }

    private static func read(_ target: MaintenanceTarget, api: DesktopAPIResource) async throws -> Object? {
        var args = ["get", api.argument + "/" + target.resource.name, "--ignore-not-found=true", "-o", "json"]
        if target.resource.kind == .deployments { args.append("--show-managed-fields") }
        let result = try await CommandRunner.runInMemory(target.command(args), outputLimit: ConfigurationYAMLFile.maximumBytes)
        try Task.checkCancellation()
        guard result.succeeded, !result.truncated, result.exitedNormally else {
            throw DesktopReadError(commandDiagnosis(result))
        }
        if result.stdout.isEmpty { return nil }
        let object = try YAMLMergeEngine.object(result.stdout)
        try checkIdentity(object, target: target, api: api, persisted: true)
        return object
    }

    private static func checkIdentity(_ object: Object, target: MaintenanceTarget, api: DesktopAPIResource, persisted: Bool) throws {
        let ref = target.resource
        let metadata = fields(object["metadata"])
        let uid = metadata["uid"] as? String
        guard object["apiVersion"] as? String == api.groupVersion,
              object["kind"] as? String == api.kind, metadata["name"] as? String == ref.name,
              (metadata["namespace"] as? String ?? "") == ref.namespace,
              metadata["deletionTimestamp"] == nil,
              ref.uid == nil || ref.uid == uid,
              !persisted || (uid?.isEmpty == false && (metadata["resourceVersion"] as? String)?.isEmpty == false) else {
            throw ResourceMutationFailure.targetChanged
        }
    }

    // POST creates an Update owner, distinct from SSA's Apply owner even
    // with the same manager string. Select an explicit, narrow image patch
    // before preview; never retry an SSA conflict with a different write.
    private static func deploymentImagePatch(_ draft: Object, existing: Object?, api: DesktopAPIResource) throws -> Data? {
        guard api.groupVersion == "apps/v1", api.name == "deployments", let existing else { return nil }
        let metadata = fields(existing["metadata"])
        guard let owners = metadata["managedFields"] as? [Object], let uid = metadata["uid"],
              let version = metadata["resourceVersion"] else { return nil }
        var spec = fields(existing["spec"])
        var template = fields(spec["template"])
        var pod = fields(template["spec"])
        let desired = fields(fields(fields(draft["spec"])["template"])["spec"])
        guard var live = pod["containers"] as? [Object], let containers = desired["containers"] as? [Object],
              live.count == containers.count else { return nil }
        var operations: [Object] = [
            ["op": "test", "path": "/metadata/uid", "value": uid],
            ["op": "test", "path": "/metadata/resourceVersion", "value": version]
        ]
        for (index, container) in containers.enumerated() {
            guard let name = container["name"] as? String, live[index]["name"] as? String == name,
                  let old = live[index]["image"] as? String, let new = container["image"] as? String else { return nil }
            guard old != new else { continue }
            let selector = "k:{\"name\":\"\(name)\"}"
            let path = ["f:spec", "f:template", "f:spec", "f:containers", selector, "f:image"]
            let managers = owners.filter { owner in
                var tree = fields(owner["fieldsV1"])
                for token in path {
                    guard let child = tree[token] as? Object else { return false }
                    tree = child
                }
                return true
            }
            guard managers.count == 1, let owner = managers.first,
                  owner["manager"] as? String == "leo-deck", owner["operation"] as? String == "Update",
                  owner["apiVersion"] as? String == api.groupVersion, owner["fieldsType"] as? String == "FieldsV1",
                  owner["subresource"] == nil else { return nil }
            let base = "/spec/template/spec/containers/\(index)"
            operations.append(["op": "test", "path": base + "/name", "value": name])
            operations.append(["op": "test", "path": base + "/image", "value": old])
            operations.append(["op": "replace", "path": base + "/image", "value": new])
            live[index]["image"] = new
        }
        guard operations.count > 2 else { return nil }
        var projected = existing
        pod["containers"] = live
        template["spec"] = pod
        spec["template"] = template
        projected["spec"] = spec
        guard contains(draft, in: projected) else { return nil }
        return try json(operations)
    }

    // Secrets use conditional JSON Patch, not SSA. Validate keys through the
    // configuration editor's encoder and never delete keys omitted by the user.
    private static func normalizeSecret(_ value: Object, existing: Object?) throws -> Object {
        let metadata = fields(value["metadata"])
        guard value.keys.allSatisfy({ ["apiVersion", "kind", "metadata", "data", "stringData", "type", "immutable"].contains($0) }),
              metadata.keys.allSatisfy({ ["uid", "resourceVersion", "name", "namespace", "labels", "annotations"].contains($0) }) else {
            throw ConfigurationFailure.yamlFields
        }
        var entries: [String: ConfigurationEntry] = [:]
        for section in ["data", "stringData"] where value[section] != nil {
            guard let values = value[section] as? [String: String] else { throw ConfigurationFailure.invalidYAML }
            for (key, text) in values {
                entries[key] = .init(section: .data, format: section == "data" ? .base64 : .text, key: key, value: text)
            }
        }
        let configuration = KubernetesConfiguration(kind: "Secret", metadata: .init(name: metadata["name"] as? String ?? "",
            namespace: metadata["namespace"] as? String ?? "", uid: "", resourceVersion: ""),
            type: value["type"] as? String, data: nil, binaryData: nil, immutable: value["immutable"] as? Bool)
        var result = value
        result["stringData"] = nil
        result["data"] = try configuration.encodedData(Array(entries.values))[.data]
        if let existing {
            for key in ["immutable", "type"] where value[key] != nil {
                guard same(value[key], existing[key] ?? (key == "type" ? "Opaque" as Any : false as Any)) else {
                    throw ConfigurationFailure.yamlIdentityReadOnly
                }
            }
        }
        return result
    }

    private static func secretPatch(_ object: Object, old: Object) throws -> Data {
        let metadata = fields(old["metadata"])
        guard let uid = metadata["uid"], let version = metadata["resourceVersion"] else {
            throw ResourceMutationFailure.targetChanged
        }
        var operations: [Object] = [
            ["op": "test", "path": "/metadata/uid", "value": uid],
            ["op": "test", "path": "/metadata/resourceVersion", "value": version]
        ]
        for key in ["data", "labels", "annotations"] {
            let path = (key == "data" ? "/" : "/metadata/") + key
            let additions = fields((key == "data" ? object : fields(object["metadata"]))[key])
            if additions.isEmpty { continue }
            if (key == "data" ? old : metadata)[key] == nil {
                operations.append(["op": "add", "path": path, "value": additions])
            } else {
                for (field, value) in additions {
                    let token = field.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                    operations.append(["op": "add", "path": path + "/" + token, "value": value])
                }
            }
        }
        return try json(operations)
    }

    private static func display(_ source: Object, sensitive: Bool) -> Object {
        guard !source.isEmpty else { return [:] }
        var result = source
        result["status"] = nil
        var metadata = fields(result["metadata"])
        for key in protectedMetadata { metadata[key] = nil }
        var annotations = fields(metadata["annotations"])
        annotations[applied] = nil
        metadata["annotations"] = annotations.isEmpty ? nil : annotations
        if sensitive {
            metadata["annotations"] = annotations.isEmpty ? nil : annotations.mapValues { _ in "••••" }
            result["stringData"] = nil
            result["data"] = fields(result["data"]).mapValues { _ in "••••" }
        }
        result["metadata"] = metadata
        return result
    }

    private static func fields(_ value: Any?) -> Object { value as? Object ?? [:] }

    private static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    private static func same(_ lhs: Any?, _ rhs: Any?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return (try? json(lhs)) == (try? json(rhs))
    }

    private static func contains(_ expected: Any, in actual: Any?, path: [String] = []) -> Bool {
        if actual == nil {
            return expected is NSNull || (expected as? Object)?.isEmpty == true || (expected as? [Any])?.isEmpty == true
        }
        if let wanted = expected as? Object, let returned = actual as? Object {
            guard (try? YAMLMergeEngine.distinctKeys(wanted, returned)) != nil else { return false }
            return wanted.allSatisfy { key, value in
                if path == ["metadata"] && (key == "resourceVersion" || key == "uid") { return true }
                return contains(value, in: returned[key], path: path + [key])
            }
        }
        if let wanted = expected as? [Any], let returned = actual as? [Any] {
            guard wanted.count <= returned.count else { return false }
            return wanted.enumerated().allSatisfy { index, value in
                if let name = fields(value)["name"] as? String {
                    let match = returned.first { fields($0)["name"] as? String == name }
                    return contains(value, in: match, path: path + [name])
                }
                return contains(value, in: returned[index], path: path + [String(index)])
            }
        }
        return same(expected, actual)
    }
}
