#!/usr/bin/env bash
# Builds a Thread disk image whose window is a white pane: the app on the
# left, Applications on the right, and an arrow labeled "Drag here" between them.
#
# Usage: scripts/make-dmg.sh /path/Thread.app /path/Thread.dmg [volume name]
set -euo pipefail

APP_PATH="${1:?app path}"
DMG_PATH="${2:?dmg path}"
VOL_NAME="${3:-Thread}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BACKGROUND="$ROOT/assets/dmg-background.png"

[[ -d "$APP_PATH" ]] || { echo "!! App missing: $APP_PATH"; exit 1; }

echo "==> Drawing the disk image background"
swift "$ROOT/scripts/dmg-background.swift" "$BACKGROUND"

STAGE="$(mktemp -d)"
MOUNT="/Volumes/$VOL_NAME"
RW_DMG="$(mktemp -t thread-dmg).dmg"
cleanup() {
  hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  rm -rf "$STAGE" "$RW_DMG"
}
trap cleanup EXIT
hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true

cp -R "$APP_PATH" "$STAGE/Thread.app"
ln -s /Applications "$STAGE/Applications"
mkdir -p "$STAGE/.background"
cp "$BACKGROUND" "$STAGE/.background/background.png"
# Finder hides every name listed here, including the picture folder.
printf '%s\n' .background .fseventsd .Trashes .DS_Store .hidden > "$STAGE/.hidden"
/usr/bin/SetFile -a V "$STAGE/.background" "$STAGE/.hidden"

echo "==> Creating the disk image"
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGE" \
  -ov -format UDRW \
  "$RW_DMG" >/dev/null

hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen >/dev/null

# The background picture and the filesystem log are not part of the install.
printf '%s\n' .background .fseventsd .Trashes .DS_Store .hidden > "$MOUNT/.hidden"
chflags hidden "$MOUNT/.background" "$MOUNT/.fseventsd" "$MOUNT/.hidden" 2>/dev/null || true
/usr/bin/SetFile -a V "$MOUNT/.background" "$MOUNT/.fseventsd" "$MOUNT/.hidden" 2>/dev/null || true

# Finder will not style a volume it has not opened. The window size matches
# the background picture. Icon positions are the centers of the two icons.
osascript <<EOF
tell application "Finder"
  tell disk "$VOL_NAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {240, 100, 860, 560}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set background picture of viewOptions to file ".background:background.png"
    set position of item "Thread.app" of container window to {160, 280}
    set position of item "Applications" of container window to {460, 280}
    -- Finder on this system still draws the picture folder and its log.
    -- Park them outside the window so the pane stays the two icons.
    try
      set position of item ".background" of container window to {3000, 3000}
      set position of item ".fseventsd" of container window to {3200, 3000}
      set position of item ".hidden" of container window to {3400, 3000}
    end try
    close
    open
    update without registering applications
    delay 1
  end tell
end tell
EOF

chflags hidden "$MOUNT/.background" "$MOUNT/.fseventsd" "$MOUNT/.hidden" 2>/dev/null || true
/usr/bin/SetFile -a V "$MOUNT/.background" "$MOUNT/.fseventsd" "$MOUNT/.hidden" 2>/dev/null || true

sync
hdiutil detach "$MOUNT" >/dev/null
trap - EXIT
rm -rf "$STAGE"

echo "==> Compressing the disk image"
rm -f "$DMG_PATH"
hdiutil convert "$RW_DMG" -format UDZO -o "$DMG_PATH" >/dev/null
rm -f "$RW_DMG"

echo "   DMG: $DMG_PATH"
