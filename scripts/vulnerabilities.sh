#!/bin/bash
# Asks the public database osv.dev about the two engines. Runs in CI only, because it needs a network.
# Only the names and versions of public libraries are sent.
set -euo pipefail
cd "$(dirname "$0")/.."
count() { # name, version
  curl -fsS --max-time 30 --retry 3 -d "{\"version\":\"$2\",\"package\":{\"name\":\"$1\",\"ecosystem\":\"Debian\"}}" https://api.osv.dev/v1/query \
    | /usr/bin/python3 -I -c 'import json, sys; print(" ".join(v["id"] for v in json.load(sys.stdin).get("vulns", [])))'
}
# An old version with a famous hole has to be found. Otherwise an empty answer would mean nothing.
[[ "$(count libwebp 1.2.4-0.2)" == *CVE-2023-4863* ]] || { echo "error: the database does not answer as expected" >&2; exit 2; }
status=0
while IFS=$'\t' read -r name version; do
  found=$(count "$name" "$version-1")
  if [ -z "$found" ]; then echo "PASS $name $version"; else echo "FAIL $name $version: $found"; status=1; fi
done < <(scripts/sbom.sh | /usr/bin/python3 -I -c 'import json, sys
for part in json.load(sys.stdin)["components"]: print(part["name"], part["version"], sep="\t")')
exit $status
