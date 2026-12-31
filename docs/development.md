# Develop, test and package

[LEO Deck](../README.md) · [简体中文](development.zh-CN.md)

LEO Deck uses SwiftUI and AppKit and has no third-party Swift package dependencies. Use full Xcode with the macOS 26 SDK or later. Run the shared `LEODeck` scheme in `LEODeck.xcodeproj`, or [build and launch from the command line](../README.md#build-and-launch).

[Smoke tests](#smoke-tests) · [Desktop tests](#native-desktop-tests) · [Kubernetes tests](#kubernetes-end-to-end-tests) · [Package a DMG](#apple-silicon-dmg) · [Publish a preview](#publish-a-preview) · [Project layout](#project-layout)

## Update checks and GitHub OAuth

The Xcode project uses LEO Deck’s public GitHub OAuth Client ID by default. For a custom OAuth App with **Device Flow** enabled, pass `LEODECK_GITHUB_OAUTH_CLIENT_ID=<client-id>` to `xcodebuild` or set the same environment variable when running `scripts/package-arm64.command`. Set it to an empty value to build with anonymous checks only. [GitHub OAuth App setup](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)

## Test and package

### Smoke tests

```sh
./scripts/test-maintenance.command
```

The tests require Xcode and Python 3 on `PATH`. Local fixtures simulate `kubectl` and Helm to cover resource operations, troubleshooting, and other app behavior without a cluster or credentials. [GitHub Actions](../.github/workflows/ci.yml) runs the Debug build and smoke tests on pushes and pull requests targeting `main`. Both jobs build the arm64 app. Smoke tests run on Intel Macs for pushes and Apple Silicon Macs for pull requests.

Run `LEODECK_INSPECT_CODEX="$(command -v codex)" ./scripts/test-maintenance.command` to verify the installed CLI signature, an empty Keychain namespace and file fallback. It uses a temporary directory and synthetic credentials without sending model requests.

To test a signed, authenticated Codex installation separately, run `LEODECK_TEST_REAL_CODEX="$(command -v codex)" ./scripts/test-maintenance.command`. This opt-in mode uses model quota for one setup check and three synthetic Pod diagnoses. Settings stay in a temporary directory and no live cluster data is sent. Regular regression tests use fixtures.

Run `LEODECK_TEST_CODEX_HTTPS=1 ./scripts/test-maintenance.command` to also check DNS and HTTPS from the Codex model-request sandbox. The fixture sends an anonymous HEAD request to `https://chatgpt.com/robots.txt` and requires working internet access and macOS `sandbox-exec`. The regular smoke tests check DNS socket permission scope locally.

To also verify against a disposable, ready kind cluster without the AWS CLI, run `LEODECK_TEST_KIND_KUBECONFIG=/path/to/cluster.kubeconfig ./scripts/test-maintenance.command`. The test checks context discovery, resource lists, logs, port forwarding, and the embedded terminal.

Run `LEODECK_TEST_KUBECTL="$(command -v kubectl)" ./scripts/test-maintenance.command` with a local `kubectl` installation to test Kustomize rendering, patch changes and file access restrictions. The test uses temporary project files and needs no cluster.

### Native desktop tests

Run `./scripts/test-desktop-ui.command` from a logged-in macOS desktop. It builds an isolated test app and drives the narrow-window workbench and edit dialogs in English and Simplified Chinese using offline fixtures. [Desktop test coverage and manual checks](../Tests/Manual/DesktopGUI.md)

For a focused run, see the [desktop test options](../Tests/Manual/DesktopGUI.md#focused-workspace-checks) for search, creation and operation protection.

Run `LEODECK_TEST_PAGE_GUIDANCE_ONLY=1 ./scripts/test-desktop-ui.command` for page suggestions. The [page guidance checklist](../Tests/Manual/AIPageGuidance.md) and [Kubernetes acceptance record](../Tests/Manual/Phase1Acceptance.md) describe the scenarios in Chinese.

### Kubernetes end-to-end tests

Use macOS 26 or later, full Xcode, Python 3, a running local Docker engine and a `kubectl` compatible with Kubernetes 1.34. Ensure `docker`, `kubectl`, `python3`, `xcrun` and `curl` are on `PATH`. Run one of the following commands from the repository root.

| Scenario | Command |
| --- | --- |
| Default regression suite | `./scripts/test-kind-e2e.command` |
| Workspace isolation across two clusters | `./scripts/test-kind-e2e.command --two-clusters` |
| CrashLoopBackOff investigation and recovery | `./scripts/test-kind-e2e.command --crashloop` |

The script downloads and verifies a pinned kind binary. It creates temporary Kubernetes 1.34 clusters and removes them and their dedicated kubeconfigs on exit.

**Default suite.** A restricted service account in two namespaces exercises permission revocation and restoration, Secret creation and edits through the selected connection, Pod log reconnection, previous-instance logs and CronJob suspension, manual triggers and resumption. The suite also tests system roles, manifest creation and updates, CRD discovery, replacement UIDs and deletion previews for PVCs and Pods.

**Workspace isolation.** Separate workspaces write a ConfigMap with the same name to each of two temporary clusters. The test verifies that the UIDs and values differ.

**CrashLoopBackOff.** The test removes a synthetic configuration reference and observes the crash. It verifies that the write is denied before granting patch access to one named Deployment. The workspace restores the reference through preflight, patch and read-back. After five minutes of stability, the test calls a temporary HTTP service through the API server proxy and verifies the responding replica and incident review. A local model fixture checks incorrect exit codes, insufficient evidence, expiry after submission and timeline privacy without contacting an external model.

To run the default suite on GitHub, open [Kubernetes end-to-end tests](https://github.com/leoostudio/LEODeck/actions/workflows/kind-e2e.yml) and select **Run workflow**. The summary lists passing scenarios and confirms cleanup.

### Apple Silicon DMG

Before packaging for the first time, use Python 3.9 or later to install `dmgbuild` in a local virtual environment.

```sh
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install dmgbuild==1.6.5
./scripts/package-arm64.command
```

The script builds the `arm64` Release app, verifies its architecture and ad hoc signature, and writes the DMG and a `-preview.png` installer window preview to `.build/Distribution`. Set `LEODECK_DMG_OUTPUT_DIR` to use another output directory. An installer for public distribution should go through Developer ID signing and Apple notarization.

### Publish a preview

1. Push the new Xcode `MARKETING_VERSION` and `.github/release-notes-v<version>.md` to `main`. Check the download links and checksum instructions in both setup guides.
2. Once [main CI](https://github.com/leoostudio/LEODeck/actions/workflows/ci.yml) passes, open [Publish LEO Deck preview](https://github.com/leoostudio/LEODeck/actions/workflows/release.yml). Choose **Run workflow** on `main` and enter the version without `v`, for example `0.2.31`. Leave **commit** blank to use the commit at dispatch time, or enter the full 40-character SHA of a commit that passed push CI on `main`.
3. The workflow runs smoke tests, builds the arm64 DMG and checks the uploaded size and SHA-256 before publishing the prerelease. Verify the tag and download on the [Releases page](https://github.com/leoostudio/LEODeck/releases). A retry can resume a matching prerelease draft. Published versions cannot be overwritten.

## Project layout

See the [developer guide](../CONTRIBUTING.md#source-map) for the source folders and the code paths for resource reads, watches, and writes.

| Path | Contents |
| --- | --- |
| [`Sources/App`](../Sources/App) | App lifecycle, menus, and update checks |
| [`Sources/Desktop`](../Sources/Desktop) · [`Sources/MenuBar`](../Sources/MenuBar) | Desktop workspace, settings, and menu bar UI |
| [`Sources/Kubernetes`](../Sources/Kubernetes) · [`Sources/Shared`](../Sources/Shared) | Kubernetes operations, command execution, and shared models |
| [`Sources/Resources`](../Sources/Resources) | App assets and English translations |
| [`docs`](./) | Bilingual guides, [original screenshots](images/) and [desktop and mobile images](showcase/) |
| [`Tests`](../Tests) · [`scripts`](../scripts) | Smoke tests, fixtures, and packaging scripts |
