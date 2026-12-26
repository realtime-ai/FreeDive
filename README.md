<p align="center">
  <img src="Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>Real-time macOS Computer Use Assistant &amp; Cross-Platform Shared <code>LiveHarness</code> Core</strong>
</p>

<p align="center">
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

---

OhMyDive is a real-time desktop Computer Use agent designed for low-latency human–AI co-piloting. It combines continuous 8 FPS screen perception, Accessibility (AX) grounding, streamed multi-action bursts with local emergency brakes, on-device full-duplex voice input, a local MCP server for external coding agents, and a standalone Swift `LiveHarness` core shared across macOS and iOS.

## Highlights

- **8 FPS Perception & Change Gating (`ScreenChangeStream` + `ChangeGate`)**
  - Uses `ScreenCaptureKit` at 8 FPS with active-window smart cropping, multi-display auto-tracking, IOKit sleep assertion (`PowerAssertion`), and bounded exponential-backoff stream recovery (`CaptureRecoveryPolicy`).
- **Streamed Bursts + 4 Local Emergency Brakes (`StreamedPlanner` + `BurstBrakeGuard`)**
  - Executes the first streamed action immediately at Time-To-First-Action and chains up to 5 deterministic steps per turn, guarding every chained action (steps 2–5) with 4 hard brakes:
    1. Focus verification (blocks blind typing if focus is non-editable or unknown)
    2. Unexpected permission dialog / modal popup detection
    3. Foreground window steal protection
    4. Sensitive action isolation (send / post / delete / pay / chat-submit never piggybacks in a burst)
- **On-Demand Screenshots & Compound Verification (`ScreenshotPolicy` + `VerificationReceipt`)**
  - Skips full-screen images when safe (scriptable Step 1, verified `exit=0` + `VERIFY:` shell receipts, AX focused-field read-back, and identical frame-hash dedup) while automatically enforcing fresh visual frames on visual-only / no-control-tree surfaces, errors, popups, app switches, or explicit `screenshot` requests.
- **KV-Cache-Friendly Context Governance & Unlimited Long-Run Watchdog**
  - `ContextProjection` maintains a 32K working budget with 50% → 30% hysteresis batch pruning to preserve LLM prefix cache hits, plus automatic HTTP 413 image shrink.
  - Replaces rigid step ceilings with a pinned, never-pruned `ProgressBoard` and a two-tier `ProgressWatchdog` (auto strategy switch → graceful human hand-off) that catches oscillations, frozen UIs, and consecutive failures.
- **Foreground Human–AI Co-Pilot (`CoPilotGuard` + `TakeoverMonitor`)**
  - Synthetic mouse/keyboard events carry a private tag: physical mouse movement, clicks, scrolling, or keystrokes immediately release held inputs, cancel in-flight LLM streams, yield control to the user, and resume on a fresh frame once the user settles.
  - Double-`Esc` always hard-stops immediately; macOS Secure Event Input / password fields automatically pause injection.
- **Multi-Turn Conversation & Mid-Task Steering (`MultiTurnSession`)**
  - Send new instructions mid-run to immediately supersede in-flight inference while preserving executed facts and continuing from the live screen.
- **On-Device Full-Duplex Voice & Local MCP Server**
  - Local `Qwen3-ASR-1.7B` streaming speech recognition paired with `Qwen-Audio-3.1-Jev-Tiny` ONNX turn-taking detection (`VoiceRuntime/`).
  - Built-in local MCP HTTP endpoint (`http://127.0.0.1:18791/mcp`) so external coding/workspace agents can inspect and operate desktop apps closed-loop (`scripts/ohmydive-mcp.py`, `skills/workbuddy-ohmydive/SKILL.md`).

## Architecture & Repository Layout

```text
OhMyDive/
├── Packages/LiveHarness/       # Standalone Swift package (macOS 14+ / iOS 17+, Foundation-only)
│   ├── Sources/LiveHarness/    # TaskPolicy, StepCapabilities, DeviceActionExecuting, AgentAction,
│   │                           # MultiTurnSession, DualLoopCoordinator, ProgressBoard, ProgressWatchdog
│   └── Tests/LiveHarnessTests/
├── Sources/
│   ├── DiveCore/               # ContextProjection, ScreenshotPolicy, BurstBrakeGuard, CoPilotGuard,
│   │                           # SafetyPolicy, StreamedPlanner, DeepSeekClient, MCPCore, ComputerMemory
│   └── SkyDive/                # macOS app, floating panel, screen overlay, voice bridge
│       ├── MacPlatform/        # MacCaptureSession, MacActionExecutor, EngineConfig
│       ├── Runtime/            # PlannerTransport (warm HTTP/2 pool & instant cancellation)
│       ├── MCP/                # LocalHTTPServer & MCPBridge
│       └── ModelCredentials.swift  # Runtime env-var credential lookup (no embedded keys)
├── VoiceRuntime/               # Local Qwen3-ASR + Qwen-Audio-Jev ONNX voice pipeline
├── Tests/
│   ├── DiveCoreTests/          # Core unit tests
│   ├── VoiceTests/             # Python voice pipeline unit tests
│   └── AppleInterop/           # Opt-in cross-package contract test with OhMyDive-iOS
├── docs/                       # Architecture notes (KV-cache, action audit, duplex voice, etc.)
├── scripts/                    # Packaging, model setup, benchmarks, MCP bridge, verification scripts
└── skills/                     # WorkBuddy / MCP integration skill definitions
```

See [Packages/LiveHarness/README.md](Packages/LiveHarness/README.md) for the shared macOS / iOS harness contract and [docs/context-kv-cache.md](docs/context-kv-cache.md) / [docs/duplex.md](docs/duplex.md) for deep dives.

## Requirements & Quick Start

- **OS & Toolchain**: macOS 14+ with Swift 5.10 / Swift 6 toolchain (Apple Silicon recommended for local MLX ASR).
- **Permissions**: Screen Recording & Accessibility permissions for macOS desktop control (or Screen Recording only for Guide mode).

### 1. Run Tests & Build

```sh
# Main macOS package tests
swift test

# Shared cross-platform LiveHarness package tests
swift test --package-path Packages/LiveHarness

# Optional: Python voice runtime unit tests (uses configured voice venv)
scripts/check-voice.sh

# Optional: macOS/iOS interop contract test (requires sibling OhMyDive-iOS or OHMYDIVE_IOS_CORE_PATH)
swift test --package-path Tests/AppleInterop

# Release build
swift build -c release
```

### 2. Configure API Key at Runtime

No API keys are embedded in source code or release bundles. Provide your key via environment variable (or save it to macOS Keychain from the in-app settings panel):

```sh
export DEEPSEEK_API_KEY="your-api-key"
swift run SkyDive
```

### 3. Build & Package `OhMyDive.app`

```sh
# Optional: prepare on-device Qwen3-ASR & Jev-Tiny ONNX voice runtime
scripts/setup-omni-asr.sh
python3 scripts/setup-asr-model.py
python3 scripts/setup-jev-model.py

# Build and sign dist/OhMyDive.app (uses ad-hoc signing by default; override with OHMYDIVE_SIGN_IDENTITY)
scripts/package.sh
```

## License & Third-Party Notices

- Core project code is licensed under the [MIT License](LICENSE).
- Third-party components and assets (including `VoiceRuntime/LICENSE` under MIT and Bibata Modern Classic cursor assets in `Sources/SkyDive/BibataCursor.swift` under GPL-3.0) are documented in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
