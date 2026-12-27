# OhMyDive Mobile (iOS 27+)

App Store 合规架构的 **OhMyDive 手机端**：**AI 实时看屏副驾 + 共享 `LiveHarness` 核心 + ESP32-S3 蓝牙伴侣硬件外设**。完整产品与交互规格见 [docs/ios/product-and-ui-spec.md](../../docs/ios/product-and-ui-spec.md)。

- **最低系统版本**：**iOS 27.0+**（直接使用官方 `ScreenCaptureKit` 在主 App 进程内后台接收全屏截帧，**彻底去掉 ReplayKit BroadcastExtension**）
- **共享核心直连**：直接链接同仓库 [packages/LiveHarness](../../packages/LiveHarness)（`TaskPolicy`、`StepCapabilities`、`MultiTurnSession`、`ProgressBoard`、`ProgressWatchdog`、`DeviceActionExecuting`）
- **无硬件即用（副驾模式）**：主 App 内 `SCContentSharingPicker` + `SCStream` 实时看屏 + 语音/文字分步指引 + 快捷指令辅助
- **连接硬件升级（ESP32-S3 伴侣模式）**：通过 `ESP32WireProtocol` + `ESP32TransportActuator` + `BLEHardwareManager` 对接 [firmware/esp32-stopwatch](../../firmware/esp32-stopwatch) 标准复合 BLE HID + GATT（免 MFi，支持实体 B 键物理急停与 A 键高危确认）
- **内置演示模拟器（Demo Mode）**：无需实体硬件即可完整体验自动执行与支付前高危确认（同时满足 App Store Guideline 2.1 审核测试）

## 目录结构

```text
apps/ios/
├── project.yml                   # XcodeGen 工程定义（主 App + 灵动岛 WidgetExtension，直接依赖 ../../packages/LiveHarness）
├── scripts/
│   └── check-all.sh              # 一键运行 OhMyDiveCore 单测 + SwiftUI 编译 + iOS Target 语法检查
├── design/                       # 可交互高保真 iPhone 原型与 SwiftUI 截图
├── Assets/                       # OhMyDive 品牌图标与 iOS Assets.xcassets
├── App/                          # iOS 主 App、InProcessScreenCaptureManager (ScreenCaptureKit)、BLEHardwareManager (CoreBluetooth)
├── WidgetExtension/              # 灵动岛 Live Activity + 锁屏高危确认卡 + LiveActivityIntent
└── Packages/
    ├── OhMyDiveCore/             # 纯 Swift 6 核心包（LiveHarness 桥接、ESP32WireProtocol、状态机、高危拦截、帧差引擎）
    └── OhMyDiveUI/               # 跨平台 SwiftUI 界面包（含原生 macOS 预览运行器 OhMyDivePreview）
```

## 快速验证与预览（无需完整 Xcode 即可直接跑）

以下命令在 `apps/ios/` 目录下执行：

1. **运行全部单测与编译检查**：
   ```sh
   ./scripts/check-all.sh
   ```
2. **在本机直接拉起真实 SwiftUI 窗口交互体验（iPhone 尺寸）**：
   ```sh
   swift run --package-path Packages/OhMyDiveUI OhMyDivePreview
   ```
3. **生成 iOS 27+ Xcode 工程（装好 Xcode + XcodeGen 后）**：
   ```sh
   xcodegen generate
   open OhMyDiveMobile.xcodeproj
   ```
