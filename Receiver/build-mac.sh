#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
app=build/MultiSpeakerReceiver.app
mkdir -p "$app/Contents/MacOS"
cp Receiver/Info.plist "$app/Contents/Info.plist"
xcrun clang -mmacosx-version-min=14.2 -O2 -Wall -Wextra -c Receiver/ReceiverCore.c -o build/ReceiverCore.o
xcrun swiftc -target "$(uname -m)-apple-macosx14.2" -O -swift-version 5 \
  -module-cache-path "${TMPDIR:-/tmp}/dualspeaker-module-cache" \
  -import-objc-header Receiver/ReceiverCore.h Sources/WiFiPeer.swift Receiver/ReceiverApp.swift \
  build/ReceiverCore.o -o "$app/Contents/MacOS/MultiSpeakerReceiver"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
