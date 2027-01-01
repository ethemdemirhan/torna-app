#!/bin/bash
# Usage: scripts/verify-bundle.sh [path/to/App.app]
# Inspects the built product, not the source. Fails on anything not explicitly allowed.
# No grep -q in pipes: it exits early, and pipefail would then hide a finding.
set -uo pipefail
# The text of a binary is not valid UTF-8, and grep would silently skip such lines.
export LC_ALL=C
cd "$(dirname "$0")/.."
app="${1:-$(find .build/Release -maxdepth 1 -name '*.app' 2>/dev/null | head -1)}"
[ -d "$app" ] || { echo "error: app bundle not found" >&2; exit 2; }
failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }

check_code() { # label, bundle, allowed entitlements...
  local label="$1" bundle="$2"; shift 2
  codesign --verify --strict "$bundle" 2>/dev/null || fail "$label: signature is not valid"
  codesign -dv "$bundle" 2>&1 | grep -E 'flags=0x[0-9a-f]+\([a-z,-]*runtime' >/dev/null || fail "$label: Hardened Runtime is off"
  local plist; plist=$(mktemp)
  codesign -d --entitlements - --xml "$bundle" 2>/dev/null >"$plist"
  [ -s "$plist" ] || echo '<plist version="1.0"><dict/></plist>' >"$plist"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$plist" 2>/dev/null)" = true ] \
    || fail "$label: App Sandbox is off"
  local key allowed ok
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    ok=no
    for allowed in "$@"; do [ "$key" = "$allowed" ] && ok=yes; done
    [ "$ok" = yes ] || fail "$label: entitlement is not approved: $key"
  done < <(plutil -convert xml1 -o - "$plist" | sed -n 's/.*<key>\(.*\)<\/key>.*/\1/p')
  rm -f "$plist"
}

service="$app/Contents/XPCServices/ConversionService.xpc"
[ -d "$service" ] || fail "service: bundle is missing"
check_code app "$app" com.apple.security.app-sandbox \
  com.apple.security.files.user-selected.read-write com.apple.security.files.bookmarks.app-scope
check_code service "$service" com.apple.security.app-sandbox

executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
while IFS= read -r file; do
  relative="${file#"$app"/}"
  case "$relative" in
    "Contents/MacOS/$executable"|Contents/XPCServices/ConversionService.xpc/Contents/MacOS/ConversionService) ;;
    *) if [ -x "$file" ] || file -b "$file" | grep -E 'Mach-O|script' >/dev/null; then fail "unexpected executable: $relative"; fi ;;
  esac
done < <(find "$app" -type f)
while IFS= read -r link; do
  fail "unexpected symbolic link: ${link#"$app"/}"
done < <(find "$app" -type l)

for binary in "$app/Contents/MacOS/$executable" "$service/Contents/MacOS/ConversionService"; do
  # Without a developer team macOS would refuse a library of our own, and the service could not start.
  otool -L "$binary" | awk '/^\t/ {print $1}' \
    | grep -Ev '^(/System/Library/|/usr/lib/|@rpath/libswift)' >/dev/null && fail "binary links a library from outside the system"
  # The build machine's home folder would reveal a user name.
  traces=$(strings - "$binary" | grep -F "$HOME/" | sed "s#$HOME#~#g" | sort -u | head -5)
  [ -z "$traces" ] || fail "binary contains a local user path: $traces"
done

strings - "$app/Contents/MacOS/$executable" | grep -E 'LAME[0-9]|lame_init' >/dev/null && fail "app: only the service may use an engine"

if [ "$failures" -gt 0 ]; then echo "Bundle check failed: $failures problem(s)" >&2; exit 1; fi
echo "Bundle check passed"
