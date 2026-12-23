#!/bin/bash
# Makes an installer disk image that opens on other Macs without a security warning.
# Needs an Apple Developer Program membership. See "Sharing with other Macs" in README.md.
set -euo pipefail
cd "$(dirname "$0")"
profile="${NOTARY_PROFILE:-stripmetadata}"

identity=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
if [ -z "$identity" ]; then
  echo "No \"Developer ID Application\" certificate on this Mac. README.md explains how to get one." >&2
  exit 1
fi
if ! xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
  echo "No working notary login named \"$profile\". Run this once, with your own Apple ID and team ID:" >&2
  echo "  xcrun notarytool store-credentials $profile --apple-id YOU@EXAMPLE.COM --team-id TEAMID" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Strip MetaData.app"
SIGN_IDENTITY="$identity" SIGNED_COPY="$app" ./build.sh

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$profile" --wait | tee "$work/result.txt"
  grep -q "status: Accepted" "$work/result.txt" || { echo "Apple did not accept $1." >&2; exit 1; }
}

# The app gets its own approval, so it still opens offline once it leaves the disk image.
ditto -c -k --keepParent "$app" "$work/upload.zip"
notarize "$work/upload.zip"
xcrun stapler staple "$app"
spctl --assess --type execute --verbose "$app"

APP="$app" ./make_dmg.sh
dmg="$work/Strip MetaData.dmg"
mv "build/Strip MetaData.dmg" "$dmg"
codesign --timestamp --sign "$identity" "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
spctl --assess --type open --context context:primary-signature --verbose "$dmg"
mv "$dmg" build/
echo "Ready to share: build/Strip MetaData.dmg"
