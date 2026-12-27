# OhMyDive Mobile (iOS) — 产品功能与 UI 设计规范 v0.1

> 面向 App Store 正式上架设计的软硬一体 iPhone AI 助手：无硬件时是“AI 实时看屏副驾”，接入 ESP32-S3 伴侣硬件后升级为“可安全代执行的免提操作助手”。

---

## 1. 产品定位与三种运行模式

为了兼顾 **用户零门槛上手**、**App Store 审核通过率** 以及 **硬件就绪后的平滑升级**，App 从第一天起就围绕三种无缝切换的运行模式设计：

| 模式 | 触发条件 | 核心能力 | 价值定位 |
| :--- | :--- | :--- | :--- |
| **副驾模式（Copilot）** | 仅开启 ReplayKit 屏幕共享（**无需硬件**） | 实时看懂当前屏幕、语音/文字分步指引、页面总结与信息提取、调用 Shortcuts / App Intents、内置浏览器帮查资料 | 免费获客入口 + **App Store 过审护城河**（确保无硬件也有完整独立价值） |
| **伴侣自动模式（Hardware）** | 开启 ReplayKit + 连接 ESP32-S3 伴侣硬件 | 云端视觉定位 + ESP32-S3 经标准 BLE HID 执行点击、滑动、打字、`Cmd+Space` 切 App；灵动岛实时播报，高危动作强制人工放行 | 完整 Poki 级真机操作体验，且 100% 脱离私有 API 与侧载重签 |
| **演示模式（Demo）** | 在「设备」页一键开启内置虚拟硬件 | App 内模拟一块可交互画布，完整跑通“看屏 → 识别 → 模拟点击 → 支付前高危确认”闭环 | 无硬件用户尝鲜体验 + **App Store 审核员测试通道（Guideline 2.1）** |

---

## 2. 信息架构（极简 3 Tab + 系统级灵动岛）

坚持克制、一眼看懂的 Apple 原生信息架构，底部仅保留 **3 个主 Tab**，低频设置收进首页右上角弹窗（Sheet）：

```text
OhMyDive Mobile
├── Tab 1: 对话（Dive）          ← 核心工作台：状态胶囊、任务计划卡片、文字/语音双模输入、一键看屏
├── Tab 2: 技能（Skills）        ← 高频场景模板 & 自定义一键指令（标明“副驾可用 / 需硬件”）
├── Tab 3: 设备（Hardware）      ← ESP32-S3 连接状态、3 步配对校准向导、靶心测试、Demo 演示开关
├── 顶栏 Sheet: 设置（Settings） ← 云端地址 ohmydive.dot.cc、安全护栏、输入方式、权限与隐私自检
└── 后台伴随态（System UI）
    ├── 灵动岛 & 锁屏 Live Activity（实时步骤 + 一键暂停/停止 + 高危审批确认卡）
    └── 独立 AI 屏幕共享隐私同意弹窗（拉起 ReplayKit 前强制展示）
```

---

## 3. 核心页面 UI 与交互设计

### 3.1 视觉语言（继承 OhMyDive 品牌基因）
- **主色板**：深海蓝 `#0B2C6B` → 琉璃蓝 `#1860C7` → 荧光水青 `#38BDF8` / `#2DD4BF`（与 macOS 端 `OhMyDive` 玻璃光标 Logo 保持一致）。
- **材质与排版**：支持浅色（默认，清爽通透的白底 + 淡冰蓝玻璃卡片）与深色模式；中文优先 PingFang SC，数字/延迟指标采用等宽圆角字体，关键安全确认使用高对比琥珀黄 `#F59E0B` 与紧急红 `#EF4444`。

### 3.2 页面一：对话与任务台（Dive）
1. **顶部双状态胶囊（Status Pills）**：
   - 左胶囊：**看屏状态**（`未开启看屏` / 脉动绿点 `看屏中 · 18MB`），点击弹出看屏隐私说明或停止提示。
   - 右胶囊：**执行模式**（`副驾模式` / `ESP32 已连接 · 86%` / `演示模式`），点击跳「设备」页切换。
   - 右上角：**设置图标**（打开设置 Sheet）。
