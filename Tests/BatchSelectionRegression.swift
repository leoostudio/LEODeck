import Foundation

extension MaintenanceSmoke {
    static func verifyBatchJobReplies(_ target: MaintenanceTarget, in root: URL) async throws {
        let state = root.appendingPathComponent("mutation-state.json")
        let log = root.appendingPathComponent("mutation-calls.jsonl")
        let request = BatchResourceRequest(action: .trigger, connection: target.connection, namespace: .named("qa"),
                                           resources: [target.resource])
        for mode in ["unexpected EOF", "connection reset by peer", "missing-uid", "denied", "read-only"] {
            var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
            saved["job_reply"] = mode
            try JSONSerialization.data(withJSONObject: saved).write(to: state)
            let item = try await BatchResourceOperations.prepare(target.resource, request: request)
            guard case .resource(_, let preview) = item, let name = preview.jobName else {
                fatalError("Manual Job preview did not reserve a name")
            }
            do {
                _ = try await BatchResourceOperations.execute(item, onCreatedJob: { _, _ in
                    fatalError("An unverified Job must not be registered as created")
                }, validate: {
                    if mode == "read-only" { throw ConfigurationFailure.readOnly }
                })
                fatalError("Expected the fixture to interrupt creation: \(mode)")
            } catch {
                let outcome = BatchAction.failureOutcome(error)
                let record = MaintenanceRecord(action: request.action.title, target: target,
                                               detail: error.localizedDescription, outcome: outcome)
                switch mode {
                case "read-only":
                    check(outcome == .skipped && record.matches(studioText("已跳过")) && !record.failed,
                          "read-only changes skip pending writes and keep activity out of failures")
                case "denied":
                    check(record.failed, "an explicit rejection takes precedence over a quoted transport error")
                default:
                    check((error as? ResourceMutationFailure) == .jobUnverified && outcome == .attention && !record.failed,
                          "an incomplete identity or lost Job response must stay unverified")
                    let original = DesktopResourceReference(kind: .jobs, name: name, namespace: target.resource.namespace, uid: nil)
                    let row = try await DesktopResourceReader.row(original, in: target.connection)
                    check(ResourceMutations.matchesManualJob(row, name: name, owner: target.resource),
                          "a read-only check should verify the same manual Job and CronJob")
                }
            }
            let writes = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).filter { line in
                let call = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
                let payload = call["payload"] as? [String: Any]
                let metadata = payload?["metadata"] as? [String: Any]
                return call["command"] as? String == "create" && metadata?["name"] as? String == name
            }
            check(writes.count == (mode == "read-only" ? 0 : 1), "verification must not repeat the Job creation")
        }
        print("PASS manual Job disconnects, missing UID, read-back, explicit rejection and read-only skips")
    }

    static func verifyLatestCronJob() {
        let owner = DesktopResourceReference(kind: .cronjobs, name: "nightly", namespace: "qa", uid: "schedule")
        func job(_ name: String, created: String, started: String?, condition: String,
                 ownerUID: String = "schedule", scheduled: String? = nil, manual: Bool = false) -> DesktopResourceRow {
            var status: [String: Any] = ["conditions": [["type": condition, "status": "True",
                "reason": "BackoffLimitExceeded", "message": "Job reached its retry limit"]]]
            status["startTime"] = started
            var annotations: [String: String] = [:]
            annotations["batch.kubernetes.io/cronjob-scheduled-timestamp"] = scheduled
            if manual { annotations["cronjob.kubernetes.io/instantiate"] = "manual" }
            return DesktopResourceRow(kind: .jobs, object: [
                "metadata": ["name": name, "namespace": "qa", "uid": name, "creationTimestamp": created,
                             "annotations": annotations, "ownerReferences": [["kind": "CronJob", "apiVersion": "batch/v1",
                                 "name": owner.name, "uid": ownerUID, "controller": true]]],
                "status": status
            ])!
        }
        let oldFailure = job("old-failure", created: "2026-11-26T09:00:00Z", started: "2026-11-26T12:00:00Z",
                             condition: "Failed", scheduled: "2026-11-26T09:00:00Z")
        let success = job("success", created: "2026-11-26T10:00:04Z", started: "2026-11-26T10:00:10Z",
                          condition: "Complete", scheduled: "2026-11-26T10:00:00Z")
        let unrelated = job("replaced-owner", created: "2026-11-26T11:00:00Z", started: nil,
                            condition: "Failed", ownerUID: "replacement")
        func timing(_ schedule: String? = nil, active: [String] = []) -> DesktopCronJobTiming {
            var status: [String: Any] = ["active": active.map { ["uid": $0] }]
            status["lastScheduleTime"] = schedule
            return .init(spec: ["schedule": "0 * * * *", "timeZone": "Etc/UTC"], status: status, created: "")
        }
        let history = DesktopResourceRelations.CronJobRunHistory(runs: DesktopResourceRelations.owned(by: owner,
            among: [oldFailure, success, unrelated]).map(\.sharedSummary))
        if case .job(let recent) = history.latest(for: timing("2026-11-26T10:00:00Z")) {
            check(recent.id == success.id && recent.batchStatus == .succeeded,
                  "latest Job uses creation order and owner UID even when older failed Jobs started later")
        } else { fatalError("expected a recent Job") }
        check(history.runs.last?.jobRun?.failureReason == "BackoffLimitExceeded"
              && history.runs.last?.jobRun?.failureMessage == "Job reached its retry limit",
              "the shared inventory retains the verified controller failure reason and message")
        if case .unavailable(let date) = history.latest(for: timing("2026-11-26T11:00:00Z")) {
            check(date == DesktopCronJobTiming.timestamp("2026-11-26T11:00:00Z"),
                  "a newer scheduled Job removed from history does not promote an older run")
        } else { fatalError("expected a missing scheduled Job") }
        if case .unavailable = history.latest(for: timing(active: ["job-not-yet-visible"])) {} else {
            fatalError("do not promote a retained run when the controller references an unobserved Job")
        }
        let manualFailure = job("manual-failure", created: "2026-11-26T11:00:10Z", started: "2026-11-26T11:00:11Z",
                                condition: "Failed", manual: true)
        for visibleRuns in [[oldFailure, manualFailure], [manualFailure]] {
            let missing = DesktopResourceRelations.CronJobRunHistory(runs: visibleRuns)
            if case .unavailable = missing.latest(for: timing("2026-11-26T11:00:00Z")) {} else {
                fatalError("manual creation after the scheduled instant cannot account for a deleted automatic Job")
            }
        }
        let pending = job("pending", created: "2026-11-26T12:00:00Z", started: nil, condition: "Unknown")
        let pendingHistory = DesktopResourceRelations.CronJobRunHistory(runs: history.runs + [pending])
        if case .job(let recent) = pendingHistory.latest(for: timing()) {
            check(recent.id == pending.id && recent.jobRun?.started == nil,
                  "a newly created and not-yet-started Job is still the latest candidate")
        } else { fatalError("expected a newly created Job") }

        let unknown = DesktopCronJobTiming(spec: ["schedule": "0 2 * * *"], status: [:], created: "")
        check(unknown.prediction(after: .now) == .unknownTimeZone, "a display timezone cannot replace unknown controller timezone")
        let date = DesktopCronJobTiming.timestamp("2026-11-26T02:30:00Z")!
        let utc = DesktopBatchDisplayTime(timeZone: .gmt, locale: Locale(identifier: "en_US_POSIX"))
        let pacific = DesktopBatchDisplayTime(timeZone: TimeZone(identifier: "America/Los_Angeles")!,
                                             locale: Locale(identifier: "en_US_POSIX"))
        check(utc.full(date).contains("Nov 26") && pacific.full(date).contains("Nov 25") && utc.compact(date) != pacific.compact(date),
              "display time zone changes local day in both compact and detailed timestamps")
        let firstOneThirty = DesktopCronJobTiming.timestamp("2025-11-02T08:30:00Z")!
        let secondOneThirty = DesktopCronJobTiming.timestamp("2025-11-02T09:30:00Z")!
        check(pacific.compact(firstOneThirty) == pacific.compact(secondOneThirty)
              && pacific.full(firstOneThirty) != pacific.full(secondOneThirty),
              "full timestamps identify the offset of repeated local times across DST")
        print("PASS latest CronJob selection, cleaned-up and pending Jobs, failure reasons and time zone formatting")
    }

    static func verifyBatchSelectionRegression() {
        func deployment(_ name: String, namespace: String, uid: String, warning: Bool = false) -> DesktopResourceRow {
            .init(reference: .init(kind: .deployments, name: name, namespace: namespace, uid: uid),
                  name: name, status: "", summary: "", created: "", warning: warning, labels: [:], annotations: [:])
        }

        let api = deployment("api", namespace: "dev", uid: "api-dev", warning: true)
        let healthyAPI = deployment("api", namespace: "prod", uid: "api-prod")
        let worker = deployment("worker", namespace: "dev", uid: "worker-dev")
        let unmarked = deployment("api-canary", namespace: "dev", uid: "canary-dev", warning: true)
        let rows = [healthyAPI, worker, unmarked, api]
        let marks: Set<DesktopResourceRow.ID> = [api.id, healthyAPI.id, worker.id]

        let names = DesktopResourceSearch("api", mode: .contains, inverted: false)
        let nameMatches = rows.filter { names.matches([$0.name]) }
        let nameSelection = BatchResourceSelection(marks: marks, visibleRows: nameMatches)
        check(nameSelection.visibleCount == 2 && nameSelection.hiddenCount == 1,
              "batch counts distinguish visible and hidden marks after filtering by name")
        check(nameSelection.targets(for: .delete, in: rows) == [api.reference, healthyAPI.reference],
              "batch delete excludes hidden and unmarked rows and preserves same-name resources in different namespaces")

        let warningSelection = BatchResourceSelection(marks: marks, visibleRows: nameMatches.filter(\.warning))
        check(warningSelection.targets(for: .delete, in: rows) == [api.reference],
              "batch delete excludes a same-name mark hidden by the warnings filter")
        check(warningSelection.targets(for: .restart, in: rows) == [api.reference],
              "batch restart and delete have the same visible scope")
        for action in [BatchAction.restart, .delete] {
            check(warningSelection.targets(for: action, in: rows, includingHidden: true) ==
                  [api.reference, worker.reference, healthyAPI.reference],
                  "including hidden marks requires explicit opt-in for each action")
            check(warningSelection.targets(for: action, in: rows) == [api.reference],
                  "including hidden marks once does not change the default")
            let replacement = deployment("api", namespace: "dev", uid: "replacement")
            check(warningSelection.targets(for: action, in: [replacement], includingHidden: true).isEmpty,
                  "a same-name replacement cannot inherit an old mark")
        }

        let noVisibleMarks = BatchResourceSelection(marks: marks, visibleRows: [unmarked])
        check(noVisibleMarks.visibleCount == 0 && noVisibleMarks.hiddenCount == 3
              && noVisibleMarks.targets(for: .delete, in: rows).isEmpty && noVisibleMarks.targets(for: .restart, in: rows).isEmpty,
              "batch actions have no default targets when every mark is hidden")
        let plan = DesktopResourceRow(reference: .init(kind: .cronjobs, name: "nightly", namespace: "dev", uid: "plan"),
                                       name: "nightly", status: "", summary: "", created: "", warning: false, labels: [:], annotations: [:])
        let groupingOnly = BatchResourceSelection(marks: [plan.id], visibleRows: [plan], matchingIDs: [])
        let hidden = BatchResourceSelection(marks: [plan.id], visibleRows: [])
        for action in [BatchAction.trigger, .suspend, .resume, .delete] {
            check(groupingOnly.targets(for: action, in: [plan], includingHidden: true).isEmpty,
                  "group headings are excluded even when selecting other hidden marks")
            check(hidden.targets(for: action, in: [plan]).isEmpty &&
                  hidden.targets(for: action, in: [plan], includingHidden: true) == [plan.reference],
                  "hidden plans require explicit opt-in")
        }
        check(BatchAction.restart.acceptedOutcome == .submitted && BatchAction.delete.acceptedOutcome == .submitted
              && BatchAction.trigger.acceptedOutcome == .succeeded && BatchAction.resume.acceptedOutcome == .succeeded,
              "submission is distinct from verified creation or schedule changes")
        check(BatchAction.failureOutcome(ResourceMutationFailure.jobUnverified) == .attention
              && BatchAction.failureOutcome(WorkloadMaintenance.WriteUnverified()) == .attention
              && BatchAction.failureOutcome(ResourceMutationFailure.conflict) == .failed,
              "lost replies and malformed Job responses cannot be counted as failures or successes")
        let manual = DesktopResourceRow(kind: .jobs, object: ["metadata": [
            "name": "nightly-manual", "namespace": "dev", "uid": "run",
            "annotations": ["cronjob.kubernetes.io/instantiate": "manual"],
            "ownerReferences": [["apiVersion": "batch/v1", "kind": "CronJob", "name": "nightly", "uid": "plan", "controller": true]]
        ]])!
        let replacementOwner = DesktopResourceReference(kind: .cronjobs, name: "nightly", namespace: "dev", uid: "replaced")
        check(ResourceMutations.matchesManualJob(manual, name: "nightly-manual", owner: plan.reference)
              && !ResourceMutations.matchesManualJob(manual, name: "another-run", owner: plan.reference)
              && !ResourceMutations.matchesManualJob(manual, name: "nightly-manual", owner: replacementOwner),
              "confirm only the original manual Job name and CronJob UID")
        check(studioText("调度", language: .english) == "Schedule" && studioText("名称", language: .simplifiedChinese) == "名称"
              && studioText("标记", language: .english) == "Mark" && studioText("按名称筛选", language: .english) == "Filter by name",
              "batch controls use the active locale and bundled translations")
        print("PASS visible batch scope, hidden opt-in, grouping exclusions, submission outcomes and manual Job identity")
    }
}
