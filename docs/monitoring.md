# Menu bar monitoring and notifications

[LEO Deck](../README.md) · [简体中文](monitoring.zh-CN.md)

In the [menu bar example](images/en/menu.png), `api-01` has triggered an alert. LEO Deck is still watching the image pull issue on `api-02-worker`. Expand an issue and [choose checks by failure type](troubleshooting.md#choose-checks-by-failure-type). To keep collecting samples after closing the panel, enable [background monitoring](#background-monitoring-and-history).

## Check health and investigate issues

Health shows Pods in the selected context and namespace on the left and cluster-wide nodes on the right. Pod readiness excludes successfully completed and terminating Pods. Related Pods come from the selected namespace. Click either column for trends and issues. If your account cannot list nodes, you can still see authorized Pod data.

The dashboard shows up to four issue groups, with active alerts ahead of watched and muted groups. Expand a row for suggested checks, details or a 30-minute mute. You can select a Pod within a group. If that Pod is replaced, select a new target before continuing. Open Alerts to see all groups and recoveries.

- Triangles mark when monitoring first detected each issue. The failure may have begun earlier. Hover over a marker in the detailed chart to see its time and cause. Click the marker or its caption to inspect an issue or browse overlapping groups. The chart uses current issues and locally retained recoveries. Monitoring gaps remain blank.
- Check Pod events first for image pull and scheduling failures. For confirmed container restarts, open the affected container’s previous logs. For OOMKilled, check memory limits and exit details. Events and logs load through the workbench on demand.

## Understand sampling and event times

Each column shows its last successful sample time. Open a trend for the sample count, estimated coverage and gaps in the selected period. Coverage adds the time between consecutive minute samples. Gaps require observations on both sides. A short observation period can show zero gaps.

**By node** appears when a Pod with an issue in the selected namespace runs on an unhealthy node. Select a node or a specific replica to inspect it. Node details can show just the Pods with issues or all related Pods. Use events and logs to check whether the issues share a cause.

The issue timeline shows first detection, the first confirmed alert threshold crossing, up to eight recent mute changes and confirmed recovery. Notification delivery is separate. Older records show only the timestamps they contain. With history enabled, open details follow the same incident into recovery.

## Background monitoring and history

By default, data collection runs while Health or Alerts is open. To keep monitoring with the panel closed, open **Settings → Monitoring & Notifications**. Standard mode reuses a matching desktop Watch when available and can fall back to polling. Energy saving mode checks every two minutes. Monitoring pauses during Mac sleep and stops when you quit the app.

- Issues appear immediately on the dashboard. Alerts count after the configured duration and group by controller identity and reason. Frequent restarts count increases across containers of the same Pod over ten minutes. Disconnections, access failures and missing resources do not establish recovery.
- System notifications are off by default and require background monitoring and macOS permission. Details are hidden by default. Mute a group for a fixed interval or until the current issue ends.
- Local history defaults to 24 hours. You can shorten it to one hour or turn it off. Each series stores at most one aggregate per minute. The hourly restart count only includes observed increases and skips collection gaps. Resolved alerts include the resource name, UID, reason and timestamps. Clearing history in Trends preserves mute preferences.
