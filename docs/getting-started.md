# Try OhMyDive on your Mac

English | [简体中文](getting-started.zh-CN.md)

There is no ready-made download yet, so for now you start it from the source code. You need:

- macOS 14 or later
- Xcode or Apple's command line tools, with Swift 5.10 or later
- A [DeepSeek API key](https://platform.deepseek.com/) (usage is billed by DeepSeek)

1. Open Terminal and run:

   ```sh
   git clone https://github.com/realtime-ai/OhMyDive.git
   cd OhMyDive
   export DEEPSEEK_API_KEY="your-api-key"
   swift run --package-path apps/macos SkyDive
   ```

2. Allow **Screen Recording** (so it can see) and **Accessibility** (so it can click and type) when prompted. The request may appear under your terminal app's name. Then quit and run the last command again.
3. Press **⌥⇧Space** (Option + Shift + Space) to show or hide the panel, and type what you want.

Voice control is optional and needs extra setup. See the [voice guide](macos/duplex-voice.md) (in Chinese).

## Control an iPhone from your Mac

Connect the iPhone with a cable, then choose 操作 iPhone (Use iPhone) from the menu at the top right of the panel. It needs some setup. See the [iPhone guide](macos/iphone-control.md) (in Chinese).

## Use it with other AI tools

While the Mac app is running, AI tools on the same Mac that support MCP (a common way for AI apps to use other apps) can hand desktop tasks to it at `http://127.0.0.1:18791/mcp`. It refuses requests from them that target terminals or password managers. See the [integration guide](../skills/workbuddy-ohmydive/SKILL.md).
