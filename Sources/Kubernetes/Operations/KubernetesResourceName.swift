import Foundation

/// Validate names separately from API group/version tokens. RBAC object names
/// are URL path segments, including the standard system: roles.
enum KubernetesResourceName {
    static func valid(_ name: String, kind: DesktopResourceKind) -> Bool {
        valid(name, group: kind.apiGroup, resource: kind.resourcePlural)
    }

    static func valid(_ name: String, group: String, resource: String) -> Bool {
        if group == "rbac.authorization.k8s.io",
           ["roles", "rolebindings", "clusterroles", "clusterrolebindings"].contains(resource) {
            return !name.isEmpty && name != "." && name != ".." && !name.contains("/")
                && !name.contains("%") && name.rangeOfCharacter(from: .controlCharacters) == nil
        }
        if group.isEmpty && resource == "namespaces" { return KubernetesResourceKind.validNamespace(name) }
        return KubernetesResourceKind.validName(name)
    }

    /// Only for --raw paths. Resource/name arguments must keep the original spelling.
    static func pathSegment(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%"))) ?? ""
    }
}
