#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
OCR_ROOT="$HOME/Library/Application Support/Shiori/OCR"
LEGACY_ROOT="$HOME/Library/Application Support/KedaTranslate"
if [[ ! -e "${OCR_ROOT:h}" && -d "$LEGACY_ROOT" ]]; then
  mv "$LEGACY_ROOT" "${OCR_ROOT:h}"
fi
exec /bin/zsh Resources/install_ocr.sh
