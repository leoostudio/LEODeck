# Offline desktop interaction checks

## Automated desktop regression

Run the suite from an unlocked macOS session. Keep the test window in front while it sends keyboard events. You can also start the **Offline macOS desktop checks** workflow manually in GitHub Actions.

```sh
./scripts/test-desktop-ui.command
```

The script builds a separate test app and uses a fresh offline Kubernetes fixture for each language. At 690 × 520 points it checks the empty and filtered list guides, clicks to expand the HTTP 503 diagnostic, verifies both recovery buttons remain visible, and clicks Retry. The fixture audit must show a new successful CRD read.

Run `LEODECK_TEST_GROUP_LOGS_ONLY=1 ./scripts/test-desktop-ui.command` for just the log gestures. Verify that double-clicking a collapsed or expanded group name preserves disclosure and selection. Check the arrows, single clicks, Pod double clicks, revision tabs and reuse across Pods and Deployments. Hover over each name, move to the icon and click it. Confirm that labels stay in place and that the same tab opens without changing selection. Scroll through a long list, then enter batch mode and check for stale icons.

Across two windows, follow groups of six and four containers. Open another group in snapshot mode and try switching to live follow. Check that the previous snapshot remains visible with a capacity warning and both live groups continue. Close one live group and retry. Review a queued snapshot and stop it before it starts. Verify that an individual Pod tab works throughout.

Check the elapsed times in the live usage panel, including a quiet session. Keep the panel open for two seconds, close it, then reopen it. Timers should advance without moving the Stop buttons. Scale a group, retry a failed source and check that the original timer continues. Reconnect the whole group and verify a fresh timer.

With nine streams in use, request three more. The footer and usage panel should report that two must be freed. Stop one three-stream group and check that both surfaces say a manual retry is possible. Verify that the blocked group stays idle until retry. With ten in use, retry a single failed source and check that the shortfall is one even if several other sources in that session are healthy.

With nine streams occupied, switch a two-source revision to live follow. Use **Manage Live Streams** and click a group name. Check the active tab, search, source filter, and connection. Repeat with the destination window minimized and its log pane hidden. A modal dialog in the destination should block the jump and keep the original tab selected. Return to the blocked revision, stop a different session from the warning, dismiss the popover and retry. A group that alone needs over ten streams should offer a snapshot. If a failed-source retry is blocked by other groups, check that **Manage Live Streams** appears alongside **Retry Failed** and keeps the original error.

Open the same Deployment in two workbench windows and enable live follow in each. Collapse the second pane. In the first window, click the waveform count and verify the window numbers, context, namespace, current tab, and counts. Double-click Stop for the second group. Its tab and output should remain, its pane should stay hidden, and the first group should still be following. Stop the last group and check the empty state. Reconnect, then check that closing the other window releases its streams. With several combined groups, hover over a truncated row to check the full owner list before stopping it.

For a manual check, enter a search in a group tab, filter to one Pod, click its name in a log line, then return and verify the group search and filter. Use the arrow next to the selected Pod to return to the same Pod tab. Copy the filtered text and check its source prefixes. Try a partial failure and retry. Switch namespaces while following multiple sources and verify that the old tab stops. Confirm that a denied or replaced Pod never opens another Pod's logs.

The keyboard checks exercise Space, Shift–Space, Shift–Command–A and Escape in the batch table. A space typed into the filter must leave the marks unchanged. The test temporarily binds Control–K to Finder and checks that cancelling restores filter focus. It reopens Finder and searches for `api-02` across `ops` and `qa`. Return alone must keep Finder open. Down and Return must open the QA Pod by UID, preserve the workspace scope and focus the compact back button. Escape must return to the list.

The same window opens the node label, namespace quota, and HPA policy forms through the workbench's edit requests. The test enters values in the native fields, verifies the server dry-run differences and footer bounds, and checks that Continue Editing preserves the draft. It cancels the label and quota previews, checks the below-usage quota warning and invalid HPA replica range, and confirms one HPA update in the offline fixture before reading it back.

The suite checks YAML selection, scroll position, and undo across preview. It opens the editor in a 690-point window and gives another window focus. The first drag on the lower-right grip must enlarge the editing area without losing the draft. Two simulated HPA edits trigger conflicts before preview and again before submission. Each round checks the field preview, window size, and fresh overwrite approval. Shrinking the sheet during the second conflict must preserve the selected value. The saved HPA must contain the latest remote minimum and the local maximum with only one successful YAML patch.

Also drag the divider in the conflict view and the YAML preview. Confirm both panes stay readable and the footer remains accessible. Try the same window resize with a ConfigMap YAML key and the full configuration editor.

The test also switches between namespaces with the Helm browser open and verifies that saving a resource snapshot opens its YAML.

## Menu bar health and alerts

Run `LEODECK_TEST_HEALTH_ONLY=1 ./scripts/test-desktop-ui.command` to limit the native suite to the menu, monitoring and settings. Keep the test window in focus during the run. Clicking outside the menu dismisses it.

