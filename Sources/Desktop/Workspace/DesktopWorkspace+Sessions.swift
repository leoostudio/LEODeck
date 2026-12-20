import Combine
import SwiftUI

extension DesktopWorkspace {
    func showSessions(_ tab: DesktopSessionTab) {
        closeCommandHistory()
        sessionTab = tab
        panes.sessionsVisible = true
    }

    var sessionIssues: [DesktopSessionIssue] {
        var issues: [DesktopSessionIssue] = []
        for log in logs.reversed() {
            for kind in DesktopLogSession.Issue.allCases {
                if let issue = log.issue(kind) {
                    let container = log.containerTitle
                    let instance = log.isGroup ? studioText("组日志") : log.previous ? studioText("上次") : studioText("当前")
                    let scope = [log.connection.context.name, log.target.namespace, container, instance].joined(separator: " / ")
                    issues.append(.init(target: .log(log.id, kind), title: log.groupTitle, scope: scope,
                                        reason: issue.status.title, severity: issue.status.severity))
                }
            }
        }
        for terminal in containerSessions.reversed() {
            let status = terminal.presentationStatus
            if let severity = status.issueSeverity {
                let target = terminal.request.target
                let scope = [target.connection.context.name, target.resource.namespace, terminal.request.action.title].joined(separator: " / ")
                issues.append(.init(target: .container(terminal.id), title: target.resource.name + " / " + terminal.container,
                                    scope: scope, reason: status.title, severity: severity, date: terminal.startedAt))
            }
        }
        if let terminal = localTerminal {
            let status = terminal.presentationStatus
            if let severity = status.issueSeverity {
                issues.append(.init(target: .localTerminal, title: studioText("本地终端"), reason: status.title, severity: severity))
            }
            if let warning = terminal.scopeWarning {
                issues.append(.init(target: .localScope, title: studioText("本地终端"), reason: warning.title, severity: .attention))
            }
        }
        for forward in maintenance.failedForwards {
            let target = forward.target
            let local = forward.address ?? forward.ports.local.map { "127.0.0.1:\($0)" } ?? studioText("自动端口")
            let scope = [target.connection.context.name, target.resource.namespace, local + " → " + forward.ports.remote].joined(separator: " / ")
            issues.append(.init(target: .forward(forward.id), title: target.argument, scope: scope,
                                reason: forward.statusText, severity: .failure, date: forward.startedAt))
        }
        for record in maintenance.records where record.failed || record.outcome == .attention {
            issues.append(.init(target: .activity(record.id), title: record.action, scope: record.target,
                                reason: record.detail, severity: record.failed ? .failure : .attention, date: record.date))
        }
        // Swift's stable sort preserves the newest-first order within each category and severity.
        return issues.sorted { $0.severity.rawValue > $1.severity.rawValue }
    }

    @discardableResult
    func showSessionIssue(_ target: DesktopSessionIssueTarget) -> Bool {
        guard !closed, sessionIssues.contains(where: { $0.target == target }) else { return false }
        switch target {
        case .log(let id, _): activeLog = id
        case .container(let id): activeContainerSession = id
        case .forward(let id): forwardDetailID = id
        case .activity(let id): activityDetailRequest = .init(recordID: id)
        default: break
        }
        sessionIssueDetail = target
        showSessions(target.tab)
        return true
    }

    func showLatestActivityFailure() {
        guard let latest = maintenance.records.filter(\.failed).max(by: { $0.date < $1.date }) else { return }
        showSessionIssue(.activity(latest.id))
    }

    func dismissSessionIssue() {
        sessionIssueDetail = nil
        activityDetailRequest = nil
    }

    func aiScope(for pod: DesktopResourceReference, connection: DesktopConnection) -> AIPodScope? {
        guard shows(.aiAssistant), !closed, connection == self.connection, inventoryAccess.authenticationIssue == nil,
              pod.kind.aiResourceTitle != nil, showsResource(pod.kind), pod.uid?.isEmpty == false,
              KubernetesResourceKind.validName(pod.name) else { return nil }
        if pod.kind.clusterScoped {
            guard pod.namespace.isEmpty, pod.kind != .namespaces || namespace.contains(pod.name) else { return nil }
        } else {
            guard Self.validNamespace(pod.namespace), namespace.contains(pod.namespace) else { return nil }
        }
        return .init(connection: connection, workspaceNamespace: namespace, pod: pod)
    }

