#!/bin/sh
# Usage: scripts/build.sh [Debug|Release]
# SIGN_ID overrides the signing identity. "-" means ad-hoc.
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
configuration="${1:-Debug}"
case "$configuration" in Debug|Release) ;; *) echo "error: use Debug or Release" >&2; exit 2 ;; esac
if [ -z "${SIGN_ID:-}" ]; then
  SIGN_ID=$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $2; exit}')
fi
# Debug builds only this Mac's architecture. Release is universal.
destination="platform=macOS"
[ "$configuration" = Release ] && destination="generic/platform=macOS"
output=".build/$configuration"
# A renamed app would otherwise leave the old bundle next to the new one.
rm -rf "$output"
log=$(mktemp)
trap 'rm -f "$log"' EXIT
if ! xcodebuild -project DropConverter.xcodeproj -scheme App -configuration "$configuration" \
  -destination "$destination" -derivedDataPath ".build/derived-$configuration" \
  CONFIGURATION_BUILD_DIR="$PWD/$output" CODE_SIGN_IDENTITY="${SIGN_ID:--}" build >"$log" 2>&1
then
  grep -E "error:|warning:" "$log" | grep -v appintentsmetadataprocessor | sort -u >&2 || true
  tail -25 "$log" | grep -v "Signing Identity" >&2
  exit 1
fi
# "Stale file" only says that outputs of an earlier name were left behind after a rename.
if grep -E "warning:" "$log" | grep -vE "appintentsmetadataprocessor|warning: Stale file" >&2; then
  echo "error: the build produced warnings" >&2
  exit 1
fi
find "$output" -maxdepth 1 -name '*.app'
