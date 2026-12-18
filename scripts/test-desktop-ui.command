#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
derived_data="$project_root/.build/DesktopGUIRegression"
fixture_root="$(mktemp -d "${TMPDIR:-/tmp}/leodeck-desktop-ui.XXXXXX")"
trap 'rm -rf -- "$fixture_root"' EXIT

xcodebuild -project "$project_root/LEODeck.xcodeproj" -scheme LEODeck -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" \
    'OTHER_SWIFT_FLAGS=$(inherited) -D DESKTOP_GUI_REGRESSION' \
    PRODUCT_BUNDLE_IDENTIFIER=com.github.leoostudio.leodeck.desktop-gui-tests \
    'PRODUCT_NAME=LEO Deck Desktop UI Tests' CODE_SIGNING_ALLOWED=NO -quiet build

test_app="$derived_data/Build/Products/Debug/LEO Deck Desktop UI Tests.app/Contents/MacOS/LEO Deck Desktop UI Tests"
for language in simplifiedChinese english; do
    fixture="$fixture_root/$language"
    mkdir -- "$fixture"
    fixture="$(python3 "$project_root/Tests/Fixtures/desktop-gui.py" --prepare "$fixture" --custom-resources --cluster-edits)"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-agent-cli.c" -lcurl -o "$fixture/codex"
    cp "$fixture/codex" "$fixture/claude"
    xcrun clang -mmacosx-version-min=26.0 "$project_root/Tests/Fixtures/ai-local-cli.c" -o "$fixture/ai-local-cli"
    printf '\nDesktop UI regression (%s)\n' "$language"
    PATH="$fixture:$PATH" LEODECK_DESKTOP_GUI_FIXTURE="$fixture" "$test_app" -studioLanguage "$language"
done
