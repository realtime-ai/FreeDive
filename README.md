<p align="center">
  <img src="apps/macos/Assets/OhMyDive-logo.png" alt="OhMyDive Logo" width="128" />
</p>

<h1 align="center">OhMyDive</h1>

<p align="center">
  <strong>An AI assistant that sees your screen and helps you get things done on it.</strong>
</p>

<p align="center">
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

---

Tell OhMyDive what you want in plain words. It looks at your screen, then clicks, types and scrolls for you, or shows you where to click so you can do it yourself.

It works on the Mac today. An iPhone version is in development.

## What you can ask it

**Let it do the work**

- "Open Calculator"
- "Open System Settings and check how much storage is left"
- "Open the Excalidraw whiteboard and draw a horse"

**Let it show you how**

- "Teach me how to connect Bluetooth headphones"
- "Walk me through changing my display resolution"
- "Show me how to find the Downloads folder in Finder"

The Mac app's interface is currently in Chinese.

## You stay in control

- **Move the mouse or type** and it pauses, then continues from what is on screen once you stop.
- **Press Esc twice** and it stops right away.
- **Choose guide mode** and it only points things out. It never clicks or types for you.

> [!IMPORTANT]
> When it works on your Mac for you, it does **not** ask before each step, including steps such as sending a message or paying, and it can also run terminal commands. Watch it while it works, and use guide mode for anything sensitive.

**What leaves your Mac:** to understand your screen, OhMyDive sends your request, screenshots and on-screen text to the DeepSeek AI service. If you set up voice, your speech is turned into text on your Mac, and that text may be sent too.

## Try it on your Mac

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

Voice control is optional and needs extra setup. See the [voice guide](docs/macos/duplex-voice.md) (in Chinese).

## What's ready and what isn't

| Part | What it is for | Status |
| --- | --- | --- |
| **Mac app** | Does tasks on your Mac or guides you through them | Usable, run from source |
| **iPhone app** (iOS 27+) | Will explain what is on your phone screen and guide you | Prototype: the interface and a demo mode work, but the steps are scripted examples, not real AI answers |
| **Companion device** | A small [M5Stack StopWatch](firmware/esp32-stopwatch/) that taps and types on the iPhone over Bluetooth, with physical approve and stop buttons | Firmware available, for people comfortable flashing hardware |
| **Cloud services** | Will connect devices and run long tasks in the background | In development |

<p align="center">
  <img src="apps/ios/design/ohmydive-ios-showcase.png" alt="iPhone app design preview: home, payment approval, skills and companion device screens" width="100%" />
  <br />
  <em>Design preview of the iPhone app</em>
</p>

## Use it with other AI tools

While the Mac app is running, AI tools on the same Mac that support MCP (a common way for AI apps to use other apps) can hand desktop tasks to it at `http://127.0.0.1:18791/mcp`. It refuses requests from them that target terminals or password managers. See the [integration guide](skills/workbuddy-ohmydive/SKILL.md).

## For developers

- [Technical overview](docs/technical-overview.md): modules, repository layout and how to run each part
- [Documentation index](docs/README.md): architecture, protocols and design notes
- Run all the tests with `make check`

## License

OhMyDive's own code is under the [MIT License](LICENSE). Some bundled parts use other licenses, including cursor artwork under GPL-3.0. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) before redistributing.
