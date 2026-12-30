import Foundation

/// Deliberately small, local rules. Unknown fields are allowed. This is a
/// revision of our rule set, not a claim that an API server accepted the file.
enum ProjectSchema: String, CaseIterable, Sendable {
    case deployment = "Deployment", pod = "Pod", service = "Service", configMap = "ConfigMap"
    case secret = "Secret", kustomization = "Kustomization", component = "Component"

    var isKustomize: Bool { self == .kustomization || self == .component }

    static func matching(kind: String, api: String, path: String) -> Self? {
        let inferred = kind.isEmpty && ProjectDisk.filenames.contains((path as NSString).lastPathComponent)
        if kind == "Component", api.isEmpty, !ProjectDisk.filenames.contains((path as NSString).lastPathComponent) { return nil }
        guard let schema = inferred ? .kustomization : Self(rawValue: kind),
              api.isEmpty || api == schema.version else { return nil }
        return schema
    }

    var version: String {
        switch self {
        case .deployment: return "apps/v1"
        case .kustomization: return "kustomize.config.k8s.io/v1beta1"
        case .component: return "kustomize.config.k8s.io/v1alpha1"
        default: return "v1"
        }
    }

    var label: String {
        let title = isKustomize ? "Kustomize " + (version as NSString).lastPathComponent : "Kubernetes " + version
        return title + " · " + studioText("本地规则 v1")
    }

    private var podSpec: String? {
        switch self {
        case .deployment: return "spec.template.spec"
        case .pod: return "spec"
        default: return nil
        }
    }

    private func canonical(_ path: String) -> String {
        guard let podSpec, path == podSpec || path.hasPrefix(podSpec + ".") else { return path }
        let components = path.dropFirst(podSpec.count).split(separator: ".")
        if let first = components.first, first == "containers" || first == "initContainers" {
            return (["container"] + components.dropFirst()).joined(separator: ".")
        }
        return "podSpec" + path.dropFirst(podSpec.count)
    }

