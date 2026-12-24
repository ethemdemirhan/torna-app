#!/bin/bash
# Runs every check. Independent parts run at the same time, except on a computer with few processor cores.
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
names=(); pids=(); cores=$(sysctl -n hw.ncpu)
start() { local name="$1"; shift; "$@" >"$logs/$name" 2>&1 & names+=("$name"); pids+=($!); [ "$cores" -ge 6 ] || wait $!; }
# One module after the other. Older versions of Xcode would run all of them in one process, where they slow each other down.
unit() {
  cd Modules && swift build --build-tests -Xswiftc -warnings-as-errors || return 1
  local module failed=0 options=()
  # Many videos at once are too much for a small computer.
  [ "$cores" -ge 6 ] || options=(--no-parallel)
  for module in Tests/*/; do
    swift test --skip-build --disable-xctest -Xswiftc -warnings-as-errors ${options[@]+"${options[@]}"} --filter "^$(basename "$module")\\." || failed=1
  done
  return $failed
}
self_check() {
  local app executable; app=$(scripts/build.sh Debug | tail -1) && [ -d "$app" ] || return 1
  executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
  # Signed like a release. Without the Hardened Runtime macOS allows things here that fail in the published app.
  local code
  for code in "$app"/Contents/XPCServices/*.xpc/Contents/Frameworks/*.framework "$app"/Contents/XPCServices/*.xpc "$app"; do
    [ ! -d "$code" ] || codesign --force --sign - --options runtime --preserve-metadata=entitlements,identifier "$code" || return 1
  done
  "$app/Contents/MacOS/$executable" --self-check webm \
    <Modules/Tests/ConvertersTests/Samples/vp9.webm >"$logs/events-self-check.jsonl" & local pid=$!
  # The service has its own limit. This one covers a hang before it is reached.
  ( sleep 240; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 & local guard=$!
  wait "$pid"; local status=$?
  pkill -P "$guard" 2>/dev/null; kill "$guard" 2>/dev/null
  [ $status -eq 0 ] || { cat "$logs/events-self-check.jsonl"; return $status; }
  # The trace tool must show both jobs of the real run, each with its result.
  local trace; trace=$(sed -n 's/.*"operation.finished".*"traceId":"\([0-9a-f]*\)".*/\1/p' "$logs/events-self-check.jsonl" | head -1)
  LOG_DIR="$logs" scripts/trace.sh "$trace" >"$logs/trace.txt" || return 1
  grep -E 'job-01 +conversion.completed' "$logs/trace.txt" && grep -E 'job-02 +conversion.failed' "$logs/trace.txt"
}
release() {
  local app; app=$(scripts/build.sh Release | tail -1) && [ -d "$app" ] || return 1
  scripts/verify-bundle.sh "$app" && scripts/test-verify-bundle.sh "$app"
}
start source scripts/lint.sh
start brand scripts/check-brand.sh
start unit unit
start release release
start self-check self_check
status=0
for index in "${!pids[@]}"; do
  if wait "${pids[$index]}"; then echo "PASS ${names[$index]}"
  else echo "FAIL ${names[$index]}"; grep -aE -A3 'recorded an issue' "$logs/${names[$index]}"; tail -60 "$logs/${names[$index]}"; status=1; fi
done
grep -hE 'Test run with' "$logs/unit"
exit $status
