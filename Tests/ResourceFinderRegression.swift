import Foundation

extension MaintenanceSmoke {
    static func verifyFinderAndSystemRoles() throws {
        typealias Inventory = DesktopResourceSearchInventory
        let role = "system:discovery"
        for kind: DesktopResourceKind in [.roles, .rolebindings, .clusterroles, .clusterrolebindings] {
            check(KubernetesResourceName.valid(role, kind: kind), "RBAC names allow colon separators")
            for invalid in ["", ".", "..", "a/b", "a%2fb", "x\ny", "\u{0}"] {
                check(!KubernetesResourceName.valid(invalid, kind: kind), "reject invalid path segments")
            }
        }
        check(KubernetesResourceName.pathSegment("foo?bar#baz") == "foo%3Fbar%23baz"
              && !KubernetesResourceName.valid(role, kind: .pods), "raw URLs escape reserved characters and ordinary names stay strict")
        let binding = DesktopResourceReference(kind: .clusterrolebindings, name: role, namespace: "", uid: "binding")
        let details = DesktopRBACDetails(["roleRef": ["kind": "ClusterRole", "name": role,
            "apiGroup": "rbac.authorization.k8s.io"]], source: binding)
        check(details.role?.name == role && details.role?.kind == .clusterroles, "binding resolves a system role")
        let api = DesktopAPIResource(name: "widgets", kind: "Widget", group: "testing.example.com", version: "v1", namespaced: true)
        let scopes = Inventory.queries(kinds: [.clusterroles, .nodes, .namespaces, .discovered(api)],
                                       namespaces: [.named("qa"), .named("dev")])
        check(scopes.count == 5 && scopes[0].namespace == .all && scopes[2].namespace == .configured(["qa", "dev"]),
              "cluster queries run once and configured namespaces stay bounded")
        check(Set(Inventory.supportedKinds) == Set(DesktopResourceKind.allCases), "all built-in kinds available")
        let podSpec: [String: Any] = ["containers": [["name": "main", "image": "registry/web:1.2"]],
            "serviceAccountName": "runner", "nodeName": "edge-1",
            "volumes": [["name": "cfg", "configMap": ["name": "web-settings"]]]]
        func row(_ kind: DesktopResourceKind, _ name: String, _ spec: [String: Any] = [:],
                 state: [String: Any] = [:]) -> DesktopResourceRow {
            let metadata: [String: Any] = ["name": name, "namespace": kind.clusterScoped ? "" : "qa",
                "labels": ["app": "web"], "annotations": ["token": "private-value"]]
            return DesktopResourceRow(kind: kind, object: ["metadata": metadata, "spec": spec,
                "status": state, "data": ["password": "private-value"]])!.sharedSummary
        }
        let template = ["template": ["spec": podSpec]]
        let inventory = Inventory([
            row(.statefulsets, "web", template), row(.daemonsets, "web-daemon", template),
            row(.pods, "web-pod", podSpec, state: ["podIP": "10.1.1.5"]),
            row(.nodes, "edge-1", state: ["addresses": [["type": "InternalIP", "address": "10.1.1.4"]]]),
            row(.ingresses, "entry", ["rules": [["host": "web.example.com", "http": ["paths": [["path": "/"]]]]]]),
            row(.persistentvolumeclaims, "cache", ["storageClassName": "fast"]),
            row(.discovered(api), "sample", ["token": "private-value"]), row(.clusterroles, role),
            row(.configmaps, "web-settings"), row(.secrets, "web-key")
        ])
        func count(_ query: String) -> Int { inventory.matches(name: query, labels: []).count }
        check(count("kind:statefulset ns:qa web") == 1 && count("kind:daemonset label:app=web") == 1
              && count("ns:dev web") == 0, "workload types and compound filters")
        check(count("image:web:1.2") == 3 && count("config:web-settings") == 3 && count("account:runner") == 3,
              "allowlisted workload fields survive summary projection")
        check(count("node:edge-1") == 2, "Node and Pod references")
        check(count("ip:10.1.1.") == 2, "Node and Pod IP addresses")
        check(count("host:web.example.com") == 1, "Ingress hostname")
        check(count("storage:fast") == 1, "PVC storage class")
        check(count("kind:secret web-key") == 1 && count("kind:configmap web-settings") == 1
              && count("private-value") == 0 && count("password") == 0, "metadata only for sensitive resources")
        check(count(role) == 1 && inventory.groups(name: "kind:widget group:testing.example.com", labels: []).first?.kind == .discovered(api),
              "system names and dynamic API group identity")
        let saved = DesktopResourceSearchHistory.Query(kind: .discovered(api), scope: .init(.named("qa")), name: "sample", labels: [])
        let restored = try JSONDecoder().decode(DesktopResourceSearchHistory.Query.self, from: JSONEncoder().encode(saved))
        check(restored.discoveredArgument == api.argument && restored.kind == nil, "restore dynamic kinds through discovery only")
        let large = Inventory((0..<10_000).map { row(.configmaps, "app-\($0)") })
        let elapsed = (0..<20).map { index in
            ContinuousClock().measure {
                let results = large.groups(name: "app-\(9800 + index)", labels: [])
                check(results.first?.rows.count == 1, "cached Finder result")
            }
        }.sorted()
        print("Finder cached search 10,000 records, 20 samples, p95 \(elapsed[18])")
    }
}
