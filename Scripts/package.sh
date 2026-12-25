#!/bin/bash
# Produce clean, versioned macOS artifacts. No publishing credentials required.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
if [[ -n "${GITHUB_REF_TYPE:-}" && "$GITHUB_REF_TYPE" == tag && "$GITHUB_REF_NAME" != "v$version" ]]; then
  echo "Tag does not match the app version" >&2
  exit 1
fi
if [[ -n "${YC_DEVELOPER_ID:-}" || -n "${YC_NOTARY_PROFILE:-}" ]]; then
  : "${YC_DEVELOPER_ID:?Set both the Developer ID and notary profile}"
  : "${YC_NOTARY_PROFILE:?Set both the Developer ID and notary profile}"
fi

./Scripts/build.sh
swift run Checks
./Scripts/check-rdp.sh

out="dist/releases/$version"
mkdir -p "$out"
base="YaoChuang-$version-macOS"
stage=$(mktemp -d "$PWD/.build/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="dist/遥窗.app"
if [[ -n "${YC_DEVELOPER_ID:-}" ]]; then
  xcrun notarytool submit dist/遥窗.zip --keychain-profile "$YC_NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute "$app"
fi
codesign --verify --deep --strict "$app"
ditto --noextattr --norsrc -c -k --keepParent "$app" "$stage/$base.zip"
ditto -x -k "$stage/$base.zip" "$stage/image"
codesign --verify --deep --strict "$stage/image/遥窗.app"
ln -s /Applications "$stage/image/Applications"
hdiutil create -quiet -format UDZO -fs HFS+ -volname "遥窗 $version" -srcfolder "$stage/image" "$stage/$base.dmg"
if [[ -n "${YC_DEVELOPER_ID:-}" ]]; then
  codesign --timestamp --sign "$YC_DEVELOPER_ID" "$stage/$base.dmg"
  xcrun notarytool submit "$stage/$base.dmg" --keychain-profile "$YC_NOTARY_PROFILE" --wait
  xcrun stapler staple "$stage/$base.dmg"
  xcrun stapler validate "$stage/$base.dmg"
fi
hdiutil verify -quiet "$stage/$base.dmg"
mv "$stage/$base.zip" "$stage/$base.dmg" "$out/"
(cd "$out" && shasum -a 256 "$base.dmg" "$base.zip" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
echo "$PWD/$out"
