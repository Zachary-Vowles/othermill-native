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

# Ad-hoc + Hardened Runtime: fine for local development (no third-party
# plugins). Round 8 P2-5: for RELEASE builds set SIGN_IDENTITY to a
# "Developer ID Application: …" identity (and optionally NOTARY_PROFILE for
# notarytool) to avoid Gatekeeper overrides and TCC resets:
#   make-app.sh                    → ad-hoc (development)
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" make-app.sh
#   SIGN_IDENTITY=… NOTARY_PROFILE="profile" make-app.sh   # + notarize & staple
if [ -n "${SIGN_IDENTITY:-}" ] && [ "${SIGN_IDENTITY}" != "-" ]; then
    codesign --force --options runtime --timestamp \
        --sign "${SIGN_IDENTITY}" "$APP"
    echo "Signed $APP with '${SIGN_IDENTITY}'"
    if [ -n "${NOTARY_PROFILE:-}" ]; then
        ZIP="${APP%.app}.zip"
        ditto -c -k --keepParent "$APP" "$ZIP"
        xcrun notarytool submit "$ZIP" --keychain-profile "${NOTARY_PROFILE}" --wait
        xcrun stapler staple "$APP"
        rm -f "$ZIP"
        echo "Notarized + stapled $APP"
    fi
else
    codesign --force --sign - --options runtime "$APP"
fi
echo "Built $APP (drag to /Applications or run: open $APP)"
