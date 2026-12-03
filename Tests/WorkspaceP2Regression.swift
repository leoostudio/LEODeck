import Foundation

@MainActor
enum WorkspaceP2Regression {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(in root: URL) async throws {
        let fixture = try Fixture(in: root)
        defer { fixture.close() }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: fixture.defaults))
        defer { workspace.close() }
        try await verifyConnectionChange(workspace, fixture: fixture)
        try await verifyInspections(workspace, fixture: fixture)
        try verifyConfigurationVersions(in: require(workspace.connection, "workspace connection"))
        try await verifyAIAssistant(workspace, fixture: fixture)
        print("PASS workspace connection replacement, versioned configuration, and Finder and relation refresh")
    }

    private static func verifyConnectionChange(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        try await fixture.changeConnection(to: "old", in: workspace)
        let oldConnection = try require(workspace.connection, "initial workspace connection")
        let contextScope = DesktopContextKey(oldConnection)
        try check(workspace.setNamespace(.named("qa")), "select fixture namespace")
        workspace.search = "web"
        workspace.applyLabels("tier=frontend")
        let owner = DesktopResourceReference(kind: .statefulsets, name: "worker", namespace: "qa", uid: "old-owner")
        try fixture.writePods([pod("web", uid: "old-web", version: "1", phase: "Running", owner: "old-owner")])
        workspace.showPods(for: owner)
        let staleRequest = try require(workspace.request, "scoped list request")
        let staleRevision = workspace.revision
        await workspace.load(staleRequest, revision: staleRevision)
        let oldRow = try require(workspace.rows.first, "owned Pod in the old connection")
        try check(workspace.inspectFoundResource(oldRow, in: oldConnection, workspaceNamespace: workspace.namespace),
                  "open a Finder detail on the old connection")
        workspace.terminalAction = .init(preset: .shell, connection: oldConnection, namespace: "qa",
                                         resource: .init(kind: .pod, name: "web"), containers: [])
        try fixture.delayNextList()
        let lateLoad = Task { await workspace.load(staleRequest, revision: staleRevision) }
        defer { lateLoad.cancel() }
        try await fixture.waitForDelayedList()
        try await fixture.changeConnection(to: "new", in: workspace)
        let newConnection = try require(workspace.connection, "replacement workspace connection")
        try check(newConnection != oldConnection && DesktopContextKey(newConnection) == contextScope,
                  "endpoint replacement keeps the same workspace context key")
        try check(workspace.relatedOwner == nil && workspace.request?.owner == nil && workspace.rows.isEmpty
                  && workspace.foundInspection == nil && workspace.terminalAction == nil && workspace.revision != staleRevision,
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
            guard case .upsert(let row) = try source.event(response) else { throw Failure(message: "expected ConfigMap upsert") }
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
        try check(DesktopInspectorTab.data.configurationVersion(for: secret) == "15" && secret.labels == ["owner": "fixture"],
                  "Secret metadata carries a version and labels without reading its values")
    }

    private static func pod(_ name: String, uid: String, version: String, phase: String, owner: String? = nil) -> [String: Any] {
        var metadata: [String: Any] = ["name": name, "namespace": "qa", "uid": uid, "resourceVersion": version]
        if let owner {
            metadata["ownerReferences"] = [["kind": "StatefulSet", "name": "worker", "uid": owner, "controller": true]]
        }
        return ["apiVersion": "v1", "kind": "Pod", "metadata": metadata,
                "spec": ["containers": [["name": "web"]]], "status": ["phase": phase]]
    }

    @MainActor
    private static func verifyAIAssistant(_ workspace: DesktopWorkspace, fixture: Fixture) async throws {
        let connection = try require(workspace.connection, "AI workspace connection")
        let target = DesktopResourceReference(kind: .pods, name: "diagnose", namespace: "qa", uid: "diagnosis-pod")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "1", phase: "Pending")])
        let row = try await DesktopResourceReader.row(target, in: connection)
        try check(workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspace.namespace), "open diagnostic Pod in Finder")
        try check(workspace.canAnalyzePod(row, connection: connection), "AI uses the inspected Pod")
        let assistant = workspace.aiAssistant
        let configuration = try AIProviderConfiguration.api(.init(address: "https://model.example.invalid/v1/chat/completions",
                                                                  model: "fixture-model"))
        let client = AIAssistantRegression.ModelFixture()
        workspace.analyzePod(row, connection: connection)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(workspace.sessionTab == .aiAssistant && assistant.scope?.pod == target, "AI opened the correct resource")
        try check(assistant.snapshot?.notices.contains(studioText("没有读取 Warning 事件的权限。")) == true,
                  "an event permission error is visible without exposing stderr")
        try fixture.writeAIWarning(for: target)
        assistant.refresh()
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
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
        let opened = await workspace.revealAIPod(scope, tab: .events)
        try check(opened && workspace.inspectorTab == .events, "citation opens the scoped Pod inspector tab")
        workspace.analyzePod(row, connection: connection)
        try check(assistant.turns.count == 1, "reopening the same Pod keeps the active Pod diagnosis")

        assistant.question = "Follow-up"
        try fixture.writePods([pod(target.name, uid: "replacement-pod", version: "2", phase: "Running")])
        assistant.send(configuration: configuration, client: client)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        let afterReplacement = await client.requests
        try check(afterReplacement.count == 1 && assistant.issue != nil,
                  "a Pod replaced after preview cannot send evidence to the model")
        try fixture.writePods([pod(target.name, uid: "diagnosis-pod", version: "3", phase: "Running")])
        let log = try require(AILogEvidence(text: "fixture-log-line", container: "web", previous: false,
                                            range: .tail, sessionID: UUID(), selected: true, bufferTruncated: false), "log excerpt")
        assistant.open(scope, log: log)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(assistant.evidence.contains(where: { $0.kind == .log }), "log diagnosis carries the selected lines")
        workspace.analyzePod(row, connection: connection)
        try await MaintenanceSmoke.wait { assistant.phase == .idle }
        try check(assistant.log == nil && !assistant.evidence.contains(where: { $0.kind == .log }),
                  "reopening from the Pod inspector clears the preceding log excerpt")
        try check(workspace.setNamespace(.named("ops")) && assistant.expired, "changing namespaces expires the session")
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
                while [ "$#" -gt 0 ]; do
                    if [ "$1" = 'get' ]; then shift; break; fi
                    shift
                done
                case "$1" in
                    pods)
                        if [ -e "${0%/*}/delay-list" ]; then
                            result=$(/bin/cat "${0%/*}/inventory.json") || exit
                            : > "${0%/*}/list-started"
                            while [ ! -e "${0%/*}/release-list" ]; do /bin/sleep 0.02; done
                            printf '%s\n' "$result"
                        else
                            exec /bin/cat "${0%/*}/inventory.json"
                        fi ;;
                    pod/*|pods/*) exec /bin/cat "${0%/*}/${1#*/}.json" ;;
                    events)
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

        func changeConnection(to endpoint: String, in workspace: DesktopWorkspace) async throws {
            try write(["current-context": "fixture",
                       "contexts": [["name": "fixture", "context": ["cluster": "fixture", "namespace": "qa"]]],
                       "clusters": [["name": "fixture", "cluster": ["server": "https://\(endpoint).example.invalid"]]]],
                      to: "kubeconfig.json")
            await model.refresh()
            workspace.synchronize(with: model)
        }

        func writePods(_ pods: [[String: Any]]) throws {
            try write(["items": pods], to: "inventory.json")
            for pod in pods {
                let metadata = pod["metadata"] as? [String: Any]
                let name = try require(metadata?["name"] as? String, "fixture Pod name")
                try write(pod, to: name + ".json")
            }
        }

        func delayNextList() throws {
            try Data().write(to: directory.appendingPathComponent("delay-list"))
        }

        func writeAIWarning(for target: DesktopResourceReference) throws {
            try write(["items": [[
                "metadata": ["name": "fixture-warning", "namespace": target.namespace, "uid": "fixture-event"],
                "involvedObject": ["kind": "Pod", "name": target.name, "namespace": target.namespace, "uid": target.uid ?? ""],
                "type": "Warning", "reason": "FailedScheduling", "message": "fixture-warning-message"
            ]]], to: "events.json")
        }

        func waitForDelayedList() async throws {
            let marker = directory.appendingPathComponent("list-started")
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: marker.path) {
                guard ContinuousClock.now < deadline else { throw Failure(message: "fixture list did not start") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func releaseDelayedList() throws {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("delay-list"))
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
