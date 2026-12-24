#!/bin/bash
# Usage: scripts/damage.sh [seconds per format] [format...]
# Damages valid files at random and gives them to the converters. Every format runs in its own process,
# so a crash is seen and does not stop the others.
set -uo pipefail
cd "$(dirname "$0")/../Modules"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
seconds="${1:-10}"; [ $# -gt 0 ] && shift
formats=("$@")
if [ ${#formats[@]} -eq 0 ]; then
  while IFS= read -r name; do formats+=("$name"); done < <(sed -n '/enum FileFormat/,/^}/p' Sources/Observability/Vocabulary.swift | sed -n 's/^ *case \([a-z0-9, ]*\)$/\1/p' | tr -d ' ' | tr ',' '\n')
fi
[ ${#formats[@]} -gt 0 ] || { echo "error: no formats found" >&2; exit 2; }
logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
swift build --build-tests --disable-xctest -Xswiftc -warnings-as-errors >"$logs/build" 2>&1 || { tail -20 "$logs/build"; exit 1; }
# `swift test` holds a lock, so several of them would only wait for each other. This is the program it starts.
helper="$(dirname "$(xcrun --find swift)")/../libexec/swift/pm/swiftpm-testing-helper"
# Older versions of Xcode put the tests of all modules into one bundle.
bundle="$(find -L .build/out/Products/Debug .build/debug \( -path '*ConvertersTests.xctest/Contents/MacOS/ConvertersTests' \
  -o -path '*PackageTests.xctest/Contents/MacOS/*PackageTests' \) 2>/dev/null | head -1)"
[ -x "$helper" ] && [ -x "$bundle" ] || { echo "error: test bundle not found" >&2; exit 2; }
platform="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
export DAMAGE_SECONDS="$seconds" logs helper bundle platform
one() {
  # Set here, because macOS removes these variables when it starts a shell.
  DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/usr/lib" DAMAGE_FORMAT="$1" "$helper" --test-bundle-path "$bundle" --filter damagedFilesEndWithACode "$bundle" --testing-library swift-testing >"$logs/$1" 2>&1 \
    && grep -q 'with 1 test in' "$logs/$1" && { echo "PASS $1"; return; }
  echo "FAIL $1"; grep -aE 'recorded an issue|Fatal|signal' "$logs/$1" | cut -c1-600 | head -5; [ -s "$logs/$1" ] && tail -2 "$logs/$1" | cut -c1-300; return 1
}
export -f one
# Half of the processor cores, because videos keep more than one busy.
jobs=$(($(sysctl -n hw.ncpu) / 2)); [ $jobs -ge 1 ] || jobs=1; [ $jobs -le 4 ] || jobs=4
printf '%s\n' "${formats[@]}" | xargs -n 1 -P "$jobs" bash -c 'one "$0"'
