<p align="center">
  <img src="apps/macos/Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>能看懂屏幕、帮你动手操作的 AI 助手</strong>
</p>

<p align="center">
  <a href="README.md">English</a> | 简体中文
</p>

---

想省事，选「**帮我执行**」，让 OhMyDive 看着屏幕替你点击、输入和滚动。想学会，选「**屏幕指引**」，它指出下一步，你亲手操作。

目前可以在 [Mac 上使用](docs/getting-started.zh-CN.md)，iPhone 版正在开发。

<p align="center">
  <img src="docs/images/mac-walkthrough.gif" width="640" alt="Mac 悬浮面板演示：让助手打开计算器，再切换到屏幕指引，按提示在访达中选择「前往」和「下载」。" />
  <br />
  <em>Mac 应用界面演示 · 使用预设任务和示例结果</em>
</p>

## 在 Mac 上试两件事

按 <kbd>⌥</kbd> + <kbd>⇧</kbd> + <kbd>空格</kbd> 展开面板。点一个示例会填入指令，你可以先改，再按回车开始。

- **让它做。** 选「帮我执行」，点「打开计算器」，按回车。看到完成提示后，可以继续追问，或点「新对话」换个任务。
- **跟着学。** 打开访达，在悬浮面板选「屏幕指引」→「查找下载项」，按回车。跟着提示自己点「前往」→「下载」。如果指引没自动进入下一步，点「已完成，下一步」。

也可以试试“打开系统设置，查看剩余存储空间”“打开 Excalidraw 白板，画一匹马”，或让它教你连接蓝牙耳机、调整显示器分辨率。

## 和其他助手有什么不同？

- **能在 Mac 应用之间工作。** [Browser Use](https://github.com/browser-use/browser-use) 专注于浏览器任务。OhMyDive 也能操作访达、系统设置等原生应用。
- **想学操作时，自己点。** [UI-TARS Desktop](https://github.com/bytedance/UI-TARS-desktop) 也能操作桌面，[MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) 也支持实时语音打断。OhMyDive 把代操作和教学放在同一面板里。选「屏幕指引」时，它只提示，不会替你点击或输入。
- **接手后不用从头来。** 执行中，你移动鼠标或打字，它会暂停，丢弃排队中的旧动作。等你停手，它会根据新画面继续。要彻底停止，连按两次 <kbd>Esc</kbd>。
- **可以边做边改口。** 配好[语音](docs/macos/duplex-voice.md)后，直接说“进度怎么样”或“不对，改成……”就能查询进度或修改任务。语音在 Mac 上转成文字。

> [!IMPORTANT]
> 在 Mac 上选择「帮我执行」时，它**不会**每一步都先问你，发消息、付款这类操作也一样，它还可以在电脑上运行命令。请在旁边看着它操作，涉及敏感内容时改用「屏幕指引」。

**哪些内容会离开你的 Mac：** 为了看懂屏幕，OhMyDive 会把你的要求、屏幕截图和界面文字发送给 DeepSeek 的 AI 服务。如果你配置了语音，声音在本机转成文字，转出的文字也可能被发送。

## 在 Mac 上试一试

目前还没有可以直接下载的安装包。如果你会用「终端」，可以按[安装步骤](docs/getting-started.zh-CN.md)来启动。

## 现在做到哪一步了

| 部分 | 用来做什么 | 状态 |
| --- | --- | --- |
| **Mac 应用** | 替你操作电脑，或一步步教你操作 | 可以使用，需要手动安装 |
| **iPhone 应用** | 将能讲解手机屏幕上的内容并指引操作 | 原型：界面和演示模式可以体验，但步骤是预设的示例，还不是 AI 的真实回答 |
| **配套小硬件** | 一个[小设备](firmware/esp32-stopwatch/)，替你点按 iPhone、输入文字，带有实体的确认键和急停键 | 实验阶段，适合硬件爱好者 |
| **云端服务** | 将用来连接各个设备、在后台处理耗时任务 | 开发中 |

<p align="center">
  <img src="apps/ios/design/ohmydive-ios-showcase.png" alt="iPhone 应用设计预览：首页、付款确认、技能和配套硬件页面" width="100%" />
  <br />
  <em>iPhone 应用设计预览</em>
</p>

## 开发者看这里

- [安装步骤](docs/getting-started.zh-CN.md)：启动 Mac 应用，以及让其他 AI 工具调用它
- [技术总览](docs/technical-overview.zh-CN.md)：各个模块、目录结构和运行方法
- [文档目录](docs/README.md)：架构、协议和设计说明

## 开源协议

OhMyDive 自己的代码采用 [MIT 协议](LICENSE)。项目也包含使用其他协议的内容，例如采用 GPL-3.0 的鼠标光标素材，再次分发前请先看 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
