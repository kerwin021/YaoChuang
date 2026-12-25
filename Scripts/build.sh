#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="dist/遥窗.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
if [[ ! -e Resources/Desktops.png || ! -e Resources/AppIcon.icns || Scripts/Artwork.swift -nt Resources/AppIcon.icns ]]; then
    mkdir -p .build/AppIcon.iconset
    swift Scripts/Artwork.swift
    iconutil -c icns -o Resources/AppIcon.icns .build/AppIcon.iconset
fi
./Scripts/build-rdp.sh
mkdir -p "$app/Contents/Helpers"
cp .rdp/YCRemote "$app/Contents/Helpers/"
cp RDP/*-LICENSE.txt "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/YaoChuang-LICENSE.txt"
for arch in arm64 x86_64; do
    swift build -c release --arch "$arch" --product YaoChuang
done
xcrun lipo -create .build/{arm64,x86_64}-apple-macosx/release/YaoChuang -output "$app/Contents/MacOS/YaoChuang"
cp Resources/Info.plist "$app/Contents/"
cp Resources/{AppIcon.icns,Desktops.png} "$app/Contents/Resources/"
cp Vendor/{BoringSSL-LICENSE,LICENSE,NOTICE}.txt "$app/Contents/Resources/"
cp Vendor/CCryptoBoringSSL/PrivacyInfo.xcprivacy "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "dist/遥窗.zip"
echo "$PWD/$app"
