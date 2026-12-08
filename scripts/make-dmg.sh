#!/usr/bin/env bash
# Build a drag-to-install DMG: Metcatty.app on the left, an Applications
# shortcut on the right, and an arrow background (scripts/dmg-background.swift).
#   scripts/make-dmg.sh <path/to/Metcatty.app> <out.dmg> [volume-name]
# The Finder layout step needs a GUI session (macOS desktop or hosted CI runner);
# if it fails the DMG is still produced, just without the custom layout.
set -euo pipefail

cd "$(dirname "$0")/.."
APP="${1:?usage: make-dmg.sh <app> <out.dmg> [volume-name]}"
OUT="${2:?usage: make-dmg.sh <app> <out.dmg> [volume-name]}"
VOLNAME="${3:-Metcatty}"
APP_NAME="$(basename "$APP")"
[ -d "$APP" ] || { echo "✖ app not found: $APP"; exit 1; }

MOUNT="/Volumes/$VOLNAME"
[ -e "$MOUNT" ] && { echo "✖ $MOUNT already exists — eject it first"; exit 1; }

WORK="$(mktemp -d)"
STAGE="$WORK/stage"
RW_DMG="$WORK/rw.dmg"
mkdir -p "$STAGE/.background" "$(dirname "$OUT")"

echo "▸ staging"
ditto "$APP" "$STAGE/$APP_NAME"
ln -s /Applications "$STAGE/Applications"

echo "▸ background"
swift scripts/dmg-background.swift "$WORK/bg.png" 1
swift scripts/dmg-background.swift "$WORK/bg@2x.png" 2
tiffutil -cathidpicheck "$WORK/bg.png" "$WORK/bg@2x.png" -out "$STAGE/.background/background.tiff"

if [ -f "$APP/Contents/Resources/AppIcon.icns" ]; then
  cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"
fi

# hdiutil sometimes fails with "Resource busy" on hosted runners — retry.
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" && return 0
    echo "  retry $i: $*"; sleep 5
  done
  return 1
}

SIZE_MB=$(( $(du -sm "$STAGE" | cut -f1) + 40 ))
echo "▸ hdiutil create (rw, ${SIZE_MB} MB)"
retry hdiutil create -srcfolder "$STAGE" -volname "$VOLNAME" -fs HFS+ \
  -format UDRW -size "${SIZE_MB}m" -ov "$RW_DMG" >/dev/null

echo "▸ attach $MOUNT"
retry hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen -mountpoint "$MOUNT" >/dev/null

# Custom volume icon (best effort; SetFile ships with Xcode)
if [ -f "$MOUNT/.VolumeIcon.icns" ] && command -v SetFile >/dev/null 2>&1; then
  SetFile -a C "$MOUNT" || true
fi

echo "▸ Finder layout"
if osascript <<APPLESCRIPT
with timeout of 120 seconds
  tell application "Finder"
    tell disk "$VOLNAME"
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 120, 840, 548}
      set viewOptions to the icon view options of container window
      set arrangement of viewOptions to not arranged
      set icon size of viewOptions to 128
      set text size of viewOptions to 13
      set background picture of viewOptions to file ".background:background.tiff"
      set position of item "$APP_NAME" of container window to {160, 190}
      set position of item "Applications" of container window to {480, 190}
      close
      open
      update without registering applications
      delay 2
      close
    end tell
  end tell
end timeout
APPLESCRIPT
then
  echo "  layout applied"
else
  echo "::warning::Finder layout failed; DMG will use the default window layout"
fi

# Make sure Finder has flushed .DS_Store before detaching.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -f "$MOUNT/.DS_Store" ] && break
  sleep 1
done
chmod -Rf go-w "$MOUNT" || true
sync

echo "▸ detach"
retry hdiutil detach "$MOUNT" -quiet || hdiutil detach "$MOUNT" -force

echo "▸ compress → $OUT"
rm -f "$OUT"
retry hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUT" >/dev/null
hdiutil verify "$OUT" >/dev/null
rm -rf "$WORK"
echo "✔ $OUT ($(du -h "$OUT" | cut -f1))"
