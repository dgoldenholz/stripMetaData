#!/bin/bash
# Builds "build/Strip MetaData.app". Needs only the Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")"

# Finder and iCloud add attributes to bundles in synced folders, and codesign
# rejects those. Assemble and sign in a temporary folder, then copy.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Strip MetaData.app"
mkdir -p build "$app/Contents/MacOS" "$app/Contents/Resources"

swiftc -O -parse-as-library -target arm64-apple-macos13.0 Sources/*.swift -o "$app/Contents/MacOS/StripMetaData" &
compile=$!
if [ ! -f build/AppIcon.icns ] || [ Resources/make_icon.swift -nt build/AppIcon.icns ]; then
  swift Resources/make_icon.swift "$work/AppIcon.iconset"
  iconutil -c icns "$work/AppIcon.iconset" -o build/AppIcon.icns
fi
wait "$compile"

cat Resources/Info.plist > "$app/Contents/Info.plist"
cat Resources/quack.wav > "$app/Contents/Resources/quack.wav"
cat build/AppIcon.icns > "$app/Contents/Resources/AppIcon.icns"
xattr -cr "$app"
# release.sh sets SIGN_IDENTITY. Without it the app is signed for this Mac only.
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
else
  codesign --force --options runtime --sign - "$app"
fi
codesign --verify --strict "$app"

if [ -n "${SIGNED_COPY:-}" ]; then ditto "$app" "$SIGNED_COPY"; fi
rm -rf "build/Strip MetaData.app"
ditto "$app" "build/Strip MetaData.app"
echo "Built build/Strip MetaData.app"
