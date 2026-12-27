<p align="center">
  <img src="apps/macos/Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>Real-time Multi-Platform Computer Use Monorepo — macOS, iOS 27+, ESP32-S3 BLE HID Hardware &amp; MQTT v5.0 Realtime Gateway</strong>
</p>

<p align="center">
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

---

**OhMyDive** is a unified monorepo for low-latency, human–AI co-piloting across desktop, mobile, companion hardware, and real-time backend infrastructure. All Apple clients share a standalone Foundation-only Swift `LiveHarness` core while keeping OS perception, UI, and input safety strictly native.

## Modules at a Glance

| Module | Path | Stack | What It Does |
| --- | --- | --- | --- |
| **Shared Core** | [`packages/LiveHarness`](packages/LiveHarness/) | Swift 5.10+ / Foundation-only | Cross-platform agent harness (`TaskPolicy`, `StepCapabilities`, `MultiTurnSession`, `DualLoopState`, `ProgressBoard`, `ProgressWatchdog`, `DeviceActionExecuting`) shared by macOS and iOS |
| **macOS App** | [`apps/macos`](apps/macos/) | SwiftPM (macOS 14+) + Python/MLX | 8 FPS `ScreenCaptureKit` + AX grounding, streamed bursts with 4 local brakes, foreground co-pilot yielding, KV-cache pruning, on-device Qwen3-ASR + Jev-Tiny voice, local MCP HTTP server |
| **iOS Companion** | [`apps/ios`](apps/ios/) | Swift 6 / SwiftUI (iOS 27+) | App Store-compliant in-process `ScreenCaptureKit` (no BroadcastExtension), Deep-Dive Liquid Glass UI, Live Activity, shared `LiveHarness` bridge, CoreBluetooth ESP32 controller & Demo simulator |
| **ESP32 Firmware** | [`firmware/esp32-stopwatch`](firmware/esp32-stopwatch/) | ESP-IDF 5.5+ / C++20 / NimBLE | M5Stack StopWatch (ESP32-S3R8) driverless composite BLE HOGP HID (Touch `0x0D` + Keyboard + Consumer + Unicode `0x10` + Mouse) + GATT command service + physical A/B safety buttons |
| **Realtime Gateway** | [`server/sky-mqtt`](server/sky-mqtt/) | Go 1.23 / MQTT v5.0 / Protobuf | Dual-lane (`:rt` / `:media`) HoL-free gateway (`mochi-mqtt/v2`), 20ms audio jitter ring, event-driven Keyframe/Deltaframe compositor + PLI self-healing, Zstd AX store, Class 0/1/2 business ACK |
| **Orchestration Server** | [`server/sky-server`](server/sky-server/) | Architecture + Reference Probes | Low-latency multi-turn foreground conversation & crash-recoverable async long-task design (SQLite WAL leases, fencing epochs, Pi agent isolation probes) |
| **Interop Tests** | [`tests/apple-interop`](tests/apple-interop/) | Swift 6 Testing | Cross-package contract tests verifying `packages/LiveHarness` ↔ `apps/ios/Packages/OhMyDiveCore` |
| **Docs & Skills** | [`docs/`](docs/), [`skills/`](skills/) | Markdown | Unified architecture specs ([index](docs/README.md)) and WorkBuddy / MCP integration skill |

## Repository Structure

