# Offline desktop interaction checks

## Automated desktop regression

Run the suite from an unlocked macOS session. Keep the test window in front while it sends keyboard events. You can also start the **Offline macOS desktop checks** workflow manually in GitHub Actions.

```sh
./scripts/test-desktop-ui.command
```

The script builds a separate test app and uses a fresh offline Kubernetes fixture for each language. At 690 × 520 points it checks the empty and filtered list guides, clicks to expand the HTTP 503 diagnostic, verifies both recovery buttons remain visible, and clicks Retry. The fixture audit must show a new successful CRD read.

The keyboard checks exercise Space, Shift–Space, Shift–Command–A and Escape in the batch table. A space typed into the filter must leave the marks unchanged. The test temporarily binds Control–K to Finder and checks that cancelling restores filter focus. It reopens Finder and searches for `api-02` across `ops` and `qa`. Return alone must keep Finder open. Down and Return must open the QA Pod by UID, preserve the workspace scope and focus the compact back button. Escape must return to the list.

The same window opens the node label, namespace quota, and HPA policy forms through the workbench's edit requests. The test enters values in the native fields, verifies the server dry-run differences and footer bounds, and checks that Continue Editing preserves the draft. It cancels the label and quota previews, checks the below-usage quota warning and invalid HPA replica range, and confirms one HPA update in the offline fixture before reading it back.

The suite checks YAML selection, scroll position, and undo across preview. It opens the editor in a 690-point window and gives another window focus. The first drag on the lower-right grip must enlarge the editing area without losing the draft. Two simulated HPA edits trigger conflicts before preview and again before submission. Each round checks the field preview, window size, and fresh overwrite approval. Shrinking the sheet during the second conflict must preserve the selected value. The saved HPA must contain the latest remote minimum and the local maximum with only one successful YAML patch.

Also drag the divider in the conflict view and the YAML preview. Confirm both panes stay readable and the footer remains accessible. Try the same window resize with a ConfigMap YAML key and the full configuration editor.

The test also switches between namespaces with the Helm browser open and verifies that saving a resource snapshot opens its YAML.

## Menu bar health and alerts

The native suite opens the status panel in each language. It checks the four QA Pods and one ready node, switches to Alerts and the single Ops Pod, and verifies that the node LIST count is unchanged. Opening Commands stops on-demand monitoring. The suite also enables background polling, closes the panel and checks for a fresh result before turning monitoring off. It never requests notification permission.

For a separate manual check in an isolated test account, use a test environment and synthetic resource names.

1. Check Health in both appearances. Inspect both charts at one and 24 hours and hover over observations. Verify that collection gaps remain blank. Check the command search, pinned actions, and return from a command result.
2. Enable background monitoring and test notifications. Deny permission first and verify the settings guidance. Allow notifications in System Settings, send a test, and check that hidden previews omit resource names. Click the notification to open Alerts.
3. Check an ongoing issue, timed mute, mute until recovery, and a confirmed recovery. Verify that an older notification cannot switch the selected context. Sleep and wake the Mac and confirm that the panel waits for fresh data.
4. Disable history and confirm deletion, reopen the application, and verify that old samples and resolved alerts stay cleared. Restore the test account's notification settings.

## AI diagnosis

Run `LEODECK_TEST_AI_ONLY=1 ./scripts/test-desktop-ui.command` for just the bilingual AI checks. The 690 × 520 fixture verifies the three tabs, draft preservation, masked request preview, alternate API profiles and a cluster-specific selection. The fixture has no real API key and makes no model requests.

For a manual check, filter container logs before attaching them. Inspect the request and confirm that hidden lines stay out. Change the privacy policy and confirm that the original excerpt must be reattached or deselected. Open a fresh snapshot, wait 30 seconds, and confirm that sending requires a choice between refreshing and using the historical snapshot.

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