    /// Both the tolerant editor and the precise, debounced checks use these
    /// same paths. Sequence indices have been removed before lookup.
    func keys(at path: String) -> [String] {
        let root = ["apiVersion", "kind"]
        if isKustomize {
            switch path {
            case "": return root + ["resources", "namespace", "namePrefix", "nameSuffix", "labels", "commonAnnotations",
                                    "images", "patches", "configMapGenerator", "secretGenerator", "generatorOptions",
                                    "replicas", "components", "replacements"]
            case "patches": return ["path", "target", "patch", "options"]
            case "patches.target": return ["group", "version", "kind", "name", "namespace", "labelSelector", "annotationSelector"]
            case "images": return ["name", "newName", "newTag", "digest"]
            case "replicas": return ["name", "count"]
            case "configMapGenerator", "secretGenerator": return ["name", "namespace", "behavior", "files", "envs", "literals", "options"]
            default: return []
            }
        }
        switch canonical(path) {
        case "":
            let common = root + ["metadata"]
            switch self {
            case .configMap: return common + ["data", "binaryData", "immutable"]
            case .secret: return common + ["type", "data", "stringData", "immutable"]
            default: return common + ["spec"]
            }
        case "metadata": return ["name", "namespace", "labels", "annotations", "generateName"]
        case "spec" where self == .deployment:
            return ["replicas", "revisionHistoryLimit", "selector", "template", "strategy", "minReadySeconds",
                    "progressDeadlineSeconds", "paused"]
        case "spec.selector" where self == .deployment: return ["matchLabels", "matchExpressions"]
        case "spec.strategy" where self == .deployment: return ["type", "rollingUpdate"]
        case "spec.template" where self == .deployment: return ["metadata", "spec"]
        case "spec.template.metadata" where self == .deployment: return ["labels", "annotations"]
        case "spec" where self == .service:
            return ["selector", "ports", "type", "clusterIP", "externalName", "externalTrafficPolicy", "sessionAffinity"]
        case "spec.ports" where self == .service: return ["name", "port", "targetPort", "protocol", "nodePort", "appProtocol"]
        case "podSpec":
            return ["containers", "initContainers", "volumes", "serviceAccountName", "imagePullSecrets", "nodeSelector",
                    "restartPolicy", "affinity", "securityContext", "tolerations", "terminationGracePeriodSeconds"]
        case "podSpec.volumes": return ["name", "configMap", "secret", "emptyDir", "persistentVolumeClaim"]
        case "podSpec.volumes.configMap": return ["name", "items", "defaultMode", "optional"]
        case "podSpec.volumes.secret": return ["secretName", "items", "defaultMode", "optional"]
        case "podSpec.imagePullSecrets": return ["name"]
        case "container":
            return ["name", "image", "imagePullPolicy", "ports", "env", "envFrom", "command", "args", "resources",
                    "volumeMounts", "readinessProbe", "livenessProbe", "startupProbe", "securityContext", "workingDir"]
        case "container.ports": return ["name", "containerPort", "protocol", "hostPort", "hostIP"]
        case "container.resources": return ["requests", "limits"]
        case "container.resources.requests", "container.resources.limits": return ["cpu", "memory", "ephemeral-storage"]
        case "container.env": return ["name", "value", "valueFrom"]
        case "container.env.valueFrom": return ["configMapKeyRef", "secretKeyRef", "fieldRef", "resourceFieldRef"]
        case "container.env.valueFrom.configMapKeyRef", "container.env.valueFrom.secretKeyRef": return ["name", "key", "optional"]
        case "container.envFrom": return ["configMapRef", "secretRef", "prefix"]
        case "container.envFrom.configMapRef", "container.envFrom.secretRef": return ["name", "optional"]
        case "container.volumeMounts": return ["name", "mountPath", "readOnly", "subPath"]
        case "container.readinessProbe", "container.livenessProbe", "container.startupProbe":
            return ["httpGet", "tcpSocket", "exec", "grpc", "initialDelaySeconds", "periodSeconds", "timeoutSeconds",
                    "failureThreshold", "successThreshold"]
        case let value where value.hasSuffix("Probe.httpGet"): return ["path", "port", "scheme", "host", "httpHeaders"]
        case let value where value.hasSuffix("Probe.tcpSocket"): return ["port", "host"]
        default: return []
        }
    }

    func values(at path: String) -> [String] {
        switch canonical(path) {
        case "apiVersion": return [version]
        case "kind": return Self.allCases.filter { $0.version == version }.map(\.rawValue)
        case "container.imagePullPolicy": return ["Always", "IfNotPresent", "Never"]
        case "container.ports.protocol": return ["TCP", "UDP", "SCTP"]
        case "spec.ports.protocol" where self == .service: return ["TCP", "UDP", "SCTP"]
        case "podSpec.restartPolicy": return self == .deployment ? ["Always"] : ["Always", "OnFailure", "Never"]
        case "spec.type" where self == .service: return ["ClusterIP", "NodePort", "LoadBalancer", "ExternalName"]
        case "spec.strategy.type" where self == .deployment: return ["RollingUpdate", "Recreate"]
        case "spec.paused", "immutable": return ["true", "false"]
        case let value where value.hasSuffix("Probe.httpGet.scheme"): return ["HTTP", "HTTPS"]
        default: return []
        }
    }

    func reference(at path: String) -> Self? {
        switch canonical(path) {
        case "container.envFrom.configMapRef.name", "container.env.valueFrom.configMapKeyRef.name",
             "podSpec.volumes.configMap.name": return .configMap
        case "container.envFrom.secretRef.name", "container.env.valueFrom.secretKeyRef.name",
             "podSpec.imagePullSecrets.name", "podSpec.volumes.secret.secretName": return .secret
        default: return nil
        }
    }

    func numericRange(at path: String) -> ClosedRange<Int>? {
        switch canonical(path) {
        case let value where self == .deployment && ["spec.replicas", "spec.revisionHistoryLimit"].contains(value): return 0...Int(Int32.max)
        case "container.ports.containerPort": return 1...65535
        case "spec.ports.port" where self == .service: return 1...65535
        default: return nil
        }
    }

