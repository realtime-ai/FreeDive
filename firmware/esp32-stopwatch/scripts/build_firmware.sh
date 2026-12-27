#!/bin/zsh
set -eu
cd "${0:A:h:h}"

python3 scripts/prepare_firmware.py

idf_root="${STOPWATCH_IDF_PATH:-${IDF_PATH:-}}"
if [[ -z "$idf_root" || ! -f "$idf_root/export.sh" ]]; then
  echo "Error: set IDF_PATH (or STOPWATCH_IDF_PATH) to your ESP-IDF 5.5+ installation directory." >&2
  exit 1
fi

if [[ -n "${STOPWATCH_IDF_PYTHON:-}" ]]; then
  export PATH="$STOPWATCH_IDF_PYTHON/bin:$PATH"
  export IDF_PYTHON_ENV_PATH="$STOPWATCH_IDF_PYTHON"
fi

source "$idf_root/export.sh"

cd .build/firmware-source
idf.py -B ../firmware-build build

echo "✅ Firmware ready: .build/firmware-build/StopWatch-UserDemo.bin"
