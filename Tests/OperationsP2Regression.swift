import Darwin
import Foundation

extension MaintenanceSmoke {
    static func verifyOperationsP2Regression(in root: URL) async throws {
        let kubectl = root.appendingPathComponent("kubectl-p2.py").path
        let prefs = EnvironmentFiles(directory: root.appendingPathComponent("p2-regression"))
        var settings = Preferences()
        settings.kubectlExecutable = kubectl
        settings.kubeconfig = root.appendingPathComponent("p2-fixture-config.json").path
        try prefs.save(settings)

        let model = WorkbenchModel(files: prefs)
        let registry = MaintenanceSessions(workbench: model)
        await model.refresh()
        let dev = try requireP2(model.contexts.first { $0.name == "dev-fixture" })
        let prod = try requireP2(model.contexts.first { $0.name == "prod-fixture" })
        let devConnection = try requireP2(model.connection(for: dev))
        let prodConnection = try requireP2(model.connection(for: prod))
        try await verifyDrainSafety(in: root, connection: devConnection)
        try await verifyReadOnlyForwards(in: root, model: model, registry: registry,
                                         dev: devConnection, prod: prodConnection)
        print("PASS drain Node identity and cordon checks, accepted eviction count, and read-only forward shutdown")
        try await verifyPodMaintenance(in: root, connection: devConnection)
        print("PASS Pod eviction RBAC, PDB, identity, recovery and owning workload restart")
    }

    private static func verifyPodMaintenance(in root: URL, connection: DesktopConnection) async throws {
        let state = root.appendingPathComponent("p2-state.json")
        let original = try Data(contentsOf: state)
        defer { try? original.write(to: state, options: .atomic) }
        func configure(_ mode: String = "deployment", _ options: [String: Bool] = [:]) throws {
            var values: [String: Any] = options
            values["pod_rebuild"] = mode
            try JSONSerialization.data(withJSONObject: values).write(to: state, options: .atomic)
        }
        func applied(_ key: String) throws -> Bool {
            let values = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
            return values?[key] as? Bool == true
        }
        let target = MaintenanceTarget(connection: connection, resource: .init(
            kind: .pods, name: "rebuildable", namespace: "qa", uid: "\(connection.context.name)-qa-Pod-rebuildable"))
        let request = PodRebuildRequest(target: target, workspaceNamespace: .named("qa"))
        for (mode, reason) in [("bare", "无控制器"), ("job", "属于 Job"), ("empty_dir", "emptyDir")] {
            try configure(mode)
            try await expectError(reason) { _ = try await PodMaintenance.prepare(request) }
        }
        try configure("deployment", ["pod_eviction_denied": true])
        try await expectError("权限不足") { _ = try await PodMaintenance.prepare(request) }

        try configure()
        let preview = try await PodMaintenance.prepare(request)
        check(preview.workload.kind == .deployments && preview.workload.name == "app" && preview.replicas.ready == 1,
              "a Pod is resolved through the owning ReplicaSet to its Deployment")
        try await expectError("只读模式") {
            try await PodMaintenance.rebuild(request, preview: preview, validate: { throw ConfigurationFailure.readOnly })
        }
        try configure("deployment", ["pod_rebuild_replaced": true])
        try await expectError("资源身份") { try await PodMaintenance.rebuild(request, preview: preview, validate: {}) }
        try configure("deployment", ["pod_rebuild_pdb": true])
        try await expectError("PodDisruptionBudget") { try await PodMaintenance.rebuild(request, preview: preview, validate: {}) }
        let evictedAfterRejection = try applied("pod_rebuild_evicted")
        check(!evictedAfterRejection, "PDB denial sends no replacement write")

        try configure("deployment", ["pod_rebuild_pending": true])
        try await PodMaintenance.rebuild(request, preview: preview, validate: {})
        var originalRemoved = false
        let pending = try await PodMaintenance.waitForRecovery(request, preview: preview, wait: .zero) { originalRemoved = true }
        check(originalRemoved && pending == nil, "accepted eviction and removal do not imply available replica recovery")

        try configure("stateful")
        let stateful = try await PodMaintenance.prepare(request)
        let statefulRestart = MaintenanceRequest(action: .restart, target: .init(connection: connection, resource: stateful.workload))
        let statefulRestartPreview = try await WorkloadMaintenance.prepare(statefulRestart)
        check(statefulRestartPreview.updateStrategy == "OnDelete", "OnDelete is available in the restart preview")
        try await PodMaintenance.rebuild(request, preview: stateful, validate: {})
        originalRemoved = false
        let recovered = try await PodMaintenance.waitForRecovery(request, preview: stateful, wait: .zero) { originalRemoved = true }
        check(originalRemoved && recovered?.ready == 1, "StatefulSet recovery recognizes a ready same-name Pod with a new UID")

        try configure()
        let owner = try await PodMaintenance.workload(for: target)
        let restart = MaintenanceRequest(action: .restart, target: .init(connection: connection, resource: owner))
        let rollout = try await WorkloadMaintenance.prepare(restart)
        try await WorkloadMaintenance.execute(restart, preview: rollout, value: "")
        let restarted = try applied("pod_workload_restarted")
        check(restarted && owner == preview.workload, "restart patches the owning workload template")
    }