    func canDiagnose(_ row: DesktopResourceRow) -> Bool {
        guard let connection else { return false }
        let target = row.eventDetail?.target ?? row.reference
        return aiScope(for: target, connection: connection) != nil
    }

    func diagnose(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        let target = row.eventDetail?.target ?? row.reference
        guard let scope = aiScope(for: target, connection: connection) else { return }
        let result = aiAssistant.open(scope)
        if result == .capacity { showAssistant(); return }
        guard result.opened, aiAssistant.scope == scope else { return }
        showAssistant()
        aiAssistant.page = .conversation
    }

    private var inspectedAIPodScope: AIPodScope? {
        guard let pod = inspectedResource, let connection else { return nil }
        return aiScope(for: pod, connection: connection)
    }

    var canAnalyzeInspectedPod: Bool {
        guard isAssistantOpen, let scope = inspectedAIPodScope else { return false }
        return scope != aiAssistant.scope || aiAssistant.expired || aiAssistant.log != nil
    }

    func analyzeInspectedPod() {
        guard canAnalyzeInspectedPod, let scope = inspectedAIPodScope else { return }
        if aiAssistant.open(scope).opened { aiAssistant.page = .conversation }
    }

    func canAttachLogToAssistant(_ session: DesktopLogSession) -> Bool {
        canAttachLogToAssistant(session, scope: aiAssistant.scope, expired: aiAssistant.expired)
    }

    func canAttachLogToAssistant(_ session: DesktopLogSession, scope assistantScope: AIPodScope?, expired: Bool) -> Bool {
        guard !session.isGroup, isAssistantOpen, let scope = aiScope(for: session.target, connection: session.connection) else { return false }
        return !expired && (assistantScope == nil || assistantScope == scope)
    }

    func attachLogToAssistant(_ session: DesktopLogSession, text: String, selectedLines: [Int]?) {
        guard canAttachLogToAssistant(session), logs.contains(where: { $0 === session }), session.isInScope,
              let log = session.aiEvidence(text: text, selectedLines: selectedLines) else { return }
        attachLogToAssistant(session, log: log)
    }

    func canStartLogDiagnosis(_ session: DesktopLogSession) -> Bool {
        session.isInScope && session.target.kind == .pods && aiScope(for: session.target, connection: session.connection) != nil
    }

    func attachLogToAssistant(_ session: DesktopLogSession, log: AILogEvidence) {
        guard canStartLogDiagnosis(session), logs.contains(where: { $0 === session }),
              log.sessionID == session.id, log.container == session.container, log.previous == session.previous,
              let scope = aiScope(for: session.target, connection: session.connection) else { return }
        let result = aiAssistant.open(scope, log: log)
        if result == .capacity { showAssistant(); return }
        guard result.opened, aiAssistant.scope == scope else { return }
        aiAssistant.page = .conversation
        showAssistant()
    }

    func showAssistant() {
        guard shows(.aiAssistant), !closed else { return }
        closeCommandHistory()
        if !panes.showingAssistant {
            panes.sessionPaneExpanded = false
            if !logs.isEmpty { sessionTab = .logs }
            panes.showingAssistant = true
        }
        selectAssistantTab()
        if aiAssistant.scope == nil { analyzeInspectedPod() }
    }

    func selectAssistantTab() {
        guard isAssistantOpen, !panes.assistantTabSelected else { return }
        panes.assistantTabSelected = true
    }

    func hideAssistant() {
        if panes.showingAssistant && !panes.sessionsVisible { panes.sessionPaneExpanded = false }
        if panes.assistantFocused { panes.assistantFocused = false }
        if panes.showingAssistant { panes.showingAssistant = false }
        if panes.assistantTabSelected { panes.assistantTabSelected = false }
    }

    func canRevealAIScope(_ scope: AIPodScope) -> Bool {
        !aiAssistant.expired && aiAssistant.scope == scope && aiScope(for: scope.pod, connection: scope.connection) == scope
    }

