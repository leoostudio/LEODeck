import Foundation

struct DesktopRBACSubject: Hashable, Identifiable, Sendable {
    enum Kind: String, Sendable { case user = "User", group = "Group", serviceAccount = "ServiceAccount" }
    let kind: Kind
    let name: String
    let namespace: String

    var id: Self { self }
    var title: String { [kind.rawValue, namespace, name].filter { !$0.isEmpty }.joined(separator: " · ") }
}

struct DesktopRBACDetails: Sendable {
    let role: DesktopResourceReference?
    let serviceAccounts: [DesktopResourceReference]
    let subjects: [DesktopRBACSubject]
    var principals: [String] { subjects.filter { $0.kind != .serviceAccount }.map(\.title) }
    let rules: [String]
    let wildcardCount: Int
    let sensitiveRules: [String]
    let aggregation: Bool

    var bindingSummary: [String] {
        let counts = Dictionary(grouping: subjects, by: { $0.kind.rawValue })
        let scopes = Set(serviceAccounts.map(\.namespace)).sorted()
        var details = counts.map { $0.key + " · " + String($0.value.count) }.sorted()
        if !scopes.isEmpty { details.append("ServiceAccount · " + scopes.joined(separator: ", ")) }
        if let role { details.append(role.aiDisplayTarget) }
        else { details.append(studioText("角色引用无法解析，需核对类型和 API 组。")) }
        return details
    }

