<p align="center">
  <img src="Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>macOS 实时桌面 Computer Use 助手 &amp; 跨端共享 <code>LiveHarness</code> 核心</strong>
</p>

<p align="center">
  <a href="README.md">English</a> | 简体中文
</p>

---

OhMyDive 是一个面向低延迟人机共驾的实时桌面 Computer Use 助手。它结合 8 FPS 实时屏幕感知、系统无障碍树（AX）精准定位、流式连发与本地四道急刹车、端侧全双工语音输入、面向外部 Agent 的本地 MCP 服务，以及可供 macOS 与 iOS 共用的独立 Swift `LiveHarness` 决策核心。

## 核心能力

- **8 FPS 实时感知 + 显著变化门控（`ScreenChangeStream` + `ChangeGate`）**
  - 基于 `ScreenCaptureKit` 以 8 FPS 监测目标窗口或自动跟随多屏，支持前台窗口智能裁剪、系统防休眠（`PowerAssertion`）及采集流异常指数退避自愈（`CaptureRecoveryPolicy`）。
- **流式连发 + 本地四道“急刹车”（`StreamedPlanner` + `BurstBrakeGuard`）**
  - 大模型边输出边执行，单轮最多连发 5 步，第 2–5 步前逐一经过四道本地硬拦截：
    1. **焦点验证**：盲打输入前若焦点不可编辑或未知，立刻急刹车；
    2. **突发弹窗拦截**：检测到系统权限框或新弹出的模态对话框立刻停；
    3. **前台抢窗防护**：前台窗口意外切换为其他应用时立刻停；
    4. **敏感动作隔离**：发送、发布、删除、支付、聊天回车等不可逆动作禁止搭连发便车，必须停下看最新画面后单独执行。
- **按需截图与复合验收（`ScreenshotPolicy` + `VerificationReceipt`）**
  - 纯文件/脚本任务首步免整屏图，命令执行成功返回 `exit=0` + `VERIFY:` 回执或输入框读回一致时免拍整屏，画面指纹相同自动去重；遇到无控件树界面、报错、弹窗、切换应用或模型主动请求 `screenshot` 时强制补图验收。
- **KV-Cache 友好的上下文裁剪 & 无限长任务看门狗**
  - `ContextProjection` 采用 32K 工作记忆与 50% → 30% 滞回批量清理，最大化前缀缓存命中率，并配备 HTTP 413 自动缩图重试。
  - 取消僵硬的总步数上限，通过永不裁剪的置顶进度板（`ProgressBoard`）和两级进展看门狗（`ProgressWatchdog`：自动换策略 → 优雅暂停求助），精准识别来回打转、假动停滞和连续失败。
- **前台人机共驾（`CoPilotGuard` + `TakeoverMonitor`）**
  - 合成键鼠事件自带私有标记：用户一动鼠标、点击、滚动或敲键盘，AI 立刻松开已按住的键鼠、作废在途推理并礼让，待用户停手后按最新画面继续。
  - 连按两次 `Esc` 随时硬急停；检测到 macOS 安全密码输入或密码框时自动暂停注入。
- **多轮连续对话与中途改口（`MultiTurnSession`）**
  - 执行途中直接发送新指令即可立刻打断旧推理、保留已执行事实并基于当前屏幕继续推进。
- **端侧本地语音 & 本地 MCP 桌面底座**
  - 支持本机 `Qwen3-ASR-1.7B` 流式识别与 `Qwen-Audio-3.1-Jev-Tiny` ONNX 语音判停（见 `VoiceRuntime/`）。
  - 内置本地 MCP HTTP 服务（默认 `http://127.0.0.1:18791/mcp`），可接入外部编程/办公 Agent 闭环操作桌面应用（见 `scripts/ohmydive-mcp.py` 与 `skills/workbuddy-ohmydive/SKILL.md`）。

## 模块与目录结构