    func description(of key: String) -> (String, String) {
        switch key {
        case "replicas" where self == .deployment: return ("Int32", studioText("期望的 Pod 副本数"))
        case "revisionHistoryLimit": return ("Int32", studioText("保留的旧 ReplicaSet 数量"))
        case "imagePullPolicy": return ("String", studioText("拉取容器镜像的策略"))
        case "readinessProbe": return ("Probe", studioText("检测容器是否可以接收流量"))
        case "livenessProbe": return ("Probe", studioText("检测是否需要重启容器"))
        case "startupProbe": return ("Probe", studioText("检测容器是否已启动"))
        case "containerPort", "nodePort", "port": return ("Int32", studioText("有效端口范围为 1–65535"))
        case "containers", "initContainers", "env", "envFrom", "ports", "volumes", "patches", "images", "volumeMounts":
            return ("Array", rawValue)
        case "spec", "metadata", "labels", "selector", "template", "annotations": return ("Object", rawValue)
        case "apiVersion", "kind", "namespace", "name", "image": return ("String", rawValue)
        default: return (studioText("字段"), rawValue)
        }
    }
}

/// A partial word often makes the entire document unparsable. Only scan
/// indentation, block keys and boundaries here. Precise edits and checks use
/// the parser's locations once the user pauses.
private struct ProjectCursor {
    private struct Parent {
        let indent: Int
        let name: String?
        let line: Int
        let block: Bool
    }

    let range: NSRange
    let prefix: String
    let indent: Int
    let newline: String
    let hasColon: Bool
    let isValue: Bool
    let quote: String
    let inComment: Bool
    let path: String
    var api = ""
    var kind = ""
    var namespace = ""
    var siblings = Set<String>()
    var used = Set<String>()

