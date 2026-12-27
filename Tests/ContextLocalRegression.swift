import Foundation

@MainActor
enum ContextLocalRegression {
    static func run() throws {
        func route(_ path: String, _ type: String, _ name: String) -> [String: Any] {
            ["path": path, "pathType": type, "backend": ["service": ["name": name, "port": ["number": 80]]]]
        }
        func ingress(_ paths: [[String: Any]]) -> IngressConfiguration {
            .init(spec: ["rules": [["host": "*.example.org", "http": ["paths": paths]]]])
        }
        let prefix = route("/v1", "Prefix", "api")
        let exact = route("/v1", "Exact", "exact")
        let rule = ingress([prefix, exact])
        let host = "api.example.org"
        guard case .candidates(let root, false) = rule.preview(host: host, path: "/v1"),
              root.first?.backend?.serviceName == "exact",
              case .candidates(let child, false) = rule.preview(host: host, path: "/v1/list"),
              child.first?.backend?.serviceName == "api",
              rule.preview(host: host, path: "/v11") == .fallback,
              rule.preview(host: "x.api.example.org", path: "/v1") == .fallback,
              rule.preview(host: host, path: "/v1?q=1") == .invalid,
              case .candidates(_, true) = ingress([exact, exact]).preview(host: host, path: "/v1"),
              case .candidates(_, true) = ingress([route("/v", "ImplementationSpecific", "x")]).preview(host: host, path: "/a")
        else { throw DesktopReadError("Ingress draft routing boundaries") }
        print("PASS Ingress wildcard, Exact, Prefix, fallback, ambiguous and controller-specific rules")

        let pod: [String: Any] = [
            "imagePullSecrets": [["name": "auth"]],
            "volumes": [["name": "config", "secret": ["secretName": "auth"]]],
            "containers": [["name": "web", "ports": [["name": "http", "containerPort": 8080]],
                            "volumeMounts": [["name": "config", "mountPath": "/conf", "subPath": "hidden-key"]],
                            "env": [["name": "A", "valueFrom": ["secretKeyRef": ["name": "auth", "key": "hidden-key"]]]],
                            "envFrom": [["configMapRef": ["name": "auth"]]]]]
        ]
        let links = DesktopPodConnections(pod)
        let usage = links.usage(of: .init(kind: .secrets, name: "auth", namespace: "qa", uid: "new"))
        guard usage.count == 3, usage.contains(where: { $0.contains("subPath") }),
              !String(describing: links).contains("hidden-key"),
              let tcp = DesktopServiceDetails.Port(["port": 80, "targetPort": "http"]),
              let udp = DesktopServiceDetails.Port(["port": 80, "targetPort": "http", "protocol": "UDP"]),
              links.destinations(for: tcp) == ["web:8080/TCP"], links.destinations(for: udp).isEmpty else {
            throw DesktopReadError("Pod reference and Service protocol boundary")
        }
        print("PASS named Service port, transport, same-name Secret and ConfigMap, env, subPath and pull references")
        let node = DesktopNodeStatus(spec: ["taints": [["key": "pool", "effect": "NoSchedule"]]],
            status: ["conditions": [["type": "Ready", "status": "False", "lastTransitionTime": "2026-01-01T00:00:00Z"]]])
        let role = DesktopRBACDetails(["rules": [["apiGroups": [""], "resources": ["pods/exec"], "verbs": ["create"]]]],
                                      source: .init(kind: .roles, name: "ops", namespace: "qa", uid: "1"))
        typealias Field = DesktopCustomResourceCatalog.SchemaField
        let fields = ["spec.routes[]", "spec.routes[].host"].map {
            Field(path: $0, type: "string", required: false, description: "", defaultValue: nil)
        }
        guard node.taints == ["pool:NoSchedule"], node.transitions.first?.contains("2026-01-01") == true,
              role.sensitiveRules.first?.contains("pods/exec") == true,
              Field.lookup(".spec.routes[3].host", in: fields)?.exact == true,
              Field.lookup("spec.routes[1].unknown", in: fields)?.field == fields[0],
              Field.lookup("spec.unknown", in: fields) == nil else {
            throw DesktopReadError("Cluster facts and nested field fallback")
        }
        print("PASS Node taints, condition time, RBAC sensitive subresource, CRD array and nearest parent")
        let checklist = DesktopChangeChecklist.paths((0..<15).map { "label\($0)" } + ["spec.selector"])
        guard checklist.count == 13, checklist.first == "spec.selector",
              DesktopLogSummary.pattern("ERROR timeout credential=not-for-display") == "Timeout",
              DesktopLogSummary.date("2026-01-01T00:00:00Z ERROR timeout") != nil,
              DesktopLogSummary.date("malformed") == nil else { throw DesktopReadError("Local summary boundaries") }
        print("PASS bounded change checklist, fixed log categories and missing timestamp")
    }
}
