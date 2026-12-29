# Offline desktop interaction checks

## Automated desktop regression

Run the suite from an unlocked macOS session. Keep the test window in front while it sends keyboard events. You can also start the **Offline macOS desktop checks** workflow manually in GitHub Actions.

```sh
./scripts/test-desktop-ui.command
```

The script builds a separate test app and uses a fresh offline Kubernetes fixture for each language. It launches each instance in the foreground with LaunchServices and checks for a completion line matching the requested language. A crash or early quit fails the run even if the launcher exits successfully. If a focus check fails, inspect the reported activation, key window, sheet and occlusion states. Keep the desktop unlocked and avoid switching Spaces during the run.

Run `LEODECK_TEST_PROJECTS_ONLY=1 ./scripts/test-desktop-ui.command` to focus on Project Workspace. Check project switching, Quick Open, source and form edits, and the render preview in both languages.

Run `LEODECK_TEST_PULSE_ONLY=1 ./scripts/test-desktop-ui.command` for Overview. The fixture starts with six nodes, one missing usage sample, two unready Pods and a warning for one of those Pods. The test opens a card, checks the related event, switches nodes, selects a server in the rack and opens a grouped issue in a narrow window. It checks the role, OS image and boot time across three columns of cards in a wide window, including long image names, denied kubelet access and a missing disk counter. It verifies two root cgroup samples exclude Pod I/O, then switches to a separate offline Prometheus fixture. Two extra nodes exercise pagination, long hostnames, selection, restoring the rack page after comparison and returning to one page when the nodes disappear. The question field must float at the bottom center of the full-height scroll view in both sizes and open a draft without sending. Set `LEODECK_REVIEW_FIXTURES` to an existing output directory for captures in both languages.

The Overview check sends wheel input to the history scroll view, sends End and Escape through AppKit, and changes the number of visible conversations while the picker is open. It checks both scroll limits, the selected session and the original draft. For ten cycles per language with a 32-second pause across two timestamp refreshes, run

```sh
LEODECK_TEST_PULSE_ONLY=1 LEODECK_TEST_PULSE_STRESS=1 ./scripts/test-desktop-ui.command
```

The test app stops on the first AppKit exception and writes its name, reason and stack to the test log. Check this failure before investigating a later layout crash. Send key events through AppKit because a SwiftUI scroll view's document view may omit optional key-binding methods.

At 690 × 520 points it checks the empty and filtered list guides, clicks to expand the HTTP 503 diagnostic, verifies both recovery buttons remain visible, and clicks Retry. The fixture audit must show a new successful CRD read.

Run `LEODECK_TEST_GROUP_LOGS_ONLY=1 ./scripts/test-desktop-ui.command` for just the log gestures. Verify that double-clicking a collapsed or expanded group name preserves disclosure and selection. Check the arrows, single clicks, Pod double clicks, revision tabs and reuse across Pods and Deployments. Hover over each name, move to the icon and click it. Confirm that labels stay in place and that the same tab opens without changing selection. Scroll through a long list, then enter batch mode and check for stale icons.

Across two windows, follow groups of six and four containers. Open another group in snapshot mode and try switching to live follow. Check that the previous snapshot remains visible with a capacity warning and both live groups continue. Close one live group and retry. Review a queued snapshot and stop it before it starts. Verify that an individual Pod tab works throughout.

Check the elapsed times in the live usage panel, including a quiet session. Keep the panel open for two seconds, close it, then reopen it. Timers should advance without moving the Stop buttons. Scale a group, retry a failed source and check that the original timer continues. Reconnect the whole group and verify a fresh timer.

With nine streams in use, request three more. The footer and usage panel should report that two must be freed. Stop one three-stream group and check that both surfaces say a manual retry is possible. Verify that the blocked group stays idle until retry. With ten in use, retry a single failed source and check that the shortfall is one even if several other sources in that session are healthy.

