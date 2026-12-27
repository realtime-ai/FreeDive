# OhMyDive Documentation Index

- [Try OhMyDive on your Mac](getting-started.md) ([简体中文](getting-started.zh-CN.md)) — Setup steps and connecting other AI tools.
- [Technical Overview](technical-overview.md) ([简体中文](technical-overview.zh-CN.md)) — Modules, repository layout, engineering highlights and per-module commands.

## Cross-Platform Architecture & Server

- [Multi-Platform LiveHarness Architecture (Mac + iOS)](architecture/multi-platform-harness.md) — Shared `LiveHarness` contract, capability gating (`TaskPolicy` / `StepCapabilities`), local vs. server boundaries, and verification roadmap.
- [`sky-server` Architecture](architecture/sky-server.md) — Low-latency multi-turn foreground conversation + asynchronous crash-recoverable background task orchestration (SQLite WAL leases, fencing epochs, Pi agent isolation).
- [`sky-mqtt` Protocol Specification](architecture/sky-mqtt-protocol.md) — MQTT v5.0 + Golang dual-lane (`:rt` / `:media`) multimodal transport protocol (20ms audio, event-driven key/delta screen frames, Zstd AX tree, Class 0/1/2 business ACK).
- [Real-Time Interaction Architecture](architecture/interaction-architecture.md) — Early interaction architecture notes and execution loop observations.

## macOS Desktop Client (`apps/macos`)

- [KV-Cache-Friendly Context Governance](macos/context-kv-cache.md) — `ContextProjection` batch pruning, prefix-cache preservation, and HTTP 413 automatic image shrink.
- [Computer Use Action Audit](macos/computer-use-action-audit.md) — Cross-industry CUA action comparison and OhMyDive verification/grounding roadmap.
- [Full-Duplex Local Voice Pipeline](macos/duplex-voice.md) — On-device `Qwen3-ASR-1.7B` + `Qwen-Audio-3.1-Jev-Tiny` ONNX turn-taking and barge-in guide.
- [Control an iPhone from the Mac](macos/iphone-control.md) — Setup, manual input, tasks on the phone and what is not supported (in Chinese).
- [Development Plan](macos/development-plan.md) — Historical macOS milestones and engineering checklist.

## iOS Companion & ESP32 Hardware (`apps/ios`, `firmware/esp32-stopwatch`)

- [iOS 27+ Product, UI & Hardware Specification](ios/product-and-ui-spec.md) — App Store-compliant in-process `ScreenCaptureKit` architecture, Deep-Dive Liquid Glass UI, and BLE HID/GATT companion protocol.
- [Shared `LiveHarness` Package Guide](../packages/LiveHarness/README.md)
- [M5Stack StopWatch ESP32-S3 Firmware Guide](../firmware/esp32-stopwatch/README.md)
- [`sky-mqtt` Go Gateway & SDK Guide](../server/sky-mqtt/README.md)
- [`sky-server` Reference Probes](../server/sky-server/README.md)