    func revealAIPod(_ scope: AIPodScope, tab: DesktopInspectorTab) async -> Bool {
        guard canRevealAIScope(scope), tab == .overview || tab == .events else { return false }
        let requestGeneration = connectionGeneration
        guard let row = try? await DesktopResourceReader.row(scope.pod, in: scope.connection),
              !Task.isCancelled, requestGeneration == connectionGeneration, canRevealAIScope(scope) else { return false }
        if inspectedResource != scope.pod {
            guard inspectFoundResource(row, in: scope.connection, workspaceNamespace: scope.workspaceNamespace) else { return false }
        }
        inspectorTab = tab
        showingCrashLoop = false
        showResourceInspector()
        return true
    }

    @discardableResult
    func revealAILog(_ log: AILogEvidence, scope: AIPodScope) -> Bool {
        guard canRevealAIScope(scope), let session = logs.first(where: {
            $0.id == log.sessionID && $0.connection == scope.connection && $0.target == scope.pod
                && $0.isInScope && $0.container == log.container && $0.previous == log.previous
        }), let anchor = log.anchor, session.reveal(anchor) else { return false }
        panes.sessionPaneExpanded = false
        activeLog = session.id
        showSessions(.logs)
        return true
    }

    func toggleSessions() {
        if isConsoleVisible {
            hideSessions()
        } else {
            closeCommandHistory()
            panes.sessionsVisible = true
        }
    }

    func hideSessions() {
        hideAssistant()
        panes.sessionsVisible = false
        panes.sessionPaneExpanded = false
        forwardDetailID = nil
        dismissSessionIssue()
    }