    init(_ object: [String: Any], source: DesktopResourceReference) {
        if let ref = object["roleRef"] as? [String: String], let name = ref["name"],
           ref["apiGroup"] == "rbac.authorization.k8s.io", KubernetesResourceName.valid(name, kind: .roles) {
            switch ref["kind"] {
            case "Role" where source.kind == .rolebindings:
                role = .init(kind: .roles, name: name, namespace: source.namespace, uid: nil)
            case "ClusterRole":
                role = .init(kind: .clusterroles, name: name, namespace: "", uid: nil)
            default: role = nil
            }
        } else { role = nil }

        let values = object["subjects"] as? [[String: String]] ?? []
        subjects = values.compactMap { subject in
            guard let type = subject["kind"], let kind = DesktopRBACSubject.Kind(rawValue: type),
                  let name = subject["name"], !name.isEmpty else { return nil }
            let namespace = kind == .serviceAccount ? subject["namespace"] ?? source.namespace : ""
            if kind == .serviceAccount,
               !KubernetesResourceKind.validName(name) || !KubernetesResourceKind.validNamespace(namespace) { return nil }
            return .init(kind: kind, name: name, namespace: namespace)
        }
        serviceAccounts = subjects.compactMap { subject in
            guard subject.kind == .serviceAccount else { return nil }
            return .init(kind: .serviceaccounts, name: subject.name, namespace: subject.namespace, uid: nil)
        }
        let policyRules = object["rules"] as? [[String: [String]]] ?? []
        aggregation = source.kind == .clusterroles && object["aggregationRule"] is [String: Any]
        let sensitive: Set<String> = ["secrets", "pods/exec", "pods/attach", "pods/portforward", "nodes/proxy",
                                      "serviceaccounts/token", "roles", "rolebindings", "clusterroles", "clusterrolebindings"]
        sensitiveRules = policyRules.compactMap { rule in
            let resources = Set(rule["resources"] ?? []).intersection(sensitive)
            let verbs = rule["verbs"] ?? []
            guard !resources.isEmpty || !Set(verbs).isDisjoint(with: ["bind", "escalate", "impersonate"]) else { return nil }
            let groups = (rule["apiGroups"] ?? []).map { $0.isEmpty ? "core" : $0 }
            let names = resources.isEmpty ? (rule["resources"] ?? []) : resources.sorted()
            return [verbs, groups, names, rule["resourceNames"] ?? []].map { $0.joined(separator: ", ") }
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        wildcardCount = policyRules.count { rule in
            ["apiGroups", "resources", "verbs", "nonResourceURLs"].contains { key in
                rule[key]?.contains(where: { $0.contains("*") }) == true
            }
        }
        rules = policyRules.map { rule in
            let verbs = (rule["verbs"] ?? []).joined(separator: ", ")
            let groups = (rule["apiGroups"] ?? []).map { $0.isEmpty ? "core" : $0 }.joined(separator: ", ")
            let resources = (rule["resources"] ?? []).joined(separator: ", ")
            let names = (rule["resourceNames"] ?? []).joined(separator: ", ")
            let urls = (rule["nonResourceURLs"] ?? []).joined(separator: ", ")
            return [verbs, groups, resources, names, urls].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    struct Grant: Identifiable, Hashable, Sendable {
        let subject: DesktopRBACSubject
        let binding: DesktopResourceReference
        let role: DesktopResourceReference?
        var id: Self { self }
    }

    static func grants(in connection: DesktopConnection, namespace: DesktopNamespace) async throws
        -> (grants: [Grant], issues: [String], permissionIssues: [String]) {
        async let all = roleBindings(in: connection, scope: namespace.configuredNames == nil ? .all : namespace)
        async let cluster = readBindings(.clusterrolebindings, in: connection, scope: .all)
        let (allBindings, clusterBindings) = try await (all, cluster)
        var results = allBindings + [clusterBindings]
        if allBindings.contains(where: { $0.issue != nil }), case .named = namespace {
            results.append(await readBindings(.rolebindings, in: connection, scope: namespace))
        }
        try Task.checkCancellation()
        let grants = results.flatMap(\.rows).flatMap { row in
            (row.access?.subjects ?? []).map { Grant(subject: $0, binding: row.reference, role: row.access?.role) }
        }
        return (Array(Set(grants)), results.compactMap(\.issue),
                results.filter { $0.denial == .forbidden }.compactMap(\.issue))
    }

    enum Verdict {
        case allowed(String), denied(String), unknown(String)
    }

    static func check(connection: DesktopConnection, subject: DesktopRBACSubject?, namespace: String,
                      verb: String, group: String, resource: String, subresource: String, name: String,
                      extraGroups: [String]) async throws -> Verdict {
        let resourceAttributes = ["namespace": namespace, "verb": verb, "group": group, "resource": resource,
                                  "subresource": subresource, "name": name].filter { !$0.value.isEmpty }
        var spec: [String: Any] = ["resourceAttributes": resourceAttributes]
        let kind: String
        if let subject {
            kind = "SubjectAccessReview"
            switch subject.kind {
            case .user: spec["user"] = subject.name; spec["groups"] = extraGroups
            case .group: spec["groups"] = [subject.name]
            case .serviceAccount:
                spec["user"] = "system:serviceaccount:" + subject.namespace + ":" + subject.name
                spec["groups"] = ["system:serviceaccounts", "system:serviceaccounts:" + subject.namespace, "system:authenticated"]
            }
        } else { kind = "SelfSubjectAccessReview" }
        let apiVersion = "authorization.k8s.io/v1"
        let input = try JSONSerialization.data(withJSONObject: ["apiVersion": apiVersion, "kind": kind, "spec": spec])
        let path = "/apis/" + apiVersion + "/" + kind.lowercased() + "s"
        let command = connection.command(["create", "--raw", path, "-f", "-"],
            historyCategory: .diagnostics, historySource: .inspector)
        let result = try await CommandRunner.runInMemory(command, input: input)
        try Task.checkCancellation()
        guard result.succeeded, !result.truncated else { return .unknown(DesktopReadError(result: result).localizedDescription) }
        struct Review: Decodable {
            struct Status: Decodable { let allowed: Bool; let denied: Bool?; let reason: String?; let evaluationError: String? }
            let status: Status
        }
        let status = try JSONDecoder().decode(Review.self, from: result.stdout).status
        if let issue = status.evaluationError, !issue.isEmpty { return .unknown(issue) }
        if status.allowed { return .allowed(status.reason ?? "") }
        return .denied(status.reason ?? "")
    }

    static func relations(for row: DesktopResourceRow, in connection: DesktopConnection,
                          crossNamespaceScope: DesktopNamespace = .all) async throws -> DesktopResourceRelations {
        let source = row.reference
        switch source.kind {
        case .rolebindings, .clusterrolebindings:
            var links = row.access?.serviceAccounts.map { DesktopResourceRelation(label: "绑定主体", target: $0) } ?? []
            if let role = row.access?.role { links.insert(.init(label: "绑定的角色", target: role), at: 0) }
            return .init(links: links.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
        case .roles:
            let bindings = await readBindings(.rolebindings, in: connection, scope: .named(source.namespace))
            try Task.checkCancellation()
            return matching([bindings], source: source)
        case .clusterroles, .serviceaccounts:
            async let namespaced = roleBindings(in: connection, scope: crossNamespaceScope)
            async let cluster = readBindings(.clusterrolebindings, in: connection, scope: .all)
            let (all, clusterResult) = try await (namespaced, cluster)
            try Task.checkCancellation()
            if case .all = crossNamespaceScope, let issue = all.first?.issue, source.kind == .serviceaccounts {
                let local = await readBindings(.rolebindings, in: connection, scope: .named(source.namespace))
                try Task.checkCancellation()
                return matching([local, clusterResult], source: source, warning: issue)
            }
            return matching(all + [clusterResult], source: source)
        default: return .init()
        }
    }

    private struct Bindings: Sendable {
        var rows: [DesktopResourceRow] = []
        var issue: String?
        var denial: DesktopAccessDenial?
    }

    private static func roleBindings(in connection: DesktopConnection, scope: DesktopNamespace) async throws -> [Bindings] {
        guard let names = scope.configuredNames else {
            return [await readBindings(.rolebindings, in: connection, scope: scope)]
        }
        var results: [Bindings] = []
        for name in names {
            try Task.checkCancellation()
            results.append(await readBindings(.rolebindings, in: connection, scope: .named(name)))
        }
        return results
    }

    private static func readBindings(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                                     scope: DesktopNamespace) async -> Bindings {
        do { return .init(rows: try await DesktopResourceReader.list(kind, in: connection, namespace: scope)) }
        catch {
            let prefix = [kind.title, scope.name].compactMap { $0 }.joined(separator: " · ")
            return .init(issue: prefix + " · " + error.localizedDescription,
                         denial: (error as? DesktopReadError)?.accessDenial)
        }
    }

    private static func matching(_ results: [Bindings], source: DesktopResourceReference,
                                 warning: String? = nil) -> DesktopResourceRelations {
        let target = DesktopResourceReference(kind: source.kind, name: source.name, namespace: source.namespace, uid: nil)
        let links = results.flatMap(\.rows).compactMap { row -> DesktopResourceRelation? in
            guard row.access?.role == target || row.access?.serviceAccounts.contains(target) == true else { return nil }
            return .init(label: "授权绑定", target: row.reference)
        }.sorted { ($0.target.namespace, $0.target.name) < ($1.target.namespace, $1.target.name) }
        let issues = ([warning] + results.map(\.issue)).compactMap { $0 }
        let grants = results.flatMap(\.rows).filter { $0.access?.role == target }.flatMap { row in
            (row.access?.subjects ?? []).map { Grant(subject: $0, binding: row.reference, role: target) }
        }
        return .init(links: links, roleGrants: grants, issue: issues.isEmpty ? nil : issues.joined(separator: "\n\n"))
    }
}
