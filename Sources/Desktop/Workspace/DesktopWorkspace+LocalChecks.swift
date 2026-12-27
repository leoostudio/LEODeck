import Foundation

extension IngressConfiguration {
    enum Match: Equatable {
        case invalid, fallback
        case candidates([Rule], uncertain: Bool)
    }

    /// Match against this draft only. Controller-specific rules can override a prefix,
    /// so never discard them or claim a unique match when one is present.
    func preview(host input: String, path: String) -> Match {
        let host = input.trimmed.lowercased()
        guard !host.isEmpty, !host.contains("*"), !host.contains("/"), !host.contains(":"),
              !host.contains(where: \.isWhitespace), path.hasPrefix("/"),
              !path.contains("?"), !path.contains("#") else { return .invalid }
        var unknown = [Rule]()
        var matches = [Rule]()
        for rule in rules {
            let pattern = rule.host.lowercased()
            let wildcard = pattern.hasPrefix("*.") && host.firstIndex(of: ".").map { host[$0...] == pattern.dropFirst() } == true
            guard pattern.isEmpty || pattern == host || wildcard else { continue }
            switch rule.pathType {
            case "Exact":
                if path == rule.path { matches.append(rule) }
            case "Prefix" where rule.path.hasPrefix("/"):
                let p = rule.path.hasSuffix("/") ? String(rule.path.dropLast()) : rule.path
                if path == p || path.hasPrefix(p + "/") { matches.append(rule) }
            default: unknown.append(rule)
            }
        }
        let longest = matches.map { $0.path.utf8.count }.max()
        matches = matches.filter { $0.path.utf8.count == longest }
        if matches.contains(where: { $0.pathType == "Exact" }) { matches.removeAll { $0.pathType != "Exact" } }
        if unknown.isEmpty && matches.isEmpty { return .fallback }
        return .candidates(matches + unknown, uncertain: !unknown.isEmpty || matches.count != 1 || matches.first?.backend == nil)
    }
}

/// Structural information only. No variable values, configuration keys or Secret payloads.
struct DesktopPodConnections: Sendable {
    struct Port: Sendable {
        let container: String
        let name: String?
        let number: Int
        let transport: String
    }
    struct Use: Sendable {
        let kind: DesktopResourceKind
        let resource: String
        let location: String
        let optional: Bool
        var title: String { location + (optional ? " · optional" : "") }
    }
    var ports = [Port]()
    var uses = [Use]()

    init(_ spec: [String: Any] = [:]) {
        typealias Item = [String: Any]
        func add(_ kind: DesktopResourceKind, _ raw: Any?, _ location: String, field: String = "name") {
            guard let entry = raw as? Item, let name = entry[field] as? String, !name.isEmpty else { return }
            uses.append(.init(kind: kind, resource: name, location: location, optional: entry["optional"] as? Bool == true))
        }
        for item in spec["imagePullSecrets"] as? [Item] ?? [] { add(.secrets, item, "imagePullSecrets") }
        let volumes = spec["volumes"] as? [Item] ?? []
        for group in ["containers", "initContainers", "ephemeralContainers"] {
            for container in spec[group] as? [Item] ?? [] {
                let name = container["name"] as? String ?? "—"
                let prefix = group + "/" + name + " · "
                if group == "containers" {
                    for port in container["ports"] as? [Item] ?? [] {
                        guard let n = port["containerPort"] as? Int else { continue }
                        ports.append(.init(container: name, name: port["name"] as? String,
                                           number: n, transport: port["protocol"] as? String ?? "TCP"))
                    }
                }
                for (index, item) in (container["envFrom"] as? [Item] ?? []).enumerated() {
                    let place = prefix + "envFrom[\(index)]"
                    add(.configmaps, item["configMapRef"], place)
                    add(.secrets, item["secretRef"], place)
                }
                for (index, item) in (container["env"] as? [Item] ?? []).enumerated() {
                    let value = item["valueFrom"] as? Item
                    let place = prefix + "env[\(index)]"
                    add(.configmaps, value?["configMapKeyRef"], place)
                    add(.secrets, value?["secretKeyRef"], place)
                }
                for mount in container["volumeMounts"] as? [Item] ?? [] {
                    guard let volume = volumes.first(where: { $0["name"] as? String == mount["name"] as? String }) else { continue }
                    let sub = mount["subPath"] != nil || mount["subPathExpr"] != nil
                    let place = prefix + (sub ? "subPath · " : "volume · ") + (mount["mountPath"] as? String ?? "—")
                    add(.persistentvolumeclaims, volume["persistentVolumeClaim"], place, field: "claimName")
                    add(.configmaps, volume["configMap"], place)
                    add(.secrets, volume["secret"], place, field: "secretName")
                    let projected = volume["projected"] as? Item
                    for source in projected?["sources"] as? [Item] ?? [] {
                        add(.configmaps, source["configMap"], place)
                        add(.secrets, source["secret"], place)
                    }
                }
            }
        }
    }

