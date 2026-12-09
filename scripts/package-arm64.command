#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
app_name="LEO Deck"
output_dir="${LEODECK_DMG_OUTPUT_DIR:-$project_root/.build/Distribution}"
dmg_builder="$project_root/.build/dmg-tools/bin/dmgbuild"
if [[ ! -x "$dmg_builder" ]]; then
    printf '请先在项目根目录运行 python3 -m venv .build/dmg-tools，然后运行 .build/dmg-tools/bin/python -m pip install dmgbuild==1.6.5。\n' >&2
    exit 1
fi
mkdir -p "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
work_dir="$(mktemp -d "$output_dir/.package.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

build_settings=(ARCHS=arm64 ONLY_ACTIVE_ARCH=NO)
if [[ -n "${LEODECK_GITHUB_OAUTH_CLIENT_ID+x}" ]]; then
    build_settings+=("LEODECK_GITHUB_OAUTH_CLIENT_ID=$LEODECK_GITHUB_OAUTH_CLIENT_ID")
fi

printf '正在构建 %s（Release，arm64）…\n' "$app_name"
/usr/bin/xcodebuild \
    -project "$project_root/LEODeck.xcodeproj" \
    -scheme LEODeck \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$work_dir/DerivedData" \
    "${build_settings[@]}" build

app="$work_dir/DerivedData/Build/Products/Release/$app_name.app"
info_plist="$app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")"
if [[ ! "$version" =~ ^[0-9]+([.][0-9]+)*$ ]]; then
    printf '应用版本号格式无效：%s\n' "$version" >&2
    exit 1
fi

executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info_plist")"
architecture="$(/usr/bin/lipo -archs "$app/Contents/MacOS/$executable")"
if [[ "$architecture" != arm64 ]]; then
    printf '应用架构校验失败，预期为 arm64，实际为 %s。\n' "$architecture" >&2
    exit 1
fi

printf '正在生成并校验 DMG…\n'
stage="$work_dir/staging"
mkdir "$stage"
/usr/bin/ditto "$app" "$stage/$app_name.app"
/usr/bin/codesign --verify --strict "$stage/$app_name.app"
/bin/cp "$project_root/LICENSE" "$project_root/NOTICE" "$stage/"

artwork="$work_dir/artwork"
mkdir "$artwork"
/usr/bin/xcrun swift -module-cache-path "$work_dir/SwiftModuleCache" \
    "$project_root/scripts/dmg/render-artwork.swift" \
    "$version" "$stage/$app_name.app/Contents/Resources/AppIcon.icns" "$artwork"

image="$work_dir/$app_name.dmg"
"$dmg_builder" -s "$project_root/scripts/dmg/layout.py" \
    -D "stage=$stage" -D "artwork=$artwork" "$app_name" "$image"
/usr/bin/hdiutil verify "$image"

output="$output_dir/$app_name-$version-arm64"
mv -f "$image" "$output.dmg"
mv -f "$artwork/preview.png" "$output-preview.png"
mv -f "$artwork/wave-background.svg" "$output-wave-background.svg"
printf '打包完成\n%s\n%s\n%s\n' "$output.dmg" "$output-preview.png" "$output-wave-background.svg"
