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

Choose **Act** to let OhMyDive read your screen, click, type and scroll for you. Choose **Guide** to learn the steps and do the clicking yourself.

You can [try it on Mac](docs/getting-started.md) today. The iPhone version is in development.

<p align="center">
  <img src="docs/images/mac-walkthrough.gif" width="640" alt="The Mac panel opens Calculator in Act mode, then switches to Guide mode to show how to find Downloads in Finder via the Go menu." />
  <br />
  <em>Mac interface demo with scripted tasks and results. The app currently uses Chinese.</em>
</p>

## Two things to try on your Mac

Press <kbd>Option</kbd> + <kbd>Shift</kbd> + <kbd>Space</kbd> to open the panel. Clicking a suggestion fills in the request. You can edit it before pressing Return.

- **Let it act.** Select 帮我执行 (Act), click 打开计算器 (Open Calculator) and press Return. When it finishes, ask a follow-up or click 新对话 (New chat) to start fresh.
- **Learn the steps.** With Finder open, select 屏幕指引 (Guide), click 查找下载项 (Find Downloads) and press Return. Follow the prompts to choose **Go → Downloads** yourself. If the guide hasn't advanced, click 已完成，下一步 (Next step).

Try “Open System Settings and check how much storage is left” or “Draw a horse in Excalidraw.” You can also ask for guidance on pairing Bluetooth headphones or changing your display resolution.

## How does it compare?

- **Beyond the browser.** [Browser Use](https://github.com/browser-use/browser-use) focuses on web tasks. OhMyDive can also work in native Mac apps like Finder and System Settings.
- **You choose who clicks.** [UI-TARS Desktop](https://github.com/bytedance/UI-TARS-desktop) also operates a desktop, and [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) supports real-time voice interruptions. OhMyDive puts hands-on guidance alongside automation in one panel. In Guide mode, it points out the next step without clicking or typing for you.
- **Step in without restarting.** Move the mouse or type during a task and OhMyDive pauses, discards queued actions and checks the updated screen before continuing. Press <kbd>Esc</kbd> twice to stop completely.
- **Change course by voice.** With [voice control](docs/macos/duplex-voice.md) set up, you can ask for a progress update or correct the task mid-run. Speech is transcribed on your Mac.

> [!IMPORTANT]
> When it works on your Mac for you, it does **not** ask before each step, including steps such as sending a message or paying, and it can also run commands on your computer. Watch it while it works, and use guide mode for anything sensitive.

**What leaves your Mac:** to understand your screen, OhMyDive sends your request, screenshots and on-screen text to the DeepSeek AI service. If you set up voice, your speech is turned into text on your Mac, and that text may be sent too.

## Try it on your Mac

There is no ready-made download yet. If you are comfortable using Terminal, follow the [setup steps](docs/getting-started.md).

## What's ready and what isn't

| Part | What it is for | Status |
| --- | --- | --- |
| **Mac app** | Does tasks on your Mac or guides you through them | Usable, needs manual setup |
| **iPhone app** | Will explain what is on your phone screen and guide you | Prototype: the interface and a demo mode work, but the steps are scripted examples, not real AI answers |
| **Companion device** | A small [device](firmware/esp32-stopwatch/) that taps and types on the iPhone for you, with real approve and stop buttons | Experimental, for hardware hobbyists |
| **Cloud services** | Will link your devices and handle long tasks in the background | In development |

<p align="center">
  <img src="apps/ios/design/ohmydive-ios-showcase.png" alt="iPhone app design preview: home, payment approval, skills and companion device screens" width="100%" />
  <br />
  <em>Design preview of the iPhone app</em>
</p>

## For developers

- [Setup steps](docs/getting-started.md): run the Mac app and connect other AI tools to it
- [Technical overview](docs/technical-overview.md): modules, repository layout and how to run each part
- [Documentation index](docs/README.md): architecture, protocols and design notes

## License

OhMyDive's own code is under the [MIT License](LICENSE). Some bundled parts use other licenses, including cursor artwork under GPL-3.0. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) before redistributing.
