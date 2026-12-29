import Foundation

/// Synthetic kubectl, with a closed argument list. No credentials or real cluster access.
@MainActor
enum AIToolRegression {
    static func scope(in directory: URL, mode: String = "empty", kind: DesktopResourceKind = .pods) throws -> AIPodScope {
        let executable = directory.appendingPathComponent("test-kubectl-" + UUID().uuidString)
        let script = #"""
        #!/bin/sh
        set -eu
        [ "$4" = "--namespace" ] && [ "$5" = "qa" ] || exit 9
        shift 5
        echo "$*" >> "$0.calls"
        case "$*" in
          "get pods/demo -o json")
            n=4
            uid=pod-id
            cid=crashed-instance
            state='{"waiting":{"reason":"CrashLoopBackOff"}}'
            case "$SCENARIO" in
              running|current-*)
                n=0
                cid=current-instance
                state='{"running":{"startedAt":"2025-10-09T09:00:00Z"}}'
                ;;
              image-pull)
                n=0
                state='{"waiting":{"reason":"ImagePullBackOff"}}'
                ;;
            esac
            if [ -e "$0.changed" ]; then
              case "$SCENARIO" in
                restart) n=5 ;;
                current-switch) cid=replaced-instance ;;
                *) uid=other-pod ;;
              esac
            fi
            /bin/cat <<JSON
        {"metadata":{"namespace":"qa","name":"demo","uid":"$uid","resourceVersion":"1"},
         "spec":{"containers":[{"name":"web","image":"fixture:v1"}]},
         "status":{"phase":"Running","containerStatuses":[{"name":"web","containerID":"$cid","ready":false,"restartCount":$n,
          "state":$state,
          "lastState":{"terminated":{"finishedAt":"2025-10-09T09:00:00Z","reason":"Error","exitCode":1}}}]}}
        JSON
            ;;
          "get events --field-selector involvedObject.uid=pod-id -o json")
            case "$SCENARIO" in
              forbidden) echo 'Error from server (Forbidden)' >&2; exit 1 ;;
              timeout) echo 'deadline exceeded' >&2; exit 1 ;;
              changed) : > "$0.changed" ;;
              warning)
                echo '{"items":[{"metadata":{"name":"fixture","namespace":"qa"},"type":"Warning","reason":"Unhealthy","message":"Liveness probe failed","involvedObject":{"kind":"Pod","namespace":"qa","name":"demo","uid":"pod-id"}}]}'
                exit 0 ;;
            esac
            echo '{"items":[]}' ;;
          "logs demo -c web --previous=true --tail=100 --timestamps=true")
            [ "$SCENARIO" != restart ] || : > "$0.changed"
            [ "$SCENARIO" != previous-empty ] || exit 0
            echo '2025-10-09T08:59:59Z Required configuration DATABASE_HOST is missing' ;;
          "logs demo -c web --since=5m --tail=100 --timestamps=true")
            case "$SCENARIO" in
              running) echo '2025-10-09T10:00:00Z Readiness handler deadline exceeded' ;;
              current-empty) exit 0 ;;
              current-forbidden) echo 'Error from server (Forbidden)' >&2; exit 1 ;;
              current-switch) : > "$0.changed"; echo 'Discard this instance log' ;;
              *) exit 8 ;;
            esac
            ;;
          "get deployments.apps/demo -o json")
            echo '{"metadata":{"namespace":"qa","name":"demo","uid":"deploy-id","resourceVersion":"1"},"spec":{"replicas":1},"status":{"readyReplicas":0}}' ;;
          "get replicasets -o json"|"get pods -o json")
            echo '{"items":[]}' ;;
          *) exit 8 ;;
        esac
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "test"))
        let connection = DesktopConnection(context: context, executable: executable.path, environment: ["SCENARIO": mode])
        return .init(connection: connection, workspaceNamespace: .named("qa"),
                     pod: .init(kind: kind, name: "demo", namespace: "qa", uid: kind == .pods ? "pod-id" : "deploy-id"))
    }

    static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try scope(in: directory)
        let row = try await DesktopResourceReader.row(target.pod, in: target.connection)
        let seed = try AIPodSnapshot.pod(row: row, warnings: nil)
        let choices = AIToolRegistry.available(scope: target, snapshot: seed, excluded: [])
        MaintenanceSmoke.check(choices == [.podWarnings, .previousLog], "Pod checks are limited to events and a matching exit")
        MaintenanceSmoke.check(AIToolRegistry.available(scope: target, snapshot: seed, excluded: [.event, .log]).isEmpty,
                               "revoked sources cannot be offered")
        let other = AIPodScope(connection: target.connection, workspaceNamespace: .named("other"), pod: target.pod)
        MaintenanceSmoke.check(AIToolRegistry.available(scope: other, snapshot: seed, excluded: []).isEmpty,
                               "a matching UID cannot expand namespace access")
        let empty = try await AIToolRegistry.execute(.podWarnings, scope: target, snapshot: seed, strict: false)
        MaintenanceSmoke.check(empty.reads == 3 && empty.outcome == .successEmpty && empty.snapshot.warningCount == 0 &&
                               empty.snapshot.evidence.contains { $0.kind == .event && $0.id == "E0" } &&
                               AIEvidenceStore.changed(from: seed, to: empty.snapshot), "successful zero results are citable evidence")
        let repeated = try AIPodSnapshot.pod(row: row, warnings: [], capturedAt: Date().addingTimeInterval(8))
        MaintenanceSmoke.check(!AIEvidenceStore.changed(from: empty.snapshot, to: repeated),
                               "a timestamp alone does not make another empty check progress")
        let unrelated = AILogEvidence(text: "Healthy current instance.", container: "web", previous: false,
                                     range: .tail, sessionID: UUID(), selected: true, bufferTruncated: false)
        let withUnrelatedLog = try AIPodSnapshot.pod(row: row, warnings: [], log: unrelated,
                                                    capturedAt: seed.capturedAt)
        MaintenanceSmoke.check(AIToolRegistry.available(scope: target, snapshot: withUnrelatedLog, excluded: []) == [.previousLog],
                               "an attached current excerpt cannot hide the missing previous exit")
        let attached = try await AIToolRegistry.execute(.previousLog, scope: target, snapshot: withUnrelatedLog, strict: false)
        MaintenanceSmoke.check(attached.reads == 3 && attached.log?.exit == seed.failure?.previous &&
                               attached.log?.evidence.text.contains("DATABASE_HOST") == true &&
                               attached.snapshot.evidence.filter { $0.kind == .log }.count == 1 &&
                               attached.snapshot.hasMatchingLog(.previousLog) &&
                               attached.snapshot.warningCount == 0 && attached.snapshot.capturedAt == seed.capturedAt &&
                               AIToolRegistry.available(scope: target, snapshot: attached.snapshot, excluded: []).isEmpty,
                               "checked logs preserve older sources and do not refresh or duplicate them")
        let blankPrevious = try scope(in: directory, mode: "previous-empty")
        let noPrevious = try await AIToolRegistry.execute(.previousLog, scope: blankPrevious, snapshot: seed, strict: false)
        MaintenanceSmoke.check(noPrevious.outcome == .successEmpty && noPrevious.reads == 3 && noPrevious.log == nil,
                               "empty previous log is distinct from missing permissions or a stale exit")
        try await currentLogs(in: directory)
        for (mode, expected) in [("forbidden", AIToolOutcome.forbidden), ("timeout", .timeout), ("warning", .successWithData)] {
            let sample = try scope(in: directory, mode: mode)
            let result = try await AIToolRegistry.execute(.podWarnings, scope: sample, snapshot: seed, strict: false)
            MaintenanceSmoke.check(result.outcome == expected && result.reads == 3 &&
                                   result.snapshot.warningCount == (mode == "warning" ? 1 : nil),
                                   "tool keeps empty and unavailable distinct: " + mode)
        }
        for (mode, action) in [("changed", AIDecisionAction.podWarnings), ("restart", .previousLog)] {
            let sample = try scope(in: directory, mode: mode)
            do {
                _ = try await AIToolRegistry.execute(action, scope: sample, snapshot: seed, strict: false)
                throw DesktopReadError("tool accepted evidence from a changed resource")
            } catch ResourceMutationFailure.conflict where mode == "restart" {
            } catch ResourceMutationFailure.targetChanged where mode == "changed" {}
        }
        let workload = try scope(in: directory, kind: .deployments)
        let deployment = try await DesktopResourceReader.row(workload.pod, in: workload.connection)
        let status = AIResourceDiagnosis.statusSnapshot(deployment)
        let summary = try await AIToolRegistry.execute(.relatedSummary, scope: workload, snapshot: status, strict: true)
        MaintenanceSmoke.check(summary.reads == 4 && summary.outcome == .successEmpty &&
                               summary.snapshot.evidence.contains { $0.id == "S2" && $0.source == .related },
                               "both namespace-scoped deployment lists consume read budget")
        var cluster = AIClusterSummary()
        cluster.include(.nodes, rows: [], at: .now)
        cluster.include(.pods, rows: [row], at: .now)
        MaintenanceSmoke.check(cluster.evidence.last?.id == "S2" && cluster.evidence.last?.source == .aggregate,
                               "a Pod aggregate remains distinct from a related-resource alias")
        let ceiling = DesktopResourceReader.ReadBudget(maximum: 0)
        do {
            _ = try await DesktopResourceReader.$readBudget.withValue(ceiling) {
                try await DesktopResourceReader.row(target.pod, in: target.connection)
            }
            throw AIModelError.invalidResponse
        } catch is DesktopReadError {}
        MaintenanceSmoke.check(ceiling.count == 0 && DesktopResourceReader.readBudget == nil,
                               "a spent reader budget cannot dispatch or contaminate the next operation")
        print("PASS AI scoped reads, exit and UID guards, bounded nested lists, empty evidence, refusals and privacy")
    }

    private static func currentLogs(in directory: URL) async throws {
        for (mode, expected) in [("running", AIToolOutcome.successWithData), ("current-empty", .successEmpty),
                                 ("current-forbidden", .forbidden)] {
            let target = try scope(in: directory, mode: mode)
            let row = try await DesktopResourceReader.row(target.pod, in: target.connection)
            let seed = try AIPodSnapshot.pod(row: row, warnings: nil)
            MaintenanceSmoke.check(seed.currentLogTarget?.container == "web" &&
                                   AIToolRegistry.available(scope: target, snapshot: seed, excluded: []) == [.podWarnings] &&
                                   AIToolRegistry.available(scope: target, snapshot: seed, excluded: [], includeCurrentLog: true) ==
                                   [.podWarnings, .currentLog], "current instance logs are offered only in the goal flow")
            let result = try await AIToolRegistry.execute(.currentLog, scope: target, snapshot: seed,
                                                         strict: false, includeCurrentLog: true)
            MaintenanceSmoke.check(result.outcome == expected && result.reads == 3,
                                   "current log check preserves bounded reads and reports distinct outcomes")
            if expected == .successWithData {
                MaintenanceSmoke.check(result.log?.currentInstance == seed.currentLogTarget &&
                                       result.log?.evidence.text.contains("Readiness handler") == true &&
                                       result.snapshot.hasMatchingLog(.currentLog) &&
                                       AIToolRegistry.available(scope: target, snapshot: result.snapshot, excluded: [],
                                                                includeCurrentLog: true) == [.podWarnings],
                                       "a matched current log is attached once")
            } else {
                MaintenanceSmoke.check(result.log == nil && !result.snapshot.hasMatchingLog(.currentLog),
                                       "an empty or denied read does not manufacture log evidence")
            }
        }
        let changed = try scope(in: directory, mode: "current-switch")
        let row = try await DesktopResourceReader.row(changed.pod, in: changed.connection)
        let seed = try AIPodSnapshot.pod(row: row, warnings: nil)
        do {
            _ = try await AIToolRegistry.execute(.currentLog, scope: changed, snapshot: seed,
                                                 strict: false, includeCurrentLog: true)
            throw DesktopReadError("tool accepted logs from a replaced current instance")
        } catch ResourceMutationFailure.conflict {}
        let unstarted = try scope(in: directory, mode: "image-pull")
        let waiting = try await DesktopResourceReader.row(unstarted.pod, in: unstarted.connection)
        let pending = try AIPodSnapshot.pod(row: waiting, warnings: nil)
        MaintenanceSmoke.check(AIToolRegistry.available(scope: unstarted, snapshot: pending, excluded: [],
                                                        includeCurrentLog: true) == [.podWarnings],
                               "an unstarted image pull failure offers events without application logs")
    }
}
