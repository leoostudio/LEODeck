import Foundation

struct DesktopGroupLogRequest: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: String
    let owners: [DesktopResourceReference]
}

extension DesktopWorkspace {
    func groupLogAccessAllowed(for owners: [DesktopResourceReference]) -> Bool {
        guard let owner = owners.first, showsResource(.pods), owner.kind.supportsGroupLogs else { return false }
        let scope = DesktopNamespace.named(owner.namespace)
        return inventoryAccess.allows(.list(.pods, namespace: scope))
            && (owner.kind != .deployments || inventoryAccess.allows(.list(.replicasets, namespace: scope)))
            && (owners.count == 1 || inventoryAccess.allows(.list(.deployments, namespace: scope)))
    }

    func updateGroupLogAccess() {
        if let review = dialogs.groupLogs, !groupLogAccessAllowed(for: review.owners) { dialogs.groupLogs = nil }
        for log in logs where log.isGroup {
            log.setInScope(connection == log.connection && namespace.contains(log.target.namespace)
                           && groupLogAccessAllowed(for: log.groupOwners))
        }
    }

    private func logOwners(in name: String, includeRevisions: Bool) -> Set<DesktopResourceReference> {
        guard !closed, !batchMode, hasVisibleInventory, hasResourceBrowser, namespace.contains(name) else { return [] }
        var result = Set<DesktopResourceReference>()
        if kind == .pods && groupPodsByWorkload {
            for section in podListSections {
                for case let .group(group) in section.items where group.owner.namespace == name {
                    result.insert(group.owner)
                    if includeRevisions { result.formUnion(group.revisions.map(\.id)) }
                }
            }
        } else if kind.hasReplicaWorkbench {
            for row in visibleRows where row.namespace == name {
                if includeRevisions || kind == .deployments { result.insert(row.reference) }
                else if let parent = row.deploymentController { result.insert(parent) }
                if includeRevisions && expandedDeployments.contains(row.reference) {
                    result.formUnion(revisions(for: row).active.map(\.reference))
                }
            }
        }
        return result.filter { $0.uid?.isEmpty == false && $0.namespace == name
            && (includeRevisions || $0.kind == .deployments) }
    }

    func openGroupLog(_ owner: DesktopResourceReference) {
        guard let connection, logOwners(in: owner.namespace, includeRevisions: true).contains(owner) else { return }
        openGroupLogs([owner], in: connection)
    }

    func canOpenAllGroupLogs(in name: String) -> Bool {
        logOwners(in: name, includeRevisions: false).count > 1
    }

    func requestAllGroupLogs(in name: String) {
        guard let connection else { return }
        let owners = logOwners(in: name, includeRevisions: false).sorted { $0.name < $1.name }
        guard owners.count > 1 else { return }
        guard groupLogAccessAllowed(for: owners) else {
            navigationIssue = inventoryAccess.authenticationIssue ?? studioText("权限不足")
            return
        }
        dialogs.groupLogs = DesktopGroupLogRequest(connection: connection, namespace: name, owners: owners)
    }

    func confirmGroupLogs(_ request: DesktopGroupLogRequest) {
        guard dialogs.groupLogs?.id == request.id else { return }
        dialogs.groupLogs = nil
        guard connection == request.connection,
              Set(request.owners) == logOwners(in: request.namespace, includeRevisions: false) else {
            navigationIssue = studioText("资源已变化，请重新选择")
            return
        }
        openGroupLogs(request.owners, in: request.connection)
    }

    private func openGroupLogs(_ owners: [DesktopResourceReference], in connection: DesktopConnection) {
        guard let owner = owners.first else { return }
        guard groupLogAccessAllowed(for: owners) else {
            navigationIssue = inventoryAccess.authenticationIssue ?? studioText("权限不足")
            return
        }
        // A group with only one remaining Pod still has its own lifetime and search state.
        if let existing = logs.first(where: { $0.connection == connection && $0.groupOwners == owners }) {
            activeLog = existing.id
            if existing.state == .scopeChanged { existing.start() }
        } else {
            let session = DesktopLogSession(connection: connection, target: owner, containers: [],
                container: nil, previous: false, groupOwners: owners, groupWindowNumber: groupWindowNumber)
            logs.append(session)
            activeLog = session.id
            session.start()
        }
        showSessions(.logs)
    }

    /// Reveal an existing live run without resolving its owners against the current list
    /// or reconnecting the tab. A user may have navigated away or filtered it out.
    func revealGroupLog(_ entry: DesktopGroupLogUsage.Entry) -> Bool {
        guard !closed, !changingContext, groupWindowNumber == entry.windowNumber,
              let session = DesktopGroupLogUsage.shared.session(for: entry),
              logs.contains(where: { $0 === session }), connection == session.connection,
              namespace.contains(session.target.namespace), groupLogAccessAllowed(for: session.groupOwners) else {
            return false
        }
        closeCommandHistory()
        activeLog = session.id
        showSessions(.logs)
        return true
    }

    func openGroupLogPod(_ name: String, in session: DesktopLogSession) {
        guard let connection, let pod = session.groupSnapshot?.pods.first(where: { $0.name == name }),
              pod.uid?.isEmpty == false else { return }
        let buffer = session.outputID
        func current() -> Bool {
            !closed && self.connection == connection && connection == session.connection && session.isInScope
                && session.outputID == buffer
                && activeLog == session.id && logs.contains(where: { $0 === session })
                && session.groupSnapshot?.pods.contains(pod) == true && namespace.contains(pod.namespace)
        }
        guard current() else { return }
        if let existing = logs.first(where: { !$0.isGroup && $0.connection == connection && $0.target == pod }) {
            activeLog = existing.id
            return
        }
        Task {
            do {
                let row = try await DesktopResourceReader.row(pod, in: connection)
                guard current(), sessionTab == .logs, panes.sessionsVisible else { return }
                guard let result = row.pod, let container = result.defaultContainer ?? result.containers.first?.name else {
                    throw DesktopReadError(studioText("没有可选容器"))
                }
                startLog(connection: connection, row: row, pod: result, container: container, previous: false, range: nil)
            } catch {
                if current() { navigationIssue = error.localizedDescription }
            }
        }
    }
}
