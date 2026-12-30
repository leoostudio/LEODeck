# Find resources, read logs and edit YAML

[LEO Deck](../README.md) · [简体中文](workspace.zh-CN.md)

[Overview](#inspect-nodes-in-overview) · [Namespace groups](setup.md#namespace-groups) · [Find resources](#find-resources-across-namespaces) · [Dependencies](#inspect-the-dependency-tree) · [Replica logs](#compare-replica-logs) · [YAML](#preview-yaml-and-resolve-conflicts) · [Terminal](#terminal-integration) · [Extended search](#extended-search) · [Create or apply](#create-or-apply-resources) · [Operation protection](#operation-protection)

## Inspect nodes in Overview

Nodes and resource usage cover the entire context. With a single namespace selected, Pods on each card shows the ready and total counts for that namespace on the node. Unscheduled Pods count toward the namespace total. Workloads includes batch jobs and Pod usage, Warnings lists visible warning events from the last 30 minutes, and Local activity shows command statistics.

The rack in the cluster resources panel shows up to six nodes per page in name order. The numbers identify slots in the drawing only. Two ports next to the grille identify control plane nodes. Workers have a full grille. Hover for the full node name, role and status. Returning from a comparison preserves the rack page. Cards fit one to three columns depending on the available width. The node role and IP appear below the name. Hover over the OS image or host boot time below the usage charts for the full value. Click a server in the rack, a node card or an issue linked to a node to compare nodes. Review condition changes, related Pods and warnings, then open an individual resource for details. Sharing a node does not establish a cause. Above 12 nodes the list opens by default. You can switch to cards or sort by zone.

The strip shows node observations over the last hour. Click it to see minute counts for each state. Overview records usage samples on refresh for the current view session and supplements readiness with available menu bar history from the same connection. Gaps remain empty. CPU and memory percentages use only nodes with valid samples and their corresponding allocatable resources.

Choose **Cluster resources → Connect host metrics** for this overview session. Kubernetes is preselected. Collection starts when you click **Connect**. Host boot time and node object creation time are separate. I/O sums disk read and write rates in MiB/s. Dashes indicate missing data.

- **Kubernetes** reads each kubelet’s full `stats/summary` and `metrics/cadvisor` through the API server proxy. The summary provides boot time. If root cgroup disk byte counters are available, a second sample follows after about 10 seconds to calculate throughput. Subsequent automatic samples are at least 15 seconds apart. Boot time can still appear without disk counters. Use only existing [nodes/proxy access](https://kubernetes.io/docs/concepts/security/rbac-good-practices/), which also permits privileged operations.
- **Prometheus** is an optional manual alternative. Enter the namespace, service name and port of an in-cluster HTTP Service. This mode requires service proxy read access and node_exporter metrics. Use a service monitoring only this cluster. The node label or host part of instance must match the node name or internal IP. This source reports five-minute average disk rates.

## Find resources across namespaces

Press `⌘K` from the resource list or open **Find Resources** in the toolbar. By default, you can search Pods, Deployments and Services. Filter by name and labels or reopen a recent search for the current context.

Choose Pods and enter `api-02`. In this example, three results match and two have the same name.

<a href="images/en/finder.png"><picture><source media="(max-width: 600px)" srcset="showcase/en/finder-mobile.webp"><img src="showcase/en/finder.webp" alt="Find Resources shows an api-02 Pod in both ops and qa"></picture></a>

Exact matches appear first. Check the resource type and namespace before opening the inspector. The highlighted Pod is in `ops`. To inspect the Pod in `qa`, press ↓ once, then Return.

The configured namespace group searches only the namespaces listed in the current environment. Use [extended search](#extended-search) to search more types and fields.

## Extended search

Press `⌘K` and expand the scope to all enabled built-in types or load additional API types on demand. Search covers the current context and excludes Secret values.

| Find | Filters to combine with a name fragment |
| --- | --- |
| StatefulSets with a given label in `qa` | `kind:statefulset ns:qa label:app=web` |
| Container image or assigned node | `image:nginx` or `node:worker-01` |
| IP address or hostname | `ip:10.1.1.5` or `host:api.example.com` |
| Service account or configuration reference | `account:runner` or `config:web-settings` |
| Storage class or API group | `storage:fast` or `group:example.com` |

## Inspect the dependency tree

Right-click `api-02` in `qa` and choose **Open Dependency Tree**.

<a href="images/en/xray.png"><picture><source media="(max-width: 600px)" srcset="showcase/en/xray-mobile.webp"><img src="showcase/en/xray.webp" alt="XRay links api-02 to its default ServiceAccount"></picture></a>

Expand the Pod to find the `default` ServiceAccount it references. Click the name to inspect that account.

## Compare replica logs

Hover over a workload or revision name in Pods, or a Deployment or ReplicaSet name in Deployments. Click the log icon that appears to open a group tab in the bottom log pane. You can also double-click the name or right-click and choose **View Group Logs**. Single-click a Pod group name to expand or collapse it, or use the arrow for an immediate response. Double-click an individual Pod to open its own log tab.

<a href="images/en/group-logs.png"><picture><source media="(max-width: 600px)" srcset="showcase/en/group-logs-mobile.webp"><img src="showcase/en/group-logs.webp" alt="Merged logs for the api Deployment show three Pod names and two revision numbers"></picture></a>

Here `api-01` and `api-02` run revision #2, while `api-03` runs revision #1. Filter by source or click the Pod name at the start of a line to open a separate tab for that replica.

## Log scope and live streams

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

## Work with filtered resources

- Use the sidebar button in the upper-left corner of the window to hide or show resource names. Narrow windows show only icons and restore your preference when widened.
- **All Statuses** resets the status buttons. **Clear All Filters** also clears the name, label selector, and **Issues only** filter. If a filter hides the selected resource, choose another row or press Return in the search field to inspect the first match.
- In a Deployment, choose **Details** under **Replica Status** to see ready, available, and updated counts. The counts appear automatically during a rollout or when replicas fall short of the target.
- Batch actions use visible, matching marks by default. Choose **Include Hidden Marks…** for a single action if necessary. A CronJob shown only to group matching Jobs is excluded. If a manual Job is awaiting verification, check the original Job before triggering another one.

## Preview YAML and resolve conflicts

- Drag the lower-right corner of the desktop YAML editor to resize it. Drag the divider to adjust the column widths when resolving conflicts or comparing YAML.
- In the YAML editor, use `⌘F` to find or replace text, `Tab` and `Shift Tab` to adjust indentation, and the toolbar arrows to jump between changes. For ordinary resources, press `⌘Return` to preview. If the server drops or rewrites a proposed value during the dry run, saving is blocked. Review the field differences, full YAML, or JSON Patch before confirming.
- On a version conflict, reload the resource. Independent edits merge into the latest version. For each conflict, choose **Keep Mine** or **Keep Cluster**, then **Apply Choices**. You can edit the result and inspect the initial draft before previewing again. A replacement object with the same name cannot receive the old draft.
- For full ConfigMap and Secret edits, choose **Reload and Merge** to resolve conflicts by key. Secret values stay hidden by default. Drafts are held in the current editing session. If a save is unverified, reload and check the actual values before resubmitting.
- If the merged draft would overwrite cluster changes, check the approval box in the preview. A new conflict requires fresh approval. Quick edits and deletions also require approval if reloading reveals that the key's value has changed.

## Terminal integration

Press `⌘⇧T` or choose **View → Open Local Terminal** to open a local zsh session in the workspace. It follows the workspace context and a specific namespace. The terminal pauses its workspace Kubernetes connection while the context is read-only or the workspace is browsing all namespaces.

Review multiline terminal pastes before sending them. You can strip trailing newlines. The terminal rejects pastes over 64 KiB in full. While a terminal has focus, Control shortcuts go to the terminal.

Run Kubernetes commands generated by LEO Deck while the app is open. Each generated command uses the configuration snapshot for its context.

To load the selected Kubernetes environment in new zsh sessions, copy the setup command from **Settings → Terminal** and run it once. While LEO Deck is running, new sessions use a copy of the reviewed kubeconfig and apply the credential settings for a selected AWS context. The setup command adds a source line to `.zshrc` for the app-managed `environment.zsh`. Remove that line to disable the integration.

Local preferences, terminal integration files, and saved resource snapshots live under `~/Library/Application Support/Superloo Workbench/`.

## More workspace features

- **Browse resources.** Switch contexts and namespaces, and explore built-in and discovered API resources in a wide table or a three-column view. Pin frequently used resources and open related objects directly in the inspector. Press `⌘N` to open another workspace window.
- **Browse custom resources.** Open **Custom Resources** in the desktop sidebar to view CRD definitions and instances, or select **All APIs** to browse the full API catalog.
- **[Troubleshoot Pods](troubleshooting.md).** Choose **Investigate** or expand **View Troubleshooting Steps** in the inspector for a Pod that needs attention. Follow the built-in guide to check events, container details, or previous logs and confirm recovery. You can also stream logs, open a container terminal, and manage local port forwards for eligible Pods and Services.
- **Manage workloads and YAML.** Check rollouts, restart, scale, or roll back supported workloads. Inspect CronJob run history and estimated next runs, and trigger Jobs where permitted. Review or edit YAML and compare local snapshots for supported resources.
- **Inspect Helm, access, and metrics.** Browse Helm releases, revisions, manifests, and values in read-only mode. Inspect RBAC bindings and check permissions. View Pod and node metrics when the cluster exposes the metrics API.
- **[Check health from the menu bar](monitoring.md).** See Pod and node status, track issues in Alerts, and search or pin actions in Commands. Choose English, Simplified Chinese, or the system language under **Settings → General**.

**Settings → Beta Features** lets you enable Cluster, RBAC, Tools, and AI Assistant independently. Beta features are off by default. The built-in Pod troubleshooting steps are available with AI Assistant off.

## Project Workspace

**Beta, off by default.** Enable **Project Workspace** under **Settings → Beta Features**. Choose **YAML Projects** in the workbench sidebar or search for Kustomize under **More**. You can also use **Open Project Folder…** or `⌘O` (custom workbench search shortcuts take precedence) and pick the folder containing both bases and overlays. Click the folder or project name in the toolbar to switch windows, reopen a recent project, or open a new folder. Recent projects are also available in Settings. Reopening a folder focuses its window. Turning the feature off prompts you to resolve unsaved changes.

1. Each window keeps separate tabs and previews. Drag the dividers to resize the file tree and preview. Each project remembers these widths when reopened. Use the link button to associate or unlink a context locally. Switching projects or render targets leaves the menu bar and cluster workspace contexts unchanged. Project windows do not deploy resources.
2. Press `⌘P` to find files by name or path. Use the arrow keys to select a result and Return to open it. In the file tree filter, Return previews the first match and `Esc` clears the filter. The file tree menu can create, rename and move items to Trash. Check references manually after renaming. Source and Form edit one draft. Forms support existing fields such as Deployment replicas and images, Service ports, ConfigMap text and Kustomize patch paths. Use Source for unsupported syntax. Compare versions if a file changes externally while you edit.
   - Click to preview a file. Double-click or edit to pin its tab. Use `⌘F` for the current file and `⇧⌘F` for the project. Switch between files, outline, search, issues and disk changes on the left. Search skips recognized Secret files. The local index covers up to 2048 files, 16 MiB total and 512 KiB per file. Larger files appear as unchecked.
   - Type for suggestions or press `⌥Esc`. Select with arrows, accept with Return and move between snippet placeholders with Tab. Click a gutter issue to inspect it or apply an available spelling fix. Local checks cover a subset of Kubernetes and Kustomize fields. Unknown types get syntax checks only. Checks run offline.
3. Choose a single file or a Kustomize directory in the toolbar. If there are several and no valid previous selection, choose a target explicitly. Review the project and executable before enabling local rendering. Network access, external plugins and Helm are disabled. Bring remote bases into the project before building. Editing works without enabling rendering.
   - Resolve relative paths from the directory containing the referring `kustomization.yaml`. For example, `resources: [../../../base]` in `apps/overlays/prod/kustomization.yaml` loads the files listed by `base/kustomization.yaml` at the project root. Use `components` for directories declaring `kind: Component`. Keep individual files and patches within the directory that references them or its subdirectories. If the path leaves the open project, open the common parent of the entry and its dependencies.
   - For a local dependency directory outside the current project, choose **Review Root…** in the banner or the file tree’s **…** menu. Confirm the proposed folder to check and scan it. The window keeps its tabs, drafts, render target and context. The next Kustomize build asks for permission again. If the proposed root is already open, you can switch to that window while keeping both projects’ drafts and settings separate.
4. Save with `⌘S`, save all with `⌥⌘S`, or render manually with `⌘B`. The Save button appears when the active file has changes. Click an error or warning count to open Issues. The render status appears below the project name. During rendering, Play becomes Stop. Click it to cancel. The last successful preview stays visible and export resumes after the next successful render. Previews use saved files. Switching targets keeps your current editor open. Inspect replica and image sources and jump to verified files. Complex transforms may leave the source unconfirmed.
5. Select a resource to inspect its fields or switch to **Rendered YAML** to view one or all documents. Use **Issues** to investigate failures. Export YAML from the top right of the Render Preview panel. Outdated or failed renders cannot be exported. Secret previews are masked and exporting their contents requires separate confirmation. Review other fields for sensitive data before sharing.

## Create or apply resources

1. Check the context in a writable workspace and press `⇧⌘N`. Start with a template, paste YAML or import a YAML or JSON file. To reuse an object, right-click it and choose **Duplicate as New Resource…**. Review the new name, selectors and dependencies.
2. The default **Create Only** mode rejects existing names. Choose **Apply** to update existing objects and create missing ones.
3. Press `⌘Return` for a server dry run. Check each resolved namespace, field diff and warning. If manifests depend on a new Namespace or CRD, submit that prerequisite first. Wait for the API to become available, then repeat the dry run for the remaining manifests.
4. Confirm and submit. Stopping a batch skips pending operations. Completed writes remain in effect. If an outcome is uncertain, verify the actual state in the cluster before retrying.

## Operation protection

In **Settings → Environment**, select a context and expand **Operation protection**. Choose when to require confirmation for deletions, batch actions, scaling to zero and cluster-wide changes. These settings apply inside LEO Deck. Check the target separately when running commands in external terminals.

Review related resources and warnings before deleting anything. Limited read access can leave gaps in the impact analysis. Direct Pod deletion can bypass a PodDisruptionBudget (PDB). Deleting a PVC can also remove the underlying storage and data.
