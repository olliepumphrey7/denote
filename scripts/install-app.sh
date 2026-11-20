#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Denote"
SOURCE_APP="$ROOT/dist/$APP_NAME.app"
if [[ -w "/Applications" ]]; then
  TARGET_DIR="/Applications"
else
  TARGET_DIR="$HOME/Applications"
fi
TARGET_APP="$TARGET_DIR/$APP_NAME.app"

"$ROOT/scripts/build-app.sh"

mkdir -p "$TARGET_DIR"
rm -rf "$TARGET_APP"
cp -R "$SOURCE_APP" "$TARGET_APP"
rm -rf "$SOURCE_APP"

# dist/Denote.app uses the same bundle id as the installed app. Leaving it
# registered makes Launch Services and Spotlight offer several copies of Denote.
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREGISTER" -u "$SOURCE_APP" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$TARGET_APP"

echo "$TARGET_APP"
