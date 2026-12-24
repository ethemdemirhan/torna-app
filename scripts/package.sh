#!/bin/bash
# Usage: scripts/package.sh
# Builds, checks and packs a release into dist/: disk image, SBOM and checksums. Publishes nothing.
# For other Macs set SIGN_ID to a "Developer ID Application" identity and NOTARY_PROFILE to a profile that was
# stored with `xcrun notarytool store-credentials`. See docs/release.md. Without them the result is only for this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [ -n "${NOTARY_PROFILE:-}" ] && ! security find-identity -v -p codesigning | grep -F "${SIGN_ID:-none}" | grep -q 'Developer ID Application'; then
  echo "error: notarization needs SIGN_ID with a Developer ID Application identity" >&2; exit 2
fi
app=$(scripts/build.sh Release | tail -1)
scripts/verify-bundle.sh "$app"
name=$(basename "$app" .app); version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
base="$name-$version"; image="dist/$base.dmg"
mkdir -p dist; rm -f "$image" "dist/$base.sbom.json" "dist/$base.sha256"
folder=$(mktemp -d); trap 'rm -rf "$folder"' EXIT
if [ -n "${NOTARY_PROFILE:-}" ]; then
  ditto -c -k --keepParent "$app" "$folder/app.zip"
  xcrun notarytool submit "$folder/app.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"; rm "$folder/app.zip"
fi
ditto "$app" "$folder/$name.app"; ln -s /Applications "$folder/Applications"
hdiutil create -quiet -volname "$name" -srcfolder "$folder" -format UDZO "$image"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  codesign --sign "$SIGN_ID" --timestamp "$image"
  xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$image"
  spctl --assess --type open --context context:primary-signature "$image"
fi
scripts/sbom.sh >"dist/$base.sbom.json"
(cd dist && shasum -a 256 "$base.dmg" "$base.sbom.json" >"$base.sha256")
[ -n "${NOTARY_PROFILE:-}" ] || echo "note: not notarized, macOS will refuse it on other Macs"
echo "$image"
