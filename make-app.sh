#!/bin/bash
# Bundles the OthermillApp executable into a proper macOS .app.
# Usage: ./make-app.sh [release]
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=debug
if [[ "${1:-}" == "release" ]]; then CONFIG=release; fi

swift build -c "$CONFIG" 2>/dev/null || swift build -c "$CONFIG"

BIN=".build/$CONFIG/OthermillApp"
RESBUNDLE=".build/$CONFIG/OthermillNative_OthermillCore.bundle"
APP="Othermill.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Othermill"
# SwiftPM's Bundle.module accessor looks at Bundle.main.bundleURL + name,
# i.e. directly inside the .app root (NOT Contents/Resources) — review P2-1
[[ -d "$RESBUNDLE" ]] && cp -R "$RESBUNDLE" "$APP/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Othermill</string>
    <key>CFBundleIdentifier</key><string>io.othermill.native</string>
    <key>CFBundleName</key><string>Othermill</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSAppNapIsDisabled</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>Clean-room Othermill controller</string>
</dict>
</plist>
PLIST

# Ad-hoc + Hardened Runtime: fine for this self-contained build (no third-
# party plugins). Add a Developer ID identity + entitlements if distributing
# with external frameworks (round-4 P2-3).
codesign --force --sign - --options runtime "$APP"
echo "Built $APP (drag to /Applications or run: open $APP)"
