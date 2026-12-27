# 在 Mac 上控制 iPhone

用数据线连接 iPhone 后，Mac 上会出现一个与 OhMyDive 主面板联动的 iPhone 窗口。你可以在里面直接用鼠标和键盘操作，也可以让 OhMyDive 替你操作，或教你一步步来。

> 已在真机 iPhone（iOS 27.4）与 Xcode 27.3 环境下完成实时画面、本机文字识别、触控/输入、人工接管与 AI 读屏闭环验证；涉及付款、删除、发送等操作时仍建议留意界面确认。

## 你需要准备

- 一根能传数据的线，和一台 iOS 18 或更新版本的 iPhone
- 只看画面：不需要别的
- 要操作 iPhone：在 iPhone 上打开开发者模式，并在 Mac 上安装 Xcode 27 或更新版本（打开一次，勾选 iOS）
- 从源代码运行时，还要装 [Rust](https://rustup.rs)，然后运行：

  ```sh
  cargo build --release --manifest-path apps/macos/PhoneHelper/Cargo.toml
  ```

  用 `apps/macos/scripts/package.sh` 打包时会自动完成这一步。

## 第一次连接

1. 点面板右上角的 **「iPhone」** 快捷按钮（或在范围菜单里选「操作 iPhone」）。
2. 按窗口里的提示做。一次只提示一件事：连接数据线、信任这台 Mac、允许使用相机、打开开发者模式、安装开发者支持文件。做完会自动进入下一步，打开开发者模式后需要点一下「重新检测」。

macOS 把 USB iPhone 的画面归入相机权限，所以会问你是否允许使用相机。OhMyDive 不会使用 Mac 的摄像头。

开发者支持文件来自你的 Xcode。安装时 iPhone 的芯片编号会发给 Apple 验证。iOS 26 及更早的版本每次重启后要重新安装。

不再使用时，可以在 iPhone 的「设置 → 隐私与安全性 → 开发者模式」里关闭它。

## 自己操作

| 在窗口里 | 在 iPhone 上 |
| --- | --- |
| 点一下 / 按住 / 拖动 | 轻点 / 长按 / 滑动 |
| 滚轮或触控板双指滑动 | 滑动页面 |
| 从画面底部边缘往上拖 | 回到主屏幕，停住则打开 App 切换 |
| 直接打字 | 输入文字。中文用 Mac 的输入法 |
| ⌘V | 把 Mac 剪贴板里的文字粘贴过去 |
| ⇧⌘H / ⇧⌘A / ⇧⌘L | 主屏幕 / App 切换 / 锁屏 |

中文和粘贴的文字会经过 iPhone 的剪贴板，里面原来的内容会被替换。若 iOS 弹出「想要从 `dtpasteboardd` 粘贴」，OhMyDive 会在注入文字后自动识别并点击「允许粘贴」（仅严格匹配剪贴板弹窗，不影响其他系统权限）；第三方 App 也可在 iPhone「设置 → App → 对应 App → 从其他 App 粘贴」里设为「允许」。

## 让 OhMyDive 操作

面板切到「操作 iPhone」后，「帮我执行」和「屏幕指引」都作用在 iPhone 上，不会占用 Mac 的鼠标和键盘。

- 执行时窗口有蓝色边框。你在窗口里点击、滚动或打字，它会立刻让开，停手约 1.5 秒后按新画面继续。
- 停止：在 iPhone 窗口连按两次 Esc，或点面板上的停止按钮。
- 识别到付款、删除、发送或发布时，会先问你。密码、验证码和面容 ID 由你自己在手机上完成。
- 识别靠屏幕上的文字，图标按钮和少见的说法可能漏掉，所以请看着它操作。

**哪些内容会离开你的 Mac：** 执行任务或指引时，你的要求、iPhone 截图和识别出的文字会发送给 DeepSeek。只看画面和自己操作时不会发送。

## 目前不支持

无线连接、声音、录屏、同时控制多台手机、Android，以及通过 MCP 让其他 AI 工具控制 iPhone。

## 给开发者

- 画面：`Sources/SkyDive/Phone/PhoneCapture.swift`，经 CoreMediaIO 和 AVFoundation 读取
- 触控：[`PhoneHelper`](../../apps/macos/PhoneHelper/README.md)，一个单独的 Rust 进程
- 任务循环：`PhoneAgentEngine.swift`；动作、提示词和风险判断在 `Sources/DiveCore/Phone/`
- `swift run --package-path apps/macos SkyDive --preview-phone <目录>` 可以不接手机，把窗口的各个状态画成图片

连接方式参考了 [agent-mobile](https://github.com/francize/agent-mobile)（MIT）。
