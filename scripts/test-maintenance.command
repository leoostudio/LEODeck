#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
if ! python_executable="$(command -v python3)"; then
    printf 'Python 3 is required to run the smoke tests.\n' >&2
    exit 1
fi
python_directory="$(cd -- "$(dirname -- "$python_executable")" && pwd -P)"
sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
run_directory="$(mktemp -d "${TMPDIR:-/tmp}/leostudio-maintenance.XXXXXX")"
trap 'rm -rf -- "$run_directory"' EXIT
cp "$project_root/Tests/Fixtures/"{kubectl-maintenance,kubectl-resource-mutations,kubectl-p2,kubectl-p3,kubectl-p4,helm-p4}.py "$run_directory/"
test_app="$run_directory/LanguageFixture.app"
mkdir -p "$test_app/Contents/MacOS" "$test_app/Contents/Resources"
cp "$project_root/Sources/Resources/StudioEnglish.json" "$test_app/Contents/Resources/"
xcrun swiftc -target "$(uname -m)-apple-macos26.0" -sdk "$sdk_path" \
    -module-cache-path "$run_directory/Modules" -o "$test_app/Contents/MacOS/maintenance-smoke" \
    "$project_root/Tests/MaintenanceSmoke.swift" \
    "$project_root/Sources/App/StudioUpdates.swift" \
    "$project_root/Sources/Shared/"{AWSIntegration,CommandRunner,DeckBrand,Environment,StudioLanguage,StudioStatus,WorkbenchModel,PodLogPresentation,QuickActions,DesktopSearchShortcut,YAMLSyntax}.swift \
    "$project_root/Sources/MenuBar/MenuBarPresentation.swift" \
    "$project_root/Sources/Kubernetes/"{CommandResultPresentation,PodDescribe,WorkloadMaintenance,MaintenanceSessions,KubernetesConnection,KubernetesConfiguration,KubernetesConfigurationYAML,ResourceMutations,NodeMaintenance,BatchResourceOperations}.swift \
    "$project_root/Sources/Desktop/"{DesktopResources,DesktopResourceDiscovery,DesktopResourceRelations,DesktopCronSchedule,DesktopRBAC,DesktopResourceWatch,DesktopPodMetrics,DesktopPTY,DesktopLocalTerminal,DesktopP4Models,DesktopResourceSnapshots,DesktopHelmReader}.swift
PATH="$python_directory:/usr/bin:/bin" \
    "$test_app/Contents/MacOS/maintenance-smoke" "$run_directory" -studioLanguage simplifiedChinese