    func usage(of ref: DesktopResourceReference) -> [String] {
        uses.filter { $0.kind == ref.kind && $0.resource == ref.name }.map(\.title)
    }

    func destinations(for port: DesktopServiceDetails.Port) -> [String] {
        ports.filter { candidate in
            candidate.transport == port.protocolName &&
                (Int(port.target).map { $0 == candidate.number } ?? (candidate.name == port.target))
        }.map { $0.container + ":" + String($0.number) + "/" + $0.transport }
    }
}

extension DesktopWorkspace {
    func recentRows(_ kind: DesktopResourceKind, namespace name: String) -> [DesktopResourceRow]? {
        guard let connection, showsResource(kind), namespace.contains(name), inventoryAccess.authenticationIssue == nil,
              let snapshot = cachedResources(kind, in: connection, namespace: .named(name)),
              snapshot.revision == revision, snapshot.isRecent(within: .seconds(30)) else { return nil }
        return snapshot.value.filter { $0.namespace == name && $0.reference.kind == kind }
    }
}

extension DesktopPodConnections {
    static func summary(_ source: DesktopResourceReference, among pods: [DesktopResourceRow]) -> [String] {
        let uses = pods.filter { $0.reference.kind == .pods && $0.namespace == source.namespace }
            .flatMap { pod in pod.connections.usage(of: source).map { "Pod/" + pod.name + " · " + $0 } }.sorted()
        var result = Array(uses.prefix(20))
        if uses.count > 20 { result.append(studioText("另有 \(uses.count - 20) 项")) }
        return result
    }
}

extension DesktopWorkspace {
    func configurationChecks(_ ref: DesktopResourceReference) -> [String] {
        var lines = [studioText("同名变量按 envFrom 顺序覆盖，显式 env 优先。核对实际生效值时请使用新实例。"),
                     studioText("subPath 挂载不会自动更新。其他卷仍需核对同步时间和应用重载。")]
        if ref.kind == .secrets {
            if let ingresses = recentRows(.ingresses, namespace: ref.namespace) {
                lines += ingresses.filter { $0.ingress?.tls.contains { $0.secretName == ref.name } == true }
                    .map { "TLS · Ingress/" + $0.name }
            } else { lines.append(studioText("TLS 引用未核实")) }
            lines.append(studioText("拉取凭据需在重新拉取时验证。外部控制器的引用未知。"))
        }
        return lines
    }

    func editorChecks(_ ref: DesktopResourceReference) -> [String] {
        guard shows(.aiAssistant), ref == inspectedResource, !changingContext else { return [] }
        let usage = recentRows(.pods, namespace: ref.namespace).map { DesktopPodConnections.summary(ref, among: $0) } ?? []
        return (usage.isEmpty ? [studioText("当前可见数据不足以确认使用方。")] : usage) + configurationChecks(ref)
    }

    func serviceChecks(_ row: DesktopResourceRow) -> [String] {
        let ref = row.reference
        let ports = row.service?.ports ?? []
        var lines = ports.map { "\($0.name ?? "–") · \($0.number) → \($0.target) / \($0.protocolName)" }
        guard !row.serviceSelector.isEmpty, let pods = recentRows(.pods, namespace: ref.namespace) else {
            return lines + [studioText("未核对后端 Pod 的端口声明。")]
        }
        let selected = pods.filter { pod in row.serviceSelector.allSatisfy { pod.labels[$0.key] == $0.value } }
        lines.append(studioText("选择器匹配 \(selected.count) 个可见 Pod，仍需核对实际端点。"))
        for pod in selected.prefix(10) {
            for port in ports.prefix(8) {
                let destinations = pod.connections.destinations(for: port)
                let result = destinations.isEmpty ? studioText("没有匹配的端口声明") : destinations.joined(separator: ", ")
                lines.append("Pod/\(pod.name) · \(port.number)/\(port.protocolName) → \(result)")
            }
        }
        if selected.count > 10 || ports.count > 8 { lines.append(studioText("仅展示前 10 个 Pod 和前 8 个端口。")) }
        return lines
    }
}


