# OhMyDive for macOS

Real-time macOS desktop Computer Use assistant powered by continuous 8 FPS `ScreenCaptureKit` perception, Accessibility (AX) grounding, streamed multi-action bursts with 4 local emergency brakes, on-device full-duplex voice (`Qwen3-ASR-1.7B` + `Qwen-Audio-3.1-Jev-Tiny` ONNX), a local MCP server (`http://127.0.0.1:18791/mcp`), and the shared [packages/LiveHarness](../../packages/LiveHarness) core.

## Layout

```text
apps/macos/
├── Package.swift               # SwiftPM manifest (DiveCore, SkyDive, DiveCoreTests; depends on ../../packages/LiveHarness)
├── Sources/
│   ├── DiveCore/               # ContextProjection, ScreenshotPolicy, BurstBrakeGuard, CoPilotGuard, StreamedPlanner, DeepSeekClient, MCPCore
│   └── SkyDive/                # Floating panel, overlay, MacPlatform/, Runtime/, MCP/, Voice/, ModelCredentials.swift
├── VoiceRuntime/               # Local Qwen3-ASR + Qwen-Audio-Jev ONNX voice pipeline
├── Tests/
│   ├── DiveCoreTests/          # Core unit tests
│   └── VoiceTests/             # Python voice runtime unit tests
├── Assets/                     # Brand logo & AppIcon.icns
├── fixtures/                   # AX dump fixtures for offline grounding tests
└── scripts/                    # package.sh, check-release.sh, check-voice.sh, setup-*, ohmydive-mcp.py, benchmarks
```

## Quick Start

All commands below run from `apps/macos/`:

```sh
# 1. Unit tests & release build
swift test
swift build -c release

# 2. Optional: Python voice runtime tests (requires configured voice venv)
./scripts/check-voice.sh

# 3. Run locally with API key from environment (or configure in macOS Keychain via Settings)
export DEEPSEEK_API_KEY="your-api-key"
swift run SkyDive

# 4. Build & sign dist/OhMyDive.app (after setting up native Omni ASR runtime)
./scripts/setup-omni-asr.sh
python3 ./scripts/setup-asr-model.py
python3 ./scripts/setup-jev-model.py
./scripts/package.sh
```

See [docs/README.md](../../docs/README.md) for deep dives on KV-cache context projection, action audit, and full-duplex voice.