The native suite opens the status panel in Chinese dark mode and English light mode. It checks equal columns for four QA Pods and one ready node, injects four issues into the monitor, then tests the first and last row controls, mute, recovery, partial access, disconnection and a same-name Pod replacement. It checks the fixture audit log for redundant LISTs during these interactions and when opening the trend. Switching to Alerts and the single Ops Pod must leave the node LIST count unchanged. Opening Commands stops on-demand monitoring. The suite also enables background polling, closes the panel and checks for a fresh result before turning monitoring off. It never requests notification permission.

The suite also checks the first and last trend markers, simultaneous incidents, recovery selection and stale targets. It opens previous logs and Pod events through the actual menu buttons and checks the mock request audit for the container, namespace and Pod UID.

The correlation fixture places two failing replicas and two healthy Pods on one unhealthy node. It follows the second replica into its timeline, verifies its UID, checks mute and unmute transitions, and waits for the open detail to show the matching recovery. It also checks the coverage row, last successful sample during disconnection and timestamp removal after access denial.

For a separate manual check in an isolated test account, use a test environment and synthetic resource names.

1. Check Health in both appearances. Inspect both charts at one and 24 hours and hover over observations. Verify that collection gaps remain blank. Check the command search, pinned actions, and return from a command result.
2. Enable background monitoring and test notifications. Deny permission first and verify the settings guidance. Allow notifications in System Settings, send a test, and check that hidden previews omit resource names. Click the notification to open Alerts.
3. Check an ongoing issue, timed mute, mute until recovery, and a confirmed recovery. Verify that an older notification cannot switch the selected context. Sleep and wake the Mac and confirm that the panel waits for fresh data.
4. Disable history and confirm deletion, reopen the application, and verify that old samples and resolved alerts stay cleared. Restore the test account's notification settings.

## AI diagnosis

Run `LEODECK_TEST_AI_ONLY=1 ./scripts/test-desktop-ui.command` for just the bilingual AI checks. The 465 × 375 settings fixture checks automatic selection, pinned progress, cancellation, citation failure, retry and previous configuration retention for Codex and Claude Code using local test executables and dummy credentials. It also tests an API permission error and retry, an offline model path with spaces, and explicit activation after a successful draft test with AI Assistant off. The 690 × 520 fixture verifies the three tabs, draft preservation, masked request preview, alternate API profiles and a cluster-specific selection. A simulated response includes one supported resource check and one unknown action. The check opens the intended Pod’s resource section, consumes the navigation request and leaves the unknown action unavailable. The fixture has no real API key and makes no external model requests.

For an optional check of a signed Claude Code installation, run `LEODECK_INSPECT_CLAUDE="$(command -v claude)" ./scripts/test-maintenance.command`. The installation check uses an empty home and stops before login. Verify that it prints the installed version. For API testing, change the address after entering a dummy key, verify the field clears, then cancel without saving. For offline testing, try `--model={model}` without selecting a file and verify that the message identifies the missing file.

For a manual check, filter container logs before attaching them. Inspect the request and confirm that hidden lines stay out. Change the privacy policy and confirm that the original excerpt must be reattached or deselected. Open a fresh snapshot, wait 30 seconds, and confirm that sending requires a choice between refreshing and using the historical snapshot.

## CrashLoopBackOff, OOMKilled and ImagePullBackOff

Run `LEODECK_TEST_AI_ONLY=1 LEODECK_TEST_AI_EXPIRY=1 ./scripts/test-desktop-ui.command` to include the 30-second expiry check in each language. The fixture expands and collapses the incident timeline, injects a local AI response, checks all three live verdicts, opens the current turn's S1 citation, and deselects the status evidence. With the expiry check enabled, it reselects status and waits for all findings to become stale without user input. These checks use the native UI and synthetic data.

In a disposable case, compare the timestamp and source of a cluster exit with local detection. Check that a repeated refresh does not duplicate the exit. After changing the container or submitting a repair, verify that earlier evidence cannot support a current diagnosis. Check the Markdown review for ordered timestamps and aggregate counts. Raw logs, AI replies, configuration values and object names must stay out of the incident timeline.

The bilingual AI check also opens the investigation from the Pod inspector, collects previous logs, resumes the case, opens both repair sheets, checks a restored reference in the YAML editor, and stops verification. It follows the same workload through OOM and image pull failures in read-only mode, verifies summary retention and checks that pull failures never request previous logs. It never confirms a cluster write. Run `./scripts/test-maintenance.command` for the simulated patch, disconnected rollback, exit races, readiness window and EndpointSlice checks.

The same GUI fixture checks the evidence sections before and after log collection, explicit confirmation, resuming a confirmed case and undo. For the actual rollout run `./scripts/test-kind-e2e.command --crashloop`. It uses a disposable cluster, a synthetic Secret and a namespace reader with no Secret access. It runs the workspace logic without clicking through the GUI or sending anything to a model. Allow at least five minutes after the patch for stability monitoring.

For release testing, use a disposable Deployment with two retained revisions and a synthetic configuration dependency. Remove one required environment reference in the second revision so startup fails.

