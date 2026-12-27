<p align="center">
  <img src="apps/macos/Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>实时多端 Computer Use 一体化仓库 —— macOS、iOS 27+、ESP32-S3 蓝牙硬件外设与 MQTT v5.0 实时网关</strong>
</p>

<p align="center">
  <a href="README.md">English</a> | 简体中文
</p>

---

**OhMyDive** 是面向低延迟人机协同（Human–AI Co-Pilot）的统一多端 Monorepo，覆盖 macOS 桌面端、iOS 27+ 手机伴侣端、ESP32-S3 蓝牙 HID 硬件外设、Go MQTT v5.0 多模态实时网关及 `sky-server` 异步任务编排设计。macOS 与 iOS 共同直连纯 Foundation 的共享 Swift 核心包 `packages/LiveHarness`，同时将各端感知、界面与安全护栏保持原生隔离。

## 模块总览

| 模块 | 目录 | 技术栈 | 核心职责 |
| --- | --- | --- | --- |
| **共享核心** | [`packages/LiveHarness`](packages/LiveHarness/) | Swift 5.10+ / 纯 Foundation | macOS 与 iOS 共同依赖的跨端核心（`TaskPolicy`、`StepCapabilities`、`MultiTurnSession`、`DualLoopState`、`ProgressBoard`、`ProgressWatchdog`、`DeviceActionExecuting`） |
| **macOS 桌面端** | [`apps/macos`](apps/macos/) | SwiftPM (macOS 14+) + Python/MLX | 8 FPS `ScreenCaptureKit` + AX 控件树定位、流式 5 步连发与 4 道本地急停、前台人机让权、KV-Cache 批量裁剪、本地 Qwen3-ASR + Jev-Tiny 双工语音、本地 MCP 服务 |
| **iOS 手机端** | [`apps/ios`](apps/ios/) | Swift 6 / SwiftUI (iOS 27+) | App Store 合规主进程 `ScreenCaptureKit`（无 BroadcastExtension）、深海玻璃 UI、灵动岛、直连 `LiveHarness`、CoreBluetooth ESP32 控制器与内置 Demo 模拟器 |
| **ESP32 固件** | [`firmware/esp32-stopwatch`](firmware/esp32-stopwatch/) | ESP-IDF 5.5+ / C++20 / NimBLE | M5Stack StopWatch（ESP32-S3R8）免 MFi 复合 BLE HID（多点触控 `0x0D` + 键盘 + 系统键 + Unicode `0x10` + 鼠标）+ GATT 指令服务 + 实体 A/B 安全键 |
| **实时网关** | [`server/sky-mqtt`](server/sky-mqtt/) | Go 1.23 / MQTT v5.0 / Protobuf | 双车道（`:rt` / `:media`）防队头阻塞网关（内嵌 `mochi-mqtt/v2`）、20ms 音频抖动环、事件驱动 Key/Delta 截帧合成 + PLI 自愈、Zstd AX 存储、Class 0/1/2 双层 ACK |
| **编排服务端** | [`server/sky-server`](server/sky-server/) | 架构设计 + 离线验证探针 | 低延迟多轮前台对话与可崩溃恢复异步长任务编排设计（SQLite WAL 租约/代次隔离 + Pi 实例隔离验证脚本） |
| **跨端契约测试** | [`tests/apple-interop`](tests/apple-interop/) | Swift 6 Testing | 验证 `packages/LiveHarness` ↔ `apps/ios/Packages/OhMyDiveCore` 跨端边界契约 |
| **文档与 Skill** | [`docs/`](docs/), [`skills/`](skills/) | Markdown | 统一架构/协议文档索引（[docs/README.md](docs/README.md)）与 WorkBuddy / MCP 集成 Skill |

## 仓库目录规划

