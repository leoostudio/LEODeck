import Darwin
import Foundation
import Synchronization

@main
@MainActor
struct MaintenanceSmoke {
    private static let fixturePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        if CommandLine.arguments.contains("--kind-e2e") {
            do {
                if ProcessInfo.processInfo.environment["LEODECK_ARCHIVE_KIND_CONFIG"] != nil {
                    try await BatchLogArchiveRegression.runOnKind(in: root)
                } else {
                    try await KindE2E.run(in: root)
                }
            } catch {
                FileHandle.standardError.write(Data("FAIL kind E2E: \(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        try await CommandRunnerRegression.run(in: root)
        try await CommandHistoryRegression.run(in: root)
        verifyBatchSelectionRegression()
        try await BatchLogArchiveRegression.run(in: root)
        verifyLatestCronJob()
        try await verifyQuickStart(in: root)
        try verifyPreferences(in: root)
        try verifyDefaultNamespace()
        try await verifyKubeconfigSecurity(in: root)
        try await verifyNamespaceConfigurationSharing(in: root)
        try await verifyContextStorageMigration(in: root)
        try await verifyAWSIsolation(in: root)
        verifyTerminalPasteAndLogSearch()
        try await verifyTerminalOutputDelivery()
        try await verifyLocalTerminal(in: root)
        try await verifyLocalTerminalStartup(in: root)
        if let kubeconfig = ProcessInfo.processInfo.environment["LEODECK_TEST_KIND_KUBECONFIG"] {
            try await verifyKindWithoutAWS(kubeconfig: kubeconfig, in: root)
        }
        verifyDesktopBetaPreferences()
        try await verifyUpdateChecks()
        try await verifyGitHubAuthorization()
        try await AIAssistantRegression.verifyTransport()
        try await AIEvidencePrivacyRegression.run()
        try await AIPodDiagnosisRegression.run()
        try await AIDiagnosisFlowRegression.run()
        try await AIAssistantRegression.verifyLocalCLI(in: root)
        try await AIAssistantRegression.verifyAgentCLI(in: root)
        verifyLogLevels()
        verifyLogTimestampModes()
        verifySessionIssueOrdinals()
        verifyPodDescribe()
        verifyDescribeLabel()
        verifyResourceSearch()
        try verifyResourceSearchHistory()
        try verifyResourceDiscovery()
        try verifyYAMLMerge()
        try verifyYAMLEditor()
        try await verifyYAMLRecovery()
        try await verifyYAMLEditing()
        try await verifyFocusedConfiguration(in: root)
        try await verifyResourceMutations(in: root)
        try await verifyCustomResourceMutationPreflight(in: root)
        try await verifyClusterWorkbenchEdits(in: root)
        try await CustomResourceWorkspaceRegression.run(in: root)
        try await verifyP2(in: root)
        try await verifyOperationsP2Regression(in: root)
        try await verifyP3(in: root)
        verifyProductP2Regression()
        try await WorkspaceP2Regression.run(in: root)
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
        check(svcPreview.browserScheme(for: "http") == .http && svcPreview.browserScheme(for: "80") == .http
              && svcPreview.browserScheme(for: "8443") == .https && svcPreview.browserScheme(for: "9900") == nil,
              "port names and Service appProtocol identify web forwards without assigning URLs to other TCP ports")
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
        let podJSON = try await DesktopResourceReader.read(pod.command(["get", pod.argument, "-o", "json"]))
        let podObject = try JSONSerialization.jsonObject(with: podJSON) as! [String: Any]
        let declared = RenderedCommandResult.row(for: .pods, object: podObject)?.pod?.declaredPorts ?? []
        check(declared.map(\.number) == [8080, 9000, 9100, 9200, 9300]
              && declared.first(where: { $0.number == 9000 })?.transport == "UDP"
              && declared.filter(\.canForward).map(\.number) == [8080, 9100, 9300],
              "the inspector shows all declarations and only offers TCP from application and restartable init containers")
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
        let session = try registry.start(service, uid: svcPreview.uid, ports: auto,
                                         inferredBrowserScheme: svcPreview.browserScheme(for: auto.remote)) { startupStates.append($0.state) }
        check(session.browserURL == nil, "browser URL is unavailable while the port is starting")
        try await wait { registry.forwards.first?.state == .listening }
        check(registry.activeCount == 1 && session.address == "127.0.0.1:52643", "forward state")
        check(session.browserURL?.absoluteString == "http://127.0.0.1:52643", "browser URL uses the actual bound loopback port")
        registry.remove(session)
        check(registry.forwards.first?.id == session.id && session.state == .listening, "removing a record cannot stop a live forward")
        check(session.binding == .init(local: 52643, remote: 8080) && startupStates == [.listening],
              "session reports the actual local and resolved remote port on startup")
        check(registry.records.prefix(2).map(\.outcome) == [.succeeded, .inProgress],
              "activity distinguishes a listening forward from its startup")
        check(ForwardSession.advertisedBinding(in: "Forwarding from 127.0.0.1:52643 -> 8") == nil,
              "partial subprocess output cannot truncate the reported remote port")
        let fixed = ForwardPorts(local: "52643", remote: "8080", namedPorts: [])!
        try await expectError("已被") { try registry.start(pod, uid: pod.resource.uid!, ports: fixed) }
        let processId = try String(contentsOf: root.appendingPathComponent("stream.pid"), encoding: .utf8)
        session.stop()
        try await wait { session.state == .stopped && registry.activeCount == 0 }
        check(registry.forwards.first?.id == session.id && session.browserURL == nil,
              "a stopped forward keeps its row and loses its browser action")
        check(registry.records.first?.outcome == .stopped, "activity distinguishes a deliberate stop from success")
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
        check(chosenSession.binding?.remote == 8079 && chosenSession.browserURL == nil,
              "explicit Pod resolves the selected port without assuming an unknown port is HTTP")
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
        func containerSession(for target: MaintenanceTarget) -> DesktopContainerSession {
            let request = DesktopContainerRequest(action: .shell, target: target, namespace: .named(target.resource.namespace),
                                                  containers: [interactive.name], initialContainer: interactive.name)
            return DesktopContainerSession(request: request, container: interactive.name, maintenance: registry)
        }
        let console = containerSession(for: pod)
        defer { console.stop() }
        check(console.presentationStatus.phase == .connecting, "container status starts at connecting")
        try console.start(in: interactive)
        try await wait { console.presentationStatus.phase == .running }
        console.send("status-check\n")
        try await wait { !console.running }
        check(console.presentationStatus.phase == .exited && console.display.text.contains("fixture-received:status-check"),
              "container status reports a clean exit and retains the PTY output")

        let blockedConsole = containerSession(for: pod)
        defer { blockedConsole.stop() }
        try blockedConsole.start(in: interactive)
        try await wait { blockedConsole.presentationStatus.phase == .running }
        let scopeReason = studioText("环境已切换，终端会话已停止")
        blockedConsole.stop(scopeReason)
        check(blockedConsole.presentationStatus == .init(phase: .interrupted, title: scopeReason),
              "scope changes retain a terminal interruption reason")

        let failingTarget = MaintenanceTarget(connection: .init(context: pod.connection.context, executable: "/usr/bin/false",
                                                                environment: pod.connection.environment), resource: pod.resource)
        let failingConsole = containerSession(for: failingTarget)
        let sessionsWorkspace = DesktopWorkspace(maintenance: registry, betaPreferences: .init())
        sessionsWorkspace.addContainerSession(failingConsole)
        sessionsWorkspace.addContainerSession(console)
        sessionsWorkspace.hideSessions()
        var issues: [DesktopSessionIssue] = []
        let issueUpdates = sessionsWorkspace.sessionIssueUpdates.sink { issues = $0 }
        defer { issueUpdates.cancel() }
        defer { failingConsole.stop() }
        try failingConsole.start(in: interactive)
        try await wait { !failingConsole.running }
        check(failingConsole.presentationStatus == .init(phase: .failed, title: studioText("终端会话已退出（\(1)）")),
              "a nonzero container exit retains its exit code for details")
        let terminalIssue = DesktopSessionIssueTarget.container(failingConsole.id)
        try await wait { issues.contains { $0.target == terminalIssue } }
        sessionsWorkspace.showSessionIssue(terminalIssue)
        check(sessionsWorkspace.sessionsVisible && sessionsWorkspace.activeContainerSession == failingConsole.id
              && sessionsWorkspace.sessionIssueDetail == terminalIssue, "the collapsed terminal badge selects the failed session")
        sessionsWorkspace.removeContainerSession(failingConsole)
        try await wait { !issues.contains { $0.target == terminalIssue } }
        sessionsWorkspace.hideSessions()
        check(!sessionsWorkspace.showSessionIssue(terminalIssue) && !sessionsWorkspace.sessionsVisible,
              "a stale choice leaves the tool pane collapsed")
        if let record = registry.records.first(where: \.failed) {
            registry.record(record.action, target: pod, detail: "Another failure\n409 Conflict", failed: true)
            guard let latestFailure = registry.records.first else { fatalError("Missing latest failure") }
            registry.record(MaintenanceAction.restart.title, target: dev, detail: "已提交滚动重启", outcome: .submitted)
            let submitted = registry.records[0]
            check(submitted.outcome == .submitted && submitted.matches("已提交") && !submitted.failed,
                  "accepted operations have a searchable submitted result distinct from success and failure")
            check(latestFailure.failureReason == "Another failure" && latestFailure.matches("409 Conflict")
                  && latestFailure.scope == "dev-fixture / dev" && latestFailure.resource == "pods/worker",
                  "failed records retain full details for search and a short reason with structured scope")
            let activity = sessionsWorkspace.sessionIssues.filter { $0.target.tab == .activity }
            check(activity.count >= 2 && activity.contains { $0.target == .activity(record.id) && $0.reason == record.detail && $0.date == record.date },
                  "the issue list carries separate reasons and times for repeated operations")
            check(sessionsWorkspace.showSessionIssue(.activity(record.id)) && sessionsWorkspace.sessionTab == .activity
                  && sessionsWorkspace.sessionIssueDetail == .activity(record.id)
                  && sessionsWorkspace.activityDetailRequest?.recordID == record.id, "a choice can open an older matching record")
            sessionsWorkspace.showLatestActivityFailure()
            let reveal = sessionsWorkspace.activityDetailRequest
            check(reveal?.recordID == latestFailure.id && sessionsWorkspace.sessionIssueDetail == .activity(latestFailure.id),
                  "the failure shortcut skips newer submissions and opens the newest failure")
            sessionsWorkspace.showLatestActivityFailure()
            check(sessionsWorkspace.activityDetailRequest?.recordID == latestFailure.id && reveal != sessionsWorkspace.activityDetailRequest,
                  "pressing the same failure shortcut sends a fresh reveal request")
            sessionsWorkspace.hideSessions()
            check(sessionsWorkspace.activityDetailRequest == nil, "dismissing the tool pane clears the pending record detail")
        } else {
            check(false, "a failed terminal produces an activity record")
        }
        var outputOnly = interactive
        outputOnly.stdin = false
        let attach = DesktopContainerOperation.attach.command(for: pod, container: outputOnly)
        check(Array(attach.arguments.suffix(4)) == ["attach", "pods/worker", "--container", "worker"],
              "attach without stdin does not request input or a TTY")

        func launchPromptFixture(_ environment: [String: String], probeFails: Bool = false) async throws -> DesktopContainerSession {
            try configure(["terminal_environment": environment, "terminal_probe_fails": probeFails])
            let request = DesktopContainerRequest(action: .shell, target: pod, namespace: .named(pod.resource.namespace),
                                                  containers: [interactive.name], initialContainer: interactive.name)
            try await sessionsWorkspace.startContainerSession(request, container: interactive.name) {}
            return sessionsWorkspace.containerSessions.last!
        }
        func waitForPrompt(_ session: DesktopContainerSession, containing expected: String) async throws {
            do { try await wait { session.display.text.contains(expected) } }
            catch { throw DesktopReadError("Expected \(expected.debugDescription) in \(session.display.text.debugDescription)") }
        }
        let defaultPrompt = try await launchPromptFixture([:])
        defer { defaultPrompt.stop() }
        try await waitForPrompt(defaultPrompt, containing: "@worker:")
        defaultPrompt.send("cd /usr\r")
        try await waitForPrompt(defaultPrompt, containing: "@worker:/usr ")
        let prompt = defaultPrompt.display
        let expectedColors: [DesktopTerminalScreen.Color] = [.indexed(2), .indexed(4), .indexed(5)]
        check(Array(prompt.styledRuns.suffix(3)).compactMap(\.style.foreground) == expectedColors &&
              (prompt.text as NSString).substring(with: prompt.styledRuns.last!.range) == "/usr",
              "the default container prompt colors user, Pod and working directory and updates after cd")
        defaultPrompt.send("exit\r")
        try await wait { !defaultPrompt.running }

        let exportedPrompt = try await launchPromptFixture(["PS1": "\u{1B}[31mcontainer-prompt> \u{1B}[0m"])
        defer { exportedPrompt.stop() }
        try await waitForPrompt(exportedPrompt, containing: "container-prompt> ")
        check(exportedPrompt.display.styledRuns.last?.style.foreground == .indexed(1),
              "an exported container prompt retains its custom text and ANSI color")
        exportedPrompt.send("exit\r")
        try await wait { !exportedPrompt.running }

        let startup = root.appendingPathComponent("terminal-startup.sh")
        try Data("printf 'fixture-startup\\n'\nPS1='startup-prompt> '\n".utf8).write(to: startup)
        let startupPrompt = try await launchPromptFixture(["ENV": startup.path])
        defer { startupPrompt.stop() }
        try await waitForPrompt(startupPrompt, containing: "startup-prompt> ")
        check(startupPrompt.display.text.components(separatedBy: "fixture-startup").count == 2,
              "the original interactive startup file runs once and defines the prompt")
        startupPrompt.send("exit\r")
        try await wait { !startupPrompt.running }

        let fallbackPrompt = try await launchPromptFixture(["PS1": ""], probeFails: true)
        defer { fallbackPrompt.stop() }
        fallbackPrompt.send("printf 'fallback-%s\\n' interactive\r")
        try await waitForPrompt(fallbackPrompt, containing: "fallback-interactive")
        check(fallbackPrompt.display.styledRuns.isEmpty && !fallbackPrompt.display.text.contains("@worker:"),
              "an inconclusive probe preserves a working shell with an intentionally empty prompt")
        fallbackPrompt.send("exit\r")
        try await wait { !fallbackPrompt.running }
        print("PASS default container prompt colors, working directory changes, custom prompt and startup file precedence")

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
        check(registry.records.first?.failed == true && registry.records.first?.detail == "无法绑定本机端口",
              "failed activity retains the reason shown in its details")
        check(startupStates == [.listening, .bindingFailed], "external port conflict is delivered to the open form")
        let conflicted = registry.forwards[0]
        sessionsWorkspace.hideSessions()
        sessionsWorkspace.toggleCommandHistory()
        sessionsWorkspace.showSessionIssue(.forward(conflicted.id))
        check(sessionsWorkspace.sessionsVisible && sessionsWorkspace.sessionTab == .forwards
              && sessionsWorkspace.forwardDetailID == conflicted.id && !sessionsWorkspace.showingCommandHistory,
              "the collapsed failure shortcut opens and targets the first failed forward")
        sessionsWorkspace.hideSessions()
        check(sessionsWorkspace.forwardDetailID == nil, "collapsing clears the forwarding detail selection")
        try configure()
        let edited = ForwardPorts(local: "52644", remote: conflicted.ports.remote, namedPorts: [], browserScheme: .https)!
        let retried = try registry.start(conflicted.target, uid: pod.resource.uid!, ports: edited,
                                         inferredBrowserScheme: .http, replacingFailed: conflicted.id)
        try await wait { retried.state == .listening }
        check(!registry.failedForwards.contains { $0.id == conflicted.id }
              && retried.browserURL?.absoluteString == "https://127.0.0.1:52644",
              "a retry replaces the failed row, uses the edited port and honors the explicit browser protocol")
        retried.stop()
        try await wait { retried.state == .stopped }
        registry.remove(retried)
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
        check(streams.count == 7 && streams[0]["namespace"] as? String == "prod", "no stream for replaced Pod")
        check(streams.contains { ($0["args"] as? [String])?.contains("52644:8080") == true },
              "the retried command uses the edited local port")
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
        do {
            _ = try await ConfigurationYAMLParser.renderResource(Data(#"{"ratio":0.1234567890123456789}"#.utf8))
            check(false, "Rendering must not round an unrelated field in the original resource")
        } catch let issue as YAMLDiagnostic {
            check(issue.localizedDescription.contains("精度"), "Explain server value precision loss")
        }
        for number in ["0.1234567890123456789", "!!float 0.1234567890123456789"] {
            do {
                _ = try await ConfigurationYAMLParser.parseEditing("spec:\n  ratio: " + number, resource: true)
                check(false, "Reject a draft that would silently round a number")
            } catch let issue as YAMLDiagnostic {
                check(issue.position?.line == 2, "Show the affected line for a lossy number")
            }
        }
        let rendered = try await ConfigurationYAMLParser.renderResource(Data(#"{"ratio":0.125,"id":9007199254740993,"name":"0.1234567890123456789"}"#.utf8))
        let parsed = try await ConfigurationYAMLParser.parseEditing(rendered, resource: true)
        let values = try YAMLMergeEngine.object(parsed.data)
        check(values["ratio"] as? Double == 0.125 && values["id"] as? Int == 9007199254740993 &&
              values["name"] as? String == "0.1234567890123456789", "Safe decimals, integers and strings survive conversion")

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

    static func verifyFocusedConfiguration(in root: URL) async throws {
        let metadata = KubernetesConfiguration.Metadata(name: "test", namespace: "qa", uid: "fixture", resourceVersion: "4")
        let config = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                             data: ["level": "info", "keep": "value"], binaryData: nil, immutable: nil)
        let edit = ConfigurationEntry(section: .data, format: .text, key: "level", value: "debug")
        let yaml = ConfigurationEntry(section: .data, format: .text, key: "application.YML", value: "port: 8080")
        let multiline = ConfigurationEntry(section: .data, format: .text, key: "script", value: "first\nsecond")
        let long = ConfigurationEntry(section: .data, format: .text, key: "long", value: String(repeating: "a", count: 121))
        check(edit.supportsInlineEditing && yaml.configurationKey.syntax == .yaml && !yaml.supportsInlineEditing
              && !multiline.supportsInlineEditing && !long.supportsInlineEditing,
              "only short, single-line text keys use inline editing, including when YAML has just one line")
        let review = try config.reviewEntry(edit, replacing: edit.configurationKey)
        check(review.changes.count == 1 && review.changes[0].old == "info" && review.changes[0].new == "debug",
              "single-key review leaves unrelated keys out of the diff")
        let add = ConfigurationEntry(section: .binaryData, format: .base64, key: "new", value: "AA==")
        let added = try config.reviewEntry(add, replacing: nil)
        check(added.changes.count == 1 && added.changes[0].operation == .add, "single key can create a missing binaryData section")
        do {
            _ = try config.reviewEntry(.init(section: .binaryData, format: .base64, key: "level", value: "AA=="), replacing: nil)
            check(false, "add refuses a duplicate in the other section")
        } catch ConfigurationFailure.duplicateKey {}
        do {
            _ = try config.reviewEntry(edit, replacing: .init(section: .data, name: "missing"))
            check(false, "replacement refuses a mismatched key")
        } catch ConfigurationFailure.conflict {}
        let secret = KubernetesConfiguration(kind: "Secret", metadata: metadata, type: "Opaque",
                                             data: ["token": "b2xk", "keep": "a2VlcA=="], binaryData: nil, immutable: nil)
        let token = ConfigurationEntry(section: .data, format: .text, key: "token", value: "new")
        let masked = try secret.reviewEntry(token, replacing: token.configurationKey)
        check(masked.changes.count == 1 && masked.changes[0].operation == .update
              && masked.changes[0].old == "" && masked.changes[0].new == "", "Secret replacement review carries masked markers only")
        let maxSize = 1024 * 1024
        let textAtLimit = String(repeating: "é", count: maxSize / 2)
        let fullConfig = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                                 data: ["full": textAtLimit], binaryData: nil, immutable: nil)
        _ = try fullConfig.review(fullConfig.entries, operation: .create)
        do {
            _ = try fullConfig.reviewEntry(add, replacing: nil)
            check(false, "Adding binary data to a ConfigMap at the byte limit must fail before submission")
        } catch ConfigurationFailure.dataTooLarge {}
        let fullSecret = ConfigurationEntry(section: .data, format: .base64, key: "data",
                                            value: Data(repeating: 0, count: maxSize).base64EncodedString())
        _ = try secret.review([fullSecret], operation: .create)
        do {
            _ = try secret.review([fullSecret, token], operation: .create)
            check(false, "Secret creation counts decoded bytes and rejects data exceeding the limit")
        } catch ConfigurationFailure.dataTooLarge {}
        print("PASS focused configuration changes and Secret redaction")
        try await verifyConfigurationCommands(config: config, secret: secret, in: root)
        try await verifyTLSMaterial(in: root)
    }

    private static func verifyConfigurationCommands(config: KubernetesConfiguration, secret: KubernetesConfiguration, in root: URL) async throws {
        let payload = root.appendingPathComponent("configuration-command-input.json")
        let invocation = root.appendingPathComponent("configuration-command-target.txt")
        let fixture = root.appendingPathComponent("configuration command fixture")
        try Data("""
        #!/bin/sh
        printf '%s\\n' "$KUBECONFIG" "$@" > \(Shell.quote(invocation.path))
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --patch-file=*) exec /bin/cat "${1#*=}" > \(Shell.quote(payload.path));;
            esac
            shift
        done
        /bin/cat > \(Shell.quote(payload.path))
        """.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let context = KubernetesContext(name: "fixture's context", context: .init(cluster: "fixture", user: "fixture", namespace: nil))
        let snapshot = root.appendingPathComponent("selected kubeconfig")
        let connection = KubernetesConnection(context: context, executable: fixture.path, environment: ["PATH": fixturePath],
                                              kubeconfigSnapshot: snapshot)
        let scope = KubernetesLookupScope(connection: connection, namespace: "qa")

        func run(_ command: String?) async throws -> Any {
            guard let command else { fatalError("Expected a configuration command") }
            let result = try await CommandRunner.runInMemory(.init(executable: "/bin/zsh", arguments: ["-c", command],
                                                                    environment: ["PATH": "/usr/bin:/bin"], workingDirectory: root))
            check(result.succeeded, "Copied command should run against the local fixture: \(result.errorText)")
            let args = try String(contentsOf: invocation, encoding: .utf8).split(separator: "\n").map(String.init)
            check(Array(args.prefix(5)) == [snapshot.path, "--context", context.name, "--namespace", "qa"],
                  "Copied command uses the captured kubeconfig, context, and namespace")
            return try JSONSerialization.jsonObject(with: Data(contentsOf: payload))
        }

        func checkPreconditions(_ patch: [[String: Any]]) {
            check(patch.first?["op"] as? String == "test" && patch.first?["path"] as? String == "/metadata/uid" &&
                  patch.first?["value"] as? String == "fixture" && patch.dropFirst().first?["op"] as? String == "test" &&
                  patch.dropFirst().first?["path"] as? String == "/metadata/resourceVersion" &&
                  patch.dropFirst().first?["value"] as? String == "4", "Copied patch checks the preview's UID and version")
        }

        let value = "new 'value' $(false)\nsecond line"
        let level = ConfigurationKey(section: .data, name: "level")
        let edit = ConfigurationEntry(section: .data, format: .text, key: level.name, value: value)
        let update = try config.reviewEntry(edit, replacing: level)
        let updatePatch = try await run(update.terminalCommand(in: scope)) as! [[String: Any]]
        checkPreconditions(updatePatch)
        check(updatePatch.count == 3 && updatePatch.last?["value"] as? String == value,
              "ConfigMap command preserves shell metacharacters and multiline values")

        let token = ConfigurationEntry(section: .data, format: .text, key: "token", value: "secret-draft-marker")
        let added = ConfigurationEntry(section: .data, format: .text, key: "extra", value: "secret-add-marker")
        let review = try secret.review([token, added]).hidingSecretValues()
        let commandLine = review.terminalCommand(in: scope) ?? ""
        let template = review.terminalPatchTemplate ?? ""
        let forbidden = [token.value, added.value, Data(token.value.utf8).base64EncodedString(),
                         Data(added.value.utf8).base64EncodedString(), "b2xk", "a2VlcA=="]
        check(forbidden.allSatisfy { !template.contains($0) && !commandLine.contains($0) },
              "Secret command and patch template never copy old or new data, even encoded")
        check(commandLine.contains("--patch-file=./secret-patch.json") && !commandLine.contains("python"),
              "Secret command runs kubectl directly with a user-provided patch file")
        let file = root.appendingPathComponent(ConfigurationReview.secretPatchFilename)
        let bytes = Data([0, 0xff, 0x0a])
        try Data(template.replacingOccurrences(of: "<BASE64>", with: bytes.base64EncodedString()).utf8).write(to: file)
        let secretPatch = try await run(commandLine) as! [[String: Any]]
        checkPreconditions(secretPatch)
        check(secretPatch.count == 5 && secretPatch.contains { $0["op"] as? String == "remove" && $0["path"] as? String == "/data/keep" } &&
              secretPatch.filter { $0["value"] as? String == bytes.base64EncodedString() }.count == 2,
              "Secret patch file passes binary values, updates changed keys, and supports removals")

        let emptySecret = KubernetesConfiguration(kind: "Secret", metadata: secret.metadata, type: "Opaque",
                                                   data: [:], binaryData: nil, immutable: nil)
        let firstSecretKey = try emptySecret.reviewEntry(token, replacing: nil)
        let firstTemplate = firstSecretKey.terminalPatchTemplate ?? ""
        try Data(firstTemplate.replacingOccurrences(of: "<BASE64>", with: bytes.base64EncodedString()).utf8).write(to: file)
        let firstPatch = try await run(firstSecretKey.terminalCommand(in: scope)) as! [[String: Any]]
        check(firstPatch.last?["path"] as? String == "/data" &&
              (firstPatch.last?["value"] as? [String: String]) == ["token": bytes.base64EncodedString()],
              "Secret templates can create the first data key")

        let remove = try secret.reviewRemoving(token.configurationKey)
        let removalPatch = try await run(remove.terminalCommand(in: scope)) as! [[String: Any]]
        checkPreconditions(removalPatch)
        check(removalPatch.count == 3 && removalPatch.last?["op"] as? String == "remove" &&
              removalPatch.last?["path"] as? String == "/data/token" && removalPatch.last?["value"] == nil &&
              remove.changes.first?.old == "", "Removing a Secret key sends only its path and masks the old value")
        let immutable = KubernetesConfiguration(kind: "ConfigMap", metadata: config.metadata, type: nil,
                                                 data: config.data, binaryData: nil, immutable: true)
        do {
            _ = try immutable.reviewRemoving(level)
            check(false, "An immutable ConfigMap cannot remove a key")
        } catch ConfigurationFailure.immutable {}

        let reference = DesktopResourceReference(kind: .secrets, name: "test", namespace: "qa", uid: "fixture")
        let deletion = ResourceMutationRequest(action: .delete, target: MaintenanceTarget(connection: connection, resource: reference),
                                               workspaceNamespace: .all)
        let preview = ResourceMutationPreview(requestID: deletion.id,
            identity: .init(apiVersion: "v1", kind: "Secret", uid: "fixture", version: "4"),
            yaml: nil, original: nil, job: nil, jobName: nil)
        let command = ResourceMutations.configurationDeletionTerminalCommand(deletion, preview: preview)
        let options = try await run(command) as! [String: Any]
        check(command?.contains("/api/v1/namespaces/qa/secrets/test") == true &&
              (options["preconditions"] as? [String: String]) == ["uid": "fixture", "resourceVersion": "4"],
              "Removing a whole Secret passes the reviewed UID and version in DeleteOptions")
        print("PASS copied ConfigMap and Secret patches, Secret file templates, and guarded resource deletion")
    }

    private static func verifyTLSMaterial(in root: URL) async throws {
        func openssl(_ arguments: [String]) async throws -> Data {
            let result = try await CommandRunner.runInMemory(.init(executable: "/usr/bin/openssl", arguments: arguments, environment: [:]))
            check(result.succeeded && !result.truncated, "TLS fixture generation failed in \(arguments[0]): \(result.errorText)")
            return result.stdout
        }
        let certificate = root.appendingPathComponent("tls-fixture.crt")
        let key = root.appendingPathComponent("tls-fixture.key")
        let request = ["req", "-new", "-x509", "-nodes", "-subj", "/CN=localhost", "-days", "1"]
        _ = try await openssl(request + ["-newkey", "rsa:2048", "-keyout", key.path, "-out", certificate.path])
        let certificateBytes = try Data(contentsOf: certificate)
        let keyBytes = try Data(contentsOf: key)
        try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: keyBytes)
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: Data("invalid".utf8))
            check(false, "TLS validation refuses invalid private keys")
        } catch ConfigurationFailure.invalidTLSPrivateKey {}
        let alternate = try await openssl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"])
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: alternate)
            check(false, "TLS validation refuses mismatched pairs")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        _ = try await openssl(request + ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                                         "-keyout", key.path, "-out", certificate.path])
        try await ConfigurationTLSMaterial.validate(certificate: Data(contentsOf: certificate), key: Data(contentsOf: key))

        // This certificate uses an Ed25519 key derived from a deterministic test seed.
        let ed25519Certificate = Data("""
            -----BEGIN CERTIFICATE-----
            MIIBRzCB+qADAgECAgEBMAUGAytlcDAjMSEwHwYDVQQDDBhMRU9EZWNrIFRMUyBU
            ZXN0IEZpeHR1cmUwHhcNMjYxMjA0MDAyNTU2WhcNMjYxMjA1MDAyNTU2WjAjMSEw
            HwYDVQQDDBhMRU9EZWNrIFRMUyBUZXN0IEZpeHR1cmUwKjAFBgMrZXADIQADoQe/
            884Qvh1w3RjnS8CZZ+TWMJulDV8d3IZkElUxuKNTMFEwHQYDVR0OBBYEFP2Bpttk
            1vr39wLAeXGoLCXB3DyQMB8GA1UdIwQYMBaAFP2Bpttk1vr39wLAeXGoLCXB3DyQ
            MA8GA1UdEwEB/wQFMAMBAf8wBQYDK2VwA0EAvJ9NNbKDsAqw9Ql0l3BL0OsP+AEc
            IlU2gp0nPrIC2KE6Fi4uuapq0pidbYisLSbv1lwRJCPsUAf70F2BVuUBCQ==
            -----END CERTIFICATE-----

            """.utf8)
        let seed = Data((0..<32).map(UInt8.init))
        func ed25519PEM(seed: Data) -> Data {
            let size = UInt8(seed.count)
            let pkcs8Header = Data([0x30, 14 + size, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b,
                                    0x65, 0x70, 0x04, 2 + size, 0x04, size])
            return Data("-----BEGIN PRIVATE KEY-----\n\((pkcs8Header + seed).base64EncodedString())\n-----END PRIVATE KEY-----\n".utf8)
        }
        let ed25519Key = ed25519PEM(seed: seed)
        try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate + certificateBytes, key: ed25519Key)
        let windowsPEM = Data(String(decoding: ed25519Key, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: windowsPEM)
        do {
            try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: ed25519PEM(seed: Data(repeating: 7, count: 32)))
            check(false, "Ed25519 TLS validation refuses an unrelated Ed25519 key")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes + ed25519Certificate, key: ed25519Key)
            check(false, "Ed25519 TLS validation must match the first certificate in the chain")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        do {
            try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: ed25519PEM(seed: seed.dropLast()))
            check(false, "Ed25519 TLS validation refuses a malformed PKCS#8 seed")
        } catch ConfigurationFailure.invalidTLSPrivateKey {}

        let parameters = root.appendingPathComponent("tls-fixture.dsa-parameters")
        _ = try await openssl(["dsaparam", "-out", parameters.path, "1024"])
        _ = try await openssl(["gendsa", "-out", key.path, parameters.path])
        _ = try await openssl(request + ["-key", key.path, "-out", certificate.path])
        let dsaCertificate = try Data(contentsOf: certificate)
        let dsaPrivateKey = try Data(contentsOf: key)
        let dsaPKCS8 = try await openssl(["pkcs8", "-topk8", "-nocrypt", "-in", key.path])
        for dsaKey in [dsaPrivateKey, dsaPKCS8] {
            do {
                try await ConfigurationTLSMaterial.validate(certificate: dsaCertificate, key: dsaKey)
                check(false, "TLS validation rejects a matching DSA pair regardless of its key encoding")
            } catch ConfigurationFailure.unsupportedTLSDSAKey {}
        }
        print("PASS TLS PEM validation for RSA, ECDSA, Ed25519, and unsupported DSA keys")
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
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
            fatalError("A missing release list must report its HTTP status")
        } catch StudioReleaseCheck.Failure.httpStatus(404) {}
        ReleaseFixture.response.withLock { $0 = (200, Data("[]".utf8)) }
        let empty = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
        check(empty == .noPublishedRelease, "an empty release list means no published releases")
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
        let fixtureToken = "test-oauth-token"
        ReleaseFixture.authorization.withLock { $0 = "Bearer \(fixtureToken)" }
        let authenticatedPreview = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true,
                                                                      accessToken: fixtureToken, session: session)
        check(authenticatedPreview == optedIn, "prerelease checks use GitHub authorization when connected")
        ReleaseFixture.response.withLock { $0 = (200, Data(#"{"tag_name":"v0.10.0","draft":false,"prerelease":false}"#.utf8)) }
        let authenticatedStable = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
        check(authenticatedStable == newer, "stable checks use GitHub authorization when connected")
        ReleaseFixture.response.withLock { $0 = (401, Data()) }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
            fatalError("A rejected GitHub token must be distinguished from other update failures")
        } catch StudioReleaseCheck.Failure.authenticationRejected {}
        ReleaseFixture.authorization.withLock { $0 = nil }
        for (tag, status) in [("v0..3", 200), ("v9.0.0", 429)] {
            do {
                _ = try await query(tag: tag, status: status)
                fatalError("Invalid release data and rate limits should report errors")
            } catch { continue }
        }
        let releasesPage = StudioReleaseCheck.releasesPage
        ReleaseFixture.response.withLock { $0 = (403, Data(#"{"message":"API rate limit exceeded"}"#.utf8)) }
        ReleaseFixture.stableReleasePage.withLock { $0 = releasePage }
        let fallback = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        check(fallback == newer, "an API rate limit falls back to the latest stable release page")
        ReleaseFixture.authorization.withLock { $0 = "Bearer \(fixtureToken)" }
        let authenticatedFallback = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
        check(authenticatedFallback == newer, "the public release page fallback does not receive the bearer token")
        ReleaseFixture.authorization.withLock { $0 = nil }
        let fallbackCurrent = try await StudioReleaseCheck.check(currentVersion: "0.10.0", session: session)
        check(fallbackCurrent == .upToDate, "the stable release fallback does not offer the installed version")
        ReleaseFixture.stableReleasePage.withLock { $0 = releasesPage }
        let fallbackMissing = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        check(fallbackMissing == .noPublishedRelease, "redirecting to the release list means there is no stable release")
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
            fatalError("A stable release page cannot resolve a prerelease check")
        } catch StudioReleaseCheck.Failure.rateLimited {}
        ReleaseFixture.stableReleasePage.withLock { $0 = URL(string: "https://github.com/login") }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
            fatalError("An unexpected redirect cannot resolve a stable release check")
        } catch StudioReleaseCheck.Failure.rateLimited {}
        ReleaseFixture.response.withLock { $0 = (403, Data(#"{"message":"Forbidden"}"#.utf8)) }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
            fatalError("An unrelated HTTP 403 must report its status")
        } catch StudioReleaseCheck.Failure.httpStatus(403) {}
        print("PASS GitHub release checks and version ordering")
    }

    static func verifyGitHubAuthorization() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubOAuthFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        check(StudioGitHubOAuth(clientID: nil, session: session) == nil, "OAuth is optional")
        check(StudioGitHubOAuth(clientID: "$(LEODECK_GITHUB_OAUTH_CLIENT_ID)", session: session) == nil,
              "an unexpanded build setting cannot enable OAuth")
        guard let oauth = StudioGitHubOAuth(clientID: "Iv1.fixture", session: session) else {
            fatalError("A configured OAuth client ID must be accepted")
        }

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"error":"authorization_pending"}"#),
                  (200, #"{"access_token":"test-oauth-token","token_type":"bearer","scope":""}"#)]
        }
        GitHubOAuthFixture.timeoutNextTokenRequest.withLock { $0 = true }
        let challenge = try await oauth.begin()
        check(challenge.userCode == "TEST-CODE", "displays the verification code returned by GitHub")
        let credential = try await oauth.complete(challenge)
        check(credential == StudioGitHubCredential(login: "fixture-login", token: "test-oauth-token"),
              "polls again after a timeout and identifies the authorized GitHub account")

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"access_token":"new-token","token_type":"bearer","scope":"","refresh_token":"new-refresh","expires_in":3600}"#)]
        }
        let expiring = StudioGitHubCredential(login: credential.login, token: credential.token, refreshToken: "test-refresh")
        let renewed = try await oauth.refresh(expiring)
        check(renewed.login == credential.login && renewed.token == "new-token" && renewed.refreshToken == "new-refresh"
              && (renewed.expiresAt ?? .distantPast) > Date(),
              "renewing an expiring token preserves the account and rotates both tokens")
        GitHubOAuthFixture.tokenReplies.withLock { $0 = [(400, #"{"error":"bad_refresh_token"}"#)] }
        do {
            _ = try await oauth.refresh(expiring)
            fatalError("A rejected refresh token requires reconnecting")
        } catch StudioGitHubOAuth.Failure.expired {}

        GitHubOAuthFixture.tokenReplies.withLock { $0 = [(400, #"{"error":"access_denied"}"#)] }
        do {
            _ = try await oauth.complete(oauth.begin())
            fatalError("A denied authorization cannot connect GitHub")
        } catch StudioGitHubOAuth.Failure.denied {}

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"access_token":"test-oauth-token","token_type":"bearer","scope":"repo"}"#)]
        }
        do {
            _ = try await oauth.complete(oauth.begin())
            fatalError("An OAuth token with extra permissions cannot be used for public releases")
        } catch StudioGitHubOAuth.Failure.invalidResponse {}
        print("PASS GitHub OAuth device flow, token renewal, account identity, and minimal scopes")
    }

    static func verifyQuickStart(in root: URL) async throws {
        let suite = "LEODeckTests.quickStart.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Could not create isolated preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = EnvironmentFiles(directory: root.appendingPathComponent("quick-start-new"))
        check(fresh.claimAutomaticQuickStart(defaults: defaults), "a fresh profile gets the quick start")
        check(!fresh.claimAutomaticQuickStart(defaults: defaults), "closing the guide before setup still consumes the automatic offer")
        _ = WorkbenchModel(files: fresh)
        check(FileManager.default.fileExists(atPath: fresh.settings.path), "initializing the model writes the new profile")
        let legacy = EnvironmentFiles(directory: root.appendingPathComponent("quick-start-existing"))
        try legacy.save(Preferences())
        defaults.removePersistentDomain(forName: suite)
        check(!legacy.claimAutomaticQuickStart(defaults: defaults), "an upgrade with old settings and no marker skips the guide")

        let stub = root.appendingPathComponent("quick-start-kubectl")
        let script = #"""
        #!/bin/sh
        [ "$1" = --context ] && [ "$2" = test ] && [ "$4" = --kubeconfig ] && [ "$5" = "$KUBECONFIG" ] &&
            [ "$6" = --namespace ] && [ "$8" = get ] && [ "$9" = pods ] && [ "${10}" = -o ] && [ "${11}" = name ] || exit 3
        case "$7" in
          empty) exit 0 ;;
          private) printf 'Error from server (Forbidden)\n' >&2 ;;
          expired) printf 'Error from server (Unauthorized)\n' >&2 ;;
          unreachable) printf 'Unable to connect to the server: connection refused\n' >&2 ;;
        esac
        exit 1
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let context = KubernetesContext(name: "test", context: .init(cluster: "test", user: "test", namespace: nil))
        let connection = KubernetesConnection(context: context, executable: stub.path, environment: [:],
                                              kubeconfigSnapshot: root.appendingPathComponent("quick-start-kubeconfig"))
        for (namespace, expected) in [("empty", CommandHistory.Diagnosis.success), ("private", .permission),
                                      ("expired", .authentication), ("unreachable", .connection)] {
            let result = try await DesktopResourceReader.checkPodAccess(in: connection, namespace: namespace)
            check(result == expected, "quick-start validation uses the selected snapshot and namespace: \(namespace)")
        }
    }

    static func verifyDefaultNamespace() throws {
        let context = KubernetesContext(name: "prod", context: .init(cluster: "prod", user: "fixture", namespace: "platform-system"))
        let kubeconfig = "/fixture/config"
        let scope = DesktopContextKey(context, kubeconfig: kubeconfig)
        var preferences = Preferences()
        preferences.namespaces[context.name] = "debug"
        check(preferences.workspaceNamespace(for: context, scope: scope).source == .menuBar, "legacy menu choice is inherited")
        preferences.contextSettings = [scope: .init(defaultNamespace: "observability")]
        preferences = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
        check(preferences.workspaceNamespace(for: context, scope: scope).name == "observability",
              "new workbench uses the saved environment default ahead of the menu choice")
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "debug", "explicit menu choice wins for quick actions")
        check(preferences.menuBarNamespace(for: context, scope: scope).source == .menuBar,
              "saved menu choice without session provenance is previous selection")
        preferences.namespaces[context.name] = nil
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "observability", "menu reset uses the environment default")
        let manual = MenuBarNamespaceSelection(scope: scope, namespace: "observability", source: .manual)
        check(preferences.menuBarNamespace(for: context, scope: scope, selection: manual).source == .environment,
              "cleared override keeps its default provenance even when the namespace string matches")
        preferences.namespaces[context.name] = "observability"
        check(preferences.menuBarNamespace(for: context, scope: scope, selection: manual).source == .manual,
              "explicitly choosing an identical value changes the reported source")
        let otherScope = DesktopContextKey(context, kubeconfig: "/fixture/other")
        check(preferences.menuBarNamespace(for: context, scope: otherScope, selection: manual).source == .menuBar,
              "session provenance is bound to the kubeconfig and context")
        preferences.namespaces[context.name] = nil
        check(preferences.workspaceNamespace(for: context, scope: otherScope).source == .kubeconfig,
              "a same-named context from another kubeconfig does not inherit the environment default")
        preferences.contextSettings?[scope]?.defaultNamespace = nil
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "platform-system", "clearing the override restores kubeconfig")
        var unconfigured = context
        unconfigured.context.namespace = nil
        check(preferences.workspaceNamespace(for: unconfigured, scope: scope).source == .fallback, "unset kubeconfig uses the built-in fallback")
        print("PASS default namespace precedence, persistence and kubeconfig isolation")
    }

    static func verifyPreferences(in root: URL) throws {
        check(StudioLanguage.system.resolved(preferredLanguages: ["fr-FR", "zh-CN", "en-US"]) == .simplifiedChinese,
              "system language follows supported preference order")
        check(StudioLanguage.system.resolved(preferredLanguages: ["en-US", "zh-CN"]) == .english,
              "English system language wins when preferred")
        check(StudioLanguage.english.resolved(preferredLanguages: ["zh-CN"]) == .english, "explicit language overrides system")
        check(StudioTranslations.lookup("滚动重启", language: .english) == "Rolling Restart", "bundled English translation")
        check(StudioTranslations.lookup("滚动重启", language: .simplifiedChinese) == "滚动重启", "Chinese translation")
        check(studioText("协议", language: .english) == "Protocol"
              && studioText("环境颜色：\("Green")", language: .english) == "Environment color: Green"
              && studioText("Context：\("test") · \("Green")，Namespace：\("qa") · \("Blue")", language: .english)
                  == "Context: test · Green, Namespace: qa · Blue", "English Service protocol and scope accessibility labels")
        check(studioText("本机端口 \(8800) 已被 \(DeckBrand.name) 的端口转发占用。") == "本机端口 8800 已被 LEO Deck 的端口转发占用。",
              "localized interpolation retains parameters")

        let files = EnvironmentFiles(directory: root.appendingPathComponent("legacy", isDirectory: true))
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as! [String: Any]
        legacy["javaHome"] = "/fixture/legacy-jdk"
        legacy["awsProfile"] = "keep-profile"
        legacy["awsExecutable"] = "/fixture/aws executable"
        legacy["kubeconfig"] = "~/.kube/team alpha:/fixture/team,beta"
        legacy["menuBar"] = ["fields": ["java", "awsProfile"], "environmentNames": ["qa": "Keep Alias"]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: files.settings)
        let migrated = try files.load()
        check(migrated.menuBar?.fields == [.awsProfile] && migrated.menuBar?.environmentNames["qa"] == "Keep Alias",
              "legacy Java status field is ignored without losing other fields")
        check(migrated.awsSettings.defaultProfile == "keep-profile", "legacy AWS profile retained")
        let model = WorkbenchModel(files: files)
        let savedAWS = try files.load().awsIntegration
        check(savedAWS?.defaultProfile == "keep-profile" && savedAWS?.executable == "/fixture/aws executable",
              "legacy AWS profile and executable are migrated into the integration")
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
        check(model.saveToolPaths(kubectl: "/usr/bin/false", kubeconfig: edited),
              "multiline kubeconfig paths save successfully")
        let savedPaths = try files.load()
        check(savedPaths.kubeconfig == editedPaths.joined(separator: ":"),
              "paths retain their order and ignore blank lines and surrounding spaces")
        check(model.tools.environment["KUBECONFIG"] == editedPaths.map(Toolchain.expand).joined(separator: ":"),
              "multiline settings become a colon-separated KUBECONFIG with expanded home paths")
    }

    static func verifyAWSIsolation(in root: URL) async throws {
        let directory = root.appendingPathComponent("authentication", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = EnvironmentFiles(directory: directory)
        let kubeconfig = directory.appendingPathComponent("mixed kubeconfig.json")
        let kubectl = directory.appendingPathComponent("test kubectl")
        let awsDirectory = directory.appendingPathComponent("AWS CLI bin", isDirectory: true)
        try FileManager.default.createDirectory(at: awsDirectory, withIntermediateDirectories: true)
        let aws = awsDirectory.appendingPathComponent("aws")
        let started = directory.appendingPathComponent("profiles-started")
        let proceed = directory.appendingPathComponent("profiles-proceed")

        func executable(_ text: String, at url: URL) throws {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        func writeKubeconfig(remoteServer: String) throws {
            let users: [[String: Any]] = [
                ["name": "local", "user": [:]],
                ["name": "eks", "user": ["exec": ["command": "/usr/local/bin/aws", "args": ["eks", "get-token"]]]],
                ["name": "fixed", "user": ["exec": ["command": "aws", "args": ["--profile=pinned", "eks", "get-token"],
                                                      "env": [["name": "AWS_PROFILE", "value": "ignored"]]]]],
                ["name": "oidc", "user": ["exec": ["command": "credential-wrapper", "args": ["login"]]]]
            ]
            let entries = [("local", "local-api", "local"), ("eks alias", "remote-api", "eks"), ("fixed", "remote-api", "fixed"),
                           ("oidc", "arn:aws:eks:region:account:cluster/unrelated", "oidc")]
            let contexts = entries.map { name, cluster, user in
                ["name": name, "context": ["cluster": cluster, "user": user, "namespace": "dev"]] as [String: Any]
            }
            let clusters = [
                ["name": "local-api", "cluster": ["server": "https://local.example.invalid"]],
                ["name": "remote-api", "cluster": ["server": remoteServer]],
                ["name": "arn:aws:eks:region:account:cluster/unrelated",
                 "cluster": ["server": "https://oidc.example.invalid"]]
            ]
            let document: [String: Any] = ["current-context": "local", "contexts": contexts, "users": users,
                                           "clusters": clusters]
            try JSONSerialization.data(withJSONObject: document).write(to: kubeconfig, options: .atomic)
        }
        try writeKubeconfig(remoteServer: "https://cluster.example.invalid")
        try executable("""
        #!/bin/sh
        if [ "$1 $2" = 'config view' ]; then exec /bin/cat "$KUBECONFIG"; fi
        case " $* " in
          *' get namespaces '*) printf 'default\\ndev\\n';;
          *' get pod '*) printf 'pod/fixture-worker\\n';;
          *) exit 1;;
        esac
        """ + "\n", at: kubectl)
        var legacy = Preferences()
        legacy.kubeconfig = kubeconfig.path
        legacy.kubectlExecutable = kubectl.path
        legacy.awsProfile = "legacy"
        legacy.awsExecutable = aws.path
        try files.save(legacy)
        let model = WorkbenchModel(files: files)

        await model.refresh()
        check(model.kubeconfigIssue == nil && model.contexts.count == 4 && model.awsExecutable == nil,
              "ordinary and AWS contexts are discovered even with a missing AWS CLI")
        let local = model.activeContext!
        let localConnection = model.connection(for: local)!
        check(model.activeAWSAuthentication == nil && localConnection.environment == model.tools.environment,
              "ordinary context preserves the base environment with a legacy AWS profile configured")
        await model.refreshNamespaces()
        check(model.namespaces == ["default", "dev"], "namespace discovery works with the AWS CLI absent")
        let resources = try await model.resourceNames(.pod, in: model.kubernetesLookupScope!)
        check(resources == ["fixture-worker"], "resource lookup works with the AWS CLI absent")
        check(!localConnection.terminalCommand(["get", "pods"], namespace: "dev").contains("AWS_PROFILE"),
              "ordinary external terminal command preserves the user's shell credentials")

        let eks = model.contexts.first { $0.name == "eks alias" }!
        let pinned = model.contexts.first { $0.name == "fixed" }!
        let wrapper = model.contexts.first { $0.name == "oidc" }!
        check(model.connection(for: eks) == nil, "discovered exec configurations require approval before connecting")
        for request in model.pendingKubeconfigTrust { await model.approveKubeconfigTrust(request) }
        check(model.awsAuthentication(for: eks)?.profile == "legacy" && model.awsAuthentication(for: wrapper) == nil,
              "AWS authentication follows the exec plugin, including aliased contexts, rather than the cluster name")
        check(model.awsAuthentication(for: pinned)?.pinnedProfile == "pinned", "an explicit exec argument wins over exec.env")
        check(model.awsLoginCommand(for: pinned) == "aws sso login --profile pinned",
              "SSO still works when the AWS CLI is available only on the external shell's PATH")
        let staleConnection = model.connection(for: eks)!
        try writeKubeconfig(remoteServer: "https://replacement.example.invalid")
        await model.refresh()
        check(model.connection(for: eks) != staleConnection, "a changed API server invalidates the old connection")
        check(model.connection(for: local) == localConnection, "ordinary connection is stable when another API server changes")
        for request in model.pendingKubeconfigTrust { await model.approveKubeconfigTrust(request) }

        try executable("""
        #!/bin/sh
        if [ "$1 $2" = 'sso login' ]; then printf '%s' "$4"; exit; fi
        [ "$1 $2" = 'configure list-profiles' ] || exit 1
        /usr/bin/touch \(Shell.quote(started.path))
        until [ -e \(Shell.quote(proceed.path)) ]; do /bin/sleep 0.05; done
        printf 'prod\\ndev\\nprod\\n'
        """ + "\n", at: aws)
        let discovery = Task { await model.refreshAWSProfiles() }
        try await wait { FileManager.default.fileExists(atPath: started.path) }
        await model.refresh()
        check(model.loadingAWSProfiles && model.kubeconfigIssue == nil && model.connection(for: local) == localConnection,
              "Kubernetes discovery completes while AWS profile discovery is blocked")
        try Data().write(to: proceed)
        await discovery.value
        check(model.profiles == ["dev", "prod"], "AWS profiles are discovered independently")

        model.selectAWSProfile(.named("dev"), for: eks)
        let awsConnection = model.connection(for: eks)!
        check(awsConnection.environment["AWS_PROFILE"] == "dev", "per-context profile reaches kubectl")
        let firstSearchDirectory = awsConnection.environment["PATH"]?.split(separator: ":").first.map {
            URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().path
        }
        check(firstSearchDirectory == awsDirectory.resolvingSymlinksInPath().path,
              "AWS CLI lookup directory is scoped to AWS connections")
        check(model.connection(for: local) == localConnection, "changing an AWS profile leaves the ordinary connection intact")
        let loginCommand = model.awsLoginCommand(for: pinned)
        check(loginCommand != nil, "AWS SSO login is available when the integration is enabled")
        let login = Command(executable: "/bin/zsh", arguments: ["-f", "-c", loginCommand ?? ""], environment: [:])
        let loginResult = try await CommandRunner.runInMemory(login)
        check(loginResult.succeeded && String(decoding: loginResult.stdout, as: UTF8.self) == "pinned",
              "the external SSO command uses the configured CLI and kubeconfig's pinned profile")
        model.selectContext(eks)
        check(model.awsLoginCommand(for: eks)?.hasSuffix("sso login --profile dev") == true
              && model.command(for: .identity)?.arguments.suffix(2) == ["--profile", "dev"],
              "SSO and STS use the selected context profile")
        func terminalProfiles(managed: Bool = false) async throws -> String {
            let script = "source " + Shell.quote(files.shellScript.path) + #"; printf '%s|%s' "${AWS_PROFILE-}" "${AWS_DEFAULT_PROFILE-}""#
            var environment = ["AWS_PROFILE": "terminal-profile", "AWS_DEFAULT_PROFILE": "terminal-default"]
            if managed { environment["LEODECK_MANAGED_TERMINAL"] = "1" }
            let command = Command(executable: "/bin/zsh", arguments: ["-f", "-c", script], environment: environment)
            let result = try await CommandRunner.runInMemory(command)
            check(result.succeeded, "desktop zsh integration starts")
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let scopedProfiles = try await terminalProfiles()
        check(scopedProfiles == "dev|", "external zsh integration follows the AWS context")
        let managedProfiles = try await terminalProfiles(managed: true)
        check(managedProfiles == "terminal-profile|terminal-default", "embedded terminal avoids sourcing the global context")
        model.selectContext(local)
        let localProfiles = try await terminalProfiles()
        check(localProfiles == "terminal-profile|terminal-default", "switching to an ordinary context preserves shell credentials")

        model.selectAWSProfile(.credentialChain, for: eks)
        check(model.awsAuthentication(for: eks)?.selectedProfile == nil
              && model.connection(for: eks)?.environment["AWS_PROFILE"] == model.tools.environment["AWS_PROFILE"],
              "explicit use of the local chain overrides the integration default")
        check(model.saveAWSContextSettings(.init(explicitlyEnabled: true, profile: .named("wrapper profile")), for: wrapper),
              "custom exec scripts can opt into AWS integration")
        let reloaded = WorkbenchModel(files: files)
        await reloaded.refresh()
        check(reloaded.awsAuthentication(for: wrapper)?.profile == "wrapper profile"
              && reloaded.awsAuthentication(for: eks)?.selection == .credentialChain,
              "per-context profile and custom integration settings persist")
        let freshFiles = EnvironmentFiles(directory: root.appendingPathComponent("aws-switch-fresh"))
        check(!WorkbenchModel(files: freshFiles).preferences.awsSettings.isEnabled,
              "a fresh installation starts with AWS authentication disabled")
        model.selectContext(eks)
        model.run(.identity)
        check(model.output?.query == .identity, "the enabled AWS integration offers the identity quick action")
        check(model.setAWSIntegrationEnabled(false) && model.awsAuthentication(for: eks) == nil
              && model.awsAuthentication(for: pinned) == nil && model.awsAuthentication(for: wrapper) == nil
              && model.connection(for: eks)?.environmentOverrides == .init()
              && model.preferences.terminalEnvironment == nil && model.output == nil
              && model.command(for: .identity) == nil
              && model.terminalCommand(.login, resource: "", container: "", number: "") == nil,
              "turning AWS authentication off clears identity output and disables the identity and SSO quick actions")
        let disabled = WorkbenchModel(files: files)
        await disabled.refresh()
        check(!disabled.preferences.awsSettings.isEnabled && disabled.awsAuthentication(for: wrapper) == nil,
              "the AWS switch persists across launches")
        let wrapperKey = model.contextScope(for: wrapper)
        check(model.setAWSIntegrationEnabled(true)
              && model.awsAuthentication(for: pinned)?.pinnedProfile == "pinned"
              && model.awsAuthentication(for: wrapper)?.profile == "wrapper profile"
              && model.awsAuthentication(for: local) == nil,
              "re-enabling restores configured profiles and continues to exclude non-AWS contexts")
        check(model.saveAWSIntegration(executable: aws.path, defaultProfile: "new-default",
                                       contextChanges: [wrapperKey: .init(explicitlyEnabled: true, profile: .integrationDefault)])
              && model.awsAuthentication(for: wrapper)?.profile == "new-default"
              && model.awsAuthentication(for: pinned)?.profile == "pinned",
              "a settings save applies both the integration default and the context selection while respecting pinned Profile")
        func failure(_ message: String) -> CommandResult {
            CommandResult(status: 1, stdout: Data(), stderr: Data(message.utf8), timedOut: false, truncated: false)
        }
        let unauthorized = failure("Unauthorized")
        check(!commandDiagnosis(unauthorized).contains("AWS") && AWSIntegration.diagnosis(unauthorized).contains("AWS"),
              "only AWS-specific authentication errors suggest AWS settings")
        check(commandDiagnosis(failure("exec: executable oidc-helper not found")) == studioText("找不到 kubeconfig 的凭据插件。请检查插件安装和 PATH。"),
              "a missing non-AWS exec plugin reports a plugin installation issue")
        check(commandDiagnosis(failure("token has expired")) == commandDiagnosis(unauthorized),
              "an expired non-AWS token receives the generic authentication hint")
        print("PASS kubeconfig discovery without AWS, isolated AWS profile lookup, context scope, migration and SSO")
    }

    static func verifyKindWithoutAWS(kubeconfig: String, in root: URL) async throws {
        let directory = root.appendingPathComponent("live-kind", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = EnvironmentFiles(directory: directory)
        var preferences = Preferences()
        preferences.kubeconfig = kubeconfig
        preferences.awsProfile = "legacy-profile-must-not-leak"
        let kubectl = Toolchain(preferences: preferences, files: files).kubectl!
        let wrapper = directory.appendingPathComponent("isolated-kubectl")
        let cache = directory.appendingPathComponent("cache").path
        try Data("#!/bin/sh\nexec \(Shell.quote(kubectl)) --cache-dir=\(Shell.quote(cache)) \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        preferences.kubectlExecutable = wrapper.path
        try files.save(preferences)

        let model = WorkbenchModel(files: files)
        await model.refresh()
        check(model.awsExecutable == nil, "live test is running without AWS CLI")
        guard let context = model.activeContext, context.name.hasPrefix("kind-"), let connection = model.connection(for: context) else {
            throw DesktopReadError("Expected an isolated kind context in LEODECK_TEST_KIND_KUBECONFIG")
        }
        check(model.activeAWSAuthentication == nil && connection.environmentOverrides == .init(), "live kind context has no AWS integration")
        model.selectNamespace("kube-system")
        await model.refreshNamespaces()
        check(model.namespaces.contains("kube-system"), "live namespaces load in the workbench")
        let menuCommand = model.command(for: .pods)!
        let result = try await CommandRunner.runInMemory(menuCommand)
        check(result.succeeded, "menu-bar kubectl command reaches the live API server")
        let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named("kube-system"))
        guard let dns = pods.first(where: { $0.reference.name.hasPrefix("coredns-") }), let uid = dns.reference.uid else {
            throw DesktopReadError("No CoreDNS Pod available on the test kind cluster")
        }
        let logs = try await DesktopResourceReader.text(["logs", dns.reference.name, "--tail=4"], in: connection,
                                                         namespace: ["--namespace", "kube-system"])
        check(!logs.isEmpty, "real Pod logs are readable")

        let registry = MaintenanceSessions()
        defer { registry.stopAll() }
        let target = MaintenanceTarget(connection: connection, resource: dns.reference)
        let ports = ForwardPorts(local: "", remote: "9153", namedPorts: [])!
        let forward = try registry.start(target, uid: uid, ports: ports)
        try await wait { forward.state == .listening || forward.state.failed }
        guard let port = forward.boundPort else { throw DesktopReadError("Port forwarding did not bind") }
        let http = try await CommandRunner.runInMemory(Command(executable: "/usr/bin/curl",
            arguments: ["--fail", "--silent", "--max-time", "4", "http://127.0.0.1:\(port)/metrics"], environment: [:]))
        check(http.succeeded && String(decoding: http.stdout, as: UTF8.self).contains("process_cpu_seconds_total"),
              "port forwarding reaches the live CoreDNS endpoint")

        var shell = try DesktopLocalShell(under: directory)
        defer { shell.close() }
        try shell.synchronize(connection: connection, namespace: .named("kube-system"), readOnly: false)
        var output = ""
        let terminal = try DesktopPTY(shell: shell.command(environment: ["HOME": directory.path, "PATH": fixturePath]),
                                      workingDirectory: directory) { data in
            DispatchQueue.main.async { output += String(decoding: data, as: UTF8.self) }
        } didExit: { _ in }
        defer { terminal.stop() }
        terminal.send("kubectl get namespace kube-system -o name\r")
        try await wait { output.contains("namespace/kube-system\r\n") }
        print("PASS real kind cluster without AWS CLI: contexts, namespaces, Pods, logs, port forwarding and terminal")
    }

    static func verifyTerminalPasteAndLogSearch() {
        let target = DesktopTerminalPaste.Target(id: UUID(), title: "fixture")
        let replacement = DesktopTerminalPaste.Target(id: UUID(), title: "fixture")
        var writes: [String] = []
        let paste = DesktopTerminalPaste(text: "first\r\nsecond\n\n", target: target)
        check(paste.needsReview && paste.hasTrailingNewline && paste.lineCount == 3,
              "terminal paste counts CRLF once and distinguishes trailing returns")
        paste.deliver(.cancel, to: target) { writes.append($0) }
        paste.deliver(.original, to: replacement) { writes.append($0) }
        paste.deliver(.original, to: nil) { writes.append($0) }
        check(writes.isEmpty, "cancelled, replaced and closed terminals receive no paste")
        paste.deliver(.stripTrailingNewlines, to: target) { writes.append($0) }
        check(writes == ["first\r\nsecond"], "stripping returns preserves embedded newlines")
        let escape = DesktopTerminalPaste(text: "test\u{1b}", target: target)
        check(escape.needsReview && escape.preview.contains("<U+001B>"), "terminal control characters are visible in review")
        for size in [65_535, 65_536, 65_537] {
            let text = String(repeating: "x", count: size - 3) + "文"
            let entry = DesktopTerminalPaste(text: text, target: target)
            writes.removeAll()
            entry.deliver(.original, to: target) { writes.append($0) }
            check(!entry.needsReview && entry.tooLarge == (size > 65_536)
                  && writes == (size > 65_536 ? [] : [text]), "UTF-8 paste is complete or rejected at \(size) bytes")
        }

        let id = UUID()
        var buffer = PodLogDisplayBuffer()
        let first = "Connecting\r\n"
        let line = "🌿 Error Error"
        let body = line + "\nRetrying"
        let output = first + body
        for regex in [false, true] {
            let term = regex ? "Err.r" : "error"
            let query = PodLogDisplayBuffer.Query(term: term, regex: regex, inverted: false, matchesOnly: false)
            let all = buffer.resolve(output, id: id, offset: 0, mode: .original, query: query)
            check(all.filteredText == nil && all.text == output && all.matchCount == 1 && all.hits.count == 2
                  && all.hits.map { (output as NSString).substring(with: $0.range) } == ["Error", "Error"],
                  "log search preserves context and indexes each occurrence in UTF-16")
            let anchor = all.hits[1].anchor
            let filtered = buffer.resolve(output, id: id, offset: 0, mode: .original,
                query: .init(term: term, regex: regex, inverted: false, matchesOnly: true))
            check(filtered.filteredText == line && filtered.matchingLines == [1] && filtered.index(for: anchor) == 1
                  && (line as NSString).substring(with: filtered.hits[1].range) == "Error",
                  "filtering preserves source coordinates while remapping displayed matches")
            let rolled = buffer.resolve(body + "\nError", id: id, offset: first.utf8.count, mode: .original, query: query)
            check(rolled.index(for: anchor) == 1 && rolled.hits[1].anchor == anchor && rolled.hits.count == 3,
                  "appending, trimming and restoring full log context preserve the active hit")
        }
        print("PASS guarded terminal paste, contextual log search and rolling match positions")
    }

    static func verifyTerminalOutputDelivery() async throws {
        var displays: [DesktopTerminalScreen.Display] = []
        var completed = false
        let output = DesktopTerminalOutput(columns: 80, rows: 24) { displays.append($0) }
        output.receive(Data("prompt".utf8))
        try await wait { displays.last?.text == "prompt" }

        let burst = (0..<100).map { "\r\nline-\($0)" }
        for line in burst { output.receive(Data(line.utf8)) }
        let tail = Data("\u{1B}[32m中文\u{1B}[0m".utf8)
        output.receive(tail.prefix(7))
        output.receive(tail.dropFirst(7))
        output.finish { completed = true }
        try await wait { completed }

        let expected = (["prompt"] + (0..<100).map { "line-\($0)" }).joined(separator: "\n") + "中文"
        check(displays.last?.text == expected && displays.last?.styledRuns.last?.style.foreground == .indexed(2),
              "terminal output preserves order, split UTF-8 and styles through process exit")
        check(displays.count <= 3, "a terminal burst does not queue a separate display for each PTY chunk")
        print("PASS terminal output batching and final output delivery")
    }

    static func verifyLocalTerminal(in root: URL) async throws {
        let fixture = root.appendingPathComponent("terminal fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let kubectl = fixture.appendingPathComponent("kubectl fixture")
        let stub = #"""
        #!/bin/sh
        overlay="${KUBECONFIG%%:*}"
        context=$(/usr/bin/plutil -extract current-context raw -o - "$overlay") || exit 2
        namespace=$(/usr/bin/plutil -extract contexts.0.context.namespace raw -o - "$overlay") || exit 2
        printf '%s|%s|%s|%s|%s|%s\n' "$context" "$namespace" "${KUBECONFIG#*:}" "${AWS_PROFILE-}" "${AWS_DEFAULT_PROFILE-}" "$1"
        """# + "\n"
        try Data(stub.utf8).write(to: kubectl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kubectl.path)
        let primaryBase = fixture.appendingPathComponent("primary config")
        let alternateBase = fixture.appendingPathComponent("alternate config")
        try Data("[]".utf8).write(to: primaryBase)
        try Data("{}".utf8).write(to: alternateBase)
        func connection(_ name: String, base: URL, profile: String, profileKey: String) -> DesktopConnection {
            let context = KubernetesContext(name: name, context: .init(cluster: name, user: "fixture", namespace: nil))
            let otherProfileKey = profileKey == "AWS_PROFILE" ? "AWS_DEFAULT_PROFILE" : "AWS_PROFILE"
            let overrides = CommandEnvironmentOverrides(variables: [profileKey: profile], unset: [otherProfileKey])
            return .init(context: context, executable: kubectl.path,
                         environment: overrides.applying(to: ["KUBECONFIG": base.path, "PATH": fixturePath]),
                         environmentOverrides: overrides)
        }

        let primary = connection("dev's fixture", base: primaryBase, profile: "dev profile", profileKey: "AWS_PROFILE")
        let alternate = connection("qa fixture", base: alternateBase, profile: "qa profile", profileKey: "AWS_DEFAULT_PROFILE")
        let userStartup = fixture.appendingPathComponent("fixture startup", isDirectory: true)
        try FileManager.default.createDirectory(at: userStartup, withIntermediateDirectories: true)
        try Data("PROMPT='fixture> '\nunsetopt PROMPT_SP\nprint -r -- fixture-startup-ready\n".utf8)
            .write(to: userStartup.appendingPathComponent(".zshrc"))
        let environment = ["HOME": fixture.path, "ZDOTDIR": userStartup.path, "PATH": fixturePath,
                           "AWS_PROFILE": "local profile"]
        var shell = try DesktopLocalShell(under: fixture)
        defer { shell.close() }
        try shell.synchronize(connection: primary, namespace: .named("dev"), readOnly: false)
        var output = ""
        var exitStatus: Int32?
        let terminal = try DesktopPTY(shell: shell.command(environment: environment), workingDirectory: fixture) { data in
            DispatchQueue.main.async { output += String(decoding: data, as: UTF8.self) }
        } didExit: { code in
            DispatchQueue.main.async { exitStatus = code }
        }
        defer { terminal.stop() }
        func expectLine(_ line: String) async throws {
            try await wait { output.contains(line + "\r\n") || exitStatus != nil }
            check(exitStatus == nil && output.contains(line + "\r\n"), "local terminal produced \(line)")
        }
        try await expectLine("fixture-startup-ready")
        terminal.send("kubectl first\r")
        try await expectLine("dev's fixture|dev|\(primaryBase.path)|dev profile||first")
        try shell.synchronize(connection: primary, namespace: .named("dev-two"), readOnly: false)
        terminal.send("kubectl second\r")
        try await expectLine("dev's fixture|dev-two|\(primaryBase.path)|dev profile||second")
        try shell.synchronize(connection: alternate, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl third\r")
        try await expectLine("qa fixture|qa|\(alternateBase.path)||qa profile|third")

        let ordinary = DesktopConnection(context: alternate.context, executable: kubectl.path,
                                         environment: ["KUBECONFIG": alternateBase.path, "PATH": fixturePath])
        try shell.synchronize(connection: ordinary, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl ordinary\r")
        try await expectLine("qa fixture|qa|\(alternateBase.path)|local profile||ordinary")

        try shell.synchronize(connection: alternate, namespace: .all, readOnly: false)
        terminal.send("kubectl blocked-all; printf 'all:%s\\n' $?\r")
        try await expectLine("all:1")
        try shell.synchronize(connection: alternate, namespace: .named("qa"), readOnly: true)
        terminal.send("kubectl blocked-readonly; printf 'readonly:%s\\n' $?\r")
        try await expectLine("readonly:1")
        try shell.synchronize(connection: nil, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl blocked-disconnected; printf 'disconnected:%s\\n' $?\r")
        try await expectLine("disconnected:1")

        terminal.resize(columns: 102, rows: 33)
        terminal.send("/bin/stty size\r")
        try await expectLine("33 102")
        terminal.send("/bin/sh -c 'echo fixture-sleeping; exec /bin/sleep 20'\r")
        try await expectLine("fixture-sleeping")
        terminal.send("\u{03}")
        terminal.send("printf 'interrupt:%s\\n' ready\r")
        try await expectLine("interrupt:ready")
        terminal.send("exit 7\r")
        try await wait { exitStatus != nil }
        check(exitStatus == 7, "local terminal reports the shell exit status")

        var otherWindow = try DesktopLocalShell(under: fixture)
        defer { otherWindow.close() }
        try otherWindow.synchronize(connection: primary, namespace: .named("other"), readOnly: false)
        let other = otherWindow.command(environment: environment)
        let result = try await CommandRunner.runInMemory(.init(executable: other.executable,
            arguments: other.arguments + ["-c", "kubectl other"], environment: other.environment))
        check(result.succeeded && result.output.contains("dev's fixture|other|\(primaryBase.path)|dev profile||other"),
              "another workspace launches an independently scoped local shell")
        let primaryData = try Data(contentsOf: primaryBase)
        let alternateData = try Data(contentsOf: alternateBase)
        check(primaryData == Data("[]".utf8) && alternateData == Data("{}".utf8),
              "desktop terminal keeps base kubeconfig files unchanged")

        let session = DesktopLocalTerminalSession()
        defer { session.stop() }
        func startSession(_ namespace: String) {
            session.start(connection: primary, namespace: .named(namespace), readOnly: false, environment: environment)
        }
        startSession("dev")
        try await wait { session.display.text.contains("fixture-startup-ready") }
        check(session.scopeTitle == "dev's fixture / dev", "the terminal footer shows the published scope")
        let originalTarget = session.inputTarget
        session.synchronize(connection: primary, namespace: .all, readOnly: false)
        check(originalTarget != nil && originalTarget?.id != session.inputTarget?.id,
              "switching local terminal scope invalidates pending paste previews")
        check(session.scopeTitle == studioText("请选择具体命名空间"), "an aggregate namespace shows the reason synchronization is unavailable")
        session.synchronize(connection: primary, namespace: .named("dev"), readOnly: true)
        check(session.scopeTitle == studioText("只读 · Kubernetes 同步暂停"), "a read-only scope is shown as paused")
        session.send("printf 'old-%s\\n' session-marker\r")
        try await wait { session.display.text.contains("old-session-marker") }

        var restarts = 0
        session.restart {
            check(!session.running && !session.stopping, "restart waits for the old PTY to finish")
            restarts += 1
            startSession("next")
        }
        check(session.stopping && restarts == 0, "restart queues a new session behind the current process")
        try await wait { restarts == 1 && session.running && session.display.text.contains("fixture-startup-ready") }
        check(session.scopeTitle == "dev's fixture / next" && !session.display.text.contains("old-session-marker"),
              "restart clears the old output and publishes the new scope")
        session.send("printf 'new-%s\\n' session-marker\r")
        try await wait { session.display.text.contains("new-session-marker") }
        session.restart { restarts += 1 }
        session.stop()
        try await wait { !session.running }
        check(restarts == 1 && session.presentationStatus.phase == .stopped
            && session.scopeTitle == nil && session.display.text.contains("new-session-marker"),
              "closing cancels a queued restart and leaves prior output available")
        print("PASS embedded local shell, PTY resize and interrupt, workspace scope synchronization and isolation")
    }

    static func verifyLocalTerminalStartup(in root: URL) async throws {
        let fixture = root.appendingPathComponent("local-shell-startup", isDirectory: true)
        let files = FileManager.default
        let userBin = fixture.appendingPathComponent("user bin", isDirectory: true)
        let custom = fixture.appendingPathComponent("custom brew", isDirectory: true)
        let fallback = fixture.appendingPathComponent("fallback brew", isDirectory: true)
        func makeTool(_ name: String, in directory: URL, script: String) throws {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        for prefix in [custom, fallback] {
            try makeTool("brew", in: prefix.appendingPathComponent("bin"), script: "exit 99")
            try files.createDirectory(at: prefix.appendingPathComponent("sbin"), withIntermediateDirectories: true)
        }
        try makeTool("fzf", in: custom.appendingPathComponent("bin"), script: "printf 'fixture-fzf\\n'")
        try makeTool("shared-tool", in: userBin, script: "printf 'original-tool\\n'")
        try makeTool("shared-tool", in: custom.appendingPathComponent("bin"), script: "printf 'brew-tool\\n'")
        let originalPath = userBin.path + ":/usr/bin:/bin"
        let augmentedPath = originalPath + ":" + custom.path + "/bin:" + custom.path + "/sbin"
        let environment = ["PATH": originalPath, "HOMEBREW_PREFIX": custom.path, "HOME": fixture.path]
        check(DesktopLocalShell.pathIncludingHomebrew(environment) == augmentedPath,
              "Homebrew directories append after the user's original PATH")

        let existing = userBin.path + "::" + fallback.path + "/bin/:/usr/bin:/usr/bin"
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": existing], fallbackPrefixes: [custom.path])
              == existing + ":" + fallback.path + "/sbin",
              "the inherited brew wins and existing PATH spellings, duplicates, and empty entries are preserved")
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": originalPath, "HOMEBREW_PREFIX": "/missing"],
                                                     fallbackPrefixes: [fallback.path, custom.path])
              == originalPath + ":" + fallback.path + "/bin:" + fallback.path + "/sbin",
              "fallback discovery selects the first valid installation")
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": originalPath], fallbackPrefixes: ["/missing"]) == originalPath,
              "PATH is unchanged when Homebrew cannot be found")

        let startup = #"""
        print -r -- "fzf-path=$(command -v fzf)"
        fzf --version
        shared-tool
        PROMPT='%n@%m %1~ %# '
        RPROMPT=''
        unset NO_COLOR
        setopt promptpercent
        """#
        try Data(startup.utf8).write(to: fixture.appendingPathComponent(".zshrc"))
        let shell = try DesktopLocalShell(under: fixture)
        defer { shell.close() }
        let command = shell.command(environment: environment)
        let result = try await CommandRunner.runInMemory(.init(executable: command.executable,
            arguments: command.arguments + ["-c", ":"], environment: command.environment))
        check(result.succeeded && result.output.contains("fzf-path=" + custom.path + "/bin/fzf")
            && result.output.contains("fixture-fzf") && result.output.contains("original-tool"),
              "the user's startup file can run fzf while conflicting executables keep their original precedence")

        let session = DesktopLocalTerminalSession()
        defer { session.stop() }
        session.resize(columns: 24, rows: 24)
        session.start(connection: nil, namespace: .all, readOnly: false, environment: environment)
        let promptColors: [DesktopTerminalScreen.Color] = [.indexed(2), .indexed(4), .indexed(5)]
        do {
            try await wait {
                var visibleColors: [DesktopTerminalScreen.Color] = []
                for color in session.display.styledRuns.compactMap(\.style.foreground) where color != visibleColors.last {
                    visibleColors.append(color)
                }
                return visibleColors == promptColors
            }
        } catch {
            let display = session.display
            throw DesktopReadError("Fixture default prompt did not render the expected colors. Output: \(display.text.debugDescription)")
        }
        session.send("cd /usr\r")
        try await wait {
            let display = session.display
            let pathRuns = display.styledRuns.reversed().prefix { $0.style.foreground == .indexed(5) }.reversed()
            let text = display.text as NSString
            return pathRuns.map { text.substring(with: $0.range) }.joined() == "/usr"
        }
        session.stop()
        try await wait { !session.running }

        try Data("PROMPT='custom prompt> '\n".utf8).write(to: fixture.appendingPathComponent(".zshrc"))
        session.start(connection: nil, namespace: .all, readOnly: false, environment: environment)
        try await wait { session.display.text.contains("custom prompt> ") }
        check(session.display.styledRuns.isEmpty, "a custom prompt remains unmodified")
        session.stop()
        try await wait { !session.running }
        print("PASS local terminal Homebrew PATH order, fzf lookup at startup, and default and custom prompt rendering")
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

    static func verifyLogTimestampModes() {
        let first = "2026-12-06T10:00:00.123000000Z"
        let prefix = "[pod/fixture/api] "
        let same = "2026-12-06 18:00:00,123+0800 INFO 中文"
        let different = "2026-12-06T10:00:00.123000001Z WARN later"
        let wrapped = "[2026-12-06T06:00:00.123-04:00] INFO bracketed"
        let unknown = "2026-12-06 18:00:00.123 INFO unknown zone"
        let invalid = "2026-11-31T10:00:00.123Z INFO invalid date"
        let json = #"{"timestamp":"2026-12-06T10:00:00.123Z","level":"INFO"}"#
        let message = "INFO upstream response at 2026-12-06T10:00:00.123Z"

        let original = prefix + first + " " + same + "\r\n" + first + " " + different + "\n"
            + first + " \t" + wrapped + "\n" + first + " " + unknown + "\n" + first + " " + invalid + "\n"
            + first + " " + json + "\n" + first + " " + message + "\n\n  continued"
        let deduplicated = prefix + same + "\r\n" + first + " " + different + "\n"
            + "\t" + wrapped + "\n" + first + " " + unknown + "\n" + first + " " + invalid + "\n"
            + first + " " + json + "\n" + first + " " + message + "\n\n  continued"
        check(PodLogTimestampMode.deduplicate.display(original) == deduplicated,
              "deduplicate only equal zoned instants, keeping adjacent nanoseconds and embedded timestamps")
        let preferred = prefix + same + "\r\n" + different + "\n"
            + "\t" + wrapped + "\n" + first + " " + unknown + "\n" + first + " " + invalid + "\n"
            + first + " " + json + "\n" + first + " " + message + "\n\n  continued"
        check(PodLogTimestampMode.preferApplication.display(original) == preferred,
              "prefer valid application timestamps and retain Kubernetes timestamps for other lines")
        check(PodLogTimestampMode.hideKubernetes.display(original) == prefix + same + "\r\n" + different + "\n"
            + "\t" + wrapped + "\n" + unknown + "\n" + invalid + "\n" + json + "\n" + message + "\n\n  continued",
              "hiding Kubernetes timestamps preserves application payload, prefix and line endings")
        check(PodLogTimestampMode.original.display(original) == original, "original display leaves all output intact")
        print("PASS log timestamp modes, timezone equivalence, nanosecond precision, and original output")
    }

    static func verifySessionIssueOrdinals() {
        let second = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func issue(at date: Date?, reason: String = "Test failure", scope: String = "fixture / payments",
                   target: DesktopSessionIssueTarget = .activity(UUID())) -> DesktopSessionIssue {
            .init(target: target, title: "Restart", scope: scope, reason: reason, severity: .failure, date: date)
        }
        let first = issue(at: second.addingTimeInterval(0.9))
        let secondMatch = issue(at: second.addingTimeInterval(0.2))
        let issues = [first, issue(at: second, reason: "Other failure"), secondMatch,
                      issue(at: second.addingTimeInterval(1)), issue(at: second, scope: "other namespace"),
                      issue(at: second, target: .container(UUID())), issue(at: nil), issue(at: nil)]
        check(DesktopSessionIssue.duplicateOrdinals(in: issues) == [first.id: 1, secondMatch.id: 2],
              "only same-second identical issues are numbered in display order, preserving each target")
    }

    static func verifyDesktopBetaPreferences() {
        let suite = "LEODeck.BetaFeatures." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DesktopBetaPreferences(defaults: defaults)
        check(preferences.enabled.isEmpty, "all desktop Beta features are hidden by default")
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
        let backendRows = try await DesktopResourceRelations.readServiceEndpoints(for: services[0].reference, in: dev)
        check(backendRows.map(\.address) == ["10.1.2.3", "10.1.2.4", "10.1.2.5"]
              && backendRows[0].pod?.uid == "dev-fixture-qa-Pod-web" && !backendRows[1].ready,
              "Service details keep endpoint addresses, explicit readiness and the linked Pod across duplicate slices")
        let serviceInventory = try await DesktopResourceRelations.readServiceEndpointInventory(in: dev, namespace: .all)
        let otherNamespace = DesktopResourceReference(kind: .services, name: "web", namespace: "ops", uid: nil)
        check(serviceInventory.readiness(for: services[0].reference) == endpoints
              && serviceInventory.readiness(for: otherNamespace) == .init(ready: 0, total: 0),
              "Service list readiness matches the inspector and does not cross namespaces")
        let testServices = Data("""
        {"items": [
          {"metadata": {"name": "gateway", "namespace": "qa"},
           "spec": {"type": "LoadBalancer", "clusterIPs": ["10.96.42.18", "2001:db8::18"],
                    "externalIPs": ["192.0.2.18"], "selector": {"app": "gateway"},
                    "ports": [{"name": "https", "port": 443, "targetPort": "tls", "nodePort": 30443},
                              {"port": 80, "targetPort": 8080}, {"port": 53, "protocol": "UDP"}]},
           "status": {"loadBalancer": {"ingress": [{"hostname": "gateway.example.test"}, {"ip": "192.0.2.23"}]}}},
          {"metadata": {"name": "headless", "namespace": "qa"}, "spec": {"clusterIP": "None"}},
          {"metadata": {"name": "alias", "namespace": "qa"},
           "spec": {"type": "ExternalName", "externalName": "upstream.example.test"}},
          {"metadata": {"name": "pending", "namespace": "qa"}, "spec": {"type": "LoadBalancer"}}
        ]}
        """.utf8)
        let examples = try DesktopResourceRow.decode(testServices, kind: .services)
        let gateway = examples.first?.sharedSummary
        check(gateway?.service?.kind == .loadBalancer
              && gateway?.service?.clusterIPs == ["10.96.42.18", "2001:db8::18"]
              && gateway?.service?.searchableAddresses.contains("gateway.example.test") == true
              && gateway?.service?.loadBalancerAddresses.contains("192.0.2.23") == true
              && gateway?.service?.externalIPs == ["192.0.2.18"], "Service addresses survive summary caching")
        check(gateway?.service?.ports.map(\.target) == ["tls", "8080", "53"]
              && gateway?.service?.ports.first?.nodePort == 30443
              && gateway?.service?.ports.map(\.protocolName) == ["TCP", "TCP", "UDP"]
              && gateway?.servicePorts == ["https", "443", "80", "53"]
              && gateway?.serviceSelector == ["app": "gateway"], "Service port mappings preserve forwarding and selector inputs")
        check(examples[1].service?.kind == .headless && examples[2].service?.externalName == "upstream.example.test"
              && examples[3].service?.waitsForLoadBalancer == true, "Service types distinguish headless, aliases and pending load balancers")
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
        let configuredScope = DesktopNamespace.configured(["ops", "qa"])
        let configuredGrants = try await DesktopRBACDetails.grants(in: prod, namespace: configuredScope)
        check(configuredGrants.issues.count == 1 && configuredGrants.permissionIssues == configuredGrants.issues
            && configuredGrants.issues[0].contains("ops")
            && Set(configuredGrants.grants.filter { $0.subject == grantSubject }.map(\.binding.name)) ==
                ["prod-local-grant", "prod-cluster-grant"],
            "RBAC retains readable grants after a configured namespace is denied")
        let account = try await DesktopResourceReader.row(
            .init(kind: .serviceaccounts, name: "robot", namespace: "qa", uid: nil), in: prod)
        let configuredRelations = try await DesktopRBACDetails.relations(
            for: account, in: prod, crossNamespaceScope: configuredScope)
        check(configuredRelations.issue?.contains("ops") == true
            && Set(configuredRelations.links.map(\.target.name)) == ["prod-local-grant", "prod-cluster-grant"],
            "RBAC relations retain readable bindings and identify the denied namespace")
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
        try Data(#"{"finish_watch":true}"#.utf8).write(to: control)
        defer { try? FileManager.default.removeItem(at: control) }
        let subscription = try source.subscribe(version: initial.version)
        defer { subscription.stop() }
        var changes: [String] = []
        for try await event in subscription.events {
            switch event.change {
            case .upsert(let row): changes.append(row.name + "=" + row.status)
            case .delete(let row): changes.append("delete:" + row.name)
            case .bookmark: break
            }
        }
        check(changes.count == 3 && changes[0].hasPrefix("dev-stream-event=")
            && changes[1] == "web=Pending" && changes[2] == "delete:dev-baseline",
              "Watch delivers all events in order before EOF")

        var screen = DesktopTerminalScreen()
        screen.receive(Data("command\r\u{1B}[2Kresult".utf8))
        let unicode = Data("中文".utf8)
        screen.receive(unicode.prefix(2))
        screen.receive(unicode.dropFirst(2))
        check(screen.display.text == "result中文", "native terminal redraws lines and preserves split UTF-8 sequences")
        screen.receive(Data("\r\n🙂ab\u{1B}[D".utf8))
        check(screen.display.cursor == .init(utf16Offset: "result中文\n🙂a".utf16.count, virtualColumns: 0),
              "native terminal caret follows cursor movement across UTF-16 characters")
        screen.receive(Data("\u{1B}[?25l".utf8))
        check(screen.display.cursor == nil, "native terminal honors a hidden caret without changing the text")
        screen.receive(Data("\u{1B}[?25h\u{1B}[10G".utf8))
        check(screen.display.cursor == .init(utf16Offset: screen.display.text.utf16.count, virtualColumns: 6),
              "native terminal restores the caret in empty cells past the end of a line")
        var coloredScreen = DesktopTerminalScreen()
        coloredScreen.receive(Data("\u{1B}[1;32m用🙂\u{1B}[38;5".utf8))
        coloredScreen.receive(Data(";141;22m / \u{1B}[48;2;12;34;56m路径\u{1B}[0m $".utf8))
        check(coloredScreen.display.text == "用🙂 / 路径 $" && coloredScreen.display.styledRuns == [
            .init(range: NSRange(location: 0, length: 3), style: .init(foreground: .indexed(2), bold: true)),
            .init(range: NSRange(location: 3, length: 3), style: .init(foreground: .indexed(141))),
            .init(range: NSRange(location: 6, length: 2), style: .init(foreground: .indexed(141), background: .rgb(12, 34, 56)))
        ], "native terminal retains ANSI colors across chunks and keeps attributed ranges in UTF-16")
        coloredScreen.receive(Data("\r\u{1B}[2Kplain".utf8))
        check(coloredScreen.display.text == "plain" && coloredScreen.display.styledRuns.isEmpty,
              "erasing and redrawing a line removes its former colors")
        print("PASS XRay, UsedBy, Pod/Container metrics, RBAC subjects, Watch events and terminal screen")
    }

    static func verifyCronJobTiming() {
        func date(_ raw: String) -> Date {
            guard let timestamp = DesktopCronJobTiming.timestamp(raw) else {
                fatalError("Invalid CronJob fixture timestamp: " + raw)
            }
            return timestamp
        }
        func timing(_ schedule: String, zone: String? = "Etc/UTC", suspended: Bool = false) -> DesktopCronJobTiming {
            var spec: [String: Any] = ["schedule": schedule, "suspend": suspended]
            spec["timeZone"] = zone
            return .init(spec: spec, status: ["lastScheduleTime": "2025-01-06T12:03:00.125Z"],
                         created: "2025-01-01T00:00:00Z")
        }
        let monday = date("2025-01-06T12:10:00Z")
        check(timing("*/5 * * * *").nextScheduled(after: monday) == date("2025-01-06T12:15:00Z"),
              "CronJob schedules start strictly after the current minute")
        check(timing("10,20 12-14/2 13 jan Mon").nextScheduled(after: monday) == date("2025-01-06T12:20:00Z"),
              "CronJob expressions support lists, ranges, steps, names and day-of-month/weekday OR")
        check(timing("0 9 13 * ?").nextScheduled(after: monday) == date("2025-01-13T09:00:00Z"),
              "CronJob question marks act as wildcard fields")
        check(timing("@weekly").nextScheduled(after: monday) == date("2025-01-12T00:00:00Z"),
              "CronJob schedule macros expand to the expected time")
        let interval = timing("@every 15m2.5s", zone: nil)
        check(interval.lastScheduled == date("2025-01-06T12:03:00.125Z")
              && interval.nextScheduled(after: monday) == date("2025-01-06T12:18:02Z")
              && !interval.estimatesInUTC, "interval schedules are anchored to the last recorded schedule")
        let spring = timing("30 2 * * *", zone: "America/Los_Angeles")
        check(spring.nextScheduled(after: date("2025-03-09T08:00:00Z")) == date("2025-03-10T09:30:00Z"),
              "CronJob calculations skip wall-clock times missing at Spring DST")
        let fall = timing("30 1 * * *", zone: "America/Los_Angeles")
        check(fall.nextScheduled(after: date("2025-11-02T08:30:00Z")) == date("2025-11-02T09:30:00Z"),
              "CronJob calculations visit repeated wall-clock times at Fall DST")
        check(timing("0 * * * *", zone: nil).estimatesInUTC && timing("@daily", zone: "Invalid/Zone").nextScheduled(after: monday) == nil
              && timing("@daily", suspended: true).nextScheduled(after: monday) == nil
              && timing("0 0 31 2 *").nextScheduled(after: monday) == nil,
              "unknown default zones are identified, while invalid or suspended schedules have no next run")
        let changed = timing("*/5 * * * *").replacingExpression("15 9 * * 1")
        check(changed.upcoming(after: date("2026-11-30T09:15:00Z"), limit: 3) == [
            date("2026-12-07T09:15:00Z"), date("2026-12-14T09:15:00Z"), date("2026-12-21T09:15:00Z")
        ], "schedule previews calculate distinct upcoming runs in the existing schedule time zone")
        check(!DesktopCronJobTiming.isValidExpression("60 * * * *")
              && !DesktopCronJobTiming.isValidExpression("CRON_TZ=UTC 0 9 * * *")
              && DesktopCronJobTiming.isValidExpression("  @daily  "), "new expressions use Kubernetes syntax")
    }

    static func verifyResourceSearch() {
        var scope = DesktopResourceSearchScope(.named("payments"))
        scope.set(.named("staging"), selected: true)
        check(scope.namespaces == [.named("payments"), .named("staging")], "search scope keeps both explicit namespaces")
        scope.set(.named("payments"), selected: false)
        check(scope.namespaces == [.named("staging")], "search scope removes one namespace independently")
        scope.set(.all, selected: true)
        check(scope.namespaces == [.all], "all namespaces replaces explicit selections")
        scope.set(.named("staging"), selected: true)
        check(scope.namespaces == [.named("staging")], "explicit selection replaces all namespaces")
        scope.set(.named("staging"), selected: false)
        check(scope.namespaces.isEmpty, "an empty draft scope does not become all namespaces")

        check(DesktopResourceSearchInventory.supportedKinds == [.pods, .deployments, .services],
              "resource finder supports Pods, Deployments, and Services")
        let app = DesktopResourceSearchInventory.Label(key: "app", value: "api")
        let tier = DesktopResourceSearchInventory.Label(key: "tier", value: "backend")
        let empty = DesktopResourceSearchInventory.Label(key: "empty", value: "")
        var allRows: [DesktopResourceRow] = []
        for kind in DesktopResourceSearchInventory.supportedKinds {
            func row(_ name: String, _ namespace: String, _ labels: [String: String]) -> DesktopResourceRow {
                .init(reference: .init(kind: kind, name: name, namespace: namespace, uid: nil), name: name,
                      status: "", summary: "", created: "", warning: false, labels: labels, annotations: [:])
            }
            let rows = [
                row("api", "staging", ["app": "api", "tier": "backend"]),
                row("00-api-canary", "dev", ["app": "api", "tier": "backend", "kind": kind.rawValue]),
                row("api", "dev", ["app": "api", "tier": "backend"]),
                row("api-worker", "dev", ["app": "worker", "tier": "backend", "empty": ""]),
                row("api-frontend", "dev", ["app": "api", "tier": "frontend"]),
                row("api-without-tier", "dev", ["app": "api"]),
                row("unrelated", "dev", ["app": "api", "tier": "backend"])
            ]
            allRows += rows
            let inventory = DesktopResourceSearchInventory(rows)
            check(inventory.matches(name: "", labels: []).isEmpty, "no results before a \(kind) search")
            check(inventory.matches(name: " API ", labels: [app, tier]).map(\.id) == ["dev/api", "staging/api", "dev/00-api-canary"],
                  "\(kind) name and every label must match, with exact names first and same-name namespaces retained")
            check(inventory.matches(name: "api", labels: [app]).count == 5 && inventory.matches(name: "api", labels: []).count == 6,
                  "removing a label broadens \(kind) results while preserving the name filter")
            check(inventory.matches(name: "", labels: [app, tier]).count == 4 && inventory.labelValues["app"] == ["api", "worker"],
                  "\(kind) label-only search and deduplicated label suggestions")
            check(inventory.matches(name: "", labels: [tier, empty]).map(\.id) == ["dev/api-worker"],
                  "empty \(kind) label values match only resources carrying the label")
        }
        let allTypes = DesktopResourceSearchInventory(allRows)
        let groups = allTypes.groups(name: "api", labels: [app, tier])
        check(groups.map(\.kind) == [.pods, .deployments, .services] && groups.allSatisfy { group in
            group.rows.map(\.id) == ["dev/api", "staging/api", "dev/00-api-canary"]
                && group.rows.allSatisfy { $0.reference.kind == group.kind }
        }, "all-types search groups same-name resources and preserves exact-match ordering within each type")
        let serviceOnly = DesktopResourceSearchInventory.Label(key: "kind", value: "services")
        check(allTypes.labelValues["kind"] == ["deployments", "pods", "services"]
            && allTypes.groups(name: "api", labels: [app, tier, serviceOnly]).map(\.kind) == [.services],
              "all-types label suggestions include every type and empty groups are omitted")
    }

    static func verifyResourceSearchHistory() throws {
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "reader", namespace: "payments"))
        let currentContext = DesktopContextKey(context, kubeconfig: "/fixture/config")
        let otherContext = DesktopContextKey(context, kubeconfig: "/fixture/other")
        var scope = DesktopResourceSearchScope(.named("billing"))
        scope.set(.named("staging"), selected: true)
        let labels: [DesktopResourceSearchInventory.Label] = [.init(key: "app", value: "api"), .init(key: "tier", value: "backend")]
        let recent = DesktopResourceSearchHistory.Query(kind: nil, scope: scope, name: " api ", labels: labels)
        let labelsOnly = DesktopResourceSearchHistory.Query(kind: .services, scope: .init(.all), name: "", labels: labels)
        var history = DesktopResourceSearchHistory()
        history.record(.init(kind: .pods, scope: scope, name: " ", labels: []), in: currentContext)
        check(history.entries(in: currentContext).isEmpty, "blank finder visits do not create history")
        history.record(recent, in: currentContext)
        history.record(labelsOnly, in: currentContext)
        history.record(labelsOnly, in: otherContext)
        history.record(.init(kind: nil, scope: scope, name: "API", labels: Array(labels.reversed())), in: currentContext)
        let data = try JSONEncoder().encode(history)
        let restored = try JSONDecoder().decode(DesktopResourceSearchHistory.self, from: data)
        check(restored.entries(in: currentContext).map(\.query) == [recent, labelsOnly],
              "history restores name, all types, multiple namespaces and labels and promotes equivalent queries")
        check(restored.entries(in: otherContext).map(\.query) == [labelsOnly], "same-named contexts keep separate history across kubeconfigs")
        for index in 0..<25 {
            history.record(.init(kind: .deployments, scope: scope, name: "app-\(index)", labels: []), in: currentContext)
        }
        check(history.entries(in: currentContext).count == 20
            && history.entries(in: currentContext).last?.query.name == "app-5", "history evicts the oldest searches")
    }

    static func verifyP4(in root: URL) async throws {
        verifyCronJobTiming()
        let event = DesktopEventDetail(["reason": "FailedCreate", "note": "CreateCluster failed (cluster_already_exists)."], lastObserved: nil)
        check(DesktopBatchTroubleshooting.event(reason: event.reason, message: event.message, for: .cronjobs) == .clusterAlreadyExists
              && DesktopBatchTroubleshooting.event(reason: "CLUSTER_ALREADY_EXISTS", message: nil, for: .jobs) == .clusterAlreadyExists,
              "batch events recognize the cluster conflict in the reason or message")
        check(DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("stderr: {\"code\":\"CLUSTER_ALREADY_EXISTS\"}")
              && !DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("NOT_CLUSTER_ALREADY_EXISTS")
              && !DesktopBatchTroubleshooting.mentionsClusterAlreadyExists("CLUSTER_ALREADY_EXISTS_CHECK")
              && DesktopBatchTroubleshooting.event(reason: "FailedCreate", message: "quota exceeded", for: .jobs) == .podCreation,
              "exact cluster conflict codes trigger guidance and other create failures keep their own advice")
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
        var verifiedSchedule: DesktopResourceRow?
        _ = try await ResourceMutations.execute(suspend, preview: paused, review: nil,
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == suspend.target.resource && verifiedSchedule?.cronSuspended == true,
              "the switch receives the verified suspended CronJob and its UID")
        let resume = ResourceMutationRequest(action: .resumeCronJob, target: cron(dev), workspaceNamespace: qa)
        let resumed = try await ResourceMutations.prepare(resume)
        check(resumed.identity.uid == suspend.target.resource.uid && resumed.identity.version == "18",
              "resume preflight rechecks the same CronJob at its new resource version")
        _ = try await ResourceMutations.execute(resume, preview: resumed, review: nil,
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == resume.target.resource && verifiedSchedule?.cronSuspended == false,
              "the switch receives the verified enabled CronJob")
        let timeoutTarget = MaintenanceTarget(connection: dev, resource: .init(kind: .cronjobs, name: "report-a",
            namespace: "qa", uid: "dev-fixture-qa-CronJob-report-a"))
        let timeoutRequest = ResourceMutationRequest(action: .suspendCronJob, target: timeoutTarget, workspaceNamespace: qa)
        let timeoutPreview = try await ResourceMutations.prepare(timeoutRequest)
        do {
            _ = try await ResourceMutations.execute(timeoutRequest, preview: timeoutPreview, review: nil,
                onVerifiedSchedule: { _ in check(false, "an unverified write must not update the switch") }, validate: {})
            check(false, "a write timeout followed by an unreadable CronJob must stay unverified")
        } catch let failure as ResourceMutationFailure where failure == .scheduleUnverified {
            let record = MaintenanceRecord(action: timeoutRequest.action.title, target: timeoutTarget,
                                           detail: failure.localizedDescription, outcome: failure.maintenanceOutcome)
            check(record.outcome == .attention && !record.failed && ResourceMutationFailure.conflict.maintenanceOutcome == .failed,
                  "unverified submissions stay visible as attention without counting as failed writes")
            let data = try Data(contentsOf: root.appendingPathComponent("p4-state.json"))
            let writes = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
            check(writes?["report-a"]?["suspend"] as? Bool == true,
                  "the server can apply a patch even when the write and its verification time out")
        }
        let denied = ResourceMutationRequest(action: .suspendCronJob, target: cron(prod), workspaceNamespace: qa)
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }
        let cadenceTarget = MaintenanceTarget(connection: dev, resource: .init(kind: .cronjobs, name: "report-z",
            namespace: "qa", uid: "dev-fixture-qa-CronJob-report-z"))
        let cadenceRequest = ResourceMutationRequest(action: .configureCronSchedule, target: cadenceTarget, workspaceNamespace: qa)
        let cadence = try await ResourceMutations.prepare(cadenceRequest)
        try await expectError("有效的五段 Cron") {
            _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil, scheduleExpression: "60 * * * *", validate: {})
        }
        _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil, scheduleExpression: " 15  9 * * 1 ",
                                                onVerifiedSchedule: { verifiedSchedule = $0 }, validate: {})
        check(verifiedSchedule?.reference == cadenceTarget.resource && verifiedSchedule?.cronTiming?.expression == "15 9 * * 1"
              && verifiedSchedule?.cronTiming?.timeZoneName == "Etc/UTC" && verifiedSchedule?.cronSuspended == true,
              "cadence edits verify the new schedule and preserve time zone and pause status")
        if case .cronJob(let limits) = verifiedSchedule?.workloadDetails {
            check(limits.successfulHistoryLimit == 0 && limits.failedHistoryLimit == 2 && limits.historyTTL == 480
                  && limits.startingDeadline == 120, "cadence edits preserve history and deadline settings")
        } else { check(false, "the verified CronJob retains its history configuration") }
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(cadenceRequest, preview: cadence, review: nil,
                                                    scheduleExpression: "0 * * * *", validate: {})
        }
        let deniedCadence = ResourceMutationRequest(action: .configureCronSchedule, target: cron(prod), workspaceNamespace: qa)
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(deniedCadence) }
        let prodRow = try await DesktopResourceReader.row(cron(prod).resource, in: prod)
        check(!prodRow.cronSuspended && prodRow.tableField("spec.schedule") == "20 * * * *"
              && prodRow.tableField("metadata.labels.tier.level") == "batch"
              && prodRow.cronTiming?.lastScheduled == DesktopCronJobTiming.timestamp("2026-11-26T00:20:00Z")
              && prodRow.cronTiming?.timeZoneName == "Etc/UTC",
              "same-name prod CronJob is unchanged and nested columns resolve")
        let prodHistory = try await DesktopResourceRelations.cronJobRunHistory(for: prodRow.reference, in: prod)
        check(prodHistory.lastManuallyTriggered == DesktopCronJobTiming.timestamp("2026-11-26T02:00:00Z")
              && prodHistory.lastStarted == DesktopCronJobTiming.timestamp("2026-11-26T03:15:00Z"),
              "CronJob history distinguishes the most recent actual Job start from manual creation and verifies the owner UID")
        let devHistory = try await DesktopResourceRelations.cronJobRunHistory(for: cron(dev).resource, in: dev)
        check(devHistory.lastStarted == DesktopCronJobTiming.timestamp("2026-11-26T01:05:00Z"),
              "CronJob start history includes manual Jobs and skips Jobs with no recorded start")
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
        let webPorts = ForwardPorts(local: "", remote: "8080", namedPorts: [], browserScheme: .http)!
        let preset = DesktopForwardPreset(target: devPod, title: "Web Fixture", ports: webPorts)
        check(preset.matches(devPod) && !preset.matches(prodPod) && preset.local.isEmpty && preset.remote == "8080", "preset targets are scoped")
        var legacyPreset = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset)) as! [String: Any]
        legacyPreset.removeValue(forKey: "browserScheme")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyPreset)
        let decodedLegacyPreset = try JSONDecoder().decode(DesktopForwardPreset.self, from: legacyData)
        check(decodedLegacyPreset.browserScheme == nil, "older presets can still use automatic browser protocol detection")
        try await expectError("权限不足") { _ = try await WorkloadMaintenance.prepare(.init(action: .forward, target: prodPod)) }
        let settings = EnvironmentFiles(directory: root.appendingPathComponent("p4-config"))
        let model = WorkbenchModel(files: settings)
        check(model.saveForwardPreset(preset) && model.saveDesktopColumns(.init(scope: dev.environmentScope,
            resource: DesktopColumnLayout.resourceKey(.cronjobs), columns: [.init(kind: .field, name: "Schedule", path: "spec.schedule")])),
            "preset and column layout persist")
        let reloaded = WorkbenchModel(files: settings)
        check(reloaded.preferences.forwardPresets == [preset]
              && reloaded.preferences.resourceColumns?.first?.columns.first?.path == "spec.schedule", "P4 settings round trip")

        let store = DesktopSnapshotStore(directory: root)
        let yaml = try await DesktopSnapshotCapture.yaml(cron(dev).resource, in: dev)
        let record = try await store.save(yaml, connection: dev, resource: cron(dev).resource)
        let contents = try await store.yaml(for: record, scope: dev.environmentScope)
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
        let other = try await store.list(scope: prod.environmentScope, namespace: qa)
        check(other.isEmpty, "snapshot history is context isolated")
        let secret = DesktopResourceReference(kind: .secrets, name: "tls", namespace: "qa", uid: "dev-fixture-qa-Secret-tls")
        let redacted = try await DesktopSnapshotCapture.yaml(secret, in: dev)
        check(redacted.contains("tls") && !redacted.contains("\ndata:"), "Secret snapshot contains metadata only")
        let keys = try await DesktopResourceReader.secretKeys(for: secret, in: dev)
        check(keys == ["binary", "empty", "token"], "Secret detail discovery returns key names only")
        let token = try await DesktopResourceReader.secretValue(for: "token", resource: secret, in: dev)
        let binary = try await DesktopResourceReader.secretValue(for: "binary", resource: secret, in: dev)
        let empty = try await DesktopResourceReader.secretValue(for: "empty", resource: secret, in: dev)
        check(token.value == "fixture-token" && token.format == .text && binary.value == "/wA="
            && binary.format == .base64 && empty.value.isEmpty, "Explicit Secret reveal reads one key and preserves empty and binary entries")
        try await expectError("读取资源失败") {
            _ = try await DesktopResourceReader.secretValue(for: "missing", resource: secret, in: dev)
        }
        let replacedSecret = DesktopResourceReference(kind: .secrets, name: "tls", namespace: "qa", uid: "replacement")
        try await expectError("环境已切换") {
            _ = try await DesktopResourceReader.secretValue(for: "token", resource: replacedSecret, in: dev)
        }
        try await expectError("Kubernetes 权限") {
            _ = try await DesktopResourceReader.secretKeys(for: secret, in: prod)
        }

        func helm(_ connection: DesktopConnection) -> DesktopHelmReader {
            .init(executable: root.appendingPathComponent("helm-p4.py").path, connection: connection, namespace: qa)
        }
        let pinnedConfig = root.appendingPathComponent("bound-helm-config.json")
        let helmEnvironment = dev.environment.merging([
            "KUBECONFIG": root.appendingPathComponent("original-helm-config.json").path,
            "HELM_KUBEAPISERVER": "https://ignored.example.invalid",
            "LEODECK_EXPECTED_HELM_KUBECONFIG": pinnedConfig.path,
        ]) { _, override in override }
        let boundHelm = helm(.init(context: dev.context, executable: dev.executable,
                                   environment: helmEnvironment, kubeconfigSnapshot: pinnedConfig))
        let devReleases = try await boundHelm.releases()
        let prodReleases = try await helm(prod).releases()
        check(devReleases.first?.chart == "dev-service-2.0" && prodReleases.first?.chart == "prod-service-9.0",
              "same-name Helm releases resolve to their own contexts")
        let history = try await boundHelm.history(devReleases[0])
        check(history.map(\.revision) == [2, 1], "Helm history keeps revisions")
        let detailedStatus = try await boundHelm.detail(devReleases[0], tab: .status, revision: 2)
        let parsedStatus = DesktopHelmStatusOutput(detailedStatus + "\nNOTES:\nSTATUS: example output", release: devReleases[0])
        check(parsedStatus?.status == "deployed" && parsedStatus?.description == "dev fixture release"
              && parsedStatus?.notes == "STATUS: example output", "Helm status keeps status and freeform notes separate")
        let values = try await boundHelm.detail(devReleases[0], tab: .values, revision: 1)
        check(values.contains("fixtureValues: dev"), "read-only Helm revision and values")
        try await expectError("Forbidden") { _ = try await helm(prod).detail(prodReleases[0], tab: .manifest, revision: nil) }
        print("PASS CronJob timing and suspension, scoped presets, filters, columns, snapshots and read-only Helm")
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
        try Data(#"{"deployment_reply":"conflict"}"#.utf8).write(to: state)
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
        let invalid = try await ResourceMutations.review(yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: many"), preview: first)
        try await expectError("spec.replicas must be an integer") {
            _ = try await ResourceMutations.validateOnServer(invalid, request: edit, preview: first, validate: {})
        }
        let edited = yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: 3")
        let review = try await ResourceMutations.review(edited, preview: first)
        let operations = try JSONSerialization.jsonObject(with: review.patch) as! [[String: Any]]
        check(review.fields == ["spec"] && review.editedJSON != nil
              && operations.compactMap { $0["path"] as? String } == ["/metadata/uid", "/metadata/resourceVersion", "/spec/replicas"],
              "ordinary YAML uses a narrow patch guarded by UID and version tests")
        try await expectError("所选目标不一致") {
            _ = try await ResourceMutations.execute(edit, preview: first, review: review, validate: {})
        }
        let inserting = yaml.replacingOccurrences(of: "containers:\n",
            with: "containers:\n      - name: injected\n        image: fixture/server:3\n")
        let image = try await ResourceMutations.review(inserting, preview: first)
        let annotation = try await ResourceMutations.review(yaml.replacingOccurrences(of: "app.example/note: fixture", with: "app.example/replacement: changed"),
                                                            preview: first)
        let defaulted = try await ResourceMutations.validateOnServer(image, request: edit, preview: first, validate: {})
        check(defaulted.serverPreflightPassed, "a new defaulted container field is compatible with the requested image")
        for (field, proposal) in [("image", image), ("replicas", review), ("deletion", annotation)] {
            try JSONSerialization.data(withJSONObject: ["deployment_reply": "conflict", "dry_run_discard": field]).write(to: state)
            try await expectError("字段与草稿不一致") {
                _ = try await ResourceMutations.validateOnServer(proposal, request: edit, preview: first, validate: {})
            }
        }
        try Data(#"{"deployment_reply":"conflict"}"#.utf8).write(to: state)
        let checked = try await ResourceMutations.validateOnServer(review, request: edit, preview: first, validate: {})
        let afterDryRun = try await ResourceMutations.prepare(edit)
        check(checked.serverPreflightPassed && checked.patch == review.patch && afterDryRun.identity == first.identity,
              "ordinary Deployment uses the reviewed patch for dry run without modifying the object")
        do {
            _ = try await ResourceMutations.execute(edit, preview: first, review: checked, validate: {})
            check(false, "a generic 422 with a changed version must not submit a stale manifest")
        } catch ResourceMutationFailure.conflict {}
        let current = try await ResourceMutations.prepare(edit)
        check(current.identity.version == "12" && current.yaml!.contains("fixture/server:2"), "conflict carries a real remote image change")
        guard let merged = try await DesktopYAMLDraftRecovery.reconcile(previous: first, local: edited, updated: current,
                                                                         reviewedJSON: review.editedJSON) else {
            fatalError("Expected a three-way merge for concurrent replica and image changes")
        }
        check(merged.engine.conflicts.isEmpty, "independent replica and image changes merge automatically")
        let revised = try await ResourceMutations.review(merged.proposed, preview: current)
        let second = try await ResourceMutations.validateOnServer(revised, request: edit, preview: current, validate: {})
        try await expectError("只读模式") {
            _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: { throw ConfigurationFailure.readOnly })
        }
        _ = try await ResourceMutations.execute(edit, preview: current, review: second, validate: {})
        let verified = try await ResourceMutations.prepare(edit)
        check(verified.yaml!.contains("replicas: 3") && verified.yaml!.contains("fixture/server:2"),
              "a fresh review changes replicas and retains the concurrent image update")

        for mode in ["denied", "timeout", "server_timeout", "no_response", "version_only", "disconnect"] {
            var options = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
            options["deployment_reply"] = mode
            try JSONSerialization.data(withJSONObject: options).write(to: state)
            let before = try await ResourceMutations.prepare(edit)
            let text = before.yaml!.replacingOccurrences(of: "replicas: 3", with: "replicas: 4")
            let local = try await ResourceMutations.review(text, preview: before)
            let ready = try await ResourceMutations.validateOnServer(local, request: edit, preview: before, validate: {})
            do {
                _ = try await ResourceMutations.execute(edit, preview: before, review: ready, validate: {})
                check(mode == "disconnect", "only a matching read-back confirms an interrupted manifest write")
            } catch ResourceMutationFailure.manifestUnverified {
                check(["timeout", "server_timeout", "no_response", "version_only"].contains(mode)
                      && ResourceMutationFailure.manifestUnverified.maintenanceOutcome == .attention,
                      "a timeout or an unrelated resourceVersion change stays unverified")
            } catch let error as DesktopReadError {
                check(mode == "denied" && error.localizedDescription.contains("admission webhook denied"),
                      "explicit admission rejection takes precedence over quoted transport failures")
            }
        }

        let denied = request(.editYAML, .deployments, "Deployment", "prod-fixture")
        try await expectError("权限不足") { _ = try await ResourceMutations.prepare(denied) }

        let api = DesktopAPIResource(name: "widgets", kind: "Widget", group: "example.test", version: "v1", namespaced: true)
        let custom = request(.editYAML, .discovered(api), "Widget")
        let crd = try await ResourceMutations.prepare(custom)
        let crdEdit = try await ResourceMutations.review(crd.yaml!.replacingOccurrences(of: "safe: true", with: "safe: false"), preview: crd)
        let crdOperations = try JSONSerialization.jsonObject(with: crdEdit.patch) as! [[String: Any]]
        check(crdOperations.last?["path"] as? String == "/spec/payload", "array edits remain atomic under the version test")
        let crdReady = try await ResourceMutations.validateOnServer(crdEdit, request: custom, preview: crd, validate: {})
        _ = try await ResourceMutations.execute(custom, preview: crd, review: crdReady, validate: {})

        let ingress = request(.editIngress, .ingresses, "Ingress")
        let loadedIngress = try await ResourceMutations.prepare(ingress)
        var draft = try IngressDraft(original: loadedIngress.original!)
        let initial = draft.configuration
        check(IngressConfiguration.grouped(initial.rules).map(\.id) == ["shop.example.com", ""] &&
              initial.rules.last?.path == "" && initial.bindings(for: "").isEmpty &&
              initial.bindings(for: "shop.example.com").map(\.secretName) == ["shop-tls"],
              "Ingress groups Host routes and keeps controller TLS distinct from explicit bindings")
        let wildcard = IngressConfiguration(spec: ["tls": [["hosts": ["*.example.com"], "secretName": "wildcard-tls"]]])
        check(wildcard.bindings(for: "shop.example.com").count == 1 &&
              wildcard.bindings(for: "admin.shop.example.com").isEmpty, "Ingress wildcard TLS covers a single host label")
        let apiRoute = initial.rules[0]
        try await expectError("路径必须以") {
            try draft.setRule(apiRoute, host: apiRoute.host, path: "bad", type: .prefix, backend: apiRoute.backend!)
        }
        let namedPort = try IngressConfiguration.Backend.service(name: "shop-api", port: "web")
        try draft.setRule(apiRoute, host: "api.example.com", path: "/v2", type: .exact, backend: namedPort)
        let newService = try IngressConfiguration.Backend.service(name: "shop-web", port: "80")
        try draft.setRule(nil, host: "shop.example.com", path: "/", type: .prefix, backend: newService)
        try draft.setTLS(initial.tls[0], hosts: ["api.example.com"], secret: "rotated-tls")
        try draft.setController(className: "internal", defaultBackend: newService)
        let reviewedIngress = try await ResourceMutations.review(draft, preview: loadedIngress)
        let routeChanges = reviewedIngress.ingressChanges.first { $0.id == "rules" }
        check(reviewedIngress.fields == ["spec.ingressClassName", "spec.rules", "spec.tls", "spec.defaultBackend"] &&
              reviewedIngress.before.contains("/api") && reviewedIngress.after.contains("/v2") &&
              reviewedIngress.after.contains("rotated-tls") && !reviewedIngress.after.contains("fixtureUnrelated") &&
              routeChanges?.removed.count == 1 && routeChanges?.removed.first?.contains("/api") == true &&
              routeChanges?.added.count == 2 && routeChanges?.added.contains(where: { $0.contains("shop-api:web") }) == true,
              "Ingress previews the changed spec fields before submission")
        let beforeApply = try await ResourceMutations.prepare(ingress)
        check(beforeApply.original == loadedIngress.original, "Ingress staging and review do not write to the cluster")
        try await expectError("资源身份") {
            _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: nil, validate: {})
        }
        _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: reviewedIngress, validate: {})
        let afterApply = try await ResourceMutations.prepare(ingress)
        let saved = try IngressDraft(original: afterApply.original!).configuration
        check(saved.defaultBackend == newService && saved.rules.count == 4 &&
              saved.rules.contains { $0.path == "/v2" && $0.host == "api.example.com" && $0.backend == namedPort } &&
              saved.rules.contains { $0.path == "/assets" && $0.backend == initial.rules[1].backend } &&
              saved.tls.last == initial.tls.last && afterApply.yaml?.contains("fixtureUnrelated") == true,
              "Ingress save preserves untouched resource backends, TLS bindings and other spec fields")
        try await expectError("确认后已变更") {
            _ = try await ResourceMutations.execute(ingress, preview: loadedIngress, review: reviewedIngress, validate: {})
        }
        print("PASS Ingress Host grouping, staged rule and TLS edits, default backend, diff preview and stale-write protection")

        let delete = request(.delete, .pods, "Pod")
        let deletion = try await ResourceMutations.prepare(delete)
        check(deletion.podController == "ReplicaSet/worker-75f", "Pod deletion shows the controller from the identity-checked preview")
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
        let writes = calls.filter { ["patch", "delete", "create"].contains($0["command"] as? String ?? "")
            && !($0["args"] as! [String]).contains("--dry-run=server") }
        check(writes.count == 13 && writes.allSatisfy { $0["context"] as? String == "dev-fixture" && $0["namespace"] as? String == "qa" },
              "no duplicate writes on disconnect, rejected dry runs, read-only targets or stale CronJobs")
        try await verifyBatchJobReplies(trigger.target, in: root)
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

    static func wait(file: StaticString = #fileID, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw DesktopReadError("Fixture timed out at \(file):\(line)")
    }
}

private final class ReleaseFixture: URLProtocol, @unchecked Sendable {
    static let response = Mutex((status: 404, body: Data()))
    static let stableReleasePage = Mutex<URL?>(nil)
    static let authorization = Mutex<String?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let releasesURL = "https://api.github.com/repos/leoostudio/LEODeck/releases"
        if request.url == StudioReleaseCheck.releasesPage.appendingPathComponent("latest"),
           request.httpMethod == "HEAD", request.value(forHTTPHeaderField: "Authorization") == nil,
           let page = Self.stableReleasePage.withLock({ $0 }) {
            sendResponse(url: page, status: 200, body: Data())
            return
        }
        guard let url = request.url, [releasesURL + "/latest", releasesURL + "?per_page=30"].contains(url.absoluteString),
              request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json",
              request.value(forHTTPHeaderField: "Authorization") == Self.authorization.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body) = Self.response.withLock { $0 }
        sendResponse(url: url, status: status, body: body)
    }

    private func sendResponse(url: URL, status: Int, body: Data) {
        let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class GitHubOAuthFixture: URLProtocol, @unchecked Sendable {
    static let tokenReplies = Mutex<[(Int, String)]>([])
    static let timeoutNextTokenRequest = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return fail() }
        if url.absoluteString == "https://api.github.com/user" {
            guard request.httpMethod == "GET",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer test-oauth-token" else { return fail() }
            return sendResponse(url: url, status: 200, body: #"{"login":"fixture-login"}"#)
        }
        guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "Accept") == "application/json",
              request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
              let body = requestBody(), let form = URLComponents(string: "?" + String(decoding: body, as: UTF8.self)),
              let items = form.queryItems, items.contains(URLQueryItem(name: "client_id", value: "Iv1.fixture")) else {
            return fail()
        }
        switch url.absoluteString {
        case "https://github.com/login/device/code":
            guard items.count == 2, items.contains(URLQueryItem(name: "scope", value: "")) else { return fail() }
            sendResponse(url: url, status: 200, body: """
                {"device_code":"test-device-code","user_code":"TEST-CODE","expires_in":30,"interval":1}
                """)
        case "https://github.com/login/oauth/access_token":
            let authorizing = items.contains(URLQueryItem(name: "device_code", value: "test-device-code"))
                && items.contains(URLQueryItem(name: "grant_type", value: "urn:ietf:params:oauth:grant-type:device_code"))
            let refreshing = items.contains(URLQueryItem(name: "refresh_token", value: "test-refresh"))
                && items.contains(URLQueryItem(name: "grant_type", value: "refresh_token"))
            guard items.count == 3, authorizing || refreshing else { return fail() }
            let timesOut = Self.timeoutNextTokenRequest.withLock { isPending in
                let shouldTimeout = isPending
                isPending = false
                return shouldTimeout
            }
            if timesOut {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            guard let (status, body) = Self.tokenReplies.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else {
                return fail()
            }
            sendResponse(url: url, status: status, body: body)
        default:
            fail()
        }
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func sendResponse(url: URL, status: Int, body: String) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail() {
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}
}
