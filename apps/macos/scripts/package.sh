#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/.package-XXXXXX")
app="$stage/OhMyDive.app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/SkyDive "$app/Contents/MacOS/"
resources="$app/Contents/Resources"
mkdir -p "$resources/VoiceRuntime/duplex_voice"
if [[ -f Assets/AppIcon.icns ]]; then
    cp Assets/AppIcon.icns "$resources/AppIcon.icns"
fi
cp VoiceRuntime/*.py VoiceRuntime/{LICENSE,turn.json} "$resources/VoiceRuntime/"
cp VoiceRuntime/duplex_voice/*.py "$resources/VoiceRuntime/duplex_voice/"
omni_root="$PWD/.build/omni-asr"
if [[ ! -x "$omni_root/Helpers/qwen3_asr_server" || ! -f "$omni_root/Frameworks/libmlx.dylib" || ! -f "$omni_root/Frameworks/mlx.metallib" ]]; then
    echo "Missing native Omni ASR runtime in $omni_root; run scripts/setup-omni-asr.sh first." >&2
    exit 1
fi
mkdir -p "$app/Contents/Helpers" "$app/Contents/Frameworks" "$resources/Licenses/omni-asr"
# Touch channel of the iPhone window. Everything else works without it, so a Mac without Rust can still package.
phone_helper=0
if command -v cargo >/dev/null; then
    cargo build --release --locked --manifest-path PhoneHelper/Cargo.toml --target-dir PhoneHelper/target
    cp PhoneHelper/target/release/ohmydive-phone "$app/Contents/Helpers/"
    mkdir -p "$resources/Licenses/agent-mobile"
    cp PhoneHelper/LICENSE-agent-mobile "$resources/Licenses/agent-mobile/LICENSE"
    phone_helper=1
else
    echo "Warning: cargo not found, so this app cannot control an iPhone. Install Rust from https://rustup.rs and package again." >&2
fi
cp "$omni_root/Helpers/qwen3_asr_server" "$app/Contents/Helpers/"
cp "$omni_root/Frameworks/libmlx.dylib" "$app/Contents/Frameworks/"
cp "$omni_root/Frameworks/mlx.metallib" "$resources/mlx.metallib"
ln -s ../Resources/mlx.metallib "$app/Contents/Frameworks/mlx.metallib"
if [[ -d "$omni_root/licenses" ]]; then
    cp "$omni_root/licenses/"* "$resources/Licenses/omni-asr/"
fi
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>SkyDive</string>
  <key>CFBundleIdentifier</key><string>local.skydive.mac</string>
  <key>CFBundleName</key><string>OhMyDive</string>
  <key>CFBundleDisplayName</key><string>OhMyDive</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>27</string>
  <key>CFBundleShortVersionString</key><string>0.9.2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>NSMicrophoneUsageDescription</key><string>开始语音通话后，OhMyDive 在本机识别指令、判断打断并消除回声。</string>
  <key>NSCameraUsageDescription</key><string>macOS 把 USB iPhone 的画面归入相机权限。OhMyDive 只用它显示手机画面，不会使用 Mac 的摄像头。</string>
  <key>NSScreenCaptureUsageDescription</key><string>以 8 FPS 监测目标窗口画面变化，用于 OhMyDive 视觉感知与操作指引。</string>
</dict>
</plist>
PLIST
# Use ad-hoc signing by default. Never collect passwords or unlock a developer keychain.
sign_identity="${OHMYDIVE_SIGN_IDENTITY:--}"
codesign --force --sign "$sign_identity" "$app/Contents/Frameworks/libmlx.dylib"
codesign --force --sign "$sign_identity" "$app/Contents/Helpers/qwen3_asr_server"
if [[ "$phone_helper" -eq 1 ]]; then
    codesign --force --sign "$sign_identity" "$app/Contents/Helpers/ohmydive-phone"
fi
codesign --force --sign "$sign_identity" "$app"
codesign --verify --deep --strict "$app"
if [[ -e dist/OhMyDive.app ]]; then
    backup=$(mktemp -d "$PWD/.build/previous-XXXXXX")
    mv dist/OhMyDive.app "$backup/"
    if ! mv "$app" dist/OhMyDive.app; then
        mv "$backup/OhMyDive.app" dist/
        exit 1
    fi
else
    mv "$app" dist/OhMyDive.app
fi
rm -rf dist/SkyDive.app
rmdir "$stage"
echo "Packaged dist/OhMyDive.app"