2. **空态欢迎区**：
   - OhMyDive 玻璃光标主图标 + 一句大白话引导：“开启看屏，边聊边帮你搞定手机上的事”。
   - 3 张可点击快捷场景卡（按当前模式动态适配文案）：
     - `总结当前屏幕`（副驾/硬件通用）
     - `新建备忘录并写入要点`（连接硬件可自动代写，副驾模式直接调快捷指令或分步指引）
     - `帮我查并比价当前商品`（副驾内置浏览器 / 硬件跨 App）
   - 醒目主按钮：**「开启屏幕共享」**（首次点击先弹出隐私同意页，同意后呼起系统 `RPSystemBroadcastPickerView`）。
3. **任务执行流**：
   - 对话气泡清晰区分用户指令与 AI 规划。
   - **折叠/展开式计划卡片（Plan Card）**：实时勾选每一步（例如 `① 呼出搜索打开备忘录 ✓` → `② 点击新建按钮 ✓` → `③ 输入清单内容 · 进行中`），每步附带一张 96px 缩略图与耗时，让用户一眼看清 AI 正在干什么。
   - **高危步骤拦截卡（行内 + 灵动岛同步）**：遇到付款、转账、删除、密码框、发送外部消息时，动作队列立即冻结，弹出 **「允许这一步」 / 「我来自己点」 / 「停止任务」**。
4. **底部极简输入区**：
   - 单行圆角输入框 + **单一高质感语音按钮**（点击进入全双工“边看边聊”语音条，与 macOS OhMyDive 体验统一）。

### 3.3 页面二：技能中心（Skills）
- 顶部筛选条：`全部` / `纯副驾可用` / `伴侣硬件自动`。
- 每张技能卡包含：图标、大白话名称、一句话效果说明、模式徽章、右上角一键 **「运行」** 按钮。
- 支持 **「+ 新建我的常用任务」**：输入一句自然语言即可保存，支持绑定到 iOS 快捷指令 / 锁屏小组件 / Action Button。

### 3.4 页面三：设备与硬件伴侣（Hardware）
> 硬件暂未提供阶段，先以**标准协议 + 仿真器（Demo Mode）**完整跑通交互与联调。

1. **硬件状态主卡**：
   - 展示设备形态图（USB-C 迷你豆 / MagSafe 磁吸卡）、连接通道（`云端 MQTT` / `蓝牙直连`）、HID 触控模式（`绝对多点触控 0x0D` / `鼠标兼容模式`）、输入方案（`HID Unicode` / `自定义键盘`）和实时往返延迟。
2. **首次接入 3 步引导（防迷路卡片）**：
   - **Step 1**：蓝牙配对 `OhMyDive Click`（自动检测连接状态）。
   - **Step 2**：开启 `设置 → 辅助功能 → 缩放（保持 1× 不放大）`（带一键说明图，用于激活原生绝对坐标触控；也可切换为 AssistiveTouch 鼠标兼容模式）。
   - **Step 3**：**互动靶心校准器** — 屏幕中央出现一个蓝色靶心，点击“测试点击”，ESP32 按计算坐标点中靶心即弹出绿色校准通过动效，顺带校验当前屏幕分辨率与方向映射。
3. **硬件演示模拟器（Demo Mode）**：
   - 醒目开关卡片：“还没有 ESP32 硬件？开启演示模式体验完整自动操作流程”。
   - 开启后显示一块可点击的**虚拟手机演示屏**，审核员或用户点击“运行演示任务”，即可看到虚拟光标/触控波纹自动点击、输入文本，并在模拟“确认付款”按钮前自动触发高危审批弹窗！