```text
OhMyDive/
├── Makefile                        # Unified test & build commands across all modules
├── packages/
│   └── LiveHarness/                # Standalone shared Swift core (macOS 14+ / iOS 17+)
├── apps/
│   ├── macos/                      # macOS Computer Use app, VoiceRuntime, DiveCoreTests, VoiceTests, packaging scripts
│   └── ios/                        # iOS 27+ Mobile Companion (App, WidgetExtension, OhMyDiveCore, OhMyDiveUI, XcodeGen)
├── firmware/
│   └── esp32-stopwatch/            # M5Stack StopWatch ESP32-S3R8 BLE HID + GATT firmware & host C++ tests
├── server/
│   ├── sky-mqtt/                   # Go 1.23 MQTT v5.0 multimodal gateway, dual-lane Go SDK & proto/protocol.proto
│   └── sky-server/                 # Async orchestration reference probes (SQLite WAL recovery & Pi isolation)
├── tests/
│   └── apple-interop/              # LiveHarness <-> OhMyDiveCore cross-platform contract suite
├── docs/
│   ├── README.md                   # Complete documentation index
│   ├── architecture/               # multi-platform-harness, sky-server, sky-mqtt-protocol, interaction-architecture
│   ├── macos/                      # context-kv-cache, computer-use-action-audit, duplex-voice, development-plan
│   └── ios/                        # product-and-ui-spec
├── scripts/
│   └── check-all.sh                # One-command full monorepo test runner
└── skills/
    └── workbuddy-ohmydive/         # External coding-agent MCP skill definition
```

## Key Highlights

- **Shared Capability & Safety Contract (`packages/LiveHarness`)** — Every observation recomputes `StepCapabilities` from `TaskPolicy` + `DeviceProfile` + live `ObservationEvidence`, guaranteeing read-only guide mode can never emit input, visual-only / peripheral surfaces execute single-step verified actions, and emergency stops drop all pending work immediately.
- **macOS Real-Time Co-Pilot (`apps/macos`)** — 8 FPS change-gated perception, on-demand screenshots + `VERIFY:` receipts, 5-step streamed bursts with 4 local emergency brakes (`BurstBrakeGuard`), polite human-input yield (`CoPilotGuard`), KV-cache hysteresis pruning (`ContextProjection`), pinned `ProgressBoard` + `ProgressWatchdog`, local Qwen3-ASR + Jev-Tiny voice, and a local MCP server (`http://127.0.0.1:18791/mcp`).
- **iOS 27+ & ESP32-S3 Hardware Loop (`apps/ios` + `firmware/esp32-stopwatch`)** — In-process `ScreenCaptureKit` screen awareness paired with an M5Stack StopWatch presenting standard composite BLE HID + custom GATT control (`ESP32WireProtocol`), physical Button B hard-stop, physical Button A high-risk approval, and disconnect zero-replay recovery.
- **Dual-Lane Multimodal Transport & Async Orchestration (`server/sky-mqtt` + `server/sky-server`)** — Separates 20ms audio & control/ACK (`:rt`) from event-driven Keyframe/Deltaframe screen & Zstd AX streams (`:media`) to eliminate TCP Head-of-Line blocking, paired with the `sky-server` architecture for crash-recoverable background tasks.

## Quick Start

### Verify the Entire Monorepo

```sh
# Run all Swift, iOS syntax, Apple Interop, ESP32 host C++, Go (-race), and Python probes
make check

# Include macOS release build
make check-all
```

### Run Individual Modules

```sh
# Shared LiveHarness Swift package
swift test --package-path packages/LiveHarness

# macOS app tests & launch (runtime API key via env var or Keychain — no keys embedded)
swift test --package-path apps/macos
export DEEPSEEK_API_KEY="your-api-key"
swift run --package-path apps/macos SkyDive

# iOS 27+ core tests, UI build, iOS syntax check, or native macOS SwiftUI preview
./apps/ios/scripts/check-all.sh
swift run --package-path apps/ios/Packages/OhMyDiveUI OhMyDivePreview

# ESP32 StopWatch host C++20 protocol tests (and ESP-IDF firmware build)
./firmware/esp32-stopwatch/scripts/test_host.sh

# Go MQTT v5.0 gateway tests & local demo
cd server/sky-mqtt && go test -race -v ./...
```

## License & Third-Party Notices

- First-party code is licensed under the [MIT License](LICENSE).
- Third-party components and assets (including `VoiceRuntime` under MIT, Bibata cursor assets in `apps/macos/Sources/SkyDive/BibataCursor.swift` under GPL-3.0, upstream M5Stack StopWatch build references, and Go module dependencies) are documented in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
