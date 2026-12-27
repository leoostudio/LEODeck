import Foundation

@MainActor
enum OperationPolicyRegression {
    static func run(in root: URL) async throws {
        let legacy = try JSONDecoder().decode(DesktopContextSettings.self, from: Data(#"{"readOnly":true}"#.utf8))
        MaintenanceSmoke.check(legacy.operationPolicy == nil && legacy.readOnly == true, "Old settings remain intact")
        var policy = ResourceOperationPolicy()
        func ref(_ kind: DesktopResourceKind, name: String = "demo") -> DesktopResourceReference {
            .init(kind: kind, name: name, namespace: kind.clusterScoped ? "" : "qa", uid: "original")
        }
        let ns = ref(.namespaces), pvc = ref(.persistentvolumeclaims), pod = ref(.pods)
        MaintenanceSmoke.check(policy.requiresConfirmation(for: ns, deleting: true)
            && policy.requiresConfirmation(for: pvc, deleting: true)
            && policy.requiresConfirmation(for: pod, deleting: true, batch: true)
            && !policy.requiresConfirmation(for: pod, deleting: true), "Destructive actions are scoped to risk")
        policy.prohibitNamespaceDeletion = true
        policy.environment = .production
        policy.confirmScaleZero = false
        MaintenanceSmoke.check(policy.deletionBlock(for: ns, impact: .init()) != nil &&
            policy.requiresConfirmation(for: ref(.deployments), scalingToZero: true) &&
            policy.requiresConfirmation(for: ref(.secrets), deleting: true), "Production protections and namespace denial")
        let persisted = try JSONEncoder().encode(DesktopContextSettings(operationPolicy: policy))
        let saved = try JSONDecoder().decode(DesktopContextSettings.self, from: persisted)
        MaintenanceSmoke.check(saved.operationPolicy == policy, "Context policy settings survive round trips")
        let patch = Data(#"[{"op":"replace","path":"/spec/replicas","value":0}]"#.utf8)
        MaintenanceSmoke.check(ResourceOperationPolicy.scalesToZero(patch), "YAML scale-to-zero policy")
        let selector: [String: Any] = ["matchExpressions": [["key": "app", "operator": "In", "values": ["web"]]]]
        let matches = try ResourceOperationImpact.matches(selector, labels: ["app": "web"])
        let rejects = try ResourceOperationImpact.matches(selector, labels: ["app": "db"])
        MaintenanceSmoke.check(matches && !rejects, "PDB match expressions")
        let script = root.appendingPathComponent("kubectl-risk")
        try Data(#"""
        #!/bin/sh
        case "$*" in
          *"get persistentvolumeclaims/demo "*) echo '{"metadata":{"name":"demo","namespace":"qa","uid":"original"},"spec":{"volumeName":"disk","storageClassName":"fast"},"status":{"phase":"Bound"}}';;
          *"get persistentvolume/disk "*) echo '{"metadata":{"name":"disk"},"spec":{"claimRef":{"uid":"original","name":"demo","namespace":"qa"},"persistentVolumeReclaimPolicy":"Delete"}}';;
          *"get pods/demo "*) echo '{"metadata":{"name":"demo","namespace":"qa","uid":"original","labels":{"app":"web"}},"spec":{"volumes":[{"name":"data","emptyDir":{}}]}}';;
          *"get poddisruptionbudgets.policy "*) echo '{"items":[{"metadata":{"name":"budget"},"spec":{"selector":{"matchLabels":{"app":"web"}}},"status":{"disruptionsAllowed":0}}]}';;
          *"get statefulsets.apps/demo "*) echo '{"metadata":{"name":"demo","uid":"original","namespace":"qa"},"spec":{"replicas":1,"persistentVolumeClaimRetentionPolicy":{"whenDeleted":"Delete"}},"status":{"readyReplicas":1}}';;
          *"get horizontalpodautoscalers "*) echo '{"items":[{"metadata":{"name":"autoscale","namespace":"qa"},"spec":{"scaleTargetRef":{"apiVersion":"apps/v1","kind":"StatefulSet","name":"demo"}}}]}';;
          *"get rolebindings.rbac.authorization.k8s.io "*) echo '{"items":[{"metadata":{"name":"team","namespace":"qa"},"roleRef":{"kind":"Role","apiGroup":"rbac.authorization.k8s.io","name":"demo"},"subjects":[{"kind":"Group","name":"ops"}]}]}';;
          *"get ingresses.networking.k8s.io/demo "*) echo '{"metadata":{"name":"demo","uid":"original","namespace":"qa"},"spec":{"defaultBackend":{"service":{"name":"fallback","port":{"number":80}}},"rules":[{"host":"web.example.org","http":{"paths":[{"path":"/shop","pathType":"Prefix","backend":{"service":{"name":"shop","port":{"number":80}}}}]}}]}}';;
          *"get pods "*) echo '{"items":[{"metadata":{"name":"consumer","uid":"pod","namespace":"qa","ownerReferences":[{"kind":"StatefulSet","name":"demo","controller":true,"uid":"original"}]},"spec":{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"demo"}}],"containers":[{"name":"web","envFrom":[{"configMapRef":{"name":"demo"}},{"secretRef":{"name":"demo"}}],"env":[{"name":"TEST","value":"DO-NOT-LEAK"}]}]}}]}';;
          *"get deployments "*) echo '{"items":[{"metadata":{"name":"web","namespace":"qa"},"spec":{"template":{"spec":{"volumes":[{"name":"conf","configMap":{"name":"demo"}}]}}}}]}';;
          *"get ingresses "*) echo "Forbidden DO-NOT-LEAK" >&2; exit 1;;
          *"get "*) echo '{"items":[]}';;
          *) exit 2;;
        esac
        """#.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let connection = DesktopConnection(context: .init(name: "qa", context: .init(cluster: "qa", user: "tester", namespace: "qa")),
                                           executable: script.path, environment: ["PATH": "/usr/bin:/bin"])
        func analyze(_ reference: DesktopResourceReference) async throws -> ResourceOperationImpact {
            try await ResourceOperationImpact.analyze(.init(connection: connection, resource: reference))
        }
        let storage = try await analyze(pvc)
        MaintenanceSmoke.check(storage.mounted && storage.messages.contains(where: { $0.contains("reclaimPolicy = Delete") })
            && policy.deletionBlock(for: pvc, impact: storage) != nil, "PVC user, PV and destructive reclaim policy")
        let config = try await analyze(ref(.configmaps))
        MaintenanceSmoke.check(config.messages.contains("Pod/consumer") && config.messages.contains("Deployment/web"),
                               "ConfigMap consumers include Pods and workload templates")
        let secret = try await analyze(ref(.secrets))
        MaintenanceSmoke.check(secret.unknown && !secret.messages.joined().contains("DO-NOT-LEAK")
            && policy.deletionBlock(for: ref(.secrets), impact: secret) != nil, "Incomplete analysis remains private and blocks high risk")
        let disruption = try await analyze(pod)
        MaintenanceSmoke.check(disruption.messages.contains(where: { $0.contains("PDB/budget") }) &&
            disruption.messages.contains(where: { $0.contains("emptyDir") }), "Direct deletion identifies PDB and ephemeral data")
        let stateful = try await analyze(ref(.statefulsets))
        MaintenanceSmoke.check(stateful.messages.contains("PVC/demo") && stateful.messages.contains("HPA/autoscale")
            && stateful.messages.contains("PVC · whenDeleted = Delete"), "StatefulSet PVC retention, claims and autoscaler")
        let role = try await analyze(ref(.roles))
        MaintenanceSmoke.check(role.messages.contains(where: { $0.contains("RoleBinding/team") && $0.contains("ops") }),
                               "Role impact includes bindings and subjects")
        let ingress = try await analyze(ref(.ingresses))
        MaintenanceSmoke.check(ingress.messages.contains(where: { $0.contains("web.example.org/shop") && $0.contains("shop") })
            && ingress.messages.contains(where: { $0.contains("fallback") }), "Ingress paths and default backend")
        print("PASS context operation policy, PVC, config consumers, incomplete references, Secret privacy, Pod, StatefulSet, Role and Ingress impact")
    }

    static func kind(connection: DesktopConnection, namespace: String) async throws {
        let env = ProcessInfo.processInfo.environment
        guard connection.context.name.hasPrefix("kind-leodeck-e2e-"), namespace == "e2e-cluster-ui",
              env["LEODECK_KIND_E2E_CONTEXT"] == connection.context.name,
              let config = env["LEODECK_KIND_E2E_ADMIN"], config == connection.environment["KUBECONFIG"] else {
            throw DesktopReadError("Expected the disposable operation-policy test namespace")
        }
        // Create a prebound PV on the disposable kind node only. The test never deletes the claim or evicts the Pod.
        let pv = #"""
        {"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":"risk-pv"},"spec":{
          "capacity":{"storage":"1Mi"},"storageClassName":"","accessModes":["ReadWriteOnce"],
          "persistentVolumeReclaimPolicy":"Delete","claimRef":{"namespace":"e2e-cluster-ui","name":"risk-data"},
          "hostPath":{"path":"/tmp/leodeck-kind-risk-pv","type":"DirectoryOrCreate"}}}
        """#
        let createPV = try await CommandRunner.runInMemory(connection.command(["create", "-f", "-"]), input: Data(pv.utf8))
        guard createPV.succeeded else { throw DesktopReadError(result: createPV) }
        let source = #"""
        {"apiVersion":"v1","kind":"List","items":[
        {"apiVersion":"v1","kind":"PersistentVolumeClaim","metadata":{"name":"risk-data"},"spec":{"volumeName":"risk-pv","storageClassName":"","accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"1Mi"}}}},
        {"apiVersion":"policy/v1","kind":"PodDisruptionBudget","metadata":{"name":"risk-budget"},"spec":{"minAvailable":1,"selector":{"matchLabels":{"app":"risk"}}}},
        {"apiVersion":"v1","kind":"Pod","metadata":{"name":"risk-consumer","labels":{"app":"risk"}},"spec":{"containers":[{"name":"reader",
         "image":"docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec",
         "command":["sleep","3600"],"volumeMounts":[{"name":"disk","mountPath":"/data","readOnly":true}]}],"volumes":[{"name":"disk","persistentVolumeClaim":{"claimName":"risk-data"}}]}}
        ]}
        """#
        let command = connection.command(["create", "-f", "-"], namespace: ["--namespace", namespace])
        let created = try await CommandRunner.runInMemory(command, input: Data(source.utf8))
        guard created.succeeded else { throw DesktopReadError(result: created) }
        let wait = connection.command(["wait", "--for=condition=Ready", "pod/risk-consumer", "--timeout=60s"],
                                      namespace: ["--namespace", namespace], requestTimeout: "65s")
        let ready = try await CommandRunner.runInMemory(wait, timeout: 70)
        guard ready.succeeded else { throw DesktopReadError(result: ready) }
        let observed = connection.command(["wait", "--for=jsonpath={.status.currentHealthy}=1", "pdb/risk-budget", "--timeout=30s"],
                                          namespace: ["--namespace", namespace], requestTimeout: "35s")
        let budget = try await CommandRunner.runInMemory(observed, timeout: 40)
        guard budget.succeeded else { throw DesktopReadError(result: budget) }
        func checkImpact(_ kind: DesktopResourceKind, _ name: String) async throws -> ResourceOperationImpact {
            let ref = DesktopResourceReference(kind: kind, name: name, namespace: namespace, uid: nil)
            return try await ResourceOperationImpact.analyze(.init(connection: connection, resource: ref))
        }
        let storage = try await checkImpact(.persistentvolumeclaims, "risk-data")
        let disruption = try await checkImpact(.pods, "risk-consumer")
        guard storage.mounted, storage.messages.contains(where: { $0.contains("PV/risk-pv") && $0.contains("Delete") }),
              disruption.messages.contains(where: { $0.contains("PDB/risk-budget") }) else {
            throw DesktopReadError("Expected PVC and PDB impact matches")
        }
        let body = #"{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"risk-consumer","namespace":"e2e-cluster-ui"}}"#
        let path = "/api/v1/namespaces/\(namespace)/pods/risk-consumer/eviction?dryRun=All"
        let eviction = connection.command(["create", "--raw", path, "-f", "-"])
        let denied = try await CommandRunner.runInMemory(eviction, input: Data(body.utf8))
        guard !denied.succeeded, !denied.timedOut, denied.errorText.localizedCaseInsensitiveContains("disruption budget") else {
            throw DesktopReadError("Expected disruption budget to deny server dry-run eviction: " + denied.errorText)
        }
        print("PASS kind E2E: bound PVC with Delete reclaim and PDB denial on server dry-run eviction")
    }
}