### 3.5 系统级伴随态：灵动岛与锁屏实时活动（Live Activity）
- **收起态（Compact）**：左侧 OhMyDive 光标徽标，右侧显示进度环或步骤数（`2/4`）；高危拦截时右侧亮琥珀色感叹号。
- **展开态（Expanded）**：左侧当前页面微缩图（经 App Group 共享，控制在 <4KB），中间显示大白话当前动作，底部提供 **「暂停」 / 「停止」** 两个 App Intent 按钮（点击不拉起主 App，不打断前台界面）。
- **高危审批态（Approval Card）**：明确写出即将操作的 App 名与目标按钮（如 `美团外卖 · 点击「确认支付 ¥38.00」`），用户点「允许」放行单步、点「接管」立刻停止并将控制权还给用户。

### 3.6 App Store 审核必过的隐私同意弹窗（Guideline 5.1.2）
在首次点击「开启屏幕共享」且尚未同意时弹出（全屏半弹窗 Sheet，不可跳过）：
- 标题：**开启屏幕共享前，请了解我们如何保护你的隐私**
- 4 条清晰要点：
  1. **仅在你手动开启时采集**：App 无法在后台偷看屏幕，系统顶部始终显示红色录屏标识。
  2. **实时理解、不留存录屏**：画面帧仅加密发送至 `ohmydive.dot.cc` 及所选 AI 服务做实时识别，任务结束不保存视频录像。
  3. **高危操作强制由你确认**：涉及付款、删除、密码输入时自动停下，绝不代做决定。
  4. **随时一秒急停**：点击顶部红条、灵动岛停止键，或拔下硬件即可立刻中断。
- 底部明确勾选框「我已了解并同意将共享期间的屏幕画面发送至 AI 服务进行处理」+ 「继续开启系统屏幕共享」主按钮。

---

## 4. 软硬件解耦协议（为后续接入 ESP32 预留标准接口）

为了让你后续随时把 ESP32 固件接进来而**不需要改一行 UI 代码**，App 内部严格通过 `HardwareActuator` 协议驱动硬件：

```swift
public enum HardwareAction: Codable, Sendable {
    case tap(xNorm: Double, yNorm: Double)                      // 0.0~1.0 归一化绝对坐标
    case longPress(xNorm: Double, yNorm: Double, durationMs: Int)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMs: Int)
    case typeText(text: String, strategy: TextInputStrategy)    // unicode | keyboardExt | paste
    case hotkey(keys: [String])                                 // e.g. ["cmd", "space"]
    case home
    case emergencyStop
}

public protocol HardwareActuator: Sendable {
    var channelName: String { get }        // "demo" | "cloud-mqtt" | "ble-gatt"
    var isConnected: Bool { get async }
    func execute(_ action: HardwareAction) async throws -> ActionReceipt
    func emergencyStop() async
}
```

- **当前迭代阶段**：默认注入 `MockActuator`（驱动 UI 里的演示画布，毫秒级反馈）。
- **ESP32 硬件就绪后**：仅需新增 `CloudMQTTActuator`（走 `ohmydive.dot.cc` 的 `sky-mqtt` 下发）和 `BLEGATTActuator`（CoreBluetooth 本地直连），无需改动任何业务层或 UI 层。

---

## 5. App 工程迭代计划（先 App 后硬件）

1. **M1（当前确认）**：评审本 UI 与功能原型，确认 3 Tab 布局、副驾/硬件双模文案及安全交互细节。
2. **M2（纯 Swift 核心 + 协议层，无需 Xcode 即可跑通单测）**：在 `Packages/OhMyDiveCore` 实现任务状态机、安全敏感操作拦截器、帧差压缩算法、`HardwareActuator` + `MockActuator` + `sky-mqtt` 客户端协议并跑通全量 `swift test`。
3. **M3（SwiftUI 界面 + ReplayKit + 灵动岛，需 Xcode）**：用 XcodeGen 生成完整 iOS 工程，落地 3 个主页面、隐私弹窗、`RPBroadcastUploadExtension`（压测 `<25MB`）、`WidgetExtension` 灵动岛 + Demo Mode。
4. **M4（接入你提供的 ESP32-S3 硬件）**：对接真实蓝牙配对、靶心坐标校准、`0x0D` 触控与中文输入实测、App Store 提审打包。
