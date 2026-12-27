# Investigate a failing Pod and verify recovery

[LEO Deck](../README.md) · [简体中文](troubleshooting.zh-CN.md)

Select an affected Pod and choose **Investigate** in the inspector. AI is optional. Each workspace keeps one investigation while the inspector is collapsed. Switching context or namespace clears progress.

[Restart example](#a-pod-keeps-restarting-after-a-rollout) · [Failure types](#choose-checks-by-failure-type) · [Evidence](#check-the-evidence-and-timeline) · [Verify recovery](#review-changes-and-verify-recovery)

## A Pod keeps restarting after a rollout

In the [workspace screenshot](images/en/workbench.png), the previous log for `api-01` reports a missing `REDIS_URL`. Choose **Investigate** and read the previous log. Verify that it belongs to the failed instance.

<a href="images/en/diagnosis.png"><picture><source media="(max-width: 600px)" srcset="showcase/en/diagnosis-mobile.webp"><img src="showcase/en/diagnosis.webp" alt="The investigation separates observed exit and rollout details from the hypothesis that a missing REDIS_URL reference caused the crash"></picture></a>

S1 and L1 refer to the exit status and previous log. R1 and R4 refer to the rollout. In the [full inspector](images/en/diagnosis.png), choose **Compare Deployment configuration** to check whether the same container lost a required reference. Check the application requirements and referenced key before confirming a cause.

## Choose checks by failure type

Choose the affected container when several are failing.

- **CrashLoopBackOff.** Check exit details, probes and startup errors. Both the log viewer and investigation try to verify the previous instance. Treat unverified excerpts as historical context. If the Pod restarts again, explicitly choose historical analysis or collect fresh logs. AI suggestions can open supported read-only checks. Refresh stale evidence first.
- **OOMKilled.** Compare memory requests and limits, recent usage and changes across revisions. Neither exit code 137 nor post-restart usage establishes a memory leak.
- **ImagePullBackOff, ErrImagePull and InvalidImageName.** Check pull events and image versions for registry access, path, platform, certificate and network issues. For **CreateContainerConfigError**, check configuration sources and keys. These paths skip application logs.

## Check the evidence and timeline

The CrashLoopBackOff inspector separates **confirmed facts**, **possible causes** and **missing evidence**. Source labels S, L, E and R identify status, previous logs, warnings and revisions. For example, an explicit missing `REDIS_URL` startup error paired with a removed required reference on the same container suggests a cause. Check the object, key and application requirements. The investigation does not fetch Secret values or automatically attach local conclusions to model requests. **I verified this cause** records your assessment for this round only. You can undo it, and updating evidence or switching containers clears it.

Expand **Incident timeline** to see the latest 64 entries, newest first. Cluster timestamps come from ReplicaSet creation, container exits and related warnings. Evidence collection, write receipts, verification and timer resets use the local clock. Operator actions have a separate label. A reused ReplicaSet can predate a rollout. The Markdown review orders entries chronologically within each round and records only aggregate AI check counts in the timeline.

**Evidence check** compares each AI summary, observation and hypothesis with the citations in that request. Click a citation to inspect the source. Local rules recognize specific claims about exits, restart counts, missing variables, nearby warnings and revision readiness. Complex claims and missing citations show **Insufficient evidence**. If S1 reports exit code 1 and the assistant says 137, the result shows **Conflict**. Citation IDs are local to each request. Refresh and analyze again after 30 seconds, a target change or repair submission. **Supported** still requires operator judgment. AI cannot confirm a cause or authorize a write.

## Review changes and verify recovery

1. Check the failing container, exit code, timestamp and events. Optionally read the last 100 lines from the previous instance. The Pod UID and exit record are checked before and after collection. To use AI, opt in to attaching logs, [review the redaction, model and request](ai.md#review-before-sending), then send manually. Revision evidence contains only revision and readiness information. Template differences stay local.
2. For a verified Deployment, compare the current and preceding available revisions. If startup logs indicate a missing variable, check the reference and dependency. Previous revision readiness cannot prove historical stability. A restore draft requires a missing variable in the verified log, a matching removed required Secret or ConfigMap key reference and no envFrom imports in either revision. Review the YAML diff and server preflight before confirming. Rolling back the Pod template affects the entire Deployment and requires separate confirmation. For GitOps, fix the source of truth. Read-only users can select **Fixed elsewhere, verify recovery**.
3. Start verification to sample about every 15 seconds for up to 15 minutes. A completed rollout and all replicas ready without new restarts for five consecutive minutes indicate stability. Replica, rollout or restart counter changes and sampling gaps reset the timer. Without a verified Deployment only the original Pod UID is tracked. Another supported failure type pauses observation. Select a failed replica to continue with a new round. The summary is retained. Logs and pending writes stay behind.
4. Optionally check ready endpoints of matching Services. Exercise the business flow yourself, record success, failure or unknown, and export a Markdown review as needed. Leave the cause unconfirmed unless you have verified it yourself. No business requests are sent. Ending the case leaves submitted changes in effect.
