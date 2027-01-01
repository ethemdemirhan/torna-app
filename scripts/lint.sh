#!/bin/bash
# Source rules from CONTRIBUTING.md that the compiler does not enforce.
set -uo pipefail
cd "$(dirname "$0")/.."
failures=0
deny() { # description, regex, paths...
  local description="$1" pattern="$2" hits; shift 2
  hits=$(grep -rnE --include='*.swift' "$pattern" "$@" | grep -vE '^[^:]+:[0-9]+: *//')
  [ -z "$hits" ] || { echo "FAIL: $description"; echo "$hits"; failures=$((failures + 1)); }
}
code=(App Service Modules/Sources)
deny "print and NSLog are forbidden" '(^|[^A-Za-z_.])(print|debugPrint|dump|NSLog)\(' "${code[@]}"
deny "try! and as! are forbidden" '(try|as)!' "${code[@]}"
# In a POSIX bracket expression "]" must come first, a backslash does not escape it. The samples prove that the rule works.
unwrap='[]A-Za-z0-9_)]!([].,;:)}[ ]|$)'
[ "$(printf '%s\n' 'b = c!' 'a[0]!.x' 'f()!' 'h![0]' 'if !x { }' 'j != k' | grep -cE "$unwrap")" = 4 ] \
  || { echo "FAIL: the rule for force unwraps does not work"; failures=$((failures + 1)); }
deny "force unwrap is forbidden" "$unwrap" "${code[@]}"
deny "empty catch is forbidden" 'catch[^{]*\{ *\}' "${code[@]}"
deny "try? must state how the loss is reported" 'try\?.*$' App Service Modules/Sources/{Core,FileSecurity,ServiceBridge,Converters,Localization}
deny "launching processes is forbidden" '(^|[^A-Za-z])(Process\(|NSTask|posix_spawn|system\(|popen\()' "${code[@]}"
deny "networking is forbidden" 'URLSession|import Network|NWConnection|CFNetwork|WKWebView|import WebKit' "${code[@]}"
deny "only Observability may use system logging" 'Logger\(|os_log|OSLog' App Service Modules/Sources/{Core,FileSecurity,ServiceBridge,Converters,Localization}
deny "raw error text must not be used" 'localizedDescription' "${code[@]}"
deny "only the converters may use the engines" 'import (WebPEncoder|Mp3Encoder)' App Service Modules/Sources/{Core,FileSecurity,ServiceBridge,ToolPlan,Observability,Localization,Clipboard,Wheel}
deny "unsafe pointers belong in FileSecurity or Converters" 'withUnsafe|Unsafe[A-Z]' App Service Modules/Sources/{Core,Observability,ServiceBridge,Localization}
deny "tests must not be disabled" '\.disabled\(|XCTSkip|withKnownIssue' Modules/Tests

# Third-party code needs approval first.
[ "$(grep -h '\.package(' Modules/Package.swift Engines/Package.swift)" = '    dependencies: [.package(path: "../Engines")],' ] \
  && ! grep -rq 'XCRemoteSwiftPackageReference' DropConverter.xcodeproj && [ ! -e Modules/Package.resolved ] \
  || { echo "FAIL: third-party dependency found"; failures=$((failures + 1)); }
# Approved engines: no file may change, and none may be added.
own='config.h|module.modulemap|WebPEncoder.h'
( cd Engines && shasum -a 256 --check --quiet --strict SHA256SUMS >&2 \
  && [ "$(find Sources -type f | grep -vE "/($own)$" | LC_ALL=C sort)" = "$(cut -c67- SHA256SUMS)" ] ) \
  || { echo "FAIL: source of an engine does not match SHA256SUMS"; failures=$((failures + 1)); }
# Every CI action must be pinned to a full commit SHA.
if grep -rhE '^ *(- )?uses:' .github/workflows | grep -vE '@[0-9a-f]{40}( |$)'; then
  echo "FAIL: CI action is not pinned"; failures=$((failures + 1)); fi
# Secrets, in tracked and new files.
if git ls-files -co --exclude-standard -z | xargs -0 grep -nIE \
  'BEGIN [A-Z ]*PRIVATE KEY|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{36}|xox[baprs]-[A-Za-z0-9-]{10,}|(password|secret|api_?key) *[=:] *"[^"]{8,}"' -- ; then
  echo "FAIL: possible secret found"; failures=$((failures + 1)); fi
[ "$failures" -eq 0 ] && echo "Source check passed"
exit $((failures > 0))
