#!/bin/zsh
set -euo pipefail
SHIORI_RESOURCES="${0:A:h}"
SHIORI_OCR_ROOT="${SHIORI_OCR_ROOT:-$HOME/Library/Application Support/Shiori/OCR}"
export SHIORI_OCR_ROOT UV_NO_CACHE=1
export UV_PYTHON_INSTALL_DIR="$SHIORI_OCR_ROOT/python"
export PYTHONUNBUFFERED=1
SHIORI_UV="$SHIORI_RESOURCES/../Helpers/ShioriUV"
if [[ ! -x "$SHIORI_UV" ]]; then
  SHIORI_UV="${commands[uv]:-}"
fi
if [[ ! -x "$SHIORI_UV" ]]; then
  print -u2 '找不到安装工具，请重新下载完整的 Shiori 安装包。'
  exit 1
fi
mkdir -p "$SHIORI_OCR_ROOT"
# A failed dependency install or model download can leave every expected
# path present. Clear the marker only after the reader also passes inference.
verification="$SHIORI_OCR_ROOT/.reader-verification-failed"
touch "$verification"
SHIORI_CHILD=''
SHIORI_TEMP=''
cleanup_install() {
  if [[ -n "$SHIORI_CHILD" ]]; then kill -TERM "$SHIORI_CHILD" 2>/dev/null || true; fi
  if [[ -n "$SHIORI_TEMP" ]]; then rm -rf "$SHIORI_TEMP"; fi
}
trap cleanup_install EXIT
trap 'exit 1' TERM INT HUP
run_step() {
  "$@" &
  SHIORI_CHILD=$!
  wait "$SHIORI_CHILD"
  SHIORI_CHILD=''
}
print '{"message":"正在准备 Python 3.12…"}'
if [[ ! -x "$SHIORI_OCR_ROOT/venv/bin/python" ]]; then
  run_step "$SHIORI_UV" venv --python 3.12 "$SHIORI_OCR_ROOT/venv"
fi
print '{"message":"正在安装识字依赖…"}'
run_step "$SHIORI_UV" pip install --python "$SHIORI_OCR_ROOT/venv/bin/python" -r "$SHIORI_RESOURCES/ocr-requirements.txt"
# Only the comic_text_detector package from Mokuro is used. Keep it out of
# the venv's dependency graph so pip never pulls in a second OCR engine.
run_step "$SHIORI_UV" pip install --python "$SHIORI_OCR_ROOT/venv/bin/python" --no-deps --target "$SHIORI_OCR_ROOT/ctd-0.2.5" \
  'https://files.pythonhosted.org/packages/34/d4/4d3c6b38dd8e75ee96051bcdc5013ebb3dec4b72d3476e00864f3cc81bb6/mokuro-0.2.5-py3-none-any.whl#sha256=d4490fcc4ba2585f15400386192c553082ca7244c1614683413a7e835ab5e602'
print '{"message":"正在下载并校验识字与去字模型…"}'
setup="$SHIORI_RESOURCES/setup_ocr.py"
if [[ ! -f "$setup" ]]; then setup="$SHIORI_RESOURCES/../Scripts/setup_ocr.py"; fi
run_step "$SHIORI_OCR_ROOT/venv/bin/python" "$setup"

# SETUP_OCR.command can run before BUILD.command in a source checkout.
# A packaged install must always test its own signed reader.
print '{"message":"正在验证本地识字模型…"}'
reader="$SHIORI_RESOURCES/../Helpers/ShioriReader"
if [[ ! -x "$reader" && -f "$SHIORI_RESOURCES/../Helpers/ShioriReader.swift" ]]; then
  SHIORI_TEMP=$(mktemp -d "${TMPDIR:-/tmp}/shiori-verify.XXXXXX")
  reader="$SHIORI_TEMP/ShioriReader"
  run_step /usr/bin/xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx15.0 \
    "$SHIORI_RESOURCES/../Helpers/ShioriReader.swift" -framework CoreML -o "$reader"
fi
if [[ ! -x "$reader" ]]; then
  print -u2 '缺少识字助手，请重新下载完整的 Shiori 安装包。'
  exit 1
fi
run_step "$reader" "$SHIORI_OCR_ROOT/models/nar-small-81ff4f3" --verify
# Cold macOS library checks can otherwise consume most of the first page's
# timeout. A dependency that cannot actually load also needs repair.
print '{"message":"正在加载并验证文字检测组件，首次运行可能需要一两分钟…"}'
run_step "$SHIORI_OCR_ROOT/venv/bin/python" -B "$SHIORI_RESOURCES/ocr_worker.py" "$SHIORI_OCR_ROOT" --verify-detector
rm -f "$verification"
print '{"message":"本地识字模型已通过验证"}'
