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
