#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --kind-e2e ) ]]; then
    printf 'Usage: %s [--kind-e2e]\n' "$0" >&2
    exit 2
fi
if ! python_executable="$(command -v python3)"; then
    printf 'Python 3 is required to run the smoke tests.\n' >&2
    exit 1
fi
python_directory="$(cd -- "$(dirname -- "$python_executable")" && pwd -P)"
sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
run_directory="$(mktemp -d "${TMPDIR:-/tmp}/leostudio-maintenance.XXXXXX")"
trap 'rm -rf -- "$run_directory"' EXIT
if [[ "${1:-}" != --kind-e2e ]]; then
    cp "$project_root/Tests/Fixtures/"{kubectl-maintenance,kubectl-batch-archive,kubectl-resource-mutations,kubectl-p2,kubectl-p3,kubectl-p4,helm-p4,desktop-gui}.py "$run_directory/"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-local-cli.c" -o "$run_directory/ai-local-cli"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-agent-cli.c" -lcurl -o "$run_directory/ai-agent-cli"
fi
test_app="$run_directory/LanguageFixture.app"
mkdir -p "$test_app/Contents/MacOS" "$test_app/Contents/Resources"
translations="$project_root/Sources/Resources/StudioEnglish.json"
"$python_executable" - "$translations" <<'PY'
import json
import sys


def unique_keys(pairs):
    translations = {}
    for key, value in pairs:
        if key in translations:
            sys.exit(f"Duplicate English translation key: {key!r}")
        translations[key] = value
    return translations


with open(sys.argv[1], encoding="utf-8") as translations:
    json.load(translations, object_pairs_hook=unique_keys)
PY
cp "$translations" "$test_app/Contents/Resources/"
xcrun swiftc -target "$(uname -m)-apple-macos26.0" -sdk "$sdk_path" \
    -module-cache-path "$run_directory/Modules" -o "$test_app/Contents/MacOS/maintenance-smoke" \
    "$project_root/Tests/MaintenanceSmoke.swift" \
    "$project_root/Tests/"{YAMLMergeRegression,YAMLEditorRegression,YAMLRecoveryRegression}.swift \
    "$project_root/Tests/KindE2E.swift" \
    "$project_root/Tests/"{AIAssistantRegression,AIEvidencePrivacyRegression,AIPodDiagnosisRegression,AIDiagnosisFlowRegression}.swift \
    "$project_root/Tests/CommandRunnerRegression.swift" \
    "$project_root/Tests/CommandHistoryRegression.swift" \
    "$project_root/Tests/BatchSelectionRegression.swift" \
    "$project_root/Tests/BatchLogArchiveRegression.swift" \
    "$project_root/Tests/KubeconfigRegression.swift" \
    "$project_root/Tests/OperationsP2Regression.swift" \
    "$project_root/Tests/ProductP2Regression.swift" \
    "$project_root/Tests/WorkspaceP2Regression.swift" \
    "$project_root/Tests/CustomResourceWorkspaceRegression.swift" \
    "$project_root/Tests/CustomResourceMutationRegression.swift" \
    "$project_root/Tests/ClusterWorkbenchRegression.swift" \
    "$project_root/Tests/DescribeLabelRegression.swift" \
    "$project_root/Sources/App/StudioUpdates.swift" \
    "$project_root/Sources/App/StudioGitHubAuthorization.swift" \
    "$project_root/Sources/Shared/Environment/"{AWSIntegration,DesktopContextPreferences,Environment,KubeconfigSecurity}.swift \
    "$project_root/Sources/Shared/Commands/"{CommandRunner,CommandHistory}.swift \
    "$project_root/Sources/Shared/Presentation/"{DeckBrand,StudioLanguage,StudioStatus,PodLogPresentation}.swift \
    "$project_root/Sources/Shared/Workbench/"{WorkbenchModel,QuickActions}.swift \
    "$project_root/Sources/Desktop/Workspace/"{DesktopSearchShortcut,DesktopWorkspace,DesktopWorkspaceRequests}.swift \
    "$project_root/Sources/Desktop/Assistant/"{AIModelClient,AILocalCLIClient,AIAgentCLIClient,AIProviderCatalog,DesktopAIAssistant,AIEvidencePrivacy,AIPodDiagnosis,AIRequestBuilder,AIResourceDiagnosis}.swift \
    "$project_root/Sources/Shared/Text/"{YAMLSyntax,YAMLMergeEngine,YAMLRecovery}.swift \
    "$project_root/Sources/MenuBar/Workbench/MenuBarPresentation.swift" \
    "$project_root/Sources/Kubernetes/Diagnostics/"{CommandResultPresentation,PodDescribe}.swift \
    "$project_root/Sources/Kubernetes/Operations/"{WorkloadMaintenance,MaintenanceSessions,ResourceMutations,ClusterResourceEdits,IngressConfiguration,NodeMaintenance,PodMaintenance,BatchResourceOperations,BatchLogArchive}.swift \
    "$project_root/Sources/Kubernetes/KubernetesConnection.swift" \
    "$project_root/Sources/Kubernetes/Configuration/"{KubernetesConfiguration,KubernetesConfigurationYAML}.swift \
    "$project_root/Sources/Desktop/ResourceBrowser/"{DesktopResources,DesktopClusterInventory,DesktopResourceDiscovery,DesktopResourceWatch,DesktopResourceSearchModels,DesktopResourceTableColumns,DesktopPVCs,DesktopCustomResourceCatalog}.swift \
    "$project_root/Sources/Desktop/Inspector/"{DesktopResourceRelations,DesktopCronSchedule,DesktopRBAC,DesktopPodMetrics,DesktopPodTroubleshooting}.swift \
    "$project_root/Sources/Desktop/Sessions/"{DesktopPTY,DesktopLocalTerminal,DesktopContainerSession,DesktopLogSession}.swift \
    "$project_root/Sources/Desktop/Operations/DesktopForwardPreset.swift" \
    "$project_root/Sources/Desktop/Tools/"{DesktopResourceSnapshots,DesktopHelmReader}.swift
PATH="$python_directory:/usr/bin:/bin" \
    "$test_app/Contents/MacOS/maintenance-smoke" "$run_directory" "$@" -studioLanguage simplifiedChinese
