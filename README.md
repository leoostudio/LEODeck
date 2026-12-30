# LEO Deck

[简体中文](README.zh-CN.md) · [Download v0.2.30 DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.30/LEO-Deck-0.2.30-arm64.dmg) · [Quick start](#quick-start) · [Common tasks](#common-tasks) · [Release notes and SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.30) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)

LEO Deck is an open-source, native Kubernetes client for macOS. Spot issues in the menu bar, then compare container exits, logs and rollout changes in the workspace. The built-in troubleshooting steps work without AI.

**Apple Silicon · macOS 26+ · Public preview**. Cluster access requires a local `kubectl` and kubeconfig. The preview is ad hoc signed and has no Apple notarization.

<a href="docs/images/en/workbench.png"><picture><source media="(max-width: 600px)" srcset="docs/showcase/en/workbench-mobile.webp"><img src="docs/showcase/en/workbench.webp" alt="LEO Deck shows the previous logs for api-01 with a missing REDIS_URL message."></picture></a>

**Why does `api-01` keep restarting?** The container has restarted four times. It last exited with code 1, and its previous log reports a missing `REDIS_URL`. Choose **Investigate** to [compare Deployment revisions](docs/troubleshooting.md#a-pod-keeps-restarting-after-a-rollout) and check whether the rollout removed a required reference.

*Screenshots use simulated data. The workspace and menu bar show separate examples. Select any image to see the original screenshot.*

## Quick start

1. [Verify the DMG’s SHA-256](docs/setup.md#install) against the release page. Open the DMG, drag **LEO Deck.app** to **Applications**, then open the app from there. [First launch and kubectl setup](docs/setup.md#first-launch-and-tools)
2. Press `⌘,` and open [Settings → Cluster Connection](docs/setup.md#connect-to-a-kubernetes-cluster). Use **Add Files…** to select your kubeconfig, then choose **Save and Scan Again**. If prompted to trust a context, review the source files and any credential plugins that can run local commands.
3. Choose a **Context** and **Namespace** in the toolbar. Open **Pods** and select a row to check readiness and restarts. For a first look, you can enable **Read-only Context** in **Settings → Environment**.

## Check cluster health from the menu bar

The menu bar tracks Pods in the selected namespace and nodes across the cluster. In this example, all three nodes are ready, but only two of the four Pods in `qa` are ready.

<a href="docs/images/en/menu.png"><picture><source media="(max-width: 600px)" srcset="docs/showcase/en/menu-mobile.webp"><img src="docs/showcase/en/menu.webp" alt="The menu bar shows an active alert for api-01 and an image pull issue under observation for api-02-worker"></picture></a>

By default, LEO Deck samples on demand. To keep monitoring when the menu closes, open **Settings → Monitoring & Notifications**. System notifications require separate opt-in. [Alert rules and trends](docs/monitoring.md)

## Investigate a node in Overview

When several Pods fail at once, select a node in the rack or on a card in **Overview**. [Compare node conditions, Pods and warnings](docs/workspace.md#inspect-nodes-in-overview) to see whether the affected Pods share a host. Node usage covers the cluster. Pod counts on each node reflect the selected namespace.

The last hour of observations shows gaps where no samples were collected. To add host boot time and disk I/O, choose **Cluster resources → Connect host metrics** and select Kubernetes or Prometheus. This connection lasts for the current Overview session.

## Common tasks

| Task | Where to start |
| --- | --- |
| [View several namespaces together](docs/setup.md#namespace-groups) | In **Settings → Environment → Namespace → Groups**, create a group. Pick it in the toolbar, open a member, then choose **Back to Group** to see all members again. |
| [Tell apart Pods with the same name](docs/workspace.md#find-resources-across-namespaces) | Press `⌘K` in the resource list, type a name and select the result in the right namespace. |
| [Find resources by image, node or label](docs/workspace.md#extended-search) | In `⌘K`, expand the search scope and try `ns:qa image:nginx`. |
| [Edit a local YAML project](docs/workspace.md#project-workspace) (Beta) | Enable **Project Workspace** in **Settings → Beta Features**. Open **YAML Projects** in the sidebar and choose a folder containing your bases and overlays. Edit in Source or Form, save, then press `⌘B` to preview the result locally. Project windows never deploy resources. |
| [Resolve a Kustomize path outside the project](docs/workspace.md#project-workspace) | If you opened only an overlay, choose **Review Root…** and check the suggested parent folder before scanning it. Your tabs and drafts stay open. Approve the wider scope on the next build. |
| [Create or update resources](docs/workspace.md#create-or-apply-resources) | Press `⇧⌘N` in a writable workspace. Start from a template or import YAML. Review the server dry run before confirming **Create Only** or **Apply**. |
| [Set confirmation rules](docs/workspace.md#operation-protection) | In **Settings → Environment**, choose a context and open **Operation protection** to review deletion, batch and scaling safeguards. |
| [Inspect a Pod’s dependencies](docs/workspace.md#inspect-the-dependency-tree) | Right-click the Pod and choose **Open Dependency Tree**. Select a related resource in XRay. |
| [Compare logs across replicas](docs/workspace.md#compare-replica-logs) | Double-click a Deployment name to merge logs. Click a Pod name at the start of a line to inspect that replica. |
| [Investigate crashes, memory limits or image pulls](docs/troubleshooting.md) | Choose **Investigate** in the inspector to check exit status, logs or events for that failure. |
| [Preview YAML changes](docs/workspace.md#preview-yaml-and-resolve-conflicts) | Press `⌘Return` in a supported resource editor. Review the server dry run and diff before saving. |
| [Connect to EKS or troubleshoot authentication](docs/setup.md#aws-authentication) | Check which AWS profile and SSO session your kubeconfig uses. |

Explore [terminal integration](docs/workspace.md#terminal-integration), [custom resources, Helm and RBAC](docs/workspace.md#more-workspace-features) and [update settings](docs/setup.md#app-updates).

## Optional AI assistance

AI Assistant is off by default. Enable it in **Settings → Beta Features** and open Quick Assistant to [see suggestions for the current page](docs/ai.md#suggestions-for-the-current-page). Browsing suggestions uses local data and starts no model session.

In **Overview**, use the clock beside the question field to [resume a conversation or review pending approvals](docs/ai.md#ai-conversations-across-the-workspace). Press Return in the field to preview your question before sending.

In a Pod, workload, Service or Ingress conversation, click the target beside Send to enter [Goal mode](docs/ai.md#ai-assisted-diagnosis). Choose **Diagnose only** or **Guided repair**. For example, ask why a Service has no ready endpoints. With your approval, the assistant compares EndpointSlices with matching Pods locally and leaves traffic routing unchanged.

For a failing Pod, **Check revisions and preview** can show a targeted change to its Deployment when the evidence supports it. Review the server dry run and diff, acknowledge the risk and enter the Deployment name to submit once. You can separately authorize read-only recovery checks, then test the application after five stable minutes.

Goal mode keeps logs and findings extracted from them on your Mac. Choose **Run local checks without calling a model** to skip model requests.

To share an excerpt with a connected CLI, model API or offline CLI, select it in the log view and review the destination and full request before sending. Automatic redaction may miss sensitive information.

[Evidence and privacy](docs/ai.md) · [Provider setup and troubleshooting](docs/ai-setup.md)

## Build and launch

Use full Xcode with the macOS 26 SDK or later. From the repository root, run the following commands.

```sh
xcodebuild -project LEODeck.xcodeproj -scheme LEODeck \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

[Tests, packaging and source map](docs/development.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Code of conduct](CODE_OF_CONDUCT.md)

Maintained by [LEOStudio](https://github.com/leoostudio) and licensed under [Apache-2.0](LICENSE).
