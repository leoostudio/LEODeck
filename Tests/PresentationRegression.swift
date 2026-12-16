import Foundation

extension MaintenanceSmoke {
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
}
