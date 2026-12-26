#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export VOICE_ROOT="${SKYDIVE_VOICE_ROOT:-$HOME/Code/Qwen-Audio-Jev}"
python="$VOICE_ROOT/.runtime/qwen3-tts/venv/bin/python"
mkdir -p .build/voice
PYTHONPATH="$PWD/VoiceRuntime" "$python" -B -m unittest discover -s Tests/VoiceTests -v
swiftc -swift-version 5 -parse-as-library Sources/SkyDive/Voice/Sound.swift Tests/VoiceTests/CheckAudio.swift -o .build/voice/check-audio
.build/voice/check-audio
if [[ "${1:-}" == "--models" ]]; then
    "$python" -B scripts/voice-chain.py
fi
