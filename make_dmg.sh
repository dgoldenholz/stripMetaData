#!/bin/bash
# Builds "build/Strip MetaData.dmg", an installer window with the app, an arrow and Applications.
# Finder arranges the window, so macOS may ask to let your terminal control Finder.
set -euo pipefail
cd "$(dirname "$0")"

work=$(mktemp -d)
volume=""
cleanup() {
  if [ -n "$volume" ]; then hdiutil detach "$volume" -force -quiet || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

# release.sh sets APP to its notarized copy. Without it, build one here.
app="${APP:-}"
if [ -z "$app" ]; then
  app="$work/Strip MetaData.app"
  SIGNED_COPY="$app" ./build.sh
fi

mkdir -p "$work/disk/.background"
ditto "$app" "$work/disk/Strip MetaData.app"
ln -s /Applications "$work/disk/Applications"
swift Resources/make_dmg_background.swift "$work"
tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" -out "$work/disk/.background/background.tiff" 2>/dev/null

hdiutil create -quiet -volname "Strip MetaData" -srcfolder "$work/disk" -fs HFS+ -format UDRW "$work/draft.dmg"
volume=$(hdiutil attach "$work/draft.dmg" -readwrite -noverify -noautoopen | sed -n 's/.*\(\/Volumes\/.*\)/\1/p')

osascript - "$volume" <<'SCRIPT'
on run argv
  set diskFolder to POSIX file (item 1 of argv) as alias
  set backgroundFile to POSIX file ((item 1 of argv) & "/.background/background.tiff") as alias
  tell application "Finder"
    open diskFolder
    set w to container window of diskFolder
    set current view of w to icon view
    set toolbar visible of w to false
    set statusbar visible of w to false
    set bounds of w to {200, 140, 760, 528} -- 560 x 360 plus the title bar
    set v to icon view options of w
    set arrangement of v to not arranged
    set icon size of v to 112
    set text size of v to 13
    set background picture of v to backgroundFile
    set position of item "Strip MetaData.app" of diskFolder to {140, 170}
    set position of item "Applications" of diskFolder to {420, 170}
    update diskFolder without registering applications
    delay 2
    close w
  end tell
end run
SCRIPT

# Finder writes the layout a moment after the window closes.
for _ in $(seq 20); do [ -s "$volume/.DS_Store" ] && break; sleep 0.5; done
[ -s "$volume/.DS_Store" ] || { echo "Finder did not save the window layout." >&2; exit 1; }
sync
rm -rf "$volume/.fseventsd"
for _ in $(seq 10); do hdiutil detach "$volume" -quiet && { volume=""; break; }; sleep 1; done
[ -z "$volume" ] || { echo "Could not eject the draft disk image." >&2; exit 1; }

mkdir -p build
hdiutil convert "$work/draft.dmg" -quiet -format UDZO -imagekey zlib-level=9 -ov -o "build/Strip MetaData.dmg"
echo "Built build/Strip MetaData.dmg"
