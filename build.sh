#!/bin/bash
# Builds Smart Room and packages it as build/Smart Room.app.
# With --install it also replaces the copy in /Applications and opens it.
# Any other arguments go to `swift build`.
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=0
ARGS=()
for arg in "$@"; do
    if [ "$arg" = "--install" ]; then INSTALL=1; else ARGS+=("$arg"); fi
done

swift build -c release ${ARGS[@]+"${ARGS[@]}"}

APP="build/Smart Room.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/SmartRoom" "$APP/Contents/MacOS/SmartRoom"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"

echo "Built: $APP"

if [ "$INSTALL" = 1 ]; then
    TARGET="/Applications/Smart Room.app"
    # A running copy is asked to quit first, so the new one starts with its settings saved.
    osascript -e 'tell application id "local.smartroom.app" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5; do
        pgrep -f "Smart Room.app/Contents/MacOS" >/dev/null || break
        sleep 1
    done
    rm -rf "$TARGET"
    ditto "$APP" "$TARGET"
    open "$TARGET"
    echo "Installed: $TARGET"
fi