    /// Limit synchronous work even when the user pastes a generated manifest.
    init?(_ source: String, offset: Int) {
        guard source.utf8.count <= 256 * 1024 else { return nil }
        let text = source as NSString
        guard offset >= 0, offset <= text.length else { return nil }
        let lines = YAMLSourceLines(text)
        guard lines.starts.count < 6000 else { return nil }
        let current = lines.number(at: offset) - 1
        var stack = [Parent]()
        var existing = [Int: Set<String>]()
        var scope = -1
        var found: (range: NSRange, prefix: String, indent: Int, colon: Bool, value: Bool, quote: String, comment: Bool, path: String)?
        for (i, start) in lines.starts.enumerated() {
            var end = i + 1 < lines.starts.count ? lines.starts[i + 1] : text.length
            while end > start, [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
            var body = start
            while body < end, text.character(at: body) == 32 { body += 1 }
            if body == end || text.character(at: body) == 35 {
                if i != current { continue }
                if body != end { return nil }
            }
            if body == start, end - start >= 3 {
                let marker = text.substring(with: NSRange(location: start, length: 3))
                if (marker == "---" || marker == "...") && (end - start == 3 || text.character(at: start + 3) == 32) {
                    if current == i { return nil }
                    if current < i { break }
                    stack.removeAll()
                    existing.removeAll()
                    api = ""
                    kind = ""
                    namespace = ""
                    used.removeAll()
                    continue
                }
            }
            let dash = body < end && text.character(at: body) == 45 && (body + 1 == end || text.character(at: body + 1) == 32)
            let dashIndent = body - start
            if dash {
                body += 1
                while body < end, text.character(at: body) == 32 { body += 1 }
            }
            let depth = body - start
            // A dash may align with the owning key. A sibling dash replaces
            // the previous item while preserving the enclosing sequence.
            while let parent = stack.last, dash
                    ? parent.indent > dashIndent || (parent.indent == dashIndent && parent.name == nil)
                    : parent.indent >= depth { stack.removeLast() }
            if stack.last?.block == true {
                if i == current { return nil }
                continue
            }
            if dash { stack.append(Parent(indent: dashIndent, name: nil, line: i, block: false)) }
            if stack.count > 80 { return nil }
            var stop = end
            var keyEnd: Int?
            var cursor = body
            var quoted: unichar = 0
            while cursor < end {
                let c = text.character(at: cursor)
                if quoted != 0 {
                    if c == quoted { quoted = 0 }
                    else if c == 92 && quoted == 34 { cursor += 1 }
                } else if c == 34 || c == 39 {
                    quoted = c
                } else if c == 35 && (cursor == body || text.character(at: cursor - 1) == 32) {
                    stop = cursor
                    break
                } else if c == 58, keyEnd == nil, cursor + 1 == end || text.character(at: cursor + 1) == 32 {
                    keyEnd = cursor
                }
                cursor += 1
            }
            let key = keyEnd.map { text.substring(with: NSRange(location: body, length: $0 - body)).trimmingCharacters(in: .whitespaces) }
            let parent = stack.last?.line ?? -1
            var first = keyEnd.map { $0 + 1 } ?? body
            while first < stop, text.character(at: first) == 32 { first += 1 }
            let comment = stop < end
            while stop > first, text.character(at: stop - 1) == 32 { stop -= 1 }
            let raw = text.substring(with: NSRange(location: first, length: stop - first))
            let quote = raw.first == "'" || raw.first == "\"" ? String(raw.prefix(1)) : ""
            let value = quote.isEmpty ? raw : String(raw.dropFirst().dropLast(raw.count > 1 && raw.hasSuffix(quote) ? 1 : 0))
            if stack.isEmpty {
                if key == "apiVersion" { api = value }
                if key == "kind" { kind = value }
                if key == "metadata", raw.first == "{",
                   let match = raw.range(of: #"(?:^|[,{])\s*namespace\s*:\s*['"]?[a-z0-9.-]+"#, options: .regularExpression) {
                    namespace = String(raw[match].split(separator: ":").last ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
                }
            } else if stack.count == 1, stack.last?.name == "metadata", key == "namespace" { namespace = value }
            if i == current {
                guard offset >= body && offset <= stop else { return nil }
                let fieldPath = stack.compactMap(\.name)
                let scalarItem = dash && ["resources", "bases", "components", "patchesStrategicMerge"].contains(fieldPath.first ?? "")
                let isValue = scalarItem || (keyEnd.map { offset > $0 } ?? false)
                let tokenStart = isValue ? first : body
                let tokenEnd = isValue ? stop : keyEnd ?? stop
                guard offset >= tokenStart && offset <= tokenEnd else { return nil }
                let token = text.substring(with: NSRange(location: tokenStart, length: tokenEnd - tokenStart))
                if !isValue && !token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) { return nil }
                if isValue && (token.hasPrefix("{") || token.hasPrefix("[") || token.hasPrefix("|") || token.hasPrefix(">")) { return nil }
                var prefix = text.substring(with: NSRange(location: tokenStart, length: offset - tokenStart))
                if isValue && !quote.isEmpty { prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: quote)) }
                let components = isValue ? fieldPath + [key].compactMap({ $0 }) : fieldPath
                found = (NSRange(location: tokenStart, length: tokenEnd - tokenStart), prefix, depth, key != nil,
                         isValue, isValue ? quote : "", comment, components.joined(separator: "."))
                scope = parent
            } else {
                if let key { existing[parent, default: []].insert(key) }
                let owner = stack.first?.name ?? ""
                if !value.isEmpty, (dash && ProjectReference.Role(owner) != nil) ||
                    (key == "path" && ["patches", "patchesJson6902"].contains(owner)) {
                    used.insert(value)
                }
            }
            if let key, raw.isEmpty || raw.hasPrefix("|") || raw.hasPrefix(">") {
                stack.append(Parent(indent: depth, name: key, line: i, block: !raw.isEmpty))
            }
        }
        guard let found else { return nil }
        range = found.range
        prefix = found.prefix
        indent = found.indent
        hasColon = found.colon
        isValue = found.value
        quote = found.quote
        inComment = found.comment
        path = found.path
        siblings = existing[scope] ?? []
        newline = source.utf8.contains(13) ? "\r\n" : "\n"
    }

    func suggestion(_ title: String, _ type: String, _ detail: String, text: String? = nil,
                    placeholders: [NSRange] = []) -> ProjectSuggestion {
        let replacement = text ?? quote + title + quote
        let end = NSRange(location: range.location + replacement.utf16.count, length: 0)
        return ProjectSuggestion(title: title, type: type, detail: detail,
                                 edit: YAMLTextEdit(range: range, replacement: replacement, selection: placeholders.first ?? end),
                                 placeholders: placeholders)
    }

    func probe(_ key: String, http: Bool) -> ProjectSuggestion {
        let pad = String(repeating: " ", count: indent)
        let method = http ? "httpGet" : "tcpSocket"
        var snippet = key + ":" + newline + pad + "  " + method + ":"
        var stops = [NSRange]()
        for field in http ? ["path", "port"] : ["port"] {
            snippet += newline + pad + "    " + field + ": "
            stops.append(NSRange(location: range.location + snippet.utf16.count, length: 0))
        }
        return suggestion(key + (http ? " · HTTP" : " · TCP"), studioText("片段"), snippet, text: snippet, placeholders: stops)
    }
}

