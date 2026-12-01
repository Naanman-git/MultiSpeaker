#!/bin/bash
set -eu
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.2
app=build/MultiSpeaker.app
mkdir -p "$app/Contents/MacOS" build/cache
mkdir -p "$app/Contents/Resources" build/cache/AppIcon.iconset
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" Receiver/Assets.xcassets/AppIcon.appiconset/AppIcon.png --out "build/cache/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" Receiver/Assets.xcassets/AppIcon.appiconset/AppIcon.png --out "build/cache/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/cache/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
xcrun clang -O2 -Wall -Wextra -c Sources/DelayEngine.c -o build/DelayEngine.o
xcrun clang -O2 -Wall -Wextra -c Receiver/ReceiverCore.c -o build/ReceiverCore.o
xcrun swiftc -D MULTISPEAKER_UNIFIED -target "$(uname -m)-apple-macosx14.2" -O -swift-version 5 -module-cache-path "${TMPDIR:-/tmp}/dualspeaker-module-cache" -import-objc-header Sources/DualSpeaker-Bridging-Header.h Sources/*.swift Receiver/ReceiverApp.swift build/DelayEngine.o build/ReceiverCore.o -o "$app/Contents/MacOS/DualSpeaker"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
