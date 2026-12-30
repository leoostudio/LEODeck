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
        replica='{"kind":"ReplicaSet","apiVersion":"apps/v1","controller":true,"name":"private-rs","uid":"private-rs-id"}'
        deployment='{"kind":"Deployment","apiVersion":"apps/v1","controller":true,"name":"demo","uid":"deploy-id"}'
        case "$SCENARIO" in
          goal-oom|goal-137|goal-manifest|goal-auth|goal-network|goal-probe|goal-readiness)
            [ -e "$0.observed" ] || /bin/date -u +%Y-%m-%dT%H:%M:%SZ > "$0.observed"
            observed=$(/bin/cat "$0.observed") ;;
        esac
        case "$*" in
          "get pods/demo -o json")
            n=4
            uid=pod-id
            owners='[]'
            app=private-label
            cid=crashed-instance
            state='{"waiting":{"reason":"CrashLoopBackOff"}}'
            settings=''
            last='{"terminated":{"finishedAt":"2025-10-09T09:00:00Z","reason":"Error","exitCode":1}}'
            case "$SCENARIO" in
              goal-oom|goal-137)
                reason=Error
                [ "$SCENARIO" != goal-oom ] || reason=OOMKilled
                settings=',"resources":{"requests":{"memory":"128Mi"},"limits":{"memory":"256Mi"}}'
                last='{"terminated":{"finishedAt":"'"$observed"'","reason":"'"$reason"'","exitCode":137}}' ;;
              goal-probe)
                settings=',"livenessProbe":{"httpGet":{"path":"/live","port":8080},"timeoutSeconds":1,"failureThreshold":3}'
                last='{"terminated":{"finishedAt":"'"$observed"'","reason":"Error","exitCode":143}}' ;;
              goal-readiness)
                n=0
                cid=current-instance
                last='{}'
                settings=',"readinessProbe":{"httpGet":{"path":"/ready","port":8080},"timeoutSeconds":1,"failureThreshold":3}'
                state='{"running":{"startedAt":"'"$observed"'"}}' ;;
              goal-manifest|goal-auth|goal-network)
                n=0
                last='{}'
                state='{"waiting":{"reason":"ImagePullBackOff"}}' ;;
              relation-owner-missing-uid)
                owners='[{"kind":"ReplicaSet","name":"private-rs","controller":true}]' ;;
              relation-owner*) owners="[$replica]" ;;
              running|current-*|running-restarted)
                n=0
                if [ "$SCENARIO" = running-restarted ]; then n=4; fi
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
                relation-owner-switch) owners='[]' ;;
                relation-services-switch) app=other-label ;;
                *) uid=other-pod ;;
              esac
            fi
            /bin/cat <<JSON
        {"metadata":{"namespace":"qa","name":"demo","uid":"$uid","resourceVersion":"1","ownerReferences":$owners,"labels":{"app":"$app"}},
         "spec":{"containers":[{"name":"web","image":"fixture:v1"$settings}]},
         "status":{"phase":"Running","containerStatuses":[{"name":"web","containerID":"$cid","ready":false,"restartCount":$n,
          "state":$state,
          "lastState":$last}]}}
        JSON
            ;;
          "get events --field-selector involvedObject.uid=pod-id -o json")
            case "$SCENARIO" in
              goal-manifest|goal-auth|goal-network|goal-probe|goal-readiness)
                reason=Failed
                case "$SCENARIO" in
                  goal-manifest) message='Failed to pull image \"fixture:v1\": manifest unknown' ;;
                  goal-auth) message='Failed to pull image \"fixture:v1\": 401 Unauthorized' ;;
                  goal-network) message='Failed to pull image \"fixture:v1\": i/o timeout' ;;
                  goal-probe) reason=Unhealthy; message='Liveness probe failed: timeout' ;;
                  goal-readiness) reason=Unhealthy; message='Readiness probe failed: timeout' ;;
                esac
                /bin/cat <<JSON
        {"items":[{"metadata":{"name":"fixture","namespace":"qa","uid":"fixture-warning-uid"},"type":"Warning",
          "reason":"$reason","message":"$message","source":{"component":"kubelet"},"lastTimestamp":"$observed",
          "involvedObject":{"kind":"Pod","namespace":"qa","name":"demo","uid":"pod-id","fieldPath":"spec.containers{web}"}}]}
        JSON
                exit 0 ;;
              forbidden) echo 'Error from server (Forbidden)' >&2; exit 1 ;;
              timeout) echo 'deadline exceeded' >&2; exit 1 ;;
              changed) : > "$0.changed" ;;
              warning)
                echo '{"items":[{"metadata":{"name":"fixture","namespace":"qa","uid":"fixture-warning-uid"},"type":"Warning","reason":"Unhealthy","message":"Liveness probe failed","involvedObject":{"kind":"Pod","namespace":"qa","name":"demo","uid":"pod-id"}}]}'
                exit 0 ;;
            esac
            echo '{"items":[]}' ;;
          "logs demo -c web --previous=true --tail=100 --timestamps=true")
            case "$SCENARIO" in
              goal-137|goal-probe) echo "$observed Service loop stopped"; exit 0 ;;
            esac
            [ "$SCENARIO" != restart ] || : > "$0.changed"
            [ "$SCENARIO" != previous-empty ] || exit 0
            if [ "$SCENARIO" = repair ]; then
              echo '2025-10-09T08:59:59Z Missing required environment variable DATABASE_HOST'
              exit 0
            fi
            echo '2025-10-09T08:59:59Z Required configuration DATABASE_HOST is missing' ;;
          "logs demo -c web --since=5m --tail=100 --timestamps=true")
            case "$SCENARIO" in
              goal-readiness) echo "$observed Serving requests" ;;
              running) echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) Readiness handler deadline exceeded" ;;
              current-empty) exit 0 ;;
              current-forbidden) echo 'Error from server (Forbidden)' >&2; exit 1 ;;
              current-switch) : > "$0.changed"; echo 'Discard this instance log' ;;
              *) exit 8 ;;
            esac
            ;;
          "get deployments.apps/demo -o json")
            echo '{"metadata":{"namespace":"qa","name":"demo","uid":"deploy-id","resourceVersion":"1","annotations":{"deployment.kubernetes.io/revision":"42"}},"spec":{"replicas":2},"status":{"readyReplicas":1}}' ;;
          "get replicasets.apps/private-rs -o json")
            rsuid=private-rs-id
            [ "$SCENARIO" != relation-owner-replaced ] || rsuid=other-rs
            /bin/cat <<JSON
        {"metadata":{"namespace":"qa","name":"private-rs","uid":"$rsuid","ownerReferences":[$deployment],
          "annotations":{"deployment.kubernetes.io/revision":"41"}},"spec":{"template":{"spec":{"containers":[
          {"name":"web","env":[{"name":"PASSWORD","value":"private-value"}]}]}}}}
        JSON
            ;;
          "get replicasets -o json")
            if [ "$SCENARIO" = relation-deployment ]; then
              echo '{"items":[{"metadata":{"namespace":"qa","name":"private-rs","uid":"private-rs-id","ownerReferences":['"$deployment"']}}]}'
            else echo '{"items":[]}'; fi ;;
          "get pods -o json")
            case "$SCENARIO" in
              relation-owner-switch) : > "$0.changed" ;;
              relation-owner|relation-deployment) ;;
              *) echo '{"items":[]}'; exit 0 ;;
            esac
            /bin/cat <<JSON
        {"items":[
          {"metadata":{"namespace":"qa","name":"demo","uid":"pod-id","ownerReferences":[$replica]},
           "status":{"phase":"Pending","reason":"private-reason"}},
          {"metadata":{"namespace":"qa","name":"private-peer","uid":"peer-id","ownerReferences":[$replica]},
           "spec":{"containers":[{"name":"web","image":"fixture:v1"}]},
           "status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}],
            "containerStatuses":[{"name":"web","ready":true,"restartCount":0,"state":{"running":{}}}]}},
          {"metadata":{"namespace":"qa","name":"other","uid":"other-id","ownerReferences":[
            {"kind":"ReplicaSet","controller":true,"name":"private-rs","uid":"other-rs"}]}}]}
        JSON
            ;;
          "get services/demo -o json")
            case "$SCENARIO" in
              service-external) spec='{"type":"ExternalName","externalName":"private.example.invalid"}' ;;
              service-manual) spec='{"type":"ClusterIP"}' ;;
              service-*)
                label=private-label
                port=80
                if [ -e "$0.changed" ]; then label=private-new; fi
                if [ "$SCENARIO" = service-port-change ]; then port=81; fi
                spec='{"type":"ClusterIP","selector":{"app":"'"$label"'"},"ports":[{"port":'"$port"',"targetPort":"http"}]}' ;;
              *) spec='{"type":"ClusterIP"}' ;;
            esac
            /bin/cat <<JSON
        {"metadata":{"namespace":"qa","name":"demo","uid":"service-id","resourceVersion":"1"},"spec":$spec}
        JSON
            ;;
          "get pods -o json --selector app=private-label")
            ready=true
            condition=True
            port=http
            case "$SCENARIO" in
              service-no-match) echo '{"items":[]}'; exit 0 ;;
              service-denied) echo 'Error from server (Forbidden)' >&2; exit 1 ;;
              service-unready) ready=false; condition=False ;;
              service-port) port=other ;;
              service-switch) : > "$0.changed" ;;
            esac
            /bin/cat <<JSON
        {"items":[{"metadata":{"namespace":"qa","name":"demo","uid":"pod-id","labels":{"app":"private-label"}},
         "spec":{"containers":[{"name":"web","image":"fixture:v1","ports":[{"name":"$port","containerPort":8080}]}]},
         "status":{"phase":"Running","conditions":[{"type":"Ready","status":"$condition"}],
          "containerStatuses":[{"name":"web","ready":$ready,"restartCount":0,"state":{"running":{}}}]}}]}
        JSON
            ;;
          "get services -o json")
            case "$SCENARIO" in
              relation-services-empty) echo '{"items":[]}'; exit 0 ;;
              relation-services-foreign) echo '{"items":[{"metadata":{"namespace":"other","name":"foreign"}}]}'; exit 0 ;;
              relation-services-timeout) echo 'deadline exceeded' >&2; exit 1 ;;
              relation-services-switch) : > "$0.changed" ;;
            esac
            echo '{"items":[{"metadata":{"namespace":"qa","name":"unmatched","uid":"unmatched-id"},"spec":{"selector":{"app":"unrelated"}}}'
            for i in 5 4 3 2 1; do
              echo ',{"metadata":{"namespace":"qa","name":"private-svc-'$i'","uid":"private-svc-'$i'-id"},"spec":{"selector":{"app":"private-label"}}}'
            done
            echo ']}' ;;
          "get endpointslices.discovery.k8s.io --selector kubernetes.io/service-name="*" -o json")
            service=${4#kubernetes.io/service-name=}
            uid=pod-id
            owner=$service-id
            terminating=false
            case "$service" in
              demo)
                owner=service-id
                case "$SCENARIO" in
                  service-empty|service-no-match) echo '{"items":[]}'; exit 0 ;;
                  service-stale) owner=old-service ;;
                  service-replaced) uid=other-pod ;;
                  service-terminating) terminating=true ;;
                esac ;;
              private-svc-1) ;;
              private-svc-2)
                [ "$SCENARIO" != relation-services-denied ] || { echo 'Error from server (Forbidden)' >&2; exit 1; }
                uid=other-pod ;;
              private-svc-3) terminating=true ;;
              private-svc-4) owner=old-service ;;
              *) exit 8 ;;
            esac
            /bin/cat <<JSON
        {"items":[{"metadata":{"namespace":"qa","name":"private-slice","labels":{"kubernetes.io/service-name":"$service"},
          "ownerReferences":[{"kind":"Service","uid":"$owner"}]},"endpoints":[{"addresses":["10.23.45.67"],
          "conditions":{"ready":true,"terminating":$terminating},"targetRef":{"namespace":"qa","kind":"Pod","name":"demo","uid":"$uid"}}]}]}
        JSON
            ;;
          *) exit 8 ;;
        esac
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "test"))
        let connection = DesktopConnection(context: context, executable: executable.path, environment: ["SCENARIO": mode])
        return .init(connection: connection, workspaceNamespace: .named("qa"),
                     pod: .init(kind: kind, name: "demo", namespace: "qa",
                                uid: kind == .pods ? "pod-id" : kind == .services ? "service-id" : "deploy-id"))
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
        try await relations(in: directory)
        try await serviceBackends(in: directory)
        for (mode, expected) in [("forbidden", AIToolOutcome.forbidden), ("timeout", .timeout), ("warning", .successWithData)] {
            let sample = try scope(in: directory, mode: mode)
            let result = try await AIToolRegistry.execute(.podWarnings, scope: sample, snapshot: seed, strict: false)
            MaintenanceSmoke.check(result.outcome == expected && result.reads == 3 &&
                                   result.snapshot.eventOutcome == expected && result.snapshot.collectedEvents == expected.succeeded &&
                                   result.snapshot.warningCount == (mode == "warning" ? 1 : nil),
                                   "tool keeps empty and unavailable distinct: " + mode)
            let observed = try await AIPodSnapshot.read(sample, log: nil, includeEvents: true)
            MaintenanceSmoke.check(observed.eventOutcome == expected && observed.collectedEvents == expected.succeeded &&
                                   observed.eventCapturedAt != nil && !observed.evidence.contains { $0.id == "E0" },
                                   "initial snapshots retain event outcomes without manufacturing an empty check")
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

    private static func relations(in directory: URL) async throws {
        MaintenanceSmoke.check(AIPodRelationPath.suggested(for: "核对同修订副本") == .owner &&
                               AIPodRelationPath.suggested(for: "Check the Deployment rollout") == .owner &&
                               AIPodRelationPath.suggested(for: "核对Service和端点") == .services &&
                               AIPodRelationPath.suggested(for: "Check EndpointSlices") == .services &&
                               AIPodRelationPath.suggested(for: "Why does this workload keep failing?") == nil &&
                               AIPodRelationPath.suggested(for: "check service accounts") == nil &&
                               AIPodRelationPath.suggested(for: "不要读取 Service 和端点") == nil &&
                               AIPodRelationPath.suggested(for: "What is a Deployment?") == nil,
                               "only explicit relationship questions suggest a path")

        func inspect(_ mode: String, path: AIPodRelationPath?, kind: DesktopResourceKind = .pods) async throws -> AIToolResult {
            let target = try scope(in: directory, mode: mode, kind: kind)
            let row = try await DesktopResourceReader.row(target.pod, in: target.connection)
            let initial = try target.isPod ? AIPodSnapshot.pod(row: row, warnings: nil) : AIResourceDiagnosis.statusSnapshot(row)
            let excluded = AIToolRegistry.available(scope: target, snapshot: initial, excluded: [.status], podRelation: path)
            let allowed = AIToolRegistry.available(scope: target, snapshot: initial, excluded: [], podRelation: path)
            MaintenanceSmoke.check(!excluded.contains(.relatedSummary) && allowed.contains(.relatedSummary),
                                   "status exclusions also apply to relations")
            let result = try await AIToolRegistry.execute(.relatedSummary, scope: target, snapshot: initial, strict: true,
                                                          podRelation: path)
            let maximum = AIToolRegistry.cost(.relatedSummary, scope: target, podRelation: path)
            let calls = try String(contentsOfFile: target.connection.executable + ".calls", encoding: .utf8)
                .split(separator: "\n")
            MaintenanceSmoke.check(calls.count == result.reads + 1 && result.reads <= maximum &&
                                   calls.first == calls.last && result.snapshot.relationOutcome == result.outcome,
                                   "all actual relation reads are charged, including the final identity check")
            let again = AIToolRegistry.available(scope: target, snapshot: result.snapshot, excluded: [], podRelation: path)
            MaintenanceSmoke.check(!again.contains(.relatedSummary), "never repeat a relation check after an outcome")
            let items = result.snapshot.evidence.filter { $0.source == .related }
            let payload = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
            MaintenanceSmoke.check(items.count == (result.outcome.succeeded ? 1 : 0) &&
                                   !["private-", "deploy-id", "pod-id", "10.23.45.67"].contains(where: payload.contains),
                                   "only aggregate relation observations become citable evidence")
            return result
        }
        let owner = try await inspect("relation-owner", path: .owner)
        let text = owner.snapshot.evidence.first { $0.id == "S2" }?.text ?? ""
        MaintenanceSmoke.check(owner.reads == 5 && owner.outcome == .successWithData && owner.snapshot.podRelation == .owner &&
                               owner.snapshot.ownerDeployment == .init(kind: .deployments, name: "demo", namespace: "qa", uid: "deploy-id") &&
                               text.contains("Pod → ReplicaSet → Deployment") && text.contains("41") && text.contains("42") &&
                               text.contains("1/2") && !text.contains("1/3"),
                               "only the exact controller UID identifies peers and the local Deployment")
        let services = try await inspect("relation-services", path: .services)
        let podScope = try scope(in: directory, mode: "relation-services")
        var capped = AIInvestigationPolicy(grants: [.relatedSummary], automatic: true, primaryOnly: false)
        for _ in 0..<5 { try capped.check() }
        do {
            try capped.consume(.relatedSummary, allowed: true, scope: podScope, localOnly: true, podRelation: .services)
            throw DesktopReadError("Service fanout left no budget for a final identity check")
        } catch AIInvestigationPolicy.Stop.budget {}
        MaintenanceSmoke.check(capped.reads == 0 && capped.clusterReads == 5, "reject fanout before any read")
        let coverage = services.snapshot.evidence.first { $0.id == "S2" }
        MaintenanceSmoke.check(services.reads == 7 && services.outcome == .successWithData &&
                               services.snapshot.podRelation == .services && services.snapshot.ownerDeployment == nil &&
                               coverage?.text.contains("1/4") == true && coverage?.truncated == true,
                               "at most four Services, excluding stale owner, wrong Pod UID and terminating endpoints")
        for (mode, path, outcome, reads) in [
            ("empty", AIPodRelationPath.owner, AIToolOutcome.successEmpty, 2),
            ("relation-owner-missing-uid", .owner, .unavailable, 2),
            ("relation-services-empty", .services, .successEmpty, 3),
            ("relation-services-denied", .services, .forbidden, 5),
            ("relation-services-foreign", .services, .unavailable, 3),
            ("relation-services-timeout", .services, .timeout, 3)
        ] {
            let result = try await inspect(mode, path: path)
            MaintenanceSmoke.check(result.outcome == outcome && result.reads == reads &&
                                   result.snapshot.ownerDeployment == nil &&
                                   result.snapshot.relationNotices.isEmpty == outcome.succeeded,
                                   "distinguish empty checks from denied, malformed and partial results: " + mode)
        }
        for (mode, path) in [("relation-owner-replaced", AIPodRelationPath.owner),
                             ("relation-owner-switch", .owner), ("relation-services-switch", .services)] {
            do {
                _ = try await inspect(mode, path: path)
                throw DesktopReadError("unexpected evidence from a changed relationship")
            } catch ResourceMutationFailure.targetChanged where mode == "relation-owner-replaced" {
            } catch ResourceMutationFailure.conflict where mode != "relation-owner-replaced" {}
        }
        let deployment = try await inspect("relation-deployment", path: nil, kind: .deployments)
        let service = try await inspect("relation-service", path: nil, kind: .services)
        MaintenanceSmoke.check(deployment.reads == 4 && deployment.snapshot.evidence.last?.text.contains("Pod × 2") == true &&
                               service.reads == 3 && service.snapshot.evidence.last?.text.contains("ready/total=1/1") == true,
                               "Deployment and Service entry points keep bounded UID-scoped totals")
    }

    private static func serviceBackends(in directory: URL) async throws {
        var baseline: AIGoalService?
        for mode in ["ready", "port-change", "empty", "no-match", "unready", "port", "manual",
                     "external", "stale", "replaced", "terminating", "denied", "switch"] {
            let target = try scope(in: directory, mode: "service-" + mode, kind: .services)
            let row = try await DesktopResourceReader.row(target.pod, in: target.connection)
            let status = AIResourceDiagnosis.statusSnapshot(row)
            if mode == "ready" {
                let shallow = try await AIToolRegistry.execute(.relatedSummary, scope: target, snapshot: status, strict: true)
                MaintenanceSmoke.check(shallow.reads == 3 && AIGoalService.diagnose(shallow.snapshot) == nil &&
                    shallow.snapshot.withoutServiceRelation().relationOutcome == nil, "old endpoint grants cannot read Pods")
            }
            let result: AIToolResult
            do {
                result = try await AIToolRegistry.execute(.relatedSummary, scope: target, snapshot: status, strict: true,
                                                         serviceBackends: true)
                if mode == "switch" { throw DesktopReadError("Service route changed during check") }
            } catch ResourceMutationFailure.conflict where mode == "switch" { continue }
            let reads = mode == "external" ? 2 : mode == "manual" ? 3 : 4
            MaintenanceSmoke.check(result.reads == reads, "Service checks must charge every request for " + mode)
            if mode == "denied" {
                MaintenanceSmoke.check(result.outcome == .forbidden && AIGoalService.diagnose(result.snapshot) == nil &&
                    !result.snapshot.evidence.contains(where: { $0.source == .related }), "denied Pod list is not zero backends")
                continue
            }
            guard let service = AIGoalService.diagnose(result.snapshot) else { throw DesktopReadError("Missing Service " + mode) }
            let summary = service.summary + service.guidance
            MaintenanceSmoke.check(!["private-", "10.23.", "pod-id", "demo"].contains(where: summary.contains) &&
                !service.guidance.isEmpty && service.needsVerification == !["manual", "external"].contains(mode) &&
                service.healthy == ["ready", "port-change"].contains(mode), "typed Service recovery checks for " + mode)
            var cleared = result.snapshot
            cleared.recordUnavailable(.relatedSummary, outcome: .forbidden)
            MaintenanceSmoke.check(AIGoalService.diagnose(cleared) == nil &&
                result.snapshot.withoutServiceRelation().goalService == nil, "failed refresh discards the local Service sample")
            if mode == "ready" {
                let checked = try await AIGoalService.recheck(target)
                MaintenanceSmoke.check(checked == service && checked.readyPods.first?.uid == "pod-id", "verified endpoint UID")
                var changed = row
                changed.serviceSelector["app"] = "private-new"
                MaintenanceSmoke.check(!result.snapshot.differs(from: row) && result.snapshot.differs(from: changed),
                                       "a selector change invalidates the Service sample even with a reused resourceVersion")
                let other = try scope(in: directory, mode: "service-port-change", kind: .services)
                let portChange = try await DesktopResourceReader.row(other.pod, in: other.connection)
                MaintenanceSmoke.check(result.snapshot.differs(from: portChange), "a port change invalidates the Service sample")
                baseline = checked
            } else if mode == "port-change" {
                MaintenanceSmoke.check(baseline != service, "a Service port change invalidates stability even with the same Pod UID")
            }
        }
        print("PASS guided Service diagnosis, selector scoping, named ports, endpoint ownership and recovery")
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