With nine streams occupied, switch a two-source revision to live follow. Use **Manage Live Streams** and click a group name. Check the active tab, search, source filter, and connection. Repeat with the destination window minimized and its log pane hidden. A modal dialog in the destination should block the jump and keep the original tab selected. Return to the blocked revision, stop a different session from the warning, dismiss the popover and retry. A group that alone needs over ten streams should offer a snapshot. If a failed-source retry is blocked by other groups, check that **Manage Live Streams** appears alongside **Retry Failed** and keeps the original error.

Open the same Deployment in two workbench windows and enable live follow in each. Collapse the second pane. In the first window, click the waveform count and verify the window numbers, context, namespace, current tab, and counts. Double-click Stop for the second group. Its tab and output should remain, its pane should stay hidden, and the first group should still be following. Stop the last group and check the empty state. Reconnect, then check that closing the other window releases its streams. With several combined groups, hover over a truncated row to check the full owner list before stopping it.

For a manual check, enter a search in a group tab, filter to one Pod, click its name in a log line, then return and verify the group search and filter. Use the arrow next to the selected Pod to return to the same Pod tab. Copy the filtered text and check its source prefixes. Try a partial failure and retry. Switch namespaces while following multiple sources and verify that the old tab stops. Confirm that a denied or replaced Pod never opens another Pod's logs.

The keyboard checks exercise Space, Shift–Space, Shift–Command–A and Escape in the batch table. A space typed into the filter must leave the marks unchanged. The test temporarily binds Control–K to Finder and checks three consecutive times that Escape closes Finder and restores filter focus. It reopens Finder and searches for `api-02` across `ops` and `qa`. Return alone must keep Finder open. Down and Return must open the QA Pod by UID, preserve the workspace scope and focus the compact back button.

Keep one Pod marked behind the compact inspector. Shift–Command–A must leave that mark unchanged. Open the related Service, then press Escape twice. The first press returns focus to the Pod’s back button and the second reveals the list with its original mark. Reopen the inspector and use Find to reveal and focus the filter.

In `qa`, open XRay for the same Pod and refresh. Check that the selected UID is unchanged after the new detail arrives. Open the root detail and press Escape to return to that tree. With `LEODECK_REVIEW_FIXTURES` set to an output directory, compare both languages’ `finder-confirmation`, `compact-pod`, `compact-service`, `compact-deployment`, `dependency-tree` and `catalog-recovery` captures.

The same window opens the node label, namespace quota, and HPA policy forms through the workbench's edit requests. The test enters values in the native fields, verifies the server dry-run differences and footer bounds, and checks that Continue Editing preserves the draft. It cancels the label and quota previews, checks the below-usage quota warning and invalid HPA replica range, and confirms one HPA update in the offline fixture before reading it back.

The suite checks YAML selection, scroll position, and undo across preview. It opens the editor in a 690-point window and gives another window focus. The first drag on the lower-right grip must enlarge the editing area without losing the draft. Two simulated HPA edits trigger conflicts before preview and again before submission. Each round checks the field preview, window size, and fresh overwrite approval. Shrinking the sheet during the second conflict must preserve the selected value. The saved HPA must contain the latest remote minimum and the local maximum with only one successful YAML patch.

Also drag the divider in the conflict view and the YAML preview. Confirm both panes stay readable and the footer remains accessible. Try the same window resize with a ConfigMap YAML key and the full configuration editor.

The test also switches between namespaces with the Helm browser open and verifies that saving a resource snapshot opens its YAML.

## Focused workspace checks

Run `LEODECK_TEST_NAMESPACE_GROUPS_ONLY=1 ./scripts/test-desktop-ui.command` to check keyboard search, returning from a shared member, opening group settings, bulk selection within search results and applying a group to the original workspace in Chinese and English. The test also clicks the two Pods named `api-02` in `qa` and `ops`. It checks native row identities, selection and inspector identity after changing scopes and refreshing. Replacing the selected Pod with a new UID must clear the selection without selecting the replacement. A delayed group read completes after switching back to a standalone namespace and must leave that list and its selection intact.

