#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_RELEASE=0
RUN_VOICE=0

for arg in "$@"; do
  case "$arg" in
    --release) RUN_RELEASE=1 ;;
    --with-voice) RUN_VOICE=1 ;;
    -h|--help)
      echo "Usage: $0 [--release] [--with-voice]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "==> [1/7] Shared Swift package: packages/LiveHarness"
swift test --package-path "$ROOT/packages/LiveHarness"

echo "==> [2/7] macOS desktop package: apps/macos"
swift test --package-path "$ROOT/apps/macos"

if command -v cargo >/dev/null; then
  echo "==> [2b/7] iPhone touch helper: apps/macos/PhoneHelper"
  cargo test --locked --manifest-path "$ROOT/apps/macos/PhoneHelper/Cargo.toml"
else
  echo "==> [2b/7] Skipped iPhone touch helper: cargo not found"
fi

echo "==> [3/7] iOS 27+ companion packages & syntax: apps/ios"
"$ROOT/apps/ios/scripts/check-all.sh"

echo "==> [4/7] Cross-platform Apple interop contract: tests/apple-interop"
swift test --package-path "$ROOT/tests/apple-interop"

echo "==> [5/7] ESP32 StopWatch C++ host protocol tests: firmware/esp32-stopwatch"
"$ROOT/firmware/esp32-stopwatch/scripts/test_host.sh"

echo "==> [6/7] Go MQTT v5.0 gateway & SDK tests: server/sky-mqtt"
(cd "$ROOT/server/sky-mqtt" && go test -race ./...)

echo "==> [7/7] sky-server SQLite recovery probe: server/sky-server"
python3 "$ROOT/server/sky-server/probes/recovery-probe.py"

if [[ "$RUN_RELEASE" -eq 1 ]]; then
  echo "==> [Extra] macOS release build: apps/macos"
  swift build -c release --package-path "$ROOT/apps/macos"
fi

if [[ "$RUN_VOICE" -eq 1 ]]; then
  echo "==> [Extra] macOS Python voice tests: apps/macos"
  "$ROOT/apps/macos/scripts/check-voice.sh"
fi

echo "✅ All OhMyDive monorepo checks passed!"
