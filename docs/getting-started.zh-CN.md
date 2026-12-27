# 在 Mac 上试用 OhMyDive

[English](getting-started.md) | 简体中文

目前还没有可以直接下载的安装包，需要从源代码启动。你需要准备：

- macOS 14 或更高版本
- Xcode 或 Apple 命令行工具（Swift 5.10 或更高版本）
- 一个 [DeepSeek API 密钥](https://platform.deepseek.com/)（用量由 DeepSeek 计费）

1. 打开「终端」，运行：

   ```sh
   git clone https://github.com/realtime-ai/OhMyDive.git
   cd OhMyDive
   export DEEPSEEK_API_KEY="你的密钥"
   swift run --package-path apps/macos SkyDive
   ```

2. 按提示允许「屏幕录制」（让它看得见）和「辅助功能」（让它能点击和打字）。授权列表里显示的可能是你所用终端的名字。授权后退出，再运行一次最后那条命令。
3. 按 **⌥⇧Space**（Option + Shift + 空格）展开或收起面板，输入你想做的事。

语音控制是可选功能，需要额外配置，见[语音说明](macos/duplex-voice.md)。

## 在 Mac 上控制 iPhone

用数据线连接 iPhone，再从面板右上角的菜单选「操作 iPhone」。需要的准备和步骤见[控制 iPhone](macos/iphone-control.md)。

## 和其他 AI 工具一起用

Mac 应用运行时，同一台 Mac 上支持 MCP（让 AI 工具调用其他应用的一种通用方式）的 AI 工具，可以通过 `http://127.0.0.1:18791/mcp` 把桌面任务交给它。如果这些工具要求它操作终端或密码管理器，它会拒绝。详见[接入说明](../skills/workbuddy-ohmydive/SKILL.md)。