```text
OhMyDive/
├── Packages/LiveHarness/       # macOS 14+ / iOS 17+ 共用独立 Swift 包（仅依赖 Foundation）
│   ├── Sources/LiveHarness/    # TaskPolicy、StepCapabilities、DeviceActionExecuting、AgentAction、
│   │                           # MultiTurnSession、DualLoopCoordinator、ProgressBoard、ProgressWatchdog
│   └── Tests/LiveHarnessTests/
├── Sources/
│   ├── DiveCore/               # ContextProjection、ScreenshotPolicy、BurstBrakeGuard、CoPilotGuard、
│   │                           # SafetyPolicy、StreamedPlanner、DeepSeekClient、MCPCore、ComputerMemory
│   └── SkyDive/                # macOS 原生应用、悬浮面板、屏幕叠加层、语音桥接
│       ├── MacPlatform/        # MacCaptureSession（采集与断流重建）、MacActionExecutor、EngineConfig
│       ├── Runtime/            # PlannerTransport（HTTP/2 预热与即时取消）
│       ├── MCP/                # LocalHTTPServer 与 MCPBridge
│       └── ModelCredentials.swift  # 运行时环境变量密钥读取（不内置密钥）
├── VoiceRuntime/               # 端侧 Qwen3-ASR + Qwen-Audio-Jev ONNX 语音流水线
├── Tests/
│   ├── DiveCoreTests/          # 核心单元测试
│   ├── VoiceTests/             # 语音流水线 Python 单元测试
│   └── AppleInterop/           # 面向 OhMyDive-iOS 的跨包契约联合测试
├── docs/                       # 架构设计文档（KV-Cache 裁剪、动作审计、全双工语音等）
├── scripts/                    # 打包、模型准备、基准评测、MCP 桥接与自检脚本
└── skills/                     # WorkBuddy / MCP 集成 Skill 定义
```

跨端共享接口说明见 [Packages/LiveHarness/README.md](Packages/LiveHarness/README.md)，更多设计文档见 [docs/context-kv-cache.md](docs/context-kv-cache.md) 与 [docs/duplex.md](docs/duplex.md)。

## 环境要求与快速开始

- **系统与工具链**：macOS 14+，Swift 5.10 / Swift 6 工具链（端侧 MLX 语音推荐 Apple Silicon）。
- **权限**：「帮我执行」需授予「屏幕录制」与「辅助功能」权限；「屏幕指引」仅需「屏幕录制」权限。

### 1. 运行测试与构建

```sh
# 主工程单元测试
swift test

# 跨端共享包 LiveHarness 单元测试
swift test --package-path Packages/LiveHarness

# 可选：Python 语音流水线单元测试（使用已配置的语音 venv）
scripts/check-voice.sh

# 可选：macOS/iOS 跨包契约联合测试（需同级目录存在 OhMyDive-iOS 或设置 OHMYDIVE_IOS_CORE_PATH）
swift test --package-path Tests/AppleInterop

# Release 构建
swift build -c release
```

### 2. 运行时配置密钥

本项目不在源码或安装包中内置任何 API Key。运行前通过环境变量传入密钥（或在应用设置面板中写入本机钥匙串）：

```sh
export DEEPSEEK_API_KEY="your-api-key"
swift run SkyDive
```

### 3. 构建并打包 `OhMyDive.app`

```sh
# 可选：准备本机 Qwen3-ASR 与 Jev-Tiny ONNX 语音运行库
scripts/setup-omni-asr.sh
python3 scripts/setup-asr-model.py
python3 scripts/setup-jev-model.py

# 构建并签名 dist/OhMyDive.app（默认使用 ad-hoc 签名，可通过 OHMYDIVE_SIGN_IDENTITY 指定证书）
scripts/package.sh
```

## 开源许可与第三方声明

- 项目主体代码采用 [MIT License](LICENSE)。
- 第三方组件与资源归属详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)（包含 `VoiceRuntime/LICENSE` 的 MIT 许可声明，以及 `Sources/SkyDive/BibataCursor.swift` 中引用的 Bibata Modern Classic 光标资源 GPL-3.0 署名）。