Run one command at a time from the repository root in an unlocked macOS session. Each command uses the offline fixture in both languages.

| Check | Command |
| --- | --- |
| Resource search and keyboard navigation | `LEODECK_TEST_FINDER_ONLY=1 ./scripts/test-desktop-ui.command` |
| Resource creation and dry run | `LEODECK_TEST_CREATION_ONLY=1 ./scripts/test-desktop-ui.command` |
| Operation protection and confirmations | `LEODECK_TEST_PROTECTION_ONLY=1 ./scripts/test-desktop-ui.command` |

See the [resource search](../../docs/workspace.md#extended-search), [creation](../../docs/workspace.md#create-or-apply-resources) and [operation protection](../../docs/workspace.md#operation-protection) guides for the user-facing steps. For checks that require a disposable cluster, see the [Kubernetes test guide](../../docs/development.md#kubernetes-end-to-end-tests).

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

## Global AI entry and conversation center

Use two disposable workspaces with the offline fixture and repeat in Chinese and English.

1. Turn AI Assistant off. Check that the sidebar, overview, toolbar and View menu have no AI controls. Bind Shift–Command–I to Find Resources, enable AI Assistant and confirm the View menu offers Shift–Command–J for the assistant. Restore the default search shortcut and confirm Shift–Command–I opens and hides the assistant. Shift–Command–A must still mark visible batch rows.
2. Open the assistant on the cluster overview without selecting a resource. Submit a fixture question, hide the assistant before the answer arrives and navigate to Pods. Check the toolbar for activity followed by an unread count. Return to Overview and type a question in the floating field. Check the clock beside the lightbulb for the same unread count. With a pending approval, check for an orange exclamation mark and both counts in VoiceOver. Open **Chat history**, press Escape and check the draft. Reopen the picker, scroll past the fourth row, resume the unread conversation and verify the count clears. Hide the assistant and check the original draft. Check that Overview has no separate AI header button or conversation list.
3. Create several conversations including two with the same resource name in different windows. Leave a different unsent draft in each window. In the first window, use **View → AI Conversation Center** and compare the window numbers, contexts, namespaces and activity with the overview. Check that hidden conversations and on-disk archives are absent. Press Escape and check both drafts.
4. Hide the second assistant and minimize its window. From **Chat history → View all** in the floating field on the first overview, choose the conversation in the second window. Check that its window comes forward with the same draft and evidence. Verify the source window retained its own selection, scope and draft. Repeat with a different conversation in the current window.
5. Leave a dialog or Quick Start open in the destination. Check that the center explains why the jump failed and stays open. Change the destination namespace, hide a conversation or close the window while the center is open. Its obsolete rows must disappear and never reopen a different conversation.

## Encrypted chat recovery

Run `LEODECK_TEST_ARCHIVE_RESTART_ONLY=1 ./scripts/test-desktop-ui.command` to launch two independent test processes per language. The first quits immediately after receiving general and cluster replies. The second verifies retention, refreshes cluster evidence, opens **Manage conversations → Archive**, resumes the general chat and clears the archive. Both use a temporary directory and a shared test key. The login Keychain is untouched.

For a manual check with a disposable profile, enable local conversation storage for 24 hours and ask one question in each mode. Close the window, reopen it and resume each chat under the same environment and namespace. Leave one draft unsent and mark one turn private. Quit and reopen the app. Confirm neither is listed. Check that the previous summary is absent from request preview until you select **Quote in draft**. Verify that switching namespaces hides both chats, and shortening retention or clearing history removes the corresponding restored summaries.

## AI diagnosis

- In each language, test light and dark appearances, increased contrast and Reduce Motion. Tab through the composer with VoiceOver. While marked text is active in a Chinese input method, Command-Return must not send. Switch windows during a wait and check that the hidden panel stops animating.
- Open resource diagnosis and verify that its status and suggestions appear directly in Chat. Select a suggestion while editing a draft. Cancel replacement and check the original text, then replace it and verify no request was sent. Open **Evidence & privacy** from the service menu to review attachments and privacy. Return to chat and open Timeline. The editor should be hidden on both detail pages and restored with the draft on return.
- Select a second Pod with a long draft on the first. Click the original name to locate it, then switch explicitly and return. Verify no request is sent, no draft transfers, and the reading position survives. Repeat with a replacement UID and a same-name Pod in another namespace.
- Test ⌘K, ⇧⌘E, ⇧⌘F, Esc and ↑ in an empty editor. Repeat with marked Chinese text, a nonempty draft, a terminal, a custom resource finder shortcut and a modal sheet. Check VoiceOver names for the target, switch action, editor, preview and expanded panels.
- Select a filtered log excerpt, compare the previous instance and change the container during the read. Confirm no stale comparison opens. With a different Pod in the assistant, verify direct attachment and follow-up are unavailable. With the same Pod, confirm only the redacted selection is attached.
- Check an incomplete cluster sample, a changed restart count, a failed read and manual recovery confirmation. Refresh must invalidate that confirmation. Verify cancelled requests remain in sequence and selected answer text is appended only on explicit action.
- Send a delayed fixture request in Quick Assistant. Enter AI Workbench from the navigation sidebar while waiting. Type a draft, return to Quick Assistant and verify that exactly one reply arrives in the original conversation. Repeat with a log selected and a maximized terminal. Verify that typing into the workbench never enters terminal input. Use Back to restore the original page and check the selected tab. Verify the console has no AI tab.
- From the overview, drag the assistant divider and double-click it to reset. Expand the assistant, toggle both side panels and restore the sidebar. Try a long resource name, endpoint, and multiline question with attached logs. Verify the destination, warning and preview remain reachable.
- Resize the area to the right of the navigation sidebar below 860 points and back above 900 points. Check that the compact assistant covers the page and returns to its right edge. Drag and double-click the divider, adjust its value using accessibility commands, then press ⇧⌘F to enter and exit AI Workbench. The same session, draft and log selection must survive. Check assistant widths of 719, 720, 1079 and 1080 points with both sidebars toggled and long resource names.
- With eight sessions open, diagnose another Pod and check that the previous editor cannot send. Hide one session and verify that this does not release a slot. Remove a disposable session, retry from the original Pod and verify its UID. Inspect the previous log timestamp before explicitly reattaching it.
- Start a slow request, type another draft and cancel. Review the stage and edit the interrupted question. Compare the new snapshot and preview before sending. A single historical analysis must not change the next draft to historical mode. While reading a previous reply, check for the new-activity button without losing the reading position.
- At a Pod suggestion, open the read-only check. Record insufficient evidence, refresh, then mark a different result. Navigation alone must not imply success. Confirm that a refuted item leaves the context of all dependent branches. Inspect the handoff for names, log excerpts, URLs and free-form questions before exporting it.
- Apply a tested profile to one disposable cluster. Verify the cluster name, unchanged default in a second cluster, and an explicit HTTP warning for a plain HTTP fixture. Switch clusters between testing and applying, then verify the previous test cannot authorize the new target.

Run `LEODECK_TEST_AI_LAYOUT_ONLY=1 LEODECK_TEST_AI_EXPIRY=1 ./scripts/test-desktop-ui.command` to measure the 420 pt sidebar, long draft, the three-column workbench and compact layout in both languages. This checks sidebar search aliases, toolbar activity, resource handoff, the 30-second refresh path, and how suggestions and editor controls adapt as logs open and close. The interactive suite also tests the focus button and return to the sidebar.

Add `LEODECK_TEST_AI_FOCUS_LOSS=1` to reproduce focus loss before request preview. The fixture hides its own app and waits for it to relinquish keyboard focus. The original window must regain focus before the native preview click. Check that Escape returns to the evidence page with the draft and request count unchanged. Run one GUI suite at a time in an unlocked desktop session.

Run `LEODECK_TEST_TRACE_ONLY=1 ./scripts/test-desktop-ui.command` for the 920 pt and 340 pt native execution trace. In both languages, select a model phase on a later page, isolate a blocked attempt and start and pause replay. Set `LEODECK_REVIEW_FIXTURES` to an existing output directory to capture the views. No live model or cluster is required.

For an optional live run, set `LEODECK_TEST_TRACE_CODEX` to the absolute path of a signed, logged-in Codex CLI and run `./scripts/test-desktop-ui.command`. This mode uses model quota for two Chinese general-chat requests about Kubernetes probes. The second request includes the first exchange. The workbench uses isolated cluster fixtures and the prompts contain no cluster evidence. The test checks elapsed time before and after resizing, pauses and resumes playback across layouts, then verifies that the two replies and the unsent draft remain intact. Use `LEODECK_REVIEW_FIXTURES` to save screenshots, including the model replies.

For the longer test, also set `LEODECK_TEST_TRACE_KUBECTL` to the absolute path of a trusted kubectl executable. This replaces the general chat with ten live Codex requests about one synthetic Pod and consumes model quota. The test uses kubectl against a loopback HTTP fixture with an empty kubeconfig. It checks each preflight read against an independent GET count, filters by kubectl, opens a call, switches widths and runs replay at 4×. Refresh reads outside the attempt are excluded from the trace. The model has no shell access. Replay must add zero GETs and zero model attempts.

Run `LEODECK_TEST_AI_ONLY=1 ./scripts/test-desktop-ui.command` for just the bilingual AI checks. The 465 × 375 settings fixture checks automatic selection, pinned progress, cancellation, citation failure, retry and previous configuration retention for Codex and Claude Code using local test executables and dummy credentials. The report checks alternate between official and custom services three times, then switch from a simulated proxy to a direct route while watching for stale values. No proxy connections are made. The suite also tests an API permission error and retry, an offline model path with spaces, and explicit activation after a successful draft test with AI Assistant off. The quick connection check discovers the fixture CLIs, simulates an expired login and retries with a valid fixture. It checks that remembering the service keeps the default and the draft intact. The 690 × 520 fixture verifies the inline resource summary, suggestion, Evidence & privacy, Chat and Timeline, opens the session manager and memory panel, dismisses each with Escape and checks draft preservation, masked request preview, alternate API profiles and a cluster-specific selection. A simulated response includes one supported resource check and one unknown action. The check opens the intended Pod’s resource section, consumes the navigation request and leaves the unknown action unavailable. The fixture has no real API key and makes no external model requests.

For repeatable layout checks, set `LEODECK_REVIEW_FIXTURES` to the absolute path of an existing output directory when running the desktop suite. The test app saves PNGs of its settings, conversation, session manager, context and timeline views for each language. These capture the fixture content views only. Some native window materials and button labels may be absent from the images, so use the live window to check contrast.

Resize the assistant across 720 and 1080 pt in both languages. With at least 370 pt of height, confirm the conversation sidebar opens by default at 720 pt and collapses below it. Open context and close it again. At 1080 pt both panels should fit together. Use ⌘K and switch between sessions with distinct drafts. Open Manage conversations with long resource names and a draft in progress. Verify that the resource, localized date, New conversation and Done remain readable. With VoiceOver, check the current and unread sessions, the actions menu and Remove reference. Open a request preview with a long fixture endpoint. Verify the port, scroll through the full destination and messages, and check that the HTTP warning and Cancel remain visible without sending.

Check that the answer shows citations, missing data and conflicting evidence while Next steps stays collapsed. Expand it and open an available read-only check. Verify that the next answer starts collapsed and that reading an earlier answer prevents automatic scrolling.

For a long conversation, pin the first reply and reference it after twelve more turns. Check the full request and Timeline for the full pairs and summaries. Refresh the evidence, inspect the previous version, and verify that an old citation cannot stand in for a current one. Exclude a source turn and confirm its dependent turns disappear from context across branches. Check that a related resource requires confirmation and that closing the source removes the attachment.

With a delayed fixture, scroll up while waiting, type a second question and switch conversations. Check unread status, draft preservation, return to the latest reply and cancellation. Verify the progress waveform stays still for the first 300 ms and when Reduce Motion, Increase Contrast or Low Power Mode is on. Check that waiting for approval pauses the animation and that a background conversation still shows its activity. After two seconds the timer appears without moving the icon. Expand the stage to compare completed steps with the Timeline. At ten seconds the composer should not receive a duplicate hint. After thirty seconds, check that only remote providers show a potential billing warning. Test a streamed HTTPS reply and a nonstreaming CLI reply. Only a real content event should trigger the receiving state. Inspect the exported Timeline for the absence of prompts, replies, paths, endpoints and credentials. Enable encrypted history in a disposable test profile, restart, recheck the original UID, verify read-only access and erase the archive.

Test a Codex model rejection after local sign-in passes. At 640 × 470, verify that the footer action and CDX-302 remain visible. Run a local check from troubleshooting, close and reopen it, then run the anonymous network check. Both results must leave the model failure intact. Verify the copied report excludes paths, key values, raw status text and proxy addresses. Only an explicit full retry should send a new model request. Change the credentials directory and verify that all three results reset.

For an optional check of a signed Claude Code installation, run `LEODECK_INSPECT_CLAUDE="$(command -v claude)" ./scripts/test-maintenance.command`. The installation check uses an empty home and stops before login. Verify that it prints the installed version. For API testing, change the address after entering a dummy key, verify the field clears, then cancel without saving. For offline testing, try `--model={model}` without selecting a file and verify that the message identifies the missing file.

For a manual check, filter container logs before attaching them. Inspect the request and confirm that hidden lines stay out. Change the privacy policy and confirm that the original excerpt must be reattached or deselected. After 30 seconds, submit a live status question directly and verify the recheck keeps the next draft. For historical analysis, verify the explicit snapshot indicator. Replace the target UID and ensure neither old evidence nor a queued message goes to the replacement.

While the assistant is collecting, submit a supplement. Inspect the resulting inline confirmation and remove the log. When the model is already waiting, submit another detail and queue a separate question. Withdraw the queued item and check that a newer draft is retained. Compare Stop and reassess with Redirect. A stale confirmation, an old model response or an authorization change must never cause another implicit call.

## CrashLoopBackOff, OOMKilled and ImagePullBackOff

After a failed Codex sign-in test the fixture opens troubleshooting, checks the report for CDX-301 and path redaction, then closes it without changing providers. For additional checks on a second Mac, review the following with a test account.

- Start from Finder with a different PATH from iTerm2. Import the terminal command once, confirm the proposed paths, then repeat the same command and check that it expires. Check locally without requesting a model.
- Use a test account with Keychain storage and a non-default Codex directory. Check local sign-in, then test a synthetic diagnosis. Cancel device login and verify that no device code appears in the report. Complete a separate device login if permitted, then verify the terminal account is unchanged.
- Test a system HTTPS proxy, an explicit local proxy and a trusted enterprise PEM. Change the certificate after successful setup and check that the next request requires renewed approval. Confirm an authenticated proxy URL is rejected and the report contains no proxy or host.
- With a custom Codex provider, choose Follow and check the address, model and source. Test a provider token, an app-visible provider variable and a key saved for the same endpoint. Cancel before activation and verify the active profile is unchanged. After activation restart the app, change the model and confirm the same endpoint remains active.
- For credentials available only inside iTerm2, generate the one-time authorization command and check the scheme, host, port and variable. Cancel or enter NO and verify the secret stays empty. Authorize a test variable and verify that a failed activation preserves the previous profile.
- Use a disposable API-key-only auth.json. Confirm explicit approval is required and replacing the key invalidates approval. A file containing ChatGPT tokens must be rejected. Never attach either file to a report.
- Test HTTP with a disposable key and loopback service. Check CDX-323 in the narrow settings window and verify the test remains available. Verify a 307 response never reaches a second route. Switch to HTTPS and verify the old credential is cleared. For Model API, confirm the full endpoint and supply its own key.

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
