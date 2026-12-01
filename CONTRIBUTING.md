# Contributing to LEO Deck

Bug reports, translations, documentation, and code changes are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report security issues through the [Security Policy](SECURITY.md).

## Develop locally

1. Fork and clone the repository, then create a branch from `main`.
2. Use the Xcode build command in the [README](README.md#build-and-launch) and run `./scripts/test-maintenance.command`.
3. Follow the conventions of the files you edit. For user-facing strings, use the existing localization helpers and update `Sources/Resources/StudioEnglish.json` as needed.
4. For Kubernetes changes, keep the selected context and namespace explicit, preserve read-only mode, and test against synthetic fixtures or a disposable cluster. Use synthetic identifiers in any examples and test data.

## Open a pull request

Keep the change focused and describe the user-visible behavior and how you verified it. Include screenshots for relevant UI changes, with cluster names, identifiers, and credentials removed. Include the macOS and Xcode versions when reporting build or runtime issues. By submitting a contribution, you agree to license it under the repository's [Apache-2.0 license](LICENSE).
