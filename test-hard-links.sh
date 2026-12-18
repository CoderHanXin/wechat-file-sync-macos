#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(pwd -P)"
dir="$root/build/hard-link-pilot"
app="$dir/HardLinkSyncPilot.app"
mkdir -p "$app/Contents/MacOS" "$root/build/module-cache"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.hxl.HardLinkSyncPilot</string>
<key>CFBundleExecutable</key><string>HardLinkSyncPilot</string>
<key>CFBundleName</key><string>硬链接隔离测试</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.7.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST
xcrun swiftc -module-cache-path "$root/build/module-cache" Sources/Core/*.swift Sources/App/HardLinkSelfTest.swift \
    Tests/HardLinkPilot/main.swift -lsqlite3 -o "$app/Contents/MacOS/HardLinkSyncPilot"
codesign --force --sign - --entitlements entitlements.plist "$app"
codesign --verify --strict "$app"
if [ "$#" = 0 ]; then
   "$app/Contents/MacOS/HardLinkSyncPilot" --self-test
elif [ "$1" != "--build-only" ]; then exit 2; fi