    func sessionLaunchIssue(for target: MaintenanceTarget? = nil, requiresWritableContext: Bool = true) -> String? {
        if requiresWritableContext, readOnly { return ConfigurationFailure.readOnly.localizedDescription }
        guard !closed, let connection else { return studioText("请先选择 Kubernetes Context。") }
        guard let target else { return nil }
        if target.connection != connection || !namespace.contains(target.resource.namespace) {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    func selectedSessionTarget(for launch: DesktopSessionLaunch) -> DesktopResourceRow? {
        guard hasResourceBrowser, foundInspection == nil, relationInspection == nil, !isShowingBatchArchive,
              hasVisibleInventory, let row = selectedRow, launch.supports(row) else { return nil }
        return row
    }

    @discardableResult
    func presentSession(_ launch: DesktopSessionLaunch, for row: DesktopResourceRow,
                        connection: DesktopConnection, namespace: DesktopNamespace) -> Bool {
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard namespace == self.namespace, sessionLaunchIssue(for: target, requiresWritableContext: launch.requiresWritableContext) == nil,
              launch.supports(row) else { return false }
        switch launch {
        case .logs(let container, let previous):
            guard inventoryAccess.authenticationIssue == nil, let pod = row.pod,
                  container == nil || container == "" || pod.containers.contains(where: { $0.name == container }) else { return false }
            startLog(connection: connection, row: row, pod: pod, container: container, previous: previous, range: nil)
        case .forward:
            dialogs.maintenanceRequest = .init(action: .forward, target: target, workspaceNamespace: namespace)
        case .container(let operation):
            setContainerRequest(operation, target: target, pod: row.pod)
        }
        return true
    }

    func presentContainer(_ action: DesktopContainerOperation, for row: DesktopResourceRow, container: String? = nil) {
        guard let connection, hasVisibleInventory, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        let target = MaintenanceTarget(connection: connection, resource: row.reference)
        guard sessionLaunchIssue(for: target) == nil else { return }
        setContainerRequest(action, target: target, pod: row.pod, container: container)
    }

    func hasCurrentPodIdentity(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        guard !closed, self.connection == connection, inventoryAccess.authenticationIssue == nil,
              row.reference.kind == .pods, row.pod != nil, row.reference.uid?.isEmpty == false else { return false }
        let target = row.reference
        if hasListedPodIdentity(row, in: connection) { return true }
        return (foundInspection?.connection == connection && foundInspection?.row?.reference == target)
            || (relationInspection?.connection == connection && relationInspection?.row?.reference == target)
            || (xrayRequest?.connection == connection && xrayRow?.reference == target)
            || (isCatalogInspectorVisible && relationInspection == nil && catalogInspection?.specializedRow?.reference == target)
    }

    func hasListedPodIdentity(_ row: DesktopResourceRow, in connection: DesktopConnection) -> Bool {
        self.connection == connection && hasVisibleInventory && row.reference.uid?.isEmpty == false
            && rows.contains { $0.reference == row.reference }
    }

    func podOperationIssue(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if let issue = sessionLaunchIssue(for: .init(connection: connection, resource: row.reference)) { return issue }
        if !hasCurrentPodIdentity(row, in: connection) { return ResourceMutationFailure.targetChanged.localizedDescription }
        return nil
    }

    func podTerminalLaunchIssue(for row: DesktopResourceRow, in connection: DesktopConnection) -> String? {
        if let issue = podOperationIssue(for: row, in: connection) { return issue }
        if row.pod?.containers.contains(where: \.isRunning) != true { return studioText("Pod 中没有运行的容器。") }
        return nil
    }

    func copyPodManifest(_ row: DesktopResourceRow, in connection: DesktopConnection, copy: @escaping (String) -> Void) {
        guard hasCurrentPodIdentity(row, in: connection) else { return }
        let access = inventoryAccess.identity
        Task {
            do {
                let yaml = try await DesktopResourceReader.podYAML(row.reference, in: connection)
                guard inventoryAccess.identity == access, hasCurrentPodIdentity(row, in: connection) else { return }
                copy(yaml)
            } catch {
                if inventoryAccess.identity == access, hasCurrentPodIdentity(row, in: connection) {
                    dialogs.podActionError = error.localizedDescription
                }
            }
        }
    }

    func presentPodForward(_ row: DesktopResourceRow, in connection: DesktopConnection, port: PodResult.DeclaredPort? = nil) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        if let port, !port.canForward || row.pod?.declaredPorts.contains(port) != true { return }
        dialogs.maintenanceRequest = .init(action: .forward, target: .init(connection: connection, resource: row.reference),
                                   input: .forward(local: "", remote: port.map { String($0.number) } ?? ""), workspaceNamespace: namespace)
    }

    func presentPodDeletion(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        dialogs.resourceMutation = .init(action: .delete, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace)
    }

    func presentPodRebuild(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        dialogs.podRebuild = .init(target: .init(connection: connection, resource: row.reference), workspaceNamespace: namespace)
    }

    func presentPodWorkloadRestart(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard podOperationIssue(for: row, in: connection) == nil else { return }
        dialogs.maintenanceRequest = .init(action: .restart, target: .init(connection: connection, resource: row.reference),
                                   workspaceNamespace: namespace)
    }

    func enterPod(_ row: DesktopResourceRow, in connection: DesktopConnection) {
        guard pendingPodTerminal == nil, podOperationIssue(for: row, in: connection) == nil, let pod = row.pod else { return }
        let running = pod.containers.filter(\.isRunning).map(\.name)
        guard let first = running.first else { return }
        let chosen = pod.defaultContainer.flatMap { running.contains($0) ? $0 : nil } ?? first
        let request = DesktopContainerRequest(action: .shell, target: .init(connection: connection, resource: row.reference),
                                              namespace: namespace, containers: running, initialContainer: chosen,
                                              choosesRunningContainers: true)
        podTerminalIssue = nil
        if pod.containers.count > 1 {
            dialogs.containerRequest = request
            return
        }
        pendingPodTerminal = request
        showSessions(.terminal)
        podTerminalTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if pendingPodTerminal?.id == request.id {
                    pendingPodTerminal = nil
                    podTerminalTask = nil
                }
            }
            do {
                try await startContainerSession(request, container: chosen, activatePane: false) {
                    guard self.pendingPodTerminal?.id == request.id, request.namespace == self.namespace,
                          self.podOperationIssue(for: row, in: connection) == nil else { throw CancellationError() }
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, pendingPodTerminal?.id == request.id else { return }
                podTerminalIssue = (request, error.localizedDescription)
                maintenance.record(request.action.title, target: request.target, detail: error.localizedDescription, failed: true)
            }
        }
    }

    func startContainerSession(_ request: DesktopContainerRequest, container: String, activatePane: Bool = true,
                               validate: () throws -> Void) async throws {
        try validate()
        let row = try await request.readAuthorizedPod()
        try Task.checkCancellation()
        try validate()
        guard let current = row.pod?.containers.first(where: { $0.name == container }), current.isRunning else {
            throw DesktopReadError(studioText("目标容器未运行或已被替换。"))
        }
        let useDefaultPrompt = try await request.action.canUseDefaultPrompt(for: request.target, container: current)
        try Task.checkCancellation()
        try validate()
        let session = DesktopContainerSession(request: request, container: container, maintenance: maintenance)
        try session.start(in: current, useDefaultPrompt: useDefaultPrompt)
        if podTerminalIssue?.request.id == request.id { dismissPodTerminalIssue() }
        addContainerSession(session, activatePane: activatePane)
    }

