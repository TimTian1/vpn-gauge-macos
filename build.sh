#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
app="build/VPN Gauge.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
xcrun clang -O2 -Wall -Wextra -Werror -c Native/Probe.c -o build/Probe.o
xcrun swiftc -swift-version 5 -O -import-objc-header Native/Probe.h Sources/*.swift build/Probe.o -lcurl -o "$app/Contents/MacOS/VPNGauge"
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
