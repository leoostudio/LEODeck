import Darwin
import Foundation

@main
@MainActor
struct MaintenanceSmoke {
    static let fixturePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"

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
        if let path = ProcessInfo.processInfo.environment["LEODECK_TEST_REAL_CODEX"], !path.isEmpty {
            do {
                try await AIAssistantRegression.verifyRealCodex(in: root, path: path)
            } catch {
                print("FAIL real Codex: \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
            return
        }
        if let path = ProcessInfo.processInfo.environment["LEODECK_INSPECT_CODEX"], !path.isEmpty {
            do { try await CodexEnvironmentRegression.inspect(path, in: root) }
            catch {
                print("FAIL signed Codex inspection: \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }
        if let path = ProcessInfo.processInfo.environment["LEODECK_INSPECT_CLAUDE"], !path.isEmpty {
            do {
                try await ClaudeCLIRegression.inspectInstallation(in: root, path: path)
            } catch {
                print("FAIL Claude Code inspection: \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }
        try ContextWorkloadRegression.run()
        try ContextLocalRegression.run()
        try await ContextToolRegression.run()
        try await CommandRunnerRegression.run(in: root)
        try await CommandHistoryRegression.run(in: root)
        try HealthMonitorRegression.run(in: root)
        try await HealthFeedRegression.run(in: root)
        verifyBatchSelectionRegression()
        try await BatchLogArchiveRegression.run(in: root)
        verifyLatestCronJob()
        try await verifyQuickStart(in: root)
        try verifyPreferences(in: root)
        try verifyDefaultNamespace()
        verifyMenuBarColors()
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
        try verifyProjectPreferences()
        try await ProjectFilesTests.run(in: root)
        try await ProjectEditorTests.run()
        try await ProjectAnalysisTests.run(in: root)
        try await verifyProjectForms()
        try await ProjectRenderTests.run(in: root)
        try await verifyUpdateChecks()
        try await verifyGitHubAuthorization()
        try await AIAssistantRegression.verifyTransport()
        try await AIProviderAPIRegression.run()
        try await OfflineCLIRegression.run(in: root)
        try await ClaudeCLIRegression.run(in: root)
        try await AIEvidencePrivacyRegression.run()
        try await AIPodDiagnosisRegression.run()
        try CrashLoopEvidenceRegression.run()
        try CrashLoopTimelineRegression.run()
        try CrashLoopCrossCheckRegression.run()
        try await CrashLoopRegression.run()
        try await AIConversationArchiveRegression.run()
        try AIConversationTimelineRegression.run()
        try AIVerificationRegression.run()
        try AIFollowUpRegression.run()
        try AIAutoInspectionRegression.run()
        try await AIChatRegression.run()
        try await AIDecisionRegression.run()
        try await AIToolRegression.run()
        try await AIRuntimeRegression.run()
        try await AIDiagnosisFlowRegression.run()
        try await AIAssistantRegression.verifyLocalCLI(in: root)
        try await AIAssistantRegression.verifyAgentCLI(in: root)
        verifyLogLevels()
        verifyLogTimestampModes()
        verifySessionIssueOrdinals()
        verifyPodDescribe()
        verifyDescribeLabel()
        verifyResourceSearch()
        try verifyFinderAndSystemRoles()
        try verifyResourceTemplates()
        try await ResourceApplyRegression.run(in: root)
        try await OperationPolicyRegression.run(in: root)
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
        check(sessionsWorkspace.panes.sessionsVisible && sessionsWorkspace.activeContainerSession == failingConsole.id
              && sessionsWorkspace.sessionIssueDetail == terminalIssue, "the collapsed terminal badge selects the failed session")
        sessionsWorkspace.removeContainerSession(failingConsole)
        try await wait { !issues.contains { $0.target == terminalIssue } }
        sessionsWorkspace.hideSessions()
        check(!sessionsWorkspace.showSessionIssue(terminalIssue) && !sessionsWorkspace.panes.sessionsVisible,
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
        check(sessionsWorkspace.panes.sessionsVisible && sessionsWorkspace.sessionTab == .forwards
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

    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() { fatalError(label) }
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
