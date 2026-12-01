#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
app_name="LEO Deck"
output_dir="$project_root/.build/Distribution"
mkdir -p "$output_dir"
work_dir="$(mktemp -d "$output_dir/.package.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '正在构建 %s（Release，arm64）…\n' "$app_name"
/usr/bin/xcodebuild \
    -project "$project_root/LEOStudio.xcodeproj" \
    -scheme LEOStudio \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$work_dir/DerivedData" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build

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
ln -s /Applications "$stage/Applications"

image="$work_dir/$app_name.dmg"
/usr/bin/hdiutil create -volname "$app_name" -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
/usr/bin/hdiutil verify "$image"

output="$output_dir/$app_name-$version-arm64.dmg"
mv -f "$image" "$output"
printf '打包完成\n%s\n' "$output"