/// Only fixed categories and parsed timestamps can leave the log pane.
struct DesktopLogSummary {
    static func pattern(_ line: String) -> String {
        let sample = line.prefix(2048).lowercased()
        if sample.contains("timed out") || sample.contains("timeout") || sample.contains("deadline exceeded") { return "Timeout" }
        if sample.contains("connection refused") { return "Connection refused" }
        if sample.contains("permission denied") || sample.contains("forbidden") { return "Permission denied" }
        if sample.contains("out of memory") || sample.contains("oomkilled") { return "OOM" }
        return "Error"
    }

    static func date(_ line: String) -> Date? {
        let token = line.prefix(40).prefix { !$0.isWhitespace }
        guard token.count >= 20, token.contains("T") else { return nil }
        return DesktopCronJobTiming.timestamp(String(token))
    }

    let errors: Int
    let window: String

    init(_ text: String) {
        var count = 0
        var first, last: Date?
        for item in text.split(separator: "\n") {
            let line = String(item)
            if let time = Self.date(line) {
                first = min(first ?? time, time)
                last = max(last ?? time, time)
            }
            if PodLogStyle.parse(line as NSString, needsMarker: false)?.level == .error { count += 1 }
        }
        errors = count
        if let first, let last { window = first.formatted() + " → " + last.formatted() }
        else { window = studioText("片段缺少可识别的时间戳") }
    }
}

enum DesktopChangeChecklist {
    static func paths(_ paths: [String]) -> [String] {
        let priority = ["selector", "template", "immutable", "volumes", "serviceName", "host", "claimName",
                        "envFrom", "secretKeyRef", "configMapKeyRef", "volumeClaimTemplates"]
        let sorted = paths.sorted { a, b in
            let left = priority.contains { a.contains($0) }
            let right = priority.contains { b.contains($0) }
            return left != right ? left : a < b
        }
        var result = Array(sorted.prefix(12))
        if paths.count > 12 { result.append(studioText("另有 \(paths.count - 12) 项")) }
        return result
    }
}

extension DesktopChangeChecklist {
    /// Only compare structural paths from a non-Secret duplicate. Do not render values.
    static func compareCopy(_ original: String, _ draft: String) async throws -> [String] {
        func structure(_ yaml: String) async throws -> (String, [String: Data]) {
            let docs = try await ConfigurationYAMLParser.manifests(yaml)
            guard docs.count == 1, let data = docs.first?.data,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = object["kind"] as? String, kind != "Secret", let api = object["apiVersion"] as? String
            else { throw ConfigurationFailure.invalidYAML }
            var values = [String: Data]()
            let references: Set<String> = ["host", "serviceName", "claimName", "secretName", "serviceAccountName",
                                           "configMapRef", "secretRef", "secretKeyRef", "configMapKeyRef", "service",
                                           "volumeClaimTemplates", "persistentVolumeClaim", "configMap", "volumeMounts",
                                           "volumes", "imagePullSecrets"]
            func visit(_ node: Any, _ path: String) throws {
                try Task.checkCancellation()
                if let list = node as? [Any] {
                    for (i, value) in list.enumerated() { try visit(value, path + "[\(i)]") }
                } else if let dictionary = node as? [String: Any] {
                    for (key, value) in dictionary {
                        let field = path + "." + key
                        if references.contains(key) || path.hasSuffix(".selector") || path.hasSuffix(".matchLabels") {
                            values[field] = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
                        }
                        try visit(value, field)
                    }
                }
            }
            if let spec = object["spec"] { try visit(spec, "spec") }
            return (api + "/" + kind, values)
        }
        let (type, before) = try await structure(original)
        let (target, after) = try await structure(draft)
        guard type == target else { throw ConfigurationFailure.invalidYAML }
        let keys = Set(before.keys).union(after.keys)
        let rows = keys.map { key -> String in
            let state = before[key] == after[key] ? studioText("沿用") : before[key] == nil ? studioText("新增")
                : after[key] == nil ? studioText("已移除") : studioText("已修改")
            return state + " · " + key
        }
        return rows.isEmpty ? [] : [studioText("与生成副本时的清单对照，仅显示字段路径。")] + paths(rows)
    }
}
