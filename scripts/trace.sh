#!/bin/bash
# Usage: scripts/trace.sh <traceId>
# Shows every step of one operation in time order. LOG_DIR overrides the log folder.
# macOS protects app folders: the terminal may need Full Disk Access in System Settings.
set -euo pipefail
cd "$(dirname "$0")/.."
trace="${1:-}"
[[ "$trace" =~ ^[0-9a-f]{32}$ ]] || { echo "error: a trace ID has 32 lowercase hex characters" >&2; exit 2; }
command -v jq >/dev/null || { echo "error: jq is required" >&2; exit 2; }
bundle=$(sed -n 's/^APP_BUNDLE_ID = //p' Config/Brand.xcconfig)
folder="${LOG_DIR:-$HOME/Library/Containers/$bundle/Data/Library/Logs/Events}"
[ -d "$folder" ] || { echo "error: log folder not found" >&2; exit 1; }
ls "$folder" >/dev/null 2>&1 || {
  echo "error: macOS blocked access to the app's log folder. Allow this terminal under" >&2
  echo "System Settings > Privacy & Security > Full Disk Access, or set LOG_DIR to a copy." >&2; exit 1; }
result=$(find "$folder" -name 'events-*.jsonl' -exec cat {} + | jq -Rrn --arg trace "$trace" '
  [inputs | fromjson? | select(.traceId == $trace)] | sort_by(.timestamp)[]
  | [ .timestamp[11:23], .level, (.jobId // "-"), .event, (.step // "-"), (.outcome // "-"),
      (if .durationMs == null then "-" else "\(.durationMs) ms" end), (.errorCode // "-"), .component ] | @tsv')
[ -n "$result" ] || { echo "No events found for this trace" >&2; exit 1; }
printf 'TIME\tLEVEL\tJOB\tEVENT\tSTEP\tOUTCOME\tDURATION\tERROR\tCOMPONENT\n%s\n' "$result" | column -t -s $'\t'
