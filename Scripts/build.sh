#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build dist
stage=$(mktemp -d "$PWD/.build/app.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/遥窗.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Helpers,Frameworks}
if [[ ! -e Resources/Desktops.png || ! -e Resources/AppIcon.icns ]]; then
    mkdir -p .build/AppIcon.iconset
    swift Scripts/Artwork.swift
    iconutil -c icns -o Resources/AppIcon.icns .build/AppIcon.iconset
fi
./Scripts/build-rdp.sh
cp .rdp/YCRemote "$app/Contents/Helpers/"
cp RDP/*-LICENSE.txt "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/YaoChuang-LICENSE.txt"
# SwiftPM checks the pinned Sparkle archive. Retry transient network failures.
swift package resolve || swift package resolve
for arch in arm64 x86_64; do
    swift build -c release --arch "$arch" --product YaoChuang
done
xcrun lipo -create .build/{arm64,x86_64}-apple-macosx/release/YaoChuang -output "$app/Contents/MacOS/YaoChuang"
framework="$app/Contents/Frameworks/Sparkle.framework"
ditto --noextattr --norsrc .build/arm64-apple-macosx/release/Sparkle.framework "$framework"
cp Resources/Info.plist "$app/Contents/"
cp Resources/{AppIcon.icns,Desktops.png} "$app/Contents/Resources/"
cp Vendor/{BoringSSL-LICENSE,LICENSE,NOTICE,Sparkle-LICENSE}.txt "$app/Contents/Resources/"
cp Vendor/CCryptoBoringSSL/PrivacyInfo.xcprivacy "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
for binary in "$app/Contents/MacOS/YaoChuang" "$app/Contents/Helpers/YCRemote" "$framework/Sparkle"; do
    xcrun lipo "$binary" -verify_arch arm64 x86_64
done
if [[ -n "${YC_DEVELOPER_ID:-}" ]]; then
    sign=(codesign --force --timestamp --options runtime --sign "$YC_DEVELOPER_ID")
    current="$framework/Versions/Current"
    for component in "$current"/XPCServices/*.xpc "$current/Autoupdate" "$current/Updater.app" \
                     "$framework" "$app/Contents/Helpers/YCRemote" "$app"; do
        "${sign[@]}" "$component"
    done
else
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
ditto --noextattr --norsrc -c -k --keepParent "$app" "$stage/遥窗.zip"
if [[ -e dist/遥窗.app ]]; then mv dist/遥窗.app "$stage/previous.app"; fi
mv "$app" dist/
mv "$stage/遥窗.zip" dist/
echo "$PWD/dist/遥窗.app"
