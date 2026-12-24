#!/bin/bash
# Usage: scripts/rename.sh "New Name" ["Tagline"]
# Changes only the display name and the tagline, which is empty when not given. The bundle identifier stays, so permissions and settings survive.
set -euo pipefail
cd "$(dirname "$0")/.."
new="${1:-}"; tagline="${2:-}"
# Characters with a meaning in xcconfig files or paths are not allowed.
if [ -z "$new" ] || [ "${#new}" -gt 40 ] || [[ "$new" =~ [/:\$\"\\\;=#\(\)] ]] || [[ "$new" =~ [[:cntrl:]] ]] \
  || [[ "$new" == .* ]] || [[ "$new" == " "* ]] || [[ "$new" == *" " ]]; then
  echo "error: use 1 to 40 characters, without / : \$ \" \\ ; = # ( )" >&2; exit 2
fi
if [ "${#tagline}" -gt 60 ] || [[ "$tagline" =~ [/:\$\"\\\;=#\(\)] ]] || [[ "$tagline" =~ [[:cntrl:]] ]]; then
  echo "error: the tagline has at most 60 characters, without / : \$ \" \\ ; = # ( )" >&2; exit 2
fi
file=Config/Brand.xcconfig
old=$(sed -n 's/^APP_DISPLAY_NAME = //p' "$file")
[ "$new" != "$old" ] || { echo "The name is already set"; exit 0; }
temporary=$(mktemp)
NEW="$new" TAGLINE="$tagline" awk '/^APP_DISPLAY_NAME = / {print "APP_DISPLAY_NAME = " ENVIRON["NEW"]; next}
  /^APP_TAGLINE =/ {print "APP_TAGLINE = " ENVIRON["TAGLINE"]; next} {print}' "$file" >"$temporary"
cat "$temporary" >"$file"; rm -f "$temporary"
echo "Renamed. Building and testing..."
scripts/test.sh
if ! grep -qiF -- "$old" <<<"$new"; then
  scripts/check-brand.sh "$old" "$(find .build/Release -maxdepth 1 -name '*.app')"
fi
