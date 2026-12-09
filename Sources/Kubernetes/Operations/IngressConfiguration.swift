import Foundation

struct IngressConfiguration: Sendable {
    static let apiVersion = "networking.k8s.io/v1"
    static let editableFields = ["ingressClassName", "rules", "tls", "defaultBackend"]

    enum Backend: Equatable, Sendable {
        enum Port: Equatable, Sendable {
            case number(Int)
            case name(String)

            var text: String {
                switch self {
                case .number(let port): String(port)
                case .name(let port): port
                }
            }

            init(input: String) throws {
                let value = input.trimmed
                if let number = Int(value), (1...65535).contains(number) {
                    self = .number(number)
                } else if value.count <= 15, KubernetesResourceKind.validNamespace(value),
                          value.range(of: "[a-z]", options: .regularExpression) != nil, !value.contains("--") {
                    self = .name(value)
                } else {
                    throw DesktopReadError(studioText("请输入 1–65535 之间的端口号或有效的 Service 端口名。"))
                }
            }
        }

        case service(name: String, port: Port?)
        case resource(apiGroup: String?, kind: String, name: String)

        init?(object: [String: Any]?) {
            guard let object else { return nil }
            if let resource = object["resource"] as? [String: Any],
               let name = resource["name"] as? String, let kind = resource["kind"] as? String {
                self = .resource(apiGroup: resource["apiGroup"] as? String, kind: kind, name: name)
            } else if let service = object["service"] as? [String: Any], let name = service["name"] as? String {
                let port = service["port"] as? [String: Any]
                let number = (port?["number"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                let portName = (port?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                self = .service(name: name, port: number.map(Port.number) ?? portName.map(Port.name))
            } else if let name = object["serviceName"] as? String {
                let port = (object["servicePort"] as? Int).map(Port.number)
                    ?? (object["servicePort"] as? String).map(Port.name)
                self = .service(name: name, port: port)
            } else {
                return nil
            }
        }

        static func service(name: String, port: String) throws -> Self {
            // API servers with RelaxedServiceNameValidation can accept a leading digit.
            guard KubernetesResourceKind.validNamespace(name.trimmed) else {
                throw DesktopReadError(studioText("请输入同命名空间中的 Service 名称。"))
            }
            return try .service(name: name.trimmed, port: Port(input: port))
        }

        var serviceName: String? {
            if case .service(let name, _) = self { return name }
            return nil
        }

        var port: Port? {
            if case .service(_, let port) = self { return port }
            return nil
        }

        var title: String {
            switch self {
            case .service(let name, let port): port.map { name + ":" + $0.text } ?? name
            case .resource(_, let kind, let name): kind + "/" + name
            }
        }

        fileprivate func updatedObject(_ original: [String: Any]?) -> [String: Any] {
            var result = original ?? [:]
            switch self {
            case .service(let name, let port):
                var service = result["service"] as? [String: Any] ?? [:]
                var fields = service["port"] as? [String: Any] ?? [:]
                fields["number"] = nil
                fields["name"] = nil
                switch port {
                case .number(let number): fields["number"] = number
                case .name(let name): fields["name"] = name
                case nil: break
                }
                service["name"] = name
                service["port"] = fields
                result["service"] = service
                result["resource"] = nil
            case .resource(let apiGroup, let kind, let name):
                var resource = result["resource"] as? [String: Any] ?? [:]
                resource["apiGroup"] = apiGroup
                resource["kind"] = kind
                resource["name"] = name
                result["resource"] = resource
                result["service"] = nil
            }
            return result
        }
    }

    enum PathType: String, CaseIterable, Sendable {
        case prefix = "Prefix"
        case exact = "Exact"
        case implementationSpecific = "ImplementationSpecific"
    }

    struct Rule: Identifiable, Equatable, Sendable {
        struct ID: Hashable, Sendable {
            let rule: Int
            let path: Int
        }

        let id: ID
        let host: String
        let path: String
        let pathType: String
        let backend: Backend?

        var hostTitle: String { Self.title(for: host) }
        var pathTitle: String { path.isEmpty ? studioText("未指定路径") : path }
        var address: String { (host.isEmpty ? "*" : host) + path }

        static func title(for host: String) -> String { host.isEmpty ? studioText("任意 Host") : host }
    }

    struct TLSBinding: Identifiable, Equatable, Sendable {
        let id: Int
        let hosts: [String]
        let secretName: String?

        var hostTitle: String { hosts.isEmpty ? studioText("控制器默认 Host") : hosts.joined(separator: ", ") }
        var secretTitle: String { secretName ?? studioText("未指定 Secret") }
    }

    struct HostGroup: Identifiable {
        let id: String
        let rules: [Rule]
    }

    struct Change: Identifiable, Sendable {
        let id: String
        let title: String
        let removed: [String]
        let added: [String]
    }

    let className: String?
    let defaultBackend: Backend?
    let tls: [TLSBinding]
    let rules: [Rule]

    init(spec: [String: Any]) {
        className = (spec["ingressClassName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        defaultBackend = Backend(object: (spec["defaultBackend"] ?? spec["backend"]) as? [String: Any])
        tls = Self.entries(in: spec, key: "tls").enumerated().map { index, entry in
            TLSBinding(id: index, hosts: entry["hosts"] as? [String] ?? [],
                       secretName: (entry["secretName"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        rules = Self.entries(in: spec, key: "rules").enumerated().flatMap { ruleIndex, rule in
            let http = rule["http"] as? [String: Any] ?? [:]
            return Self.entries(in: http, key: "paths").enumerated().map { pathIndex, path in
                Rule(id: .init(rule: ruleIndex, path: pathIndex), host: rule["host"] as? String ?? "",
                     path: path["path"] as? String ?? "",
                     pathType: path["pathType"] as? String ?? PathType.implementationSpecific.rawValue,
                     backend: Backend(object: path["backend"] as? [String: Any]))
            }
        }
    }

    func bindings(for host: String) -> [TLSBinding] {
        guard !host.isEmpty else { return [] }
        return tls.filter { binding in
            binding.hosts.contains { pattern in
                if pattern == host { return true }
                guard pattern.hasPrefix("*."), !host.hasPrefix("*."), let dot = host.firstIndex(of: ".") else { return false }
                return pattern.dropFirst() == host[dot...]
            }
        }
    }

    static func grouped(_ rules: [Rule]) -> [HostGroup] {
        let byHost = Dictionary(grouping: rules, by: \.host)
        var seen: Set<String> = []
        return rules.compactMap { rule in
            guard seen.insert(rule.host).inserted, let matches = byHost[rule.host] else { return nil }
            return HostGroup(id: rule.host, rules: matches)
        }
    }

    func changes(from previous: Self) -> [Change] {
        func delta(_ id: String, _ title: String, _ before: [String], _ after: [String]) -> Change? {
            let difference = after.difference(from: before)
            guard !difference.isEmpty else { return nil }
            let removed: [String] = difference.removals.reversed().compactMap {
                if case .remove(_, let value, _) = $0 { return value }
                return nil
            }
            let added: [String] = difference.insertions.compactMap {
                if case .insert(_, let value, _) = $0 { return value }
                return nil
            }
            return Change(id: id, title: title, removed: removed, added: added)
        }
        func routes(_ value: Self) -> [String] {
            value.rules.map {
                "\($0.hostTitle)  \($0.pathTitle)  ·  \($0.pathType)  →  \($0.backend?.title ?? studioText("未配置后端"))"
            }
        }
        func bindings(_ value: Self) -> [String] {
            value.tls.map { "\($0.hostTitle)  →  \($0.secretTitle)" }
        }
        return [
            delta("ingressClassName", "IngressClass", [previous.className].compactMap { $0 }, [className].compactMap { $0 }),
            delta("rules", studioText("路由规则"), routes(previous), routes(self)),
            delta("tls", studioText("TLS 绑定"), bindings(previous), bindings(self)),
            delta("defaultBackend", studioText("默认后端"), [previous.defaultBackend?.title].compactMap { $0 },
                  [defaultBackend?.title].compactMap { $0 })
        ].compactMap { $0 }
    }

    fileprivate static func entries(in object: [String: Any], key: String) -> [[String: Any]] {
        object[key] as? [[String: Any]] ?? []
    }
}

enum IngressEditFocus: Sendable {
    case newRule, rule(IngressConfiguration.Rule)
    case controller, newTLS, tls(IngressConfiguration.TLSBinding)
}

struct IngressDraft: Sendable {
    typealias Rule = IngressConfiguration.Rule
    typealias PathType = IngressConfiguration.PathType
    typealias Backend = IngressConfiguration.Backend
    typealias TLSBinding = IngressConfiguration.TLSBinding

    let original: Data
    private(set) var document: Data
    private(set) var configuration: IngressConfiguration

    var changed: Bool { original != document }

    init(original: Data) throws {
        let object = try Self.object(original)
        guard object["apiVersion"] as? String == IngressConfiguration.apiVersion,
              object["kind"] as? String == "Ingress" else {
            throw DesktopReadError(studioText("表单编辑需要 networking.k8s.io/v1。请使用 YAML 编辑此 Ingress。"))
        }
        self.original = original
        document = original
        configuration = IngressConfiguration(spec: object["spec"] as? [String: Any] ?? [:])
    }

    mutating func setRule(_ existing: Rule?, host: String, path: String, type: PathType, backend: Backend) throws {
        if let existing, !configuration.rules.contains(existing) { throw ResourceMutationFailure.conflict }
        let host = host.trimmed
        let path = path.trimmed
        if existing?.host != host, !host.isEmpty { try Self.validateHost(host) }
        if existing?.path != path || existing?.pathType != type.rawValue {
            guard path.hasPrefix("/") || (path.isEmpty && type == .implementationSpecific) else {
                throw DesktopReadError(studioText("路径必须以 / 开头。ImplementationSpecific 可以留空。"))
            }
        }
        if let existing, existing.host == host, existing.path == path, existing.pathType == type.rawValue,
           existing.backend == backend { return }
        if existing?.host != host || existing?.path != path || existing?.pathType != type.rawValue {
            guard !configuration.rules.contains(where: {
                $0.id != existing?.id && $0.host == host && $0.path == path && $0.pathType == type.rawValue
            }) else { throw DesktopReadError(studioText("已存在 Host、路径和匹配方式相同的规则。")) }
        }

        try update { spec in
            var groups = IngressConfiguration.entries(in: spec, key: "rules")
            var entry: [String: Any] = [:]
            if let existing {
                let position = existing.id
                var http = groups[position.rule]["http"] as? [String: Any] ?? [:]
                var paths = IngressConfiguration.entries(in: http, key: "paths")
                entry = paths[position.path]
                Self.updatePath(&entry, existing: existing, path: path, type: type, backend: backend)
                if existing.host == host || paths.count == 1 {
                    paths[position.path] = entry
                    http["paths"] = paths
                    groups[position.rule]["http"] = http
                    if existing.host != host { groups[position.rule]["host"] = host.isEmpty ? nil : host }
                    spec["rules"] = groups
                    return
                }
                paths.remove(at: position.path)
                Self.store(paths, http: http, at: position.rule, in: &groups)
            } else {
                Self.updatePath(&entry, existing: nil, path: path, type: type, backend: backend)
            }
            if let index = groups.firstIndex(where: {
                ($0["host"] as? String ?? "") == host && $0["http"] is [String: Any]
            }) {
                var http = groups[index]["http"] as? [String: Any] ?? [:]
                http["paths"] = IngressConfiguration.entries(in: http, key: "paths") + [entry]
                groups[index]["http"] = http
            } else {
                var group: [String: Any] = ["http": ["paths": [entry]]]
                if !host.isEmpty { group["host"] = host }
                groups.append(group)
            }
            spec["rules"] = groups
        }
    }

    mutating func removeRule(_ rule: Rule) throws {
        guard configuration.rules.contains(rule) else { throw ResourceMutationFailure.conflict }
        try update { spec in
            var groups = IngressConfiguration.entries(in: spec, key: "rules")
            let index = rule.id.rule
            let http = groups[index]["http"] as? [String: Any] ?? [:]
            var paths = IngressConfiguration.entries(in: http, key: "paths")
            paths.remove(at: rule.id.path)
            Self.store(paths, http: http, at: index, in: &groups)
            spec["rules"] = groups.isEmpty ? nil : groups
        }
    }

    mutating func setTLS(_ existing: TLSBinding?, hosts: [String], secret: String) throws {
        if let existing, !configuration.tls.contains(existing) { throw ResourceMutationFailure.conflict }
        let secret = secret.trimmed
        let hosts = hosts.map(\.trimmed).filter { !$0.isEmpty }
        if existing?.hosts == hosts, (existing?.secretName ?? "") == secret { return }
        let newHosts = Set(hosts).subtracting(existing?.hosts ?? [])
        for host in newHosts.sorted() {
            try Self.validateHost(host)
            if configuration.tls.contains(where: { $0.id != existing?.id && $0.hosts.contains(host) }) {
                throw DesktopReadError(studioText("Host \(host) 已有 TLS 绑定。"))
            }
        }
        if existing?.hosts != hosts, Set(hosts).count != hosts.count {
            throw DesktopReadError(studioText("TLS 绑定中的 Host 不能重复。"))
        }
        if !secret.isEmpty, existing?.secretName != secret, !Self.validDNS(secret) {
            throw DesktopReadError(studioText("请输入有效的 TLS Secret 名称。"))
        }
        try update { spec in
            var bindings = IngressConfiguration.entries(in: spec, key: "tls")
            var fields: [String: Any] = [:]
            if let existing {
                fields = bindings[existing.id]
            }
            if existing?.hosts != hosts { fields["hosts"] = hosts.isEmpty ? nil : hosts }
            if (existing?.secretName ?? "") != secret { fields["secretName"] = secret.isEmpty ? nil : secret }
            if let existing { bindings[existing.id] = fields }
            else { bindings.append(fields) }
            spec["tls"] = bindings
        }
    }

    mutating func removeTLS(_ binding: TLSBinding) throws {
        guard configuration.tls.contains(binding) else { throw ResourceMutationFailure.conflict }
        try update { spec in
            var bindings = IngressConfiguration.entries(in: spec, key: "tls")
            bindings.remove(at: binding.id)
            spec["tls"] = bindings.isEmpty ? nil : bindings
        }
    }

    mutating func setController(className: String, defaultBackend: Backend?) throws {
        let className = className.trimmed
        let previous = configuration
        if !className.isEmpty, className != previous.className, !Self.validDNS(className) {
            throw DesktopReadError(studioText("请输入有效的 IngressClass 名称。"))
        }
        try update { spec in
            if (previous.className ?? "") != className {
                spec["ingressClassName"] = className.isEmpty ? nil : className
            }
            if previous.defaultBackend != defaultBackend {
                spec["defaultBackend"] = defaultBackend?.updatedObject(spec["defaultBackend"] as? [String: Any])
            }
        }
    }

    func validate() throws {
        let spec = try Self.object(document)["spec"] as? [String: Any] ?? [:]
        guard !IngressConfiguration.entries(in: spec, key: "rules").isEmpty || spec["defaultBackend"] != nil else {
            throw DesktopReadError(studioText("至少保留一条路由或配置默认后端。"))
        }
    }

    private mutating func update(_ change: (inout [String: Any]) throws -> Void) throws {
        var object = try Self.object(document)
        var spec = object["spec"] as? [String: Any] ?? [:]
        try change(&spec)
        object["spec"] = spec
        document = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        configuration = IngressConfiguration(spec: spec)
    }

    private static func updatePath(_ entry: inout [String: Any], existing: Rule?, path: String, type: PathType, backend: Backend) {
        if existing?.path != path { entry["path"] = path.isEmpty ? nil : path }
        if existing?.pathType != type.rawValue { entry["pathType"] = type.rawValue }
        if existing?.backend != backend { entry["backend"] = backend.updatedObject(entry["backend"] as? [String: Any]) }
    }

    private static func store(_ paths: [[String: Any]], http: [String: Any], at index: Int, in groups: inout [[String: Any]]) {
        if paths.isEmpty {
            groups.remove(at: index)
        } else {
            var http = http
            http["paths"] = paths
            groups[index]["http"] = http
        }
    }

    private static func validateHost(_ host: String) throws {
        let domain = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
        let isIPv4 = domain.range(of: #"\A[0-9]+(?:\.[0-9]+){3}\z"#, options: .regularExpression) != nil
        guard validDNS(domain), !isIPv4 else {
            throw DesktopReadError(studioText("请输入有效的 Host，例如 shop.example.com 或 *.example.com。"))
        }
    }

    private static func validDNS(_ value: String) -> Bool {
        value.count <= 253 && value.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { KubernetesResourceKind.validNamespace(String($0)) } && !value.isEmpty
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationFailure.invalidYAML
        }
        return object
    }
}
