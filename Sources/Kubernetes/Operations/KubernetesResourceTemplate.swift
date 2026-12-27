import Foundation

/// Templates produce the same editable input as a file import. They never issue writes.
struct KubernetesResourceTemplate: Equatable, Sendable {
    static let kinds: [DesktopResourceKind] = [
        .deployments, .services, .ingresses, .statefulsets, .daemonsets, .jobs, .cronjobs, .persistentvolumeclaims,
        .configmaps, .secrets, .horizontalpodautoscalers, .namespaces, .serviceaccounts, .roles, .rolebindings
    ]

    var kind = DesktopResourceKind.deployments
    var name = "example"
    var image = "nginx:stable"
    var replicas = 2
    var port = "80"
    var targetPort = "80"
    var service = "example"
    var type = "ClusterIP"
    var host = "app.example.com"
    var path = "/"
    var tls = ""
    var includeService = false
    var probes = true
    var cpu = "250m"
    var memory = "128Mi"

    var needsPort: Bool { [.deployments, .services, .ingresses, .daemonsets, .statefulsets].contains(kind) }

    func documents(namespace: String?) throws -> [Data] {
        let name = name.trimmed
        guard KubernetesResourceKind.validNamespace(name), Self.kinds.contains(kind) else {
            throw DesktopReadError(studioText("请填写有效的资源名称。"))
        }
        let number = Int(port.trimmed) ?? 0
        let target = Int(targetPort.trimmed) ?? 0
        if (needsPort && !(1...65535).contains(number)) || (kind == .services && !(1...65535).contains(target)) {
            throw DesktopReadError(studioText("端口范围为 1–65535。"))
        }
        typealias Object = [String: Any]
        func manifest(_ resource: DesktopResourceKind, _ body: Object) throws -> Data {
            let version = [resource.apiGroup, resource.apiVersion].filter { !$0.isEmpty }.joined(separator: "/")
            var metadata = ["name": name]
            if !resource.clusterScoped { metadata["namespace"] = namespace }
            var object: Object = ["apiVersion": version, "kind": resource.objectKind, "metadata": metadata]
            object.merge(body) { current, _ in current }
            return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        }
        let labels = ["app": name]
        func serviceManifest(_ selector: String, _ serviceType: String, _ remote: Int) throws -> Data {
            let ports: [Object] = [["name": "http", "port": number, "targetPort": remote]]
            let spec: Object = ["type": serviceType, "selector": ["app": selector], "ports": ports]
            return try manifest(.services, ["spec": spec])
        }

        var body: Object
        switch kind {
        case .deployments, .statefulsets, .daemonsets:
            guard !image.trimmed.isEmpty else { throw DesktopReadError(studioText("请填写容器镜像。")) }
            var container: Object = ["name": "app", "image": image.trimmed, "ports": [["containerPort": number]]]
            if !cpu.trimmed.isEmpty || !memory.trimmed.isEmpty {
                let limits = ["cpu": cpu.trimmed, "memory": memory.trimmed].filter { !$0.value.isEmpty }
                container["resources"] = ["limits": limits]
            }
            if probes { container["readinessProbe"] = ["tcpSocket": ["port": number]] }
            let template: Object = ["metadata": ["labels": labels], "spec": ["containers": [container]]]
            var spec: Object = ["selector": ["matchLabels": labels], "template": template]
            if kind != .daemonsets { spec["replicas"] = replicas }
            if kind == .statefulsets {
                spec["serviceName"] = name
                let claim: Object = ["metadata": ["name": "data"], "spec": Self.claimSpec]
                spec["volumeClaimTemplates"] = [claim]
                container["volumeMounts"] = [["name": "data", "mountPath": "/data"]]
                spec["template"] = ["metadata": ["labels": labels], "spec": ["containers": [container]]]
            }
            let workload = try manifest(kind, ["spec": spec])
            if kind == .deployments && includeService {
                return [workload, try serviceManifest(name, "ClusterIP", number)]
            }
            return [workload]
        case .services:
            return [try serviceManifest(service.trimmed, type, target)]
        case .ingresses:
            let backend: Object = ["name": service.trimmed, "port": ["number": number]]
            let rule: Object = ["path": path.trimmed, "pathType": "Prefix", "backend": ["service": backend]]
            let route: Object = ["host": host.trimmed, "http": ["paths": [rule]]]
            var spec: Object = ["rules": [route]]
            if !tls.trimmed.isEmpty {
                let entry: Object = ["hosts": [host.trimmed], "secretName": tls.trimmed]
                spec["tls"] = [entry]
            }
            body = ["spec": spec]
        case .jobs, .cronjobs:
            let task: Object = ["name": "task", "image": "busybox:1.36", "command": ["echo", "ready"]]
            let pod: Object = ["restartPolicy": "Never", "containers": [task]]
            let spec: Object = ["backoffLimit": 1, "template": ["spec": pod]]
            var job: Object = ["spec": spec]
            if kind == .cronjobs {
                let schedule: Object = ["schedule": "0 0 * * *", "concurrencyPolicy": "Forbid", "jobTemplate": job]
                job = ["spec": schedule]
            }
            body = job
        case .persistentvolumeclaims: body = ["spec": Self.claimSpec]
        case .configmaps: body = ["data": ["key": "value"]]
        case .secrets: body = ["type": "Opaque", "data": [String: String]()]
        case .horizontalpodautoscalers:
            let ref = ["apiVersion": "apps/v1", "kind": "Deployment", "name": name]
            let metric: Object = ["type": "Utilization", "averageUtilization": 75]
            let resource: Object = ["name": "cpu", "target": metric]
            let spec: Object = ["scaleTargetRef": ref, "minReplicas": 1, "maxReplicas": 4,
                                "metrics": [["type": "Resource", "resource": resource]]]
            body = ["spec": spec]
        case .namespaces, .serviceaccounts: body = [:]
        case .roles: body = ["rules": [["apiGroups": [""], "resources": ["pods"], "verbs": ["get", "list"]]]]
        case .rolebindings:
            body = ["roleRef": ["apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": name],
                    "subjects": [["kind": "ServiceAccount", "name": name]]]
        default: throw ResourceMutationFailure.targetChanged
        }
        return [try manifest(kind, body)]
    }