1. Disable AI and inspect the failing Pod. Check the blocking container, exit details, revision counts, event navigation and resume action. Confirm that another Pod with the same labels but a different owner is excluded.
2. Enable AI and read previous logs. Check that attaching is opt-in and the evidence preview contains no manifest. Allow another exit before sending and verify that sending stops until you explicitly select historical analysis or attach a fresh excerpt. Check that historical answers have no live check buttons.
3. In read-only mode, verify that repair actions are absent. With write access, open the reference draft, change the Deployment elsewhere and check that stale confirmation fails. Check that rollback requires explicit acknowledgement and targets only the Pod template.
4. After an authorized repair in the disposable environment, verify that replacing a replica or incrementing a restart counter resets the timer. Confirm that the case survives collapsing the inspector and stops on namespace change.
5. Switch between failing containers. Check that the event, exit and previous log options belong to the chosen container. Check memory limits for an OOM and pull errors for a missing image.
6. Verify endpoint coverage after five stable minutes. Try both failed and unverified business outcomes. Confirm the exported review reflects the chosen outcome and omits logs, object names and environment values.

## Manual walkthrough

Prepare a fresh directory for each run from the repository root.

```sh
fixture=$(python3 Tests/Fixtures/desktop-gui.py --prepare "$(mktemp -d /tmp/leodeck-desktop.XXXXXX)")
```

Use a development app with a separate bundle identifier. In its development entry point, set `UserDefaults.standard.set(false, forKey: "automaticallyCheckForUpdates")` before constructing the app delegate. Inject the returned directory into `WorkbenchModel(files: EnvironmentFiles(directory: …))` and use `-studioLanguage english` for the labels below. The fixture's executable handles all Kubernetes commands locally and rejects writes. It reads the fixture kubeconfig path exclusively. Its cluster address ends in `.invalid`.

## Finder

1. Open the `desktopResourceFinderButton` toolbar control. Verify focus moves to `desktopResourceFinderName`.
2. Enter `api-02`. Verify that `desktopResourceFinderResult-pods/qa/api-02` is selected ahead of `desktopResourceFinderResult-pods/qa/api-02-worker`. Press Return and expect the inspector to show `api-02` in `qa`. Reopen Finder and search `02-w` to verify partial matching opens `api-02-worker`.
3. Open `desktopResourceFinderScope`, add `ops` with `desktopResourceFinderNamespace-ops`, and apply using `desktopResourceFinderApplyNamespaces`. Search exactly `api-02` and verify `desktopResourceFinderSameNameResults` reports two same-name resources. Press Return before choosing a row and confirm Finder asks for a choice. Use the arrow keys to choose between `ops` and `qa`. Press Return and verify the inspector displays the selected namespace and keeps the main workspace namespace until you choose Locate in Resource List.
4. When the inspected result belongs to `ops` and the window remains in `qa`, verify `desktopInspectorLocateFoundResource` is available. Activate it and verify the main resource table selects the `ops` Pod. Reopen Finder and use `desktopResourceFinderHistory` to restore the previous search.

With `api-02` open, the last matching `detail` record in the fixture's `gui-audit.jsonl` identifies the namespace and UID read by kubectl. QA and ops use `desktop-qa-Pod-api-02` and `desktop-ops-Pod-api-02`, respectively. The resource table independently supports non-contiguous matching. Set the list's search mode to Fuzzy and enter `a02` to find `api-02` and `api-02-worker`.

## Batch keyboard selection

1. In the `qa` resource table, clear search and turn on `desktopBatchMode`. Focus `desktopResourceTable` and select `api-01`. Space should mark that row and update `desktopBatchSelectionCount` to one visible item.
2. Move to `api-02` and press Shift–Space. Both rows should be marked. Press Shift–Command–A and expect all four visible QA rows marked. Escape should clear the marks.
3. Focus the resource filter and type a space. The filter should receive the keystroke and the number of marked rows should remain unchanged. The batch mark controls expose `Mark <resource name>` labels.

## VoiceOver

Turn on VoiceOver for the isolated app walkthrough. Use the VoiceOver cursor to move from the Find Resources toolbar button to the popover heading and search field. Verify the no-text icon controls have spoken labels and that both `api-02` results are distinguishable by their kind, namespace, and status. Compare the selected result with the visible keyboard highlight. In the main table, verify the batch toggle, row mark checkboxes, and visible/hidden count can be reached and identified. Tab order, VoiceOver cursor order, and spoken state should each be checked on the running app.

## First run without a kubeconfig

```sh
fixture=$(python3 Tests/Fixtures/desktop-gui.py --prepare "$(mktemp -d /tmp/leodeck-desktop.XXXXXX)" --no-kubeconfig)
```

Start the isolated app with that fixture. Activate **Configure Kubeconfig…** (`desktopConfigureKubeconfig`) and verify it opens **Settings → Cluster Connection**, where `settingsAddKubeconfigFiles` is present. Add `$fixture/fixture.kubeconfig`, select **Save and Scan Again**, and verify that the workspace loads the QA Pod table. The initial preference targets an absent path inside the fixture directory.
