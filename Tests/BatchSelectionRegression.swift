import Foundation

extension MaintenanceSmoke {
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
        check(warningSelection.targets(for: .restart, in: rows) == [api.reference, worker.reference, healthyAPI.reference],
              "batch restart preserves all marked targets across local filters")

        let noVisibleMarks = BatchResourceSelection(marks: marks, visibleRows: [unmarked])
        check(noVisibleMarks.visibleCount == 0 && noVisibleMarks.hiddenCount == 3
              && noVisibleMarks.targets(for: .delete, in: rows).isEmpty,
              "batch delete has no targets when the filter hides every marked resource")
        print("PASS batch delete visibility, review targets and preserved restart selection")
    }
}
