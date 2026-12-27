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
