import Darwin
import Foundation
import Synchronization

@main
@MainActor
struct MaintenanceSmoke {
    private static let fixturePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try verifyPreferences(in: root)
        verifyDesktopBetaPreferences()
        try await verifyUpdateChecks()
        verifyLogLevels()
        verifyPodDescribe()
        try verifyResourceDiscovery()
        try await verifyYAMLEditing()
        try await verifyResourceMutations(in: root)
        try await verifyP2(in: root)
        try await verifyP3(in: root)
        try await verifyP4(in: root)
        let fixture = root.appendingPathComponent("kubectl-maintenance.py").path
        let state = root.appendingPathComponent("state.json")
        let commandLog = root.appendingPathComponent("commands.jsonl")
        func configure(_ values: [String: Any] = [:]) throws {
            try JSONSerialization.data(withJSONObject: values).write(to: state, options: .atomic)
        }
        func scope(_ context: String, _ namespace: String, _ kind: DesktopResourceKind = .deployments,
                   _ name: String = "worker", uid: String? = nil) -> MaintenanceTarget {
            let context = KubernetesContext(name: context, context: .init(cluster: context, user: "fixture", namespace: namespace))
            let connection = DesktopConnection(context: context, executable: fixture, environment: [
                "PATH": fixturePath, "KUBECONFIG": root.appendingPathComponent("fake-kubeconfig").path,
                "AWS_PROFILE": "fixture-only"
            ])
            return MaintenanceTarget(connection: connection, resource: .init(kind: kind, name: name, namespace: namespace,
                                                                           uid: uid ?? "\(context.name)-\(namespace)-\(name)"))
        }

        let dev = scope("dev-fixture", "dev")
        let prod = scope("prod-fixture", "prod")
        let restricted = scope("limited-fixture", "restricted")
        let restart = MaintenanceRequest(action: .restart, target: dev)
        let scale = MaintenanceRequest(action: .scale, target: prod)
        let rollback = MaintenanceRequest(action: .rollback, target: dev)

        try configure()
        let restartPreview = try await WorkloadMaintenance.prepare(restart)
        let scalePreview = try await WorkloadMaintenance.prepare(scale)
        check(restartPreview.uid == "dev-fixture-dev-worker", "dev workload identity")
        check(scalePreview.uid == "prod-fixture-prod-worker" && scalePreview.replicas == 3, "prod preview")
        try await WorkloadMaintenance.execute(restart, preview: restartPreview, value: "")
        try await WorkloadMaintenance.execute(scale, preview: scalePreview, value: "0")
        let rollbackPreview = try await WorkloadMaintenance.prepare(rollback)
        check(rollbackPreview.revisions.map(\.id) == [5, 2] && rollbackPreview.currentRevision == 5, "only owned revisions")
        try await WorkloadMaintenance.execute(rollback, preview: rollbackPreview, value: "2")

        let db = scope("dev-fixture", "dev", .statefulsets, "db")
        let ds = scope("dev-fixture", "dev", .daemonsets, "daemon")
        for target in [db, ds] {
            try configure(["history_owner": target.resource.name])
            let request = MaintenanceRequest(action: .rollback, target: target)
            let history = try await WorkloadMaintenance.prepare(request)
            check(history.currentRevision == 5 && history.revisions.map(\.id) == [5, 2], "ControllerRevision history")
            try await WorkloadMaintenance.execute(request, preview: history, value: "2")
        }

        try configure(["denied_verbs": ["patch"]])
        try await expectError("权限不足") {
            _ = try await WorkloadMaintenance.prepare(MaintenanceRequest(action: .restart, target: restricted))
        }
        try configure(["denied_verbs": ["update"]])
        try await expectError("scale") { _ = try await WorkloadMaintenance.prepare(scale) }
        try configure(["authorization_failure": true])
        try await expectError("权限不足") { _ = try await WorkloadMaintenance.prepare(restart) }
        try configure(["replacement": true])
        try await expectError("资源身份") { _ = try await WorkloadMaintenance.prepare(restart) }
        try configure(["wrong_namespace": true])
        try await expectError("资源身份") { _ = try await WorkloadMaintenance.prepare(restart) }
        try configure(["paused": true])
        try await expectError("已暂停") { _ = try await WorkloadMaintenance.prepare(restart) }
        try configure(["conflict": true])
        try await expectError("确认后已变更") { try await WorkloadMaintenance.execute(restart, preview: restartPreview, value: "") }
        try configure(["stale_scale": true])
        try await expectError("确认后已变更") { try await WorkloadMaintenance.execute(scale, preview: scalePreview, value: "4") }
        try configure(["replaced_scale": true])
        try await expectError("确认后已变更") { try await WorkloadMaintenance.execute(scale, preview: scalePreview, value: "4") }
        try configure(["deny_write": true])
        try await expectError("权限不足") { try await WorkloadMaintenance.execute(scale, preview: scalePreview, value: "4") }
        try await expectError("目标已变更") { try await WorkloadMaintenance.execute(scale, preview: restartPreview, value: "4") }

