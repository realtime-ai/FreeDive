# ohmydive-phone

The part of OhMyDive that touches an iPhone. The app starts it when the iPhone window opens, and talks to it through stdin and stdout, one JSON object per line. The picture does not go through here: the app gets it from macOS.

```bash
cargo build --release      # the app finds target/release/ohmydive-phone by itself
cargo test                 # needs no phone
target/release/ohmydive-phone probe        # what a connected iPhone still needs
target/release/ohmydive-phone --simulate   # the same protocol with a pretend phone
```

The connection to the phone comes from the `mirror-input` crate of [agent-mobile](https://github.com/francize/agent-mobile) (MIT), pinned to one commit in `Cargo.toml`.

## Rules

- Points are fractions of the visible picture: `0,0` is the top left corner and `1,1` the bottom right one.
- The agent acts only under the newest grant. Any touch, key, button or text of the person ends that grant at once, lifts the finger of the agent, and drops what it still had waiting.
- When stdin closes, every finger and key is lifted before the process ends.
- The UDID and typed text are never logged.

## Commands

| `type` | Fields | |
| --- | --- | --- |
| `connect` | `id`, `session` | Open the touch channel. `session` comes back in `control` events |
| `disconnect` | | |
| `pair` | `id` | Show the Trust dialog |
| `reveal_developer_mode` | `id` | Make the switch appear in Settings |
| `install_image` | `id`, `dir`, `replace` | Install the developer image from an Xcode `Restore` folder |
| `frame` | `width`, `height` | Size of the picture, also after a rotation |
| `touch` | `phase` (`down`, `move`, `up`, `cancel`), `x`, `y` | The person |
| `key` | `usage`, `down` | The person. USB HID usage of the keyboard page |
| `button` | `button` (`home`, `app_switcher`, `lock`, …) | The person |
| `text` | `text` | The person. Replaces the clipboard of the phone and pastes, at most 8192 bytes |
| `grant`, `revoke` | | Let the agent act, or stop it |
| `agent` | `seq`, `grant`, `action` | See below |

`action` has a `kind`: `tap`, `double_tap` and `long_press` with `x`, `y`; `swipe` with `from`, `to`, `ms`; `key` with `usage`, `times`; `button` with `button`; `text` with `text`; `open_app` with `name`.

## Events

| `type` | Fields |
| --- | --- |
| `hello` | `version`, `simulated` |
| `devices` | `devices`: the full list on every change |
| `control` | `session`, `state` (`connecting`, `ready`, `unavailable`, `closed`), `reason`, `detail` |
| `granted`, `revoked` | `grant` |
| `agent_result` | `seq`, `ok`, `error` (`revoked`, `refused`, `failed`), `detail` |
| `setup` | `step`, `ok`, `error`, `trust` |
| `bad_command` | `detail`: what was wrong, never the line itself |

`src/protocol.rs` and `Sources/DiveCore/Phone/PhoneProtocol.swift` are the two sides of this. Their tests check the same lines.