extension ProjectAnalysis {
    func suggestions(source: String, path: String, offset: Int, manual: Bool) -> [ProjectSuggestion] {
        guard !path.lowercased().hasSuffix(".json"), let cursor = ProjectCursor(source, offset: offset) else { return [] }
        let schema = ProjectSchema.matching(kind: cursor.kind, api: cursor.api, path: path)
        let prefix = cursor.prefix.lowercased()
        func matches(_ title: String) -> Bool { title.lowercased().hasPrefix(prefix) }
        var suggestions = [ProjectSuggestion]()
        if !cursor.isValue {
            guard manual || !prefix.isEmpty else { return [] }
            let keys: [String]
            if let schema {
                keys = schema.keys(at: cursor.path)
            } else if cursor.path.isEmpty && (cursor.kind.isEmpty || manual) {
                keys = ["apiVersion", "kind", "metadata"]
            } else { return [] }
            for key in keys where matches(key) && !cursor.siblings.contains(key) {
                let (type, detail) = schema?.description(of: key) ?? ("YAML", "Kubernetes")
                let label = schema.map { detail + " · " + $0.version } ?? detail
                suggestions.append(cursor.suggestion(key, type, label, text: cursor.hasColon ? key : key + ": "))
                if key.hasSuffix("Probe"), !cursor.hasColon, !cursor.inComment {
                    suggestions += [cursor.probe(key, http: true), cursor.probe(key, http: false)]
                }
            }
        } else if let schema, let kind = schema.reference(at: cursor.path) {
            for object in objects where object.kind == kind && matches(object.name) {
                if !cursor.namespace.isEmpty && !object.namespace.isEmpty && cursor.namespace != object.namespace { continue }
                let detail = (object.namespace.isEmpty ? "" : object.namespace + " · ") + object.path
                suggestions.append(cursor.suggestion(object.name, kind.rawValue, detail))
                if suggestions.count == 64 { break }
            }
        } else if schema?.isKustomize == true, let role = ProjectReference.Role(cursor.path) {
            for relative in pathsForCompletion(from: path, role: role, excluding: cursor.used, prefix: prefix) {
                var text = relative
                if cursor.quote == "'" { text = "'" + relative.replacingOccurrences(of: "'", with: "''") + "'" }
                else if !cursor.quote.isEmpty || relative.rangeOfCharacter(from: CharacterSet(charactersIn: " #[]{}!*&,'\"\\%@")) != nil {
                    guard let encoded = try? JSONEncoder().encode(relative) else { continue }
                    text = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
                }
                suggestions.append(cursor.suggestion(relative, studioText("路径"), path, text: text))
            }
        } else {
            var values = schema?.values(at: cursor.path) ?? []
            if schema == nil && cursor.path == "kind" {
                values = ProjectSchema.allCases.filter { cursor.api.isEmpty || $0.version == cursor.api }.map(\.rawValue)
            }
            if schema == nil && cursor.path == "apiVersion", cursor.kind.isEmpty { values = ["apps/v1", "v1", ProjectSchema.kustomization.version] }
            for value in values where matches(value) {
                suggestions.append(cursor.suggestion(value, "enum", cursor.path + " · " + (schema?.version ?? "Kubernetes")))
            }
        }
        return suggestions
    }
}
