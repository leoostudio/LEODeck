import Foundation

/// The Finder never indexes arbitrary YAML fields, configuration values or annotations.
struct DesktopSearchDocument: Sendable {
    enum Field: String, CaseIterable, Sendable {
        case image, ip, host, node, config, storage, account, group

        var kinds: [DesktopResourceKind] {
            switch self {
            case .image, .config, .account: [.pods, .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs]
            case .ip: [.pods, .services, .nodes, .ingresses]
            case .host: [.ingresses, .services]
            case .node: [.pods, .nodes]
            case .storage: [.persistentvolumeclaims]
            case .group: DesktopResourceKind.allCases
            }
        }
    }

    struct Filter {
        var name = ""
        var fields: [(Field, String)] = []
        var namespace: String?
        var kind: String?
        var labels: [DesktopResourceSearchInventory.Label] = []

        init(_ input: String) {
            var terms: [String] = []
            for token in input.split(whereSeparator: \.isWhitespace) {
                let pair = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { terms.append(String(token)); continue }
                let key = pair[0].lowercased()
                let value = String(pair[1])
                if let field = Field(rawValue: key) { fields.append((field, value.lowercased())) }
                else if key == "kind" { kind = value.lowercased() }
                else if key == "ns" { namespace = value }
                else if key == "label", let equal = value.firstIndex(of: "=") {
                    labels.append(.init(key: String(value[..<equal]), value: String(value[value.index(after: equal)...])))
                } else { terms.append(String(token)) }
            }
            name = terms.joined(separator: " ").lowercased()
        }

        func accepts(_ type: DesktopResourceKind) -> Bool {
            if let kind, DesktopResourceKind(spelling: kind) != type && type.objectKind.lowercased() != kind
                && type.rawValue.lowercased() != kind { return false }
            return fields.allSatisfy { field, _ in field == .group || field.kinds.contains(type) }
        }
    }

    private var fields: [Field: [String]] = [:]

    init(_ row: DesktopResourceRow) {
        let type = row.reference.kind
        if !type.apiGroup.isEmpty { fields[.group] = [type.apiGroup] }
        if let node = row.node { fields[.node] = [node] }
        if type == .nodes { fields[.node] = [row.reference.name] }
        if !row.finderImages.isEmpty { fields[.image] = row.finderImages }
        if let storage = row.pvc?.storageClass { fields[.storage] = [storage] }
        for ref in row.configurationReferences {
            if ref.kind == .serviceaccounts { fields[.account] = [ref.name] }
            if ref.kind.configurationKind != nil { fields[.config, default: []].append(ref.name) }
        }
        if let ingress = row.ingress { fields[.host] = ingress.rules.map(\.host) }
        if let service = row.service {
            fields[.ip] = service.searchableAddresses
            fields[.host] = service.loadBalancerAddresses + [service.externalName].compactMap { $0 }
        } else if !row.finderAddresses.isEmpty { fields[.ip] = row.finderAddresses }
        else if !row.ingressAddresses.isEmpty { fields[.ip] = row.ingressAddresses }
    }

    func matches(_ filter: Filter) -> Bool {
        filter.fields.allSatisfy { field, term in
            !term.isEmpty && fields[field]?.contains { $0.lowercased().contains(term) } == true
        }
    }
}
