#!/bin/bash
# Static analysis of the C code of the engines. The Swift code is checked by its compiler, where every warning is
# an error, and by scripts/lint.sh.
set -uo pipefail
cd "$(dirname "$0")/../Engines"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
clang=$(xcrun --sdk macosx --find clang); sdk=$(xcrun --sdk macosx --show-sdk-path); export clang sdk
one() {
  local flags=(-I "Sources/${1%%:*}"); [ "${1%%:*}" = Mp3Encoder ] && flags+=(-I Sources/Mp3Encoder/libmp3lame -I Sources/Mp3Encoder/include -DHAVE_CONFIG_H)
  # Two kinds of guesses are left out: uninitialized values, because tables are filled only for the channels that exist,
  # and array bounds. scripts/sanitize.sh measures both while the encoders run.
  "$clang" --analyze --analyzer-output text -Xclang -analyzer-config -Xclang aggressive-binary-operation-simplification=true \
    -Xclang -analyzer-checker -Xclang security,unix \
    -Xclang -analyzer-disable-checker -Xclang deadcode,core.uninitialized,core.UndefinedBinaryOperatorResult,core.CallAndMessage,security.ArrayBound -isysroot "$sdk" -w -DNDEBUG "${flags[@]}" "${1#*:}" 2>&1
}
export -f one
# Looked at by hand and harmless. The sources never change without a new checksum, so the lines stay the same.
known='lossless_common.h:103:37: .*ArrayBound|backward_references_enc.c:799:7: .*NullDereference|frame_enc.c:706:21: .*NullDereference|vbrquantize.c:1699:33: .*NullDereference'
found=$(for engine in WebPEncoder Mp3Encoder; do find "Sources/$engine" -name '*.c' | sed "s|^|$engine:|"; done \
  | xargs -n 1 -P 6 bash -c 'one "$0"' | grep -E 'warning:|error:' | grep -vE "$known" | sort -u)
[ -z "$found" ] || { echo "$found"; echo "FAIL: static analysis"; exit 1; }
echo "Static analysis passed"
