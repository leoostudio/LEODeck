# Install, connect and update

[LEO Deck](../README.md) · [简体中文](setup.zh-CN.md)

[Install](#install) · [First launch](#first-launch-and-tools) · [Connect](#connect-to-a-kubernetes-cluster) · [Namespace groups](#namespace-groups) · [AWS](#aws-authentication) · [Troubleshooting](#troubleshooting) · [Updates](#app-updates)

## Install

LEO Deck 0.2.29 is a public preview for Apple Silicon (M-series Macs) running macOS 26 or later.

[Download the DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.29/LEO-Deck-0.2.29-arm64.dmg) · [Release notes and SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.29) · [Build from source](../README.md#build-and-launch)

In Terminal, go to the folder containing the downloaded DMG and run the following command.

```sh
shasum -a 256 LEO-Deck-0.2.29-arm64.dmg
```

Compare the entire digest with **DMG SHA-256** on the release page above. If they differ, stop and download the file again. Once they match, open the DMG and drag **LEO Deck.app** to **Applications**. Wait for the copy to finish, then open the app from **Applications**.

## First launch and tools

**Blocked on first launch?** The preview is ad hoc signed and has no Apple notarization. After [verifying the official download](#install), try opening LEO Deck from **Applications**. Then check **System Settings → Privacy & Security** for **Open Anyway** and confirm there if the option appears. [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445)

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

## Namespace groups

1. In **Settings → Environment**, select a context. Under **Namespace**, configure the namespaces you want to use.
2. Choose **Groups → New Group**, enter a name, pick a color and select members. A namespace can belong to several groups. Choose **Save Environment** to keep your current selection or **Save and Use** to open the new group.
3. Open **Namespace** in the toolbar and select a group to see its resources. Expand the arrow beside a group to focus on one member. Use **Back to Group** in the toolbar to return. Search by group name, namespace or alias. Use ↑ and ↓ to highlight a result and Return to open it. Opening a member of the current group from search keeps **Back to Group** available. To leave the group, choose a name under **Individual Namespaces**.

In the group editor, **Select matches** and **Deselect matches** only affect the search results. Removing a namespace from settings shows the affected groups. Saving deletes any groups emptied by the removal.

Each window remembers its selection for each context. To start new windows in a group, choose it under **Default workspace scope** and save. Selecting a group from Overview opens Pods. Menu bar monitoring still uses one namespace. Groups are local preferences. Deleting a group keeps its namespaces and cluster resources.

## AWS authentication

Open **Settings → AWS Authentication** and enable the integration to set the AWS CLI path, refresh discovered profiles, and choose an optional integration default. LEO Deck detects contexts that use `aws eks get-token`. For a custom AWS credential wrapper, select the context and enable the integration manually.

For an AWS context, the Profile pinned in kubeconfig takes priority. Otherwise, choose a Profile for that context, inherit the integration default, or use your local credential chain. The SSO action copies a login command for the effective Profile and opens your preferred terminal. Paste the command to sign in. Existing installations keep their AWS authentication behavior and saved profiles. New installations start with the integration off.

## Troubleshooting

- **No contexts appear.** Run `kubectl config get-contexts` with the same kubeconfig. If `KUBECONFIG` is set only in your terminal, enter the file paths explicitly in the app.
- **Resources fail to load.** Check the same context and namespace outside the app with `kubectl --context '<context>' --namespace '<namespace>' get pods`, replacing the placeholders. For a kubeconfig backed by AWS SSO, check that the relevant profile has an active session.

## App updates

Use **LEO Deck → Check for Updates…** to check manually. While the app is running, it checks GitHub daily by default. Change that setting or opt in to prereleases under **Settings → General → Update**. The app opens the release page for you to download and install the update.

Select **Connect GitHub** in the same settings to use your GitHub account’s API quota for update checks. Follow the device authorization prompt in your browser. LEO Deck stores the token in macOS Keychain. Disconnecting removes the local token and restores anonymous checks. To revoke the app’s authorization on GitHub, use [Authorized OAuth Apps](https://github.com/settings/applications).
