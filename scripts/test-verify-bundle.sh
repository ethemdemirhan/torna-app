#!/bin/bash
# Proves that verify-bundle.sh rejects bad bundles, using altered ad-hoc copies of a good one.
set -uo pipefail
cd "$(dirname "$0")/.."
source_app="$1"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
failures=0
plist() { printf '<?xml version="1.0"?><plist version="1.0"><dict>%s</dict></plist>' "$1"; }
sandbox='<key>com.apple.security.app-sandbox</key><true/>'
plist "$sandbox" >"$work/good.plist"
plist "$sandbox<key>com.apple.security.network.client</key><true/>" >"$work/network.plist"
plist '' >"$work/none.plist"

expect() { # name, text expected in the output ("" means success)
  local output; output=$(scripts/verify-bundle.sh "$work/$1.app" 2>&1); local status=$?
  if [ -z "$2" ]; then [ $status -eq 0 ] && { echo "ok: $1"; return; }
  elif [ $status -ne 0 ] && grep -q "$2" <<<"$output"; then echo "ok: $1"; return; fi
  echo "FAIL: $1: $output" >&2; failures=$((failures + 1))
}
copy() { cp -R "$source_app" "$work/$1.app"; }
sign() { codesign --force --sign - "$@" 2>/dev/null; }
xpc=Contents/XPCServices/ConversionService.xpc

copy good; expect good ""
copy network; sign --options runtime --entitlements "$work/network.plist" "$work/network.app"
expect network "app: entitlement is not approved: com.apple.security.network.client"
copy service-network; sign --options runtime --entitlements "$work/network.plist" "$work/service-network.app/$xpc"
sign --options runtime --entitlements "$work/good.plist" "$work/service-network.app"
expect service-network "service: entitlement is not approved: com.apple.security.network.client"
copy no-sandbox; sign --options runtime --entitlements "$work/none.plist" "$work/no-sandbox.app"
expect no-sandbox "app: App Sandbox is off"
copy no-runtime; sign --entitlements "$work/good.plist" "$work/no-runtime.app"
expect no-runtime "app: Hardened Runtime is off"
copy extra; cp /usr/bin/true "$work/extra.app/Contents/Resources/helper"
sign --options runtime --entitlements "$work/good.plist" "$work/extra.app"
expect extra "unexpected executable"
copy library; mkdir -p "$work/library.app/$xpc/Contents/Frameworks"
cp "$work/library.app/$xpc/Contents/MacOS/ConversionService" "$work/library.app/$xpc/Contents/Frameworks/other"
sign --options runtime --entitlements "$work/good.plist" "$work/library.app/$xpc"
sign --options runtime --entitlements "$work/good.plist" "$work/library.app"
expect library "unexpected executable"
copy link; ln -s /etc/hosts "$work/link.app/Contents/Resources/link"
expect link "unexpected symbolic link"
copy tampered; echo x >>"$work/tampered.app/Contents/Resources/en.lproj/Localizable.strings"
expect tampered "app: signature is not valid"
# The path stands next to bytes that are not valid UTF-8, as it can in a real binary.
copy path; printf '\0\377\376%s/secret/file.swift\0' "$HOME" >>"$(find "$work/path.app/Contents/MacOS" -type f)"
LC_ALL=en_US.UTF-8 expect path "binary contains a local user path"
exit $((failures > 0))
