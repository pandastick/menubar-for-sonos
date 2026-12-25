#!/bin/bash
# Builds "Menu Bar for Sonos.app" into ./build. Needs macOS 15 or later on Apple silicon, and Xcode.
#   ./build.sh              build only
#   ./build.sh --install    build, put it in /Applications and start it
#   ./build.sh --devtools   build with the test commands (see README), into ./build-devtools; never install this one
# SIGN_IDENTITY="<name or SHA-1>" signs with your own certificate. Without it the app is signed ad hoc, and macOS then
# asks for the permissions again after every build.
set -euo pipefail
cd "$(/usr/bin/dirname "$0")"
VERSION="2.0"
ID="io.github.pandastick.menubar-for-sonos"
NAME="Menu Bar for Sonos"
OUT="build"; FLAGS=()
case "${1:-}" in
  ""|--install) ;;
  --devtools) OUT="build-devtools"; FLAGS=(-D DEVTOOLS); ID="$ID.devtools" ;;
  *) /usr/bin/sed -n '2,5p' "$0"; exit 64 ;;
esac
APP="$OUT/$NAME.app"
/bin/rm -rf "${APP:?}"   # a clean bundle: an interrupted codesign leaves files that break the next signature
/bin/mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/bin/cp Assets/AppIcon.icns LICENSE "$APP/Contents/Resources/"
/bin/cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleExecutable</key><string>MenuBarForSonos</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Sets the volume of your Sonos speakers and sends music to them.</string>
<key>NSAudioCaptureUsageDescription</key><string>Plays this Mac's sound on your Sonos speakers. Nothing is recorded or saved.</string>
<key>NSBonjourServices</key><array><string>_sonos._tcp</string><string>_spotify-connect._tcp</string></array>
</dict></plist>
P
# SwiftUI needs Xcode's compiler plugins; the Command Line Tools alone are not enough
[ -d /Applications/Xcode.app ] && export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Two files become part of the binary, and so of its signature:
#   Info.plist  macOS matches Local Network rules by the binary's UUID, which must differ per app ID
#   the engine  it runs with this app's permissions, so no other program may be able to change it
/usr/bin/xcrun swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 ${FLAGS[@]+"${FLAGS[@]}"} Sources/*.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$APP/Contents/Info.plist" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __engine -Xlinker engine/engine.py \
  -o "$APP/Contents/MacOS/MenuBarForSonos"
# Hardened runtime: no other program can load its code into this one and use its permissions
/usr/bin/codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" --identifier "$ID" "$APP"
/usr/bin/codesign --verify --strict "$APP"
echo "built $PWD/$APP"
[ "${1:-}" = "--install" ] || exit 0
DEST="/Applications/$NAME.app"   # not ~/Applications: macOS can hide the menu bar icon of apps run from there
/usr/bin/pkill -x MenuBarForSonos || true
for _ in 1 2 3 4 5 6 7 8 9 10; do /usr/bin/pgrep -x MenuBarForSonos >/dev/null || break; /bin/sleep 0.5; done
/bin/rm -rf "${DEST:?}"
/usr/bin/ditto "$APP" "$DEST"
/usr/bin/open "$DEST"
echo "installed $DEST"