        let service = scope("prod-fixture", "prod", .services, "http")
        let pod = scope("dev-fixture", "dev", .pods, "worker")
        let registry = MaintenanceSessions()
        defer { registry.stopAll() }
        try configure()
        let svcPreview = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service))
        check(svcPreview.namedPorts == ["http"], "service named ports")
        check(svcPreview.forwardPorts.map { $0.argument(for: .services) } == ["http", "8443", "9900"],
              "forward suggestions include named and numeric TCP ports only")
        check(svcPreview.forwardPorts.map(\.targetPort) == ["web", "9443", "9900"],
              "Service preview reflects named, numeric and omitted target ports")
        let servicePorts = svcPreview.forwardPorts.map(\.number)
        check(ForwardPorts(local: "", remote: "80", namedPorts: svcPreview.namedPorts, allowedRemotePorts: servicePorts)?.argument == ":80"
              && ForwardPorts(local: "", remote: "8080", namedPorts: svcPreview.namedPorts, allowedRemotePorts: servicePorts) == nil
              && ForwardPorts(local: "", remote: "9000", namedPorts: svcPreview.namedPorts, allowedRemotePorts: servicePorts) == nil,
              "Service validation accepts declared TCP Service ports and rejects backend and UDP port numbers")
        try configure(["headless_service": true])
        let headless = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service))
        check(headless.forwardPorts.map(\.targetPort) == ["80", "8443", "9900"], "headless Service follows kubectl mapping")
        try configure(["numeric_port_name": true, "mixed_protocol_ports": true])
        let mixedService = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service))
        let dns = mixedService.forwardPorts.first { $0.number == 53 }
        check(dns?.targetPort == "8053" && dns?.hasConflictingTarget == true,
              "port mapped by kubectl to a preceding different protocol target is displayed but unavailable")
        let availableServicePorts = mixedService.availableForwardPorts.map(\.number)
        check(availableServicePorts.contains(54) && availableServicePorts.contains(55)
              && !availableServicePorts.contains(53) && !mixedService.namedPorts.contains("dns-tcp"),
              "blocked Service mapping is excluded from number and name input while equivalent and TCP-first mappings remain available")
        let numericName = mixedService.forwardPorts.first { $0.number == 80 }
        check(numericName?.name == "8443" && numericName?.argument(for: .services) == "80" && numericName?.matches("8443") == false,
              "selecting a numeric Service port name uses its own port number")
        try configure(["headless_service": true, "mixed_protocol_ports": true])
        let mixedHeadless = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service))
        check(mixedHeadless.availableForwardPorts.contains { $0.number == 53 && $0.targetPort == "53" },
              "headless Service ignores competing targetPorts")
        try configure()
        let podPreview = try await WorkloadMaintenance.prepare(.init(action: .forward, target: pod))
        check(podPreview.forwardPorts == [
            .init(number: 8080, name: "web", container: "api", targetPort: nil, hasConflictingTarget: false),
            .init(number: 9100, name: nil, container: "metrics", targetPort: nil, hasConflictingTarget: false),
            .init(number: 9300, name: "proxy", container: "proxy", targetPort: nil, hasConflictingTarget: false),
        ], "live Pod TCP declarations preserve numbers, names and declaring containers")
        try configure(["duplicate_pod_port_names": true])
        let duplicatePod = try await WorkloadMaintenance.prepare(.init(action: .forward, target: pod))
        check(duplicatePod.forwardPorts.filter { $0.name == "web" }.map { $0.argument(for: .pods) } == ["8080", "9100"],
              "concrete Pod rows select their own port number when two containers declare the same port name")
        try configure(["no_pod_ports": true])
        let podWithoutPorts = try await WorkloadMaintenance.prepare(.init(action: .forward, target: pod))
        check(podWithoutPorts.forwardPorts.isEmpty
              && ForwardPorts(local: "", remote: "7000", namedPorts: podWithoutPorts.namedPorts)?.argument == ":7000",
              "Pod without declarations still accepts a manually entered port with automatic local assignment")
        try configure()
        let auto = ForwardPorts(local: "", remote: "http", namedPorts: svcPreview.namedPorts)!
        check(auto.argument == ":http", "automatic local port")
        var startupStates: [ForwardSession.State] = []
        try registry.start(service, uid: svcPreview.uid, ports: auto) { startupStates.append($0.state) }
        try await wait { registry.forwards.first?.state == .listening }
        let session = registry.forwards[0]
        check(registry.activeCount == 1 && session.address == "127.0.0.1:52643", "forward state")
        check(session.binding == .init(local: 52643, remote: 8080) && startupStates == [.listening],
              "session reports the actual local and resolved remote port on startup")
        check(ForwardSession.advertisedBinding(in: "Forwarding from 127.0.0.1:52643 -> 8") == nil,
              "partial subprocess output cannot truncate the reported remote port")
        let fixed = ForwardPorts(local: "52643", remote: "8080", namedPorts: [])!
        try await expectError("已被") { try registry.start(pod, uid: pod.resource.uid!, ports: fixed) }
        let processId = try String(contentsOf: root.appendingPathComponent("stream.pid"), encoding: .utf8)
        session.stop()
        try await wait { session.state == .stopped && registry.activeCount == 0 }
        check(startupStates == [.listening], "startup completion is delivered once")
        check(kill(Int32(processId)!, 0) == -1 && errno == ESRCH, "stop terminates kubectl")
        registry.remove(session)
        check(registry.forwards.isEmpty, "remove completed session")

        let workloadPreview = try await WorkloadMaintenance.prepare(.init(action: .forward, target: dev))
        check(workloadPreview.forwardPorts.map(\.number) == [7070], "automatic workload target offers template ports")
        let candidates = try await WorkloadMaintenance.runningForwardPods(for: dev, uid: workloadPreview.uid)
        check(candidates.map(\.name) == ["worker-blue", "worker-canary"] && candidates.allSatisfy { $0.namespace == "dev" },
              "Pod choices are limited to the workload scope and have stable names")
        let chosen = MaintenanceTarget(connection: dev.connection, resource: candidates[1])
        let chosenPreview = try await WorkloadMaintenance.prepare(.init(action: .forward, target: chosen))
        check(chosenPreview.forwardPorts.first?.number == 8079, "selected Pod supplies live ports instead of template ports")
        let chosenPorts = ForwardPorts(local: "", remote: chosenPreview.forwardPorts[0].argument(for: .pods),
                                       namedPorts: chosenPreview.namedPorts)!
        let chosenSession = try registry.start(chosen, uid: chosenPreview.uid, ports: chosenPorts)
        try await wait { chosenSession.state == .listening }
        check(chosenSession.binding?.remote == 8079, "explicit Pod forwards to the selected Pod’s resolved port")
        chosenSession.stop()
        try await wait { chosenSession.state == .stopped }
        registry.remove(chosenSession)
        try await expectError("同名资源") { _ = try await WorkloadMaintenance.runningForwardPods(for: dev, uid: "old-workload-uid") }
        try configure(["no_running_pod": true])
        let emptyCandidates = try await WorkloadMaintenance.runningForwardPods(for: dev, uid: workloadPreview.uid)
        check(emptyCandidates.isEmpty, "workload can have no selectable running Pod")
        try configure(["replacement": true])
        try await expectError("资源身份") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: chosen)) }
        try configure()

        let terminalForward = CommandPreset.forward
        check(terminalForward.kubectlArguments(resource: "pods/worker", container: "", number: ":") == nil
              && terminalForward.kubectlArguments(resource: "services/http", container: "", number: ":http")?.last == ":http"
              && terminalForward.kubectlArguments(resource: "pods/worker", container: "", number: "9000:8080")?.last == "9000:8080",
              "menu terminal command requires a target and accepts automatic or fixed local ports")

        try configure(["denied_verbs": ["create", "get"]])
        try await expectError("portforward") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: pod)) }
        try await expectError("pods/exec") { try await WorkloadMaintenance.requirePodStreamAccess("exec", target: pod) }
        try configure(["denied_verbs": ["create"]])
        try await expectError("pods/attach") { try await WorkloadMaintenance.requirePodStreamAccess("attach", target: pod) }
        _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: pod))
        try configure(["selectorless_service": true])
        try await expectError("Pod 选择器") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service)) }
        try configure(["denied_verbs": ["list"]])
        try await expectError("list pods") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: service)) }
        let interactive = PodResult.Container(name: "worker", role: "", image: "", state: "Running", restarts: 0,
                                              isRunning: true, stdin: true, tty: true)
        let shell = DesktopContainerOperation.shell.command(for: pod, container: interactive)
        check(shell.arguments == ["--context", "dev-fixture", "--request-timeout=0", "--namespace", "dev",
                                   "exec", "pods/worker", "--container", "worker", "-i", "-t", "--", "/bin/sh"],
              "the non-default namespace must be before the remote shell delimiter")
        var terminalOutput = ""
        var terminalExit: Int32?
        let terminal = try DesktopPTY(shell) { data in
            DispatchQueue.main.async { terminalOutput += String(decoding: data, as: UTF8.self) }
        } didExit: { status in
            DispatchQueue.main.async { terminalExit = status }
        }
        defer { terminal.stop() }
        try await wait { terminalOutput.contains("fixture-shell-ready") || terminalExit != nil }
        check(terminalExit == nil, "the shell is awaiting input")
        terminal.send("hello\n")
        try await wait { terminalExit != nil }
        check(terminalExit == 0 && terminalOutput.contains("fixture-received:hello"), "Shell reads and writes via the PTY")
        var outputOnly = interactive
        outputOnly.stdin = false
        let attach = DesktopContainerOperation.attach.command(for: pod, container: outputOnly)
        check(Array(attach.arguments.suffix(4)) == ["attach", "pods/worker", "--container", "worker"],
              "attach without stdin does not request input or a TTY")
        try configure(["replacement": true])
        try registry.start(pod, uid: pod.resource.uid!, ports: fixed)
        try await wait { registry.forwards.first?.state.failed == true }
        check(registry.forwards[0].state.text.contains("资源身份"), "replacement Pod never streams")
        try configure(["deny_stream": true])
        try registry.start(pod, uid: pod.resource.uid!, ports: fixed)
        try await wait { registry.forwards.first?.state.failed == true }
        check(registry.forwards[0].state.text.contains("权限不足"), "server-side reject")
        try configure(["port_conflict": true])
        try registry.start(pod, uid: pod.resource.uid!, ports: fixed) { startupStates.append($0.state) }
        try await wait { registry.forwards.first?.state.failed == true }
        check(registry.forwards[0].state.text == "无法绑定本机端口", "external port conflict")
        check(startupStates == [.listening, .bindingFailed], "external port conflict is delivered to the open form")
        try configure(["no_running_pod": true])
        try registry.start(service, uid: svcPreview.uid, ports: auto)
        try await wait { registry.forwards.first?.state.failed == true }
        check(registry.forwards[0].state.text.contains("运行中 Pod"), "reports that no running Pod was selected")
        check(ForwardPorts(local: "70000", remote: "443", namedPorts: []) == nil, "invalid port rejected")
        check(registry.records.contains(where: { $0.target.contains("prod-fixture / prod") }), "scoped activity")

        try configure()
        let wrapper = root.appendingPathComponent("kubectl-wrapper")
        try #"""
        #!/bin/sh
        "$(dirname "$0")/kubectl-maintenance.py" "$@" &
        wait $!
        """#.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let wrapped = MaintenanceTarget(connection: .init(context: pod.connection.context, executable: wrapper.path,
                                                             environment: pod.connection.environment), resource: pod.resource)
        try registry.start(wrapped, uid: pod.resource.uid!, ports: fixed)
        try await wait { registry.forwards.first?.state == .listening }
        let childId = try String(contentsOf: root.appendingPathComponent("stream.pid"), encoding: .utf8)
        registry.stopAll()
        try await wait { registry.forwards.first?.state == .stopped && kill(Int32(childId)!, 0) == -1 && errno == ESRCH }

        let lines = try String(contentsOf: commandLog, encoding: .utf8).split(whereSeparator: \.isNewline)
        let calls = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        let patches = calls.filter { $0["command"] as? String == "patch" }
        let restartPatch = patches[0]["patch"] as! [[String: Any]]
        let metadata = restartPatch[2]["value"] as! [String: Any]
        let annotations = metadata["annotations"] as! [String: String]
        check(annotations["keep"] == "value" && annotations["kubectl.kubernetes.io/restartedAt"] != nil, "restart preserves metadata")
        let deploymentPatch = patches[1]["patch"] as! [[String: Any]]
        let revisionTemplate = deploymentPatch[2]["value"] as! [String: Any]
        let labels = (revisionTemplate["metadata"] as! [String: Any])["labels"] as! [String: String]
        check(labels["pod-template-hash"] == nil, "deployment selector hash removed")
        let restored = deploymentPatch[3]["value"] as! [String: String]
        check(restored["fixture.example/change"] == "restored" && restored["kubectl.kubernetes.io/last-applied-configuration"] == "retained",
              "deployment rollback annotations")
        let scaleOperations = calls.filter { $0["command"] as? String == "replace" }
        check((scaleOperations.first?["patch"] as? [String: Any])?["spec"] as? [String: Int] == ["replicas": 0], "scale to zero uses guarded payload")
        check(scaleOperations.allSatisfy { $0["context"] as? String == "prod-fixture" && $0["namespace"] as? String == "prod" },
              "scale never crosses contexts")
        let streams = calls.filter { $0["command"] as? String == "port-forward" }
        check(streams.count == 6 && streams[0]["namespace"] as? String == "prod", "no stream for replaced Pod")
        let chosenArgs = streams[1]["args"] as? [String] ?? []
        check(chosenArgs.contains("pods/worker-canary") && chosenArgs.contains(":8079"),
              "explicit workload Pod selection streams directly to the chosen Pod")
        print("PASS restart, scaling, Deployment/StatefulSet/DaemonSet rollback, RBAC, UID/version conflicts, scoped forwarding, resource changes, RBAC relations, batch partial failure and node maintenance")
    }

    static func verifyYAMLEditing() async throws {
        let sample = """
        ---
        spec:
          list: ['a:b', true, 42, null]
          url: https://example.com/#keep # actual comment
          script: |-
            # belongs to the string: true
          more: >2-
            line: 1
          "quoted-key": "keep # and :"
          broken: "typing
        """
        let source = sample as NSString
        let tokens = YAMLSyntax.tokens(in: sample)
        func has(_ kind: YAMLSyntax.Kind, _ text: String) -> Bool {
            tokens.contains { $0.kind == kind && source.substring(with: $0.range) == text }
        }
        check(has(.directive, "---") && has(.key, "\"quoted-key\"") && has(.number, "42")
              && has(.literal, "true") && has(.literal, "null"), "YAML syntax categories")
        check(has(.string, "'a:b'") && has(.string, "https://example.com/#keep") && has(.comment, "# actual comment")
              && has(.string, "# belongs to the string: true") && has(.string, "line: 1")
              && has(.string, "\"typing"), "YAML comments, block content and unfinished quotes")

        let unicode = "apiVersion: v1\r\nspec: {\"中😀\": 1, value: 2, value: 3}\r\n"
        do {
            _ = try await ConfigurationYAMLParser.parseEditing(unicode, resource: true)
            check(false, "YAML duplicate key rejected")
        } catch let issue as YAMLDiagnostic {
            let source = unicode as NSString
            let lines = YAMLSourceLines(source)
            let location = issue.position.flatMap { lines.range(at: $0, in: source)?.location }
            check(issue.position?.line == 2 && location == source.range(of: "value: 3").location,
                  "YAML duplicate key points to the second key after CJK and emoji using UTF-16")
            check(lines.starts.last == source.length && lines.number(at: source.length) == 3, "YAML CRLF and trailing line")
        }
        do {
            _ = try await ConfigurationYAMLParser.parseEditing("spec: [1,\n", resource: true)
            check(false, "YAML unfinished list rejected")
        } catch let issue as YAMLDiagnostic {
            check(issue.position?.line == 2, "YAML parser diagnoses malformed syntax")
        }
        do {
            _ = try await ConfigurationYAMLParser.parseEditing("date: 2026-11-30\n", resource: true)
            check(false, "YAML cannot convert a native date to Kubernetes JSON")
        } catch let issue as YAMLDiagnostic {
            check(issue.position == YAMLPosition(line: 1, column: 7), "YAML unsupported scalar points to the value")
        }

        let metadata = KubernetesConfiguration.Metadata(name: "sample", namespace: "qa", uid: "fixture", resourceVersion: "1")
        let config = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                             data: nil, binaryData: nil, immutable: nil)
        let header = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: sample, namespace: qa}\n"
        do {
            _ = try await config.parseYAML(header + "data:\n  app.flag: true\n", operation: .edit)
            check(false, "ConfigMap rejects boolean values")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["data", "app.flag"] && issue.position == YAMLPosition(line: 5, column: 3),
                  "ConfigMap data type failure points to the exact dotted key")
        }
        let accepted = try await config.parseYAML(header + "data:\n  app.flag: 'true'\n", operation: .edit)
        check(accepted.entries.first?.value == "true", "ConfigMap accepts a quoted boolean as text")
        let secret = KubernetesConfiguration(kind: "Secret", metadata: metadata, type: "Opaque",
                                             data: nil, binaryData: nil, immutable: nil)
        do {
            let source = header.replacingOccurrences(of: "ConfigMap", with: "Secret") + "data:\n  token: 'unsafe-fixture'\n"
            _ = try await secret.parseYAML(source, operation: .edit)
            check(false, "Secret rejects invalid base64")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["data", "token"] && issue.position == YAMLPosition(line: 5, column: 3)
                  && !issue.localizedDescription.contains("unsafe-fixture"), "Secret validation locates the key without exposing values")
        }
        print("PASS YAML highlighting, Unicode diagnostics and configuration validation")
    }

    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() { fatalError(label) }
    }

    static func verifyUpdateChecks() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        func query(tag: String, draft: Bool = false, prerelease: Bool = false, status: Int = 200) async throws -> StudioReleaseCheck {
            ReleaseFixture.response.withLock {
                $0 = (status, Data("""
                    {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),"html_url":"https://example.invalid"}
                    """.utf8))
            }
            return try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        }

        let newer = try await query(tag: "v0.10.0")
        let releasePage = URL(string: "https://github.com/leoostudio/LEODeck/releases/tag/v0.10.0")!
        check(newer == .update(version: "0.10.0", page: releasePage), "checks numeric versions and opens the official release page")
        let same = try await query(tag: "v0.2")
        let older = try await query(tag: "0.1.9")
        check(same == .upToDate && older == .upToDate, "equal and older releases do not offer updates")
        let draft = try await query(tag: "v9.0.0", draft: true)
        let preview = try await query(tag: "v9.0.0-rc.1", prerelease: true)
        let missing = try await query(tag: "", status: 404)
        check(draft == .noPublishedRelease && preview == .noPublishedRelease && missing == .noPublishedRelease,
              "drafts, prereleases, and missing releases do not offer updates")
        ReleaseFixture.response.withLock {
            $0 = (200, Data("""
                [{"tag_name":"v0.3.0","draft":false,"prerelease":false},
                 {"tag_name":"v0.10.0","draft":false,"prerelease":true},
                 {"tag_name":"v9.0.0","draft":true,"prerelease":true}]
                """.utf8))
        }
        let optedIn = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
        check(optedIn == .update(version: "0.10.0", page: releasePage, prerelease: true),
              "the prerelease channel selects the newest eligible release")
        let alreadyInstalled = try await StudioReleaseCheck.check(currentVersion: "0.10.0", includesPrereleases: true, session: session)
        check(alreadyInstalled == .upToDate, "an installed prerelease does not report itself as an update")
        for (tag, status) in [("v0..3", 200), ("v9.0.0", 429)] {
            do {
                _ = try await query(tag: tag, status: status)
                fatalError("Invalid release data and rate limits should report errors")
            } catch { continue }
        }
        print("PASS GitHub release checks and version ordering")
    }

    static func verifyPreferences(in root: URL) throws {
        check(StudioLanguage.system.resolved(preferredLanguages: ["fr-FR", "zh-CN", "en-US"]) == .simplifiedChinese,
              "system language follows supported preference order")
        check(StudioLanguage.system.resolved(preferredLanguages: ["en-US", "zh-CN"]) == .english,
              "English system language wins when preferred")
        check(StudioLanguage.english.resolved(preferredLanguages: ["zh-CN"]) == .english, "explicit language overrides system")
        check(StudioTranslations.lookup("滚动重启", language: .english) == "Rolling Restart", "bundled English translation")
        check(StudioTranslations.lookup("滚动重启", language: .simplifiedChinese) == "滚动重启", "Chinese translation")
        check(studioText("本机端口 \(8800) 已被 \(DeckBrand.name) 的端口转发占用。") == "本机端口 8800 已被 LEO Deck 的端口转发占用。",
              "localized interpolation retains parameters")

        let files = EnvironmentFiles(directory: root.appendingPathComponent("legacy", isDirectory: true))
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as! [String: Any]
        legacy["javaHome"] = "/fixture/legacy-jdk"
        legacy["awsProfile"] = "keep-profile"
        legacy["kubeconfig"] = "~/.kube/team alpha:/fixture/team,beta"
        legacy["menuBar"] = ["fields": ["java", "awsProfile"], "environmentNames": ["qa": "Keep Alias"]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: files.settings)
        let migrated = try files.load()
        check(migrated.menuBar?.fields == [.awsProfile] && migrated.menuBar?.environmentNames["qa"] == "Keep Alias",
              "legacy Java status field is ignored without losing other fields")
        check(migrated.awsProfile == "keep-profile", "legacy AWS profile retained")
        let model = WorkbenchModel(files: files)
        check(model.quickActions.groups.flatMap(\.items).count == 6 && model.podLogColor == .level,
              "existing preferences receive shortcut and log defaults")
        check(model.desktopSearchShortcut == .doubleShift, "existing preferences default to double Shift search")
        check(model.setDesktopSearchShortcut(.disabled), "the additional search shortcut can be disabled")
        check(WorkbenchModel(files: files).desktopSearchShortcut == .disabled,
              "the disabled search shortcut survives reloading preferences")
        check(model.setDesktopSearchShortcut(.doubleShift), "the default search shortcut can be restored")
        var layout = model.quickActions
        let source = layout.groups[0].id
        let logs = layout.groups[0].items[1].id
        let pods = layout.groups[0].items[0].id
        layout.move(logs, to: source, before: pods)
        check(layout.groups[0].items.first?.id == logs, "items can be reordered")
        let extra = QuickActionGroup(name: "Fixture Group")
        layout.groups.append(extra)
        layout.move(logs, to: extra.id)
        layout.moveGroup(extra.id, before: source)
        layout.groups[0].items[0].logRange = .fifteenMinutes
        layout.columns = 1
        check(layout.groups[0].items.first?.id == logs, "a cross-group move retains item identity")
        check(model.saveQuickActions(layout), "layout saves")
        model.setPodLogColor(.plain)
        let reloaded = try files.load()
        check(reloaded.quickActions == layout && reloaded.podLogColor == .plain
            && WorkbenchModel(files: files).podLogColor == .plain, "layout options and explicit log settings round trip")
        let script = try String(contentsOf: files.shellScript, encoding: .utf8)
        let saved = try String(contentsOf: files.settings, encoding: .utf8)
        check(!script.contains("JAVA_HOME") && !saved.contains("javaHome"), "managed Java integration is removed")

        let originalPaths = ["~/.kube/team alpha", "/fixture/team,beta"]
        check(Toolchain.kubeconfigPaths(migrated.kubeconfig) == originalPaths,
              "legacy kubeconfig paths can be shown on separate lines")
        check(model.tools.kubeconfig == originalPaths.map(Toolchain.expand).joined(separator: ":"),
              "legacy kubeconfig paths still reach kubectl in order")
        let edited = "  /fixture/team,beta\r\n\r\n ~/.kube/team alpha  : /fixture/extra"
        let editedPaths = ["/fixture/team,beta", "~/.kube/team alpha", "/fixture/extra"]
        check(model.saveToolPaths(aws: "/usr/bin/false", kubectl: "/usr/bin/false", kubeconfig: edited),
              "multiline kubeconfig paths save successfully")
        let savedPaths = try files.load()
        check(savedPaths.kubeconfig == editedPaths.joined(separator: ":"),
              "paths retain their order and ignore blank lines and surrounding spaces")
        check(model.tools.environment(preferences: savedPaths)["KUBECONFIG"] == editedPaths.map(Toolchain.expand).joined(separator: ":"),
              "multiline settings become a colon-separated KUBECONFIG with expanded home paths")
    }

    static func verifyPodDescribe() {
        let input = """
        Name:         checkout
        Namespace:    payments
        Node:         worker-3/192.0.2.3
        Annotations:  example.com/note:
                        note: something
        Status:       Running
        IP:           10.0.1.2
        IPs:
          IP:  10.0.1.2
          IP:  2001:db8::1
        Init Containers:
          setup:
            Image:      repo/setup:1
            State:      Terminated
              Reason:   Completed
              Exit Code:  0
            Ready:      False
            Restart Count:  0
        Containers:
          api:
            Image:      repo/api:2
            State:      Waiting
              Reason:   CrashLoopBackOff
            Last State: Terminated
              Reason:   OOMKilled
              Exit Code:  137
            Ready:      False
            Restart Count:  7
            Limits:
              memory:   128Mi
            Liveness:   http-get http://:8080/health delay=0s
          proxy:
            Image:      repo/proxy:2
            State:      Running
            Ready:      True
            Restart Count:  0
        Ephemeral Containers:
          debug:
            Image:      repo/debug:1
            State:      Terminated
              Reason:   Error
              Exit Code:  1
            Restart Count:  0
        Readiness Gates:
          Type                     Status
          example.com/custom       <none>
        Conditions:
          Type           Status  Reason
          Ready          False   ContainersNotReady
          PodScheduled   True
        Volumes:
          cache:
            Type:       EmptyDir (a temporary directory)
        Future Field:   value:with:colons
        Events:
        """
        let eventRows = [
            ["Type", "Reason", "Age", "From", "Message"],
            ["----", "------", "---", "----", "-------"],
            ["Warning", "BackOff", "1m5s (x7 over 2h)", "kubelet", "Back-off  restarting api"],
            ["Normal", "Started", "2s", "kubelet", "Started container proxy"],
            ["Warning", "Unhealthy", "59s", "", "containers{api}: probe failed"]
        ]
        let eventTable = eventRows.map { row in
            let widths = [9, 12, 21, 10]
            return "  " + zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined() + row[4]
        }.joined(separator: "\n")
        let raw = input + "\n" + eventTable + "\ncontinued detail: keep this line\n"
        guard let describe = PodDescribe(raw, pod: "checkout", namespace: "payments") else {
            fatalError("kubectl Pod describe fixture did not parse")
        }
        check(describe.phase == "Running" && describe.severity == .failure && describe.blockingContainer?.name == "api",
              "Pod phase and blocking container are independent")
        check(describe.readyCount == 1 && describe.applicationCount == 2, "readiness counts application containers")
        check(describe.containers.compactMap(\.restarts).reduce(0, +) == 7, "restart totals")
        check(describe.containers.first?.severity == .healthy, "successful init container is not an alert")
        check(describe.containers[1].lastState?.nestedValue("Exit Code") == "137", "prior termination code is separate")
        check(describe.containers[1].fields.first(where: { $0.key == "Limits" })?.detail == "memory:   128Mi", "nested resource details")
        check(describe.readinessGates.first?.severity == .neutral, "unset readiness gate is unknown")
        check(describe.conditions.first?.reason == "ContainersNotReady", "optional condition reason")
        check(describe.sections[.network]?.first(where: { $0.key == "IPs" })?.detail.contains("2001:db8::1") == true,
              "dual stack addresses survive")
        check(describe.sections[.other]?.first?.value == "value:with:colons", "unknown fields survive")
        check(describe.sections[.metadata]?.first?.detail.contains("note: something") == true, "multiline annotation")
        let podObject: [String: Any] = [
            "metadata": ["name": "checkout", "namespace": "payments", "uid": "pod"],
            "spec": ["containers": [["name": "api"], ["name": "proxy"]], "initContainers": [["name": "setup"]]],
            "status": [
                "phase": "Running",
                "conditions": [["type": "Ready", "status": "False"]],
                "initContainerStatuses": [["name": "setup", "ready": false, "state": ["waiting": ["reason": "PodInitializing"]]]],
                "containerStatuses": [
                    ["name": "api", "ready": false, "state": ["waiting": ["reason": "CrashLoopBackOff"]]],
                    ["name": "proxy", "ready": true, "state": ["running": [String: String]()]]
                ]
            ]
        ]
        let listed = DesktopResourceRow(kind: .pods, object: podObject)
        check(listed?.presentationStatus == describe.health.status && listed?.pod?.health?.blockingContainer == "api",
              "resource list and Describe agree and explicit failure outranks initialization")
        check(listed?.pod?.containers.first?.presentationStatus == describe.containers[1].health.presentationStatus,
              "container badges share the status and wording between JSON and Describe")
        let eventObject: [String: Any] = [
            "metadata": ["name": "checkout.backoff", "namespace": "payments"],
            "type": "Warning", "reason": "BackOff", "note": "Back-off restarting failed container",
            "regarding": ["kind": "Pod", "apiVersion": "v1", "name": "checkout", "namespace": "payments", "uid": "pod"],
            "series": ["count": 7, "lastObservedTime": "2026-11-27T02:00:00.123Z"],
            "deprecatedCount": 3, "eventTime": "2026-11-27T01:00:00Z", "reportingController": "kubelet"
        ]
        let eventRow = DesktopResourceRow(kind: .events, object: eventObject)
        check(eventRow?.eventDetail?.target == listed?.reference && eventRow?.eventDetail?.count == 7
            && eventRow?.eventDetail?.source == "kubelet" && eventRow?.eventDetail?.lastObserved != nil,
              "Events keep their object reference, recurrence and most recently observed time")
        if case .entries(let events) = describe.events {
            check(events.map(\.reason) == ["Unhealthy", "BackOff", "Started"], "warnings first, then latest age")
            check(events[0].source.isEmpty && events[0].message.contains("\ncontinued detail:"), "event columns and continuation")
            check(events[1].age.contains("x7") && events[1].message.contains("Back-off  restarting"), "event counts and message spacing")
            check(eventRow?.presentationStatus == events[1].presentationStatus, "Events and Describe agree on event badges")
        } else {
            fatalError("aligned kubectl events did not parse")
        }
        check(PodDescribe(raw, pod: "checkout", namespace: "default") == nil, "wrong namespace falls back to original")
        check(PodDescribe("Name: checkout\nStatus: Running", pod: "checkout", namespace: "payments") == nil, "incomplete output falls back")

        let pending = """
        Name:         checkout
        Namespace:    payments
        Status:       Pending
        Containers:
          api:
            Image:    registry.example:5000/api:2
        """
        let pendingPod = PodDescribe(pending.replacingOccurrences(of: "\n", with: "\r\n"), pod: "checkout", namespace: "payments")
        check(pendingPod?.severity == .attention && pendingPod?.readyCount == nil, "missing statuses and CRLF in pending output")
        if case .unavailable? = pendingPod?.events {} else { fatalError("absent events must remain distinct") }
        let emptyEvents = PodDescribe(pending + "\nEvents:       <none>\n", pod: "checkout", namespace: "payments")
        if case .empty? = emptyEvents?.events {} else { fatalError("explicit empty events must remain distinct") }
        let unknownEvents = PodDescribe(pending + "\nEvents:\n  unexpected layout\n", pod: "checkout", namespace: "payments")
        if case .unrecognized(let original)? = unknownEvents?.events {
            check(original.detail.contains("unexpected layout"), "unknown event formats remain readable")
        } else {
            fatalError("unknown events must keep their original content")
        }
        let successful = PodDescribe(raw.replacingOccurrences(of: "Status:       Running", with: "Status:       Succeeded"),
                                     pod: "checkout", namespace: "payments")
        check(successful?.severity == .healthy && successful?.blockingContainer == nil, "terminal Pod phase defines summary")

        let recovered = input.replacingOccurrences(of: """
            State:      Waiting
              Reason:   CrashLoopBackOff
        """, with: "    State:      Running").replacingOccurrences(of: "    Ready:      False\n    Restart Count:  7",
                                                                  with: "    Ready:      True\n    Restart Count:  7")
        let gated = PodDescribe(recovered, pod: "checkout", namespace: "payments")
        check(gated?.readyCount == 2 && gated?.severity == .attention && gated?.blockingContainer == nil,
              "Pod Ready remains separate from container readiness")
        let healthy = PodDescribe(recovered.replacingOccurrences(of: "Ready          False   ContainersNotReady", with: "Ready          True"),
                                  pod: "checkout", namespace: "payments")
        check(healthy?.severity == .healthy && healthy?.blockingContainer == nil,
              "prior failures and failed debug containers do not color a recovered Pod as failed")
        check(RenderedCommandResult.rolloutRevisions("deployment.apps/checkout\nREVISION  CHANGE-CAUSE\n10  fix\n2  initial\n")?
            .map(\.name) == ["Revision 10", "Revision 2"], "rollout revisions sort numerically and newest first")
        check(StudioStatus.resource(studioText("失败"), warning: true).severity == .failure
            && StudioStatus.resource("", warning: true).severity == .neutral, "known failures and missing resource states use distinct tones")
    }

    static func verifyLogLevels() {
        for (line, level, marker) in [
            ("2026-11-26T15:00:00Z TRACE details", PodLogLevel.quiet, "TRACE"),
            ("2026-11-26T15:00:00Z [DEBUG] details", .quiet, "DEBUG"),
            ("[pod/worker/server] 2026-11-26T15:00:00.123Z INFO handled ERROR", .normal, "INFO"),
            ("2026-11-26 15:00:00.123 WARNING slow", .warning, "WARNING"),
            (#"[pod/worker/server] 2026-11-26T15:00:00Z {"nested":{"level":"ERROR"},"severity":"WARN","message":"中文 ERROR"}"#,
             .warning, "WARN"),
            (#"{"message":"INFO","level":"ERROR"}"#, .error, "ERROR"),
            ("FATAL: terminated", .error, "FATAL"),
        ] {
            let original = line as NSString
            let style = PodLogStyle.parse(original)
            check(style?.level == level, "classify level from its field or leading marker: \(line)")
            check(style.map { original.substring(with: $0.marker) } == marker, "precise severity range: \(line)")
        }
        for line in ["handled ERROR", "WARD test", #"{"message":"WARN","nested":{"severity":"ERROR"}}"#] {
            check(PodLogStyle.parse(line as NSString) == nil, "leave unclassified messages neutral: \(line)")
        }
    }

    static func verifyDesktopBetaPreferences() {
        let suite = "LEODeck.BetaFeatures." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DesktopBetaPreferences(defaults: defaults)
        check(preferences.enabled.isEmpty, "all four desktop Beta features are hidden by default")
        for feature in DesktopBetaFeature.allCases {
            preferences.setEnabled(true, for: feature)
            check(preferences.enabled == [feature], "enabling \(feature) does not enable other groups")
            check(DesktopBetaPreferences(defaults: defaults).enabled == [feature], "enabled feature survives reloading")
            preferences.setEnabled(false, for: feature)
            check(DesktopBetaPreferences(defaults: defaults).enabled.isEmpty, "disabling a feature survives reloading")
        }
        print("PASS desktop Beta feature defaults, independence and persistence")
    }

    static func verifyResourceDiscovery() throws {
        let catalog = DesktopAPIResource.parseTable("""
        widgets     wd,widget     test.example/v1      true    Widget
        widgets                   other.example/v2     false   Policy
        nodes                     v1                   false   Node
        """)
        check(catalog.count == 3, "legacy discovery output handles empty short names")
        check(catalog[0].argument == "widgets.v1.test.example" && catalog[0].shortNames == ["wd", "widget"],
              "discovery preserves explicit resource version, group and aliases")
        check(DesktopResourceKind.discovered(catalog[1]).clusterScoped && catalog[1].argument != catalog[0].argument,
              "same plural in another group stays separate")
        let fixture = Data(#"{"items":[{"metadata":{"name":"worker","namespace":"qa"},"spec":{"nodeName":"node-a","volumes":[{"configMap":{"name":"first"}},{"projected":{"sources":[{"secret":{"name":"projected"}}]}}],"initContainers":[{"envFrom":[{"secretRef":{"name":"bootstrap"}}]}],"containers":[{"env":[{"valueFrom":{"configMapKeyRef":{"name":"first","key":"host"}}}]}]}}]}"#.utf8)
        let pods = try DesktopResourceRow.decode(fixture, kind: .pods)
        check(pods.first?.node == "node-a" && pods.first?.configurationReferences.count == 4
            && pods.first?.configurationReferences.contains(where: { $0.kind == .serviceaccounts && $0.name == "default" }) == true,
              "Pod references include volumes, env and projected sources with duplicates collapsed")
    }

    static func verifyP3(in root: URL) async throws {
        func connection(_ name: String) -> DesktopConnection {
            .init(context: .init(name: name, context: .init(cluster: name, user: "test", namespace: "qa")),
                  executable: root.appendingPathComponent("kubectl-p3.py").path, environment: ["PATH": fixturePath])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let qa = DesktopNamespace.named("qa")
        let workloads = try await DesktopResourceReader.list(.deployments, in: dev, namespace: qa)
        let deployment = try await DesktopResourceRelations.load(for: workloads[0], in: dev, tree: true)
        check(deployment.links.map(\.target.kind) == [.replicasets], "XRay follows direct owners")
        let replicaSet = try await DesktopResourceReader.row(deployment.links[0].target, in: dev)
        let replicaLinks = try await DesktopResourceRelations.load(for: replicaSet, in: dev, tree: true)
        check(replicaLinks.links.contains { $0.target.name == "web" && $0.target.kind == .pods }, "XRay shows grandchildren")
        let services = try await DesktopResourceReader.list(.services, in: dev, namespace: qa)
        let devLinks = try await DesktopResourceRelations.load(for: services[0], in: dev, tree: true)
        let slice = try await DesktopResourceReader.row(devLinks.links[0].target, in: dev)
        let backends = try await DesktopResourceRelations.load(for: slice, in: dev, tree: true)
        check(backends.links.first?.target.uid == "dev-fixture-qa-Pod-web", "EndpointSlice resolves the dev Pod UID")
        let prodServices = try await DesktopResourceReader.list(.services, in: prod, namespace: qa)
        let prodLinks = try await DesktopResourceRelations.load(for: prodServices[0], in: prod, tree: true)
        check(prodLinks.issue?.contains("Forbidden") == true && prodLinks.links.isEmpty, "XRay reports a scoped denial")
        let endpoints = await DesktopResourceRelations.endpointReadiness(for: services[0].reference, in: dev)
        let deniedEndpoints = await DesktopResourceRelations.endpointReadiness(for: prodServices[0].reference, in: prod)
        check(endpoints == .init(ready: 2, total: 3) && deniedEndpoints == nil,
              "EndpointSlice readiness deduplicates addresses, preserves explicit Ready, and distinguishes permission errors")
        for (kind, name): (DesktopResourceKind, String) in [(.persistentvolumeclaims, "data"), (.serviceaccounts, "robot"),
                                                            (.secrets, "tls"), (.configmaps, "config")] {
            let target = DesktopResourceReference(kind: kind, name: name, namespace: "qa", uid: nil)
            let consumers = try await DesktopResourceRelations.usedBy(target, in: prod)
            check(consumers.contains { $0.uid == "prod-fixture-qa-Pod-web" }, "UsedBy stays in the requested context")
        }

        let devMetrics = try await DesktopPodMetric.list(in: dev, namespace: qa)
        let metric = devMetrics["qa/web"]!
        check(metric.total.cpu == "125m" && metric.total.memory == "48Mi", "metrics aggregate container quantities")
        check(metric.containers[0].usage.percentages(of: .init(cpu: "200m", memory: "64Mi")).contains("50%"),
              "container usage is compared with resource requests")
        try await expectError("Forbidden") { _ = try await DesktopPodMetric.list(in: prod, namespace: qa) }
        let control = root.appendingPathComponent("p3-control.json")
        try Data(#"{"missing_metrics":true,"replace_pod":true}"#.utf8).write(to: control)
        try await expectError("NotFound") { _ = try await DesktopPodMetric.list(in: prod, namespace: qa) }
        let original = DesktopResourceReference(kind: .pods, name: "web", namespace: "qa", uid: "dev-fixture-qa-Pod-web")
        try await expectError("资源身份") { _ = try await DesktopResourceReader.row(original, in: dev) }
        try FileManager.default.removeItem(at: control)
        let eventOutput = try await DesktopResourceReader.eventOutput(for: original, in: dev)
        check(eventOutput.rows.map(\.name) == ["BackOff", "Started"] && eventOutput.rows.first?.eventDetail?.target == original,
              "scoped events are sorted by last observation and can navigate to their target")
        check(eventOutput.raw.hasSuffix("\n") && eventOutput.raw.contains("web.started"), "Events retain the original command response")

        let grantSubject = DesktopRBACSubject(kind: .user, name: "analyst", namespace: "")
        let prodGrants = try await DesktopRBACDetails.grants(in: prod, namespace: qa)
        check(prodGrants.issues.count == 1
            && prodGrants.grants.contains { $0.subject == grantSubject && $0.binding.name == "prod-local-grant" },
            "RBAC preserves locally visible grants after all-namespace denial")
        let allowed = try await DesktopRBACDetails.check(connection: dev, subject: grantSubject, namespace: "qa",
            verb: "get", group: "", resource: "pods", subresource: "logs", name: "web", extraGroups: ["team"])
        guard case .allowed = allowed else { fatalError("dev subject check was not allowed") }
        let denied = try await DesktopRBACDetails.check(connection: dev, subject: nil, namespace: "qa",
            verb: "delete", group: "", resource: "pods", subresource: "", name: "web", extraGroups: [])
        guard case .denied = denied else { fatalError("self check did not return denied") }
        let unknown = try await DesktopRBACDetails.check(connection: prod, subject: grantSubject, namespace: "qa",
            verb: "get", group: "", resource: "pods", subresource: "logs", name: "web", extraGroups: [])
        guard case .unknown = unknown else { fatalError("review API denial should remain unknown") }

        let source = DesktopWatchSource(.init(connection: dev, namespace: qa, kind: .pods,
                                              selector: "tier in (a,b)", owner: nil))!
        let initial = try await source.snapshot()
        check(initial.version == "20" && initial.rows.contains { $0.name == "dev-baseline" }, "Watch starts from a scoped LIST version")
        let task = Task {
            var changes: [String] = []
            let subscription = try source.subscribe(version: initial.version)
            defer { subscription.stop() }
            for try await line in subscription.events {
                switch try source.event(line) {
                case .upsert(let row): changes.append(row.name + "=" + row.status)
                case .delete(let row): changes.append("delete:" + row.name)
                case .bookmark: break
                }
                if changes.count == 3 {
                    check(changes[0].hasPrefix("dev-stream-event=") && changes[1] == "web=Pending"
                        && changes[2] == "delete:dev-baseline", "Watch preserves event order")
                    break
                }
            }
        }
        try await task.value

        var screen = DesktopTerminalScreen()
        screen.receive(Data("command\r\u{1B}[2Kresult".utf8))
        let unicode = Data("中文".utf8)
        screen.receive(unicode.prefix(2))
        screen.receive(unicode.dropFirst(2))
        check(screen.text == "result中文", "native terminal redraws lines and preserves split UTF-8 sequences")
        print("PASS XRay, UsedBy, Pod/Container metrics, RBAC subjects, Watch events and terminal screen")
    }

    static func verifyP4(in root: URL) async throws {
        let fixture = root.appendingPathComponent("kubectl-p4.py").path
        func connection(_ name: String) -> DesktopConnection {
            .init(context: .init(name: name, context: .init(cluster: name, user: "test", namespace: "qa")),
                  executable: fixture, environment: ["PATH": fixturePath, "KUBECONFIG": root.path + "/fixture-config"])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let qa = DesktopNamespace.named("qa")
        func cron(_ connection: DesktopConnection) -> MaintenanceTarget {
            .init(connection: connection, resource: .init(kind: .cronjobs, name: "nightly", namespace: "qa",
                  uid: connection.context.name + "-qa-CronJob-nightly"))
        }
        let suspend = ResourceMutationRequest(action: .suspendCronJob, target: cron(dev), workspaceNamespace: qa)
        let paused = try await ResourceMutations.prepare(suspend)
        check(paused.schedule == "*/5 * * * *" && paused.identity.version == "17", "confirmation captures the dev CronJob schedule")
        _ = try await ResourceMutations.execute(suspend, preview: paused, review: nil, validate: {})
        let resume = ResourceMutationRequest(action: .resumeCronJob, target: cron(dev), workspaceNamespace: qa)
        let resumed = try await ResourceMutations.prepare(resume)
        check(resumed.identity.uid == suspend.target.resource.uid && resumed.identity.version == "18",
              "resume preflight rechecks the same CronJob at its new resource version")
        _ = try await ResourceMutations.execute(resume, preview: resumed, review: nil, validate: {})
        let denied = ResourceMutationRequest(action: .suspendCronJob, target: cron(prod), workspaceNamespace: qa)
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }
        let prodRow = try await DesktopResourceReader.row(cron(prod).resource, in: prod)
        check(!prodRow.cronSuspended && prodRow.tableField("spec.schedule") == "20 * * * *"
              && prodRow.tableField("metadata.labels.tier.level") == "batch",
              "same-name prod CronJob is unchanged and nested columns resolve")
        let regex = DesktopResourceSearch("^night", mode: .regex, inverted: false)
        let inverse = DesktopResourceSearch("^night", mode: .regex, inverted: true)
        check(regex.matches(["nightly"]) && !inverse.matches(["nightly"]) && inverse.matches(["report-a"]),
              "regex and inverse view filters")
        check(DesktopResourceSearch("rpa", mode: .fuzzy, inverted: false).matches(["report-a"])
              && DesktopResourceSearch("[", mode: .regex, inverted: true).isInvalid
              && !DesktopResourceSearch("[", mode: .regex, inverted: true).matches(["nightly"]),
              "fuzzy match and invalid inverse regex")
        let podColumns = DesktopColumnLayout.defaults(.pods).filter { $0.kind != .namespace }
        let wide = DesktopColumnLayout.fitting(podColumns, width: 760, batchMode: false)
        let narrow = DesktopColumnLayout.fitting(podColumns, width: 310, batchMode: false)
        check(wide.columns.first(where: { $0.kind == .status })?.preferredWidth == 168
            && !narrow.columns.contains(where: { $0.kind == .status }), "Pod status has room or falls back to the name cell")
        let devPod = MaintenanceTarget(connection: dev, resource: .init(kind: .pods, name: "web", namespace: "qa",
            uid: "dev-fixture-qa-Pod-web"))
        let prodPod = MaintenanceTarget(connection: prod, resource: .init(kind: .pods, name: "web", namespace: "qa",
            uid: "prod-fixture-qa-Pod-web"))
        let preset = DesktopForwardPreset(target: devPod, title: "Web Fixture", ports: ForwardPorts(local: "", remote: "8080", namedPorts: [])!)
        check(preset.matches(devPod) && !preset.matches(prodPod) && preset.local.isEmpty && preset.remote == "8080", "preset targets are scoped")
        try await expectError("权限不足") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: prodPod)) }
        let settings = EnvironmentFiles(directory: root.appendingPathComponent("p4-config"))
        let model = WorkbenchModel(files: settings)
        check(model.saveForwardPreset(preset) && model.saveDesktopColumns(.init(scope: DesktopContextKey(dev),
            resource: DesktopColumnLayout.resourceKey(.cronjobs), columns: [.init(kind: .field, name: "Schedule", path: "spec.schedule")])),
            "preset and column layout persist")
        let reloaded = WorkbenchModel(files: settings)
        check(reloaded.preferences.forwardPresets == [preset]
              && reloaded.preferences.resourceColumns?.first?.columns.first?.path == "spec.schedule", "P4 settings round trip")

        let store = DesktopSnapshotStore(directory: root)
        let yaml = try await DesktopSnapshotCapture.yaml(cron(dev).resource, in: dev)
        let record = try await store.save(yaml, connection: dev, resource: cron(dev).resource)
        let contents = try await store.yaml(for: record, scope: DesktopContextKey(dev))
        check(contents.contains("*/5 * * * *") && !contents.contains("20 * * * *"), "snapshot retains dev YAML")
        let previous = DesktopResourceSnapshot(id: UUID(), scope: record.scope, kind: record.kind, name: record.name,
            namespace: record.namespace, uid: record.uid, date: record.date.addingTimeInterval(-10))
        let replaced = DesktopResourceSnapshot(id: UUID(), scope: record.scope, kind: record.kind, name: record.name,
            namespace: record.namespace, uid: "replacement", date: record.date.addingTimeInterval(-1))
        check(record.previous(in: [replaced, previous])?.id == previous.id, "snapshot comparison requires the same UID")
        let changes = try await DesktopSnapshotChange.compare(
            previous: "spec:\n  enabled: true\n  same: 1\n  old~key: null\n",
            current: "spec:\n  same: 1\n  enabled: \"true\"\n  new/key: 0\n")
        check(changes.map(\.pointer) == ["/spec/enabled", "/spec/new~1key", "/spec/old~0key"]
              && changes.first?.before == "true" && changes.first?.after == "\"true\""
              && changes.last?.before == "null" && changes.last?.after == nil,
              "snapshot comparison preserves scalar types, structural paths and removals")
        let other = try await store.list(scope: DesktopContextKey(prod), namespace: qa)
        check(other.isEmpty, "snapshot history is context isolated")
        let secret = DesktopResourceReference(kind: .secrets, name: "tls", namespace: "qa", uid: "dev-fixture-qa-Secret-tls")
        let redacted = try await DesktopSnapshotCapture.yaml(secret, in: dev)
        check(redacted.contains("tls") && !redacted.contains("\ndata:"), "Secret snapshot contains metadata only")

        func helm(_ connection: DesktopConnection) -> DesktopHelmReader {
            .init(executable: root.appendingPathComponent("helm-p4.py").path, connection: connection, namespace: qa)
        }
        let devReleases = try await helm(dev).releases()
        let prodReleases = try await helm(prod).releases()
        check(devReleases.first?.chart == "dev-service-2.0" && prodReleases.first?.chart == "prod-service-9.0",
              "same-name Helm releases resolve to their own contexts")
        let history = try await helm(dev).history(devReleases[0])
        check(history.map(\.revision) == [2, 1], "Helm history keeps revisions")
        let detailedStatus = try await helm(dev).detail(devReleases[0], tab: .status, revision: 2)
        let parsedStatus = DesktopHelmStatusOutput(detailedStatus + "\nNOTES:\nSTATUS: example output", release: devReleases[0])
        check(parsedStatus?.status == "deployed" && parsedStatus?.description == "dev fixture release"
              && parsedStatus?.notes == "STATUS: example output", "Helm status keeps status and freeform notes separate")
        let values = try await helm(dev).detail(devReleases[0], tab: .values, revision: 1)
        check(values.contains("fixtureValues: dev"), "read-only Helm revision and values")
        try await expectError("Forbidden") { _ = try await helm(prod).detail(prodReleases[0], tab: .manifest, revision: nil) }
        print("PASS CronJob suspension, scoped presets, filters, columns, snapshots and read-only Helm")
    }

    static func verifyResourceMutations(in root: URL) async throws {
        let executable = root.appendingPathComponent("kubectl-resource-mutations.py").path
        let state = root.appendingPathComponent("mutation-state.json")
        func request(_ action: ResourceMutation, _ kind: DesktopResourceKind, _ kindName: String,
                     _ contextName: String = "dev-fixture") -> ResourceMutationRequest {
            let context = KubernetesContext(name: contextName, context: .init(cluster: contextName, user: "fixture", namespace: "qa"))
            let connection = DesktopConnection(context: context, executable: executable, environment: ["PATH": fixturePath])
            let reference = DesktopResourceReference(kind: kind, name: "worker", namespace: "qa",
                                                     uid: "\(contextName)-qa-\(kindName)-worker")
            return .init(action: action, target: .init(connection: connection, resource: reference), workspaceNamespace: .named("qa"))
        }
        try Data(#"{"conflict_patch_once":true}"#.utf8).write(to: state)
        let edit = request(.editYAML, .deployments, "Deployment")
        let first = try await ResourceMutations.prepare(edit)
        let yaml = first.yaml!
        check(yaml.contains("containers:") && !yaml.contains("status:") && !yaml.contains("preserve-me"),
              "render real YAML arrays and omit data owned by the server")
        do {
            _ = try await ResourceMutations.review(yaml.replacingOccurrences(of: "name: worker", with: "name: other"), preview: first)
            check(false, "resource YAML preview rejects changed identity")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["metadata", "name"] && issue.position != nil, "resource YAML preview locates protected fields")
        }
        let edited = yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: 3")
        let review = try await ResourceMutations.review(edited, preview: first)
        check(review.fields == ["spec"], "preview identifies only edited fields")
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(edit, preview: first, review: review, validate: {})
        }
        let current = try await ResourceMutations.prepare(edit)
        check(current.identity.version == "12", "conflict requires a newly read version")
        let second = try await ResourceMutations.review(edited, preview: current)
        try await expectError("只读模式") {
            _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: { throw ConfigurationFailure.readOnly })
        }
        _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: {})
        let verified = try await ResourceMutations.prepare(edit)
        check(verified.yaml?.contains("replicas: 3") == true, "edit round-trip")

        let denied = request(.editYAML, .deployments, "Deployment", "prod-fixture")
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }

        let api = DesktopAPIResource(name: "widgets", kind: "Widget", group: "example.test", version: "v1", namespaced: true)
        let custom = request(.editYAML, .discovered(api), "Widget")
        let crd = try await ResourceMutations.prepare(custom)
        let crdEdit = try await ResourceMutations.review(crd.yaml!.replacingOccurrences(of: "- array", with: "- edit"), preview: crd)
        _ = try await ResourceMutations.execute(custom, preview: crd, review: crdEdit, validate: {})

        let delete = request(.delete, .pods, "Pod")
        let deletion = try await ResourceMutations.prepare(delete)
        _ = try await ResourceMutations.execute(delete, preview: deletion, review: nil, validate: {})
        let trigger = request(.triggerCronJob, .cronjobs, "CronJob")
        let cron = try await ResourceMutations.prepare(trigger)
        let jobName = cron.jobName!
        let persisted = try String(contentsOf: state, encoding: .utf8)
        let beforeCreation = try JSONSerialization.jsonObject(with: Data(persisted.utf8)) as! [String: Any]
        var change = beforeCreation
        change["dev-fixture/qa/CronJob/version"] = 12
        try JSONSerialization.data(withJSONObject: change).write(to: state)
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(trigger, preview: cron, review: nil, validate: {})
        }
        let updated = try await ResourceMutations.prepare(trigger)
        check(updated.jobName == jobName, "reload keeps the same explicit Job identity")
        let creation = try await ResourceMutations.execute(trigger, preview: updated, review: nil, validate: {})
        check(creation.contains(jobName), "confirm created Job response")
        let lines = try String(contentsOf: root.appendingPathComponent("mutation-calls.jsonl"), encoding: .utf8)
        let calls = try lines.split(whereSeparator: \.isNewline).map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        let writes = calls.filter { ["patch", "delete", "create"].contains($0["command"] as? String ?? "") }
        check(writes.count == 5 && writes.allSatisfy { $0["context"] as? String == "dev-fixture" && $0["namespace"] as? String == "qa" },
              "no prod writes and no submission after the read-only or stale CronJob guards")
    }

    static func verifyP2(in root: URL) async throws {
        let fixture = root.appendingPathComponent("kubectl-p2.py").path
        let state = root.appendingPathComponent("p2-state.json")
        try Data(#"{"pdb_once":true}"#.utf8).write(to: state)
        func connection(_ name: String) -> DesktopConnection {
            let context = KubernetesContext(name: name, context: .init(cluster: name, user: "test", namespace: "qa"))
            return .init(context: context, executable: fixture, environment: ["PATH": fixturePath])
        }
        let dev = connection("dev-fixture")
        let prod = connection("prod-fixture")
        let pods = try await DesktopResourceReader.list(.pods, in: dev, namespace: .named("qa"))
        let batch = BatchResourceRequest(action: .delete, connection: dev, namespace: .named("qa"), resources: pods.map(\.reference))
        var successes: [String] = []
        var failures: [String] = []
        var skipped: [String] = []
        for pod in pods {
            do {
                let item = try await BatchResourceOperations.prepare(pod.reference, request: batch)
                do {
                    _ = try await BatchResourceOperations.execute(item, validate: {})
                    successes.append(pod.name)
                } catch {
                    check(error.localizedDescription.contains("确认后已变更"), "batch runtime conflict is explicit")
                    failures.append(pod.name)
                }
            } catch {
                check(error.localizedDescription.contains("权限不足"), "unauthorized item is blocked by preflight")
                skipped.append(pod.name)
            }
        }
        check(successes == ["alpha", "charlie"] && failures == ["bravo"] && skipped == ["delta"],
              "batch continues after an item fails")
        let sameNames = try await DesktopResourceReader.list(.pods, in: prod, namespace: .named("qa"))
        check(sameNames.map(\.name) == ["alpha", "bravo"], "other Context retains same-name resources")

        let accounts = try await DesktopResourceReader.list(.serviceaccounts, in: dev, namespace: .named("qa"))
        let grants = try await DesktopResourceRelations.load(for: accounts[0], in: dev)
        check(grants.links.contains { $0.target.namespace == "ops" && $0.target.name == "cross-binding" },
              "ServiceAccount reverse lookup across namespaces")
        let limited = try await DesktopResourceReader.list(.serviceaccounts, in: prod, namespace: .named("qa"))
        let partial = try await DesktopResourceRelations.load(for: limited[0], in: prod)
        check(partial.issue?.contains("权限不足") == true && partial.links.contains { $0.target.name == "shared-binding" },
              "partial RBAC inventory distinguishes forbidden from empty")

        let production = try await DesktopResourceReader.list(.nodes, in: prod, namespace: .all)
        let denied = NodeMaintenanceRequest(action: .cordon, target: .init(connection: prod, resource: production[0].reference))
        try await expectError("权限不足") { _ = try await NodeMaintenance.prepare(denied) }
        let nodes = try await DesktopResourceReader.list(.nodes, in: dev, namespace: .all)
        let target = MaintenanceTarget(connection: dev, resource: nodes[0].reference)
        let drain = NodeMaintenanceRequest(action: .drain, target: target)
        let review = try await NodeMaintenance.prepare(drain)
        check(review.pods.contains { $0.disposition == .evict && $0.reference.namespace == "ops" }
              && review.pods.contains { $0.reference.name == "agent" && !$0.disposition.isCandidate },
              "drain resolves actual Pod namespace and excludes DaemonSets")
        try await expectError("只读模式") {
            _ = try await NodeMaintenance.execute(drain, preview: review, validate: { throw ConfigurationFailure.readOnly })
        }
        try await expectError("PodDisruptionBudget") {
            _ = try await NodeMaintenance.execute(drain, preview: review, validate: {})
        }
        let retry = try await NodeMaintenance.prepare(drain)
        check(retry.isCordoned, "PDB rejection retains cordon")
        _ = try await NodeMaintenance.execute(drain, preview: retry, drainWait: .seconds(1), validate: {})
        let resume = NodeMaintenanceRequest(action: .uncordon, target: target)
        let scheduling = try await NodeMaintenance.prepare(resume)
        _ = try await NodeMaintenance.execute(resume, preview: scheduling, validate: {})
        let resumed = try await NodeMaintenance.prepare(resume)
        check(!resumed.isCordoned, "uncordon confirmed")
    }

    static func expectError(_ message: String, _ action: () async throws -> Void) async throws {
        do {
            try await action()
            fatalError("Expected error: \(message)")
        } catch {
            check(error.localizedDescription.contains(message), "Expected \(message), got \(error.localizedDescription)")
        }
    }

    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw DesktopReadError("Fixture timed out")
    }
}

private final class ReleaseFixture: URLProtocol, @unchecked Sendable {
    static let response = Mutex((status: 404, body: Data()))

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let releasesURL = "https://api.github.com/repos/leoostudio/LEODeck/releases"
        guard let url = request.url, [releasesURL + "/latest", releasesURL + "?per_page=30"].contains(url.absoluteString),
              request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body) = Self.response.withLock { $0 }
        let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
