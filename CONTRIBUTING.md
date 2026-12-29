# Contributing to LEO Deck

Bug reports, translations, documentation, and code changes are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report security issues through the [Security Policy](SECURITY.md).

## Develop locally

1. Fork and clone the repository, then create a branch from `main`.
2. [Build and launch](README.md#build-and-launch) with Xcode and run `./scripts/test-maintenance.command`. The [development guide](docs/development.md) covers desktop checks, Kubernetes end-to-end tests and packaging.
3. Follow the conventions of the files you edit. For user-facing strings, use the existing localization helpers and update `Sources/Resources/StudioEnglish.json` as needed.
4. For Kubernetes changes, keep the selected context and namespace explicit, preserve read-only mode, and test against synthetic fixtures or a disposable cluster. Use synthetic identifiers in any examples and test data.
5. For changes to Finder, keyboard navigation, accessibility, or first-run setup, use the [offline desktop walkthrough](Tests/Manual/DesktopGUI.md).

## Updating documentation and screenshots

Keep the [English README](README.md) and [Simplified Chinese README](README.zh-CN.md) aligned. Put detailed workflows in the matching [guides](docs/). When updating the public preview, check the download links, release tag and checksum instructions in the [English](docs/setup.md) and [Chinese](docs/setup.zh-CN.md) installation guides. Label source-only features until a release includes them.

Use offline fixtures for screenshots. Check the entire window for credentials, personal paths and real cluster data before adding images. For each scene and locale (`en` and `zh-CN`), keep the original PNG in [docs/images](docs/images/) and the desktop and narrow WebP versions in [docs/showcase](docs/showcase/). For example, `workbench.png` pairs with `workbench.webp` and `workbench-mobile.webp`.

Link the image to the original PNG and describe the visible result in the alt text and caption. Check the rendered pages above and below 600 px, including the language switch and links to specific sections.

## Source map

The app builds as one Xcode target. The folders group code by responsibility and the Xcode navigator mirrors the source tree.

| Folder | Responsibility |
| --- | --- |
| [App](Sources/App) | AppKit lifecycle, application menu, About window, and update checks |
| [Desktop/Workspace](Sources/Desktop/Workspace) | Per-window scope, selection, navigation, and split layout |
| [Desktop/ResourceBrowser](Sources/Desktop/ResourceBrowser) | Resource rows and readers, API discovery, watches, table columns, and resource search |
| [Desktop/Inspector](Sources/Desktop/Inspector) | Resource details, relationships, X-Ray, Pod metrics, and RBAC |
| [Desktop/Operations](Sources/Desktop/Operations) | Resource changes, workload maintenance, batch and node actions, and forward presets |
| [Desktop/Sessions](Sources/Desktop/Sessions) | Logs and local or in-container terminals |
| [Desktop/Projects](Sources/Desktop/Projects) | Local YAML project windows, file operations, source and form editors, diagnostics, and Kustomize rendering |
| [Desktop/Tools](Sources/Desktop/Tools) | Cluster health, Helm, and resource snapshots |
| [Desktop/Settings](Sources/Desktop/Settings) | Settings windows, environment controls, and quick-action editing |
| [Desktop/Assistant](Sources/Desktop/Assistant) | Assistant views, providers, and local CLI clients |
| [MenuBar/Workbench](Sources/MenuBar/Workbench) | Menu panel, its status presentation, and the quick-action grid |
| [MenuBar/Configuration](Sources/MenuBar/Configuration) · [MenuBar/Diagnostics](Sources/MenuBar/Diagnostics) | ConfigMap and Secret editors, command forms and results, logs, and Pod details |
| [Kubernetes](Sources/Kubernetes) | Scoped command construction, [configuration](Sources/Kubernetes/Configuration) reads and writes, [operations](Sources/Kubernetes/Operations), and [diagnostic models](Sources/Kubernetes/Diagnostics) |
| [Shared](Sources/Shared) | [Workbench state](Sources/Shared/Workbench), [CLI execution](Sources/Shared/Commands), [toolchain and preferences](Sources/Shared/Environment), [localization and presentation](Sources/Shared/Presentation), and [text views](Sources/Shared/Text) |
| [Resources](Sources/Resources) | Bundle metadata, assets, and English translation strings |
| [Tests](Tests) and [scripts](scripts) | Smoke and end-to-end tests, [fixtures](Tests/Fixtures), [manual checks](Tests/Manual), and packaging scripts |

## Key code paths

- **App and window state.** The app delegate creates one shared `WorkbenchModel` for tool discovery and preferences. Each desktop window owns its own `DesktopWorkspace` and can select a different context or namespace. Keep window-specific state in the workspace and resolve commands from that window's connection. [App entry point](Sources/App/LEOStudioApp.swift), [shared model](Sources/Shared/Workbench/WorkbenchModel.swift), [desktop workspace](Sources/Desktop/Workspace/DesktopWorkspace.swift)
- **Resource reads and watches.** The list request captures the connection, resource kind, namespace, and filters sent to Kubernetes. The workspace checks the request and its revision before publishing results. A watch starts from the list snapshot's Kubernetes resource version, while selection and search results also carry their scope. [Inventory](Sources/Desktop/Workspace/DesktopWorkspace+Inventory.swift), [list filters and sorting](Sources/Desktop/Workspace/DesktopWorkspace+Lists.swift), [watch lifecycle](Sources/Desktop/Workspace/DesktopWorkspace+Watch.swift), [watch source](Sources/Desktop/ResourceBrowser/DesktopResourceWatch.swift), [resource search](Sources/Desktop/ResourceBrowser/DesktopResourceFinder.swift)
- **Command execution.** Build Kubernetes commands from a `KubernetesConnection` to carry the selected context, authentication environment, and request timeout. The connection uses a per-context kubeconfig snapshot so commands use the configuration that was reviewed. The regular runner uses temporary files for CLI output. Use `runInMemory` for inputs and outputs that may contain credentials or Secret contents. [Connection](Sources/Kubernetes/KubernetesConnection.swift), [kubeconfig security](Sources/Shared/Environment/KubeconfigSecurity.swift), [command runner](Sources/Shared/Commands/CommandRunner.swift)
- **Writes and confirmations.** The UI prepares a scoped preview, then checks scope and read-only settings again before submission. Preserve resource identity and version preconditions when extending write paths. YAML inputs follow the configuration parser and review flow. [Resource operations](Sources/Kubernetes/Operations/ResourceMutations.swift), [configuration writes](Sources/Kubernetes/Configuration/KubernetesConfiguration.swift), [YAML parser and batch review](Sources/Kubernetes/Configuration/KubernetesConfigurationYAML.swift)
- **Localization and verification.** Add user-facing strings through `studioText` and update the English string table. Include new production Swift files in the Xcode target and in the smoke script if the suite uses them. The script picks up all top-level `Tests/*.swift` files and `DesktopWorkspace+*.swift` extensions. Keep native UI tests in `Tests/Native`. Run both the shared Xcode scheme and the smoke test. The smoke suite compiles selected production sources and uses CLI fixtures for local coverage. [Localization helpers](Sources/Shared/Presentation/StudioLanguage.swift), [English strings](Sources/Resources/StudioEnglish.json), [smoke script](scripts/test-maintenance.command), [CI workflow](.github/workflows/ci.yml)

## Open a pull request

Keep the change focused and describe the user-visible behavior and how you verified it. Include screenshots for relevant UI changes, with cluster names, identifiers, and credentials removed. Include the macOS and Xcode versions when reporting build or runtime issues. By submitting a contribution, you agree to license it under the repository's [Apache-2.0 license](LICENSE).

## Local maintenance

Run `python3 scripts/clean-build.py` to preview Xcode caches in this checkout that have been idle for seven days. After closing builds that use those directories, run the same command with `--apply` to remove the listed caches. The script keeps the standard Debug, Release and desktop test directories, built products, logs, reports and packaging files.

Run `python3 scripts/check-translations.py --report-unused` to review potential unused keys. Dynamic lookups require manual verification. The smoke suite checks duplicate keys, empty translations, interpolation placeholders and direct single-line Chinese literals.

## Desktop and list regression checks

Run `./scripts/test-desktop-ui.command` in a logged-in macOS session. It opens test windows, so avoid typing or switching apps during the run. The [manual checklist](Tests/Manual/DesktopGUI.md) covers additional keyboard, VoiceOver and first-run checks. The [desktop workflow](.github/workflows/desktop-ui.yml) can also be started manually.

Run `LEODECK_BENCHMARK_LISTS=1 ./scripts/test-maintenance.command` for list timings. Each fixture uses five regular expressions that match 20% of 1,000 Pods or 5,000 and 10,000 Deployments. The `BENCH` lines report median milliseconds for filtering, sorting and counting, then reading the same results again. Compare runs on the same Mac with the same build settings. The timings exclude fixture setup, network calls and UI rendering.
