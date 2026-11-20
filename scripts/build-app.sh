#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Denote"
BUNDLE="$ROOT/dist/$APP_NAME.app"
CONTENTS="$BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"

cd "$ROOT"
swift build -c release

rm -rf "$BUNDLE"
mkdir -p "$MACOS" "$CONTENTS/Resources"
cp ".build/release/Denote" "$MACOS/Denote"
cp "Brand/Denote.icns" "$CONTENTS/Resources/Denote.icns"
# SwiftPM's release symlink selects the active build layout. An older
# architecture-specific directory can still exist with stale resources.
RESOURCE_BUNDLE="$ROOT/.build/release/Denote_Denote.bundle"
if [[ ! -d "$RESOURCE_BUNDLE" ]]; then
  echo "Current Denote resource bundle is missing: $RESOURCE_BUNDLE" >&2
  exit 1
fi
cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/"


cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>Denote</string>
  <key>CFBundleIdentifier</key>
  <string>local.denote</string>
  <key>CFBundleName</key>
  <string>Denote</string>
  <key>CFBundleDisplayName</key>
  <string>Denote</string>
  <key>CFBundleIconFile</key>
  <string>Denote</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Denote Note</string>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.json</string>
      </array>
    </dict>
  </array>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Denote uses the microphone to transcribe your voice into the current note.</string>
</dict>
</plist>
PLIST

echo "$BUNDLE"
