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

用大白话告诉 OhMyDive 你想做什么，它会看着你的屏幕，替你点击、打字、滚动；你想自己动手时，它也可以一步步告诉你该点哪里。

目前可以在 Mac 上使用，iPhone 版正在开发。

## 你可以这样用

**让它帮你做**

- “打开计算器”
- “打开系统设置，查看剩余存储空间”
- “打开 Excalidraw 白板，画一匹马”

**让它教你做**

- “教我如何连接蓝牙耳机”
- “带我调整显示器分辨率”
- “教我在访达中找到下载文件夹”

## 随时由你掌控

- **动一下鼠标或键盘**，它就会暂停；等你停手，再按最新画面继续。
- **连按两次 Esc**，它会立刻停止。
- **选择「屏幕指引」**，它只告诉你怎么做，不会替你点击或输入。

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