    func cancelPendingPodTerminal() {
        podTerminalTask?.cancel()
        podTerminalTask = nil
        pendingPodTerminal = nil
        podTerminalIssue = nil
    }

    private func setContainerRequest(_ action: DesktopContainerOperation, target: MaintenanceTarget,
                                     pod: PodResult?, container: String? = nil) {
        guard let pod, let first = pod.containers.first else { return }
        let names = pod.containers.map(\.name)
        let running = pod.containers.filter(\.isRunning)
        let selected = container ?? running.first(where: { $0.name == pod.defaultContainer })?.name
            ?? running.first?.name ?? pod.defaultContainer ?? first.name
        guard names.contains(selected) else { return }
        dialogs.containerRequest = .init(action: action, target: target, namespace: namespace,
                                 containers: names, initialContainer: selected)
    }

    func retryContainerSession(_ session: DesktopContainerSession) {
        let request = session.request
        guard session.failed, sessionLaunchIssue(for: request.target) == nil else { return }
        dialogs.containerRequest = .init(action: request.action, target: request.target, namespace: namespace,
                                 containers: request.containers, initialContainer: session.container,
                                 choosesRunningContainers: request.choosesRunningContainers)
    }

    func retryFailedPodTerminal() {
        guard let request = podTerminalIssue?.request, request.namespace == namespace,
              sessionLaunchIssue(for: request.target) == nil else { return }
        dialogs.containerRequest = request
    }

    func dismissPodTerminalIssue() {
        podTerminalIssue = nil
    }

    func retryForwardSession(_ session: ForwardSession) {
        guard session.state.failed, sessionLaunchIssue(for: session.target) == nil else { return }
        dialogs.maintenanceRequest = .init(action: .forward, target: session.target,
                                   input: .forward(local: session.ports.local.map(String.init) ?? "", remote: session.ports.remote,
                                                   browserScheme: session.ports.browserScheme),
                                   workspaceNamespace: namespace, replacingFailedForward: session.id)
    }

    func addContainerSession(_ session: DesktopContainerSession, activatePane: Bool = true) {
        containerSessions.append(session)
        activeContainerSession = session.id
        if activatePane { showSessions(.terminal) }
    }

    func removeContainerSession(_ session: DesktopContainerSession) {
        session.stop()
        containerSessions.removeAll { $0.id == session.id }
        if activeContainerSession == session.id { activeContainerSession = containerSessions.last?.id }
    }

    func presentTerminal(_ preset: CommandPreset, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory, let kind = row.reference.kind.presetKind,
              row.reference.uid != nil, rows.contains(where: { $0.reference == row.reference }) else { return }
        dialogs.terminalAction = DesktopTerminalAction(preset: preset, connection: connection,
                                               namespace: row.namespace, resource: .init(kind: kind, name: row.reference.name),
                                               containers: row.pod?.containers.map(\.name) ?? [], reference: row.reference)
    }

    func openLocalTerminal() {
        guard !closed else { return }
        showSessions(.localTerminal)
        startLocalTerminal()
    }

    func startLocalTerminal() {
        guard !closed else { return }
        if localTerminal == nil { localTerminal = DesktopLocalTerminalSession() }
        localTerminal?.start(connection: connection, namespace: namespace, readOnly: readOnly)
    }

    func restartLocalTerminal() {
        guard !closed else { return }
        localTerminal?.restart { [weak self] in self?.startLocalTerminal() }
    }

    func synchronizeLocalTerminal() {
        localTerminal?.synchronize(connection: connection, namespace: namespace, readOnly: readOnly)
    }

    func canOpenLog(_ row: DesktopResourceRow) -> Bool {
        guard let connection, row.pod?.containers.isEmpty == false,
              namespace.contains(row.namespace) else { return false }
        return hasCurrentPodIdentity(row, in: connection)
    }

