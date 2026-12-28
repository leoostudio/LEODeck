import Combine
import Foundation

@MainActor
enum WorkspaceP2Regression {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(in root: URL) async throws {
        try await verifyCreationIsolation(in: root)
        try await verifyGroupLogs(in: root)
        if ProcessInfo.processInfo.environment["LEODECK_BENCHMARK_LISTS"] == "1" {
            try await benchmarkLists(in: root)
        }
        try verifyPulseInventory()
        try await verifyPulseHome(in: root)
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let betaPreferences = DesktopBetaPreferences(defaults: fixture.defaults)
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: betaPreferences)
        defer { workspace.close() }
        try await verifyConnectionChange(workspace, fixture: fixture)
        try verifyScopeAppearance(workspace, fixture: fixture)
        try await verifyInspections(workspace, fixture: fixture)
        try verifyConfigurationVersions(in: require(workspace.connection, "workspace connection"))
        try await verifyConfigurationCreation(in: root)
        try await verifyBatchWorkloads(workspace, fixture: fixture)
        try verifyPodTroubleshooting()
        try await verifyAIAssistant(workspace, fixture: fixture, betaPreferences: betaPreferences)
        try await verifyPodPage(workspace, fixture: fixture)
        try await verifyPVCWorkbench(in: root)
        try await verifyDeploymentWorkbench(workspace, fixture: fixture)
        try await verifySharedInventories(workspace, fixture: fixture)
        try await verifyInspectionReads(in: root)
        try await verifyInspectorCacheObservation(in: root)
        try await verifyResourceListCache(workspace, fixture: fixture)
        try await verifyWatchBurst(in: root)
        try verifyRefreshIntervals(workspace, fixture: fixture)
        try await verifyCacheReviewRegressions(in: root)
        try await verifyAccessEpochReadIsolation(in: root)
        try await verifyRefreshPresentation(in: root)
        try await verifyBatchRefreshSelection(in: root)
        try await verifyPartialBatchReturn(in: root)
        try await verifyConfiguredNamespaces(in: root)
        try await verifyNamespaceGroups(in: root)
        try await verifyMenuBarHandoff(in: root)
        print("PASS workspace connection replacement, versioned configuration, and Finder and relation refresh")
    }

    private static func verifyCreationIsolation(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let beta = DesktopBetaPreferences(defaults: fixture.defaults)
        let model = fixture.model
        let first = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: beta)
        let peer = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: beta)
        defer { first.close(); peer.close() }
        try await fixture.changeConnection(to: "creation", in: first)
        peer.synchronize(with: model)
        let connection = try require(first.connection, "manifest connection")
        let other = try Fixture(in: root)
        defer { other.close() }
        let remote = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: beta)
        defer { remote.close() }
        try await other.changeConnection(to: "remote", in: remote, contextName: "remote")
        let remoteConnection = try require(remote.connection, "second cluster")
        for kind in [DesktopResourceKind.statefulsets, .daemonsets] {
            let name = "sample-" + kind.rawValue
            try fixture.writeFinderWorkload(kind, name: name, uid: "first")
            try other.writeFinderWorkload(kind, name: name, uid: "remote")
            for (window, active, uid) in [(first, connection, "first"), (remote, remoteConnection, "remote")] {
                let part = try await window.finderResources(kind, in: active, namespace: .named("qa"), revision: window.revision)
                let index = DesktopResourceSearchInventory(part.value)
                let hit = try require(index.matches(name: name, labels: []).first, "workload search")
                let stamp = window.inventoryAccess.stamp(for: .list(kind, namespace: .named("qa")))
                let row = try await window.readFinderResource(hit.reference, in: active, source: stamp)
                try check(row.reference.uid == uid && window.inspectFoundResource(row, in: active,
                    workspaceNamespace: window.namespace, source: stamp) && window.foundResource?.reference.uid == uid,
                    "same-name workloads open on their own cluster")
                window.dismissFoundResource()
            }
        }
        beta.setEnabled(false, for: .rbac)
        do {
            _ = try await first.finderResources(.clusterroles, in: connection, namespace: .all, revision: first.revision)
            throw Failure(message: "disabled RBAC was read")
        } catch is CancellationError {}
        first.presentResourceCreation(.blank)
        peer.presentResourceCreation(.template(.deployments))
        let a = try require(first.dialogs.resourceCreation, "first creation draft")
        let b = try require(peer.dialogs.resourceCreation, "second creation draft")
        first.dialogs.editorSession.protect(a.id, active: true)
        peer.dialogs.editorSession.protect(b.id, active: true)
        try check(first.creationIsCurrent(a, workbench: model) && peer.creationIsCurrent(b, workbench: model)
            && !first.creationIsCurrent(b, workbench: model) && !peer.creationIsCurrent(a, workbench: model),
            "draft authorization is window-specific")
        let scope = model.contextScope(for: connection.context)
        try check(model.saveContextSettings(displayName: nil, readOnly: true, for: scope), "enable read-only from peer")
        try check(!first.creationIsCurrent(a, workbench: model), "read-only invalidates submission before workspace sync")
        first.synchronize(with: model)
        peer.dialogs.resourceCreation = nil
        peer.synchronize(with: model)
        peer.presentResourceCreation(.blank)
        try check(peer.dialogs.resourceCreation == nil && first.dialogs.editorSession.protects(a.id),
                  "read-only blocks new drafts without releasing another window's draft")
        try check(model.saveContextSettings(displayName: nil, readOnly: false, for: scope), "restore writable fixture")
        peer.synchronize(with: model)
        peer.search = "does-not-match"
        peer.applyLabels("team=old")
        peer.presentResourceCreation(.blank)
        let review = try require(peer.dialogs.resourceCreation, "navigation review")
        let created = DesktopResourceReference(kind: .deployments, name: "web", namespace: "qa", uid: "created")
        peer.openCreated(created, request: review, workbench: model, created: true)
        try check(peer.search.isEmpty && peer.labelSelector.isEmpty && peer.pendingSelection == created
            && peer.dialogs.configurationCreationMessage?.contains("web") == true, "show created resource hidden by filters")
        try await fixture.changeConnection(to: "other", in: first, contextName: "second")
        try check(!first.creationIsCurrent(a, workbench: model) && first.dialogs.editorSession.protects(a.id)
            && first.connection != connection && a.connection == connection, "connection changes preserve but invalidate old drafts")
        print("PASS manifest window isolation, read-only revocation, Beta gating, scoped drafts and filter-aware navigation")
    }

    private static func verifyMenuBarHandoff(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let beta = DesktopBetaPreferences(defaults: fixture.defaults)
        let desktop = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: beta)
        defer { desktop.close() }
        try await fixture.changeConnection(to: "menu-handoff", in: desktop)
        let connection = try require(desktop.connection, "handoff connection")
        let qa = KubernetesLookupScope(connection: connection, namespace: "qa")
        let ops = KubernetesLookupScope(connection: connection, namespace: "ops")
        let warning = try require(MenuBarResourceRoute(.warnings), "warning route")
        beta.setEnabled(false, for: .cluster)
        try check(!desktop.openMenuBarResources(warning, scope: qa), "respect the cluster Beta feature")
        beta.setEnabled(true, for: .cluster)
        desktop.setNamespace(.named("qa"), source: .fromMenuBar)
        desktop.search = "previous-search"
        desktop.applyLabels("team=previous")
        try check(!desktop.openMenuBarResources(warning, scope: ops) && desktop.namespace == .named("qa"),
                  "do not apply a route captured for a different namespace")
        try check(desktop.openMenuBarResources(warning, scope: qa) && desktop.kind == .events && desktop.warningsOnly
                  && desktop.search.isEmpty && desktop.labelSelector.isEmpty, "warning route scopes the real inventory and clears previous filters")
        let revision = desktop.menuBarRouteRevision
        try check(desktop.openMenuBarResources(.init(kind: .events), scope: qa)
                  && !desktop.warningsOnly && desktop.menuBarRouteRevision != revision, "unfiltered events reset a prior warning handoff")
        let choice = MenuBarMaintenanceChoice(preset: .forward, scope: qa, localPort: 8080)
        let service = DesktopResourceReference(kind: .services, name: "example", namespace: "qa", uid: "service-1")
        let request = try require(choice.request(for: service), "reviewable service")
        if case .forward(let local, let remote, _) = request.input {
            try check(local == "8080" && remote.isEmpty && request.workspaceNamespace == .named("qa"),
                      "carry preferred local port and require review of the endpoint in the captured namespace")
        } else { throw Failure(message: "expected forward review") }
        try check(choice.request(for: .init(kind: .services, name: "example", namespace: "ops", uid: "other")) == nil
                  && choice.request(for: .init(kind: .services, name: "example", namespace: "qa", uid: nil)) == nil,
                  "reject out-of-scope and unidentified resources")
        try check(MenuBarCommandSearch.matches("Docker   容器", in: ["docker ps", "运行中的容器"])
                  && !MenuBarCommandSearch.matches("Docker AWS", in: ["docker ps", "运行中的容器"]), "search across aliases with all tokens required")
        print("PASS menu bar command search, Beta gating, warning handoff and scoped maintenance target validation")

        try fixture.writePulseNodes(["one", "two"].map { ["metadata": ["name": $0, "uid": $0]] })
        let current = DesktopResourceReference(kind: .nodes, name: "one", namespace: "", uid: "one")
        try check(!desktop.openMenuBarResources(.init(kind: .nodes, showEvents: true), scope: qa),
                  "an event route must target an exact resource")
        try check(desktop.openMenuBarResources(.init(kind: .nodes, selecting: current, showEvents: true), scope: qa)
                  && desktop.pendingSelectionTab == .events, "queue the inspector destination until the node inventory loads")
        let nodeRequest = try require(desktop.request, "cluster filter request")
        await desktop.load(nodeRequest, revision: desktop.revision)
        try check(desktop.selection == "one" && desktop.inspectorTab == .events && desktop.pendingSelectionTab == nil,
                  "open the chosen node's events after resolving its UID")
        desktop.inspectorTab = .overview
        try check(Set(desktop.rows.map(\.id)) == ["one", "two"], "load both test nodes")
        let wrongScope = DesktopResourceReference(kind: .pods, name: "api", namespace: "ops", uid: "old")
        try check(!desktop.openMenuBarResources(.init(kind: .pods, selecting: wrongScope), scope: qa),
                  "reject health detail captured for a different namespace")
        let replaced = DesktopResourceReference(kind: .nodes, name: "one", namespace: "", uid: "old")
        try check(desktop.openMenuBarResources(.init(kind: .nodes, selecting: replaced, showEvents: true), scope: qa)
                  && desktop.selection == nil && desktop.navigationIssue != nil && desktop.pendingSelectionTab == nil
                  && desktop.inspectorTab == .overview, "never select a replacement with the same name")
        try check(desktop.openMenuBarResources(.init(kind: .nodes, selecting: current, showEvents: true), scope: qa)
                  && desktop.inspectorTab == .events, "open events immediately when the matching inventory is ready")
        try check(desktop.openMenuBarResources(.init(kind: .nodes, selecting: current), scope: qa)
                  && desktop.selection == "one" && desktop.navigationIssue == nil && desktop.inspectorTab == .overview,
                  "open current node by UID and leave event mode")
        desktop.reconcileClusterSelection(["one"])
        try check(desktop.selection == "one", "preserve a matching Node")
        desktop.reconcileClusterSelection(["two"])
        try check(desktop.selection == nil && desktop.clusterListHasMatches == true,
                  "filtering out a Node must not switch the inspector to a different Node")
        print("PASS cluster filters preserve matching targets and never move actions to another row")
    }

    private static func verifyInspectionReads(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "inspection-reads", in: workspace)
        let request = try require(workspace.request, "inspection fixture")
        let connection = request.connection
        let namespace = DesktopNamespace.named("qa")
        let revision = workspace.revision
        func commands(_ name: String) throws -> Int {
            try String(contentsOf: fixture.directory.appendingPathComponent(name + "-audit"), encoding: .utf8)
                .split(separator: "\n").count
        }
        try fixture.writePods([pod("web", uid: "web-id", version: "1", phase: "Running")])
        await workspace.load(request, revision: revision)
        let row = try require(workspace.rows.first, "inspected Pod")
        let target = row.reference
        let source = workspace.inventoryAccess.stamp(for: .list(.pods, namespace: namespace))
        workspace.openXRay(row)
        let tree = try require(workspace.xrayRequest, "open dependency tree")
        try fixture.delay("pod-detail")
        let branch = Task { try await workspace.readXRayBranch(target, request: tree, revision: revision) }
        try await fixture.waitForGate("pod-detail")
        // Queue release on the main actor, after the second caller has joined and suspended.
        let release = Task { @MainActor in try fixture.release("pod-detail") }
        await workspace.loadXRaySelection(target, request: tree)
        try await release.value
        let first = try await branch.value
        let detailCount = try commands("detail")
        try check(first.reference == target && workspace.xrayRow?.reference == target && workspace.xrayRowRevision == revision
                  && detailCount == 1, "expanding a branch and selecting it must share a single live GET")

        try fixture.writePods([pod("web", uid: "web-id", version: "2", phase: "Pending")])
        workspace.refresh()
        await workspace.loadXRaySelection(target, request: tree)
        try check(workspace.xrayRow?.resourceVersion == "2", "manual refresh verifies the active dependency detail")
        try fixture.writePods([pod("web", uid: "replacement", version: "3", phase: "Running")])
        workspace.refresh()
        await workspace.loadXRaySelection(target, request: tree)
        let refreshedCount = try commands("detail")
        try check(refreshedCount == 3 && workspace.xrayRow == nil && workspace.xrayIssue != nil,
                  "a same-name replacement cannot inherit the inspected UID")
        workspace.closeXRay()
        print("PASS Inspector branch + detail share 1 GET for 2 consumers, fresh refresh and UID replacement rejection")

        let current = workspace.revision
        try fixture.writeAIWarning(for: target)
        try fixture.delay("events")
        let leaving = Task { try await workspace.readInspectionEvents(for: target, in: connection, revision: current) }
        try await fixture.waitForGate("events")
        let finish = Task { @MainActor in
            leaving.cancel()
            try fixture.release("events")
        }
        let events = try await workspace.readInspectionEvents(for: target, in: connection, revision: current)
        try await finish.value
        do {
            _ = try await leaving.value
            throw Failure(message: "cancelled inspector received raw events")
        } catch is CancellationError {}
        let count = try commands("events")
        try check(count == 1 && events.raw.contains("fixture-warning-message"),
                  "losing one inspector must not cancel the shared Events read")
        try fixture.denyEventList()
        do {
            _ = try await workspace.readInspectionEvents(for: target, in: connection, revision: current)
            throw Failure(message: "completed event data was reused across permission revocation")
        } catch let error as DesktopReadError {
            let deniedCount = try commands("events")
            try check(error.accessDenial == .forbidden && deniedCount == 2 && source.isVisible(in: workspace.inventoryAccess),
                      "an immediate subsequent Events request must recheck access independently of Pods")
        }
        try fixture.writeAIWarning(for: target)
        try fixture.delay("events")
        let stale = Task { try await workspace.readInspectionEvents(for: target, in: connection, revision: current) }
        try await fixture.waitForGate("events")
        workspace.rejectInventory(.list(.events, namespace: namespace), denial: .forbidden, issue: "revoked")
        try fixture.release("events")
        do {
            _ = try await stale.value
            throw Failure(message: "old events escaped a permission change")
        } catch is CancellationError {}
        let recovered = try await workspace.readInspectionEvents(for: target, in: connection, revision: current)
        try check(recovered.rows.count == 1 && workspace.inventoryAccess.allows(.list(.events, namespace: namespace)),
                  "a new authorized Events read can restore access")
        print("PASS Inspector 2 Events readers share 1 command, isolated cancellation, immediate 403, late result and recovery")

        let seed = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: current)
        try check(seed.isRecent(within: .seconds(5)), "warm recent list")
        let replacement = try require(seed.value.first, "replacement Pod")
        workspace.openXRay(replacement)
        let reopened = try require(workspace.xrayRequest, "reopened dependency tree")
        try fixture.delay("pod-detail")
        let delayedDetail = Task { await workspace.loadXRaySelection(replacement.reference, request: reopened) }
        try await fixture.waitForGate("pod-detail")
        try fixture.delay("pods-permission")
        try fixture.setPodListError("Error from server (Forbidden): lost Pod permission")
        let recheck = Task { try await workspace.readResourceRows(.pods, in: connection, namespace: namespace) }
        try await fixture.waitForGate("pods-permission")
        let unblock = Task { @MainActor in try fixture.release("pods-permission") }
        do {
            _ = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: current,
                                                     observeInspectorCache: true)
            throw Failure(message: "a warm inspector snapshot masked a live authorization check")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden, "inspector shares live denial")
        }
        try await unblock.value
        do {
            _ = try await recheck.value
            throw Failure(message: "Pod recheck unexpectedly succeeded")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden && !source.isVisible(in: workspace.inventoryAccess)
                      && workspace.cachedResources(.pods, in: connection, namespace: namespace) == nil,
                      "a joined denial must purge warm snapshots")
        }
        print("PASS Inspector joins a live authorization check even with a warm list")
        try fixture.release("pod-detail")
        await delayedDetail.value
        try check(workspace.xrayRow == nil && workspace.xrayIssue == studioText("权限不足"),
                  "a late GET must end loading without showing a pre-denial detail")
        await workspace.loadXRaySelection(replacement.reference, request: reopened)
        try check(workspace.xrayRow?.reference == replacement.reference && workspace.xrayIssue == nil
                  && !workspace.inventoryAccess.allows(.list(.pods, namespace: namespace)),
                  "a fresh authorized GET must not restore denied LIST access")
        print("PASS Inspector rejects late detail, ends loading and retries GET independently of LIST")
    }

    private static func verifyInspectorCacheObservation(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        var now = ContinuousClock.now
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults),
                                         inventoryNow: { now })
        defer { workspace.close() }
        try await fixture.changeConnection(to: "inspector-cache", in: workspace)
        let connection = try require(workspace.connection, "Inspector connection")
        let namespace = DesktopNamespace.named("qa")
        let query = DesktopListRequest(connection: connection, namespace: namespace, kind: .pods, selector: "", owner: nil)
        let scope = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
        let ticket = workspace.inventoryAccess.ticket(for: scope)

        func inspect() async throws -> DesktopInventorySnapshot<[DesktopResourceRow]> {
            try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: workspace.revision,
                                                observeInspectorCache: true)
        }

        try fixture.writePods([pod("original", uid: "original", version: "1", phase: "Running")])
        _ = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: workspace.revision)
        _ = try await inspect()
        try check(workspace.inspectorCacheObservation.successfulKubectlCalls == 0,
                  "other consumers and Inspector cache hits do not contribute latency samples")

        for index in 1...5 {
            workspace.refresh()
            try fixture.delayNextList()
            let read = Task { try await inspect() }
            try await fixture.waitForDelayedList()
            now = now.advanced(by: .seconds(2))
            try fixture.releaseDelayedList()
            _ = try await read.value
            let expectedAge: Duration = index < 5 ? .seconds(5) : .seconds(8)
            try check(workspace.inspectorCacheObservation.candidateAge(for: query, ticket: ticket, at: now) == expectedAge,
                      "the candidate only adapts after five successful reads")
        }
        let expired = workspace.inspectorCacheObservation.candidateAge(for: query, ticket: ticket, at: now + .seconds(600))
        let otherTicket = DesktopInventoryAccess().ticket(for: scope)
        let isolated = workspace.inspectorCacheObservation.candidateAge(for: query, ticket: otherTicket, at: now)
        try check(expired == .seconds(5) && isolated == .seconds(5), "idle and different identities use the default candidate")
        try check(workspace.inspectorCacheObservation.potentiallyAvoidableKubectlCalls == 0,
                  "manual refreshes cannot count as avoidable")

        let cached = try require(workspace.cachedResources(.pods, in: connection, namespace: namespace), "Inspector cache seed")
        try await ContinuousClock().sleep(until: cached.receivedAt + .milliseconds(5100))
        try fixture.writePods([pod("updated", uid: "updated", version: "2", phase: "Running")])
        let before = try fixture.podListCount()
        try fixture.delayNextList()
        let read = Task { try await inspect() }
        try await fixture.waitForDelayedList()
        let joined = Task { try await inspect() }
        await Task.yield()
        now = now.advanced(by: .seconds(2))
        try fixture.releaseDelayedList()
        let first = try await read.value
        let second = try await joined.value
        let after = try fixture.podListCount()
        try check(first.value.map(\.name) == ["updated"] && second.receivedAt == first.receivedAt && after == before + 1,
                  "a candidate hit still reads fresh data and concurrent Inspector readers share one kubectl call")
        try check(workspace.inspectorCacheObservation.successfulKubectlCalls == 6 &&
                  workspace.inspectorCacheObservation.potentiallyAvoidableKubectlCalls == 1,
                  "the merged read records one latency sample and one potentially avoidable call")

        workspace.refresh()
        try fixture.setPodListError("Error from server (Forbidden): fixture Pods denied")
        do {
            _ = try await inspect()
            throw Failure(message: "expected the Inspector read to reject denied data")
        } catch let error as DesktopReadError {
            try check(error.isAccessDenied, "Inspector reads still propagate access denial")
        }
        try check(workspace.inspectorCacheObservation.successfulKubectlCalls == 6 &&
                  workspace.inspectorCacheObservation.potentiallyAvoidableKubectlCalls == 1,
                  "failed reads do not contribute latency samples or potential savings")
        print("PASS Inspector cache shadow policy observed 6 successful kubectl calls and 1 potentially avoidable call")
    }

    private static func verifyPVCWorkbench(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "pvc-qa", in: workspace)
        let now = Date.now
        let created = now.addingTimeInterval(-3600).formatted(.iso8601)
        let gib = 1_073_741_824
        func claim(_ name: String, phase: String = "Bound", provisioned: String? = "100Gi") -> [String: Any] {
            var status: [String: Any] = ["phase": phase]
            if let provisioned { status["capacity"] = ["storage": provisioned] }
            return ["metadata": ["name": name, "namespace": "qa", "uid": "claim-" + name, "creationTimestamp": created],
                    "spec": ["storageClassName": "fixture-ssd", "volumeName": "pv-" + name, "accessModes": ["ReadWriteMany"],
                             "resources": ["requests": ["storage": "100Gi"]]], "status": status]
        }
        func consumer(_ name: String, node: String, claims: [String]) -> [String: Any] {
            var result = pod(name, uid: name + "-uid", version: "1", phase: "Running")
            var metadata = result["metadata"] as? [String: Any] ?? [:]
            metadata["creationTimestamp"] = created
            result["metadata"] = metadata
            result["spec"] = ["nodeName": node,
                              "volumes": claims.map { ["name": $0, "persistentVolumeClaim": ["claimName": $0]] },
                              "containers": [["name": "app", "volumeMounts": claims.map { ["name": $0, "mountPath": "/mnt/" + $0] }]]]
            return result
        }
        func volume(_ name: String, used: Int, free: Int, age: TimeInterval) -> [String: Any] {
            ["pvcRef": ["name": name, "namespace": "qa"], "time": now.addingTimeInterval(-age).formatted(.iso8601),
             "usedBytes": used * gib, "availableBytes": free * gib, "capacityBytes": 100 * gib]
        }
        func report(_ node: String, pod: String, volumes: [[String: Any]], uid: String? = nil) throws {
            try fixture.writePVCResponse(["pods": [["podRef": ["name": pod, "namespace": "qa", "uid": uid ?? pod + "-uid"],
                                                    "volume": volumes]]], named: node)
        }

        try fixture.writePVCResponse(["items": [claim("shared"), claim("stale"), claim("denied"),
                                                  claim("empty"), claim("lost", phase: "Lost", provisioned: nil)]], named: "claims")
        try fixture.writePods([consumer("alpha", node: "node-a", claims: ["shared", "stale", "empty"]),
                               consumer("beta", node: "node-b", claims: ["shared"]),
                               consumer("gamma", node: "node-denied", claims: ["denied"])])
        try report("node-a", pod: "alpha", volumes: [volume("shared", used: 92, free: 7, age: 3),
            volume("empty", used: 0, free: 99, age: 3), volume("stale", used: 93, free: 7, age: 900)])
        try report("node-b", pod: "beta", volumes: [volume("shared", used: 20, free: 80, age: 10)])
        workspace.setKind(.persistentvolumeclaims)
        let request = try require(workspace.request, "PVC request")
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.selection == nil, "opening the PVC list leaves selection empty")
        await workspace.loadPVCInventory(request, revision: workspace.revision)
        try check(workspace.selection == nil, "loading PVC usage leaves selection empty")
        let shared = try require(workspace.rows.first { $0.name == "shared" }, "shared PVC")
        let entry = workspace.pvcEntry(for: shared)
        try check(entry.metric?.used == UInt64(92 * gib) && entry.metric?.available == UInt64(7 * gib),
                  "the newest shared-volume sample supplies used and reported free bytes without summing pods")
        try check(entry.inventory?.consumers.count == 2 && entry.inventory?.consumers.first?.paths == ["/mnt/shared"],
                  "consumer pods retain their declared mount paths")
        try check(workspace.pvcOverview.covered == 2 && workspace.pvcOverview.bound == 4 && workspace.pvcOverview.needsAttention == 2,
                  "denied and stale samples do not affect usage coverage, while real zero usage counts as measured")
        let overview = workspace.pvcOverview
        try check(overview.isCurrent(at: .now) && !overview.isCurrent(at: now.addingTimeInterval(301))
                  && !overview.isCurrent(at: now.addingTimeInterval(-60)),
                  "cached PVC counts cannot survive metric expiry or a backwards clock jump")
        func issues(_ name: String) throws -> [DesktopPVCMetricIssue] {
            workspace.pvcEntry(for: try require(workspace.rows.first { $0.name == name }, "PVC " + name)).metricIssues
        }
        let denied = try issues("denied")
        let stale = try issues("stale")
        let lost = try issues("lost")
        try check(denied == [.nodeAccessDenied] && stale == [.staleSample] && lost == [.notBound] && entry.metricIssues.isEmpty,
                  "missing volume data preserves permission, freshness and binding reasons without affecting valid metrics")
        try check(workspace.visibleRows.prefix(2).map(\.name) == ["lost", "shared"], "lost and near-full claims lead the default view")
        workspace.selection = shared.id
        workspace.togglePVCFilter(.missingMetrics)
        try check(workspace.selection == nil, "a hidden PVC is cleared without selecting a different volume")
        try check(Set(workspace.visibleRows.map(\.name)) == ["denied", "stale"], "missing metrics filter excludes unbound and truly empty disks")
        workspace.togglePVCFilter(.missingMetrics)
        workspace.pvcSort = .available
        try check(workspace.visibleRows.prefix(2).map(\.name) == ["shared", "empty"], "remaining-space sort keeps missing data after valid samples")
        workspace.search = "pv-shared"
        try check(workspace.visibleRows.map(\.name) == ["shared"], "PVC search includes the backing PV name")
        try report("node-a", pod: "alpha", volumes: [volume("shared", used: 95, free: 5, age: 1)], uid: "replaced-pod-uid")
        var incomplete = volume("shared", used: 95, free: 5, age: 1)
        incomplete["availableBytes"] = nil
        try report("node-b", pod: "beta", volumes: [incomplete])
        await workspace.loadPVCInventory(request, revision: workspace.revision)
        try check(workspace.pvcEntry(for: shared).metric == nil && workspace.pvcOverview.covered == 0,
                  "a replaced Pod and a missing response cannot keep a previous usage sample on screen")
        let partial = try issues("shared")
        let noSample = try issues("empty")
        try check(partial.contains(.incompleteSample) && noSample == [.noVolumeSample],
                  "missing available bytes are distinguished from an absent sample")
        try fixture.setPodListError("Error from server (Forbidden): fixture Pods denied")
        await workspace.loadPVCInventory(request, revision: workspace.revision)
        let deniedPods = try issues("shared")
        try check(deniedPods == [.podAccessDenied], "a denied Pod list does not look like an unattached claim")

        try fixture.setPodListError(nil)
        try report("node-a", pod: "alpha", volumes: [volume("shared", used: 95, free: 5, age: 1)])
        try fixture.writePVCResponse(claim("shared"), named: "shared")
        workspace.setKind(.pods)
        let connection = try require(workspace.connection, "PVC Inspector connection")
        let alpha = DesktopResourceReference(kind: .pods, name: "alpha", namespace: "qa", uid: "alpha-uid")
        let consumingPod = try await DesktopResourceReader.row(alpha, in: connection)
        try check(workspace.inspectFoundResource(consumingPod, in: connection, workspaceNamespace: workspace.namespace),
                  "open the consuming Pod through Finder")
        workspace.inspectRelation(shared.reference, from: alpha, in: connection)
        let relation = try require(workspace.relationInspection, "PVC relation")
        await workspace.loadInspection(relation, from: .relation, revision: workspace.revision)
        try check(workspace.relationInspection?.row?.reference == shared.reference && !workspace.usesPVCWorkbench,
                  "open a PVC through a Pod relation outside the storage list")
        let inspection = try await workspace.readPVCInspection(for: shared, in: connection, revision: workspace.revision)
        let inspected = workspace.pvcEntry(for: shared, inspection: inspection)
        try check(inspected.metric?.used == UInt64(95 * gib)
                  && inspected.inventory?.consumers.first?.paths == ["/mnt/shared"],
                  "the standalone PVC Inspector reads mounted Pods and live usage")
        try fixture.setPodListError("Error from server (Forbidden): fixture Pods denied")
        workspace.refresh()
        let deniedInspection = try await workspace.readPVCInspection(for: shared, in: connection, revision: workspace.revision)
        let prior = workspace.pvcEntry(for: shared, inspection: inspection)
        let deniedDetail = workspace.pvcEntry(for: shared, inspection: deniedInspection)
        try check(prior.inventory == nil && prior.metricIssues == [.podAccessDenied]
                  && deniedDetail.inventory == nil && deniedDetail.metricIssues == [.podAccessDenied],
                  "the standalone PVC Inspector invalidates mounted Pods and metrics after a denial")
        print("PASS PVC list and relation inspection, Kubelet usage, shared-volume deduplication, permissions and stale samples")
    }

    private static func verifyPulseInventory() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = now.ISO8601Format()
        func node(_ name: String, _ uid: String, _ ready: String, pressure: Bool = false) throws -> DesktopResourceRow {
            let conditions = [["type": "Ready", "status": ready, "lastTransitionTime": stamp],
                              ["type": "DiskPressure", "status": pressure ? "True" : "False"]]
            return try require(DesktopResourceRow(kind: .nodes, object: [
                "metadata": ["name": name, "uid": uid, "creationTimestamp": now.addingTimeInterval(-90).ISO8601Format()],
                "status": ["conditions": conditions, "allocatable": ["cpu": "4", "memory": "8Gi"],
                           "nodeInfo": ["osImage": "Fixture OS", "kubeletVersion": "v1.33.1"]]
            ])?.sharedSummary, "fixture node")
        }
        let a = try node("worker-a", "a", "True")
        let b = try node("worker-b", "b", "False")
        let c = try node("worker-c", "c", "True", pressure: true)
        let pod = try require(DesktopResourceRow(kind: .pods, object: [
            "metadata": ["name": "api", "uid": "p", "namespace": "qa"],
            "spec": ["nodeName": a.name], "status": ["phase": "Failed"]
        ])?.sharedSummary, "fixture Pod")
        func sample(_ seconds: Double, _ cpu: String) -> DesktopNodeMetric {
            .init(metadata: .init(name: a.name), timestamp: now.addingTimeInterval(seconds).ISO8601Format(),
                  usage: .init(cpu: cpu, memory: "4Gi"))
        }
        let inventory = PulseInventory(rows: [a, b, c], pods: [pod],
            samples: [sample(0, "1"), sample(-10, "2"), sample(20, "3")], hosts: [:], now: now)
        let worker = try require(inventory.byName[a.name], "Pulse worker")
        try check(inventory.nodes.map(\.id) == [b.reference, c.reference, a.reference] && inventory.ready == 2,
                  "Node readiness, pressure and Pod problems are distinct")
        try check(worker.cpu == 0.25 && worker.memory == 0.5 && worker.problems.map(\.id) == [pod.id],
                  "Newest valid sample, allocatable capacity and related Pod")
        try check(a.nodeStatus?.osImage == "Fixture OS" && a.nodeStatus?.kubeletVersion == "v1.33.1" &&
                  a.nodeStatus?.changes.first?.date == now, "Pulse node metadata survives shared summaries")
        func event(_ uid: String) -> DesktopEventDetail {
            .init(["involvedObject": ["name": "api", "namespace": "qa", "kind": "Pod", "uid": uid]], lastObserved: now)
        }
        try check(worker.matches(event("p")) && !worker.matches(event("old")), "Only exact related Pod UIDs match")
        var history = PulseHistory()
        history.record(inventory, at: now, now: now)
        let next = now.addingTimeInterval(120)
        let replacement = try node("worker-a", "new", "True")
        let other = PulseInventory(rows: [replacement], pods: nil, samples: [sample(-100, "3")], hosts: [:], now: next)
        history.record(other, at: next, now: next)
        let states = history.states(now: next, monitor: [])
        try check(states.count == 60 && states[57] == .unavailable && states[58] == nil && states[59] == .ready,
                  "Unobserved minutes remain visibly distinct from healthy samples")
        try check(history.series(replacement.reference, now: next).compactMap { $0 }.isEmpty &&
                  history.series(a.reference, now: next)[57]?.cpu == 0.25 && other.nodes.first?.pods == nil,
                  "Recreated nodes cannot inherit usage and missing Pod access stays unknown")
        let config = try require(PulsePrometheus(namespace: "monitoring", service: "metrics", port: "9090"), "Service")
        try check(config.path.hasPrefix("/api/v1/namespaces/monitoring/services/metrics:9090/proxy/api/v1/query?query=") &&
                  PulsePrometheus(namespace: "qa", service: "../pods", port: "9090") == nil, "Fixed service proxy path")
        func vector(_ key: String, _ number: String, job: String = "node") -> [String: Any] {
            ["metric": ["instance": "10.0.0.1:9100", "job": job, "pulse": key], "value": [now.timeIntervalSince1970, number]]
        }
        func host(_ values: [[String: Any]]) throws -> PulseHost? {
            let data = try JSONSerialization.data(withJSONObject: ["status": "success", "data": ["result": values]])
            return try PulsePrometheus.decode(data, now: now)["10.0.0.1"]
        }
        let rates = [vector("read", "1048576"), vector("write", "2097152"), vector("boot", "1700000000")]
        let result = try host(rates)
        let ambiguous = try host(rates + [vector("read", "1", job: "duplicate")])
        try check(result?.throughput == 3 && result?.boot == Date(timeIntervalSince1970: 1_700_000_000) && ambiguous == nil,
                  "Prometheus rates use MiB/s and ambiguous instances are excluded")
        let summary = Data(#"{"node":{"nodeName":"worker-a","startTime":"2025-01-01T12:00:00Z","io":{"psi":{}}}}"#.utf8)
        try check(PulseKubelet.bootTime(summary, node: "worker-a", now: now) == Date(timeIntervalSince1970: 1735732800) &&
                  PulseKubelet.bootTime(summary, node: "worker-b", now: now) == nil &&
                  PulseKubelet.bootTime(summary, node: "worker-a", now: .distantPast) == nil, "Only valid host boot times")
        func counters(_ seconds: Int, _ bytes: Int, device: String = "sda") -> PulseKubelet.Counters? {
            let stamp = (Int(now.timeIntervalSince1970) + seconds) * 1000
            let data = """
            container_fs_reads_bytes_total{device="sda",id="/kubepods"} 999999
            container_fs_reads_bytes_total{device="\(device)",id="/",name=""} \(bytes) \(stamp)
            container_fs_writes_bytes_total{id="/",device="\(device)"} \(bytes) \(stamp)
            """
            return PulseKubelet.Counters.parse(Data(data.utf8), now: now)
        }
        let prior = try require(counters(-10, 1_048_576), "Initial cAdvisor sample")
        let current = try require(counters(0, 11_534_336), "Second cAdvisor sample")
        let rate = current.rate(after: prior)
        try check(rate?.read == 1 && rate?.write == 1 && prior.rate(after: prior) == nil &&
                  counters(0, 0)?.rate(after: prior) == nil && counters(0, 1234567, device: "sdb")?.rate(after: prior) == nil &&
                  counters(-121, 0) == nil, "Root rates respect sample time, device changes, counter resets and freshness")
        let native = PulseKubelet(host: PulseHost(read: 1, write: 1, boot: now), counters: current, sampledAt: now)
        let newNode = PulseInventory(rows: [replacement], pods: nil, samples: [], hosts: [:], now: now, native: [a.reference: native])
        try check(newNode.nodes.first?.host == nil, "A replacement node cannot inherit kubelet samples from an old UID")
        print("PASS Pulse node comparison, event identity, metrics coverage, history and optional host readings")
    }

    private static func verifyPulseHome(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults),
                                         startsOnPulse: true)
        defer { workspace.close() }
        try check(workspace.isShowingPulse && !workspace.hasResourceBrowser && !workspace.shows(.tools),
                  "desktop opens Home even with Tools Beta disabled")
        try await fixture.changeConnection(to: "pulse-qa", in: workspace)
        try fixture.configureNamespaces(["qa", "ops"], in: workspace)

        func withNamespace(_ object: [String: Any], _ namespace: String) -> [String: Any] {
            var row = object
            var metadata = row["metadata"] as? [String: Any] ?? [:]
            metadata["namespace"] = namespace
            row["metadata"] = metadata
            return row
        }
        var qaPod = pod("pulse-api", uid: "qa-api", version: "1", phase: "Pending")
        qaPod["status"] = ["phase": "Pending", "conditions": [
            ["type": "PodScheduled", "status": "False", "reason": "Unschedulable"]
        ]]
        let opsPod = withNamespace(pod("pulse-api", uid: "ops-api", version: "1", phase: "Failed"), "ops")
        try fixture.writePods([qaPod, opsPod])
        try fixture.writeBatch(plans: [], jobs: [
            ["metadata": ["name": "export", "namespace": "ops", "uid": "ops-export"],
             "status": ["conditions": [["type": "Failed", "status": "True"]]]]
        ])
        try fixture.writePulseNodes([
            ["metadata": ["name": "cluster-node"], "spec": ["unschedulable": true],
             "status": ["conditions": [["type": "Ready", "status": "Unknown"]],
                        "allocatable": ["cpu": "4", "memory": "8Gi"]]]
        ])

        workspace.setKind(.pods)
        try check(workspace.setNamespace(.all), "fixture can enter a legacy aggregate from a resource page")
        workspace.openPulse()
        let aggregate = try require(workspace.pulseScope, "Pulse cluster connection")
        try check(aggregate.namespace(for: .pods) == nil && aggregate.namespace(for: .jobs) == nil &&
                  aggregate.namespace(for: .events) == nil && aggregate.namespace(for: .nodes) == .all,
                  "Pulse never resolves an aggregate to a namespaced list")
        workspace.openPulseResources(.pods, in: aggregate)
        try check(workspace.isShowingPulse, "aggregate does not allow a Pods drill-down")

        try check(workspace.setNamespace(.named("qa")), "select the first namespace")
        let qa = try require(workspace.pulseScope, "QA Pulse scope")
        let qaNamespace = try require(qa.namespace(for: .pods), "QA namespace")
        let qaRows = try await workspace.sharedResources(.pods, in: qa.connection, namespace: qaNamespace,
                                                        revision: workspace.revision).value
        try check(qaRows.map(\.reference.uid) == ["qa-api"] && qaRows.first?.podSchedulingBlocked == true,
                  "QA snapshot contains only the QA Pod and preserves its scheduling blocker")
        try verifyPulsePodMetrics(for: try require(qaRows.first, "QA Pod"))

        try check(workspace.setNamespace(.named("ops")), "switch to Ops")
        let ops = try require(workspace.pulseScope, "Ops Pulse scope")
        let opsNamespace = try require(ops.namespace(for: .pods), "Ops namespace")
        let opsRows = try await workspace.sharedResources(.pods, in: ops.connection, namespace: opsNamespace,
                                                         revision: workspace.revision).value
        let nodes = try await workspace.sharedResources(.nodes, in: ops.connection,
            namespace: require(ops.namespace(for: .nodes), "cluster scope"), revision: workspace.revision).value
        try check(opsRows.map(\.reference.uid) == ["ops-api"] && nodes.first?.nodeStatus?.readiness == .unknown &&
                  nodes.first?.nodeStatus?.schedulingDisabled == true && nodes.first?.nodeStatus?.allocatable.cpu == "4",
                  "Ops snapshot and node inventory use separate scopes and preserve typed node conditions")
        let nodeAudit = try String(contentsOf: fixture.directory.appendingPathComponent("pulse-node-list-audit"), encoding: .utf8)
        try check(!nodeAudit.contains("--namespace") && !nodeAudit.contains("--all-namespaces"), "Nodes use a cluster-level LIST")

        workspace.setKind(.pods)
        workspace.setBatchMode(true)
        workspace.openPulse()
        let homeRevision = workspace.pulseHomeRevision
        workspace.openPulse()
        try check(workspace.pulseHomeRevision != homeRevision, "clicking Home again requests the root of the overview")
        let drillDownRevision = workspace.pulseHomeRevision
        let opsTarget = try require(opsRows.first?.reference, "Ops Pod")
        workspace.openPulseResources(.pods, in: qa, selecting: opsTarget)
        try check(workspace.isShowingPulse, "a stale scope cannot open a resource after switching namespaces")
        workspace.openPulseResources(.pods, in: ops, selecting: try require(qaRows.first?.reference, "QA Pod"))
        try check(workspace.isShowingPulse, "a same-named Pod in another namespace cannot be opened")
        workspace.openPulseResources(.pods, in: ops, selecting: opsTarget)
        let pods = try require(workspace.request, "Pods drill-down request")
        await workspace.load(pods, revision: workspace.revision)
        try check(!workspace.isShowingPulse && !workspace.batchMode && workspace.selectedRow?.reference.uid == "ops-api" &&
                  workspace.returnsToPulse,
                  "Pod drill-down exits stale batch mode, selects the exact object, and offers a return to Home")
        workspace.navigateBack()
        try check(workspace.isShowingPulse && workspace.pulseScope == ops && workspace.pulseHomeRevision == drillDownRevision,
                  "Back returns to the same Pulse namespace without resetting the overview scroll")

        workspace.openPulseResources(.jobs, in: ops)
        let batch = try require(workspace.request, "Batch drill-down request")
        await workspace.load(batch, revision: workspace.revision)
        try check(batch.namespace == .named("ops") && batch.includesBatchResources && workspace.batchStatusFilters.contains(.failed) &&
                  !workspace.batchStatusFilters.contains(.enabled) && workspace.visibleRows.map(\.reference.uid) == ["ops-export"],
                  "Jobs opens the native batch workbench with the Job view in the active namespace")
        workspace.navigateBack()
        let job = try require(workspace.rows.first(where: { $0.reference.kind == .jobs })?.reference, "Ops Job")
        workspace.openPulseResources(.jobs, in: ops, selecting: job)
        try check(workspace.selectedRow?.reference.uid == "ops-export", "Job drill-down selects the retained Job")
        try await fixture.changeConnection(to: "pulse-next-context", in: workspace, contextName: "other", namespace: "next")
        try check(!workspace.returnsToPulse, "connection replacement removes the old Pulse return step")
        workspace.openPulse()
        let other = try require(workspace.pulseScope, "new Context Pulse scope")
        try check(other.connection != ops.connection && other.connection.context.name == "other" &&
                  other.namespace(for: .jobs) == .named("next"),
                  "Context switch resolves its own namespace")
        workspace.openPulseResources(.jobs, in: ops, selecting: job)
        try check(workspace.isShowingPulse, "old Context cannot open a same-named resource")
        print("PASS Pulse Home, single namespace and cluster reads, scope switches, Pod/Job drill-down and return")
    }

    private static func verifyPulsePodMetrics(for pod: DesktopResourceRow) throws {
        let now = Date.now
        func metric(name: String? = nil, namespace: String? = nil, recordedAt: Date?, cpu: String = "125m",
                    memory: String = "48Mi") throws -> DesktopPodMetric {
            var json: [String: Any] = [
                "metadata": ["name": name ?? pod.reference.name, "namespace": namespace ?? pod.namespace],
                "containers": [["name": "app", "usage": ["cpu": cpu, "memory": memory]]]
            ]
            if let recordedAt { json["timestamp"] = recordedAt.formatted(.iso8601) }
            return try JSONDecoder().decode(DesktopPodMetric.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let zero = try metric(recordedAt: now, cpu: "0", memory: "0")
        let otherNamespace = try metric(namespace: "ops", recordedAt: now)
        let deletedPod = try metric(name: "deleted-pod", recordedAt: now)
        let mix = [zero, otherNamespace, deletedPod]
        let metrics = Dictionary(uniqueKeysWithValues: mix.map { ($0.key, $0) })
        try check(DesktopPodMetric.summarize(metrics, for: [pod], now: now) == .init(cpu: 0, memory: 0, samples: 1),
                  "Pulse counts zero usage and ignores Pods absent from the namespace inventory")
        let stale = try metric(recordedAt: now.addingTimeInterval(-121))
        let future = try metric(recordedAt: now.addingTimeInterval(20))
        let missing = try metric(recordedAt: nil)
        let invalid = try metric(recordedAt: now, cpu: "-10m")
        for sample in [stale, future, missing, invalid] {
            try check(DesktopPodMetric.summarize([sample.key: sample], for: [pod], now: now).samples == 0,
                      "Pulse rejects stale, undated, future and invalid Pod samples")
        }
        var replaced = Self.pod(pod.reference.name, uid: "replacement", version: "2", phase: "Running")
        var metadata = replaced["metadata"] as? [String: Any] ?? [:]
        metadata["creationTimestamp"] = now.addingTimeInterval(2).formatted(.iso8601)
        replaced["metadata"] = metadata
        let current = try require(DesktopResourceRow(kind: .pods, object: replaced), "replacement Pod")
        try check(DesktopPodMetric.summarize([zero.key: zero], for: [current], now: now).samples == 0,
                  "Pulse ignores a metric from an older Pod with the same name")
    }

    private static func verifyNamespaceGroups(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let model = fixture.model
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "namespace-groups", in: workspace)
        let context = try require(model.activeContext, "group context")
        let key = model.contextScope(for: context)
        try fixture.configureNamespaces(["qa", "ops", "web"], in: workspace)
        var checkout = DesktopNamespaceGroup(name: "Checkout", color: .blue, members: ["qa", "web"])
        let shared = DesktopNamespaceGroup(name: "Shared", color: .green, members: ["ops", "web"])
        func save(_ groups: [DesktopNamespaceGroup], defaultScope: DesktopNamespaceGrouping.DefaultScope? = nil) -> Bool {
            model.saveContextSettings(displayName: nil, readOnly: nil,
                namespaceGrouping: .init(groups: groups, defaultScope: defaultScope), for: key)
        }
        var bad = DesktopNamespaceGroup(name: " checkout ", color: .blue, members: shared.members)
        try check(!save([checkout, bad]), "group names are unique within a context")
        bad.name = "Other"
        bad.members = ["outside"]
        try check(!save([bad]) && !save([checkout, checkout]) && !save([], defaultScope: .group(shared.id)),
                  "reject unconfigured members, duplicate IDs and dangling defaults")
        bad.members = []
        try check(!save([bad]), "empty groups cannot trigger an unbounded request")
        var removal = DesktopNamespaceGrouping(groups: [checkout, shared, bad], defaultScope: .group(checkout.id))
        removal.removeMember("web")
        try check(removal.group(checkout.id)?.members == ["qa"] && removal.group(shared.id)?.members == ["ops"],
                  "removing a shared namespace updates all affected groups")
        removal.removeMember("qa")
        try check(removal.defaultScope == nil && removal.group(checkout.id) == nil && removal.group(bad.id) == bad,
                  "removing the last member clears a dangling default without losing unrelated drafts")
        try check(save([checkout, shared], defaultScope: .group(checkout.id)), "save overlapping groups")
        let settings = try require(model.preferences.contextSettings?[key], "persisted group configuration")
        let restored = try JSONDecoder().decode(DesktopContextSettings.self, from: JSONEncoder().encode(settings))
        try check(restored.namespaceGrouping == settings.namespaceGrouping, "group configuration round trip")
        workspace.synchronize(with: model)
        try check(workspace.namespace == .named("qa"), "changing the default leaves open workspaces alone")
        let fresh = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults),
                                     startsOnPulse: true)
        defer { fresh.close() }
        fresh.synchronize(with: model)
        try check(fresh.activeNamespaceGroup == checkout && fresh.namespace == .configured(["qa", "web"])
                  && !fresh.isShowingPulse, "new workspace starts in the default group")
        workspace.useEnvironmentDefaultNamespace(workbench: model)
        let request = try require(workspace.request, "group list")
        try check(request.namespace == .configured(["qa", "web"]) && DesktopWatchSource(request) == nil,
                  "group reads never request all configured namespaces or a cluster-wide watch")
        let pods = ["qa", "ops", "web"].map { name in
            var row = pod("api", uid: name, version: "1", phase: "Running")
            var metadata = row["metadata"] as? [String: Any] ?? [:]
            metadata["namespace"] = name
            row["metadata"] = metadata
            return row
        }
        try fixture.writePods(pods, includeDetails: false)
        await workspace.load(request, revision: workspace.revision)
        try check(Set(workspace.rows.map(\.namespace)) == checkout.members && workspace.rows.count == 2,
                  "same-name Pods are distinct and only group members appear")
        let member = try require(workspace.rows.first(where: { $0.namespace == "web" }), "member resource")
        workspace.navigate(to: member.reference)
        try check(workspace.activeNamespaceGroup == checkout && workspace.namespace == .named("web"),
                  "following a resource keeps the original group even for a shared member")
        try check(workspace.focusNamespace("ops") && workspace.activeNamespaceGroup == nil
                  && workspace.namespace == .named("ops"), "a resource outside the group leaves it")
        try check(workspace.selectNamespaceGroup(checkout.id) && workspace.setNamespace(.named("web"))
                  && workspace.activeNamespaceGroup == nil, "explicit standalone selection leaves the group")
        try check(!workspace.selectNamespaceGroup(checkout.id, member: "ops")
                  && workspace.selectNamespaceGroup(checkout.id, member: "web")
                  && workspace.namespace == .named("web") && workspace.activeNamespaceGroup == checkout,
                  "drill down only into a group member")
        checkout.name = "API"
        checkout.members = ["qa"]
        try check(save([checkout, shared], defaultScope: .group(checkout.id)), "update the selected group by ID")
        workspace.synchronize(with: model)
        try check(workspace.activeNamespaceGroup == checkout && workspace.namespace == .configured(["qa"]),
                  "removing the focused member returns to the updated group")
        try check(workspace.selectNamespaceGroup(shared.id) && workspace.selectNamespaceGroup(shared.id, member: "web")
                  && workspace.selectNamespaceGroup(shared.id) && workspace.namespace == .configured(["ops", "web"]),
                  "return to the whole group")
        try await fixture.changeConnection(to: "another", in: workspace, contextName: "different")
        try check(workspace.activeNamespaceGroup == nil && workspace.namespaceGrouping.groups.isEmpty, "groups stay in context")
        try await fixture.changeConnection(to: "namespace-groups", in: workspace)
        try fixture.selectContext(in: workspace)
        try check(workspace.activeNamespaceGroup == shared && workspace.namespace == .configured(["ops", "web"]),
                  "restoring a context restores the exact group rather than all configured names")
        try check(save([checkout], defaultScope: .group(checkout.id)), "delete current group")
        workspace.synchronize(with: model)
        try check(workspace.activeNamespaceGroup == checkout && workspace.configuredNamespaces == ["ops", "qa", "web"],
                  "deleting an active group restores the default without deleting namespaces")
        try check(workspace.setNamespace(.all) && workspace.activeNamespaceGroup == nil
                  && workspace.namespace == .configured(["ops", "qa", "web"]), "all configured remains an explicit selection")
        let implicit = DesktopNamespaceGroup(name: "Support", color: .green, members: ["support"])
        try check(model.saveDefaultNamespace("support", for: key) && save([implicit]),
                  "a namespace included only through the default can join a group")
        let baseline = model.namespaceConfiguration(in: key)
        let incoming = DesktopNamespaceConfiguration(defaultNamespace: "qa", namespaces: [])
        try check(model.importNamespaceConfiguration(incoming, into: key, replacingConflicts: true, reviewed: baseline),
                  "replace the default through a namespace import")
        workspace.synchronize(with: model)
        try check(model.namespaceConfiguration(in: key) == baseline.merging(incoming, replacingConflicts: true)
                  && workspace.selectNamespaceGroup(implicit.id) && workspace.namespace == .configured(["support"]),
                  "importing a new default preserves the former default's group and matches the preview")
        print("PASS Namespace group persistence, exact reads, drill-down, live changes and context isolation")
    }

    private static func verifyConfiguredNamespaces(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "configured-namespaces", in: workspace)
        try check(workspace.configuredNamespaces.isEmpty && !workspace.setNamespace(.all),
                  "an empty configuration cannot select all namespaces")
        let context = try require(fixture.model.activeContext, "configured namespace context")
        let scope = fixture.model.contextScope(for: context)
        let connection = try require(workspace.connection, "configured namespace connection")
        try check(fixture.model.batchDisplayTimeZoneID(for: connection) == nil
                  && fixture.model.saveBatchDisplayTimeZone("Asia/Shanghai", for: connection)
                  && fixture.model.preferences.contextSettings?[scope]?.batchDisplayTimeZone == "Asia/Shanghai"
                  && fixture.model.batchDisplayTimeZone(for: connection).identifier == "Asia/Shanghai",
                  "display timezone defaults to the system and is stored on the exact context")
        try check(!fixture.model.saveBatchDisplayTimeZone("Invalid/Zone", for: connection)
                  && fixture.model.batchDisplayTimeZoneID(for: connection) == "Asia/Shanghai"
                  && fixture.model.saveBatchDisplayTimeZone(nil, for: connection)
                  && fixture.model.batchDisplayTimeZoneID(for: connection) == nil,
                  "an invalid display timezone leaves the selection in place and the system option clears it")
        try check(fixture.model.saveNamespaceSettings(displayName: "Excluded", appearance: .init(color: .red),
                                                      for: "excluded", in: scope),
                  "save an appearance outside the configured list")
        try fixture.configureNamespaces(["ops"], in: workspace)
        try check(fixture.model.saveDefaultNamespace("qa", for: scope), "save an explicit default")
        workspace.synchronize(with: fixture.model)
        try check(workspace.configuredNamespaces == ["ops", "qa"] && !workspace.setNamespace(.named("excluded"))
                  && workspace.setNamespace(.all),
                  "the selector accepts only configured namespaces and includes the saved default")
        let request = try require(workspace.request, "configured namespace list request")
        try check(request.namespace == .configured(["ops", "qa"]) && DesktopWatchSource(request) == nil,
                  "the aggregate request carries the exact namespace set and cannot use a cluster-wide watch")
        let rows = ["ops", "qa", "excluded"].map { name in
            var row = pod(name, uid: name, version: "1", phase: "Running")
            var metadata = row["metadata"] as? [String: Any] ?? [:]
            metadata["namespace"] = name
            row["metadata"] = metadata
            return row
        }
        try fixture.writePods(rows)
        await workspace.load(request, revision: workspace.revision)
        try check(Set(workspace.rows.map(\.namespace)) == ["qa", "ops"],
                  "only rows in the configured namespaces are shown")
        let auditURL = fixture.directory.appendingPathComponent("pod-list-audit")
        let commands = try String(contentsOf: auditURL, encoding: .utf8).split(separator: "\n")
        try check(commands.count == 2 && commands.contains(where: { $0.contains("--namespace qa") })
                  && commands.contains(where: { $0.contains("--namespace ops") })
                  && !commands.contains(where: { $0.contains("--all-namespaces") || $0.contains("excluded") }),
                  "aggregate reads issue only the two namespaced Kubernetes requests")

        let aggregate = DesktopInventoryAccess.Scope.list(.pods, namespace: request.namespace)
        let qa = DesktopInventoryAccess.Scope.list(.pods, namespace: .named("qa"))
        let ops = DesktopInventoryAccess.Scope.list(.pods, namespace: .named("ops"))
        let cachedQA = try await workspace.sharedResources(.pods, in: connection, namespace: .named("qa"),
                                                           revision: workspace.revision)
        let aggregateStamp = workspace.inventoryAccess.stamp(for: aggregate)
        let opsStamp = workspace.inventoryAccess.stamp(for: ops)
        let finderQA = DesktopFinderInventoryPart(rows: cachedQA.value, ticket: workspace.inventoryAccess.ticket(for: qa))
        try check(workspace.cachedResources(.pods, in: connection, namespace: request.namespace) != nil,
                  "the configured Pod list can be reused while its members remain authorized")
        try fixture.setPodListError("Error from server (Forbidden): fixture QA Pod list denied", namespace: "qa")
        do {
            _ = try await workspace.readResourceRows(.pods, in: connection, namespace: request.namespace)
            throw Failure(message: "expected a QA Pod LIST denial from the aggregate")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden && error.forbiddenNamespace == "qa",
                      "a denied member of an aggregate identifies the exact failed namespace")
        }
        try check(!aggregateStamp.isVisible(in: workspace.inventoryAccess) && opsStamp.isVisible(in: workspace.inventoryAccess)
                  && workspace.rows.isEmpty && workspace.cachedResources(.pods, in: connection, namespace: request.namespace) == nil
                  && workspace.cachedResources(.pods, in: connection, namespace: .named("qa")) == nil
                  && !finderQA.isVisible(in: qa, access: workspace.inventoryAccess),
                  "the aggregate denial invalidates named and Finder data without invalidating unrelated namespaces")
        try fixture.setPodListError(nil, namespace: "qa")
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.inventoryAccess.allows(qa) && workspace.inventoryAccess.allows(aggregate)
                  && !aggregateStamp.isVisible(in: workspace.inventoryAccess) && Set(workspace.rows.map(\.namespace)) == ["qa", "ops"],
                  "a successful aggregate refresh verifies every member, and the old ticket stays invalid")

        try check(!workspace.setNamespace(.named("excluded")) && workspace.setNamespace(.named("excluded"), source: .fromMenuBar),
                  "a menu-bar handoff can use its selected namespace without offering it in the desktop selector")
        workspace.openMenuLog(.init(scope: .init(connection: connection, namespace: "excluded"),
                                    target: .init(kind: .pod, name: "excluded"), container: "", previous: false))
        let menuRequest = try require(workspace.request, "menu-bar Pod list request")
        await workspace.load(menuRequest, revision: workspace.revision)
        try check(menuRequest.namespace == .named("excluded") && workspace.selectedRow?.reference.uid == "excluded"
                  && workspace.logs.last?.target.uid == "excluded" && workspace.configuredNamespaces == ["ops", "qa"],
                  "opening a menu-bar log targets the requested Pod without expanding the configured list")
        try check(workspace.setNamespace(.all), "return to the configured aggregate after the menu-bar handoff")

        try fixture.configureNamespaces([], in: workspace)
        try check(workspace.namespace == .configured(["qa"]) && workspace.rows.isEmpty,
                  "removing a namespace updates the active aggregate and clears its previous rows")
        try check(fixture.model.saveDefaultNamespace(nil, for: scope), "clear the last configured namespace")
        workspace.synchronize(with: fixture.model)
        try check(workspace.configuredNamespaces.isEmpty && !workspace.namespace.isAggregate && !workspace.setNamespace(.all),
                  "clearing the last configured namespace disables aggregate selection")
        print("PASS Settings namespace selection, scoped Kubernetes requests, and live removal")
    }

    private static func verifyAccessEpochReadIsolation(in root: URL) async throws {
        func denial(_ message: String, timedOut: Bool = false) -> DesktopAccessDenial? {
            DesktopReadError(result: .init(status: 1, stdout: Data(), stderr: Data(message.utf8),
                                           timedOut: timedOut, truncated: false)).accessDenial
        }
        try check(denial("getting credentials: context deadline exceeded") == nil
                  && denial("credential helper unavailable") == nil
                  && denial("Unauthorized", timedOut: true) == nil
                  && denial("Error from server (Unauthorized)") == .unauthorized,
                  "transient credential failures preserve inventory while explicit 401 invalidates it")
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "cache-access-epoch", in: workspace)
        let request = try require(workspace.request, "access epoch list request")
        let connection = request.connection
        let namespace = request.namespace
        try fixture.writePods([pod("earlier", uid: "old", version: "10", phase: "Running")], listVersion: "10")
        try fixture.delayNextList()
        let oldRead = Task { try await workspace.readResourceRows(.pods, in: connection, namespace: namespace) }
        try await fixture.waitForDelayedList()
        try fixture.setPodListError("Error from server (Forbidden): fixture access epoch")
        do {
            _ = try await workspace.readResourceRows(.pods, in: connection, namespace: namespace, selector: "app=restricted")
            throw Failure(message: "expected a Pod LIST denial")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden, "the other selector changes the shared permission epoch")
        }
        try fixture.setPodListError(nil)
        try fixture.writePods([pod("current", uid: "new", version: "20", phase: "Running")], listVersion: "20")
        try fixture.allowNewListRequests()
        let newRead = Task { try await workspace.readResourceRows(.pods, in: connection, namespace: namespace) }
        try await MaintenanceSmoke.wait { (try? fixture.podListCount()) == 3 }
        try fixture.releaseDelayedList()
        let fresh = try await newRead.value
        do {
            _ = try await oldRead.value
            throw Failure(message: "an older authorization epoch should not return its rows")
        } catch is CancellationError {}
        try check(fresh.map(\.name) == ["current"] && workspace.rows.map(\.name) == ["current"],
                  "post-denial reads run independently and cannot inherit an in-flight pre-denial result")
    }

    private static func verifyCacheReviewRegressions(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        var now = ContinuousClock.now
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults),
                                         inventoryNow: { now })
        defer { workspace.close() }
        try await fixture.changeConnection(to: "cache-review", in: workspace)
        let request = try require(workspace.request, "cache review request")
        let source = try require(DesktopWatchSource(request), "cache review Watch")
        let revision = workspace.revision
        let connection = request.connection
        let namespace = request.namespace

        let kept = pod("kept", uid: "keep-uid", version: "20", phase: "Running")
        try fixture.writePods([pod("removed", uid: "remove-uid", version: "10", phase: "Running"),
                               pod("kept", uid: "keep-uid", version: "10", phase: "Running")], listVersion: "10")
        try fixture.writeWatchEvents([["type": "MODIFIED", "object": pod("kept", uid: "keep-uid", version: "11", phase: "Pending")]])
        try fixture.delay("watch")
        let oldWatch = Task { await workspace.watch(source, revision: revision) }
        defer { oldWatch.cancel() }
        try await fixture.waitForGate("watch")
        try fixture.writePods([kept], listVersion: "20")
        try fixture.delayNextList()
        let freshRead = Task {
            try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: revision, freshFor: .zero)
        }
        try await fixture.waitForDelayedList()
        try fixture.release("watch")
        let reanchor = await oldWatch.value
        try fixture.releaseDelayedList()
        let fresh = try await freshRead.value
        try check(reanchor && fresh.value.map(\.name) == ["kept"] && workspace.rows.map(\.name) == ["kept"]
                  && workspace.rows.first?.resourceVersion == "20"
                  && workspace.cachedResources(.pods, in: connection, namespace: namespace)?.value.map(\.name) == ["kept"],
                  "a new LIST fences a late Watch event before either inventory can roll back")
        try fixture.writeWatchEvents([])
        _ = await workspace.watch(source, revision: revision)
        let reanchored = try fixture.watchRequestVersions()
        try check(Array(reanchored.suffix(2)) == [nil, "20"], "Watch reopens from the new LIST version")

        workspace.selection = "keep-uid"
        workspace.saveScrollOffset(176, for: request)
        try fixture.delay("watch")
        let idleWatch = Task { await workspace.watch(source, revision: revision) }
        defer { idleWatch.cancel() }
        try await fixture.waitForGate("watch")
        now = now.advanced(by: .seconds(5))
        workspace.setKind(.deployments)
        _ = await idleWatch.value
        try fixture.release("watch")
        workspace.setKind(.pods)
        try check(workspace.rows.map(\.name) == ["kept"] && workspace.selection == "keep-uid" && workspace.scrollOffset(for: request) == 176
                  && workspace.showingListSnapshot, "hot return immediately restores the cached row, UID selection and viewport offset")
        let cached = try require(workspace.selectedRow, "restored Pod")
        workspace.presentResourceMutation(.delete, for: cached)
        try check(workspace.dialogs.resourceMutation?.target.resource == cached.reference && workspace.canOpenLog(cached),
                  "hot return immediately opens review and enables the UID-checked log path")
        workspace.presentTerminal(.shell, for: cached)
        try check(workspace.dialogs.terminalAction?.reference == cached.reference, "the terminal preview also opens with a UID to verify")
        workspace.dialogs.resourceMutation = nil
        workspace.dialogs.terminalAction = nil
        let beforeResume = try fixture.watchRequestVersions().count
        try fixture.setWatchError("error: connection refused")
        _ = await workspace.watch(source, revision: revision)
        let resumed = try fixture.watchRequestVersions()
        try check(Array(resumed.dropFirst(beforeResume)) == ["20"], "a recent checkpoint resumes without a LIST")
        try check(!workspace.watchIsDisconnected(), "a short interruption stays quiet")
        now = now.advanced(by: .seconds(6))
        try check(workspace.watchIsDisconnected() && workspace.rows.map(\.name) == ["kept"], "a sustained disconnect marks retained data")
        try fixture.setWatchError(nil)
        try fixture.writeWatchEvents([["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "21"]]]])
        _ = await workspace.watch(source, revision: revision)
        try check(!workspace.watchIsDisconnected(), "a bookmark restores connection health")

        try fixture.writeWatchEvents([])
        _ = await workspace.watch(source, revision: revision)
        try check(!workspace.watching && !workspace.watchIsDisconnected(), "a clean early EOF does not advertise a live stream")
        now = now.advanced(by: .seconds(16))
        try check(workspace.watchIsDisconnected() && workspace.rows.first?.resourceVersion == "20",
                  "a sustained early EOF marks the last result while reconnecting")
        let afterEOF = try fixture.watchRequestVersions().count
        let recovered = pod("kept", uid: "keep-uid", version: "22", phase: "Running")
        try fixture.writePods([recovered], listVersion: "22")
        try fixture.writeWatchEvents([["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "23"]]]])
        _ = await workspace.watch(source, revision: revision)
        let eofRequests = Array(try fixture.watchRequestVersions().dropFirst(afterEOF))
        try check(eofRequests == [nil, "22"] && workspace.rows.first?.resourceVersion == "22" && workspace.watching,
                  "a new LIST repairs an early EOF and resumes streaming from its collection version")

        try fixture.writeWatchEvents([])
        try fixture.setWatchError("error: connection refused")
        _ = await workspace.watch(source, revision: revision)
        try fixture.setWatchError(nil)
        now = now.advanced(by: .seconds(14))
        try fixture.delay("watch")
        var endedRecovery: Bool?
        let stalledRecovery = Task {
            endedRecovery = await workspace.watch(source, revision: revision)
        }
        defer { stalledRecovery.cancel() }
        try await fixture.waitForGate("watch")
        try await MaintenanceSmoke.wait { endedRecovery != nil }
        try fixture.release("watch")
        try check(endedRecovery == true && workspace.watchIsDisconnected() && workspace.rows.first?.resourceVersion == "22",
                  "a silent reconnect reaches its recovery deadline before the process timeout and keeps the previous result")
        let afterStall = try fixture.watchRequestVersions().count
        try fixture.writeWatchEvents([["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "23"]]]])
        _ = await workspace.watch(source, revision: revision)
        let recoveredFromStall = Array(try fixture.watchRequestVersions().dropFirst(afterStall))
        try check(recoveredFromStall == [nil, "22"] && workspace.watching && !workspace.watchIsDisconnected(),
                  "a silent reconnect discards its cursor and verifies a new LIST on the next attempt")

        now = now.advanced(by: .seconds(65))
        workspace.setKind(.deployments)
        workspace.setKind(.pods)
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil && workspace.scrollOffset(for: request) == 176,
                  "navigation cannot renew an aged snapshot or erase its scroll position")

        try fixture.delayNextList()
        let ordinaryFirst = Task {
            try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: revision, freshFor: .zero)
        }
        try await fixture.waitForDelayedList()
        let beforeCoalescing = try fixture.watchRequestVersions().count
        let joiningWatch = Task { await workspace.watch(source, revision: revision) }
        try await MaintenanceSmoke.wait { workspace.loading }
        try fixture.releaseDelayedList()
        _ = try await ordinaryFirst.value
        _ = await joiningWatch.value
        let requests = Array(try fixture.watchRequestVersions().dropFirst(beforeCoalescing))
        try check(requests == ["22"] && workspace.rows.first?.resourceVersion == "22",
                  "when an ordinary LIST starts first, Watch uses its version instead of issuing a competing raw LIST")

        try fixture.delay("watch")
        let stalled = try source.subscribe(version: "23", deadline: .milliseconds(750))
        try await fixture.waitForGate("watch")
        do {
            for try await _ in stalled.events {}
            throw Failure(message: "a stalled Watch should hit its client deadline")
        } catch DesktopWatchFailure.disconnected {}
        try fixture.release("watch")

        try fixture.writeDeployments([])
        let podScope = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
        let deploymentScope = DesktopInventoryAccess.Scope.list(.deployments, namespace: namespace)
        let podResults = DesktopFinderInventoryPart(rows: workspace.rows, ticket: workspace.inventoryAccess.ticket(for: podScope))
        let deploymentResults = DesktopFinderInventoryPart(rows: [], ticket: workspace.inventoryAccess.ticket(for: deploymentScope))
        let target = try require(workspace.rows.first?.reference, "event target")
        let allPods = DesktopInventoryAccess.Scope.list(.pods, namespace: .all)
        let finderSource = workspace.inventoryAccess.stamp(for: allPods)
        let previousDetail = try await workspace.readFinderResource(target, in: connection, source: finderSource)
        try fixture.writeAIWarning(for: target)
        _ = try await workspace.sharedResources(.events, in: connection, namespace: namespace, revision: revision, freshFor: .zero)
        let eventScope = DesktopInventoryAccess.Scope.list(.events, namespace: namespace)
        let eventStamp = workspace.inventoryAccess.stamp(for: eventScope)
        let currentEvents = try await workspace.readInspectionEvents(for: target, in: connection, revision: revision)
        try check(currentEvents.rows.count == 1, "the direct inspector Event query succeeds initially")
        try fixture.denyEventList()
        do {
            _ = try await workspace.readInspectionEvents(for: target, in: connection, revision: revision)
            throw Failure(message: "fixture should deny the Events LIST")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden
                      && !eventStamp.isVisible(in: workspace.inventoryAccess)
                      && workspace.cachedResources(.events, in: connection, namespace: namespace) == nil
                      && podResults.isVisible(in: podScope, access: workspace.inventoryAccess),
                      "a direct Events 403 invalidates only Event projections and cached Events")
        }
        let services = DesktopInventoryAccess.Scope.list(.services, namespace: namespace)
        let serviceStamp = workspace.inventoryAccess.stamp(for: services)
        let service = DesktopResourceReference(kind: .services, name: "kept", namespace: target.namespace, uid: "service")
        let node = DesktopResourceReference(kind: .nodes, name: "node", namespace: "", uid: "node")
        let relations = DesktopResourceRelations(links: [.init(label: "匹配的 Service", target: service), .init(label: "运行节点", target: node)])
        let transient = DesktopResourceRelations(links: [.init(label: "运行节点", target: node)],
                                                 issue: "timeout", inventoryFailure: .transient)
        try check(Set(transient.retainingInventory(from: relations, for: target).links.map(\.target)) == [node, service],
                  "a transient Service LIST failure retains its prior authorized links")
        try fixture.denyServicesList()
        do {
            _ = try await workspace.sharedResources(.services, in: connection, namespace: namespace, revision: revision, freshFor: .zero)
            throw Failure(message: "fixture should deny the Service LIST")
        } catch let error as DesktopReadError {
            let visible = relations.visible(for: target, stamp: serviceStamp, access: workspace.inventoryAccess)
            try check(error.accessDenial == .forbidden && visible.links.map(\.target) == [node],
                      "a background Service 403 immediately removes only Service-derived links from an open Inspector")
        }
        // Leave the browser's Watch scope so the test exercises the ordinary Finder LIST path.
        workspace.setKind(.services)
        try fixture.delay("deployments")
        let slowRead = Task { try await workspace.readResourceRows(.deployments, in: connection, namespace: namespace, revision: revision) }
        defer { slowRead.cancel() }
        try await fixture.waitForGate("deployments")
        try fixture.delay("pod-detail")
        let slowDetail = Task { try await workspace.readFinderResource(target, in: connection, source: finderSource) }
        defer { slowDetail.cancel() }
        try await fixture.waitForGate("pod-detail")
        try fixture.setPodListError("Error from server (Forbidden): fixture scoped denial")
        do {
            _ = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: revision, freshFor: .zero)
            throw Failure(message: "fixture should deny the Pod LIST")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .forbidden, "classify the scoped LIST 403")
        }
        try check(!podResults.isVisible(in: podScope, access: workspace.inventoryAccess)
                  && deploymentResults.isVisible(in: deploymentScope, access: workspace.inventoryAccess)
                  && finderSource.isVisible(in: workspace.inventoryAccess)
                  && workspace.cachedResources(.pods, in: connection, namespace: namespace) == nil,
                  "Finder's authorized-results projection drops the denied scope while the other request is still blocked")
        try fixture.setPodListError("Error from server (Unauthorized): fixture identity expired")
        do {
            _ = try await workspace.readResourceRows(.pods, in: connection, namespace: namespace, revision: revision)
            throw Failure(message: "fixture should reject the identity")
        } catch let error as DesktopReadError {
            try check(error.accessDenial == .unauthorized, "classify the identity-wide 401")
        }
        try fixture.release("deployments")
        try fixture.release("pod-detail")
        do {
            _ = try await slowRead.value
            throw Failure(message: "an earlier read should not survive 401")
        } catch is CancellationError {}
        do {
            _ = try await slowDetail.value
            throw Failure(message: "an earlier Finder GET should not survive 401")
        } catch is CancellationError {}
        try check(!deploymentResults.isVisible(in: deploymentScope, access: workspace.inventoryAccess)
                  && workspace.inventoryAccess.authenticationIssue != nil
                  && !workspace.inspectFoundResource(previousDetail, in: connection, workspaceNamespace: namespace, source: finderSource),
                  "401 invalidates all old identity results, including the stalled request")
        try fixture.setPodListError(nil)
        workspace.setKind(.pods)
        workspace.refresh()
        try fixture.writePods([kept], listVersion: "22")
        let beforeManual = try fixture.watchRequestVersions().count
        _ = await workspace.watch(source, revision: workspace.revision)
        let manualRequests = try fixture.watchRequestVersions()
        try check(Array(manualRequests.dropFirst(beforeManual)) == [nil, "22"] && workspace.inventoryAccess.authenticationIssue == nil,
                  "manual refresh contacts the cluster and restores access only on success")
        try check(!workspace.inspectFoundResource(previousDetail, in: connection, workspaceNamespace: namespace, source: finderSource),
                  "authorization recovery cannot revive a completed Finder result from an older identity")
        print("PASS cache review: monotonic LIST and Watch, hot return actions and viewport, immediate 403/401, and idle resume")
    }

    private static func verifySharedInventories(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try await fixture.changeConnection(to: "shared-inventory", in: workspace)
        workspace.setKind(.pods)
        workspace.applyLabels("")
        let namespace = DesktopNamespace.named("qa")
        try check(workspace.setNamespace(namespace), "select the shared inventory namespace")
        let request = try require(workspace.request, "shared inventory request")
        let connection = request.connection
        let owner = DesktopResourceReference(kind: .replicasets, name: "worker", namespace: "qa", uid: "shared-owner")
        var member = pod("shared", uid: "shared-pod", version: "1", phase: "Running")
        var metadata = try require(member["metadata"] as? [String: Any], "fixture metadata")
        metadata["ownerReferences"] = [["apiVersion": "apps/v1", "kind": "ReplicaSet", "name": owner.name,
                                         "uid": "shared-owner", "controller": true]]
        metadata["labels"] = ["app": "shared"]
        metadata["annotations"] = ["fixture.example/credential": "synthetic-annotation"]
        member["metadata"] = metadata
        member["spec"] = ["containers": [["name": "web", "env": [["name": "PASSWORD", "value": "synthetic-env"]]]],
                          "fixtureValue": "synthetic-spec"]
        try fixture.writePods([member])
        await workspace.load(request, revision: workspace.revision)
        let cached = try require(workspace.cachedResources(.pods, in: connection, namespace: namespace), "browser publishes shared rows")
        let safe = try require(cached.value.first, "safe resource summary")
        try check(safe.reference.uid == "shared-pod" && safe.labels["app"] == "shared" && safe.controllerOwner == owner
                  && safe.annotations.isEmpty && safe.tableFields.isEmpty && safe.pod == nil && safe.summary.isEmpty,
                  "shared rows retain inventory fields and exclude annotations, spec fields, and Pod details")
        try check(workspace.cachedResources(.pods, in: connection, namespace: .all) == nil
                  && workspace.cachedResources(.pods, in: connection, namespace: .named("other")) == nil,
                  "shared results never widen or cross namespace scope")

        let before = try fixture.podListCount()
        let revision = workspace.revision
        let related = try await DesktopResourceRelations.workloadChildren(of: owner, in: connection) { kind, scope in
            try await workspace.sharedResources(kind, in: connection, namespace: scope, revision: revision).value
        }
        let search = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: revision)
        let after = try fixture.podListCount()
        try check(related.map(\.name) == ["shared"] && search.updatedAt == cached.updatedAt && before == after,
                  "inspector relationships and other consumers reuse a recent browser list without invoking kubectl")

        try fixture.writePods([pod("filtered", uid: "filtered-pod", version: "2", phase: "Pending")])
        workspace.applyLabels("app=filtered")
        let filteredRequest = try require(workspace.request, "filtered inventory request")
        await workspace.load(filteredRequest, revision: workspace.revision)
        try check(workspace.cachedResources(.pods, in: connection, namespace: namespace)?.value.map(\.name) == ["shared"],
                  "filtered browser lists cannot replace an unfiltered shared inventory")

        workspace.refresh()
        let afterRefresh = try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: workspace.revision)
        let refreshedCount = try fixture.podListCount()
        try check(refreshedCount == after + 2 && afterRefresh.revision == workspace.revision
                  && afterRefresh.value.map(\.name) == ["filtered"], "manual refresh reads the cluster despite a reusable cached list")

        try fixture.writeAIWarning(for: safe.reference)
        let event = try await workspace.sharedResources(.events, in: connection, namespace: namespace, revision: workspace.revision)
        try check(event.value.first?.eventDetail?.target?.uid == safe.reference.uid
                  && event.value.first?.eventDetail?.message == "" && event.value.first?.summary == "",
                  "shared events contain the target identity while excluding message bodies")
        let privateEvents = try await DesktopResourceReader.eventOutput(for: safe.reference, in: connection)
        try check(privateEvents.raw.contains("fixture-warning-message"), "event details retain their direct raw read")

        _ = try await workspace.readResourceRows(.secrets, in: connection, namespace: namespace)
        try check(workspace.cachedResources(.secrets, in: connection, namespace: namespace) == nil,
                  "Secret metadata reads are excluded from shared storage")

        try fixture.writeMetrics(cpu: "100m")
        let metrics = try await workspace.sharedPodMetrics(in: connection, namespace: namespace, revision: workspace.revision)
        let sameMetrics = try await workspace.sharedPodMetrics(in: connection, namespace: namespace, revision: workspace.revision)
        let metricReads = try fixture.metricsReadCount()
        try check(metricReads == 1 && sameMetrics.updatedAt == metrics.updatedAt
                  && workspace.cachedPodMetrics(in: connection, namespace: .all) == nil,
                  "consumers share scoped Pod samples and their original timestamp")
        try fixture.writeMetrics(cpu: "200m")
        workspace.refresh()
        let newMetrics = try await workspace.sharedPodMetrics(in: connection, namespace: namespace, revision: workspace.revision)
        try check(newMetrics.value["qa/filtered"]?.total.cpu == "200m", "manual refresh also bypasses recent metrics")

        workspace.applyLabels("")
        workspace.autoRefresh = true
        workspace.refresh()
        let watchRevision = workspace.revision
        let watchRequest = try require(workspace.request, "unfiltered Watch request")
        let watch = try require(DesktopWatchSource(watchRequest), "shared Watch source")
        try fixture.writePods([pod("watch-shared", uid: "watch-shared-pod", version: "60", phase: "Running")], listVersion: "60")
        try fixture.writeWatchEvents([["type": "MODIFIED", "object": pod("watch-shared", uid: "watch-shared-pod", version: "61", phase: "Pending")]])
        let previousReads = try fixture.podListCount()
        try fixture.delayNextList()
        let watchLoad = Task { await workspace.watch(watch, revision: watchRevision) }
        try await fixture.waitForDelayedList()
        let overview = Task {
            try await workspace.sharedResources(.pods, in: connection, namespace: namespace, revision: watchRevision)
        }
        await Task.yield()
        try fixture.releaseDelayedList()
        let overviewRows = try await overview.value.value
        _ = await watchLoad.value
        let currentReads = try fixture.podListCount()
        try check(overviewRows.map(\.name) == ["watch-shared"] && currentReads == previousReads
                  && workspace.cachedResources(.pods, in: connection, namespace: namespace)?.value.first?.resourceVersion == "61",
                  "consumers join the exact initial Watch LIST and inherit its subsequent updates")

        try await fixture.changeConnection(to: "shared-inventory", user: "other-inventory-user", in: workspace)
        try check(workspace.connection == nil, "a changed user requires explicit Context selection")
        try fixture.selectContext(in: workspace)
        let newConnection = try require(workspace.connection, "new inventory identity")
        try check(workspace.cachedResources(.pods, in: newConnection, namespace: namespace) == nil
                  && workspace.cachedPodMetrics(in: newConnection, namespace: namespace) == nil, "changing identity drops all shared snapshots")
        try await fixture.changeConnection(to: "shared-inventory", in: workspace)
        try fixture.selectContext(in: workspace)
        print("PASS shared inventories, inspector projections, manual refresh, scope, and sensitive-field exclusion")
    }

    private static func verifyResourceListCache(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try await fixture.changeConnection(to: "list-cache", in: workspace)
        workspace.autoRefresh = false
        workspace.setKind(.pods)
        try check(workspace.setNamespace(.named("qa")), "select the cached namespace")
        workspace.applyLabels("tier=cache")
        let request = try require(workspace.request, "cached Pod list request")
        try fixture.writePods([pod("cached", uid: "cache-pod", version: "1", phase: "Pending")])
        await workspace.load(request, revision: workspace.revision)
        let cachedAt = try require(workspace.updatedAt, "initial list timestamp")

        try check(workspace.setNamespace(.named("other")), "select a namespace without a snapshot")
        let otherRequest = try require(workspace.request, "isolated Pod list request")
        try fixture.writePods([])
        try fixture.delayNextList()
        let otherLoad = Task { await workspace.load(otherRequest, revision: workspace.revision) }
        try await fixture.waitForDelayedList()
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil, "a different namespace never shows the QA snapshot")
        try fixture.releaseDelayedList()
        await otherLoad.value

        try check(workspace.setNamespace(.named("qa")), "return to the cached namespace")
        try fixture.writePods([pod("cached", uid: "cache-pod", version: "2", phase: "Running")])
        let beforeSharedRead = try fixture.podListCount()
        try fixture.delayNextList()
        let sharedRevision = workspace.revision
        let returning = Task { await workspace.load(request, revision: sharedRevision) }
        try await fixture.waitForDelayedList()
        try check(workspace.showingListSnapshot && workspace.updatedAt == cachedAt && workspace.rows.first?.resourceVersion == "1",
                  "returning to an exact query shows its original data and timestamp while kubectl is blocked")
        let sameQuery = Task {
            try await workspace.readResourceRows(.pods, in: request.connection, namespace: request.namespace, selector: request.selector)
        }
        await Task.yield()
        try fixture.releaseDelayedList()
        await returning.value
        let sharedRows = try await sameQuery.value
        let afterSharedRead = try fixture.podListCount()
        try check(afterSharedRead == beforeSharedRead + 1 && sharedRows.first?.resourceVersion == "2"
                  && workspace.rows.first?.resourceVersion == "2" && !workspace.showingListSnapshot,
                  "matching readers share one command and display the newly verified list")

        try fixture.delayNextList()
        let background = Task { await workspace.load(request, revision: sharedRevision) }
        try await fixture.waitForDelayedList()
        try fixture.writePods([pod("cached", uid: "cache-pod", version: "3", phase: "Running")])
        try fixture.allowNewListRequests()
        workspace.refresh()
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.rows.first?.resourceVersion == "3", "manual refresh contacts kubectl while the older read is blocked")
        try fixture.releaseDelayedList()
        await background.value
        try check(workspace.rows.first?.resourceVersion == "3", "an older response cannot overwrite the manual refresh")

        workspace.applyLabels("tier=another")
        let filteredRequest = try require(workspace.request, "alternate selector list request")
        try fixture.delayNextList()
        let filteredLoad = Task { await workspace.load(filteredRequest, revision: workspace.revision) }
        try await fixture.waitForDelayedList()
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil, "a different selector does not share a snapshot")
        try fixture.releaseDelayedList()
        await filteredLoad.value

        try await fixture.changeConnection(to: "list-cache", user: "another-identity", in: workspace)
        try check(workspace.connection == nil, "a replacement identity does not reconnect the open workspace")
        try fixture.selectContext(in: workspace)
        let identityRequest = try require(workspace.request, "different identity list request")
        try check(identityRequest.connection != filteredRequest.connection, "the same server uses a different connection for a different identity")
        try fixture.delayNextList()
        let identityLoad = Task { await workspace.load(identityRequest, revision: workspace.revision) }
        try await fixture.waitForDelayedList()
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil, "a changed identity cannot restore the previous list")
        try fixture.releaseDelayedList()
        await identityLoad.value

        try await verifyWatchReconnect(workspace, request: identityRequest, fixture: fixture)

        workspace.autoRefresh = false
        try fixture.denyPodList()
        workspace.refresh()
        await workspace.load(identityRequest, revision: workspace.revision)
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil && workspace.listError?.contains("Forbidden") == true,
                  "a permission denial clears the previously visible rows")
        print("PASS resource list snapshots, query coalescing, manual refresh, and connection isolation")
    }

    private static func verifyWatchBurst(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "watch-burst", in: workspace)
        workspace.setKind(.pods)
        _ = workspace.setNamespace(.named("qa"))
        let request = try require(workspace.request, "Watch burst request")
        let source = try require(DesktopWatchSource(request), "Watch burst source")
        let baseline = (0..<5_000).map { pod("pod-\($0)", uid: "uid-\($0)", version: "100", phase: "Pending") }
        try fixture.writePods(baseline, listVersion: "100", includeDetails: false)
        try fixture.writeWatchEvents([["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "101"]]]])
        _ = await workspace.watch(source, revision: workspace.revision)
        try check(workspace.podStatusCounts == [.waiting: 5_000] && workspace.visibleRows.first?.name == "pod-0",
                  "the 5,000-row list has a confirmed, sorted baseline with matching status counts")

        workspace.selection = "uid-700"
        try check(workspace.selectedRow?.name == "pod-700", "locate the selected Pod before the Watch reorders rows")
        workspace.saveScrollOffset(420, for: request)
        var publications = 0
        var publishedDeniedRow = false
        let updates = workspace.$rows.dropFirst().sink { rows in
            publications += 1
            if rows.last?.name == "denied-row" { publishedDeniedRow = true }
        }
        defer { updates.cancel() }
        var events = (0..<220).map { index -> [String: Any] in
            ["type": "MODIFIED", "object": pod("pod-\(index)", uid: "uid-\(index)", version: "\(200 + index)", phase: "Succeeded")]
        }
        events += [
            ["type": "MODIFIED", "object": pod("pod-300", uid: "replacement-300", version: "421", phase: "Pending")],
            ["type": "DELETED", "object": pod("pod-300", uid: "uid-300", version: "422", phase: "Pending")],
            ["type": "DELETED", "object": pod("pod-400", uid: "uid-400", version: "423", phase: "Pending")],
            ["type": "ADDED", "object": pod("pod-400", uid: "replacement-400", version: "424", phase: "Pending")],
            ["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "burst/425"]]],
        ]
        try fixture.writeWatchEvents(events)
        try fixture.delay("watch-after-output")
        let streaming = Task { await workspace.watch(source, revision: workspace.revision) }
        defer { streaming.cancel() }
        try await fixture.waitForGate("watch-after-output")
        try await MaintenanceSmoke.wait { workspace.rows.last?.reference.uid == "replacement-400" }
        try check(publications > 0 && publications < events.count / 4,
                  "a burst publishes a bounded number of list updates before the Watch exits")
        try check(workspace.rows.count == 5_000 && workspace.rows[300].reference.uid == "replacement-300"
                  && workspace.selectedRow?.id == "uid-700" && workspace.scrollOffset(for: request) == 420,
                  "ordered same-name replacement, deletion, selection and scroll position survive a Watch burst")
        let shared = workspace.cachedResources(.pods, in: request.connection, namespace: request.namespace)?.value
        try check(shared?.map(\.reference) == workspace.rows.map(\.reference),
                  "the shared cache uses the same mutations and ordering as the visible list")
        try check(workspace.podStatusCounts == [.completed: 220, .waiting: 4_780],
                  "publishing changed rows invalidates the Pod status presentation")
        workspace.sortOrder = [.init(order: .reverse)]
        try check(workspace.visibleRows.first?.name == "pod-4999", "the cached list honors sort changes")
        workspace.searchMode = .regex
        workspace.search = "^pod-400$"
        try check(workspace.visibleRows.map(\.reference.uid) == ["replacement-400"] &&
                  workspace.visibleResourceCount == 1 && workspace.podStatusCounts == [.waiting: 1],
                  "the cached list honors query changes and shares the filtered count")
        workspace.invertSearch = true
        try check(workspace.visibleResourceCount == 4_999, "search inversion invalidates the cached list")
        try fixture.release("watch-after-output")
        _ = await streaming.value

        let requestsBeforeDenial = try fixture.watchRequestVersions().count
        try fixture.writeWatchEvents([
            ["type": "ADDED", "object": pod("denied-row", uid: "denied", version: "426", phase: "Pending")],
            ["type": "ERROR", "object": ["kind": "Status", "code": 401, "message": "fixture Watch authorization lost"]],
        ])
        let reconnect = await workspace.watch(source, revision: workspace.revision)
        let resumed = Array(try fixture.watchRequestVersions().dropFirst(requestsBeforeDenial))
        try check(resumed == ["burst/425"] && !reconnect && workspace.inventoryAccess.authenticationIssue != nil
                  && workspace.rows.isEmpty && !publishedDeniedRow,
                  "the bookmark resumes the exact cursor and authorization failure discards a pending batch")
        let oversized = (0..<300).map { ["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": "\(500 + $0)"]]] as [String: Any] }
        try fixture.writeWatchEvents(oversized)
        let unread = try source.subscribe(version: "499")
        defer { unread.stop() }
        try await MaintenanceSmoke.wait {
            if case .overflow? = unread.invalidatingFailure { return true }
            return false
        }
        print("PASS Watch burst coalescing, authorization, Pod sort, filters, selection and shared snapshots")
    }

    private static func verifyWatchReconnect(_ workspace: DesktopWorkspace, request: DesktopListRequest, fixture: Fixture) async throws {
        workspace.autoRefresh = true
        let source = try require(DesktopWatchSource(request), "cached Pod Watch source")
        func watch(_ expectedVersions: [String?], reconnect expectedReconnect: Bool = true) async throws {
            let previous = try fixture.watchRequestVersions().count
            let reconnect = await workspace.watch(source, revision: workspace.revision)
            let versions = Array(try fixture.watchRequestVersions().dropFirst(previous))
            try check(versions == expectedVersions && reconnect == expectedReconnect,
                      "Watch request versions were \(versions), expected \(expectedVersions), reconnect was \(reconnect)")
        }

        try fixture.writePods([pod("cached", uid: "cache-pod", version: "3", phase: "Running")], listVersion: "30")
        let changed = pod("cached", uid: "cache-pod", version: "31", phase: "Pending")
        try fixture.writeWatchEvents([["type": "MODIFIED", "object": changed]])
        try await watch([nil, "30"])
        try check(workspace.rows.first?.resourceVersion == "31", "Watch applies the change after the initial LIST")

        let updatedAt = workspace.updatedAt
        let bookmark = "bookmark/+=34"
        try fixture.writeWatchEvents([["type": "BOOKMARK", "object": ["metadata": ["resourceVersion": bookmark]]]])
        try await watch(["31"])
        try check(workspace.rows.first?.resourceVersion == "31" && workspace.updatedAt == updatedAt,
                  "bookmarks advance the Watch version without changing the list or its timestamp")

        try fixture.writeWatchEvents([], trailing: #"{"type":"MODIFIED","object": "#)
        try fixture.setWatchError("error: unexpected EOF")
        try await watch([bookmark])
        let bookmarkPath = try require(fixture.watchRequests().last, "bookmark Watch URL")
        try check(bookmarkPath.contains("%2B") && workspace.rows.first?.resourceVersion == "31",
                  "transport errors keep the last valid version and encode opaque tokens")

        try fixture.setWatchError(nil)
        try fixture.writeWatchEvents([["type": "ERROR", "object": ["kind": "Status", "code": 410, "message": "fixture version unavailable"]]])
        try await watch([bookmark])
        try check(workspace.showingListSnapshot, "an expired Watch marks its current rows unverified")
        try fixture.writeWatchEvents([])
        try fixture.writePods([pod("fresh", uid: "cache-pod-new", version: "40", phase: "Running")], listVersion: "40")
        try await watch([nil, "40"])
        try check(workspace.rows.map(\.name) == ["fresh"] && !workspace.showingListSnapshot,
                  "a structured 410 replaces the stale list with the new snapshot")

        try fixture.setWatchError("Error from server (Gone): fixture request rejected before streaming")
        try await watch(["40"])
        try fixture.setWatchError(nil)
        try fixture.writePods([pod("fresh", uid: "cache-pod-new", version: "41", phase: "Running")], listVersion: "41")
        try await watch([nil, "41"])

        try fixture.setWatchError("Error from server (Forbidden): fixture user leof cannot watch pods")
        try await watch(["41"], reconnect: false)
        try fixture.setWatchError(nil)
        try fixture.writePods([pod("fresh", uid: "cache-pod-new", version: "42", phase: "Running")], listVersion: "42")
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.rows.first?.resourceVersion == "42", "polling still succeeds when Watch permission is denied")
        try await watch([], reconnect: false)

        try fixture.writePods([pod("fresh", uid: "cache-pod-new", version: "50", phase: "Running")], listVersion: "50")
        workspace.refresh()
        try await watch([nil, "50"])
        try check(workspace.rows.first?.resourceVersion == "50", "manual refresh fetches a new list even when the Watch version is valid")

        workspace.applyLabels("tier=other-watch")
        let otherRequest = try require(workspace.request, "different Watch selector")
        let otherSource = try require(DesktopWatchSource(otherRequest), "different Watch source")
        try fixture.writePods([], listVersion: "51")
        let previous = try fixture.watchRequestVersions().count
        _ = await workspace.watch(otherSource, revision: workspace.revision)
        let otherVersions = Array(try fixture.watchRequestVersions().dropFirst(previous))
        try check(otherVersions == [nil, "51"] && workspace.rows.isEmpty, "a different query starts from its own LIST version")
        workspace.applyLabels(request.selector)
        try fixture.writePods([pod("fresh", uid: "cache-pod-new", version: "52", phase: "Running")], listVersion: "52")
        await workspace.load(request, revision: workspace.revision)
        print("PASS Watch event and bookmark resume, transport disconnects, 410 relists, polling fallback, and forced refresh")
    }

    private static func verifyRefreshPresentation(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "refresh-presentation", in: workspace)
        workspace.autoRefresh = false
        workspace.setKind(.pods)
        workspace.applyLabels("")
        _ = workspace.setNamespace(.named("qa"))
        let request = try require(workspace.request, "empty list request")
        workspace.openCommandHistory()
        try check(workspace.activeListRequest == nil && workspace.request == request,
                  "history pauses list reads while preserving the workspace scope")
        workspace.closeCommandHistory()
        try check(workspace.activeListRequest == request, "closing history resumes the original list")
        workspace.showSessions(.activity)
        workspace.openCommandHistory()
        try check(workspace.visibleSessionTab == nil, "history hides an existing console")
        workspace.toggleSessions()
        try check(workspace.visibleSessionTab == .activity && !workspace.showingCommandHistory,
                  "the toolbar restores the console hidden by history in one click")
        workspace.openCommandHistory()
        workspace.showSessions(.forwards)
        try check(workspace.visibleSessionTab == .forwards && !workspace.showingCommandHistory,
                  "an explicit console destination takes precedence over history")
        workspace.hideSessions()
        workspace.windowMinimized = true
        try check(workspace.activeListRequest == nil, "minimized workbenches pause background list and metric reads")
        workspace.windowMinimized = false
        try check(workspace.activeListRequest == request && !workspace.autoRefresh,
                  "restoring a window preserves manual refresh mode")
        print("PASS hidden list refresh suspension, scope and manual refresh preference")
        try fixture.writePods([])
        await workspace.load(request, revision: workspace.revision)
        try fixture.delayNextList()
        let pending = Task { await workspace.load(request, revision: workspace.revision) }
        try await fixture.waitForDelayedList()
        try check(workspace.rows.isEmpty && workspace.loading && !workspace.shouldShowListLoadingPlaceholder,
                  "a verified empty page keeps its empty presentation during background refresh")
        try fixture.releaseDelayedList()
        await pending.value

        let pods = DesktopInventoryAccess.Scope.list(.pods, namespace: request.namespace)
        let services = DesktopInventoryAccess.Scope.list(.services, namespace: request.namespace)
        let both: Set<DesktopInventoryAccess.Scope> = [pods, services]
        let access = workspace.inventoryAccess
        var coverage = DesktopFinderInventoryCoverage()
        let part = DesktopFinderInventoryPart(rows: [], ticket: access.ticket(for: pods))
        coverage.seed(part, for: pods)
        try check(!coverage.covers(both, access: access), "preview fragments cannot confirm a zero-result search")
        coverage.confirm(part, for: pods)
        coverage.confirm(.init(rows: [], ticket: access.ticket(for: services)), for: services)
        coverage.retainAuthorized(in: both, access: access)
        coverage.seed(part, for: pods)
        try check(coverage.parts.count == 2 && coverage.covers(both, access: access),
                  "a partial cache hit cannot replace the prior verified set when Finder refreshes")
        let missing = DesktopResourceSearchHistory.Query(kind: .pods, scope: .init(request.namespace), name: "absent", labels: [])
        let newSearch = DesktopResourceSearchHistory.Query(kind: .pods, scope: .init(request.namespace), name: "just-created", labels: [])
        func presentation(query: DesktopResourceSearchHistory.Query, count: Int = 0, refreshing: Bool) -> DesktopFinderResultPresentation {
            .init(query: query, matchCount: count, hasFullCoverage: coverage.covers(both, access: access), revalidating: refreshing)
        }
        let confirmed = presentation(query: missing, refreshing: false).confirmedEmptyQuery(preserving: nil)
        try check(confirmed == missing && presentation(query: missing, refreshing: true).showsMatchCount(preserving: confirmed),
                  "a previously confirmed empty search keeps its zero result throughout a background refresh")
        let pendingSearch = presentation(query: newSearch, refreshing: true)
        try check(!pendingSearch.showsMatchCount(preserving: confirmed) && pendingSearch.confirmedEmptyQuery(preserving: confirmed) == nil
                  && presentation(query: newSearch, count: 1, refreshing: true).showsMatchCount(preserving: nil),
                  "a changed query waits for a fresh zero result and can immediately show positive matches")
        coverage.fail(services, accessDenied: false)
        try check(both.filter { !coverage.isConfirmed($0, access: access) } == [services],
                  "Finder retries only unconfirmed sources and preserves successful scope coverage")
        try check(coverage.parts.count == 2 && !coverage.covers(both, access: access),
                  "a temporary failure retains results without claiming full coverage")
        try check(!presentation(query: missing, refreshing: false).showsMatchCount(preserving: confirmed),
                  "an incomplete or denied scope cannot continue reporting a confirmed zero result")
        coverage.fail(services, accessDenied: true)
        try check(!coverage.isConfirmed(services, access: access) && coverage.isConfirmed(pods, access: access),
                  "denied scopes remain distinct from authorized empty scopes")
        try check(coverage.parts[services] == nil && coverage.parts[pods] != nil,
                  "losing authorization removes only the matching Finder fragment")
        print("PASS stable verified empty pages and progressive Finder coverage")
    }

    private static func verifyBatchRefreshSelection(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await fixture.changeConnection(to: "batch-refresh-selection", in: workspace)
        workspace.setKind(.jobs)
        let request = try require(workspace.request, "batch refresh request")
        func job(_ name: String, completed: Bool = false) -> [String: Any] {
            let status: [String: Any] = completed ? ["conditions": [["type": "Complete", "status": "True"]]] : ["active": 1]
            return ["apiVersion": "batch/v1", "kind": "Job", "status": status,
                    "metadata": ["name": name, "namespace": "qa", "uid": name]]
        }
        try fixture.writeBatch(plans: [], jobs: [job("first"), job("second"), job("third")])
        await workspace.load(request, revision: workspace.revision)
        workspace.filterBatchStatus(.running)
        workspace.selectBatchRow("second")
        try fixture.writeBatch(plans: [], jobs: [job("first"), job("second", completed: true), job("third")])
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.selection == nil && workspace.firstBatchMatch?.id == "first",
                  "a completed Job leaves the running filter without moving actions to a different Job")

        workspace.selectBatchRow("third")
        let preview = try require(DesktopResourceRow(kind: .pods, object: pod("preview", uid: "pod-uid", version: "1", phase: "Running")),
                                  "Finder preview Pod")
        try check(workspace.inspectFoundResource(preview, in: request.connection, workspaceNamespace: workspace.namespace),
                  "open a Finder preview above the Job selection")
        try fixture.writeBatch(plans: [], jobs: [job("first"), job("second", completed: true), job("third", completed: true)])
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.inspectedResource == preview.reference, "a Job finishing cannot dismiss an independent Finder preview")
        workspace.dismissFoundResource()
        try check(workspace.selection == nil && workspace.visibleRows.map(\.id) == ["first"],
                  "closing Finder rechecks the Job status without selecting a fallback")
        print("PASS filtered Job refresh preserves Finder and never retargets actions")
    }

    private static func verifyPartialBatchReturn(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        var now = ContinuousClock.now
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults),
                                         inventoryNow: { now })
        defer { workspace.close() }
        try await fixture.changeConnection(to: "partial-batch-return", in: workspace)
        workspace.setKind(.jobs)
        let request = try require(workspace.request, "batch return request")
        let plan: [String: Any] = ["apiVersion": "batch/v1", "kind": "CronJob",
                                   "metadata": ["name": "plan", "namespace": "qa", "uid": "plan-uid"],
                                   "spec": ["schedule": "0 2 * * *"]]
        let job: [String: Any] = ["apiVersion": "batch/v1", "kind": "Job",
                                  "metadata": ["name": "run", "namespace": "qa", "uid": "run-uid"]]
        try fixture.writeBatch(plans: [plan], jobs: [job])
        await workspace.load(request, revision: workspace.revision)
        workspace.selectBatchRow("run-uid")
        workspace.saveScrollOffset(176, for: request)
        now = now.advanced(by: .seconds(40))
        try fixture.failJobListTemporarily()
        await workspace.load(request, revision: workspace.revision)
        now = now.advanced(by: .seconds(25))
        workspace.setKind(.pods)
        workspace.setKind(.cronjobs)
        try check(workspace.rows.map(\.id) == ["plan-uid"] && workspace.selection == nil
                  && !workspace.canClampListScrollOffset && workspace.scrollOffset(for: request) == 176,
                  "a partial hot return displays the recent plan without consuming the saved Job selection or viewport")

        try fixture.restoreJobList()
        try fixture.delay("jobs")
        let returning = Task { await workspace.load(request, revision: workspace.revision) }
        try await fixture.waitForGate("jobs")
        try await MaintenanceSmoke.wait { !workspace.showingListSnapshot }
        try check(workspace.selection == nil && !workspace.canClampListScrollOffset,
                  "the first successful partition does not steal the saved selection or clamp the viewport")
        try fixture.release("jobs")
        await returning.value
        try check(workspace.selection == "run-uid" && workspace.canClampListScrollOffset && workspace.scrollOffset(for: request) == 176,
                  "reloading the missing Jobs restores its UID selection and makes the saved offset usable")
    }

    private static func verifyRefreshIntervals(_ workspace: DesktopWorkspace, fixture: Fixture) throws {
        try check(workspace.refreshIntervals[.resourceList] == 12 && workspace.refreshIntervals[.watchReconnect] == 1
                  && workspace.refreshIntervals[.workloadRelations] == 12 && workspace.refreshIntervals[.podMetrics] == 15
                  && workspace.refreshIntervals[.pulse] == 15, "older settings retain existing refresh intervals")
        fixture.model.setDesktopRefreshInterval(24, for: .resourceList)
        fixture.model.setDesktopRefreshInterval(4, for: .watchReconnect)
        workspace.synchronize(with: fixture.model)
        let saved = try EnvironmentFiles(directory: fixture.directory.appendingPathComponent("settings")).load()
        try check(saved.desktopRefreshIntervals == workspace.refreshIntervals && workspace.refreshIntervals[.resourceList] == 24
                  && workspace.refreshIntervals[.watchReconnect] == 4 && workspace.refreshIntervals[.podMetrics] == 15,
                  "independent refresh intervals persist and update an open workspace")
    }

    private static func verifyConnectionChange(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try await fixture.changeConnection(to: "old", in: workspace)
        let oldConnection = try require(workspace.connection, "initial workspace connection")
        let contextScope = oldConnection.environmentScope
        try check(workspace.setNamespace(.named("qa")), "select fixture namespace")
        let owner = DesktopResourceReference(kind: .statefulsets, name: "worker", namespace: "qa", uid: "old-owner")
        try fixture.writePods([pod("web", uid: "old-web", version: "1", phase: "Running", owner: "old-owner")])
        workspace.showPods(for: owner)
        workspace.search = "web"
        workspace.applyLabels("tier=frontend")
        let staleRequest = try require(workspace.request, "scoped list request")
        let staleRevision = workspace.revision
        await workspace.load(staleRequest, revision: staleRevision)
        let oldRow = try require(workspace.rows.first, "owned Pod in the old connection")
        try check(workspace.inspectFoundResource(oldRow, in: oldConnection, workspaceNamespace: workspace.namespace),
                  "open a Finder detail on the old connection")
        workspace.dialogs.terminalAction = .init(preset: .shell, connection: oldConnection, namespace: "qa",
                                         resource: .init(kind: .pod, name: "web"), containers: [])
        try fixture.delayNextList()
        let lateLoad = Task { await workspace.load(staleRequest, revision: staleRevision) }
        defer { lateLoad.cancel() }
        try await fixture.waitForDelayedList()
        try await fixture.changeConnection(to: "new", in: workspace)
        let newConnection = try require(workspace.connection, "replacement workspace connection")
        try check(newConnection != oldConnection && newConnection.environmentScope != contextScope
                  && newConnection.environmentScope.usesSameDefinitions(as: contextScope),
                  "an endpoint replacement preserves definition sources but has a distinct persistence scope")
        try check(workspace.relatedOwner == nil && workspace.request?.owner == nil && workspace.rows.isEmpty
                  && workspace.foundInspection == nil && workspace.dialogs.terminalAction == nil && workspace.revision != staleRevision,
                  "an endpoint replacement clears old connection-derived state")
        try check(workspace.namespace == .named("qa") && workspace.namespaceSource == .manual
                  && workspace.kind == .pods && workspace.search == "web" && workspace.labelSelector == "tier=frontend",
                  "an endpoint replacement keeps user choices")
        try fixture.releaseDelayedList()
        await lateLoad.value
        try check(workspace.rows.isEmpty && workspace.updatedAt == nil,
                  "a response already in flight at the switch cannot update the new connection")
        await workspace.load(staleRequest, revision: staleRevision)
        try check(workspace.rows.isEmpty, "a stale list request cannot repopulate the workspace")

        // Leave a name-only selection pending, then make it available in a different connection.
        workspace.navigate(to: .init(kind: .pods, name: "pending", namespace: "qa", uid: nil))
        try await fixture.changeConnection(to: "third", in: workspace)
        try fixture.writePods([pod("pending", uid: "third-pending", version: "1", phase: "Running")])
        let request = try require(workspace.request, "third endpoint list request")
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.rows.map(\.name) == ["pending"] && workspace.selection == nil && workspace.navigationIssue == nil,
                  "pending selection from the old endpoint cannot select a same-name resource in the new endpoint")
    }

    private static func verifyScopeAppearance(_ workspace: DesktopWorkspace, fixture: Fixture) throws {
        let model = fixture.model
        let context = try require(model.activeContext, "active context for appearance settings")
        let scope = try require(workspace.connection, "connected appearance scope").environmentScope
        let otherKubeconfig = DesktopContextKey(context, kubeconfig: "/other/kubeconfig")
        let files = EnvironmentFiles(directory: fixture.directory.appendingPathComponent("settings"))
        let oldPreferences = try files.load()
        try check(oldPreferences.contextAppearance(in: scope).isEmpty, "unconfigured scopes have neutral styling")

        let contextAppearance = DesktopScopeAppearance(color: .green, icon: .flask)
        try check(model.saveContextSettings(displayName: nil, readOnly: nil, appearance: contextAppearance, for: scope),
                  "save context color and symbol")
        try check(model.saveNamespaceSettings(displayName: "Payments", appearance: .init(color: .red),
                                              for: "payments", in: scope), "save namespace color independently")
        try check(model.saveNamespaceSettings(displayName: nil, appearance: .init(icon: .warning),
                                              for: "protected", in: scope), "save namespace icon independently")
        let saved = try files.load()
        try check(saved.namespaceAppearance(for: nil, in: scope) == contextAppearance,
                  "all namespaces use the context appearance")
        try check(saved.namespaceAppearance(for: "qa", in: scope) == contextAppearance,
                  "a namespace without an override inherits both properties")
        try check(saved.namespaceAppearance(for: "payments", in: scope) == .init(color: .red, icon: .flask)
                  && saved.namespaceAppearance(for: "protected", in: scope) == .init(color: .green, icon: .warning),
                  "namespace colors and icons can override separate properties")
        try check(saved.namespaceAlias(for: "payments", in: scope) == "Payments"
                  && saved.namespaceAppearance(for: "payments", in: otherKubeconfig).isEmpty,
                  "appearance round trips with aliases and respects the kubeconfig scope")

        let savedJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))
        var legacyJSON = try require(savedJSON as? [String: Any], "saved preferences object")
        legacyJSON["scopeGlowIntensity"] = 65
        legacyJSON["scopeGlowEnabled"] = true
        let legacy = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        try check(legacy.contextAppearance(in: scope) == contextAppearance
                  && legacy.namespaceAppearance(for: "payments", in: scope) == .init(color: .red, icon: .flask)
                  && legacy.namespaceAlias(for: "payments", in: scope) == "Payments",
                  "legacy glow settings decode without affecting appearance or aliases")

        var edited = DesktopScopeAppearance(color: .red, icon: .warning)
        edited.color = nil
        try check(model.saveNamespaceSettings(displayName: nil, appearance: edited, for: "protected", in: scope)
                  && model.preferences.namespaceAppearance(for: "protected", in: scope) == .init(color: .green, icon: .warning),
                  "restoring only color preserves the explicit icon")
        edited = .init(color: .red, icon: .warning)
        edited.icon = nil
        try check(model.saveNamespaceSettings(displayName: nil, appearance: edited, for: "protected", in: scope)
                  && model.preferences.namespaceAppearance(for: "protected", in: scope) == .init(color: .red, icon: .flask),
                  "restoring only the icon preserves the explicit color")

        try check(model.saveNamespaceSettings(displayName: nil, appearance: .init(), for: "payments", in: scope),
                  "clearing namespace styling restores inheritance")
        try check(model.preferences.namespaceAppearance(for: "payments", in: scope) == contextAppearance
                  && model.preferences.namespaceAlias(for: "payments", in: scope) == "Payments"
                  && !model.preferences.styledNamespaceNames(in: scope).contains("payments"),
                  "clearing styling preserves the display name and removes the explicit override")
        try check(!model.saveContextSettings(displayName: "Unsaved", readOnly: nil, defaultNamespace: .set("bad_name"),
                                             namespaceChanges: ["payments": .init(displayName: "Unsaved")], for: scope)
                  && model.preferences.namespaceAlias(for: "payments", in: scope) == "Payments"
                  && model.preferences.contextAlias(for: scope) != "Unsaved",
                  "an invalid default namespace cannot partially save the environment draft")
        let workbenchDefault = model.preferences.workspaceNamespace(for: context, scope: scope)
        let preview = model.preferences.workspaceNamespace(for: context, scope: scope,
                                                          defaultUpdate: .set("payments"))
        try check(preview.name == "payments" && preview.source == .environment
                  && model.preferences.workspaceNamespace(for: context, scope: scope).name == workbenchDefault.name,
                  "preview resolves a staged default without changing live preferences")
        try check(model.saveContextSettings(displayName: "Production", readOnly: nil, appearance: contextAppearance,
                                            defaultNamespace: .set("payments"), namespaceChanges: [
                                                "payments": .init(displayName: "Payments Core", appearance: .init(icon: .code)),
                                                "manual": .init(includeInSettings: true)
                                            ], for: scope), "save the combined environment draft")
        let combined = try files.load()
        try check(combined.contextAlias(for: scope) == "Production"
                  && combined.workspaceNamespace(for: context, scope: scope).name == "payments"
                  && combined.namespaceAlias(for: "payments", in: scope) == "Payments Core"
                  && combined.namespaceAppearance(for: "payments", in: scope) == .init(color: .green, icon: .code)
                  && combined.contextSettings?[scope]?.configuredNamespaces == ["manual"],
                  "environment, default, and manual namespace settings persist together")
        try check(model.saveNamespaceSettings(displayName: nil, appearance: .init(icon: .warning), for: "payments", in: scope),
                  "another window can update the namespace icon while a color is staged")
        try check(model.saveContextSettings(displayName: nil, readOnly: nil, namespaceChanges: [
            "payments": .init(appearance: .init(color: .blue, icon: .code), originalAppearance: .init(icon: .code))
        ], for: scope) && model.preferences.namespaceAppearance(for: "payments", in: scope) == .init(color: .blue, icon: .warning),
                  "saving a staged color preserves an independent icon update")
        try check(model.saveContextSettings(displayName: "", readOnly: nil, defaultNamespace: .set(nil), for: scope),
                  "clear explicit environment defaults for subsequent workspace checks")
        print("PASS environment scope styling, Namespace inheritance, and legacy preferences")
    }

    private static func verifyInspections(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        let connection = try require(workspace.connection, "inspection connection")
        let web = DesktopResourceReference(kind: .pods, name: "web", namespace: "qa", uid: "fixture-web")
        let side = DesktopResourceReference(kind: .pods, name: "side", namespace: "qa", uid: nil)
        try fixture.writePods([pod("web", uid: "fixture-web", version: "1", phase: "Pending"),
                               pod("side", uid: "fixture-side", version: "1", phase: "Pending")])
        let original = try await DesktopResourceReader.row(web, in: connection)
        try check(workspace.inspectFoundResource(original, in: connection, workspaceNamespace: .named("qa")), "open fixture Finder detail")
        let finder = try require(workspace.foundInspection, "Finder inspection")
        let before = workspace.revision
        workspace.refresh()
        try fixture.writePods([pod("web", uid: "fixture-web", version: "2", phase: "Running"),
                               pod("side", uid: "fixture-side", version: "1", phase: "Pending")])
        await workspace.loadInspection(finder, from: .finder, revision: before)
        try check(workspace.foundResource?.resourceVersion == "1", "a superseded revision cannot refresh the Finder detail")
        await workspace.loadInspection(finder, from: .finder, revision: workspace.revision)
        try check(workspace.foundInspection?.id == finder.id && workspace.foundResource?.resourceVersion == "2"
                  && workspace.foundResource?.status == "Running", "manual refresh updates the Finder detail in place")
        let found = try require(workspace.foundResource, "refreshed Finder Pod")
        try check(workspace.canOpenLog(found), "Finder offers logs for a live Pod in the current namespace")

        workspace.inspectRelation(side, from: web, in: connection)
        let relation = try require(workspace.relationInspection, "relation inspection")
        await workspace.loadInspection(relation, from: .relation, revision: workspace.revision)
        try check(workspace.relationInspection?.target.uid == "fixture-side", "a resolved relation pins the returned UID")
        workspace.refresh()
        try fixture.writePods([pod("web", uid: "fixture-web", version: "2", phase: "Running"),
                               pod("side", uid: "fixture-side", version: "2", phase: "Running")])
        await workspace.loadInspection(relation, from: .relation, revision: workspace.revision)
        try check(workspace.relationInspection?.id == relation.id && workspace.relationInspection?.row?.resourceVersion == "2"
                  && workspace.relationInspection?.row?.status == "Running" && workspace.relationBackTarget == web,
                  "manual refresh updates a relation's row while preserving navigation")
        workspace.refresh()
        try fixture.writePods([pod("web", uid: "fixture-web", version: "2", phase: "Running"),
                               pod("side", uid: "replacement-side", version: "3", phase: "Running")])
        await workspace.loadInspection(relation, from: .relation, revision: workspace.revision)
        try check(workspace.relationInspection?.row == nil && workspace.relationInspection?.target.uid == "fixture-side"
                  && workspace.relationInspection?.issue == ResourceMutationFailure.targetChanged.localizedDescription,
                  "a same-name replacement should show an identity error and retain the original relation target")
        workspace.navigateBackInInspector()
        try check(workspace.relationInspection == nil && workspace.foundInspection?.id == finder.id,
                  "returning from an error retains the preceding Finder detail")

        try check(workspace.setNamespace(.named("other")), "select another workspace namespace")
        try check(workspace.inspectFoundResource(found, in: connection, workspaceNamespace: .named("other"))
                  && !workspace.canOpenLog(found) && workspace.canLocateFoundResource(found, in: connection),
                  "out-of-scope Finder Pods offer location before logs")
        workspace.locateFoundResource(found, in: connection)
        let request = try require(workspace.request, "located Finder Pod list request")
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.namespace == .named("qa") && workspace.selectedRow?.reference == web && workspace.canOpenLog(found),
                  "location selects the matching Pod UID and allows logs in its namespace")

        let detailError = fixture.directory.appendingPathComponent("pod-detail-error")
        try Data("Error from server (Forbidden): fixture detail denied".utf8).write(to: detailError)
        workspace.inspectRelation(side, from: web, in: connection)
        let denied = try require(workspace.relationInspection, "denied relation inspection")
        await workspace.loadInspection(denied, from: .relation, revision: workspace.revision)
        try check(workspace.relationInspection?.issue != nil && workspace.selectedRow?.reference == web
                  && workspace.inventoryAccess.authenticationIssue == nil, "a detail 403 preserves the independently authorized list")

        try Data("Error from server (Unauthorized): fixture identity expired".utf8).write(to: detailError)
        workspace.retryInspection(from: .relation)
        let retried = try require(workspace.relationInspection, "retried relation inspection")
        await workspace.loadInspection(retried, from: .relation, revision: workspace.revision)
        try check(workspace.inventoryAccess.authenticationIssue != nil && workspace.rows.isEmpty
                  && workspace.relationInspection == nil, "a detail 401 clears the relation and all stale inventory")

        workspace.refresh()
        await workspace.load(request, revision: workspace.revision)
        let restored = try require(workspace.rows.first(where: { $0.reference == web }), "reauthorized Pod")
        workspace.openXRay(restored)
        let xray = try require(workspace.xrayRequest, "X-Ray inspection")
        workspace.inspectXRay(side, request: xray)
        await workspace.loadXRaySelection(side, request: xray)
        try check(workspace.inventoryAccess.authenticationIssue != nil && workspace.rows.isEmpty
                  && workspace.xrayRequest == nil, "an X-Ray detail 401 also clears stale inventory")
        try FileManager.default.removeItem(at: detailError)
        workspace.refresh()
        await workspace.load(request, revision: workspace.revision)
    }

    private static func verifyConfigurationVersions(in connection: DesktopConnection) throws {
        let request = DesktopListRequest(connection: connection, namespace: .named("qa"), kind: .configmaps, selector: "", owner: nil)
        let source = try require(DesktopWatchSource(request), "ConfigMap Watch source")
        func row(version: String) throws -> DesktopResourceRow {
            let response = try JSONSerialization.data(withJSONObject: ["type": "MODIFIED", "object": [
                "apiVersion": "v1", "kind": "ConfigMap", "metadata": [
                    "name": "web-config", "namespace": "qa", "uid": "fixture-config", "resourceVersion": version,
                ],
            ]])
            guard case .upsert(let row) = try source.event(response).change else { throw Failure(message: "expected ConfigMap upsert") }
            return row
        }
        let old = try row(version: "20")
        let new = try row(version: "21")
        try check(old.reference == new.reference && DesktopInspectorTab.data.configurationVersion(for: old) == "20"
                  && DesktopInspectorTab.data.configurationVersion(for: new) == "21"
                  && DesktopInspectorTab.metadata.configurationVersion(for: new) == nil,
                  "a same-UID Watch update invalidates the configuration data request by version")
        let secret = try require(DesktopResourceRow.decode(Data("fixture-secret\tqa\ttls\tOpaque\t2026-11-26T00:00:00Z\t15\towner=fixture\n".utf8),
                                                           kind: .secrets).first, "Secret metadata row")
        try check(DesktopInspectorTab.data.configurationVersion(for: secret) == "15" && secret.labels == ["owner": "fixture"]
                  && secret.configurationKeyCount == nil,
                  "legacy Secret metadata preserves version and labels with an unknown key count")
    }

    private static func verifyConfigurationCreation(in root: URL) async throws {
        let directory = root.appendingPathComponent("desktop-configuration-creation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let executable = directory.appendingPathComponent("kubectl")
        try FileManager.default.copyItem(at: root.appendingPathComponent("kubectl-p3.py"), to: executable)
        let kubeconfig = directory.appendingPathComponent("kubeconfig")
        try Data("""
            apiVersion: v1
            kind: Config
            current-context: dev-fixture
            contexts:
            - name: dev-fixture
              context: {cluster: dev-fixture, user: test, namespace: qa}
            clusters:
            - name: dev-fixture
              cluster: {server: "https://configuration.example.invalid"}
            users:
            - name: test
              user: {token: fixture-only}
            """.utf8).write(to: kubeconfig)
        let files = EnvironmentFiles(directory: directory.appendingPathComponent("settings"))
        var preferences = Preferences()
        preferences.contextName = "dev-fixture"
        preferences.kubectlExecutable = executable.path
        preferences.kubeconfig = kubeconfig.path
        try files.save(preferences)
        let model = WorkbenchModel(files: files)
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: DesktopBetaPreferences())
        defer { workspace.close() }
        let changes = workspace.maintenance.workloadChanged.sink { workspace.resourceDidChange($0) }
        defer { changes.cancel() }
        await model.refresh()
        let context = try require(model.activeContext, "configuration creation context")
        try check(model.saveContextSettings(displayName: nil, readOnly: nil, namespaceChanges: [
            "qa": .init(includeInSettings: true), "ops": .init(includeInSettings: true)
        ], for: model.contextScope(for: context)), "configuration creation namespaces")
        workspace.synchronize(with: model)
        workspace.setKind(.configmaps)
        try check(workspace.setNamespace(.all), "show both configured namespaces")

        func create(_ kind: DesktopResourceKind, name: String, namespace: String, type: String = "Opaque",
                    entries: [ConfigurationEntry]) async throws {
            workspace.setKind(kind)
            let request = try require(workspace.request, "configuration inventory request")
            await workspace.load(request, revision: workspace.revision)
            workspace.search = type == "Opaque" && kind == .secrets ? name : "hides-created-resource"
            let previousSearch = workspace.search
            workspace.presentConfigurationCreation()
            let edit = try require(workspace.dialogs.configurationEdit, "desktop creation sheet")
            try check(edit.creationKind == kind && workspace.configurationIsCurrent(edit), "creation sheet is bound to the current resource kind")
            let scope = try require(model.lookupScope(for: context, namespace: namespace), "creation namespace")
            let resource = KubernetesResource(kind: try require(kind.configurationKind, "configuration kind"), name: name)
            let draft = KubernetesConfiguration.newDraft(for: resource, in: scope)
            let review = try draft.review(entries, operation: .create, secretType: type)
            let result = try await model.saveConfiguration(kind == .secrets ? review.hidingSecretValues() : review,
                                                           resource: resource, in: scope, validate: { workspace.configurationIsCurrent(edit) })
            let retrieved = try await model.loadConfiguration(resource, in: scope, validate: { workspace.configurationIsCurrent(edit) })
            try check(retrieved.metadata.uid == result.metadata.uid && retrieved.data == result.data && retrieved.binaryData == result.binaryData,
                      "Configuration read preserves the API response, including large escaped values")
            let target = DesktopResourceReference(kind: kind, name: name, namespace: namespace, uid: result.metadata.uid)
            let revision = workspace.revision
            workspace.completeConfiguration(edit, reference: target, key: entries.first?.configurationKey,
                                            createdTLS: type == ConfigurationTLSMaterial.type)
            try check(workspace.revision == revision + 1 && workspace.dialogs.configurationEdit == nil && workspace.request == request,
                      "creation triggers a refresh in the same namespace scope")
            await workspace.load(request, revision: workspace.revision)
            try check(workspace.selectedRow?.reference == target && workspace.inspectorTab == .data
                      && workspace.selectedRow?.configurationKeyCount == entries.count,
                      "fresh inventory automatically selects the created UID and shows its key count")
            try check(workspace.search == (previousSearch == name ? name : "")
                      && workspace.dialogs.configurationCreationMessage?.contains(name) == true,
                      "creation preserves matching search and clears search hiding the new entry")
            if kind == .secrets { try check(workspace.selectedRow?.status == type, "preserve the created Secret type") }
        }

        try await create(.configmaps, name: "config", namespace: "ops", entries: [
            .init(section: .data, format: .text, key: "app.yaml", value: "port: 80\nlog: warn"),
            .init(section: .binaryData, format: .base64, key: "icon", value: "AA==")
        ])
        try check(workspace.rows.contains { $0.name == "config" && $0.namespace == "qa" && $0.configurationKeyCount == 0 },
                  "the same name in another namespace retains its own zero count")
        try await create(.configmaps, name: "escaped-config", namespace: "ops", entries: [
            .init(section: .data, format: .text, key: "document.html", value: String(repeating: "<", count: 400 * 1024))
        ])
        try await create(.secrets, name: "credentials", namespace: "qa", entries: [
            .init(section: .data, format: .text, key: "token", value: "synthetic-test-value")
        ])
        try await verifyOpaqueSecretSaving(workspace, model: model, context: context, directory: directory)
        let certificateURL = directory.appendingPathComponent("ingress.crt")
        let keyURL = directory.appendingPathComponent("ingress.key")
        let generated = try await CommandRunner.runInMemory(.init(executable: "/usr/bin/openssl", arguments: [
            "req", "-new", "-x509", "-nodes", "-subj", "/CN=localhost", "-days", "1",
            "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-keyout", keyURL.path, "-out", certificateURL.path
        ], environment: [:]))
        try check(generated.succeeded, "generate a fixture TLS certificate and key")
        let certificate = try Data(contentsOf: certificateURL)
        let key = try Data(contentsOf: keyURL)
        try await ConfigurationTLSMaterial.validate(certificate: certificate, key: key)
        try await create(.secrets, name: "ingress-tls", namespace: "ops", type: ConfigurationTLSMaterial.type, entries: [
            .init(section: .data, format: .base64, key: "tls.crt", value: certificate.base64EncodedString()),
            .init(section: .data, format: .base64, key: "tls.key", value: key.base64EncodedString())
        ])
        print("PASS desktop ConfigMap, Opaque Secret, and TLS Secret create, refresh, select by UID and count keys")
    }

    private static func verifyOpaqueSecretSaving(_ workspace: DesktopWorkspace, model: WorkbenchModel,
                                                 context: KubernetesContext, directory: URL) async throws {
        let row = try require(workspace.selectedRow, "Opaque Secret row after creation")
        workspace.presentConfiguration(row, action: .addKey)
        let edit = try require(workspace.dialogs.configurationEdit, "Opaque Secret edit scope")
        let scope = try require(model.lookupScope(for: context, namespace: row.namespace), "Opaque Secret namespace")
        let resource = KubernetesResource(kind: .secret, name: row.name)
        let isCurrent = { workspace.configurationIsCurrent(edit) }
        let control = directory.appendingPathComponent("p3-control.json")
        defer {
            workspace.dialogs.configurationEdit = nil
            try? FileManager.default.removeItem(at: control)
        }

        func save(_ review: ConfigurationReview) async throws -> KubernetesConfiguration {
            try await model.saveConfiguration(review.hidingSecretValues(), resource: resource, in: scope, validate: isCurrent)
        }

        func expectFailure(_ review: ConfigurationReview, _ expected: ConfigurationFailure) async throws {
            do {
                _ = try await save(review)
                throw Failure(message: "Expected Secret save to fail with \(expected.localizedDescription)")
            } catch let actual as ConfigurationFailure {
                try check(actual.localizedDescription == expected.localizedDescription, "Secret save reports the specific failure category")
            }
        }

        try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
        for (rejection, expected) in [("connection", ConfigurationFailure.connection),
                                      ("authentication", .authentication), ("permission", .permission)] {
            try JSONEncoder().encode(["configuration_can_i_rejection": rejection]).write(to: control)
            do {
                try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
                throw Failure(message: "Expected Secret permission check to fail")
            } catch let actual as ConfigurationFailure {
                try check(actual.localizedDescription == expected.localizedDescription,
                          "Secret permission checks distinguish CLI and authorization failures")
            }
        }
        try FileManager.default.removeItem(at: control)
        let first = try await model.loadConfiguration(resource, in: scope, validate: isCurrent)
        let extra = ConfigurationEntry(section: .data, format: .text, key: "extra", value: "synthetic-extra")
        let added = try await save(first.reviewEntry(extra, replacing: nil))
        try check(added.data?[extra.key] == Data(extra.value.utf8).base64EncodedString() && added.data?["token"] == first.data?["token"],
                  "Secret add round-trips the new value and retains the other key")

        var draft = added.entries
        let tokenIndex = try require(draft.firstIndex { $0.key == "token" }, "existing token key")
        draft[tokenIndex].value = "synthetic-replacement"
        let modified = try await save(added.review(draft))
        let stale = try added.reviewRemoving(extra.configurationKey)
        try await expectFailure(stale, .conflict)
        let afterConflict = try await model.loadConfiguration(resource, in: scope, validate: isCurrent)
        try check(afterConflict.data == modified.data && afterConflict.metadata.resourceVersion == modified.metadata.resourceVersion,
                  "An ambiguous stale rejection leaves Secret data and version intact")

        let removal = try modified.reviewRemoving(extra.configurationKey)
        for (rejection, expected) in [("ambiguous", ConfigurationFailure.write), ("authentication", .authentication),
                                      ("admission", .admissionDenied), ("immutable", .immutable),
                                      ("connection", .connection), ("input", .patchInput), ("parse", .patchInput),
                                      ("invalid", .invalidResource)] {
            try JSONEncoder().encode(["configuration_patch_rejection": rejection]).write(to: control)
            try await expectFailure(removal, expected)
        }
        try FileManager.default.removeItem(at: control)
        let removed = try await save(removal)
        try check(removed.data == ["token": Data("synthetic-replacement".utf8).base64EncodedString()],
                  "A fresh Secret removal deletes only the reviewed key")

        let log = try String(contentsOf: directory.appendingPathComponent("p3-audit.jsonl"), encoding: .utf8)
        let metadataRequests = log.split(separator: "\n").filter { $0.contains("configuration-metadata") }
        try check(metadataRequests.count == 2, "Only generic patch rejections trigger identity-only reads")
        print("PASS Opaque Secret key saves and stale, admission, authentication, and immutable rejection handling")
    }

    private static func verifyBatchWorkloads(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try fixture.configureNamespaces(["qa", "ops"], in: workspace)
        let connection = try require(workspace.connection, "batch workspace connection")
        let plan: ([String: Any]) -> [String: Any] = { metadata in
            ["apiVersion": "batch/v1", "kind": "CronJob", "metadata": metadata,
             "spec": ["schedule": "0 2 * * *", "suspend": metadata["namespace"] as? String == "qa"]]
        }
        func job(_ name: String, owner: String? = nil, controller: Bool = true, status: [String: Any]) -> [String: Any] {
            var metadata: [String: Any] = ["name": name, "namespace": "qa", "uid": name]
            if let owner {
                metadata["ownerReferences"] = [["kind": "CronJob", "apiVersion": "batch/v1", "name": "nightly",
                                                "uid": owner, "controller": controller]]
            }
            return ["apiVersion": "batch/v1", "kind": "Job", "metadata": metadata, "spec": ["completions": 2], "status": status]
        }
        try fixture.writeBatch(plans: [plan(["name": "nightly", "namespace": "qa", "uid": "qa-plan"]),
                                       plan(["name": "nightly", "namespace": "ops", "uid": "ops-plan"])], jobs: [
            job("failed-run", owner: "qa-plan", status: ["failed": 3, "conditions": [["type": "Failed", "status": "True",
                "reason": "BackoffLimitExceeded", "message": "CreateCluster returned CLUSTER_ALREADY_EXISTS",
                "lastTransitionTime": "2026-11-26T02:02:00Z"]]]),
            job("active-run", owner: "qa-plan", status: ["active": 1]),
            job("previous-owner", owner: "old-uid", status: [:]),
            job("wrong-namespace", owner: "ops-plan", status: [:]),
            job("uncontrolled", owner: "qa-plan", controller: false, status: [:]),
            job("completed", status: ["failed": 2, "succeeded": 2, "conditions": [["type": "Complete", "status": "True"]]])
        ])
        try check(workspace.setNamespace(.all), "select all batch namespaces")
        workspace.setKind(.jobs)
        let request = try require(workspace.request, "combined batch request")
        try check(workspace.isBatchPage && request.includesBatchResources && DesktopWatchSource(request) == nil,
                  "Job navigation uses the combined snapshot page")
        await workspace.load(request, revision: workspace.revision)
        let outline = workspace.batchOutline
        try check(outline.plans.count == 2 && outline.plans.first(where: { $0.id == "ops-plan" })?.runs.isEmpty == true
                  && outline.ungrouped.map(\.id) == ["previous-owner", "wrong-namespace"]
                  && outline.standalone.map(\.id) == ["completed", "uncontrolled"]
                  && outline.standalone.first?.batchStatus == .succeeded,
                  "group by controller UID and namespace and distinguish failed Pods from a failed Job")

        let originalOrder = workspace.sortOrder
        workspace.sortOrder = [.init(order: .reverse)]
        try check(workspace.batchOutline.standalone.map(\.id) == ["uncontrolled", "completed"], "re-sort cached Jobs")
        workspace.sortOrder = originalOrder
        workspace.search = "failed-run"
        try check(workspace.batchStatusCounts == [.failed: 1] && workspace.visibleResourceCount == 1
                  && workspace.batchOutline.matchingIDs == ["failed-run"], "search excludes grouping-only parents from counts and marks")
        workspace.search = ""
        workspace.filterBatchStatus(.failed)
        try check(workspace.batchStatusCounts[.running] == 1 && workspace.visibleResourceCount == 1,
                  "status counts include other statuses after clearing search")
        try check(workspace.selection == nil, "a Job status filter does not select a run")
        workspace.selectBatchRow(workspace.firstBatchMatch?.id)
        let failed = try require(workspace.selectedRow, "selected failure")
        try check(DesktopBatchTroubleshooting.job(reason: failed.jobRun?.failureReason, message: failed.jobRun?.failureMessage) == .clusterAlreadyExists,
                  "a cluster conflict in the Job message takes precedence over the generic retry advice")
        try check(workspace.visibleRows.map(\.id) == ["qa-plan", "failed-run"] && workspace.visibleResourceCount == 1
                  && failed.jobRun?.failureReason == "BackoffLimitExceeded" && failed.jobRun?.finished != nil,
                  "the failure filter expands the owning plan and Return selects the failed execution")
        workspace.setBatchMode(true)
        let parentRow = try require(workspace.visibleRows.first { $0.id == "qa-plan" }, "parent grouping row")
        workspace.mark(parentRow, enabled: true)
        workspace.selectBatchRow(parentRow.id)
        try check(!workspace.markBatchSelection(throughRange: false) && workspace.batchMarks.isEmpty,
                  "a nonmatching parent cannot be marked by click or Space")
        workspace.selectBatchRow(failed.id)
        workspace.markVisibleBatchRows()
        try check(workspace.batchMarks == [failed.id] && workspace.batchSelection.excludedParentCount == 1,
                  "mark visible targets the matched Job, not its CronJob heading")
        workspace.presentBatch(.delete)
        let preview = try require(workspace.dialogs.batchRequest, "failed Job batch preview")
        try check(preview.resources == [failed.reference] && preview.excludedParentCount == 1,
                  "only the failed Job is offered for deletion")
        workspace.toggleBatchPlan("qa-plan")
        try check(workspace.dialogs.batchRequest?.resources == [failed.reference] && workspace.batchSelection.visibleCount == 0,
                  "the preview is frozen even when the visible selection changes")
        workspace.dialogs.batchRequest = nil
        workspace.clearBatchMarks()
        workspace.markVisibleBatchRows()
        workspace.presentBatch(.delete)
        try check(workspace.batchMarks.isEmpty && workspace.dialogs.batchRequest == nil,
                  "a collapsed matching Job never leaves its parent as the sole delete candidate")
        workspace.setBatchMode(false)
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.visibleRows.map(\.id) == ["qa-plan"] && workspace.selectedRow?.id == failed.id,
                  "refresh preserves the filter, disclosure and inspector selection")
        let parent = try require(failed.cronJobOwner, "failed Job parent")
        let history = try await DesktopResourceRelations.cronJobRunHistory(for: parent, in: connection)
        try check(Set(history.runs.map(\.id)) == ["active-run", "failed-run"],
                  "CronJob history includes only Jobs it controls")
        try check(history.succeededCount == 0 && history.failedCount == 1
                  && workspace.batchRunHistory(for: parent, in: connection)?.failedCount == 1,
                  "retention counts include only finished owned Jobs and use the complete inventory")
        try check(Set(workspace.batchRuns(for: parent, in: connection)?.map(\.id) ?? []) == ["active-run", "failed-run"],
                  "the list and inspector share complete owned Job history even when a status filter hides one run")
        workspace.inspectBatchRelation(parent, from: failed.reference, in: connection)
        try check(workspace.selection == "qa-plan" && workspace.batchStatusFilters == [.failed] && workspace.relationInspection == nil,
                  "parent navigation updates the list and inspector together")
        let run = try require(workspace.batchRuns(for: parent, in: connection)?.first { $0.id == "active-run" }, "related active Job")
        workspace.inspectBatchRelation(run.reference, from: parent, in: connection)
        try check(workspace.selection == run.id && workspace.batchStatusFilters.isEmpty,
                  "opening a filtered-out execution clears the status filter and reveals the Job")
        workspace.filterBatchStatus(.paused)
        try check(workspace.visibleRows.map(\.id) == ["qa-plan"] && workspace.selection == nil,
                  "a schedule filter clears the hidden Job without selecting its parent")
        workspace.selectBatchRow(workspace.firstBatchMatch?.id)
        try check(workspace.selectedRow?.batchStatus == .paused, "select the paused schedule explicitly")
        let pausedPlan = try require(workspace.selectedRow, "paused plan")
        workspace.setBatchMode(true)
        workspace.markVisibleBatchRows()
        workspace.presentBatch(.resume)
        try check(workspace.dialogs.batchRequest?.resources == [pausedPlan.reference],
                  "a matched CronJob remains eligible for an explicit schedule action")
        workspace.dialogs.batchRequest = nil
        workspace.setBatchMode(false)
        workspace.presentResourceMutation(.configureCronSchedule, for: pausedPlan)
        try check(workspace.dialogs.resourceMutation?.action == .configureCronSchedule
                  && workspace.dialogs.resourceMutation?.target.resource == pausedPlan.reference
                  && workspace.dialogs.resourceMutation?.target.connection == connection,
                  "the cadence editor opens for the selected CronJob even while scheduling is paused")
        workspace.dialogs.resourceMutation = nil
        workspace.presentCronScheduleChange(pausedPlan, enabled: true, in: connection)
        try check(workspace.dialogs.resourceMutation?.action == .resumeCronJob
                  && workspace.dialogs.resourceMutation?.target.resource == pausedPlan.reference
                  && workspace.cronScheduleChangeBlock(for: pausedPlan, in: connection) != nil,
                  "the schedule switches share one confirmation for the exact CronJob")
        workspace.dialogs.resourceMutation = nil
        var resumedPlan = plan(["name": "nightly", "namespace": "qa", "uid": "qa-plan"])
        resumedPlan["spec"] = ["schedule": "0 2 * * *", "suspend": false]
        workspace.applyVerifiedCronSchedule(try require(DesktopResourceRow(kind: .cronjobs, object: resumedPlan), "resumed plan"),
                                            in: connection)
        try check(workspace.batchStatusFilters == [.paused] && workspace.visibleRows.isEmpty
                  && workspace.selection == nil && workspace.batchScheduleFocusRequest > 0,
                  "a verified resume updates the filtered list and requests keyboard focus without clearing the filter")
        workspace.applyVerifiedCronSchedule(pausedPlan, in: connection)
        workspace.filterBatchStatus(.failed)
        try check(workspace.visibleRows.map(\.id) == ["qa-plan", "failed-run"] && workspace.visibleResourceCount == 2,
                  "schedule and execution status selections are combined without double-counting the plan")
        workspace.filterBatchStatus(.failed)
        workspace.filterBatchStatus(.paused)
        try check(workspace.batchStatusFilters.isEmpty, "clicking selected statuses removes them")

        workspace.search = "failed-run"
        try check(workspace.visibleRows.map(\.id) == ["qa-plan", "failed-run"]
                  && workspace.firstBatchMatch?.id == "failed-run",
                  "submitting a Job search skips the nonmatching CronJob heading")
        workspace.filterBatchStatus(.failed)
        workspace.setKind(.pods)
        try check(workspace.search.isEmpty && workspace.batchStatusFilters.isEmpty, "Batch filters do not affect the Pods page")
        workspace.setKind(.cronjobs)
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.search == "failed-run" && workspace.batchStatusFilters == [.failed] && workspace.visibleResourceCount == 1,
                  "returning to Batch restores the search and selected statuses")
        workspace.filterBatchStatus(nil)
        workspace.search = ""
        workspace.selectBatchRow("failed-run")
        try fixture.delay("jobs")
        try fixture.failJobListTemporarily()
        try fixture.writeBatchPlans([plan(["name": "nightly", "namespace": "qa", "uid": "qa-plan"]),
                                     plan(["name": "nightly", "namespace": "ops", "uid": "ops-plan"]),
                                     plan(["name": "additional", "namespace": "qa", "uid": "additional-plan"])])
        let refreshingBatch = Task { await workspace.load(request, revision: workspace.revision) }
        try await fixture.waitForGate("jobs")
        try await MaintenanceSmoke.wait { workspace.rows.contains { $0.id == "additional-plan" } }
        try check(workspace.loading && workspace.selection == "failed-run",
                  "a completed CronJob partition publishes before slow Jobs without losing the selected Job")
        try fixture.release("jobs")
        await refreshingBatch.value
        try check(workspace.rows.contains { $0.id == "failed-run" } && workspace.selection == "failed-run"
                  && workspace.listError?.contains("Job") == true,
                  "transient Job failure retains its prior authorized rows, selection and an error")
        try fixture.restoreJobList()
        try fixture.denyPlanList()
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.listError?.contains("fixture plans denied") == true && workspace.rows.count == 6
                  && workspace.batchOutline.ungrouped.count == 4,
                  "a forbidden CronJob list keeps visible Jobs available")
        let replacedJob = DesktopResourceReference(kind: .jobs, name: "failed-run", namespace: "qa", uid: "previous-failed-run")
        workspace.navigate(to: replacedJob, awaitingRefresh: true)
        let namespaceRequest = try require(workspace.request, "batch navigation request")
        await workspace.load(namespaceRequest, revision: workspace.revision)
        try check(workspace.navigationIssue != nil && workspace.selection == "completed",
                  "the successful Job list reports the replaced Job and selects a visible resource")
        workspace.selectBatchRow("failed-run")
        await workspace.load(namespaceRequest, revision: workspace.revision)
        try check(workspace.selection == "failed-run", "a confirmed missing target leaves later selections intact")
        workspace.navigate(to: parent)
        try check(workspace.navigationIssue == nil, "partial cached results cannot confirm that the unread CronJob is missing")
        await workspace.load(namespaceRequest, revision: workspace.revision)
        try check(workspace.navigationIssue == nil, "a failed CronJob list cannot confirm that a CronJob is missing")
        workspace.setKind(.pods)
        try check(workspace.setNamespace(.named("qa")), "restore the test namespace")
        print("PASS combined batch listing, owner identity, state filters, detail navigation and partial permissions")
    }

    private static func pod(_ name: String, uid: String, version: String, phase: String, owner: String? = nil) -> [String: Any] {
        var metadata: [String: Any] = ["name": name, "namespace": "qa", "uid": uid, "resourceVersion": version]
        if let owner {
            metadata["ownerReferences"] = [["kind": "StatefulSet", "name": "worker", "uid": owner, "controller": true]]
        }
        return ["apiVersion": "v1", "kind": "Pod", "metadata": metadata,
                "spec": ["containers": [["name": "web"]]], "status": ["phase": phase]]
    }

    private static func verifyDeploymentReplicaDisplay() throws {
        func display(_ desired: Int, _ state: [String: Any], paused: Bool = false) throws -> DesktopDeploymentReplicaDisplay {
            let spec: [String: Any] = ["replicas": desired, "paused": paused]
            let progress = try require(DesktopWorkloadProgress(kind: .deployments, metadata: ["generation": 3],
                spec: spec, state: state), "Deployment progress")
            let health = DesktopWorkloadHealth.read(kind: .deployments, progress: progress, spec: spec, state: state)
            return .init(progress: progress, status: health.status)
        }
        let healthy: [String: Any] = ["observedGeneration": 3, "replicas": 1, "updatedReplicas": 1,
                                      "readyReplicas": 1, "availableReplicas": 1]
        let single = try display(1, healthy)
        try check(single == .summary("1 个副本已就绪、可用且已更新") && !single.showsMetrics(expanded: false)
                  && single.showsMetrics(expanded: true), "healthy replica counts are available on demand")
        let paused = try display(1, healthy, paused: true)
        try check(paused.showsMetrics(expanded: false), "a paused rollout keeps counts visible even at target")
        let waiting = try display(1, healthy.merging(["observedGeneration": 2]) { _, new in new })
        try check(waiting == .waiting && !waiting.showsMetrics(expanded: true), "stale counts stay hidden even when expanded")
        let idle = try display(0, ["observedGeneration": 3])
        try check(idle == .summary("已缩至零，无运行副本") && !idle.showsMetrics(expanded: false)
                  && idle.showsMetrics(expanded: true), "confirmed zero replicas have an expandable summary")
        let draining = try display(0, healthy)
        try check(draining.showsMetrics(expanded: false), "a scale-down in progress is not idle")
        let rolling = try display(4, ["observedGeneration": 3, "replicas": 5, "readyReplicas": 4,
                                     "availableReplicas": 4, "updatedReplicas": 2])
        try check(rolling == .details(note: "还有 2 个目标副本待更新") && rolling.showsMetrics(expanded: false),
                  "a surge keeps the desired count as the update target")
        let unavailable = try display(4, ["observedGeneration": 3, "replicas": 4, "readyReplicas": 3,
                                         "availableReplicas": 2, "updatedReplicas": 4])
        try check(unavailable == .details(note: "可用副本比目标少 2 个"), "availability uses its own counter")
        let failed = try display(1, healthy.merging(["conditions": [["type": "ReplicaFailure", "status": "True"]]])
            { _, new in new })
        try check(failed.showsMetrics(expanded: false), "a failure takes precedence over matching counters")
    }

    private static func verifyDeploymentWorkbench(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try verifyDeploymentReplicaDisplay()
        func owner(_ kind: String, _ name: String, _ uid: String, controller: Bool = true) -> [String: Any] {
            ["apiVersion": "apps/v1", "kind": kind, "name": name, "uid": uid, "controller": controller]
        }
        func workload(_ name: String, _ kind: String, _ desired: Int, _ status: [String: Any],
                      revision: Int, namespace: String = "qa", ownedBy: [String: Any]? = nil) -> [String: Any] {
            var metadata: [String: Any] = ["name": name, "uid": name + "-id", "namespace": namespace, "generation": 3,
                "annotations": ["deployment.kubernetes.io/revision": String(revision)]]
            if let ownedBy { metadata["ownerReferences"] = [ownedBy] }
            return ["apiVersion": "apps/v1", "kind": kind, "metadata": metadata, "spec": ["replicas": desired], "status": status]
        }
        let parent = owner("Deployment", "checkout", "checkout-id")
        let otherUID = owner("Deployment", "checkout", "removed-id")
        let zero = ["observedGeneration": 3]
        let available = ["observedGeneration": 3, "replicas": 2, "readyReplicas": 2, "availableReplicas": 2]
        let checkout = workload("checkout", "Deployment", 6,
            ["observedGeneration": 3, "replicas": 7, "updatedReplicas": 4, "readyReplicas": 6, "availableReplicas": 5],
            revision: 12)
        let failed = workload("billing", "Deployment", 4,
            ["observedGeneration": 3, "conditions": [["type": "Progressing", "status": "False", "reason": "ProgressDeadlineExceeded"]]],
            revision: 4)
        let current = workload("checkout-now", "ReplicaSet", 4, available, revision: 12, ownedBy: parent)
        let old = workload("checkout-old", "ReplicaSet", 2, available, revision: 11, ownedBy: parent)
        let archived = workload("checkout-history", "ReplicaSet", 0, zero, revision: 10, ownedBy: parent)
        let independent = workload("standalone", "ReplicaSet", 2, available, revision: 1,
                                   ownedBy: owner("Deployment", "checkout", "checkout-id", controller: false))
        let invisibleParent = workload("unavailable", "ReplicaSet", 3, ["observedGeneration": 2], revision: 1, ownedBy: otherUID)
        let differentNamespace = workload("checkout-ops", "ReplicaSet", 2, available, revision: 12, namespace: "ops", ownedBy: parent)
        let podOwner = owner("ReplicaSet", "checkout-now", "checkout-now-id")
        let genericOwner = owner("ReplicaSet", "checkout-now", "checkout-now-id", controller: false)
        func member(_ name: String, controller: [String: Any], phase: String = "Running") -> [String: Any] {
            ["apiVersion": "v1", "kind": "Pod", "metadata": ["name": name, "uid": name + "-id", "namespace": "qa",
                "ownerReferences": [controller]], "spec": ["containers": [["name": "web"]]], "status": ["phase": phase]]
        }
        try fixture.writeDeployments([checkout, failed])
        try fixture.writeReplicaSets([current, old, archived, independent, invisibleParent, differentNamespace])
        let previousPod = member("z-previous-rollout-pod",
                                 controller: owner("ReplicaSet", "checkout-old", "checkout-old-id"), phase: "Failed")
        try fixture.writePods([member("checkout-pod", controller: podOwner), member("unowned-pod", controller: genericOwner),
                               previousPod])
        workspace.setKind(.deployments)
        _ = workspace.setNamespace(.all)
        let request = try require(workspace.request, "Deployment request")
        await workspace.load(request, revision: workspace.revision)
        await workspace.loadWorkloadRelations(request, revision: workspace.revision)
        let deployment = try require(workspace.rows.first { $0.name == "checkout" }, "Deployment fixture")
        let revisions = workspace.revisions(for: deployment)
        try check(deployment.workloadStatus == .rolling && deployment.workloadProgress?.readiness == "6/6",
                  "fully ready Deployment still shows a rolling revision")
        try check(revisions.active.map(\.name) == ["checkout-now", "checkout-old"]
                  && revisions.history.map(\.name) == ["checkout-history"], "revision grouping uses controller UID and namespace")
        try check(revisions.history.first?.workloadStatus == .idle && revisions.history.first?.workloadProgress?.readiness == "0/0",
                  "observed zero replicas use the scaled-to-zero state")
        workspace.searchMode = .regex
        workspace.search = "^check"
        try check(workspace.visibleRows.map(\.name) == ["checkout"] && workspace.workloadStatusCounts == [.rolling: 1],
                  "the workload summary shares the visible search results")
        workspace.invertSearch = true
        try check(workspace.visibleResourceCount == 1 && workspace.visibleRows.map(\.name) == ["billing"],
                  "inverting a search invalidates its compiled predicate and rows")
        workspace.search = "["
        try check(workspace.resourceSearch.isInvalid && workspace.visibleRows.isEmpty && workspace.workloadStatusCounts.isEmpty,
                  "invalid regex cannot retain the previous list")
        workspace.resetListFilters()
        workspace.filterWorkloadStatus(.failed)
        try check(workspace.visibleRows.map(\.name) == ["billing"] && workspace.selection == nil
                  && workspace.workloadStatusCounts[.rolling] == 1, "Deployment counts only use parents and filtering does not select")
        workspace.selection = workspace.visibleRows.first?.id
        workspace.filterWorkloadStatus(.rolling)
        try check(Set(workspace.visibleRows.map(\.name)) == ["billing", "checkout"] && workspace.selectedRow?.name == "billing",
                  "multiple selected Deployment statuses combine and preserve a matching selection")
        workspace.filterWorkloadStatus(.failed)
        try check(workspace.selection == nil, "filtering out a Deployment never redirects to another workload")
        let replica = try require(revisions.active.first, "active ReplicaSet")
        workspace.selection = deployment.id
        let deploymentState = workspace.workloadInspector(for: deployment.reference)
        deploymentState.openSections = [.replicas, .history, .events, .raw]
        deploymentState.output = .rollout
        deploymentState.warningsOnly = true
        workspace.saveWorkloadInspectorScroll(160, tab: .overview, state: deploymentState)
        workspace.inspectReplica(replica, in: deployment)
        let relation = try require(workspace.relationInspection, "ReplicaSet inspection")
        await workspace.loadInspection(relation, from: .relation, revision: workspace.revision)
        let related = try require(workspace.relationInspection?.row, "loaded ReplicaSet inspection")
        let content = try await DesktopResourceRelations.load(for: related, in: request.connection)
        let pod = try require(content.workloadChildren.first, "owned Pod")
        try check(content.workloadChildren.map(\.name) == ["checkout-pod"], "ReplicaSet descendants include only controlled Pods")
        let managedDeployment = try await DesktopResourceRelations.deploymentOwner(of: pod, in: request.connection)
        let independentPod = try require(DesktopResourceRow(kind: .pods, object: member("standalone-pod",
            controller: owner("ReplicaSet", "standalone", "standalone-id"))), "standalone ReplicaSet Pod")
        let independentDeployment = try await DesktopResourceRelations.deploymentOwner(of: independentPod, in: request.connection)
        try check(managedDeployment == deployment.reference && independentDeployment == nil,
                  "Pod ownership follows only controlling ReplicaSet and Deployment references")
        try await workspace.openWorkloadPodLog(pod.reference, from: related.reference, in: request.connection)
        try check(workspace.kind == .deployments && workspace.relationInspection?.target == related.reference
                  && workspace.logs.first?.target == pod.reference && workspace.logs.first?.container == "web"
                  && workspace.panes.sessionsVisible && workspace.sessionTab == .logs,
                  "opening logs directly for a related Pod keeps the originating inspector and opens the default container")
        workspace.inspectorTab = .relations
        let replicaState = workspace.workloadInspector(for: related.reference)
        workspace.saveWorkloadInspectorScroll(85, tab: .relations, state: replicaState)
        workspace.inspectRelation(pod.reference, from: related.reference, in: request.connection)
        try check(workspace.relationPath == [deployment.reference, related.reference] && workspace.kind == .deployments,
                  "Pod drill-down keeps the Deployment page and back path")
        let podInspection = try require(workspace.relationInspection, "Pod inspection")
        await workspace.loadInspection(podInspection, from: .relation, revision: workspace.revision)
        let inspectedPod = try require(workspace.relationInspection?.row, "loaded Pod inspection")
        try check(workspace.canOpenLog(inspectedPod), "an inspected Deployment descendant can open container logs")
        workspace.openLog(inspectedPod, container: "web", previous: true)
        let log = try require(workspace.logs.first(where: { $0.target == inspectedPod.reference }), "descendant logs")
        defer { workspace.closeLog(log) }
        try check(workspace.panes.sessionsVisible && workspace.sessionTab == .logs && workspace.activeLog == log.id
                  && log.container == "web" && log.previous, "drill-down opens the requested container and instance in the bottom pane")
        workspace.saveWorkloadInspectorScroll(0, tab: .relations, state: replicaState)
        workspace.navigateBackInInspector()
        try check(workspace.relationInspection?.row?.reference == related.reference && workspace.inspectorTab == .relations
                  && workspace.workloadInspector(for: related.reference).scrollOffsets[.relations] == 85,
                  "inspector returns to the ReplicaSet tab and its viewport")
        workspace.navigateBackInInspector()
        let restored = workspace.workloadInspector(for: deployment.reference)
        try check(workspace.relationInspection == nil && workspace.selectedRow?.reference == deployment.reference
                  && restored.openSections == [.replicas, .history, .events, .raw] && restored.output == .rollout && restored.warningsOnly
                  && restored.scrollOffsets[.overview] == 160 && workspace.activeLog == log.id,
                  "returning to the Deployment restores disclosures and scroll while keeping the log session active")

        try fixture.writeReplicaSets([current, old, archived, independent, invisibleParent])
        workspace.search = "checkout"
        workspace.toggleDeployment(deployment.reference)
        workspace.showPods(for: deployment.reference, selecting: pod.reference)
        let scopedPods = try require(workspace.request, "Deployment scoped Pods request")
        await workspace.load(scopedPods, revision: workspace.revision)
        try check(scopedPods.owner == deployment.reference && workspace.selectedRow?.reference == pod.reference
                  && DesktopResourceRelations.prioritizedPods(workspace.rows).map(\.name) == ["z-previous-rollout-pod", "checkout-pod"],
                  "Pod navigation keeps the Deployment scope, selects by identity and includes unhealthy Pods from older revisions")
        workspace.navigateBack()
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.namespace == .configured(["ops", "qa"]) && workspace.kind == .deployments && workspace.search == "checkout"
                  && workspace.workloadStatusFilters == [.rolling] && workspace.selectedRow?.reference == deployment.reference
                  && workspace.expandedDeployments.contains(deployment.reference)
                  && workspace.workloadInspector(for: deployment.reference) === deploymentState,
                  "returning from related Pods restores the Deployment, filters, expanded list row, and inspector state")

        workspace.inspectReplica(replica, in: deployment)
        let restoredRelation = try require(workspace.relationInspection, "ReplicaSet navigation source")
        await workspace.loadInspection(restoredRelation, from: .relation, revision: workspace.revision)
        workspace.inspectorTab = .relations
        let scopedReplicaState = workspace.workloadInspector(for: replica.reference)
        workspace.saveWorkloadInspectorScroll(110, tab: .relations, state: scopedReplicaState)
        workspace.showPods(for: deployment.reference, selecting: pod.reference)
        await workspace.load(try require(workspace.request, "ReplicaSet Pod row navigation"), revision: workspace.revision)
        try check(workspace.relatedOwner == deployment.reference && workspace.selectedRow?.reference == pod.reference,
                  "a Pod selected from a managed ReplicaSet keeps its Deployment filter")
        workspace.navigateBack()
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.relationInspection?.target == replica.reference && workspace.relationPath == [deployment.reference]
                  && workspace.inspectorTab == .relations && workspace.workloadInspector(for: replica.reference) === scopedReplicaState
                  && scopedReplicaState.scrollOffsets[.relations] == 110,
                  "returning to a Deployment descendant restores its inspector, path and scroll")
        workspace.showPods(for: replica.reference)
        await workspace.load(try require(workspace.request, "ReplicaSet scoped Pods request"), revision: workspace.revision)
        try check(workspace.relatedOwner == replica.reference && workspace.rows.map(\.name) == ["checkout-pod"],
                  "viewing all Pods of a ReplicaSet follows only its own controller references")
        workspace.navigateBack()
        await workspace.load(request, revision: workspace.revision)

        try fixture.writeReplicaSets([current, old, archived, independent, invisibleParent, differentNamespace])
        workspace.setKind(.replicasets)
        let inventory = try require(workspace.request, "ReplicaSet inventory request")
        await workspace.load(inventory, revision: workspace.revision)
        await workspace.loadWorkloadRelations(inventory, revision: workspace.revision)
        workspace.filterReplicaOwnership(.independent)
        try check(workspace.visibleRows.map(\.name) == ["standalone"], "standalone ReplicaSets are independently discoverable")
        workspace.selection = workspace.visibleRows.first?.id
        workspace.filterReplicaOwnership(.unavailable)
        try check(workspace.selection == nil, "ownership filtering clears a hidden ReplicaSet")
        workspace.selection = try require(workspace.visibleRows.first { $0.name == "unavailable" }, "unavailable parent").id
        workspace.filterWorkloadStatus(.unknown)
        try check(workspace.visibleRows.map(\.name) == ["unavailable"] && workspace.selectedRow?.workloadProgress?.readiness == "—/3",
                  "unavailable owners and unobserved replica counts remain visible through both filters")
        workspace.filterWorkloadStatus(nil)
        workspace.filterReplicaOwnership(.managed)
        try check(workspace.visibleRows.contains { $0.name == "checkout-now" }, "a verified Deployment is available to its ReplicaSets")
        try fixture.denyDeploymentList()
        await workspace.loadWorkloadRelations(inventory, revision: workspace.revision)
        try check(workspace.visibleRows.isEmpty && workspace.workloadRelationsIssue?.contains("fixture deployments denied") == true,
                  "ReplicaSet ownership filters discard stale Deployment visibility after list access is lost")
        workspace.setKind(.deployments)
        try check(workspace.workloadStatusFilters == [.rolling], "status filters are independent for each workload page")
        try fixture.configureNamespaces([], in: workspace)
        print("PASS Deployment workbench filtering, revision history, ownership and Pod drill-down")
    }

    private static func verifyGroupLogs(in root: URL) async throws {
        let f = try Fixture(in: root)
        defer { f.close() }
        let w = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: DesktopBetaPreferences(defaults: f.defaults))
        defer { w.close() }
        try await f.changeConnection(to: "group-logs", in: w)
        w.setKind(.pods)
        _ = w.setNamespace(.named("qa"))
        func make(_ kind: String, _ name: String, _ parent: String? = nil, _ version: Int = 1) -> [String: Any] {
            let isPod = kind == "Pod"
            var meta: [String: Any] = ["name": name, "uid": name + "-uid", "namespace": "qa",
                                        "annotations": ["deployment.kubernetes.io/revision": String(version)]]
            if let parent {
                meta["ownerReferences"] = [["apiVersion": "apps/v1", "kind": isPod ? "ReplicaSet" : "Deployment",
                                            "controller": true, "name": parent, "uid": parent + "-uid"]]
            }
            return ["apiVersion": isPod ? "v1" : "apps/v1", "kind": kind, "metadata": meta,
                    "spec": ["containers": [["name": "app"], ["name": "proxy"]]], "status": ["phase": "Running"]]
        }
        let blue = make("Pod", "group-blue", "rs-blue")
        let green = make("Pod", "group-green", "rs-green")
        let frontend = make("Deployment", "frontend")
        try f.writeDeployments([frontend, make("Deployment", "backend")])
        try f.writeReplicaSets([make("ReplicaSet", "rs-blue", "frontend", 7), make("ReplicaSet", "rs-green", "frontend", 8),
                                make("ReplicaSet", "rs-other", "backend")])
        try f.writePods([blue, green, make("Pod", "group-other", "rs-other"), make("Pod", "unowned")])
        let request = try require(w.request, "Pod list")
        await w.load(request, revision: w.revision)
        await w.loadPodReplicaSets(request, revision: w.revision)
        let owner = try require(DesktopResourceRow(kind: .deployments, object: frontend), "Deployment").reference
        let denied = f.directory.appendingPathComponent("deny-green")
        try Data().write(to: denied)
        w.search = "group-blue"
        w.selection = "group-blue-uid"
        w.openGroupLog(owner)
        let group = try require(w.logs.first, "group from filtered Pods")
        try await MaintenanceSmoke.wait { !group.running }
        try check(group.groupSnapshot?.podNames == ["group-blue", "group-green"] && group.groupSnapshot?.failures.count == 1
                  && group.output.contains("group-blue/app") && !group.output.contains("group-other")
                  && group.connectionIssue != nil && w.selection == "group-blue-uid",
                  "resolve both revisions outside list filters, isolate partial failures and preserve selection")
        try FileManager.default.removeItem(at: denied)
        group.retryFailed()
        try await MaintenanceSmoke.wait { group.groupSnapshot?.succeeded == 2 && !group.running }
        let merged = try require(group.groupSnapshot, "completed group collection")
        let summary = merged.guidance(id: group.id, output: group.outputID, pod: nil, revision: nil)
        try check(summary.errors.map(\.name) == ["group-green"] && summary.revisions == ["#8": 1] &&
                  summary.lines == 1 && summary.visible == 2 && !String(describing: summary).contains("earlier"),
                  "group guidance indexes error levels and UID without retaining line contents")
        let filtered = merged.guidance(id: group.id, output: group.outputID, pod: nil, revision: "#7")
        try check(filtered.errors.isEmpty && filtered.visible == 1 && filtered.lines == 0,
                  "group revision cannot reuse errors from hidden sources")
        try check(group.output.hasPrefix("[#8 group-green/app]") && group.output.components(separatedBy: "group-blue/app").count == 2
                  && group.connectionIssue == nil && !group.displayedOutput.contains("2026-01-01T"),
                  "retry failed sources only and merge by timestamp without breaking timestamp display")
        group.selectGroupRevision("#7")
        try check(group.output.contains("group-blue") && !group.output.contains("group-green"), "revision filter")
        group.selectGroupPod("group-green")
        group.search = "ERROR"
        try check(group.groupRevision == nil && group.presentation.hits.count == 1 && !w.canStartLogDiagnosis(group),
                  "group search and per-Pod filter stay independent of AI Pod targets")
        w.openGroupLogPod("group-green", in: group)
        try await MaintenanceSmoke.wait { w.logs.count == 2 }
        let single = try require(w.logs.last, "single Pod tab")
        try check(!single.isGroup && single.target.name == "group-green" && w.activeLog == single.id, "open single Pod")
        w.setKind(.deployments)
        w.resetListFilters()
        await w.load(try require(w.request, "Deployment list"), revision: w.revision)
        w.openGroupLog(owner)
        try check(w.logs.count == 2 && w.activeLog == group.id && group.search == "ERROR"
                  && group.groupPod == "group-green", "reuse group state across both lists")
        w.showSessions(.activity)
        w.openGroupLogPod("group-green", in: group)
        try check(w.activeLog == group.id && w.visibleSessionTab == .activity,
                  "a hidden group log cannot switch the active Pod behind another tab")
        w.showSessions(.logs)
        group.selectGroupPod(nil)
        group.setGroupAllContainers(true)
        try await MaintenanceSmoke.wait { !group.running }
        try check(group.groupSnapshot?.succeeded == 4 && group.output.contains("group-blue/proxy"), "all regular containers")
        w.requestAllGroupLogs(in: "qa")
        let review = try require(w.dialogs.groupLogs, "review multiple workloads")
        w.search = "frontend"
        w.confirmGroupLogs(review)
        try check(w.logs.count == 2, "ignore stale confirmation after inventory changes")
        w.search = ""
        w.requestAllGroupLogs(in: "qa")
        w.confirmGroupLogs(try require(w.dialogs.groupLogs, "review refreshed scope"))
        let combined = try require(w.logs.last, "combined workloads")
        try await MaintenanceSmoke.wait { !combined.running }
        try check(combined.groupOwners.count == 2 && combined.groupSnapshot?.succeeded == 3
                  && combined.output.contains("group-other/app"), "multiple deployments read only owned Pods")
        let usage = DesktopGroupLogUsage.shared
        combined.setGroupLive(true)
        try await MaintenanceSmoke.wait { combined.groupSnapshot?.succeeded == 3 && usage.used == 3 }
        try check(usage.entries.count == 1 && usage.entries.first?.sessionID == combined.id
                  && usage.entries.first?.owners == ["backend", "frontend"] && usage.entries.first?.title == combined.groupTitle,
                  "a combined tab has one live entry listing every workload")
        let entry = try require(usage.entries.first, "combined live log entry")
        try check(entry.elapsedText(at: entry.started - .seconds(1)) == "00:00:00"
                  && entry.elapsedText(at: entry.started + .milliseconds(999)) == "00:00:00"
                  && entry.elapsedText(at: entry.started + .seconds(60)) == "00:01:00"
                  && entry.elapsedText(at: entry.started + .seconds(90_061)) == "25:01:01"
                  && entry.elapsedText(at: entry.started + .seconds(360_000)) == "100:00:00",
                  "live duration clamps to zero, counts whole seconds and never wraps at 24 or 100 hours")
        combined.selectGroupPod("group-green")
        combined.search = "earlier"
        let buffer = combined.outputID
        let selected = w.selection
        w.activeLog = single.id
        w.hideSessions()
        w.openCommandHistory()
        try check(w.revealGroupLog(entry) && w.activeLog == combined.id && w.isSessionContentVisible
                  && w.sessionTab == .logs && w.selection == selected && w.logs.count == 3
                  && combined.outputID == buffer && combined.search == "earlier" && combined.groupPod == "group-green"
                  && usage.entries == [entry], "revealing a combined group preserves the running stream and its filters")
        combined.start()
        try await MaintenanceSmoke.wait { combined.groupSnapshot?.succeeded == 3 && usage.used == 3 }
        let current = try require(usage.entries.first, "reconnected group")
        try check(current.started > entry.started, "starting a new run must reset elapsed time")
        w.activeLog = single.id
        w.hideSessions()
        try check(!w.revealGroupLog(entry) && current.id != entry.id && w.activeLog == single.id && !w.isConsoleVisible,
                  "a stale jump cannot select a replacement run or open the bottom pane")
        let list = DesktopInventoryAccess.Scope.list(.deployments, namespace: .named("qa"))
        w.rejectInventory(list, denial: .forbidden, issue: "test")
        try check(!combined.isInScope && group.isInScope && usage.used == 0 && !w.revealGroupLog(current)
                  && w.activeLog == single.id && !w.isConsoleVisible,
                  "revoking list access stops the combined live entry and leaves other groups in scope")
        print("PASS group jump preserves filters, console state and stream identity, rejecting replaced or revoked runs")
        w.confirmInventoryAccess(list)
        w.closeLog(combined)
        try check(w.logs.count == 2 && w.logs.contains(where: { $0 === single }), "closing a group keeps Pod tabs")
        let workers = (0..<9).map { make("Pod", "group-budget-\($0)", $0 < 5 ? "rs-blue" : "rs-other") }
        try f.writePods(workers + [green])
        try await verifyGroupLogLimits(f, single: single)
        try f.writePods((0..<11).map { make("Pod", "group-\($0)", "rs-green") })
        group.setGroupLive(true)
        try await MaintenanceSmoke.wait { !group.running }
        try check(group.groupSnapshot?.issue?.contains("10") == true && group.liveCapacityHint(used: usage.used) == nil,
                  "never suggest freeing other groups when one group alone exceeds the limit")
        try f.writePods([blue, green])
        group.start()
        try await MaintenanceSmoke.wait { group.groupSnapshot?.succeeded == 4 }
        group.selectGroupPod("group-green")
        var replaced = green
        var metadata = try require(green["metadata"] as? [String: Any], "original Pod identity")
        metadata["uid"] = "replacement-uid"
        replaced["metadata"] = metadata
        try Data().write(to: f.directory.appendingPathComponent("replaced-green"))
        try f.writePods([blue, replaced])
        let deadline = ContinuousClock.now + .seconds(25)
        while !group.output.contains("new instance"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try check(group.truncated && group.output.contains("new instance") && !group.output.contains("earlier")
                  && group.groupSnapshot?.pods.first(where: { $0.name == "group-green" })?.uid == "replacement-uid",
                  "a replacement Pod cannot inherit the previous Pod's output under the same name")
        group.selectGroupPod(nil)
        try check(group.output.contains("group-blue/app"), "same-name replacement retains unrelated logs")
        _ = w.setNamespace(.named("ops"))
        try check(!group.isInScope && !group.running && group.state == .scopeChanged, "stop on namespace change")
        w.closeLog(group)
        try check(w.logs.count == 1 && w.logs.first === single, "single Pod log survives group close")
        print("PASS grouped snapshots, partial retry, revisions, source filters, tab reuse, live limits and cancellation")
    }

    private static func verifyGroupLogLimits(_ fixture: Fixture, single: DesktopLogSession) async throws {
        let usage = DesktopGroupLogUsage.shared
        func session(_ kind: DesktopResourceKind, _ name: String, window: Int = 1) -> DesktopLogSession {
            let target = DesktopResourceReference(kind: kind, name: name, namespace: "qa", uid: name + "-uid")
            return DesktopLogSession(connection: single.connection, target: target, containers: [], container: nil,
                                     previous: false, groupOwners: [target], groupWindowNumber: window)
        }
        let five = session(.replicasets, "rs-blue")
        let four = session(.deployments, "backend")
        let one = session(.replicasets, "rs-green")
        let six = session(.deployments, "frontend")
        defer { for log in [five, four, one, six] { log.stop() } }
        let gates = (0..<5).map { "group-budget-\($0)" }
        for gate in gates { try fixture.delay(gate) }
        five.start()
        for gate in gates { try await fixture.waitForGate(gate) }
        four.start()
        one.start()
        try await MaintenanceSmoke.wait {
            four.groupSnapshot?.waitingForSnapshot == true && one.groupSnapshot?.waitingForSnapshot == true
        }
        try check(four.running && four.connectionIssue == nil && four.output.isEmpty,
                  "queued snapshots are pending, not failed or partially displayed")
        try check(usage.entries.isEmpty && usage.used == 0, "snapshots and individual Pod logs never consume live quota")
        four.stop()
        for gate in gates { try fixture.release(gate) }
        try await MaintenanceSmoke.wait { !five.running && !one.running }
        let audit = try String(contentsOf: fixture.directory.appendingPathComponent("snapshot-budget"), encoding: .utf8)
        try check(five.groupSnapshot?.succeeded == 5 && one.groupSnapshot?.succeeded == 1
                  && four.state == .stopped && audit.split(separator: "\n").count == 5,
                  "five shared snapshot slots, queue resumes and cancelled work never reads a log")
        let previous = one.output
        six.setGroupLive(true)
        four.setGroupLive(true)
        try await MaintenanceSmoke.wait { six.groupSnapshot?.succeeded == 6 && four.groupSnapshot?.succeeded == 4 }
        let oldFour = try require(usage.entries.first { $0.sessionID == four.id }, "live usage for backend")
        try check(usage.used == 10 && usage.entries.count == 2 && oldFour.count == 4 && oldFour.windowNumber == 1
                  && oldFour.owners == ["backend"] && oldFour.context == single.connection.context.name
                  && oldFour.namespace == "qa", "live totals and scope metadata must match actual reservations")
        one.setGroupLive(true)
        try await MaintenanceSmoke.wait { !one.running }
        try check(one.groupSnapshot?.liveCapacityExceeded == true && one.groupSnapshot?.supportsLive == true
                  && one.connectionIssue?.severity == .attention && !one.groupLive && one.output == previous
                  && six.running && four.running, "6 + 4 streams preserve the last snapshot on a rejected live switch")
        let blocked = try require(one.liveCapacityHint(used: usage.used), "one-source deficit")
        try check(blocked.limit == 10 && blocked.used == 10 && blocked.needed == 1 && blocked.shortfall == 1
                  && single.liveCapacityHint(used: usage.used) == nil && six.liveCapacityHint(used: usage.used) == nil,
                  "only a quota-blocked group displays a shortfall")
        five.setGroupLive(true)
        try await MaintenanceSmoke.wait { !five.running }
        try check(five.groupSnapshot?.liveCapacityExceeded == true, "reject a whole group while full")
        five.start()
        single.start()
        try await MaintenanceSmoke.wait {
            five.groupSnapshot?.succeeded == 5 && !five.running && five.connectionIssue == nil && single.state == .following
        }
        let refreshed = try String(contentsOf: fixture.directory.appendingPathComponent("snapshot-budget"), encoding: .utf8)
        try check(refreshed.split(separator: "\n").count == 10 && usage.entries.count == 2 && usage.used == 10,
                  "rejected live starts, individual Pod logs and snapshots have no live reservation")
        four.change(range: .fiveMinutes)
        try await MaintenanceSmoke.wait { four.groupSnapshot?.succeeded == 4 }
        usage.stop(oldFour)
        try check(usage.used == 10 && four.running && !usage.entries.contains(where: { $0.id == oldFour.id }),
                  "a stale stop action cannot interrupt a restarted session")
        let events = try String(contentsOf: fixture.directory.appendingPathComponent("live-budget"), encoding: .utf8)
        var active = 0
        for event in events.split(separator: "\n") {
            active += event == "+" ? 1 : -1
            // The sixth frontend stream is group-green, outside this audit.
            try check(active <= 9, "new streams must wait for previous kubectl processes to exit")
        }
        try check(active == 9, "range change resumes all active streams")
        four.setInScope(false)
        try await MaintenanceSmoke.wait { usage.used == 6 && usage.entries.map(\.sessionID) == [six.id] }
        let freed = try require(one.liveCapacityHint(used: usage.used), "manual retry after a peer leaves scope")
        try check(freed.shortfall == 0 && freed.needed == 1 && freed.text != blocked.text && !one.running
                  && one.output == previous, "released capacity preserves the prior snapshot until explicit retry")
        five.setGroupLive(true)
        try await MaintenanceSmoke.wait { !five.running }
        try check(five.groupSnapshot?.liveCapacityExceeded == true && six.running,
                  "four available slots cannot admit five streams")
        try check(five.liveCapacityHint(used: usage.used)?.shortfall == 1, "report the deficit, not the total requested")
        one.setGroupLive(true)
        try await MaintenanceSmoke.wait { one.groupSnapshot?.succeeded == 1 && one.running }
        try check(five.liveCapacityHint(used: usage.used)?.shortfall == 2 && one.liveCapacityHint(used: usage.used) == nil,
                  "another admission increases the pending shortfall without leaving stale warnings")
        let savedOutput = six.output
        usage.stop(try require(usage.entries.first { $0.sessionID == six.id }, "live usage for frontend"))
        try check(six.state == .stopped && !savedOutput.isEmpty && six.output == savedOutput && one.running,
                  "stop retains the old logs and only stops the selected live session")
        five.setGroupLive(true)
        try await MaintenanceSmoke.wait { five.groupSnapshot?.succeeded == 5 && five.running }
        try check(one.running && single.running && five.connectionIssue == nil,
                  "stopping a group frees capacity for manual retry without affecting other sessions")
        five.stop()
        one.stop()
        let denied = fixture.directory.appendingPathComponent("deny-green")
        try Data().write(to: denied)
        six.start()
        try await MaintenanceSmoke.wait {
            six.groupSnapshot?.succeeded == 5 && six.groupSnapshot?.failures.count == 1
        }
        try check(usage.entries.count == 1 && usage.used == 5, "a denied source releases only its own quota")
        let partial = try require(usage.entries.first, "partially successful live group")
        try check(six.liveCapacityHint(used: usage.used) == nil, "permission failures alone are not a quota issue")
        five.start()
        try await MaintenanceSmoke.wait { five.groupSnapshot?.succeeded == 5 }
        six.retryFailed()
        try await MaintenanceSmoke.wait { six.groupSnapshot?.retryCapacityExceeded == true }
        try check(six.running && six.groupSnapshot?.succeeded == 5 && six.diagnostics?.contains("Forbidden") == true,
                  "capacity denial keeps healthy streams and original per-source errors")
        let retry = try require(six.liveCapacityHint(used: usage.used), "failed sources retry")
        try check(retry.used == 10 && retry.needed == 1 && retry.shortfall == 1,
                  "five healthy streams already in use must not be counted twice")
        five.stop()
        try check(six.liveCapacityHint(used: usage.used)?.shortfall == 0 && six.diagnostics?.contains("Forbidden") == true,
                  "capacity recovery must not discard source diagnostics")
        try FileManager.default.removeItem(at: denied)
        six.retryFailed()
        try await MaintenanceSmoke.wait { six.groupSnapshot?.succeeded == 6 && six.connectionIssue == nil }
        try check(usage.used == 6 && usage.entries.first?.count == 6, "successful retries restore the live usage count")
        try check(usage.entries.first?.started == partial.started && six.liveCapacityHint(used: usage.used) == nil,
                  "source retries preserve the run duration and clear the deficit")
        print("PASS whole-group and failed-source quota hints, manual recovery and monotonic live duration")
        six.stop()
        try await MaintenanceSmoke.wait { usage.entries.isEmpty }
        let quiet = session(.replicasets, "rs-green", window: 2)
        defer { quiet.stop() }
        try fixture.delay("quiet-live")
        quiet.setGroupLive(true)
        try await fixture.waitForGate("quiet-live")
        try await MaintenanceSmoke.wait { usage.used == 1 }
        try check(quiet.output.isEmpty && usage.entries.first?.sessionID == quiet.id,
                  "a quiet container counts as soon as its stream is reserved")
        try fixture.release("quiet-live")
        one.start()
        try await MaintenanceSmoke.wait { usage.used == 2 && quiet.state == .following && one.state == .following }
        let other = try require(usage.entries.first { $0.windowNumber == 2 }, "second window")
        usage.stop(other)
        usage.stop(other)
        try await MaintenanceSmoke.wait { usage.used == 1 }
        try check(usage.entries.map(\.sessionID) == [one.id] && one.running && quiet.state == .stopped,
                  "repeat stops cannot affect identically named sessions in other windows")
        one.stop()
        try await MaintenanceSmoke.wait { usage.used == 0 && usage.entries.isEmpty }
        print("PASS live usage, quiet streams, targeted stop, stale actions and same-name windows")
        print("PASS cross-tab snapshot queuing, cancellation, live limits, snapshot fallback and quota recovery")
    }

    private static func verifyPodPage(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        var terminating = pod("terminating", uid: "terminating-id", version: "1", phase: "Running")
        var metadata = terminating["metadata"] as? [String: Any] ?? [:]
        metadata["deletionTimestamp"] = "2026-12-01T00:00:00Z"
        terminating["metadata"] = metadata
        let statusFixture = try JSONSerialization.data(withJSONObject: ["items": [
            pod("pending", uid: "pending-id", version: "1", phase: "Pending"),
            pod("done", uid: "done-id", version: "1", phase: "Succeeded"), terminating,
        ]])
        let states = try DesktopResourceRow.decode(statusFixture, kind: .pods)
        try check(states.map { DesktopPodState($0.sharedSummary) } == [.waiting, .completed, .terminating],
                  "shared Pod rows preserve phases used in the relationship inspector")

        func owner(_ kind: String, _ name: String, _ uid: String, controller: Bool = true) -> [String: Any] {
            ["kind": kind, "name": name, "uid": uid, "controller": controller]
        }
        func replica(_ name: String, uid: String, namespace: String = "qa", revision: Int? = nil,
                     managed: Bool = true) -> [String: Any] {
            var metadata: [String: Any] = ["name": name, "uid": uid, "namespace": namespace]
            if let revision { metadata["annotations"] = ["deployment.kubernetes.io/revision": String(revision)] }
            if managed { metadata["ownerReferences"] = [owner("Deployment", "checkout", "workload-" + namespace)] }
            return ["apiVersion": "apps/v1", "kind": "ReplicaSet", "metadata": metadata]
        }
        func member(_ name: String, owner: [String: Any], reason: String? = nil, namespace: String = "qa",
                    image: String = "fixture/web:1", imageID: String = "") -> [String: Any] {
            let state: [String: Any] = reason.map { ["waiting": ["reason": $0]] } ?? ["running": [:]]
            return ["apiVersion": "v1", "kind": "Pod", "metadata": ["name": name, "uid": name + "-uid", "namespace": namespace,
                        "ownerReferences": [owner]], "spec": ["containers": [["name": "web", "image": image]]],
                    "status": ["phase": "Running", "containerStatuses": [["name": "web", "state": state,
                        "ready": reason == nil, "restartCount": reason == nil ? 0 : 3, "imageID": imageID]]]]
        }
        workspace.setKind(.pods)
        _ = workspace.setNamespace(.all)
        workspace.search = ""
        workspace.warningsOnly = false
        let request = try require(workspace.request, "Pods request")
        let ready = member("web-old", owner: owner("ReplicaSet", "checkout-old", "replica-old"))
        let runtimeImage = "docker-pullable://fixture/web@sha256:" + String(repeating: "a", count: 64)
        let failing = member("web-failing", owner: owner("ReplicaSet", "checkout-new", "replica-new"),
                             reason: "CrashLoopBackOff", image: "fixture/web:2", imageID: runtimeImage)
        let independent = member("web-unmanaged", owner: owner("ReplicaSet", "checkout-new", "replica-new", controller: false))
        let otherNamespace = member("web-other", owner: owner("ReplicaSet", "checkout-new", "replica-new"), namespace: "ops")
        try fixture.writePods([ready, failing, independent, otherNamespace])
        try fixture.writeReplicaSets([replica("checkout-old", uid: "replica-old", revision: 11),
                                     replica("checkout-new", uid: "replica-new", revision: 12),
                                     replica("checkout-new", uid: "replica-new", namespace: "ops")])
        await workspace.load(request, revision: workspace.revision)
        try check(workspace.podListSections.first?.id == .replicaSets, "unverified Pod owners initially show ReplicaSets")
        await workspace.loadPodReplicaSets(request, revision: workspace.revision)
        let sections = workspace.podListSections
        let groups = sections.flatMap(\.items).compactMap { item -> DesktopPodGroup? in
            if case .group(let group) = item { return group }
            return nil
        }
        let group = try require(groups.first { $0.owner.namespace == "qa" }, "Deployment group")
        let single = try require(groups.first { $0.owner.namespace == "ops" }, "single-Pod Deployment group")
        let singlePod = try require(single.directPods.first, "single-Pod workload member")
        try check(sections.map(\.id) == [.deployments, .independent] && groups.count == 2 && group.owner.uid == "workload-qa"
                  && group.members.prioritizedPods.map(\.name) == ["web-failing", "web-old"]
                  && group.members.states == [.ready: 1, .failure: 1]
                  && single.owner.uid == "workload-ops" && single.revisions.isEmpty && single.directPods.map(\.name) == ["web-other"],
                  "group Deployments by verified identity and namespace, including a single Pod without a revision level")
        try check(single.disclosurePath(to: singlePod.id)?.map(\.id) == [single.owner],
                  "a single-Pod workload has exactly one disclosure level")
        try check(group.revisions.map(\.number) == [12, 11] && group.directPods.isEmpty
                  && group.revisions.map { $0.members.pods.map(\.name) } == [["web-failing"], ["web-old"]],
                  "separate the Pods of concurrent ReplicaSets by revision")
        let failingPod = try require(group.members.prioritizedPods.first, "failing Pod")
        let path = try require(group.disclosurePath(to: failingPod.id), "revision disclosure path")
        try check(path.map(\.id.uid) == ["workload-qa", "replica-new"]
                  && path.allSatisfy { $0.isExpanded(whenFiltering: false, override: nil) }
                  && !single.disclosure.isExpanded(whenFiltering: false, override: nil)
                  && single.disclosure.isExpanded(whenFiltering: true, override: nil)
                  && !single.disclosure.isExpanded(whenFiltering: true, override: false),
                  "reveal both ancestors of a failing Pod and open filter matches unless explicitly collapsed")

        let invoiceName = "alpha-batch-invoice-weekly-report-candidate"
        let exportName = "alpha-batch-export-weekly-report-candidate"
        let compactNameRows = try [
            member("invoice-pod", owner: owner("Job", invoiceName, "invoice")),
            member("export-pod", owner: owner("Job", exportName, "export")),
            member("other-invoice-pod", owner: owner("Job", invoiceName, "other-invoice"), namespace: "ops"),
        ].map { try require(DesktopResourceRow(kind: .pods, object: $0), "compact workload name fixture") }
        func compactNames(visible: [DesktopResourceRow]) -> [[String]] {
            DesktopPodGroup.sections(visible: visible, all: compactNameRows, replicaSets: [:]).flatMap(\.items).compactMap {
                if case .group(let group) = $0 { return group.compactOwnerNames }
                return nil
            }
        }
        let names = compactNames(visible: compactNameRows)
        try check(names.count == 3 && names[0].contains("…inv…") && names[1].contains("…exp…")
                  && names[2].contains("alph…") && compactNames(visible: Array(compactNameRows.prefix(1))) == [names[0]],
                  "compact workload names distinguish shared prefixes in a namespace and survive filtering")

        let west = "www-production-platform-west"
        let east = "www-production-platform-east"
        let sharedPods = try [west, east].map { namespace in
            try require(DesktopResourceRow(kind: .pods, object: member("pod-" + namespace,
                owner: owner("ReplicaSet", "checkout-current", "replica-" + namespace), namespace: namespace)), "namespaced Pod")
        }
        func namespacePaths(visible: [DesktopResourceRow], eastRevision: Int) throws -> [String: String] {
            let replicas = try [(west, 12), (east, eastRevision)].map { namespace, number in
                try require(DesktopResourceRow(kind: .replicasets, object: replica("checkout-current",
                    uid: "replica-" + namespace, namespace: namespace, revision: number)), "namespaced ReplicaSet")
            }
            let info = DesktopPodGroup.replicaSetInfo(replicas)
            let sections = DesktopPodGroup.sections(visible: visible, all: sharedPods, replicaSets: info)
            return sections.flatMap(\.items).reduce(into: [:]) { paths, item in
                if case .group(let group) = item, let pod = group.members.pods.first {
                    let revision = DesktopPodGroup.ownershipRevision(for: pod, workload: group.owner, replicaSets: info)
                    paths[group.owner.namespace] = group.compactOwnershipPaths(showsNamespace: true, revision: revision).fallback
                }
            }
        }
        let collisions = try namespacePaths(visible: sharedPods, eastRevision: 12)
        let filteredPath = try namespacePaths(visible: Array(sharedPods.prefix(1)), eastRevision: 12)
        let differentRevisions = try namespacePaths(visible: sharedPods, eastRevision: 11)
        try check(collisions[west] == "…w/che…" && collisions[east] == "…e/che…" && filteredPath[west] == collisions[west]
                  && differentRevisions[west] == "w…/che…" && differentRevisions[east] == "w…/che…",
                  "namespace fragments resolve only colliding paths and keep the same abbreviation after filtering")

        let fallbackSources = [
            member("cache-0", owner: owner("StatefulSet", "cache", "cache")),
            member("agent-vk5g2", owner: owner("DaemonSet", "agent", "agent")),
            member("report-wpl5m", owner: owner("Job", "report", "report")),
            member("audit-pod", owner: owner("ReplicaSet", "audit", "audit-current")),
            member("worker-pod", owner: owner("ReplicaSet", "worker", "worker-live")),
            member("unknown-pod", owner: owner("CustomController", "custom", "custom")),
        ]
        let fallbackPods = try fallbackSources.map { try require(DesktopResourceRow(kind: .pods, object: $0), "fallback Pod") }
        let visibleReplicas = try [
            replica("audit", uid: "audit-previous"), replica("worker", uid: "worker-live", managed: false)
        ].map { try require(DesktopResourceRow(kind: .replicasets, object: $0), "ReplicaSet inventory row") }
        let cpu = DesktopTableSort(column: .init(kind: .cpu))
        let memory = DesktopTableSort(column: .init(kind: .memory), order: .reverse)
        var reads = 0
        let sorted = DesktopTableSort.sorted(fallbackPods, by: [cpu, memory]) { row in
            reads += 1
            switch row.name {
            case "cache-0": return .init(cpu: "10m", memory: "1Mi")
            case "report-wpl5m": return .init(cpu: "0.01", memory: "2Mi")
            case "agent-vk5g2": return .init(cpu: "2m", memory: "1Mi")
            default: return nil
            }
        }
        try check(reads == fallbackPods.count && sorted.map(\.name) ==
                  ["audit-pod", "worker-pod", "unknown-pod", "agent-vk5g2", "report-wpl5m", "cache-0"],
                  "multi-column sorting resolves each metric once and preserves order for absent samples")
        let mixedRows = workspace.visibleRows + fallbackPods
        let mixed = DesktopPodGroup.sections(visible: mixedRows, all: mixedRows,
            replicaSets: workspace.podReplicaSets.merging(DesktopPodGroup.replicaSetInfo(visibleReplicas)) { current, _ in current })
        let replicaGroups = mixed.first { $0.id == .replicaSets }?.items.compactMap { item -> DesktopPodGroup? in
            if case .group(let group) = item { return group }
            return nil
        }
        try check(mixed.map(\.id) == [.deployments, .statefulSets, .daemonSets, .jobs, .replicaSets, .otherControllers, .independent]
                  && replicaGroups?.first?.owner.uid == "audit-current" && replicaGroups?.first?.deploymentOwnershipUnknown == true
                  && replicaGroups?.last?.owner.uid == "worker-live" && replicaGroups?.last?.deploymentOwnershipUnknown == false,
                  "sort resource categories together and distinguish unknown Deployment ownership from a verified standalone ReplicaSet")

        let crashLoop = try require(failingPod.pod?.containers.first, "crashing container")
        let healthy = try require(group.members.prioritizedPods.last?.pod?.containers.first, "healthy container")
        try check(crashLoop.declaredImage?.compactName == "web:2" && crashLoop.imageID == runtimeImage && healthy.imageID == nil,
                  "Pod JSON keeps the configured image separate from the exact runtime image ID")
        let tagged = try require(PodImageReference("registry.fixture:5000/ops/web:1.2@sha256:abcdef0123456789"), "tagged digest image")
        let untagged = try require(PodImageReference("registry.fixture:5000/ops/web"), "untagged image")
        try check(tagged.repository == "registry.fixture:5000/ops/web" && tagged.tag == "1.2"
                  && tagged.compactName == "web:1.2@sha256:abcdef0123…" && untagged.tag == nil && untagged.compactName == "web",
                  "image labels distinguish registry ports, tag, digest, and an omitted tag")
        let original = try require(failingPod.pod, "Pod image summary")
        var helper = PodResult.Container(name: "helper", role: "fixture", image: "fixture/helper:3", state: "Running", restarts: 0)
        helper.health = .init(name: helper.name, state: "Running", reason: nil, exitCode: nil, ready: true)
        var initializer = PodResult.Container(name: "setup", role: "fixture", image: "fixture/setup:4", state: "Terminated", restarts: 0)
        initializer.health = .init(name: initializer.name, state: "Terminated", reason: "Completed", exitCode: 0,
                                   ready: false, isInitialization: true)
        let withDefault = PodResult(name: original.name, uid: original.uid, restartCount: original.restartCount,
                                    ready: original.ready, reason: original.reason, fields: original.fields,
                                    containers: [crashLoop, helper, initializer], defaultContainer: "helper")
        try check(withDefault.applicationContainers.count == 2 && withDefault.primaryApplicationContainer?.declaredImage?.tag == "3",
                  "the default application container supplies the main tag, excluding init containers")
        func containerState(_ state: String, reason: String? = nil, exitCode: Int? = nil, ready: Bool? = nil) -> DesktopPodState {
            var container = healthy
            container.health = .init(name: container.name, state: state, reason: reason, exitCode: exitCode, ready: ready)
            return DesktopPodState(container: container)
        }
        try check(DesktopPodState(container: crashLoop) == .failure && DesktopPodState(container: healthy) == .ready
                  && containerState("Waiting", reason: "ContainerCreating") == .waiting
                  && containerState("Running", ready: false) == .unready
                  && containerState("Terminated", exitCode: 0) == .completed,
                  "container marks distinguish startup, readiness, failure, and successful exit")
        workspace.togglePodStatusFilter(.failure)
        try check(workspace.visibleRows.map(\.name) == ["web-failing"] && workspace.podStatusCounts == [.ready: 3, .failure: 1],
                  "a selected Pod status filters the rows while keeping the other available counts")
        workspace.togglePodStatusFilter(.ready)
        try check(workspace.visibleRows.count == 4, "selected Pod statuses are combined with OR")
        workspace.warningsOnly = true
        try check(workspace.visibleRows.map(\.name) == ["web-failing"], "only abnormal intersects the selected Pod statuses")
        workspace.togglePodStatusFilter(.failure)
        try check(workspace.visibleRows.isEmpty, "incompatible status and only-abnormal filters show an empty result")
        workspace.clearPodStatusFilters()
        let filtered = workspace.podListSections
        guard case .group(let filteredGroup)? = filtered.first?.items.first else { throw Failure(message: "Missing filtered Pod group") }
        try check(filtered.count == 1 && filteredGroup.members.totalCount == 2 && filteredGroup.members.pods.count == 1
                  && filteredGroup.revisions.map(\.number) == [12],
                  "warning filter hides unmatched revisions but keeps the group's full Pod count and nesting")
        try check(filteredGroup.disclosurePath(to: failingPod.id)?.map(\.id) == path.map(\.id),
                  "a sole filter match stays nested under both its workload and revision")
        try check(filteredGroup.members.imageVersions.map(\.label) == ["2", "1"]
                  && filteredGroup.members.imageVersions.map(\.count) == [1, 1],
                  "the group image distribution keeps both revisions when only failures are visible")
        let target = try require(filteredGroup.members.pods.first?.reference, "filtered Pod")
        let yaml = try await DesktopResourceReader.podYAML(target, in: request.connection)
        try check(yaml.contains("fixture/web:2") && yaml.contains("web-failing-uid"), "Pod YAML represents the selected resource")
        let wrongUID = DesktopResourceReference(kind: .pods, name: target.name, namespace: target.namespace, uid: "replacement")
        do {
            _ = try await DesktopResourceReader.podYAML(wrongUID, in: request.connection)
            throw Failure(message: "Replaced Pod YAML was returned")
        } catch ResourceMutationFailure.targetChanged {}
        let row = try require(workspace.rows.first { $0.reference == target }, "log target row")
        let scope = fixture.model.contextScope(for: request.connection.context)
        try check(fixture.model.saveContextSettings(displayName: nil, readOnly: true, for: scope), "fixture read-only Context")
        workspace.synchronize(with: fixture.model)
        defer {
            _ = fixture.model.saveContextSettings(displayName: nil, readOnly: false, for: scope)
            workspace.synchronize(with: fixture.model)
        }
        let connection = try require(workspace.connection, "log target connection")
        let namespace = workspace.namespace
        try check(workspace.readOnly && !workspace.presentSession(.logs(container: "missing"), for: row,
                                                                  connection: connection, namespace: namespace),
                  "the log picker rejects a container outside the selected Pod")
        try check(!workspace.presentSession(.logs(), for: row, connection: connection, namespace: .named("different")),
                  "the log picker rejects a selection from a stale namespace")
        try check(workspace.presentSession(.logs(container: "web"), for: row, connection: connection, namespace: namespace),
                  "the log picker can start log streaming in a read-only Context")
        let logs = try require(workspace.logs.first { $0.id == workspace.activeLog }, "active log tab")
        defer { workspace.closeLog(logs) }
        try await MaintenanceSmoke.wait { logs.output.contains("fixture-current") }
        logs.search = "fixture"
        logs.consoleOrigin = CGPoint(x: 8, y: 150)
        try check(workspace.presentSession(.logs(container: "web", previous: true), for: row, connection: connection, namespace: namespace)
                  && workspace.activeLog == logs.id && workspace.logs.filter { $0.target == target }.count == 1,
                  "opening the same Pod with new source options reuses its tab")
        try await MaintenanceSmoke.wait { logs.output.contains("fixture-previous") }
        try check(!logs.output.contains("fixture-current"), "switching log instances clears the prior output")
        try check(logs.search == "fixture" && logs.consoleOrigin == nil,
                  "changing the log source keeps the search but resets the viewport for the new output")
        let reconnectFixture = fixture.directory.appendingPathComponent("log-reconnect")
        try Data().write(to: reconnectFixture)
        defer { try? FileManager.default.removeItem(at: reconnectFixture) }
        logs.change(container: "web", previous: false)
        try await MaintenanceSmoke.wait { !logs.running && logs.output.contains("fixture-boundary") }
        let oldOutput = logs.output
        let oldID = logs.outputID
        logs.start(keepingOutput: true)
        try await MaintenanceSmoke.wait { !logs.running && logs.output.contains("fixture-newer") }
        try check(logs.outputID == oldID && logs.output.hasPrefix(oldOutput)
                  && logs.output.components(separatedBy: "fixture-boundary").count == 4
                  && logs.output.contains("fixture-distinct") && logs.output.contains("fixture-newer"),
                  "reconnect removes replayed copies while keeping new records at the same timestamp and preserving existing log identity")
        print("PASS Pod workload grouping, identity-checked YAML, and current, previous and reconnected logs")
    }

    @MainActor
    private static func verifyPodTroubleshooting() throws {
        func guide(phase: String, state: [String: Any] = [:], lastExit: String? = nil, ready: Bool = false,
                   nodeAssigned: Bool = false, schedulingBlocked: Bool = false,
                   warning: DesktopResourceRow? = nil) -> DesktopPodTroubleshooting? {
            var object = pod("guide", uid: "guide-uid", version: "1", phase: phase)
            var container: [String: Any] = ["name": "web", "state": state, "ready": ready, "restartCount": lastExit == nil ? 0 : 3]
            if let lastExit { container["lastState"] = ["terminated": ["reason": lastExit]] }
            var conditions = [["type": "Ready", "status": ready ? "True" : "False"]]
            if schedulingBlocked { conditions.append(["type": "PodScheduled", "status": "False", "reason": "Unschedulable"]) }
            object["status"] = ["phase": phase, "conditions": conditions, "containerStatuses": [container]]
            guard let pod = RenderedCommandResult.row(for: .pods, object: object)?.pod else { return nil }
            return .init(pod: pod, nodeAssigned: nodeAssigned, recentWarning: warning)
        }

        let restarting = ["waiting": ["reason": "CrashLoopBackOff"]]
        let crash = guide(phase: "Running", state: restarting, lastExit: "Error")
        try check(crash?.issue == .restartLoop && crash?.check == .previousLog("web"), "restart loops point to the affected container's previous logs")
        let memory = guide(phase: "Running", state: restarting, lastExit: "OOMKilled")
        try check(memory?.issue == .memory && memory?.check == .containers("web"), "previous OOM termination explains a restart loop")
        try check(guide(phase: "Pending", state: ["waiting": ["reason": "ImagePullBackOff"]])?.issue == .imagePull,
                  "image pull errors take precedence over the Pending phase")
        try check(guide(phase: "Pending", schedulingBlocked: true)?.issue == .scheduling,
                  "the PodScheduled condition identifies a scheduling failure without event access")
        try check(guide(phase: "Pending")?.issue == .pending, "ordinary Pending does not assert a scheduling failure")

        let running: [String: Any] = ["running": [:]]
        for (probe, issue) in [("Readiness", DesktopPodTroubleshooting.Issue.readinessProbe), ("Liveness", .livenessProbe), ("Startup", .startupProbe)] {
            let warning = DesktopResourceRow(kind: .events, object: [
                "metadata": ["name": "probe-event", "namespace": "qa"], "type": "Warning",
                "reason": "Unhealthy", "message": "\(probe) probe failed: timeout"
            ])
            try check(guide(phase: "Running", state: running, warning: warning)?.issue == issue, "probe evidence identifies the specific failed check")
        }
        try check(guide(phase: "Running", state: running)?.issue == .notReady, "an unready Pod without an event leaves the cause open")
        try check(guide(phase: "Running", state: running, lastExit: "OOMKilled", ready: true) == nil,
                  "a healthy Pod with a historical OOM gets no current troubleshooting warning")
        print("PASS built-in Pod troubleshooting for restarts, memory, image pull, scheduling, probes and missing evidence")
    }

    @MainActor
    private final class DeferredDiagnosis: AIModelClient {
        private var continuation: CheckedContinuation<String, Never>?
        private(set) var returned = false
        var waiting: Bool { continuation != nil }

        func complete(_ messages: [AIModelMessage]) async throws -> String {
            let result = await withCheckedContinuation { continuation = $0 }
            returned = true
            return result
        }

        func finish() {
            continuation?.resume(returning: #"{"summary":"Late answer","evidenceIDs":["S1"],"nextSteps":[],"missingInformation":null}"#)
            continuation = nil
        }
    }

    private static func verifyHistoricalGuidance(_ pod: DesktopResourceRow) async throws {
        func stamp(_ minute: Int) -> String { "2025-01-01T00:0\(minute):00Z" }
        func job(_ uid: String, _ start: Int, _ end: Int, owner: String = "plan", image: String = "worker:1",
                 retries: Int = 0) throws -> DesktopResourceRow {
            let controller: [String: Any] = ["apiVersion": "batch/v1", "kind": "CronJob", "name": "daily",
                                             "uid": owner, "controller": true]
            let container: [String: Any] = ["name": "main", "image": image, "resources": ["requests": ["cpu": "250m"]]]
            return try require(DesktopResourceRow(kind: .jobs, object: [
                "metadata": ["name": uid, "namespace": "qa", "uid": uid, "ownerReferences": [controller]],
                "spec": ["completions": 1, "template": ["spec": ["containers": [container]]]],
                "status": ["succeeded": 1, "failed": retries, "startTime": stamp(start), "completionTime": stamp(end),
                           "conditions": [["type": "Complete", "status": "True"]]]
            ]), "completed scheduled job")
        }
        let run = try job("current", 4, 7)
        let previous = try job("previous", 0, 1)
        let invalid = try [job("recreated", 0, 1, owner: "new"), job("overlap", 3, 5), job("later", 8, 9), run]
        try check(DesktopJobComparison(run, runs: invalid) == nil, "single run, recreated plans, overlaps and future runs")
        let history = try require(DesktopJobComparison(run, runs: invalid + [previous, previous]), "comparable jobs")
        try check(history.previous.count == 1 && history.median == 60 && !history.noteworthy &&
                  history.previous.first?.budget?.contains("250m") == true && previous.sharedSummary.jobRequestSummary == nil,
                  "successful job comparison stays local and distinct")
        let pair = try [previous, job("second", 1, 2)]
        let stable = pair + [try job("third", 2, 3)]
        let changed = pair + [try job("other-image", 2, 3, image: "worker:2")]
        let retried = pair + [try job("retry", 2, 3, retries: 1)]
        try check(DesktopJobComparison(run, runs: stable)?.noteworthy == true &&
                  DesktopJobComparison(run, runs: changed)?.noteworthy == false &&
                  DesktopJobComparison(run, runs: retried)?.noteworthy == false &&
                  DesktopJobComparison(run, runs: stable.map(\.sharedSummary))?.noteworthy == false,
                  "Job baselines need three complete, comparable templates without retries")

        let scaler = try require(DesktopResourceRow(kind: .horizontalpodautoscalers, object: [
            "metadata": ["name": "api", "namespace": "qa", "uid": "hpa"],
            "spec": ["targetCPUUtilizationPercentage": 50, "maxReplicas": 10,
                     "scaleTargetRef": ["kind": "Deployment", "name": "api", "apiVersion": "apps/v1"]]
        ]), "CPU autoscaler")
        func event(_ time: Int, _ size: Int, uid: String = "hpa", count: Int = 1) throws -> DesktopResourceRow {
            try require(DesktopResourceRow(kind: .events, object: [
                "metadata": ["name": "event-\(time)", "namespace": "qa", "uid": "event-\(time)"],
                "involvedObject": ["kind": "HorizontalPodAutoscaler", "apiVersion": "autoscaling/v2",
                                   "name": "api", "namespace": "qa", "uid": uid],
                "lastTimestamp": stamp(time), "reason": "SuccessfulRescale", "count": count,
                "message": "New size: \(size); reason: sample"
            ]), "scale event")
        }
        let changes = try [event(2, 5), event(3, 3), event(1, 2), event(4, 6, uid: "unrelated")]
        let trace = DesktopScaleTrace(target: scaler.reference, events: changes)
        let merged = try event(4, 6, count: 2)
        try check(trace?.reversals == 1 && trace?.points.map(\.replicas) == [2, 5, 3] &&
                  DesktopScaleTrace(target: scaler.reference, events: changes + [merged])?.reversals == 0 &&
                  DesktopScaleTrace(target: scaler.reference, events: []) == nil, "direction requires unambiguous events")

        typealias History = DesktopUsageHistory
        let scope = try require(History.Scope(row: pod, context: "local", container: "web"), "pod container")
        try ContextHistoryRegression.verify(pod: scope, scaler: scaler)
        func data(_ identity: History.Scope, times: [Int] = [0, 1, 2]) throws -> Data {
            let samples = times.map { t -> [String: Any] in
                if identity.kind == "Pod" {
                    return ["time": stamp(t), "cpuMilli": 50 + t, "memoryMiB": 90, "restarts": t]
                }
                return ["time": stamp(t), "replicas": 4, "utilizationPercent": t == 2 ? 25 : 90]
            }
            return try JSONSerialization.data(withJSONObject: [
                "scope": JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)),
                "intervalSeconds": 60, "peakStart": stamp(0), "peakEnd": stamp(2), "samples": samples
            ])
        }
        let file = try data(scope)
        let summary = try History.validate(file, for: scope, created: nil)
        try check(summary.cpu?.p95 == 52 && summary.restarts == 3 && summary.latency == nil && !summary.canPreview,
                  "short series stays observational and legacy samples use interval deltas")
        try check((try? History.validate(file, for: scope, created: .now)) == nil, "reject pre-creation samples")
        for times in [[0, 1, 2, 2], [0, 1, 2, 4], [1, 2, 3]] {
            let invalid = try data(scope, times: times)
            try check((try? History.validate(invalid, for: scope, created: nil)) == nil, "reject duplicates, gaps and missing peak")
        }
        let path = try require(DesktopCustomEventField.path("spec.items[0].name"), "event path")
        let document = "apiVersion: example.org/v1\nkind: Example\nmetadata:\n  name: api\nspec:\n  items:\n    - name: api\n"
        let position = try await ConfigurationYAMLParser.eventPosition(path, in: document)
        try check(position?.line == 7 && DesktopCustomEventField.path("metadata.annotations.secret") == nil &&
                  DesktopCustomEventField.path("spec.foo value") == nil, "only exact structured event paths")
        print("PASS scoped Job, HPA, Pod history and custom resource field guidance")
    }

    private static func verifyPageSuggestions(_ fixture: Fixture, betaPreferences: DesktopBetaPreferences) async throws {
        let addedFeatures = Set<DesktopBetaFeature>([.cluster, .rbac]).subtracting(betaPreferences.enabled)
        for feature in addedFeatures { betaPreferences.setEnabled(true, for: feature) }
        defer { for feature in addedFeatures { betaPreferences.setEnabled(false, for: feature) } }
        let page = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: betaPreferences)
        defer { page.close() }
        page.synchronize(with: fixture.model)
        _ = page.setNamespace(.named("qa"))
        page.setKind(.pods)
        let connection = try require(page.connection, "page suggestion context")
        let request = try require(page.request, "Pod page")
        await page.load(request, revision: page.revision)
        page.selection = nil
        page.search = "no-matching-pod-for-suggestion"
        page.openGlobalAI()
        let empty = try require(page.pageSuggestion, "filtered list guidance")
        try check(empty.item.action == .clearFilters && page.aiAssistant.sessions.isEmpty, "local preview keeps all session slots")
        page.search = "a-different-empty-filter"
        page.performSuggestion(empty)
        try check(page.search == "a-different-empty-filter", "equal result counts do not make two filters interchangeable")
        page.search = "diagnose"
        page.performSuggestion(empty)
        try check(page.search == "diagnose", "stale filter actions cannot clear a new search")
        let first = try require(page.pageSuggestion, "filtered pending Pod")
        page.performSuggestion(first)
        try check(page.inspectedResource?.name == "diagnose" && page.aiAssistant.scope == nil, "locate without creating a chat")
        page.listError = "unavailable"
        try check(page.pageSuggestion?.item.action == .retry, "failed read takes precedence over cached rows")
        page.listError = nil
        page.loading = true
        page.selection = nil
        try check(page.pageSuggestion?.item.action == nil, "loading cannot infer a failure")
        page.loading = false

        func inspect(_ row: DesktopResourceRow) throws {
            try check(page.inspectFoundResource(row, in: connection, workspaceNamespace: page.namespace), "open diagnostic preview")
        }
        func blocked(_ reason: String, exit: String? = nil, uid: String = "one") throws -> DesktopResourceRow {
            var object = pod("api", uid: uid, version: "1", phase: "Running")
            var container: [String: Any] = ["name": "web", "ready": false, "restartCount": 3,
                                             "state": ["waiting": ["reason": reason]]]
            if let exit {
                container["lastState"] = ["terminated": ["reason": exit, "exitCode": 137, "finishedAt": "2026-01-01T00:00:00Z"]]
            }
            object["status"] = ["phase": "Running", "containerStatuses": [container], "conditions": [["type": "Ready", "status": "False"]]]
            return try require(DesktopResourceRow(kind: .pods, object: object), "Pod fixture")
        }
        let crash = try blocked("CrashLoopBackOff", exit: "Error")
        try await verifyHistoricalGuidance(crash)
        try inspect(crash)
        let old = try require(page.pageSuggestion, "crash exit action")
        let exit = try require(CrashExit(crash), "matched crash exit")
        try check(old.item.action == .previous(exit), "exit code 137 alone is not OOMKilled")
        let scope = try require(page.aiScope(for: crash.reference, connection: connection), "scope for local investigation")
        let incident = CrashLoopCase(scope: scope, exit: exit)
        page.crashLoop = incident
        page.showingCrashLoop = true
        try check(page.pageSuggestion?.item.action == .investigation(exit, .previousLog), "diagnosis uses the original exit")
        incident.step = .compare
        try check(page.pageSuggestion?.item.action == nil, "unconfirmed causes do not offer repairs")
        incident.confirmedCause = .configuration
        try check(page.pageSuggestion?.item.action == .investigation(exit, .plan), "confirmed cause offers the existing plan")
        incident.step = .submitted
        try check(page.pageSuggestion?.item.action == .investigation(exit, .verify), "submitted is not recovered")
        incident.step = .verifying
        try check(page.pageSuggestion?.item.action == nil, "observation cannot restart itself")
        incident.step = .report
        try check(page.pageSuggestion?.item.action == .investigation(exit, .review), "report is a preview, not an export")
        page.endCrashLoop()
        try inspect(blocked("CrashLoopBackOff", exit: "OOMKilled", uid: "replacement"))
        page.performSuggestion(old)
        try check(page.logs.isEmpty && page.pageSuggestion?.item.action == .section(.resources), "same name with new UID rejects old log")
        try inspect(blocked("CrashLoopBackOff"))
        try check(page.pageSuggestion?.item.action == .section(.events), "no previous log without a matching exit")
        try inspect(blocked("ImagePullBackOff"))
        try check(page.pageSuggestion?.item.action == .section(.events), "image pull error points to events")
        var unready = pod("ready", uid: "ready", version: "1", phase: "Running")
        unready["status"] = ["phase": "Running", "conditions": [["type": "Ready", "status": "False"]],
                             "containerStatuses": [["name": "web", "ready": false, "state": ["running": [String: String]()]]]]
        let waiting = try require(DesktopResourceRow(kind: .pods, object: unready), "unready Pod")
        try check(page.resourceSuggestion(waiting)?.action == .section(.conditions), "Ready=False is not proof of restart")
        var pending = pod("unscheduled", uid: "unscheduled", version: "1", phase: "Pending")
        pending["status"] = ["phase": "Pending", "conditions": [
            ["type": "PodScheduled", "status": "False", "reason": "Unschedulable"]
        ]]
        let unscheduled = try require(DesktopResourceRow(kind: .pods, object: pending), "unschedulable Pod")
        try check(page.resourceSuggestion(unscheduled)?.button == studioText("查看调度事件"), "failed scheduling has explicit evidence")
        try inspect(blocked("CreateContainerConfigError"))
        try check(page.pageSuggestion?.item.action == .section(.references), "missing configuration points to references")
        page.aiFocus.focus(.events, in: crash.reference)
        try check(page.pageSuggestion?.item.action == .section(.conditions), "explicit section overrides the object hint")
        page.aiFocus.focus(.events, in: crash.reference, expanded: false)
        try check(page.pageSuggestion?.item.action == .section(.references), "collapse restores the resource hint")

        let metadata = ["name": "api", "namespace": "qa", "uid": "svc"]
        let service = try require(DesktopResourceRow(kind: .services, object: [
            "metadata": metadata, "spec": ["selector": ["app": "api"]]
        ]), "Service fixture")
        try inspect(service)
        func endpoints(_ total: Int, failed: Bool = false) {
            page.aiFocus.endpoints = .init(resource: service.reference, revision: page.revision, access: nil, failed: failed,
                                           counts: .init(ready: 0, total: total), backend: total > 0 ? crash.reference : nil)
        }
        endpoints(1)
        try check(page.pageSuggestion?.item.action == .related(crash.reference), "unready endpoint with Pod identity")
        endpoints(0)
        try check(page.pageSuggestion?.item.action == .section(.selectors), "empty endpoints and a selector")
        endpoints(0, failed: true)
        try check(page.pageSuggestion?.item.action == .section(.endpoints), "denied endpoint read is not zero endpoints")
        let alias = try require(DesktopResourceRow(kind: .services, object: [
            "metadata": metadata, "spec": ["type": "ExternalName", "externalName": "example.invalid"]
        ]), "DNS alias")
        try check(page.resourceSuggestion(alias)?.action == .section(.addresses), "ExternalName bypasses Pod checks")
        for kind in [DesktopResourceKind.deployments, .replicasets] {
            for desired in [0, 2] {
                let row = try require(DesktopResourceRow(kind: kind, object: [
                    "metadata": metadata, "spec": ["replicas": desired], "status": ["replicas": desired, "readyReplicas": 0]
                ]), "replica counters")
                let action = page.resourceSuggestion(row)?.action
                try check(action == (desired == 0 ? nil : .section(kind == .deployments ? .revisions : .references)),
                          "zero and under-ready replicas have distinct outcomes")
            }
        }
        let event = try require(DesktopResourceRow(kind: .events, object: [
            "metadata": metadata, "lastTimestamp": Date.now.ISO8601Format(), "reason": "BackOff",
            "involvedObject": ["kind": "Pod", "name": "api", "namespace": "qa", "uid": "one"]
        ]), "event with target")
        let podQuery = page.resourceQuery(.pods, in: connection, namespace: .named("qa"))
        let replacement = try blocked("CrashLoopBackOff", uid: "replacement")
        page.sharedLists.store(.init([replacement], revision: page.revision), for: podQuery, cost: 1)
        try check(page.resourceSuggestion(event)?.action == nil && !page.canDiagnose(event),
                  "same-name Pod with another UID cannot receive an Event diagnosis")
        page.sharedLists.store(.init([crash], revision: page.revision), for: podQuery, cost: 1)
        let staleEvent = try require(DesktopResourceRow(kind: .events, object: [
            "metadata": metadata, "lastTimestamp": Date.now.addingTimeInterval(-7200).ISO8601Format(),
            "involvedObject": ["kind": "Pod", "name": "api", "namespace": "qa", "uid": "one"]
        ]), "stale event")
        try check(!page.canDiagnose(staleEvent) && page.resourceSuggestion(staleEvent)?.action == nil,
                  "stale event remains local even when the UID matches")
        try check(page.canDiagnose(event), "recent Event matches the verified Pod")
        try check(page.resourceSuggestion(event)?.action == .diagnose(crash.reference), "an event hands off only to its valid target")
        page.aiFocus.focus(.ports, in: service.reference)
        try check(page.resourceSuggestion(service)?.action == .section(.endpoints), "service port mapping points to endpoint ports")
        page.aiFocus.focus(.ports, in: service.reference, expanded: false)
        let ingress = try require(DesktopResourceRow(kind: .ingresses, object: [
            "metadata": ["name": "gateway", "namespace": "qa", "uid": "gateway"],
            "spec": ["rules": [["host": "api.example.org", "http": ["paths": [[
                "path": "/", "pathType": "Prefix", "backend": ["service": ["name": "api", "port": ["number": 80]]]
            ]]]]]]
        ]), "ingress fixture")
        try inspect(ingress)
        try check(page.pageSuggestion?.item.action == .page(.tab(.ingressSettings)), "unbound host points to TLS settings")
        let route = try require(ingress.ingress?.rules.first, "route in fixture")
        page.aiFocus.focusRoute(route, in: ingress.reference)
        let backend = DesktopResourceReference(kind: .services, name: "api", namespace: "qa", uid: nil)
        try check(page.pageSuggestion?.item.action == .related(backend), "explicit route takes precedence over TLS summary")
        func refreshedIngress(_ destinations: [String], port: Int = 80, pathType: String = "Prefix") throws -> DesktopResourceRow {
            let paths: [[String: Any]] = destinations.map { name in
                ["path": "/", "pathType": pathType, "backend": ["service": ["name": name, "port": ["number": port]]]]
            }
            return try require(DesktopResourceRow(kind: .ingresses, object: [
                "metadata": ["name": "gateway", "namespace": "qa", "uid": "gateway", "resourceVersion": "2"],
                "spec": ["rules": [["host": "api.example.org", "http": ["paths": paths]]]]
            ]), "refreshed routes")
        }
        let reordered = try refreshedIngress(["other", "api"])
        let changedRoute = try refreshedIngress(["other"])
        let ambiguous = try refreshedIngress(["api", "api"])
        try check(page.resourceSuggestion(reordered)?.action == .related(backend),
                  "selected route follows the same tuple after reordering")
        try check(page.resourceSuggestion(changedRoute)?.action == nil && page.resourceSuggestion(ambiguous)?.action == nil,
                  "removed or ambiguous routes cannot inherit the first backend")
        let changedPort = try refreshedIngress(["api"], port: 8080)
        let changedMatch = try refreshedIngress(["api"], pathType: "Exact")
        let defaultOnly = try require(DesktopResourceRow(kind: .ingresses, object: [
            "metadata": ["name": "gateway", "namespace": "qa", "uid": "gateway", "resourceVersion": "3"],
            "spec": ["defaultBackend": ["service": ["name": "api", "port": ["number": 80]]]]
        ]), "default backend only")
        for candidate in [changedPort, changedMatch, defaultOnly] {
            let suggestion = try require(page.resourceSuggestion(candidate), "reselect changed route")
            try check(suggestion.action == nil && suggestion.message.contains("重新选择"),
                      "a changed port, path type or default backend cannot inherit the old route")
        }
        page.inspectorTab = .ingressSettings
        try check(page.resourceSuggestion(defaultOnly) == nil, "C22 no TLS warning when no Host lacks a binding")
        page.inspectorTab = .overview
        page.aiFocus.focusOutput(.yaml, in: ingress.reference)
        try check(page.pageSuggestion?.item.action == .section(.events), "Ingress YAML prioritizes controller events over the previous route")
        page.aiFocus.focusRoute(route, in: ingress.reference)
        try check(page.pageSuggestion?.item.action == .related(backend), "explicit route focus supersedes YAML")
        page.aiFocus.focusOutput(.describe, in: ingress.reference)
        page.aiFocus.focus(.conditions, in: crash.reference)
        try check(page.aiFocus.raw == nil, "a newly focused section supersedes raw output")
        let secret = try require(DesktopResourceRow(kind: .secrets, object: [
            "metadata": ["name": "credentials", "namespace": "qa", "uid": "secret"],
            "data": ["sensitive-key": "dmFsdWU="]
        ]), "Secret fixture")
        try inspect(secret)
        let local = try require(page.pageSuggestion, "local Secret guidance")
        try check(local.item.question == nil && local.item.action == .page(.tab(.relations)) &&
                  !String(describing: local).contains("sensitive-key") && !String(describing: local).contains("dmFsdWU="),
                  "Secret guidance excludes key names, values and model prompts")
        try inspect(service)
        page.performSuggestion(local)
        try check(page.inspectorTab != .relations, "old detail action cannot change replacement inspector")
        let coverage = DesktopPulseGuidance(identity: page.inventoryAccess.identity, namespace: page.namespace,
                                           revision: page.revision, failures: [], coverage: ["1/3"], targets: [], stamps: [])
        page.aiFocus.pulse = coverage
        try check(page.pulseSuggestion?.details == ["1/3"] && page.pulseSuggestion?.action == nil, "partial coverage stays unknown")
        page.aiFocus.pulse = .init(identity: UUID(), namespace: page.namespace, revision: page.revision,
                                   failures: [], coverage: [], targets: [crash.reference], stamps: [])
        try check(page.pulseSuggestion == nil, "previous environment cannot expose overview targets")
        let groupID = UUID(), buffer = UUID()
        let summary = DesktopGroupLogFocus(id: groupID, output: buffer, pod: nil, revision: nil, visible: 2, failed: 1,
                                           total: 3, truncated: true, errors: [crash.reference], revisions: ["#3": 2], lines: 2)
        let group = page.groupSuggestion(summary)
        try check(group.action == .page(.singleLog(groupID, buffer, crash.reference)) && group.question == nil &&
                  group.details == ["#3 · 2"], "group summary narrows to a single Pod without attaching logs")
        let lists = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: betaPreferences)
        defer { lists.close() }
        lists.synchronize(with: fixture.model)
        _ = lists.setNamespace(.named("qa"))
        lists.setKind(.deployments)
        let timedOut = try require(DesktopResourceRow(kind: .deployments, object: [
            "metadata": ["name": "web", "namespace": "qa", "uid": "deploy", "generation": 2],
            "spec": ["replicas": 3],
            "status": ["observedGeneration": 2, "replicas": 3, "readyReplicas": 1,
                       "conditions": [["type": "Progressing", "status": "False", "reason": "ProgressDeadlineExceeded"]]]
        ]), "rollout failure")
        try check(lists.inventorySuggestion([timedOut], title: "qa")?.action == .page(.blocked),
                  "blocked deployment offers a list filter")
        lists.setKind(.replicasets)
        let retired = try require(DesktopResourceRow(kind: .replicasets, object: [
            "metadata": metadata, "spec": ["replicas": 0], "status": ["replicas": 0, "readyReplicas": 0]
        ]), "zero replica revision")
        try check(lists.inventorySuggestion([retired], title: "qa") == nil, "retired revisions stay quiet")
        lists.setKind(.persistentvolumeclaims)
        let bound = try require(DesktopResourceRow(kind: .persistentvolumeclaims, object: [
            "metadata": metadata, "spec": ["volumeName": "pv-api"], "status": ["phase": "Bound"]
        ]), "unsampled volume")
        try check(lists.inventorySuggestion([bound], title: "qa")?.action == .page(.volumes(.missingMetrics)),
                  "missing volume metrics are not zero utilization")
        let rolling = try require(DesktopResourceRow(kind: .deployments, object: [
            "metadata": metadata, "spec": ["replicas": 5, "strategy": ["type": "RollingUpdate",
                "rollingUpdate": ["maxSurge": "25%", "maxUnavailable": "25%"]]]
        ]), "rolling capacity")
        try check(rolling.rolloutCapacity?.peak == 7 && rolling.rolloutCapacity?.minimum == 4 &&
                  timedOut.rolloutCapacity == nil, "round surge up, unavailable down, preserve missing limits")
        lists.setKind(.daemonsets)
        let gap = try require(DesktopResourceRow(kind: .daemonsets, object: [
            "metadata": metadata, "status": ["desiredNumberScheduled": 8, "currentNumberScheduled": 7, "numberReady": 6]
        ]), "daemon coverage")
        let full = try require(DesktopResourceRow(kind: .daemonsets, object: [
            "metadata": metadata, "status": ["desiredNumberScheduled": 2, "currentNumberScheduled": 2, "numberReady": 2]
        ]), "fully covered node subset")
        try check(lists.inventorySuggestion([gap], title: "qa")?.action == .select(gap.reference) &&
                  lists.inventorySuggestion([full], title: "qa") == nil, "daemon coverage uses desired nodes only")
        let suspended = try require(DesktopResourceRow(kind: .cronjobs, object: [
            "metadata": metadata, "spec": ["schedule": "*/5 * * * *", "suspend": true, "concurrencyPolicy": "Forbid"]
        ]), "suspended schedule")
        try check(lists.extendedDetail(suspended, title: "qa", section: nil)?.action == .section(.schedule) &&
                  suspended.cronTiming?.replacingExpression("0 * * * *").concurrencyPolicy == "Forbid",
                  "suspended schedules retain concurrency policy, no missed run assertion")
        let broad = try require(DesktopResourceRow(kind: .roles, object: [
            "metadata": metadata, "rules": [["apiGroups": [""], "resources": ["*"], "verbs": ["*"]],
                                           ["apiGroups": [""], "resources": ["pods"], "verbs": ["list"]]]
        ]), "wildcard role")
        try check(broad.access?.wildcardCount == 1 && lists.extendedDetail(broad, title: "qa", section: nil)?.action == .page(.tab(.relations)),
                  "count wildcard rules once and trace grants")
        func quota(used: String?) -> DesktopResourceQuota {
            .init(metadata: .init(name: "pods", namespace: "qa", uid: "budget"),
                  spec: .init(hard: ["pods": "40"], scopes: nil, scopeSelector: nil),
                  status: .init(hard: nil, used: used.map { ["pods": $0] }))
        }
        try check(quota(used: "31").podHeadroom(adding: 10)?.deficit == 1 &&
                  quota(used: "41").podHeadroom(adding: 2)?.deficit == 3 &&
                  quota(used: "40").podHeadroom(adding: 1)?.left == 0 && quota(used: nil).podHeadroom(adding: 1) == nil,
                  "quota distinguishes unavailable, exhausted and already over budget")
        lists.setKind(.namespaces)
        let nsRow = try require(DesktopResourceRow(kind: .namespaces, object: [
            "metadata": ["name": "qa", "uid": "ns-qa"], "status": ["phase": "Active"]
        ]), "namespace with scoped quota")
        let nsRequest = try require(lists.request, "namespace request")
        lists.apply([nsRow], request: nsRequest)
        lists.selection = nsRow.id
        lists.showResourceInspector()
        lists.aiFocus.clusterTab = (nsRow.reference, .quota)
        let stamp = lists.inventoryAccess.stamp(for: .list(.resourceQuota, namespace: .named("qa")))
        lists.scopedQuotas = .init(source: nsRow.reference, revision: lists.revision, access: stamp, rows: [quota(used: "31")])
        let previewQuota = try require(lists.resourceSuggestion(nsRow), "scoped quota preview")
        try check(previewQuota.action == .page(.previewQuota("budget")), "inspector and assistant agree on scoped quota")
        lists.performPageAction(.previewQuota("budget"), source: nsRow.reference)
        lists.aiFocus.quotaPreview?.extra = 10
        try check(lists.aiFocus.quotaPreview?.id == "budget" && lists.resourceSuggestion(nsRow)?.message.contains("还缺 1") == true,
                  "scoped quota preview uses the same 31 of 40 and 10 additional Pods")
        lists.scopedQuotas = .init(source: nsRow.reference, revision: lists.revision - 1, access: stamp, rows: [quota(used: "31")])
        try check(lists.visibleQuotas(for: nsRow.reference) == nil, "stale scoped quota is unavailable")
        lists.setKind(.horizontalpodautoscalers)
        try check(lists.kind == .horizontalpodautoscalers, "HPA suggestions require the cluster page to be enabled")
        let missingMetrics = try require(DesktopResourceRow(kind: .horizontalpodautoscalers, object: [
            "metadata": metadata, "spec": ["maxReplicas": 10], "status": ["conditions": [
                ["type": "ScalingActive", "status": "False", "reason": "FailedGetResourceMetric"]
            ]]
        ]), "autoscaler missing metrics")
        try check(lists.inventorySuggestion([missingMetrics], title: "qa")?.action == .select(missingMetrics.reference),
                  "metrics failure can be located without treating it as a zero reading")
        try inspect(missingMetrics)
        try check(page.resourceSuggestion(missingMetrics)?.action == .section(.events),
                  "generic HPA inspector targets events instead of an unavailable cluster subtab")
        let changed = try await DesktopHelmComparison.paths(previous: "config:\n  token: hidden-before\n",
                                                            current: "config:\n  token: hidden-after\n", tab: .values)
        try check(changed == ["/config/token"], "Helm returns paths only")
        let one = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\ndata:\n  token: old\n"
        let two = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\n"
        let paths = try await DesktopHelmComparison.paths(previous: one + "---\n" + two,
            current: two + "---\n" + one.replacingOccurrences(of: "old", with: "new"), tab: .manifest)
        try check(paths.count == 1 && paths.first?.hasSuffix("/data/token") == true,
                  "manifest order stays independent of changed paths")
        print("PASS extended page guidance, rollout capacity, daemon coverage, cron, roles and local Helm paths")
        try check(page.aiAssistant.sessions.isEmpty, "all previews remain local")
        try inspect(crash)
        let review = try require(page.pageSuggestion, "evidence preview")
        page.reviewSuggestion(review)
        try check(page.aiAssistant.page == .evidence && page.aiAssistant.scope?.pod == crash.reference &&
                  page.aiAssistant.current.timeline.attempts.isEmpty, "review opens evidence without sending")
        let logs = DesktopLogSession(connection: connection, target: crash.reference, containers: ["web"],
                                     container: "web", previous: false)
        page.logs.append(logs)
        page.activeLog = logs.id
        page.showSessions(.logs)
        let selection = DesktopAIFocus.Log(id: logs.id, output: logs.outputID, container: logs.container, previous: false,
                                           selection: NSRange(location: 0, length: 4), state: .following, empty: false, truncated: true)
        page.aiFocus.visibleLog = selection
        try check(page.pageSuggestion?.item.action == .explain(selection), "only the active log selection takes precedence")
        try inspect(service)
        page.aiFocus.log = logs.id
        try check(page.pageSuggestion?.item.source == crash.reference && page.inspectedResource == service.reference,
                  "C04 explicitly reselecting the Pod log retains a different inspector")
        endpoints(0)
        for tab in [DesktopInspectorTab.events, .relations, .yaml, .describe, .overview] {
            page.aiFocus.log = logs.id
            try check(page.pageSuggestion?.item.action == .explain(selection), "C04 preserved log selection before \(tab)")
            page.inspectorTab = tab
            try check(page.aiFocus.log == nil && page.aiPageTarget == service.reference &&
                      page.pageSuggestion?.item.source == service.reference && page.aiAssistant.scope?.pod == crash.reference,
                      "C04 \(tab) must focus the Service without retargeting the Pod conversation")
        }
        page.aiFocus.log = logs.id
        page.aiFocus.focus(.ports, in: service.reference)
        try check(page.aiPageTarget == service.reference && page.pageSuggestion?.item.action == .section(.endpoints) &&
                  page.aiFocus.visibleLog == selection && page.aiAssistant.scope?.pod == crash.reference,
                  "C04 focused ports use the Service and preserve the Pod and its selection")
        page.aiFocus.log = logs.id
        logs.setInScope(false)
        try check(page.pageSuggestion?.item.action != .explain(selection), "out of scope log cannot be attached")
        page.closeLog(logs)
        page.aiAssistant.question = "retain this text"
        page.aiAssistant.current.targetPinned = true
        try inspect(service)
        try check(page.aiAssistant.keepsResourceTarget && page.aiAssistant.scope?.pod == crash.reference &&
                  page.aiAssistant.question == "retain this text", "browsing preserves the pinned target and draft")
        page.aiAssistant.page = .conversation
        let handoff = try require(page.currentAIHandoff, "C05 same-name Service handoff")
        try check(handoff.viewed == service.reference && handoff.destination == service.reference &&
                  !handoff.previewsPage && service.reference.aiDisplayTarget != crash.reference.aiDisplayTarget,
                  "C05 same-name Pod and Service remain distinct")
        try inspect(secret)
        let localOnly = try require(page.currentAIHandoff, "C05 local-only handoff")
        try check(localOnly.viewed == secret.reference && localOnly.destination == nil && !localOnly.previewsPage &&
                  page.aiAssistant.question == "retain this text" && page.aiAssistant.scope?.pod == crash.reference,
                  "C05 Secret remains local beside a separate Pod draft")
        page.toggleAIPin()
        try check(!page.aiAssistant.current.targetPinned && page.currentAIHandoff?.previewsPage == false,
                  "C06 unpin must preserve a draft")
        page.aiAssistant.question = ""
        page.aiAssistant.current.phase = .collecting
        try check(page.currentAIHandoff?.previewsPage == false, "C06 pending collection must stay on A")
        page.aiAssistant.current.phase = .idle
        page.toggleAIPin()
        try check(page.currentAIHandoff?.previewsPage == false, "C06 blank pinned session remains on A")
        page.toggleAIPin()
        try check(page.currentAIHandoff?.previewsPage == true, "C06 blank unpinned session follows B")
        page.aiAssistant.current.investigation = .init(id: UUID(), question: "Inspect A")
        page.toggleAIPin()
        page.toggleAIPin()
        try check(page.currentAIHandoff?.previewsPage == false && page.aiAssistant.current.investigation?.active == true,
                  "C06 unpinning must not detach an investigation")
        page.aiAssistant.current.investigation?.phase = .completed
        try check(page.currentAIHandoff?.previewsPage == true, "C08 idle follows a local-only resource")
        page.aiAssistant.current.investigation = nil
        try inspect(event)
        try check(page.pageSuggestion?.item.action == .diagnose(crash.reference) && page.currentAIHandoff == nil,
                  "an Event keeps the matching Pod conversation available for its verified target")
        page.aiFocus.focusOutput(.yaml, in: event.reference)
        try check(page.currentAIHandoff?.previewsPage == true, "raw Event fields have no implicit diagnosis target")
        page.aiAssistant.current.targetPinned = true
        _ = page.setNamespace(.named("ops"))
        page.reviewSuggestion(review)
        try check(page.aiAssistant.expired && !page.aiAssistant.current.targetPinned && page.aiAssistant.sessions.isEmpty,
                  "environment change invalidates old suggestions and pins")
        print("PASS local page diagnostics, active selection, snapshot and scope guards, pinned drafts and investigation stages")
    }

    private static func verifyAIAssistant(_ workspace: DesktopWorkspace, fixture: Fixture,
                                          betaPreferences: DesktopBetaPreferences) async throws {
        let connection = try require(workspace.connection, "AI workspace connection")
        let target = DesktopResourceReference(kind: .pods, name: "diagnose", namespace: "qa", uid: "diagnosis-pod")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "1", phase: "Pending")])
        let row = try await DesktopResourceReader.row(target, in: connection)
        try check(workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspace.namespace), "open diagnostic Pod in Finder")
        workspace.showAssistant()
        try check(workspace.pageSuggestion == nil, "no guidance with AI disabled")
        try check(!workspace.shows(.aiAssistant) && !workspace.isAssistantVisible && workspace.aiAssistant.scope == nil
                  && !workspace.canAnalyzeInspectedPod, "AI is disabled by default")
        betaPreferences.setEnabled(true, for: .aiAssistant)
        try check(!workspace.isAssistantVisible, "enabling AI leaves the console closed")
        try await verifyPageSuggestions(fixture, betaPreferences: betaPreferences)
        let assistant = workspace.aiAssistant
        let configuration = try AIProviderConfiguration.api(.init(address: "https://model.example.invalid/v1/chat/completions",
                                                                  model: "fixture-model"))
        let client = AIAssistantRegression.ModelFixture()
        workspace.openLog(row, container: "web")
        let logSession = try require(workspace.logs.first(where: { $0.target == target }), "diagnostic log session")
        try await MaintenanceSmoke.wait { logSession.output.contains("fixture-end") }
        workspace.hideSessions()
        logSession.regularExpression = true
        logSession.search = "["
        let logIssue = DesktopSessionIssueTarget.log(logSession.id, .search)
        try check(workspace.sessionIssues.contains { $0.target == logIssue && $0.severity == .attention },
                  "collapsed logs report an invalid regular expression")
        workspace.showSessionIssue(logIssue)
        try check(workspace.panes.sessionsVisible && workspace.activeLog == logSession.id && workspace.sessionIssueDetail == logIssue,
                  "the log badge selects the corresponding session and detail")
        logSession.search = ""
        logSession.regularExpression = false
        workspace.dismissSessionIssue()
        try check(!workspace.sessionIssues.contains { $0.target == logIssue }, "correcting the search clears its warning")
        try check(!workspace.canAttachLogToAssistant(logSession), "log attachments cannot open AI")
        for width: CGFloat in [759, 760, 761, 859, 860, 899] {
            workspace.updateAssistantLayout(width: width)
            try check(workspace.panes.compactAssistantLayout, "No squeezing into unusable half-width panes around 760 pt")
        }
        workspace.updateAssistantLayout(width: 900)
        workspace.updateAssistantLayout(width: 860)
        try check(!workspace.panes.compactAssistantLayout, "Docking avoids flickering near the breakpoint")
        workspace.updateAssistantLayout(width: 1000)
        var layout = DesktopPaneState()
        try check(layout.assistantWidth(in: 860) == 420 && layout.assistantWidth(in: 1400) == 480,
                  "AI sidebar preserves the resource area and bounds its default width")
        layout.preferredAssistantWidth = 900
        try check(layout.assistantWidth(in: 950) == 510 && layout.assistantWidth(in: 1450) == 640,
                  "Dragging the sidebar cannot squeeze the resource list")
        workspace.showAssistant()
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(workspace.isAssistantVisible && workspace.isInspectorVisible && assistant.scope?.pod == target,
                  "the top AI entry scopes the console to the inspected Pod and leaves the inspector visible")
        try check(workspace.sessionTab == .logs && workspace.isSessionContentVisible && workspace.activeLog == logSession.id,
                  "wide mode shows the active logs beside AI")
        try check(assistant.snapshot?.collectedEvents == false && assistant.snapshot?.warningCount == nil,
                  "opening diagnosis does not request optional events")
        assistant.submit(configuration, mode: .next, client: client)
        let readPlan = try require(assistant.current.taskPlan, "requested event access")
        assistant.approveMaterials(readPlan.selection)
        try await MaintenanceSmoke.wait { assistant.current.approval != nil }
        assistant.cancelApproval()
        try check(assistant.snapshot?.notices.contains(studioText("没有读取 Warning 事件的权限。")) == true,
                  "an event permission error is visible without exposing stderr")
        try fixture.writeAIWarning(for: target)
        assistant.refresh()
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(assistant.snapshot?.collectedEvents == false && assistant.snapshot?.warningCount == nil,
                  "refresh does not reuse a previous permission to read Warning events")
        assistant.submit(configuration, mode: .next, client: client)
        let retryPlan = try require(assistant.current.taskPlan, "fresh event permission after refresh")
        assistant.approveMaterials(retryPlan.selection)
        try await MaintenanceSmoke.wait { assistant.current.approval != nil }
        assistant.cancelApproval()
        try check(assistant.snapshot?.warningCount == 1 && assistant.snapshot?.status.title == row.presentationStatus.title,
                  "diagnosis overview uses status and Warning events from the captured Pod")
        let preview = try require(assistant.snapshot?.evidence.first, "Pod status preview")
        try check(assistant.snapshot?.evidence.contains(where: { $0.kind == .event }) == true,
                  "a Warning event is available for preview")
        assistant.excluded.insert(.event)
        let beforeSend = await client.requests
        try check(beforeSend.isEmpty, "opening and previewing does not call the model")
        assistant.question = "Check this Pod api_key=synthetic-secret"
        assistant.send(configuration: configuration, client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let first = await client.requests
        let request = try require(first.first?.last?.content, "model request")
        try check(request.contains(preview.id) && request.contains("[REDACTED]")
                  && !request.contains("synthetic-secret") && !request.contains("fixture-warning-message"),
                  "the model receives only the redacted question and approved evidence")
        try check(assistant.turns.first?.diagnosis.evidenceIDs == [preview.id], "diagnosis cites the captured evidence")
        let scope = try require(assistant.scope, "AI scope")
        let peer = DesktopResourceReference(kind: .pods, name: "peer", namespace: "qa", uid: "peer-uid")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "1", phase: "Pending"),
                               pod(peer.name, uid: "peer-uid", version: "1", phase: "Running")])
        try await AIConversationRegression.run(scope: scope, peer: peer, defaults: fixture.defaults, configuration: configuration)
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "1", phase: "Pending")])
        assistant.question = "Follow-up draft"
        workspace.openAIWorkbench()
        try check(workspace.showsAIWorkbench && !workspace.isSessionContentVisible && workspace.activeLog == logSession.id,
                  "The AI workbench keeps the log session mounted")
        workspace.showQuickAssistant()
        workspace.panes.sessionPaneExpanded = true
        try check(workspace.showsAssistantSidebar && workspace.isSessionContentVisible
                  && assistant.question == "Follow-up draft", "Expanding the console keeps the sidebar and draft")
        workspace.panes.sessionPaneExpanded = false
        let opened = await workspace.revealAIPod(scope, tab: .events)
        try check(opened && workspace.isInspectorVisible && workspace.isAssistantVisible && workspace.inspectorTab == .events,
                  "event citation opens the scoped Pod inspector while leaving AI visible")
        workspace.updateAssistantLayout(width: 640)
        try check(workspace.isAssistantVisible && !workspace.isSessionContentVisible && workspace.isInspectorVisible,
                  "compact AI covers the original page and keeps the inspector")
        workspace.showSessions(.logs)
        try check(!workspace.isAssistantVisible && workspace.isSessionContentVisible,
                  "selecting the logs tab in narrow mode reveals the original console")
        workspace.showQuickAssistant()
        try check(assistant.turns.count == 1 && assistant.question == "Follow-up draft" && assistant.page == .conversation,
                  "switching back to AI keeps the conversation, its page and the unsent draft")
        workspace.updateAssistantLayout(width: 1000)
        try check(workspace.isAssistantVisible && workspace.isSessionContentVisible && assistant.question == "Follow-up draft",
                  "resizing back to a wide window restores both panels without changing the draft")
        workspace.closeRightPane()
        try check(!workspace.isInspectorVisible && workspace.isAssistantVisible, "closing the inspector leaves AI open")
        workspace.showResourceInspector()
        workspace.hideAssistant()
        try check(workspace.isInspectorVisible && workspace.isSessionContentVisible && !workspace.isAssistantVisible,
                  "closing AI leaves the inspector and the previously open logs")
        workspace.showAssistant()
        try check(assistant.question == "Follow-up draft", "reopening AI preserves the draft")
        assistant.send(configuration: configuration, client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        assistant.question = "Another follow-up"
        assistant.send(configuration: configuration, client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let conversation = await client.requests
        try check(assistant.turns.count == 3 && conversation.last?.filter { $0.role == "assistant" }.count == 2,
                  "conversation keeps earlier turns and uses the latest matching answers for model context")

        assistant.question = "Follow-up"
        try fixture.writePods([pod(target.name, uid: "replacement-pod", version: "2", phase: "Running")])
        assistant.send(configuration: configuration, client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let afterReplacement = await client.requests
        try check(afterReplacement.count == 3 && assistant.issue != nil,
                  "a Pod replaced after preview cannot send evidence to the model")
        // Keep the original restored draft intact for the log-attachment recovery check below.
        let archiveReview = DesktopAIAssistant(isEnabled: true, defaults: fixture.defaults)
        defer { archiveReview.close() }
        let beforeReplacement = try require(assistant.snapshot, "original Pod snapshot")
        archiveReview.cachedStatus = { _ in beforeReplacement }
        archiveReview.open(scope)
        archiveReview.question = "Explain the historical snapshot"
        archiveReview.submit(configuration, mode: .next, client: client)
        let historical = try require(archiveReview.current.approval, "historical confirmation")
        archiveReview.confirmApproval(historical)
        await archiveReview.current.task?.value
        let historicalRequests = await client.requests
        try check(historical.plan.historical && historicalRequests.count == 3 &&
                  archiveReview.timeline.attempts.last?.reads.last?.result == .changed &&
                  archiveReview.timeline.attempts.last?.outcome == .blocked,
                  "historical submission cannot bypass a replaced Pod's identity check")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "3", phase: "Running")])
        let reviewer = DesktopAIAssistant(isEnabled: true, defaults: fixture.defaults)
        defer { reviewer.close() }
        let reviewClient = AIAssistantRegression.ModelFixture()
        reviewer.open(scope)
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        let live = DesktopAIAssistant(isEnabled: true, defaults: fixture.defaults)
        defer { live.close() }
        live.open(scope)
        await live.current.task?.value
        live.excluded = [.event, .log]
        live.question = "inspect status only"
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "4", phase: "Pending")])
        live.submit(configuration, mode: .next, client: reviewClient)
        live.question = "independent draft"
        try await MaintenanceSmoke.wait { live.current.approval != nil }
        let refreshed = try require(live.current.approval, "changed target confirmation")
        let sentBeforeApproval = await reviewClient.requests
        try check(sentBeforeApproval.isEmpty && refreshed.input.evidence.first?.text.contains("Pending") == true &&
                  live.current.refreshSummary?.isEmpty == false && live.question == "independent draft",
                  "preflight change must refresh the evidence and present the difference without sending")
        live.cancelApproval()
        try check(live.current.queue.first?.text == "inspect status only" && live.question == "independent draft",
                  "cancelling a changed snapshot cannot replace the next draft")
        live.withdraw(try require(live.current.queue.first?.id, "queued draft"))
        live.refresh()
        await live.current.task?.value
        live.question = "review status only"
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "5", phase: "Running")])
        live.submit(configuration, mode: .next, client: AIAssistantRegression.ModelFixture())
        try await MaintenanceSmoke.wait { live.current.approval != nil }
        live.confirmApproval(try require(live.current.approval, "rechecked snapshot confirmation"))
        await live.current.task?.value
        try check(live.timeline.questions.first?.attempts.map(\.outcome) == [.blocked, .success] &&
                  live.turns.last?.questionOrdinal == 2, "preflight refresh keeps both attempts under one question")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "6", phase: "Pending")])
        reviewer.send(configuration: configuration, client: reviewClient)
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        let blockedRequests = await reviewClient.requests
        try check(reviewer.needsReview && blockedRequests.isEmpty, "same UID state change requires explicit snapshot review")
        reviewer.send(configuration: configuration, client: reviewClient, historical: true)
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        try check(reviewer.turns.first?.input.evidence.first?.text.contains("Running") == true, "explicit historical analysis keeps original evidence")
        try check(reviewer.savedReports.isEmpty && reviewer.turns.first?.historical == true, "saving a report requires explicit action")
        reviewer.saveLatestReport()
        reviewer.saveLatestReport()
        try check(reviewer.savedReports.count == 1 && reviewer.savedReports.first?.text.contains("fixture-warning-message") == false,
                  "local reports omit raw evidence and deduplicate a turn")
        let report = try require(reviewer.savedReports.first, "saved report")
        reviewer.deleteReport(report.id)
        try check(reviewer.savedReports.isEmpty, "local reports can be removed independently of the conversation")
        reviewer.refresh()
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        reviewer.question = "What changed?"
        let changed = try require(reviewer.preview(for: configuration), "updated request")
        try check(changed.historyCount == 0 && changed.input.previousObservations.contains { $0.contains("Running") && $0.contains("Pending") },
                  "refresh includes deterministic changes without stale model answers")
        reviewer.excluded.insert(.status)
        try check(reviewer.preview(for: configuration)?.input.previousObservations.isEmpty == true,
                  "excluding status also removes historical state")
        reviewer.excluded.remove(.status)
        reviewer.includeHistory = false
        try check(reviewer.preview(for: configuration)?.input.previousObservations.isEmpty == true, "history preference controls comparisons")
        reviewer.offlineOnly = true
        reviewer.send(configuration: configuration, client: reviewClient)
        let offlineRequests = await reviewClient.requests
        try check(offlineRequests.count == 1 && reviewer.phase == .idle, "offline only blocks an injected network client")
        reviewer.offlineOnly = false
        reviewer.confirmExternal = true
        reviewer.send(configuration: configuration, client: reviewClient)
        try check(reviewer.issue != nil && reviewer.phase == .idle, "network send requires explicit review")
        let frozen = try require(reviewer.preview(for: configuration), "frozen confirmation")
        reviewer.question = "new question"
        reviewer.sendConfirmed(configuration: configuration, historical: false, preview: frozen)
        try check(reviewer.issue == studioText("发送内容已变化，请重新预览。"), "an edited draft invalidates earlier confirmation")
        reviewer.confirmExternal = false
        let log = try require(logSession.aiEvidence(text: "fixture-repeat", selectedLines: [2]), "temporary log")
        reviewer.open(scope, log: log)
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        reviewer.strictPrivacy = true
        try check(reviewer.preview(for: configuration)?.canSend == false, "old log requires reattachment under stricter rules")
        reviewer.excluded.insert(.log)
        try check(reviewer.preview(for: configuration)?.canSend == true, "deselecting the log permits a status-only request")
        reviewer.strictPrivacy = false

        let replica = DesktopResourceReference(kind: .replicasets, name: "ai-replica", namespace: "qa", uid: "replica-id")
        try fixture.writeReplicaSets([["apiVersion": "apps/v1", "kind": "ReplicaSet",
            "metadata": ["name": replica.name, "uid": "replica-id", "namespace": "qa", "resourceVersion": "1"],
            "spec": ["replicas": 2], "status": ["replicas": 1, "readyReplicas": 0]]])
        let owner: [String: Any] = ["kind": "ReplicaSet", "name": replica.name, "uid": "replica-id", "controller": true,
                                    "apiVersion": "apps/v1"]
        var child = pod("private-child", uid: "child-id", version: "1", phase: "Pending")
        child["metadata"] = ["namespace": "qa", "name": "private-child", "uid": "child-id", "ownerReferences": [owner]]
        try fixture.writePods([child, pod("unrelated", uid: "other-id", version: "1", phase: "Running")])
        reviewer.open(.init(connection: connection, workspaceNamespace: workspace.namespace, pod: replica))
        try await MaintenanceSmoke.wait { reviewer.phase == .idle }
        try check(reviewer.snapshot?.collectedRelations == false, "defer reading child resources until approved")
        reviewer.submit(configuration, mode: .next, client: reviewClient)
        let relationPlan = try require(reviewer.current.taskPlan, "requested relation access")
        reviewer.approveMaterials(relationPlan.selection)
        try await MaintenanceSmoke.wait { reviewer.current.approval != nil }
        let aggregate = try require(reviewer.current.approval, "ReplicaSet request")
        reviewer.cancelApproval()
        let related = try require(aggregate.input.evidence.first { $0.id == "S2" }, "ReplicaSet child status")
        try check(aggregate.input.resourceKind == "ReplicaSet" && related.text.contains("Pod × 1")
            && !related.text.contains("private-child") && !related.text.contains("Running")
            && aggregate.input.evidence.filter { $0.kind == .event }.map(\.id) == ["E0"]
            && reviewer.snapshot?.warningCount == 0
            && !aggregate.input.evidence.contains { $0.text.contains("fixture-warning-message") },
                  "only matching owner UIDs enter summaries, with a zero result for the unrelated event")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "5", phase: "Running")])
        let rawOutput = logSession.output
        try check(logSession.wrap && logSession.timestampMode == .hideKubernetes
                  && rawOutput.contains("2026-01-01T12:00:00Z")
                  && !logSession.displayedOutput.contains("2026-01-01T12:00:00Z"),
                  "new sessions wrap long lines and hide Kubernetes timestamps by default")
        logSession.timestampMode = .original
        try check(logSession.displayedOutput == rawOutput, "timestamp display can be switched back to the original output")
        logSession.timestampMode = .hideKubernetes
        try check(logSession.output == rawOutput && !logSession.displayedOutput.contains("2026-01-01T12:00:00Z"),
                  "changing timestamp presentation keeps the raw log buffer for citation and export")
        workspace.attachLogToAssistant(logSession, text: "fixture-repeat", selectedLines: [2])
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(assistant.evidence.contains(where: { $0.kind == .log }), "log diagnosis carries the selected lines")
        let logClient = AIAssistantRegression.ModelFixture(citesLog: true)
        let restoredLogDraft = try require(assistant.preview(for: configuration), "log preview after rejected Pod identity")
        try check(restoredLogDraft.requiresConfirmation && restoredLogDraft.input.logCapturedAt != nil,
                  "a restored question with newly attached log evidence requires confirmation")
        assistant.send(configuration: configuration, client: logClient)
        let unapproved = await logClient.requests
        try check(assistant.phase == .idle && unapproved.isEmpty, "no log excerpt is sent without reviewing the recovered question")
        assistant.sendConfirmed(configuration: configuration, historical: false, preview: restoredLogDraft, client: logClient)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let savedLog = try require(assistant.turns.last?.log, "saved log citation")
        logSession.search = "fixture-end"
        logSession.matchingLinesOnly = true
        try check(workspace.revealAILog(savedLog, scope: scope), "citation locates the captured log session")
        let original = logSession.output as NSString
        let originalLine = original.lineRange(for: original.range(of: "fixture-repeat", options: .backwards))
        let highlighted = try require(logSession.citationRanges?.first, "highlighted log range")
        try check(highlighted.location == originalLine.location && original.substring(with: highlighted).hasSuffix("fixture-repeat"),
                  "citation highlights the original occurrence, including its hidden timestamp")
        try check(workspace.isAssistantVisible && workspace.panes.sessionsVisible && workspace.sessionTab == .logs
                  && !logSession.followTail && logSession.search == "fixture-end" && logSession.timestampMode == .hideKubernetes,
                  "citation leaves AI and the logs visible and preserves the session's filters")
        workspace.updateAssistantLayout(width: 640)
        workspace.showQuickAssistant()
        assistant.question = "Draft while checking logs"
        try check(workspace.revealAILog(savedLog, scope: scope) && workspace.isSessionContentVisible
                  && !workspace.isAssistantVisible, "a narrow citation selects the logs tab")
        workspace.showAssistant()
        try check(workspace.isAssistantVisible && assistant.question == "Draft while checking logs",
                  "the toolbar returns to the same conversation with its draft")
        workspace.analyzeInspectedPod()
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(assistant.log == nil && !assistant.evidence.contains(where: { $0.kind == .log }),
                  "analyzing the Pod without logs clears the preceding log excerpt")
        try check(assistant.turns.last?.log?.capturedAt == savedLog.capturedAt && workspace.revealAILog(savedLog, scope: scope),
                  "earlier conversation turns keep their source after changing the current attachment")
        workspace.closeLog(logSession)
        try check(!workspace.isAssistantVisible && workspace.visibleSessionTab == .logs,
                  "closing a log does not change AI presentation")
        workspace.openAIWorkbench()
        try check(workspace.showsAIWorkbench && assistant.turns.last?.log?.capturedAt == savedLog.capturedAt,
                  "the workbench retains evidence after the source closes")
        try check(!workspace.revealAILog(savedLog, scope: scope) && savedLog.evidence.text == "fixture-repeat",
                  "unavailable original logs still have a captured evidence preview")
        workspace.hideAssistant()
        try check(workspace.setNamespace(.named("ops")) && assistant.expired, "changing namespaces expires the session")

        let secondary = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: betaPreferences)
        defer { secondary.close() }
        secondary.synchronize(with: fixture.model)
        let secondaryConnection = try require(secondary.connection, "second AI workspace connection")
        _ = secondary.setNamespace(.named(target.namespace))
        _ = secondary.inspectFoundResource(row, in: secondaryConnection, workspaceNamespace: secondary.namespace)
        secondary.showAssistant()
        try check(!secondary.isConsoleVisible && secondary.showsAssistantSidebar
                  && !secondary.isSessionContentVisible && !secondary.panes.sessionsVisible,
                  "opening AI leaves the console closed")
        secondary.hideAssistant()
        try check(!secondary.isConsoleVisible && secondary.isInspectorVisible,
                  "closing the sidebar leaves the inspector visible")
        secondary.showSessions(.activity)
        secondary.showAssistant()
        try check(secondary.sessionTab == .activity && secondary.isSessionContentVisible,
                  "showing AI without logs preserves the selected console tab")
        secondary.hideAssistant()
        try check(secondary.sessionTab == .activity && secondary.isSessionContentVisible,
                  "closing AI restores the previously open console tab")
        secondary.updateAssistantLayout(width: 640)
        for tab in [DesktopSessionTab.terminal, .localTerminal] {
            secondary.showSessions(tab)
            secondary.showAssistant()
            try check(secondary.panes.sessionsVisible && secondary.sessionTab == tab && secondary.visibleSessionTab == nil,
                      "the terminal behind AI must not receive keystrokes or start a shell")
            secondary.showSessions(tab)
            try check(secondary.visibleSessionTab == tab && !secondary.isAssistantVisible,
                      "selecting the terminal restores input even when it was the last active console tab")
            secondary.hideAssistant()
        }
        secondary.hideSessions()
        secondary.showAssistant()
        try await MaintenanceSmoke.wait { secondary.aiAssistant.snapshot != nil }
        let delayed = DeferredDiagnosis()
        defer { delayed.finish() }
        secondary.aiAssistant.send(configuration: configuration, client: delayed)
        try await MaintenanceSmoke.wait { delayed.waiting }
        let running = secondary.aiAssistant.current
        let generation = running.generation
        let attempt = try require(running.pending?.id, "running AI request")
        secondary.aiAssistant.question = "Next question"
        secondary.openAIWorkbench()
        try check(secondary.showsAIWorkbench && secondary.aiAssistant.current === running
                  && running.pending?.id == attempt && running.phase != .idle && delayed.waiting,
                  "opening the workbench retains the running request")
        secondary.showQuickAssistant()
        secondary.updateAssistantLayout(width: 1100)
        try check(secondary.showsAssistantSidebar && secondary.aiAssistant.current === running
                  && running.generation == generation && running.pending?.id == attempt && delayed.waiting
                  && secondary.aiAssistant.question == "Next question" && running.phase != .idle,
                  "returning to the docked assistant preserves the same task and draft")
        workspace.showAssistant()
        try check(workspace.isAssistantVisible && secondary.isAssistantVisible, "both live workspaces show the enabled assistant")
        betaPreferences.setEnabled(false, for: .aiAssistant)
        for window in [workspace, secondary] {
            let assistant = window.aiAssistant
            try check(!window.isAssistantVisible && !window.shows(.aiAssistant), "switching off hides AI in every workspace synchronously")
            try check(assistant.phase == .idle && assistant.scope == nil && assistant.snapshot == nil,
                      "switching off cancels activity and clears its evidence")
            try check(assistant.turns.isEmpty && assistant.question.isEmpty, "switching off clears answers and drafts")
        }
        secondary.showAssistant()
        delayed.finish()
        try await MaintenanceSmoke.wait { delayed.returned }
        try check(secondary.aiAssistant.turns.isEmpty && secondary.aiAssistant.scope == nil,
                  "a late model response cannot reopen or repopulate AI after disabling")
        betaPreferences.setEnabled(true, for: .aiAssistant)
        try check(secondary.shows(.aiAssistant) && !secondary.isAssistantVisible,
                  "re-enabling restores the entry point without reopening the cleared session")
        betaPreferences.setEnabled(false, for: .aiAssistant)
        print("PASS AI workbench, live task handoff, wide and narrow layouts, independent inspector, drafts and log citations")
        print("PASS AI Beta defaults, live multi-window disable, late response rejection and re-enable")
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        let model: WorkbenchModel
        let suite: String
        let defaults: UserDefaults

        init(in root: URL) throws {
            suite = "WorkspaceP2Regression." + UUID().uuidString
            defaults = try require(UserDefaults(suiteName: suite), "fixture UserDefaults suite")
            directory = root.appendingPathComponent(suite, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let executable = directory.appendingPathComponent("kubectl")
            let script = #"""
                #!/bin/sh
                if [ "$1 $2" = 'config view' ]; then exec /bin/cat "$KUBECONFIG"; fi
                namespace=
                scope_arguments=
                while [ "$#" -gt 0 ]; do
                    if [ "$1" = 'get' ] || [ "$1" = 'logs' ]; then command=$1; shift; break; fi
                    case "$1" in
                        --namespace) namespace=$2; scope_arguments="$1 $2"; shift ;;
                        --all-namespaces) scope_arguments=$1 ;;
                    esac
                    shift
                done
                read_inventory() {
                    if [ -n "$namespace" ] && [ -f "${0%/*}/scoped-namespace-lists" ]; then
                        exec python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); data["items"]=[item for item in data["items"] if item["metadata"].get("namespace")==sys.argv[2]]; print(json.dumps(data))' "${0%/*}/$1" "$namespace"
                    fi
                    exec /bin/cat "${0%/*}/$1"
                }
                read_pods() {
                    if [ -e "${0%/*}/delay-list" ]; then
                        result=$(/bin/cat "${0%/*}/inventory.json") || exit
                        : > "${0%/*}/list-started"
                        while [ ! -e "${0%/*}/release-list" ]; do /bin/sleep 0.02; done
                        printf '%s\n' "$result"
                    else
                        read_inventory inventory.json
                    fi
                }
                wait_for_gate() {
                    gate="${0%/*}/delay-$1"
                    if [ -e "$gate" ]; then
                        : > "${0%/*}/started-$1"
                        while [ -e "$gate" ]; do /bin/sleep 0.02; done
                    fi
                }
                case "$1" in
                    --raw)
                        if [ "$2" = '/apis/metrics.k8s.io/v1beta1/namespaces/qa/pods' ]; then
                            printf '%s\n' "$2" >> "${0%/*}/metrics-audit"
                            exec /bin/cat "${0%/*}/metrics.json"
                        fi
                        case "$2" in
                            /api/v1/nodes/*/proxy/stats/summary)
                                name=${2#/api/v1/nodes/}; name=${name%/proxy/stats/summary}
                                if [ -f "${0%/*}/pvc-$name.json" ]; then exec /bin/cat "${0%/*}/pvc-$name.json"; fi
                                printf '%s\n' 'Error from server (Forbidden): fixture node proxy denied' >&2; exit 1 ;;
                        esac
                        case "$2" in /api/v1/namespaces/qa/pods*) ;; *) exit 99 ;; esac
                        printf '%s\n' "$2" >> "${0%/*}/watch-audit"
                        case "$2" in
                            *watch=true*)
                                wait_for_gate watch
                                if [ -f "${0%/*}/watch-error" ]; then
                                    /bin/cat "${0%/*}/watch-events"
                                    /bin/cat "${0%/*}/watch-error" >&2
                                    exit 1
                                fi
                                /bin/cat "${0%/*}/watch-events" || exit
                                wait_for_gate watch-after-output
                                exit 0 ;;
                            *) read_pods ;;
                        esac ;;
                    pods)
                        wait_for_gate pods-permission
                        printf '%s\n' "$* $scope_arguments" >> "${0%/*}/pod-list-audit"
                        if [ -f "${0%/*}/pod-list-error-$namespace" ]; then
                            /bin/cat "${0%/*}/pod-list-error-$namespace" >&2; exit 1
                        fi
                        if [ -f "${0%/*}/pod-list-error" ]; then
                            /bin/cat "${0%/*}/pod-list-error" >&2; exit 1
                        fi
                        if [ -f "${0%/*}/deny-pods" ]; then
                            printf '%s\n' 'Error from server (Forbidden): fixture Pods denied' >&2; exit 1
                        fi
                        read_pods ;;
                    pod/*|pods/*)
                        if [ "$command" = 'logs' ]; then
                            case "$*" in
                                pod/group-budget-*--follow=true*)
                                    exec python3 -c '
                import signal, sys, time
                def record(event):
                    with open(sys.argv[1], "a") as audit:
                        print(event, file=audit)
                def stop(*args):
                    time.sleep(0.35)
                    record("-")
                    sys.exit(0)
                signal.signal(signal.SIGTERM, stop)
                record("+")
                print("2026-01-01T12:00:00.9Z INFO running", flush=True)
                time.sleep(30)
                ' "${0%/*}/live-budget" ;;
                                pod/group-budget-*)
                                    printf '%s\n' "$1" >> "${0%/*}/snapshot-budget"
                                    wait_for_gate "${1#*/}" ;;
                            esac
                            case "$1" in
                                pod/group-green)
                                    case "$*" in *--follow=true*) wait_for_gate quiet-live ;; esac
                                    if [ -e "$(dirname "$0")/deny-green" ]; then
                                        printf '%s\n' 'Forbidden: test failure' >&2; exit 1
                                    fi
                                    if [ -e "$(dirname "$0")/replaced-green" ]; then
                                        printf '%s\n' '2026-01-01T12:00:01Z INFO new instance'
                                    else
                                        printf '%s\n' '2026-01-01T12:00:00.01Z ERROR earlier'
                                    fi ;;
                                pod/group-*) printf '%s\n' '2026-01-01T12:00:00.9Z INFO later' ;;
                            esac
                            case "$*" in
                                pod/group-*--follow=true*) exec /bin/sleep 20 ;;
                                pod/group-*) exit 0 ;;
                            esac
                            if [ -f "${0%/*}/log-reconnect" ]; then
                                boundary='2026-01-01T12:00:01.123456789Z fixture-boundary'
                                case "$*" in
                                    *--since-time=2026-01-01T12:00:01.123456789Z*)
                                        printf '%s' '2026-01-01T12:00:01.'
                                        /bin/sleep 0.2
                                        printf '%s\n' '123456789Z fixture-boundary' "$boundary" "$boundary" \
                                            '2026-01-01T12:00:01.123456789Z fixture-distinct' '2026-01-01T12:00:02Z fixture-newer' ;;
                                    *--since-time=*) exit 99 ;;
                                    *) printf '%s\n' "$boundary" "$boundary" ;;
                                esac
                                exit 0
                            fi
                            if [ "$1" = 'pod/diagnose' ]; then
                                printf '%s\n' '2026-01-01T12:00:00Z fixture-repeat' '2026-01-01T12:00:01Z 早期输出' \
                                    '2026-01-01T12:00:02Z fixture-repeat' '2026-01-01T12:00:03Z fixture-end'
                                exit 0
                            fi
                            case "$*" in
                                *--previous=true*) printf '%s\n' 'fixture-previous' ;;
                                *) printf '%s\n' 'fixture-current' ;;
                            esac
                        elif [ "$3" = 'jsonpath={.metadata.uid}' ]; then
                            exec python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["metadata"]["uid"])' "${0%/*}/${1#*/}.json"
                        else
                            printf '%s\n' "$1 $scope_arguments" >> "${0%/*}/detail-audit"
                            wait_for_gate pod-detail
                            if [ -f "${0%/*}/pod-detail-error" ]; then
                                /bin/cat "${0%/*}/pod-detail-error" >&2; exit 1
                            fi
                            exec /bin/cat "${0%/*}/${1#*/}.json"
                        fi ;;
                    deployment/*|deployments/*|deployments.apps/*)
                        exec python3 -c 'import json,sys; print(json.dumps(next(x for x in json.load(open(sys.argv[1]))["items"] if x["metadata"]["name"]==sys.argv[2])))' "$(dirname "$0")/deployments.json" "$(basename "$1")" ;;
                    deployments)
                        wait_for_gate deployments
                        if [ -f "${0%/*}/deny-deployments" ]; then
                            printf '%s\n' 'Error from server (Forbidden): fixture deployments denied' >&2; exit 1
                        fi
                        read_inventory deployments.json ;;
                    statefulsets|daemonsets) read_inventory "$1.json" ;;
                    statefulsets.apps/*|daemonsets.apps/*) exec /bin/cat "${0%/*}/${1#*/}.json" ;;
                    replicasets) read_inventory replicasets.json ;;
                    replicaset/*|replicasets/*|replicasets.apps/*) exec /bin/cat "${0%/*}/${1#*/}.json" ;;
                    cronjobs)
                        if [ -f "${0%/*}/deny-plans" ]; then
                            printf '%s\n' 'Error from server (Forbidden): fixture plans denied' >&2; exit 1
                        fi
                        read_inventory cronjobs.json ;;
                    jobs)
                        wait_for_gate jobs
                        if [ -f "${0%/*}/fail-jobs" ]; then
                            printf '%s\n' 'context deadline exceeded' >&2; exit 1
                        fi
                        read_inventory jobs.json ;;
                    nodes)
                        printf '%s\n' "$* $scope_arguments" >> "${0%/*}/pulse-node-list-audit"
                        read_inventory nodes.json ;;
                    persistentvolumeclaims) read_inventory pvc-claims.json ;;
                    persistentvolumeclaims/*) exec /bin/cat "${0%/*}/pvc-${1#*/}.json" ;;
                    secrets) printf 'synthetic-uid\tqa\tfixture-secret\tOpaque\t2026-11-26T00:00:00Z\t1\n' ;;
                    services)
                        if [ -f "${0%/*}/deny-services" ]; then
                            printf '%s\n' 'Error from server (Forbidden): fixture services denied' >&2; exit 1
                        fi
                        printf '%s\n' '{"items":[]}' ;;
                    events)
                        printf '%s\n' "$* $scope_arguments" >> "${0%/*}/events-audit"
                        wait_for_gate events
                        if [ -f "${0%/*}/events.json" ]; then exec /bin/cat "${0%/*}/events.json"; fi
                        printf '%s\n' 'Error from server (Forbidden): fixture events denied' >&2; exit 1 ;;
                    *) exit 99 ;;
                esac
                """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let files = EnvironmentFiles(directory: directory.appendingPathComponent("settings"))
            var preferences = Preferences()
            preferences.contextName = "fixture"
            preferences.kubectlExecutable = executable.path
            preferences.kubeconfig = directory.appendingPathComponent("kubeconfig.json").path
            try files.save(preferences)
            model = WorkbenchModel(files: files)
        }

        func close() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        func changeConnection(to endpoint: String, user: String = "fixture-user", in workspace: DesktopWorkspace,
                              contextName: String = "fixture", namespace: String = "qa") async throws {
            try write(["current-context": contextName,
                       "contexts": [["name": contextName, "context": ["cluster": "fixture", "namespace": namespace, "user": user]]],
                       "users": [["name": user, "user": ["token": "fixture-only"]]],
                       "clusters": [["name": "fixture", "cluster": ["server": "https://\(endpoint).example.invalid"]]]],
                      to: "kubeconfig.json")
            await model.refresh()
            if contextName != "fixture" {
                try selectContext(in: workspace, named: contextName)
            } else {
                workspace.synchronize(with: model)
            }
        }

        func selectContext(in workspace: DesktopWorkspace, named name: String = "fixture") throws {
            let context = try require(model.contexts.first { $0.name == name }, "Context \(name)")
            workspace.setContext(context, workbench: model)
        }

        func writePulseNodes(_ nodes: [[String: Any]]) throws { try write(["items": nodes], to: "nodes.json") }

        func writePods(_ pods: [[String: Any]], listVersion: String = "1", includeDetails: Bool = true) throws {
            try write(["items": pods, "metadata": ["resourceVersion": listVersion]], to: "inventory.json")
            guard includeDetails else { return }
            for pod in pods {
                let metadata = pod["metadata"] as? [String: Any]
                let name = try require(metadata?["name"] as? String, "fixture Pod name")
                try write(pod, to: name + ".json")
            }
        }

        func configureNamespaces(_ names: Set<String>, in workspace: DesktopWorkspace) throws {
            let context = try require(model.activeContext, "fixture namespace context")
            let scope = model.contextScope(for: context)
            let previous = model.preferences.contextSettings?[scope]?.configuredNamespaces ?? []
            let changes = Dictionary(uniqueKeysWithValues: previous.symmetricDifference(names).map {
                ($0, DesktopNamespaceSettingsChange(includeInSettings: names.contains($0)))
            })
            try check(model.saveContextSettings(displayName: nil, readOnly: nil, namespaceChanges: changes, for: scope),
                      "save fixture configured namespaces")
            let marker = directory.appendingPathComponent("scoped-namespace-lists")
            if !names.isEmpty { try Data().write(to: marker) }
            workspace.synchronize(with: model)
        }

        func writeMetrics(cpu: String) throws {
            try write(["items": [["metadata": ["name": "filtered", "namespace": "qa"],
                                  "timestamp": "2026-12-04T12:00:00Z", "containers": [["name": "web", "usage": ["cpu": cpu]]]]]],
                      to: "metrics.json")
        }

        func metricsReadCount() throws -> Int {
            try String(contentsOf: directory.appendingPathComponent("metrics-audit"), encoding: .utf8).split(separator: "\n").count
        }

        func writeReplicaSets(_ replicas: [[String: Any]]) throws {
            try write(["items": replicas], to: "replicasets.json")
            for replica in replicas {
                let metadata = replica["metadata"] as? [String: Any]
                let name = try require(metadata?["name"] as? String, "fixture ReplicaSet name")
                try write(replica, to: name + ".json")
            }
        }

        func writeFinderWorkload(_ kind: DesktopResourceKind, name: String, uid: String) throws {
            let row: [String: Any] = ["apiVersion": "apps/v1", "kind": kind.objectKind,
                "metadata": ["name": name, "uid": uid, "namespace": "qa", "resourceVersion": "1"]]
            try write(["items": [row]], to: kind.rawValue + ".json")
            try write(row, to: name + ".json")
        }

        func writeDeployments(_ deployments: [[String: Any]]) throws {
            try write(["items": deployments], to: "deployments.json")
        }

        func writePVCResponse(_ value: [String: Any], named name: String) throws {
            try write(value, to: "pvc-" + name + ".json")
        }

        func denyDeploymentList() throws {
            try Data().write(to: directory.appendingPathComponent("deny-deployments"))
        }

        func writeBatch(plans: [[String: Any]], jobs: [[String: Any]]) throws {
            try writeBatchPlans(plans)
            try write(["items": jobs], to: "jobs.json")
        }

        func writeBatchPlans(_ plans: [[String: Any]]) throws {
            try write(["items": plans], to: "cronjobs.json")
        }

        func denyPlanList() throws {
            try Data().write(to: directory.appendingPathComponent("deny-plans"))
        }

        func failJobListTemporarily() throws {
            try Data().write(to: directory.appendingPathComponent("fail-jobs"))
        }

        func restoreJobList() throws {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("fail-jobs"))
        }

        func denyEventList() throws {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("events.json"))
        }

        func denyServicesList() throws {
            try Data().write(to: directory.appendingPathComponent("deny-services"))
        }

        func delayNextList() throws {
            for name in ["list-started", "release-list"] {
                let marker = directory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            }
            try Data().write(to: directory.appendingPathComponent("delay-list"))
        }

        func podListCount() throws -> Int {
            try String(contentsOf: directory.appendingPathComponent("pod-list-audit"), encoding: .utf8).split(separator: "\n").count
        }

        func denyPodList() throws {
            try Data().write(to: directory.appendingPathComponent("deny-pods"))
        }

        func setPodListError(_ message: String?, namespace: String? = nil) throws {
            let path = directory.appendingPathComponent(namespace.map { "pod-list-error-" + $0 } ?? "pod-list-error")
            if let message {
                try Data(message.utf8).write(to: path)
            } else if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
        }

        func delay(_ name: String) throws {
            let marker = directory.appendingPathComponent("started-" + name)
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            try Data().write(to: directory.appendingPathComponent("delay-" + name))
        }

        func waitForGate(_ name: String) async throws {
            let marker = directory.appendingPathComponent("started-" + name)
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: marker.path) {
                guard ContinuousClock.now < deadline else { throw Failure(message: "fixture did not reach gate \(name)") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func release(_ name: String) throws {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("delay-" + name))
        }

        func writeWatchEvents(_ objects: [[String: Any]], trailing: String = "") throws {
            var lines = Data()
            for object in objects {
                lines.append(try JSONSerialization.data(withJSONObject: object))
                lines.append(0x0A)
            }
            lines.append(contentsOf: trailing.utf8)
            try lines.write(to: directory.appendingPathComponent("watch-events"))
        }

        func setWatchError(_ message: String?) throws {
            let path = directory.appendingPathComponent("watch-error")
            if let message {
                try Data(message.utf8).write(to: path)
            } else if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
        }

        func watchRequests() throws -> [Substring] {
            let path = directory.appendingPathComponent("watch-audit")
            guard FileManager.default.fileExists(atPath: path.path) else { return [] }
            return try String(contentsOf: path, encoding: .utf8).split(separator: "\n")
        }

        func watchRequestVersions() throws -> [String?] {
            try watchRequests().map { request in
                URLComponents(string: String(request))?.queryItems?.first { $0.name == "resourceVersion" }?.value
            }
        }

        func writeAIWarning(for target: DesktopResourceReference) throws {
            try write(["items": [[
                "metadata": ["name": "fixture-warning", "namespace": target.namespace, "uid": "fixture-event"],
                "involvedObject": ["kind": "Pod", "name": target.name, "namespace": target.namespace, "uid": target.uid ?? ""],
                "type": "Warning", "reason": "FailedScheduling", "message": "fixture-warning-message"
            ]]], to: "events.json")
        }

        func waitForDelayedList(line: UInt = #line) async throws {
            let marker = directory.appendingPathComponent("list-started")
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: marker.path) {
                guard ContinuousClock.now < deadline else { throw Failure(message: "fixture list did not start (WorkspaceP2Regression.swift:\(line))") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func allowNewListRequests() throws {
            let marker = directory.appendingPathComponent("delay-list")
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        }

        func releaseDelayedList() throws {
            try allowNewListRequests()
            try Data().write(to: directory.appendingPathComponent("release-list"))
        }

        private func write(_ object: [String: Any], to file: String) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent(file), options: .atomic)
        }
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message: "Missing \(message)") }
        return value
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }
}

extension WorkspaceP2Regression {
    // Time the same projection requested by the table, its status filters and the footer.
    // Keep fixture creation, JSON parsing and kubectl out of the timed sections.
    private static func benchmarkLists(in root: URL) async throws {
        for count in [1_000, 5_000, 10_000] {
            let fixture = try Fixture(in: root)
            defer { fixture.close() }
            let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
            defer { workspace.close() }
            try await fixture.changeConnection(to: "list-benchmark", in: workspace)
            let pods = count == 1_000
            let names = (0..<count).map { "api-\(($0 * 193) % count)" }
            if pods {
                try fixture.writePods(names.map { pod($0, uid: $0, version: "1", phase: "Running") }, includeDetails: false)
            } else {
                workspace.setKind(.deployments)
                try fixture.writeDeployments(names.map { name -> [String: Any] in
                    ["metadata": ["name": name, "namespace": "qa", "uid": name, "generation": 1],
                     "spec": ["replicas": 1], "status": ["observedGeneration": 1, "readyReplicas": 1, "updatedReplicas": 1]]
                })
            }
            let request = try require(workspace.request, "list benchmark request")
            await workspace.load(request, revision: workspace.revision)
            try check(workspace.rows.count == count, "list benchmark fixture count")
            workspace.searchMode = .regex
            var cold = [Duration](), warm = [Duration]()
            for suffix in 0..<5 {
                for pass in 0...1 {
                    let start = ContinuousClock.now
                    if pass == 0 { workspace.search = "[\(suffix)\(suffix + 5)]$" }
                    let result = workspace.visibleRows
                    let total = pods ? workspace.podStatusCounts.values.reduce(0, +) : workspace.workloadStatusCounts.values.reduce(0, +)
                    let visible = workspace.visibleResourceCount
                    let elapsed = start.duration(to: .now)
                    try check(result.count == count / 5 && total == result.count && visible == total &&
                              result.first?.name == "api-\(suffix)" && result.last?.name == "api-\(count - 5 + suffix)",
                              "list projection count and sort order after query change")
                    if pass == 0 { cold.append(elapsed) } else { warm.append(elapsed) }
                }
            }
            let ms = Duration.milliseconds(1)
            print("BENCH \(count) \(workspace.kind.rawValue) median ms (5 samples): filter+sort+counts \(cold.sorted()[2] / ms), repeat \(warm.sorted()[2] / ms)")
        }
    }
}
