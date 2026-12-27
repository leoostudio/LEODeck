import Foundation

extension MaintenanceSmoke {
    static func verifyResourceTemplates() throws {
        typealias Object = [String: Any]
        func object(_ data: Data) throws -> Object {
            guard let value = try JSONSerialization.jsonObject(with: data) as? Object else { throw ConfigurationFailure.invalidYAML }
            return value
        }
        var form = KubernetesResourceTemplate()
        form.name = "checkout"
        form.port = "8080"
        form.includeService = true
        let documents = try form.documents(namespace: "dev").map(object)
        check(documents.count == 2, "Deployment template with Service")
        let deployment = documents[0]["spec"] as? Object
        let pod = deployment?["template"] as? Object
        let podLabels = (pod?["metadata"] as? Object)?["labels"] as? [String: String]
        let selector = (deployment?["selector"] as? Object)?["matchLabels"] as? [String: String]
        let service = documents[1]["spec"] as? Object
        check(podLabels == ["app": "checkout"] && selector == podLabels && service?["selector"] as? [String: String] == podLabels,
              "E-02 selectors agree with Pod labels")
        check((service?["ports"] as? [Object])?.first?["targetPort"] as? Int == 8080, "Service maps container port")
        form.includeService = false
        for kind in KubernetesResourceTemplate.kinds {
            form.kind = kind
            let values = try form.documents(namespace: "dev").map(object)
            let metadata = values.first?["metadata"] as? [String: String]
            check(values.count == 1 && values.first?["kind"] as? String == kind.objectKind &&
                  metadata?["name"] == "checkout" && metadata?["namespace"] == (kind.clusterScoped ? nil : "dev"),
                  "Template identity and scope: " + kind.objectKind)
        }
        form.kind = .deployments
        form.port = "65536"
        let invalid = try? form.documents(namespace: "dev")
        check(invalid == nil, "Template refuses invalid ports")

        func copy(_ kind: DesktopResourceKind, spec: Object, uid: String = "current", extras: Object = [:]) throws -> Object {
            let ref = DesktopResourceReference(kind: kind, name: "original", namespace: "dev", uid: "current")
            let metadata: Object = ["name": ref.name, "namespace": ref.namespace, "uid": uid, "resourceVersion": "9",
                                    "annotations": ["kubectl.kubernetes.io/last-applied-configuration": "old"],
                                    "ownerReferences": [["uid": "old"]], "finalizers": ["protected"], "generation": 9]
            var value: Object = ["kind": kind.objectKind, "metadata": metadata, "status": ["phase": "Bound"], "spec": spec]
            value.merge(extras) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: value)
            let result = try object(ResourceDuplication.clean(data, source: ref, name: "copy"))
            check(result["metadata"] as? [String: String] == ["name": "copy", "namespace": "dev"] && result["status"] == nil,
                  "Copy removes identity, ownership, history, finalizers and status")
            return result
        }
        let clone = try copy(.deployments, spec: deployment ?? [:])["spec"] as? Object
        let template = clone?["template"] as? Object
        let labels = (template?["metadata"] as? Object)?["labels"] as? [String: String]
        check(labels == ["app": "copy"] && (clone?["selector"] as? Object)?["matchLabels"] as? [String: String] == labels,
              "E-03 copy has its own selector")
        let replaced = try? copy(.deployments, spec: deployment ?? [:], uid: "other")
        check(replaced == nil, "Reject replaced source UID")
        let allocated: Object = ["clusterIP": "10.0.0.1", "clusterIPs": ["10.0.0.1"], "ports": [["port": 80, "nodePort": 32001]]]
        let newService = try copy(.services, spec: allocated)["spec"] as? Object
        check(newService?["clusterIP"] == nil && newService?["clusterIPs"] == nil &&
              (newService?["ports"] as? [[String: Int]]) == [["port": 80]], "E-04 drop allocated endpoints")
        let headless = try copy(.services, spec: ["clusterIP": "None"])["spec"] as? Object
        check(headless?["clusterIP"] as? String == "None", "Keep headless service")
        let claim = try copy(.persistentvolumeclaims, spec: ["volumeName": "pv", "dataSource": ["name": "db"], "selector": [:]])["spec"] as? Object
        check(claim?.isEmpty == true, "E-05 clear volume binding and data sources")
        let job = try copy(.jobs, spec: ["selector": [:], "template": ["metadata": ["labels": ["controller-uid": "stale"]]]])["spec"] as? Object
        check(job?["selector"] == nil && (job?["template"] as? Object)?["metadata"] == nil, "Drop generated Job labels")
        let token = try? copy(.secrets, spec: [:], extras: ["type": "kubernetes.io/service-account-token"])
        check(token == nil, "Reject copying managed service account tokens")
    }
}
