# Third-Party Notices

OhMyDive includes, embeds, or builds upon the following third-party components and assets:

1. **Qwen-Audio-Jev ONNX Voice Turn-Taking Runtime**
   - Location: `apps/macos/VoiceRuntime/` (`apps/macos/VoiceRuntime/LICENSE`)
   - License: MIT License (Copyright (c) 2026 Qwen-Audio-Jev Contributors)

2. **Bibata Modern Classic Cursor Assets**
   - Location: `apps/macos/Sources/SkyDive/BibataCursor.swift`
   - Source: `spheres0/macursor` (`themes/BibataModernClassic.cursor`), originally by Abdulkaiz Khatri
   - License: GPL-3.0
   - Note: Embedded cursor bitmap data in `apps/macos/Sources/SkyDive/BibataCursor.swift` is distributed under the terms of the GNU General Public License v3.0. If you require a strictly MIT-only redistribution without GPL-3.0 assets, replace `BibataCursor.swift` with custom/system cursor rendering.

3. **M5Stack StopWatch Firmware Base (Fetched at Build Time)**
   - Location: `firmware/esp32-stopwatch/scripts/prepare_firmware.py`
   - Upstream: `m5stack/M5StopWatch-UserDemo` & ESP-IDF 5.5+ components (fetched dynamically into `.build/` during firmware compilation; not vendored in this repository).

4. **Go Dependencies for `sky-mqtt`**
   - Location: `server/sky-mqtt/go.mod`
   - Direct dependencies: `github.com/mochi-mqtt/server/v2` (MIT), `github.com/eclipse/paho.golang` (EPL-2.0 / EDL-1.0), `github.com/klauspost/compress` (BSD-3-Clause / Apache-2.0 / MIT), `github.com/google/uuid` (BSD-3-Clause).

5. **agent-mobile (iPhone control)**
   - Location: `apps/macos/PhoneHelper/` uses its `mirror-input` crate (fetched by Cargo at a fixed commit), and the files in `apps/macos/Sources/DiveCore/Phone/` and `apps/macos/Sources/SkyDive/Phone/` that say so in their first lines are adapted from it.
   - Source: `francize/agent-mobile`, commit `ed328234ed24b460e38d1df376d010137b65b7ec`
   - License: MIT License (Copyright (c) 2026 agent-mobile contributors), full text in `apps/macos/PhoneHelper/LICENSE-agent-mobile`
   - Other Rust dependencies: listed with their versions in `apps/macos/PhoneHelper/Cargo.lock`.

6. **PocketJS Experimental Dial (`firmware/esp32-stopwatch/experimental/pocketjs/`)**
   - `@pocketjs/framework`, `@pocketjs/targets` (MIT and the licenses listed in those packages) and `solid-js` (MIT): installed at build time, not vendored.
   - Noto Sans SC (SIL OFL 1.1, `app/fonts/NotoSansSC-OFL.txt`): the font is downloaded at build time; title images in `app/images/` are rendered from it.
   - `app/fonts/charset.txt`: characters ranked with the word frequencies of `fxsjy/jieba` (MIT).