    private static var claimSpec: [String: Any] {
        ["accessModes": ["ReadWriteOnce"], "resources": ["requests": ["storage": "1Gi"]]]
    }

    func yaml(namespace: String?) async throws -> String {
        var parts: [String] = []
        for document in try documents(namespace: namespace) {
            let text = try await ConfigurationYAMLParser.renderResource(document)
            parts.append(text.hasPrefix("---\n") ? String(text.dropFirst(4)) : text)
        }
        return parts.joined(separator: "\n---\n")
    }
}

enum ResourceDuplication {
    static func yaml(_ source: DesktopResourceReference, connection: DesktopConnection, name: String) async throws -> String {
        guard source.uid?.isEmpty == false, source.name != name, KubernetesResourceKind.validName(name) else {
            throw DesktopReadError(studioText("请输入与原资源不同的有效名称。"))
        }
        let target = MaintenanceTarget(connection: connection, resource: source)
        let data = try await DesktopResourceReader.read(target.command(["get", source.qualifiedName, "-o", "json"]))
        return try await ConfigurationYAMLParser.renderResource(clean(data, source: source, name: name))
    }

    static func clean(_ data: Data, source: DesktopResourceReference, name: String) throws -> Data {
        typealias Object = [String: Any]
        guard var document = try JSONSerialization.jsonObject(with: data) as? Object,
              let metadata = document["metadata"] as? Object, let uid = source.uid, !uid.isEmpty,
              metadata["uid"] as? String == uid, metadata["name"] as? String == source.name,
              (metadata["namespace"] as? String ?? "") == source.namespace,
              document["kind"] as? String == source.kind.objectKind, metadata["deletionTimestamp"] == nil else {
            throw ResourceMutationFailure.targetChanged
        }
        // Never clone controller ownership, adoption hints, finalizers or binding annotations.
        var target: Object = ["name": name]
        if !source.namespace.isEmpty { target["namespace"] = source.namespace }
        if source.kind != .secrets, var labels = metadata["labels"] as? [String: String] {
            labels = labels.filter { !$0.key.hasPrefix("app.kubernetes.io/managed-by") && !$0.key.hasPrefix("batch.kubernetes.io/") }
            if labels["app"] == source.name { labels["app"] = name }
            if !labels.isEmpty { target["labels"] = labels }
        }
        document["metadata"] = target
        document["status"] = nil
        if source.kind == .secrets, document["type"] as? String == "kubernetes.io/service-account-token" {
            throw DesktopReadError(studioText("不能复制服务账户令牌。"))
        }
        if source.kind == .serviceaccounts { document["secrets"] = nil }
        if var spec = document["spec"] as? Object {
            switch source.kind {
            case .services:
                let headless = spec["clusterIP"] as? String == "None"
                for key in ["clusterIPs", "clusterIP", "healthCheckNodePort", "ipFamilies", "loadBalancerIP", "externalIPs"] {
                    spec[key] = nil
                }
                if headless { spec["clusterIP"] = "None" }
                spec["ports"] = (spec["ports"] as? [Object])?.map { $0.filter { $0.key != "nodePort" } }
            case .persistentvolumeclaims:
                for key in ["volumeName", "dataSource", "dataSourceRef", "selector"] { spec[key] = nil }
            case .deployments, .statefulsets, .daemonsets, .replicasets:
                // Keep the copied controller's selector and its Pod template in sync.
                guard KubernetesResourceKind.validNamespace(name), var template = spec["template"] as? Object else {
                    throw DesktopReadError(studioText("请填写有效的资源名称。"))
                }
                let labels = ["app": name]
                spec["selector"] = ["matchLabels": labels]
                template["metadata"] = ["labels": labels]
                spec["template"] = template
                if source.kind == .statefulsets { spec["serviceName"] = name }
            case .jobs:
                spec["selector"] = nil
                spec["manualSelector"] = nil
                if var template = spec["template"] as? Object {
                    template["metadata"] = nil
                    spec["template"] = template
                }
            case .pods:
                spec["nodeName"] = nil
                target["labels"] = ["app": name]
                document["metadata"] = target
            default: break
            }
            document["spec"] = spec
        }
        return try JSONSerialization.data(withJSONObject: document, options: .sortedKeys)
    }
}
