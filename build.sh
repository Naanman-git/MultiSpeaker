#!/bin/bash
set -eu
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.2
app=build/MultiSpeaker.app
mkdir -p "$app/Contents/MacOS" build/cache
cp Info.plist "$app/Contents/Info.plist"
xcrun clang -O2 -Wall -Wextra -c Sources/DelayEngine.c -o build/DelayEngine.o
xcrun swiftc -target "$(uname -m)-apple-macosx14.2" -O -swift-version 5 -module-cache-path "${TMPDIR:-/tmp}/dualspeaker-module-cache" -import-objc-header Sources/DualSpeaker-Bridging-Header.h Sources/*.swift build/DelayEngine.o -o "$app/Contents/MacOS/DualSpeaker"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
