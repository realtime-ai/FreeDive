# OhMyDive Mobile (iOS 27+)

App Store 合规架构的 **OhMyDive 手机端**：**AI 实时看屏副驾 + 端侧 Vision OCR / 可配置大模型规划 + 共享 `LiveHarness` 核心 + ESP32-S3 蓝牙伴侣硬件外设**。完整产品与交互规格见 [docs/ios/product-and-ui-spec.md](../../docs/ios/product-and-ui-spec.md)。

- **最低系统版本**：**iOS 27.0+**（直接使用官方 `ScreenCaptureKit` 在主 App 进程内后台接收全屏截帧，**彻底去掉 ReplayKit BroadcastExtension**，兼容 YUV 420v/420f 与 BGRA）
- **端侧看屏 + 云端规划**：实时帧自动经端侧 Apple Vision OCR 提取带千分比坐标的中英文文字；可在设置中配置 DeepSeek / OpenAI 兼容接口（API Key 仅存系统 Keychain，不落盘明文），无 Key 时平稳回退端侧看屏分析与离线演示模式
- **原声语音与灵动岛**：集成 `AVAudioEngine` + `SFSpeechRecognizer` 实时听写与执行中语音急停，以及 `ActivityKit` 灵动岛/锁屏实时活动与高危审批回传
- **共享核心直连**：直接链接同仓库 [packages/LiveHarness](../../packages/LiveHarness)（`TaskPolicy`、`StepCapabilities`、`MultiTurnSession`、`ProgressBoard`、`ProgressWatchdog`、`DeviceActionExecuting`）
- **连接硬件升级（ESP32-S3 伴侣模式）**：通过 `ESP32WireProtocol` + `ESP32TransportActuator` + `BLEHardwareManager`（FIFO 字节重组、按通道 HID 订阅诊断、横竖屏校准保护）对接 [firmware/esp32-stopwatch](../../firmware/esp32-stopwatch) 标准复合 BLE HID + GATT（免 MFi，需在 iPhone 开启「设置 → 辅助功能 → 触控 → 辅助触控」以启用 `0x0D` 绝对触控）
- **内置演示模拟器（Demo Mode）**：内置可视化虚拟手机互动屏，无需实体硬件即可完整体验自动点击、中文输入与支付前高危确认（同时满足 App Store Guideline 2.1 审核测试）

## 目录结构

```text
apps/ios/
├── project.yml                   # XcodeGen 工程定义（主 App + 灵动岛 WidgetExtension，直接依赖 ../../packages/LiveHarness）
├── OhMyDiveMobile.xcodeproj/     # 由 XcodeGen 生成的可直接打开的 iOS 27+ Xcode 工程
├── scripts/
│   └── check-all.sh              # 一键运行 OhMyDiveCore 单测 + SwiftUI 编译 + iPhoneOS/Simulator 27.3 全目标真编译
├── design/                       # 可交互高保真 iPhone 原型与 6 张 SwiftUI 实渲截图
├── Assets/                       # OhMyDive 品牌图标与 iOS Assets.xcassets
├── App/                          # iOS 主 App、ScreenCaptureKit 采集、CoreBluetooth 伴侣管理、语音听写、ActivityKit 控制器
├── WidgetExtension/              # 灵动岛 Live Activity + 锁屏高危确认卡 + LiveActivityIntent
└── Packages/
    ├── OhMyDiveCore/             # 纯 Swift 6 核心包（LiveHarness 桥接、Vision OCR、混合 AI 规划器、Keychain/偏好持久化、ESP32 协议、安全护栏）
    └── OhMyDiveUI/               # 跨平台 SwiftUI 界面包（含原生 macOS 预览运行器 OhMyDivePreview）
```

## 快速验证、预览与真机运行

以下命令在 `apps/ios/` 目录下执行：

1. **运行全部单测与真机/模拟器 SDK 全量编译检查**：
   ```sh
   ./scripts/check-all.sh
   ```
2. **在本机直接拉起真实 SwiftUI 窗口交互体验（iPhone 尺寸）**：
   ```sh
   swift run --package-path Packages/OhMyDiveUI OhMyDivePreview
   ```
3. **打开工程并签名安装到真机 iPhone（iOS 27+）**：
   ```sh
   xcodegen generate
   open OhMyDiveMobile.xcodeproj
   ```
   在 Xcode 中为 `OhMyDive` 与 `OhMyDiveWidgets` 两个 Target 选中你的 Apple 开发者账号（Development Team），即可一键安装到已连接的真机 iPhone 运行。