```text
OhMyDive/
├── Makefile                        # 统一构建与全仓测试入口
├── packages/
│   └── LiveHarness/                # 独立跨平台 Swift 核心包（macOS 14+ / iOS 17+）
├── apps/
│   ├── macos/                      # macOS Computer Use 应用、VoiceRuntime、单测与打包脚本
│   └── ios/                        # iOS 27+ 手机端（App、WidgetExtension、OhMyDiveCore、OhMyDiveUI、project.yml）
├── firmware/
│   └── esp32-stopwatch/            # M5Stack StopWatch ESP32-S3R8 蓝牙 HID + GATT 固件与主机协议单测
├── server/
│   ├── sky-mqtt/                   # Go 1.23 MQTT v5.0 多模态网关、双车道 Go SDK 与 proto/protocol.proto
│   └── sky-server/                 # 异步编排离线探针（SQLite WAL 恢复与 Pi 隔离验证）
├── tests/
│   └── apple-interop/              # LiveHarness <-> OhMyDiveCore 跨端契约测试
├── docs/
│   ├── README.md                   # 文档总索引
│   ├── architecture/               # multi-platform-harness、sky-server、sky-mqtt-protocol、interaction-architecture
│   ├── macos/                      # context-kv-cache、computer-use-action-audit、duplex-voice、development-plan
│   └── ios/                        # product-and-ui-spec
├── scripts/
│   └── check-all.sh                # 一键跑通全仓多端验证脚本
└── skills/
    └── workbuddy-ohmydive/         # 外部 Agent 接入本地 MCP 的 Skill 定义
```

## 核心特性

- **统一能力收敛与安全契约（`packages/LiveHarness`）**：每次观察结合 `TaskPolicy` + `DeviceProfile` + `ObservationEvidence` 动态计算 `StepCapabilities`，确保指引模式零输入、纯视觉/外设模式严格单步核验、急停瞬间清零在途动作。
- **macOS 实时桌面副驾（`apps/macos`）**：8 FPS 变化门控感知、按需截屏与 `VERIFY:` 回执、流式 5 步连发 + 4 道本地急停护栏（`BurstBrakeGuard`）、人手介入礼貌让权（`CoPilotGuard`）、KV-Cache 批量滞回裁剪（`ContextProjection`）、置顶 `ProgressBoard` + `ProgressWatchdog`、本机 Qwen3-ASR + Jev-Tiny 双工语音及本地 MCP 服务（`http://127.0.0.1:18791/mcp`）。
- **iOS 27+ 与 ESP32-S3 软硬闭环（`apps/ios` + `firmware/esp32-stopwatch`）**：主进程 `ScreenCaptureKit` 实时看屏，搭配 M5Stack StopWatch 复合 BLE HID + 自定义 GATT 线协议（`ESP32WireProtocol`），支持实体 B 键物理急停、A 键高危确认与断连零重放恢复。
- **双车道多模态传输与异步编排（`server/sky-mqtt` + `server/sky-server`）**：通过 `:rt`（20ms 音频 + 控制/ACK）与 `:media`（事件驱动 Key/Delta 截帧 + Zstd AX）分离彻底消除 TCP 队头阻塞，配合 `sky-server` 架构实现断线/重启可恢复的后台长任务。

## 快速开始

### 一键验证全仓库

```sh
# 依次跑通 LiveHarness、macOS、iOS、Apple Interop、ESP32 C++ 协议、Go MQTT (-race) 与 sky-server 探针
make check

# 额外包含 macOS Release 构建
make check-all
```

### 按模块单独运行

```sh
# 1. 共享 LiveHarness 核心包测试
swift test --package-path packages/LiveHarness

# 2. macOS 桌面端测试与启动（密钥从环境变量或钥匙串读取，源码不内嵌任何密钥）
swift test --package-path apps/macos
export DEEPSEEK_API_KEY="your-api-key"
swift run --package-path apps/macos SkyDive

# 3. iOS 27+ 核心单测、UI 编译、iOS 语法检查与 macOS 原生 SwiftUI 预览
./apps/ios/scripts/check-all.sh
swift run --package-path apps/ios/Packages/OhMyDiveUI OhMyDivePreview

# 4. ESP32 StopWatch 主机 C++20 协议单元测试
./firmware/esp32-stopwatch/scripts/test_host.sh

# 5. Go MQTT v5.0 网关单测与端到端并发测试
cd server/sky-mqtt && go test -race -v ./...
```

## 开源协议与第三方声明

- 本项目自研代码采用 [MIT License](LICENSE) 开源。
- 仓库内包含或引用的第三方组件与资源（如 `apps/macos/VoiceRuntime/` 的 MIT 语音组件、`apps/macos/Sources/SkyDive/BibataCursor.swift` 的 GPL-3.0 光标资源、M5Stack StopWatch 上游构建引用及 Go 依赖）均已在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 中明确标注。
