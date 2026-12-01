# LEO Deck

[简体中文](README.zh-CN.md)

LEO Deck is a native macOS desktop and menu bar app for working with Kubernetes. Switch contexts and namespaces, browse resources and events, inspect Pod logs, and manage port forwards from the same workspace. It also provides an interactive Pod terminal, workload maintenance actions, and a read-only Helm release browser.

## Requirements

- macOS 26 or later to run the app.
- Full Xcode with the macOS 26 SDK or newer to build from source. The app uses Apple frameworks including SwiftUI and AppKit and has no third-party Swift packages.
- Python 3 for the local smoke tests. The fixtures use the standard library and simulate the Kubernetes and Helm commands.

The initial source build and smoke tests were verified with Xcode 27.2 and the macOS 27.2 SDK.

| Tool | Used for |
| --- | --- |
| [`kubectl`](https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/) | Required for Kubernetes features. Use a client version supported by your cluster's [version skew policy](https://kubernetes.io/releases/version-skew-policy/#kubectl). |
| [Helm](https://helm.sh/docs/intro/install/) | Optional. Browses releases, revisions, manifests, and values. |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | Optional for AWS features such as profile discovery and SSO. An EKS kubeconfig that invokes `aws` also requires it. |
| [Docker CLI](https://docs.docker.com/desktop/setup/install/mac-install/) | Optional. Lists local containers when a Docker engine is running. |
| [k9s](https://k9scli.io/topics/install/) | Optional. Opens the selected context and namespace in a terminal. |

Install the tools you need separately. LEO Deck finds them on its process `PATH` and in common locations such as `/opt/homebrew/bin` and `/usr/local/bin`. In Settings, you can set explicit paths for `kubectl` and `aws`. Missing tools affect the features that use them.

## Build and launch

From the repository root, open `LEOStudio.xcodeproj` in Xcode, select the shared `LEOStudio` scheme, and run it. The command-line equivalent is:

```sh
xcodebuild -project LEOStudio.xcodeproj -scheme LEOStudio \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

In Settings, choose a kubeconfig if you need to override the inherited `KUBECONFIG` or the default `~/.kube/config`. Use a trusted configuration, since Kubernetes credential plugins can run local commands. Select a context and namespace in the workspace. Operations use the permissions of the selected Kubernetes credentials. Start with a read-only context if you only need to inspect resources.

Terminal integration is opt-in. Settings provides a command you can run to add a source line to `.zshrc` for the app-managed `environment.zsh`. The existing settings and integration files live under `~/Library/Application Support/Superloo Workbench/`.

## Test and package

```sh
./scripts/test-maintenance.command
./scripts/package-arm64.command
```

The smoke tests use local fixtures and require no real cluster, credentials, `kubectl`, or Helm. The second command builds an Apple Silicon (`arm64`) DMG under `.build/Distribution/` with a local ad hoc signature. A public installer requires its own Developer ID signing and notarization process.

## Community

Maintained by [LEOStudio](https://github.com/leoostudio). See [Contributing](CONTRIBUTING.md), the [Code of Conduct](CODE_OF_CONDUCT.md), and the [Security Policy](SECURITY.md). LEO Deck is licensed under [Apache-2.0](LICENSE).
