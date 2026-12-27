#!/usr/bin/env bash
# Builds the experimental PocketJS dial image (ESP-IDF 6.x, Bun, Rust).
set -euo pipefail
cd "$(dirname "$0")"

FONT=app/fonts/NotoSansSC-Regular.otf
FONT_COMMIT=f8d157532fbfaeda587e826d4cd5b21a49186f7c
FONT_SHA256=faa6c9df652116dde789d351359f3d7e5d2285a2b2a1f04a2d7244df706d5ea9
SLOT_BYTES=$((0x4f0000)) # OTA1 on the StopWatch

[[ -f "${IDF_PATH:-}/export.sh" ]] || { echo "Set IDF_PATH to an ESP-IDF 6.x checkout." >&2; exit 1; }
command -v bun >/dev/null || { echo "Bun is required: https://bun.sh" >&2; exit 1; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
if [[ ! -f $FONT || $(sha256 "$FONT") != "$FONT_SHA256" ]]; then
  curl -fL --retry 3 -o "$FONT.part" \
    "https://github.com/notofonts/noto-cjk/raw/$FONT_COMMIT/Sans/SubsetOTF/SC/NotoSansSC-Regular.otf"
  [[ $(sha256 "$FONT.part") == "$FONT_SHA256" ]] || { echo "Font checksum mismatch." >&2; exit 1; }
  mv "$FONT.part" "$FONT"
fi
[[ "${1:-}" == --assets-only ]] && exit 0

bun install --frozen-lockfile
set +u # export.sh reads unset variables
# shellcheck disable=SC1091
. "$IDF_PATH/export.sh" >/dev/null
set -u
OUT=$PWD/.build/firmware
bun node_modules/@pocketjs/framework/tools/pocket.ts build --config app/pocket.host.config.ts --out "$OUT"

IMAGE=.build/ohmydive-dial-ota.bin
cp "$OUT/idf-build/ohmydive_dial.bin" "$IMAGE"
SIZE=$(wc -c <"$IMAGE")
((SIZE < SLOT_BYTES)) || { echo "Image is $SIZE bytes; the OTA slot holds $SLOT_BYTES." >&2; exit 1; }
echo "Ready: $IMAGE ($SIZE of $SLOT_BYTES bytes). Install it with scripts/device.py, see README.md."
