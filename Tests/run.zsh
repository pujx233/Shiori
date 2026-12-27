#!/bin/zsh
# Offline only. Reuse one testable module, run each suite in a fresh process.
set -euo pipefail
cd "${0:A:h:h}"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/shiori-tests.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
python="${SHIORI_TEST_PYTHON:-$HOME/Library/Application Support/Shiori/OCR/venv/bin/python}"
app="${SHIORI_TEST_APP:-$PWD/build/Shiori.app}"
export SHIORI_TEST_PYTHON="$python"
opts=(-swift-version 5 -Onone -parse-as-library -target arm64-apple-macosx14.0)
sources=(Sources/*.swift)
sources=("${(@)sources:#Sources/main.swift}")
sources=("${(@)sources:#Sources/VisionHelperMain.swift}")
xcrun swiftc $opts -whole-module-optimization -enable-testing -module-name ShioriTestApp \
  -emit-module -emit-module-path "$scratch/ShioriTestApp.swiftmodule" -c $sources -o "$scratch/app.o"
for test in Tests/*Tests.swift; do
  name="${test:t:r}"
  print "== $name =="
  { print '@testable import ShioriTestApp'; cat "$test"; } > "$scratch/$name.swift"
  xcrun swiftc $opts -I "$scratch" "$scratch/$name.swift" "$scratch/app.o" -framework AppKit \
    -framework ScreenCaptureKit -framework CryptoKit -framework Carbon -o "$scratch/$name"
  "$scratch/$name"
done
for suite in Tests/ocr_masks.py Tests/*Tests.py; do
  print "== $suite =="
  "$python" -B "$suite"
done
Tests/run_controller_regression.zsh
if [[ -x "$app/Contents/MacOS/Shiori" ]]; then
  print "== App self-test ($app) =="
  "$app/Contents/MacOS/Shiori" --self-test
fi