    private static func verifyDrainSafety(in root: URL, connection: DesktopConnection) async throws {
        let state = root.appendingPathComponent("p2-state.json")
        func configure(_ changes: [String: Any] = [:]) throws {
            let initial: [String: Any] = ["cordoned": true, "two_pods": true]
            let data = try JSONSerialization.data(withJSONObject: initial.merging(changes) { _, new in new })
            try data.write(to: state, options: .atomic)
        }
        func outcomes() throws -> [String: Any] {
            try requireP2(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        }
        func sentEvictions() throws -> Int {
            let log = try String(contentsOf: root.appendingPathComponent("p2-commands.jsonl"), encoding: .utf8)
            return log.split(whereSeparator: \.isNewline).count { $0.contains("\"command\": \"create\"") && $0.contains("/eviction") }
        }

        for transition in ["uncordon", "replace"] {
            try configure()
            let node = try await DesktopResourceReader.list(.nodes, in: connection, namespace: .all)
            let target = MaintenanceTarget(connection: connection, resource: node[0].reference)
            let request = NodeMaintenanceRequest(action: .drain, target: target)
            let preview = try await NodeMaintenance.prepare(request)
            check(preview.isCordoned, "the Node was already cordoned when reviewed")
            try configure(["change_after_pod_read": transition])
            let previous = try sentEvictions()
            try await expectError("已确认接受的驱逐请求：0") {
                _ = try await NodeMaintenance.execute(request, preview: preview, validate: {})
            }
            let result = try outcomes()
            let sent = try sentEvictions()
            check(result["evicted"] == nil && result["evicted_two"] == nil && sent == previous,
                  "an uncordon or Node replacement during the confirmation list prevents all evictions")
        }

        try configure()
        let nodes = try await DesktopResourceReader.list(.nodes, in: connection, namespace: .all)
        let target = MaintenanceTarget(connection: connection, resource: nodes[0].reference)
        let request = NodeMaintenanceRequest(action: .drain, target: target)
        let preview = try await NodeMaintenance.prepare(request)
        try configure(["uncordon_after_eviction": true])
        let previous = try sentEvictions()
        try await expectError("已确认接受的驱逐请求：1") {
            _ = try await NodeMaintenance.execute(request, preview: preview, validate: {})
        }
        let partial = try outcomes()
        let sent = try sentEvictions()
        check(partial["evicted"] as? Bool == true && partial["evicted_two"] == nil && sent == previous + 1,
              "a midway uncordon preserves the first accepted eviction and prevents the second")
    }

    private static func verifyReadOnlyForwards(in root: URL, model: WorkbenchModel, registry: MaintenanceSessions,
                                               dev: DesktopConnection, prod: DesktopConnection) async throws {
        let identityStarted = root.appendingPathComponent("p2-forward-identity-started")
        let identityProceed = root.appendingPathComponent("p2-forward-identity-proceed")
        defer {
            try? Data().write(to: identityProceed)
            registry.stopAll()
        }
        func target(_ connection: DesktopConnection) -> MaintenanceTarget {
            MaintenanceTarget(connection: connection, resource: .init(kind: .pods, name: "alpha", namespace: "qa",
                                                                       uid: "\(connection.context.name)-qa-Pod-alpha"))
        }
        func start(_ connection: DesktopConnection, port: Int) throws -> ForwardSession {
            let target = target(connection)
            let ports = try requireP2(ForwardPorts(local: String(port), remote: "8080", namedPorts: []))
            return try registry.start(target, uid: try requireP2(target.resource.uid), ports: ports)
        }

        // Keep a session tied to an earlier file list for the same effective target.
        var earlierEnvironment = dev.environment
        earlierEnvironment["KUBECONFIG"] = root.appendingPathComponent("p2-previous-file-list.json").path
        let earlierScope = DesktopConnection(context: dev.context, executable: dev.executable,
            environment: earlierEnvironment, environmentOverrides: dev.environmentOverrides,
            kubeconfigSnapshot: dev.kubeconfigSnapshot, readOnlyPolicyTarget: dev.readOnlyPolicyTarget)
        let existing = try start(earlierScope, port: 19071)
        let unaffected = try start(prod, port: 19072)
        try await wait { existing.state == .listening && unaffected.state == .listening }

        var slowEnvironment = dev.environment
        slowEnvironment["P2_PAUSE_FORWARD_IDENTITY"] = "1"
        let slow = DesktopConnection(context: dev.context, executable: dev.executable, environment: slowEnvironment,
            environmentOverrides: dev.environmentOverrides, kubeconfigSnapshot: dev.kubeconfigSnapshot,
            readOnlyPolicyTarget: dev.readOnlyPolicyTarget)
        let pending = try start(slow, port: 19073)
        var identityPID: Int32?
        try await wait {
            identityPID = (try? String(contentsOf: identityStarted, encoding: .utf8)).flatMap(Int32.init)
            return identityPID != nil
        }
        let processID = try requireP2(identityPID)
        check(pending.state == .starting, "the pending forward has only begun its identity read")

        let scope = model.contextScope(for: dev.context)
        check(model.saveContextSettings(displayName: nil, readOnly: true, for: scope), "the protected Context saves")
        try await expectError("只读模式") { _ = try start(dev, port: 19074) }
        try await wait { existing.state == .stopped && pending.state == .stopped }
        check(existing.statusText.contains("只读模式") && pending.statusText.contains("只读模式")
              && unaffected.state == .listening && registry.activeCount == 1,
              "changing policy stops only participating scopes and records the reason")

        check(model.saveContextSettings(displayName: nil, readOnly: false, for: scope), "the writable Context saves")
        try Data().write(to: identityProceed)
        try await wait { kill(processID, 0) == -1 && errno == ESRCH }
        let commands = try String(contentsOf: root.appendingPathComponent("p2-commands.jsonl"), encoding: .utf8)
        let blockedLaunches = commands.split(whereSeparator: \.isNewline).filter {
            $0.contains("\"command\": \"port-forward\"") && ($0.contains("19073:8080") || $0.contains("19074:8080"))
        }
        check(blockedLaunches.isEmpty, "neither the cancelled preflight nor the rejected start launches a forward")
        unaffected.stop()
        try await wait { !unaffected.active }
    }

    private static func requireP2<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
}
