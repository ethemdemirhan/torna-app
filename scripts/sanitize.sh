#!/bin/bash
# Runs the encoders with checks for wrong memory access. Uses a build folder of its own.
set -euo pipefail
cd "$(dirname "$0")/../Modules"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# The package manager forgets the library of the checker when it links the MP3 encoder.
runtime="$(dirname "$(find "$(xcrun --sdk macosx clang -print-resource-dir)" -name libclang_rt.asan_osx_dynamic.dylib)")"
swift test --disable-xctest --scratch-path .build/sanitize --sanitize address \
  -Xlinker "$runtime/libclang_rt.asan_osx_dynamic.dylib" -Xlinker -rpath -Xlinker "$runtime" \
  --filter "${1:-ConversionQualityTests|SoundQualityTests|opacitySurvivesInWebP|everyRateWorks}"
