---
name: workbuddy-ohmydive
description: Use OhMyDive's closed-loop macOS desktop MCP tools (`run_desktop_task`, `inspect_screen`, `stop_task`) whenever a user asks to operate, check, or automate macOS desktop apps.
---

# OhMyDive Desktop Automation Skill (for WorkBuddy & External Agents)

When the user asks you to operate a macOS desktop app (Calculator, Notes, Numbers, Keynote, Safari, WeChat, Finder, etc.) or inspect what is currently on their screen:

1. **Discover and use OhMyDive MCP tools first**:
   - In WorkBuddy, call `ToolSearch` for `ohmydive` (`run_desktop_task`, `inspect_screen`, `stop_task`).
   - Do **not** fall back to AppleScript (`osascript`), JXA, or bash GUI hacks when OhMyDive is available.

2. **Delegate the whole task, not individual clicks**:
   - Call `run_desktop_task` once with a clear plain-language `goal`, plus `app` (app name or bundle ID) and `context` (any text/numbers to enter or paste).
   - OhMyDive handles screen observation, clicking, typing, waiting, and verification internally and returns a concise result summary.
   - Example:
     ```json
     {
       "goal": "在计算器里计算 12 * 34 + 5，并告诉我最终显示的数字",
       "app": "Calculator",
       "include_screenshot": false
     }
     ```

3. **Use `inspect_screen` for read-only checks**:
   - If the user only asks what is currently shown on screen (e.g. an error dialog, open page, or document status), call `inspect_screen` instead of `run_desktop_task`.

4. **Respect safety boundaries**:
   - OhMyDive intentionally refuses external control of terminals (Terminal, iTerm2, Warp) and password managers (Passwords, Keychain Access, 1Password, Bitwarden). If a call returns `high_risk`, explain clearly to the user instead of trying to bypass it.
   - If a long desktop task needs to be aborted mid-way, call `stop_task`.
