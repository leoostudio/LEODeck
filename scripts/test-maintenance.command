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
    cp "$project_root/Tests/Fixtures/"{kubectl-maintenance,kubectl-apply,kubectl-batch-archive,kubectl-resource-mutations,kubectl-p2,kubectl-p3,kubectl-p4,helm-p4,desktop-gui}.py "$run_directory/"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-local-cli.c" -o "$run_directory/ai-local-cli"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-agent-cli.c" -lcurl -o "$run_directory/ai-agent-cli"
fi
test_app="$run_directory/LanguageFixture.app"
mkdir -p "$test_app/Contents/MacOS" "$test_app/Contents/Resources"
translations="$project_root/Sources/Resources/StudioEnglish.json"
"$python_executable" "$project_root/scripts/check-translations.py"
"$python_executable" -B "$project_root/Tests/test_maintenance_scripts.py"
cp "$translations" "$test_app/Contents/Resources/"
xcrun swiftc -j 5 -target "$(uname -m)-apple-macos26.0" -sdk "$sdk_path" \
    -module-cache-path "$run_directory/Modules" -o "$test_app/Contents/MacOS/maintenance-smoke" \
    "$project_root/Tests/"*.swift \
    "$project_root/Sources/App/StudioUpdates.swift" \
    "$project_root/Sources/App/StudioGitHubAuthorization.swift" \
    "$project_root/Sources/Shared/Environment/"{AWSIntegration,DesktopContextPreferences,Environment,KubeconfigSecurity}.swift \
    "$project_root/Sources/Shared/Commands/"{CommandRunner,CommandHistory}.swift \
    "$project_root/Sources/Shared/Presentation/"{DeckBrand,StudioLanguage,StudioStatus,PodLogPresentation}.swift \
    "$project_root/Sources/Shared/Monitoring/"*.swift \
    "$project_root/Sources/Shared/Workbench/"{WorkbenchModel,QuickActions}.swift \
    "$project_root/Sources/Desktop/Workspace/"{DesktopSearchShortcut,DesktopWorkspace,DesktopWorkspaceModels,DesktopWorkspaceRequests}.swift \
    "$project_root/Sources/Desktop/Workspace/"DesktopWorkspace+*.swift \
    "$project_root/Sources/Desktop/Assistant/"{AIRunCoordinator,AIInvestigation,AIDecisionProtocol,AIToolRegistry,AIModelClient,AILocalCLIClient,AIAgentCLIClient,AICodexEnvironment,AICodexService,AICodexImport,AICodexDiagnostics,AIFollowUp,AITaskPlan,AITaskScheduler,AIConversationMemory,AIConversationRecovery,AIVerificationLedger,AIConversationArchive,AIConversationTimeline,AIConnectionTest,AIProviderCatalog,AIClusterSummary,AIAutoInspection,DesktopAIAssistant,AIEvidencePrivacy,AIPodDiagnosis,CrashLoopDiagnosis,CrashLoopEvidence,CrashLoopTimeline,CrashLoopCrossCheck,CrashLoopCase,AIRequestBuilder,AIResourceDiagnosis}.swift \
    "$project_root/Sources/Shared/Text/"{YAMLSyntax,YAMLMergeEngine,YAMLRecovery,YAMLCodeView}.swift \
    "$project_root/Sources/Desktop/Projects/"{ProjectFiles,ProjectLanguage,ProjectAnalysis,ProjectSchema,ProjectControls,ProjectEditor,ProjectProvenance,ProjectRenderer,ProjectForm,ProjectPreferences,ProjectWorkspace}.swift \
    "$project_root/Sources/MenuBar/Workbench/MenuBarPresentation.swift" \
    "$project_root/Sources/Kubernetes/Diagnostics/"{CommandResultPresentation,PodDescribe}.swift \
    "$project_root/Sources/Kubernetes/Operations/"{WorkloadMaintenance,ResourceOperationPolicy,ResourceApply,KubernetesResourceTemplate,KubernetesResourceName,MaintenanceSessions,ResourceMutations,ClusterResourceEdits,IngressConfiguration,NodeMaintenance,PodMaintenance,BatchResourceOperations,BatchLogArchive}.swift \
    "$project_root/Sources/Kubernetes/KubernetesConnection.swift" \
    "$project_root/Sources/Kubernetes/Configuration/"{KubernetesConfiguration,KubernetesConfigurationYAML}.swift \
    "$project_root/Sources/Desktop/ResourceBrowser/"{DesktopResources,DesktopWorkloadModels,DesktopResourceRow,DesktopPodGroup,DesktopResourceReader,DesktopClusterInventory,DesktopResourceDiscovery,DesktopResourceWatch,DesktopResourceSearchModels,DesktopSearchDocument,DesktopResourceTableColumns,DesktopPVCs,DesktopCustomResourceCatalog}.swift \
    "$project_root/Sources/Desktop/Inspector/"{DesktopResourceRelations,DesktopCronSchedule,DesktopRBAC,DesktopPodMetrics,DesktopPodTroubleshooting}.swift \
    "$project_root/Sources/Desktop/Sessions/"{DesktopPTY,DesktopLocalTerminal,DesktopContainerSession,DesktopLogSession,DesktopGroupLogCollector}.swift \
    "$project_root/Sources/Desktop/Operations/DesktopForwardPreset.swift" \
    "$project_root/Sources/Desktop/Tools/"{DesktopResourceSnapshots,DesktopHelmReader,DesktopPulseInventory,DesktopPulseHostMetrics}.swift
PATH="$python_directory:/usr/bin:/bin" \
    "$test_app/Contents/MacOS/maintenance-smoke" "$run_directory" "$@" -studioLanguage simplifiedChinese
