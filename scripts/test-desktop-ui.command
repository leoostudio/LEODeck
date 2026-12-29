#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
derived_data="$project_root/.build/DesktopGUIRegression"
test_bundle_id=com.github.leoostudio.leodeck.desktop-gui-tests
if [[ "${LEODECK_TEST_NAMESPACE_GROUPS_ONLY:-0}" == 1 ]]; then
    derived_data="$project_root/.build/NamespaceGroupsGUIRegression"
    test_bundle_id="$test_bundle_id.namespace-groups"
fi
fixture_root="$(mktemp -d "${TMPDIR:-/tmp}/leodeck-desktop-ui.XXXXXX")"
trap 'rm -rf -- "$fixture_root"' EXIT

xcodebuild -project "$project_root/LEODeck.xcodeproj" -scheme LEODeck -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" \
    'OTHER_SWIFT_FLAGS=$(inherited) -D DESKTOP_GUI_REGRESSION' \
    PRODUCT_BUNDLE_IDENTIFIER="$test_bundle_id" \
    'PRODUCT_NAME=LEO Deck Desktop UI Tests' CODE_SIGNING_ALLOWED=NO -quiet build

test_app="$derived_data/Build/Products/Debug/LEO Deck Desktop UI Tests.app"
languages=(simplifiedChinese english)
fixture_args=(--custom-resources --cluster-edits)
if [[ -n "${LEODECK_TEST_TRACE_CODEX:-}" ]]; then
    [[ "$LEODECK_TEST_TRACE_CODEX" == /* && -x "$LEODECK_TEST_TRACE_CODEX" ]] || {
        echo "Provide an absolute path to the signed Codex executable." >&2
        exit 1
    }
    languages=(simplifiedChinese)
    if [[ -n "${LEODECK_TEST_TRACE_KUBECTL:-}" ]]; then
        fixture_args+=(--trace-kubectl "$LEODECK_TEST_TRACE_KUBECTL")
    fi
fi
for language in "${languages[@]}"; do
    fixture="$fixture_root/$language"
    mkdir -- "$fixture"
    fixture="$(python3 "$project_root/Tests/Fixtures/desktop-gui.py" --prepare "$fixture" "${fixture_args[@]}")"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-agent-cli.c" -lcurl -o "$fixture/codex"
    cp "$fixture/codex" "$fixture/claude"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-local-cli.c" -o "$fixture/ai-local-cli"
    printf '\nDesktop UI regression (%s)\n' "$language"
    phases=(normal)
    if [[ "${LEODECK_TEST_ARCHIVE_RESTART_ONLY:-0}" == 1 && -z "${LEODECK_TEST_TRACE_CODEX:-}" ]]; then phases=(save resume); fi
    # A fresh fixture-only key spans the two test processes without using the login Keychain.
    archive_key="$(openssl rand -hex 16)"
    for phase in "${phases[@]}"; do
        # LaunchServices activates the app even when the invoking shell has no foreground window.
        # open -W reports launch failures, but does not propagate the app's exit status.
        output="$fixture_root/$language.$phase.stdout"
        errors="$fixture_root/$language.$phase.stderr"
        /usr/bin/open -W -n --stdout "$output" --stderr "$errors" \
            --env "LEODECK_TEST_PULSE_ONLY=${LEODECK_TEST_PULSE_ONLY:-0}" \
            --env "LEODECK_TEST_PULSE_STRESS=${LEODECK_TEST_PULSE_STRESS:-0}" \
            --env "LEODECK_TEST_NAMESPACE_GROUPS_ONLY=${LEODECK_TEST_NAMESPACE_GROUPS_ONLY:-0}" \
            --env "PATH=$fixture:$PATH" --env "LEODECK_DESKTOP_GUI_FIXTURE=$fixture" \
            --env "LEODECK_TEST_ARCHIVE_PHASE=$phase" --env "LEODECK_TEST_ARCHIVE_KEY=$archive_key" \
            --env "LEODECK_TEST_GROUP_LOGS_ONLY=${LEODECK_TEST_GROUP_LOGS_ONLY:-0}" \
            --env "LEODECK_TEST_PROJECTS_ONLY=${LEODECK_TEST_PROJECTS_ONLY:-0}" \
            --env "LEODECK_TEST_CREATION_ONLY=${LEODECK_TEST_CREATION_ONLY:-0}" \
            --env "LEODECK_TEST_PROTECTION_ONLY=${LEODECK_TEST_PROTECTION_ONLY:-0}" \
            --env "LEODECK_TEST_FINDER_ONLY=${LEODECK_TEST_FINDER_ONLY:-0}" \
            --env "LEODECK_TEST_HEALTH_ONLY=${LEODECK_TEST_HEALTH_ONLY:-0}" \
            --env "LEODECK_TEST_AI_LAYOUT_ONLY=${LEODECK_TEST_AI_LAYOUT_ONLY:-0}" \
            --env "LEODECK_TEST_PAGE_GUIDANCE_ONLY=${LEODECK_TEST_PAGE_GUIDANCE_ONLY:-0}" \
            --env "LEODECK_TEST_TRACE_ONLY=${LEODECK_TEST_TRACE_ONLY:-0}" \
            --env "LEODECK_TEST_TRACE_CODEX=${LEODECK_TEST_TRACE_CODEX:-}" \
            --env "LEODECK_TEST_AI_ONLY=${LEODECK_TEST_AI_ONLY:-0}" \
            --env "LEODECK_TEST_AI_EXPIRY=${LEODECK_TEST_AI_EXPIRY:-0}" \
            --env "LEODECK_TEST_AI_FOCUS_LOSS=${LEODECK_TEST_AI_FOCUS_LOSS:-0}" \
            --env "LEODECK_REVIEW_FIXTURES=${LEODECK_REVIEW_FIXTURES:-}" \
            "$test_app" --args -studioLanguage "$language"
        cat "$errors" >&2
        cat "$output"
        if grep -q '^FAIL Desktop UI:' "$errors" || ! grep -Fxq "COMPLETE Desktop UI $language" "$output"; then
            echo "Desktop UI regression did not complete ($language)." >&2
            exit 1
        fi
    done
done