    func openPodRowLog(_ row: DesktopResourceRow) {
        guard let current = rows.first(where: { $0.reference == row.reference }), canOpenLog(current) else { return }
        openLog(current, container: current.pod?.defaultContainer ?? current.pod?.containers.first?.name)
    }

    func openWorkloadPodLog(_ target: DesktopResourceReference, from source: DesktopResourceReference,
                            in connection: DesktopConnection) async throws {
        let scope = DesktopInventoryAccess.Scope.list(.pods, namespace: .named(target.namespace))
        let stamp = inventoryAccess.stamp(for: scope)
        let revision = self.revision
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && self.revision == revision
                && inspectedResource == source && namespace.contains(target.namespace) && stamp.isVisible(in: inventoryAccess)
        }
        guard isCurrent(), source.kind.hasReplicaWorkbench, target.kind == .pods, target.namespace == source.namespace,
              target.uid?.isEmpty == false else { throw CancellationError() }
        let row = try await DesktopResourceReader.row(target, in: connection)
        guard isCurrent() else { throw CancellationError() }
        guard let pod = row.pod, let container = pod.defaultContainer ?? pod.containers.first?.name else {
            throw DesktopReadError(studioText("没有可选容器"))
        }
        startLog(connection: connection, row: row, pod: pod, container: container, previous: false, range: nil)
    }

    func openLog(_ row: DesktopResourceRow, container: String? = nil, previous: Bool = false, range: PodLogRange? = nil) {
        guard let connection, let pod = row.pod, canOpenLog(row) else { return }
        startLog(connection: connection, row: row, pod: pod, container: container, previous: previous, range: range)
    }

    func startLog(connection: DesktopConnection, row: DesktopResourceRow, pod: PodResult,
                          container: String?, previous: Bool, range: PodLogRange?) {
        let session: DesktopLogSession
        if let existing = logs.first(where: { !$0.isGroup && $0.connection == connection && $0.target == row.reference }) {
            session = existing
            session.change(container: container ?? session.container, previous: previous, range: range)
            if !session.running { session.start(keepingOutput: true) }
        } else {
            session = DesktopLogSession(connection: connection, target: row.reference,
                                        containers: pod.containers.map(\.name), container: container, previous: previous,
                                        range: range ?? .tail, isJobLog: row.controllerOwner?.kind == .jobs)
            logs.append(session)
            session.start()
        }
        activeLog = session.id
        showSessions(.logs)
    }

    func openMenuLog(_ item: MenuDesktopLogSelection) {
        guard let connection, item.target.kind == .pod, connection == item.scope.connection,
              namespace == .named(item.scope.namespace) else { return }
        navigate(to: .init(kind: .pods, name: item.target.name, namespace: item.scope.namespace, uid: item.uid))
        guard navigationIssue == nil else { return }
        pendingMenuLog = (item, connection)
        openPendingMenuLog()
    }

    func closeLog(_ session: DesktopLogSession) {
        if case .log(let id, _)? = sessionIssueDetail, id == session.id { dismissSessionIssue() }
        aiAssistant.logSourceClosed(session.id)
        session.stop()
        logs.removeAll { $0.id == session.id }
        if activeLog == session.id { activeLog = logs.last?.id }
        if logs.isEmpty && sessionTab == .logs { selectAssistantTab() }
    }

    func updateLogScopes() {
        updateGroupLogAccess()
        for log in logs where !log.isGroup {
            log.setInScope(connection == log.connection && namespace.contains(log.target.namespace))
        }
        for session in containerSessions where connection != session.request.target.connection || namespace != session.request.namespace {
            session.stop(studioText("环境已切换，终端会话已停止"))
        }
    }

    func openPendingMenuLog() {
        guard let pending = pendingMenuLog, connection == pending.connection, let row = selectedRow,
              row.reference.name == pending.item.target.name, row.namespace == pending.item.scope.namespace else { return }
        let item = pending.item
        pendingMenuLog = nil
        guard row.reference.kind == .pods, item.uid == nil || item.uid == row.reference.uid else { return }
        if item.uid != nil, !item.container.isEmpty,
           row.pod?.containers.contains(where: { $0.name == item.container }) != true {
            navigationIssue = studioText("资源已变化，请重新选择")
            return
        }
        let container = item.container.isEmpty ? row.pod?.defaultContainer : item.container
        openLog(row, container: container, previous: item.previous, range: item.range)
    }
}
