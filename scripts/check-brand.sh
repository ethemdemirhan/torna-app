#!/bin/bash
# Usage: scripts/check-brand.sh [name] [App.app]
# Without a name: the current name may appear only in Config/Brand.xcconfig.
# With a name: that old name may not appear anywhere, including the built app.
# Documents are not checked: they describe the project, not the product.
set -uo pipefail
cd "$(dirname "$0")/.."
current=$(sed -n 's/^APP_DISPLAY_NAME = //p' Config/Brand.xcconfig)
name="${1:-$current}"
status=0
hits=$(git ls-files -co --exclude-standard -- App Service Modules Config scripts .github DropConverter.xcodeproj \
  | while IFS= read -r file; do
      [ -f "$file" ] || continue
      if grep -qiF -- "$name" <<<"$file"; then echo "$file (file name)"; fi
      if [ "$file" = Config/Brand.xcconfig ] && [ "$name" = "$current" ]; then continue; fi
      if grep -qiF -- "$name" "$file"; then echo "$file"; fi
    done)
[ -z "$hits" ] || { echo "FAIL: product name found in:"; echo "$hits"; status=1; }
if [ -n "${2:-}" ]; then
  if find "$2" | sed "s|^$(dirname "$2")/||" | grep -iF -- "$name"; then echo "FAIL: old name in bundle paths"; status=1; fi
  if grep -rliF -- "$name" "$2"; then echo "FAIL: old name in bundle content"; status=1; fi
fi
[ $status -eq 0 ] && echo "Brand check passed"
exit $status
