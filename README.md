# LEO Deck

[简体中文](README.zh-CN.md) · [GitHub Releases](https://github.com/leoostudio/LEODeck/releases) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)

LEO Deck is an open-source Kubernetes client for macOS 26 and later. The native desktop workspace and menu bar give you quick access to your clusters through your local `kubectl` and existing kubeconfig.

## Features

- **Browse resources.** Switch contexts and namespaces, and explore built-in and discovered API resources in a wide table or a three-column view. Pin frequently used resources and open related objects directly in the inspector. Press `⌘N` to open another workspace window.
- **Browse custom resources.** Open **Custom Resources** in the desktop sidebar to view CRD definitions and instances, or select **All APIs** to browse the full API catalog.
- **Find resources across namespaces.** Open **Find Resources** from the toolbar or press `⌘K`. Filter supported resource types by name and labels, reopen a recent search for the current context, and open a result in the inspector.
- **Troubleshoot Pods.** Choose **Investigate** or expand **View Troubleshooting Steps** in the inspector for a Pod that needs attention. Follow the built-in guide to check events, container details, or previous logs and confirm recovery. You can also stream logs, open a container terminal, and manage local port forwards for eligible Pods and Services.
- **Manage workloads and YAML.** Check rollouts, restart, scale, or roll back supported workloads. Inspect CronJob run history and estimated next runs, and trigger Jobs where permitted. Review or edit YAML and compare local snapshots for supported resources.
- **Inspect Helm, access, and metrics.** Browse Helm releases, revisions, manifests, and values in read-only mode. Inspect RBAC bindings and check permissions. View Pod and node metrics when the cluster exposes the metrics API.
- **Check health from the menu bar.** See Pod and node status, track issues in Alerts, and search or pin actions in Commands. Choose English, Simplified Chinese, or the system language under **Settings → General**.

**Settings → Beta Features** lets you enable Cluster, RBAC, Tools, and AI Assistant independently. Beta features are off by default. The built-in Pod troubleshooting steps are available with AI Assistant off.

In **Settings → AI Assistant → Connected CLI**, choose a detected Codex CLI or Claude Code installation and select **Test & Set Global Default**. The test sends synthetic data using the CLI's existing sign-in. Codex can reuse file or macOS Keychain credentials. Renew an expired terminal session with `codex login`. **Model API** offers presets for DeepSeek, OpenAI, Google Gemini, OpenRouter, Z.ai, Zhipu BigModel, and SiliconFlow. **Offline CLI** runs a local model in a network-disabled sandbox.

On first use, LEO Deck prefers a signed Codex installation. Check the selected path if several versions are installed. Only clicking the test button sends a sample. The footer shows progress, elapsed time and the result. Codex must support `exec --output-schema`. LEO Deck validates diagnoses and citations locally before activation. Cancelling or failing a test keeps the previous provider. **Retry Diagnosis** sends a new sample. **Retry Save** only persists the verified configuration. A change before saving requires a fresh test. During diagnosis an updated Codex at the selected entry must pass fresh signature, capability and login checks before sending.

Open **Codex settings and troubleshooting** to run local checks without model requests, view suggested fixes and copy a sanitized report. **Test network** sends an anonymous HEAD request to `https://chatgpt.com/robots.txt` or the selected custom base. Model access and citations still need a diagnosis test.

Choose **Follow Codex configuration**, official OpenAI, custom Codex or Model API under **Model service**. New setups try Follow first. Saved connections retain their selection. Review the target, model and credential source before testing. Choosing a draft sends no request.

- Follow reads simple settings for the active provider in `config.toml` under the selected `CODEX_HOME`. It can reuse a provider-specific `experimental_bearer_token`, a matching exported `PROVIDER_API_KEY` visible to the app, or a unique saved key for the same address. Requests recheck the service and credential source and refresh the model, reasoning effort and provider-specific key.
- Confirm that a shared variable or an API-key-only `auth.json` belongs to the displayed endpoint before authorizing it. These bindings require new approval after key rotation. Files containing ChatGPT tokens cannot be authorized. If only iTerm2 can see the variable, use terminal authorization below without copying the key.
- HTTP works with a CDX-323 warning. Cleartext can expose the key and content. Prefer HTTPS. HTTP requests reject redirects and HTTPS is never automatically downgraded by the app.
- For CDX-319 check exported variables. For 320 verify key ownership. For 321 choose Follow again and review the new target. For 322 use a dedicated service key. For 324 check rotation and reauthorize. For 325 check duplicate settings, multiple saved keys or conflicting terminal addresses. For a custom provider, set `base_url` in its own section and remove the top-level `openai_base_url`.

- Custom Codex requires a streaming Responses provider, an HTTP or HTTPS base such as `https://gateway.example.com/v1`, a model and a separate key. For HTTPS only the signed CLI model process receives the key in its environment. HTTP uses a one-time loopback relay and gives the CLI a temporary authorization code. No official credentials, shell hooks, auth commands or arbitrary headers are imported. Choose **Set as global default** after testing to save the profile as your default.
- Model API supports Responses and Chat Completions. It uses non-streaming JSON by default. You can enable streaming for HTTPS services that support SSE. Confirm the full endpoint and protocol, then test and save separately. Requests never automatically switch protocol or provider.
- Enter a key, reuse a saved key for the same address, or authorize a two-minute terminal transfer of a specific exported `*_API_KEY` variable. Check the host and variable before typing `YES` in iTerm2. The command contains no secret. This separate encrypted channel fills the draft. Saving stores the key in Keychain.
- For CDX-312 through CDX-318 check service credentials, protocol, endpoint, model access, missing key, changed address or incompatible configuration respectively.

Full, local and anonymous network tests keep separate results. Running a local or network check preserves the full test error and recovery advice. Test again after editing the connection draft.

- **Standalone installs**. Discovery inspects native releases in `~/.codex/packages/standalone/releases/` and merges PATH aliases for the same executable. For a custom `CODEX_HOME`, import terminal settings or select `bin/codex` manually. After an update, rescan and select the current signed release if CDX-311 appears.
- **Local sign-in passed but model authentication failed (CDX-302)**. Try a real request in iTerm2 with the same executable and credentials directory. If both fail, run `codex login`. Otherwise compare the sign-in method, service and proxy. CDX-309 indicates a terminal key variable and CDX-310 signals a custom service. Settings import excludes keys. Authorize the selected custom service separately. For CDX-305 or CDX-308, renew the session in Terminal or sign in separately. Keep file permissions unchanged.
- **Works only in iTerm2**. Choose **Import from terminal** and run the two-minute, single-use command in your signed-in terminal. Review the executable, `CODEX_HOME`, proxy and certificate paths before applying the draft. The helper resolves PATH entries and known package layouts. It never runs aliases, functions or startup scripts or imports API keys.
- **Sign-in failed**. Check `codex login status` and the authentication folder. Choose file, Keychain, Codex auto storage or a separate device login if your account permits it. Device sign-in uses the official site and a dedicated Keychain identity. In-memory credentials cannot be shared across processes. Terminal credentials on disk are read-only. Renew them in Terminal if refresh fails. Keychain and auto modes retain the real home identity. The CLI can open an existing `installation_id` for read/write after verifying that it is a user-owned regular file containing a UUID with no other hard links. Only a separate sign-in can create this identifier in its dedicated folder.
- **Network or TLS failed**. Automatic detection uses static system proxies. PAC scripts, password-bearing proxy URLs and custom authentication commands are excluded. Configure a static address or trusted PEM bundle when needed. Select the bundle again if it changes. Verify the endpoint and protocol of each custom service.
- **Model responded but validation failed**. Review the CDX code and recommendations and check the model’s structured output capabilities. Retrying a diagnosis may use quota.

Claude Code requires a signed native build with `--json-schema`. When `auth status` is unavailable, the sample diagnosis checks sign-in. If your session expires, open Claude Code in Terminal and run `/login`.

Choose **Test only** to check a connection and its evidence references without switching providers, even with AI Assistant off. After a successful test, choose **Set as global default** or, with a cluster selected, **Apply to this cluster**. Both reuse the test result. In **Model API**, choose a preset or **Custom** to start a draft. Use **Saved APIs** to load a saved profile. Online tests can consume quota. Changing the API address clears any newly entered key. Only the exact saved address can reuse its key. The default OpenAI and Gemini presets request a JSON schema. DeepSeek, Z.ai, BigModel and SiliconFlow request a JSON object. When Chat Completions is selected, OpenRouter, custom addresses and changed models use basic requests.

Enter one offline argument per line, without shell quotes. Use `{model}` or `--model={model}` for the selected GGUF file. The executable must accept the request on standard input and write one diagnosis JSON object to standard output. Send diagnostic logs to standard error.

### View logs across replicas

Hover over a workload or revision name in Pods, or a Deployment or ReplicaSet name in Deployments. Click the log icon that appears to open a group tab in the bottom log pane. You can also double-click the name or right-click and choose **View Group Logs**. Single-click a Pod group name to expand or collapse it, or use the arrow for an immediate response. Double-click an individual Pod to open its own log tab.

- Groups include replicas hidden by list filters. A Deployment includes both old and new replicas during a rollout. A revision covers only its ReplicaSet. Choose **All Group Logs…** to review and combine matching Deployments in the same namespace.
- Snapshots merge the last 200 lines from each Pod's default container by timestamp. In log settings, change the time range, include all regular containers, or switch to live follow.
- All windows share up to 5 concurrent snapshot reads and 10 live streams for group logs. Each container uses one slot. Extra snapshot reads queue automatically. Individual Pod tabs run independently. Collapsing the pane keeps live streams open. Stop receiving logs or close the tab to free slots.
- Click the waveform and usage count (for example, **6/10**) in the bottom log tab bar to see which groups are using live streams across all windows. Reserved streams count even before they emit a line. Identify a session by window number, context, namespace and resource name. Hover for full names and combined group members.
- The timer shows hours, minutes and seconds since the session first reserved a live stream. It keeps running across window changes, collapsed panes, scaling, waits for replicas and partial retries. Reconnecting the whole group starts a new timer.
- Click a session name or the adjacent arrow to return to its existing log tab. This restores a minimized window or collapsed pane and keeps the search, source filters and live connection. If the destination shows a dialog or Quick Start, return to the workbench in that window first.
- Click **Stop** on a row to release all live streams for that session. Its tab and existing output remain available. Reconnect from the original tab to resume.
- Live groups check for replica changes about every 15 seconds. When capacity is limited, the log footer and **Manage Live Streams** show how many streams the request needs and how many to free. With 9/10 in use, a group of 3 needs 2 more slots. A partial retry counts only failed sources.
- Stop other groups you no longer need. The shortfall updates automatically. Once enough slots are free, dismiss the list and click **Retry Live Follow** or **Retry Failed**. If one group alone needs more than 10 streams, use a snapshot or select fewer containers.
- Click the Pod name at the start of a line to open or reuse its tab for previous-instance logs or AI diagnosis. You can also use **All Pods** to filter the display by Pod or revision and click the arrow beside a selected Pod to open its tab. Failed sources can be retried independently.
- Older records are discarded when the buffer fills. Copies and exports include only retained logs.

### AI conversations across the workspace

Enable AI Assistant and choose **AI Workbench** below Overview in the sidebar. For quick access, click the **AI Assistant** icon in the upper-right corner or press **⇧⌘I** (**⇧⌘J** if resource search uses that shortcut). Both views share conversations, drafts, evidence and running tasks in the current window. Choose **Quick Assistant** in the workbench to continue alongside the previous page, or use the back arrow to hide AI. The toolbar shows activity and the unread conversation count.

- **Overview → AI conversations** shows up to three visible conversations in this window, with active and unread items first. Select one to resume. Quick questions and suggestions open as drafts. Review the evidence and complete request before sending.
- **View all** or **View → AI Conversation Center** lists conversations by workspace. Selecting one restores its original window, including minimized windows. Hidden conversations and local archives stay out of this list.
- Use the scope menu in the assistant header. **General chat** works without a resource or cluster connection and attaches no cluster data. **Cluster chat** summarizes nodes, available node metrics, Pod and Job states in the selected namespace, and warning counts over the last 30 minutes. Without a single namespace, only node data is included. Resource names, event messages and logs are not automatically attached. **Resource diagnosis** opens a specific target. Each conversation retains its own draft and history.
- To continue after closing the window or restarting, set a retention period under **Settings → AI Assistant → Conversations & Privacy → Local conversation archive**. In the same environment and namespace, open **AI Assistant → Manage conversations → Archive**, choose **General chat** or **Cluster chat**, then select **Resume chat**. Restore chats started without a connection while disconnected.
- **Settings → AI Assistant → Automatic check → Enable automatic checks** is off by default. When enabled it checks non-minimized workspaces every five minutes. Windows sharing the same environment and namespace share the interval. New or changed issues produce local suggestions in the conversation list without changing focus. At seven conversations, checks reserve the final slot for a manual conversation.
- Optionally enable **Allow the offline CLI to analyze issues automatically**. Only workspaces using that approved local configuration run the model. Changing the executable, arguments or model requires fresh approval. Checks never invoke an online model or change cluster resources. Disabling checks cancels automatic work and revokes the offline approval.

### AI-assisted diagnosis

Enable AI Assistant, then right-click a Pod, workload, Service, Ingress, PVC, node, or namespace and choose **AI-assisted diagnosis**. You can also start from an issue on the Overview page or a log selection. Opening a diagnosis reads the target status and can include recent cached metrics. The assistant plans the required evidence locally. Clear definition questions can omit cluster data. Simple status checks can run locally.

- **Read-only investigation**. Enter a troubleshooting question in a Pod conversation and click the magnifying glass beside Send, or choose **Read-only investigation** from More actions. **Test investigation support** uses sample data for up to two calls to the selected provider. Online services may charge for them. After the test, choose what to allow for this investigation. Regular Send stays available independently.
- Each investigation uses at most three model calls and two additional checks. It can finish early, check warnings or request logs for a specific previous exit. Review every request by default, or allow automatic sending of the question, status and approved redacted warnings for this investigation. Reading logs and sending them require separate approval. Requests containing logs, history, revisions or related data always require review. Expand the investigation trace for steps and timings. Stopping cannot recall an already submitted request.
- **Review evidence** before allowing reads of warnings, related status or the previous container log for a specific exit. You can use existing data alone. After collection, review the recipient, redacted evidence and full request in the conversation. Additional evidence can be requested twice per task. Without new evidence, the loop stops. Diagnosis never changes cluster resources.
- **Intervene at any time** with ⌘Enter. Add details during collection, redirect the task, or queue a separate question. Once the request has been sent, new details are held for a later review. Withdraw them or stop and reassess. Stopping locally cannot recall a request and charges may still apply. The queue stays in session memory.
- **Inspect progress** by clicking the stage label beside the animated waveform. Elapsed time appears after two seconds. The answer keeps conclusions, citations and warnings visible. Expand **Next steps** to see suggestions and available read-only actions, or expand the evidence and checks for additional findings and recovery criteria.

- **Connection** shows the destination and whether the selected cluster follows the default. Use **Test Only** to check a draft with synthetic data. After success, apply it to the named cluster or make it the global default. A local Codex check does not validate model access. A full test can consume quota. HTTP custom services are allowed with a warning. Use HTTPS to protect credentials and diagnostics in transit.
- **Locate the diagnostic target** by clicking its name in the header. Selecting a different resource preserves the chat and draft until you explicitly switch. Recreated resources with the same name have a different UID.
- **Refresh and verification** are read-only. Refresh keeps your draft and lists detected changes without sending it. If the snapshot is at least 30 seconds old, submitting a live question triggers a fresh check within the permitted scope. Record a manual verdict below the answer after inspecting a container or event. Manual recovery confirmation applies only to the current evidence revision.
- **Selections and follow-ups** are available from the context menu of a single Pod log. Explain a selection, open the related Pod, or compare with the previous instance locally. The comparison checks the previous exit before and after reading redacted logs. Attach and follow-up actions require matching scope. Use the answer menu to copy the conclusion, copy the full answer or append a selected passage to your draft.
- **Keyboard controls** while the assistant is visible include ⌘K for conversation search, ⇧⌘E for evidence and ⇧⌘F to switch between the workbench and Quick Assistant. Existing menu and resource finder shortcuts take precedence. Escape returns to the conversation or closes a panel. Press ↑ in an empty composer to recall the latest eligible question. ⌘Enter keeps the usual send checks.
- **Layout** places Quick Assistant to the right of the resource view and console in wide windows. Drag the divider to save its width or double-click to restore automatic sizing. In narrow windows, the assistant covers the previous page until you dismiss it. Logs and terminals retain their selected tabs and expansion state. The workbench can show conversations on the left and context on the right when space permits.
- **Chat** opens with a resource summary and suggested questions. Choosing a suggestion fills the editor and asks before replacing a draft. Use **⌘↩** for a regular send. Select citations to inspect the evidence, expand possible causes and recovery checks, or export the latest report from its reply menu.
- **More → Overview** shows built-in guidance, suggested questions and snapshot changes. Refreshing keeps the attached log excerpt. Attach it again to include new lines. Sending rechecks resource identity. Review changed evidence before sending. A historical snapshot can explain a past event but cannot establish current recovery.
- Opening the assistant scans for native Codex CLI and Claude Code installations in the background. Click the service name or icon in the editor and choose **Connect…**. After confirmation, a test sends sample data and may use quota. Select **Remember this service** to make it available in other chats. After installing a new tool, select **Rescan installed CLIs**.
- Select a verified service in the menu to switch for this conversation only. Your draft and earlier replies stay visible. History from other services is excluded from requests. If the default changes, an open conversation asks for confirmation before sending evidence to a new online service. Select **Use the default provider** to switch back. To keep a selection for future chats, choose **Change default service** and select the cluster or global default.
- In larger panes, the service and tools sit below the draft. Compact panes start with one row, hide the service name as space runs out, then move the controls below the draft. Hover over the service icon for connection details. Open **Evidence & privacy** from the service menu or **More** to select a provider for this cluster, enable strict redaction, confirm online sends or allow only offline inference. AI settings can retain multiple API profiles and extra field names to mask. Check the full preview because automatic redaction may miss sensitive business data. When a request exceeds 24 KiB, the assistant summarizes or omits older turns before trimming older warnings and asking for confirmation. The request budget never further trims the chosen log excerpt.
- **Manage conversations** from the bottom of the conversation sidebar. Wide layouts show the sidebar by default for search, new conversations, switching and background activity. Narrow layouts collapse it automatically. Use the conversation button in the header or ⌘K to open the manager, where you can rename, pin, hide, restore or delete conversations. Each window keeps up to eight conversations, each with up to 100 turns. At that limit, a new reply replaces the oldest unpinned turn. If all 100 turns are pinned, it replaces the oldest turn. Switching preserves drafts. Two conversations can wait for replies at once. Changing workspace environments cancels pending requests locally and leaves the visible diagnosis read only. Deleting a conversation also removes its branches and their encrypted archives. Clear manually saved reports separately.
- Click the history icon in the editor to open **Context for this turn**. The icon shows how many previous turns are included, hides the count at zero, and shows a dash when history is off. Click the eye icon to preview the full request. Open it to review full turns, summaries and exclusions. A private turn disables both history options. It still sends the question and selected evidence to the current service. By default the assistant includes up to ten recent pairs from the same snapshot and up to 24 local summaries of earlier turns. Explicit references and pins take priority. After a refresh, prior assessments serve only as historical context. Use the turn menu to inspect the original input, reference a reply or branch from a question or answer. If “the second item” matches both a cause and a step, choose the intended one before sending. Compare with any of the last eight snapshots to see intermediate changes. Excluding a turn also excludes dependent turns across branches.
- You can omit history for one request or prevent later use of that reply. Check the context panel for omissions after changes to providers, privacy settings or evidence. Choosing a related resource starts a separate conversation. You can add status from up to two other open resources in the same environment. Review the complete request before sending. The result stays out of subsequent prompts.
- **Unfinished questions** stay separate from the next draft. Each session holds up to 100 unfinished questions. At the limit, finish or discard one before sending a new question. Your draft stays in the editor and you can still retry. Editing an unfinished question opens another session if the editor is occupied. Review any changes before sending. Using the original snapshot once does not lock future questions to it.
- **Verification** opens supported read-only Pod views. Record the result after inspecting evidence. Confirming a refutation excludes the turn and its dependents from future context across branches. Review outstanding hypotheses and preview a handoff in Overview. The handoff uses predefined topics and omits free-form messages and log text.
- **Timeline** groups attempts by question and shows evidence revisions, phase durations, included and omitted history, failure categories and retries. Expand **Statistics and filters** to narrow the list. Locate a turn or review a redacted JSON report before exporting. Draft the next question while waiting. Stopping locally may leave a remote request running. Review the original request before retrying. Changes in destination, evidence or permissions require a fresh review. For compatible HTTPS APIs, enable SSE in settings to see when content arrives. Replies appear after validation of the complete response and citations.
- **Timeline → Execution trace** shows context preparation, evidence checks, model responses and validation in request order. When the app checks a resource or related resource through kubectl before sending, the tool row shows the read operation, purpose, elapsed time and result. These reads overlap their parent stages. The trace omits resource names and raw output. The chart skips idle gaps while event rows retain start times. Select a bar for details or a round to inspect retries. Filter by type or issue, search events and sort by duration. Streaming requests separate first-content latency from reception when observable. Replay uses retained timing data and never sends another request.
- **Encrypted history** is off by default. After you enable it, up to 100 eligible redacted questions and answer summaries per chat are saved locally for 1, 7 or 30 days using a key in the local Keychain. Drafts, private turns, raw evidence and attached logs are excluded. Resuming a cluster chat refreshes the overview. Archived summaries stay out of requests unless you choose **Quote in draft** and send the edited question. Resource diagnosis history remains read-only and requires a fresh resource identity check. Hidden conversations count toward the eight-session limit.
- **Conversation** separates model observations from possible causes. Follow the citations and verify the explanation against live state. Export the latest diagnosis or manually keep up to ten reports per resource in local preferences under **Evidence**. Saved reports stay out of model requests. Clear them in AI settings.

### Investigate crashes, memory termination and image pull failures

Select an affected Pod and choose **Investigate** in the inspector. AI is optional. Each workspace keeps one investigation while the inspector is collapsed. Switching context or namespace clears progress.

Choose the affected container when several are failing.

- **CrashLoopBackOff.** Check exit details, probes and startup errors. Both the log viewer and investigation try to verify the previous instance. Treat unverified excerpts as historical context. If the Pod restarts again, explicitly choose historical analysis or collect fresh logs. AI suggestions can open supported read-only checks. Refresh stale evidence first.
- **OOMKilled.** Compare memory requests and limits, recent usage and changes across revisions. Neither exit code 137 nor post-restart usage establishes a memory leak.
- **ImagePullBackOff, ErrImagePull and InvalidImageName.** Check pull events and image versions for registry access, path, platform, certificate and network issues. For **CreateContainerConfigError**, check configuration sources and keys. These paths skip application logs.

The CrashLoopBackOff inspector separates **confirmed facts**, **possible causes** and **missing evidence**. Source labels S, L, E and R identify status, previous logs, warnings and revisions. For example, an explicit missing `REDIS_URL` startup error paired with a removed required reference on the same container suggests a cause. Check the object, key and application requirements. The investigation does not fetch Secret values or automatically attach local conclusions to model requests. **I verified this cause** records your assessment for this round only. You can undo it, and updating evidence or switching containers clears it.

Expand **Incident timeline** to see the latest 64 entries, newest first. Cluster timestamps come from ReplicaSet creation, container exits and related warnings. Evidence collection, write receipts, verification and timer resets use the local clock. Operator actions have a separate label. A reused ReplicaSet can predate a rollout. The Markdown review orders entries chronologically within each round and records only aggregate AI check counts in the timeline.

**Evidence check** compares each AI summary, observation and hypothesis with the citations in that request. Click a citation to inspect the source. Local rules recognize specific claims about exits, restart counts, missing variables, nearby warnings and revision readiness. Complex claims and missing citations show **Insufficient evidence**. If S1 reports exit code 1 and the assistant says 137, the result shows **Conflict**. Citation IDs are local to each request. Refresh and analyze again after 30 seconds, a target change or repair submission. **Supported** still requires operator judgment. AI cannot confirm a cause or authorize a write.

1. Check the failing container, exit code, timestamp and events. Optionally read the last 100 lines from the previous instance. The Pod UID and exit record are checked before and after collection. To use AI, opt in to attaching logs, check redaction, model and request in **Evidence**, then send manually. Revision evidence contains only revision and readiness information. Template differences stay local.
2. For a verified Deployment, compare the current and preceding available revisions. If startup logs indicate a missing variable, check the reference and dependency. Previous revision readiness cannot prove historical stability. A restore draft requires a missing variable in the verified log, a matching removed required Secret or ConfigMap key reference and no envFrom imports in either revision. Review the YAML diff and server preflight before confirming. Rolling back the Pod template affects the entire Deployment and requires separate confirmation. For GitOps, fix the source of truth. Read-only users can select **Fixed elsewhere, verify recovery**.
3. Start verification to sample about every 15 seconds for up to 15 minutes. A completed rollout and all replicas ready without new restarts for five consecutive minutes indicate stability. Replica, rollout or restart counter changes and sampling gaps reset the timer. Without a verified Deployment only the original Pod UID is tracked. Another supported failure type pauses observation. Select a failed replica to continue with a new round. The summary is retained. Logs and pending writes stay behind.
4. Optionally check ready endpoints of matching Services. Exercise the business flow yourself, record success, failure or unknown, and export a Markdown review as needed. Leave the cause unconfirmed unless you have verified it yourself. No business requests are sent. Ending the case leaves submitted changes in effect.

### Menu bar monitoring and notifications

Health shows Pods in the selected context and namespace on the left and cluster-wide nodes on the right. Pod readiness excludes successfully completed and terminating Pods. Related Pods come from the selected namespace. Click either column for trends and issues. If your account cannot list nodes, you can still see authorized Pod data.

The dashboard shows up to four issue groups, with active alerts ahead of watched and muted groups. Expand a row for suggested checks, details or a 30-minute mute. You can select a Pod within a group. If that Pod is replaced, select a new target before continuing. Open Alerts to see all groups and recoveries.

- Triangles mark when monitoring first detected each issue. The failure may have begun earlier. Hover over a marker in the detailed chart to see its time and cause. Click the marker or its caption to inspect an issue or browse overlapping groups. The chart uses current issues and locally retained recoveries. Monitoring gaps remain blank.
- Check Pod events first for image pull and scheduling failures. For confirmed container restarts, open the affected container’s previous logs. For OOMKilled, check memory limits and exit details. Events and logs load through the workbench on demand.

Each column shows its last successful sample time. Open a trend for the sample count, estimated coverage and gaps in the selected period. Coverage adds the time between consecutive minute samples. Gaps require observations on both sides. A short observation period can show zero gaps.

**By node** appears when a Pod with an issue in the selected namespace runs on an unhealthy node. Select a node or a specific replica to inspect it. Node details can show just the Pods with issues or all related Pods. Use events and logs to check whether the issues share a cause.

The issue timeline shows first detection, the first confirmed alert threshold crossing, up to eight recent mute changes and confirmed recovery. Notification delivery is separate. Older records show only the timestamps they contain. With history enabled, open details follow the same incident into recovery.

By default, data collection runs while Health or Alerts is open. To keep monitoring with the panel closed, open **Settings → Monitoring & Notifications**. Standard mode reuses a matching desktop Watch when available and can fall back to polling. Energy saving mode checks every two minutes. Monitoring pauses during Mac sleep and stops when you quit the app.

- Issues appear immediately on the dashboard. Alerts count after the configured duration and group by controller identity and reason. Frequent restarts count increases across containers of the same Pod over ten minutes. Disconnections, access failures and missing resources do not establish recovery.
- System notifications are off by default and require background monitoring and macOS permission. Details are hidden by default. Mute a group for a fixed interval or until the current issue ends.
- Local history defaults to 24 hours. You can shorten it to one hour or turn it off. Each series stores at most one aggregate per minute. The hourly restart count only includes observed increases and skips collection gaps. Resolved alerts include the resource name, UID, reason and timestamps. Clearing history in Trends preserves mute preferences.

## Install

LEO Deck 0.2.25 is a public preview for Apple Silicon (M-series Macs) running macOS 26 or later. Open the DMG, drag **LEO Deck.app** to **Applications**, then open it from **Applications** after it finishes copying. [Download the DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.25/LEO-Deck-0.2.25-arm64.dmg) · [Release notes and SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.25) · [Build from source](#build-and-launch)

**Blocked on first launch?** The preview is ad hoc signed and has no Apple notarization. Confirm that you downloaded the DMG from the official GitHub release and verify its SHA-256. After trying to open LEO Deck from **Applications**, check **System Settings → Privacy & Security** for **Open Anyway** and confirm there if the option appears. [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445)

**Can't read a cluster configuration?** Use **Add Files…** in the app’s settings to select the kubeconfig again. If macOS blocks access to the Desktop, Documents, or Downloads folder containing the file, check LEO Deck’s access under **System Settings → Privacy & Security → Files and Folders**, then retry. [Apple’s guide to file access](https://support.apple.com/en-us/guide/mac-help/mchld5a35146/mac)

Install `kubectl` separately for Kubernetes features and choose a version supported by your cluster. [Install kubectl on macOS](https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/) · [Version skew policy](https://kubernetes.io/releases/version-skew-policy/#kubectl)

| Optional tool | What it enables |
| --- | --- |
| [Helm](https://helm.sh/docs/intro/install/) | Browse releases, revisions, manifests, and values. |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | Discover AWS profiles and sign in with AWS SSO. Required when an EKS kubeconfig invokes `aws` for authentication. |
| [Docker CLI](https://docs.docker.com/desktop/setup/install/mac-install/) | List local containers when a Docker engine is running. |
| [k9s](https://k9scli.io/topics/install/) | Open the selected context and namespace in a terminal. |

LEO Deck searches its process `PATH` and common locations such as `/opt/homebrew/bin` and `/usr/local/bin`. Use **Settings → Cluster Connection** to set the `kubectl` path and manage kubeconfig files.

## Connect to a Kubernetes cluster

1. Press `⌘,` and open **Cluster Connection**. Use **Add Files…** to select kubeconfig files, or add or paste paths into the list. Drag the rows into load order and choose **Save and Scan Again**. With the list empty, the app uses its inherited `KUBECONFIG` or defaults to `~/.kube/config`. If a context requires trust review, check the listed configuration sources and credential plugins in **Cluster Connection** before approving the connection. Credential plugins can run local commands. If the configuration sets `tls-server-name`, verify the displayed name before approving it. Changing that name requires a new review.
2. In the workspace toolbar, choose a **Context** and **Namespace**, then select a resource such as **Pods**.
3. In **Settings → Environment**, select a Context card to edit its display name, color, icon, namespace aliases, or default namespace for new workspaces. Save the environment to apply the changes. Enable **Read-only Context** to restrict actions in LEO Deck and stop its active port forwards for that target. The cluster enforces Kubernetes permissions according to the credentials in use. The toolbar’s **Context** and **Namespace** menus can open the same settings.

When you leave **Cluster Connection** or close Settings with pending changes, you can save and scan again, discard the changes, or keep editing.

### Work with filtered resources

- Use the sidebar button in the upper-left corner of the window to hide or show resource names. Narrow windows show only icons and restore your preference when widened.
- Press `⌘K` to search Pods, Deployments, or Services. The configured namespace group searches only the names in the current environment. Exact matches come first. When names repeat, check the resource type and namespace before pressing Return again.
- **All Statuses** resets the status buttons. **Clear All Filters** also clears the name, label selector, and **Issues only** filter. If a filter hides the selected resource, choose another row or press Return in the search field to inspect the first match.
- In a Deployment, choose **Details** under **Replica Status** to see ready, available, and updated counts. The counts appear automatically during a rollout or when replicas fall short of the target.
- Batch actions use visible, matching marks by default. Choose **Include Hidden Marks…** for a single action if necessary. A CronJob shown only to group matching Jobs is excluded. If a manual Job is awaiting verification, check the original Job before triggering another one.
- Drag the lower-right corner of the desktop YAML editor to resize it. Drag the divider to adjust the column widths when resolving conflicts or comparing YAML.
- In the YAML editor, use `⌘F` to find or replace text, `Tab` and `Shift Tab` to adjust indentation, and the toolbar arrows to jump between changes. For ordinary resources, press `⌘Return` to preview. If the server drops or rewrites a proposed value during the dry run, saving is blocked. Review the field differences, full YAML, or JSON Patch before confirming.
- On a version conflict, reload the resource. Independent edits merge into the latest version. For each conflict, choose **Keep Mine** or **Keep Cluster**, then **Apply Choices**. You can edit the result and inspect the initial draft before previewing again. A replacement object with the same name cannot receive the old draft.
- For full ConfigMap and Secret edits, choose **Reload and Merge** to resolve conflicts by key. Secret values stay hidden by default. Drafts are held in the current editing session. If a save is unverified, reload and check the actual values before resubmitting.
- If the merged draft would overwrite cluster changes, check the approval box in the preview. A new conflict requires fresh approval. Quick edits and deletions also require approval if reloading reveals that the key's value has changed.

### AWS authentication

Open **Settings → AWS Authentication** and enable the integration to set the AWS CLI path, refresh discovered profiles, and choose an optional integration default. LEO Deck detects contexts that use `aws eks get-token`. For a custom AWS credential wrapper, select the context and enable the integration manually.

For an AWS context, the Profile pinned in kubeconfig takes priority. Otherwise, choose a Profile for that context, inherit the integration default, or use your local credential chain. The SSO action copies a login command for the effective Profile and opens your preferred terminal. Paste the command to sign in. Existing installations keep their AWS authentication behavior and saved profiles. New installations start with the integration off.

### Troubleshooting

- **No contexts appear.** Run `kubectl config get-contexts` with the same kubeconfig. If `KUBECONFIG` is set only in your terminal, enter the file paths explicitly in the app.
- **Resources fail to load.** Check the same context and namespace outside the app with `kubectl --context '<context>' --namespace '<namespace>' get pods`, replacing the placeholders. For a kubeconfig backed by AWS SSO, check that the relevant profile has an active session.

## Terminal integration

Press `⌘⇧T` or choose **View → Open Local Terminal** to open a local zsh session in the workspace. It follows the workspace context and a specific namespace. The terminal pauses its workspace Kubernetes connection while the context is read-only or the workspace is browsing all namespaces.

Review multiline terminal pastes before sending them. You can strip trailing newlines. The terminal rejects pastes over 64 KiB in full. While a terminal has focus, Control shortcuts go to the terminal.

Run Kubernetes commands generated by LEO Deck while the app is open. Each generated command uses the configuration snapshot for its context.

To load the selected Kubernetes environment in new zsh sessions, copy the setup command from **Settings → Terminal** and run it once. While LEO Deck is running, new sessions use a copy of the reviewed kubeconfig and apply the credential settings for a selected AWS context. The setup command adds a source line to `.zshrc` for the app-managed `environment.zsh`. Remove that line to disable the integration.

Local preferences, terminal integration files, and saved resource snapshots live under `~/Library/Application Support/Superloo Workbench/`.

## App updates

Use **LEO Deck → Check for Updates…** to check manually. While the app is running, it checks GitHub daily by default. Change that setting or opt in to prereleases under **Settings → General → Update**. The app opens the release page for you to download and install the update.

Select **Connect GitHub** in the same settings to use your GitHub account’s API quota for update checks. Follow the device authorization prompt in your browser. LEO Deck stores the token in macOS Keychain. Disconnecting removes the local token and restores anonymous checks. To revoke the app’s authorization on GitHub, use [Authorized OAuth Apps](https://github.com/settings/applications).

## Build and launch

Use full Xcode with the macOS 26 SDK or later. LEO Deck uses SwiftUI and AppKit and has no third-party Swift package dependencies.

Open `LEODeck.xcodeproj` in Xcode and run the shared `LEODeck` scheme, or run these commands from the repository root.

```sh
xcodebuild -project LEODeck.xcodeproj -scheme LEODeck \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

The Xcode project uses LEO Deck’s public GitHub OAuth Client ID by default. For a custom OAuth App with **Device Flow** enabled, pass `LEODECK_GITHUB_OAUTH_CLIENT_ID=<client-id>` to `xcodebuild` or set the same environment variable when running `scripts/package-arm64.command`. Set it to an empty value to build with anonymous checks only. [GitHub OAuth App setup](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)

## Test and package

### Smoke tests

```sh
./scripts/test-maintenance.command
```

The tests require Xcode and Python 3 on `PATH`. Local fixtures simulate `kubectl` and Helm to cover resource operations, troubleshooting, and other app behavior without a cluster or credentials. [GitHub Actions](.github/workflows/ci.yml) runs the Debug build and smoke tests on pushes and pull requests targeting `main`.

Run `LEODECK_INSPECT_CODEX="$(command -v codex)" ./scripts/test-maintenance.command` to verify the installed CLI signature, an empty Keychain namespace and file fallback. It uses a temporary directory and synthetic credentials without sending model requests.

To test a signed, authenticated Codex installation separately, run `LEODECK_TEST_REAL_CODEX="$(command -v codex)" ./scripts/test-maintenance.command`. This opt-in mode uses model quota for one setup check and three synthetic Pod diagnoses. Settings stay in a temporary directory and no live cluster data is sent. Regular regression tests use fixtures.

Run `LEODECK_TEST_CODEX_HTTPS=1 ./scripts/test-maintenance.command` to also check DNS and HTTPS from the Codex model-request sandbox. The fixture sends an anonymous HEAD request to `https://chatgpt.com/robots.txt` and requires working internet access and macOS `sandbox-exec`. The regular smoke tests check DNS socket permission scope locally.

To also verify against a disposable, ready kind cluster without the AWS CLI, run `LEODECK_TEST_KIND_KUBECONFIG=/path/to/cluster.kubeconfig ./scripts/test-maintenance.command`. The test checks context discovery, resource lists, logs, port forwarding, and the embedded terminal.

### Native desktop tests

Run `./scripts/test-desktop-ui.command` from a logged-in macOS desktop. It builds an isolated test app and drives the narrow-window workbench and edit dialogs in English and Simplified Chinese using offline fixtures. [Desktop test coverage and manual checks](Tests/Manual/DesktopGUI.md)

### Kubernetes end-to-end tests

On macOS 26 or later, use Xcode, Python 3, a running local Docker engine, and `kubectl` compatible with Kubernetes 1.34. Run the command from the repository root.

```bash
./scripts/test-kind-e2e.command
```

Run `./scripts/test-kind-e2e.command --crashloop` to isolate the CrashLoopBackOff scenario. The test removes a synthetic configuration reference, observes the actual crash and restores the reference through the workspace preflight, patch and read-back flow. It verifies denial before granting patch access to one named Deployment. After a real five-minute stability window the test checks a temporary HTTP service through the API server proxy, verifies the responding replica and checks the review. The temporary cluster and its credentials are cleaned up on exit. A local model fixture receives the reviewed request and tests an incorrect exit code, insufficient evidence, expiry after submission and timeline privacy without contacting an external model.

The script downloads and verifies a pinned kind binary, creates a Kubernetes 1.34 cluster, and uses a restricted service account in two test namespaces. It checks permission revocation and restoration, Secret creation and edits through the selected connection, Pod log reconnection and previous-instance logs, and CronJob suspend, manual trigger, and resume. The cluster and its dedicated kubeconfigs are removed when the script exits.

To run the same checks on GitHub, open [Kubernetes end-to-end tests](https://github.com/leoostudio/LEODeck/actions/workflows/kind-e2e.yml) and select **Run workflow**. The run summary lists the passing scenarios and confirms that the cluster nodes and temporary kubeconfigs were removed.

### Apple Silicon DMG

Before packaging for the first time, use Python 3.9 or later to install `dmgbuild` in a local virtual environment.

```sh
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install dmgbuild==1.6.5
./scripts/package-arm64.command
```

The script builds the `arm64` Release app, verifies its architecture and ad hoc signature, and writes the DMG and a `-preview.png` installer window preview to `.build/Distribution`. Set `LEODECK_DMG_OUTPUT_DIR` to use another output directory. An installer for public distribution should go through Developer ID signing and Apple notarization.

## Project layout

See the [developer guide](CONTRIBUTING.md#source-map) for the source folders and the code paths for resource reads, watches, and writes.

| Path | Contents |
| --- | --- |
| [`Sources/App`](Sources/App) | App lifecycle, menus, and update checks |
| [`Sources/Desktop`](Sources/Desktop) · [`Sources/MenuBar`](Sources/MenuBar) | Desktop workspace, settings, and menu bar UI |
| [`Sources/Kubernetes`](Sources/Kubernetes) · [`Sources/Shared`](Sources/Shared) | Kubernetes operations, command execution, and shared models |
| [`Sources/Resources`](Sources/Resources) | App assets and English translations |
| [`Tests`](Tests) · [`scripts`](scripts) | Smoke tests, fixtures, and packaging scripts |

## Community

LEO Deck is maintained by LEOStudio and licensed under Apache-2.0. [LEOStudio](https://github.com/leoostudio) · [License](LICENSE) · [Contributing](CONTRIBUTING.md) · [Code of Conduct](CODE_OF_CONDUCT.md) · [Security Policy](SECURITY.md)
