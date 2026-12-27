#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Run Scripts/build.sh macosx and Scripts/tests.sh first.
dir=.build/Xcode/Build/Products/Release
Scripts/check.sh -O -I "$dir" -I "$dir/include" "$dir/UpscaylEngine.o" \
  "$dir/libUpscaylNative-macos.a" -lc++ -lz -framework AppKit -framework Metal -framework QuartzCore \
  -framework IOKit -framework IOSurface -framework CoreVideo .build/libsmb.dylib \
  Tests/Dual.swift -o "$dir/dual-test"
"$dir/dual-test" real-esrgan-coreml/bench_input.png "$dir/UpscaylWorker.app/Contents/Resources" "$@"
