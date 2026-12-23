#!/bin/bash
# Makes a zip that opens on other Macs without a security warning.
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

ditto -c -k --keepParent "$app" "$work/upload.zip"
xcrun notarytool submit "$work/upload.zip" --keychain-profile "$profile" --wait | tee "$work/result.txt"
grep -q "status: Accepted" "$work/result.txt" || { echo "Apple did not accept the app." >&2; exit 1; }

xcrun stapler staple "$app"
spctl --assess --type execute --verbose "$app"
ditto -c -k --keepParent "$app" "build/Strip MetaData.zip"
echo "Ready to share: build/Strip MetaData.zip"
