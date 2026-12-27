#!/bin/bash
# Runs unit tests and builds/signs dist/OhMyDive.app with no API keys required.
set -euo pipefail
cd "$(dirname "$0")/.."
unset DEEPSEEK_API_KEY
swift test
scripts/package.sh
codesign --verify --deep --strict dist/OhMyDive.app
test -s dist/OhMyDive.app/Contents/Resources/AppIcon.icns
test -x dist/OhMyDive.app/Contents/Helpers/qwen3_asr_server
if command -v cargo >/dev/null; then
    test -x dist/OhMyDive.app/Contents/Helpers/ohmydive-phone
    test -s dist/OhMyDive.app/Contents/Resources/Licenses/agent-mobile/LICENSE
fi
test -s dist/OhMyDive.app/Contents/Frameworks/libmlx.dylib
test -s dist/OhMyDive.app/Contents/Resources/mlx.metallib
test -L dist/OhMyDive.app/Contents/Frameworks/mlx.metallib
runtime=dist/OhMyDive.app/Contents/Resources/VoiceRuntime
for resource in native_host.py worker.py omni_asr.py jev_onnx.py hotwords.py skydive.py turn.json duplex_voice/session.py LICENSE; do
    test -s "$runtime/$resource"
done
test ! -d "$runtime/voices"
echo "Build, unit tests, and app bundle verification passed."
