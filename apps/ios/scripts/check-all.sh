#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "==> [1/4] Running OhMyDiveCore unit & integration tests..."
swift test --package-path "$ROOT/Packages/OhMyDiveCore"

echo "==> [2/4] Building OhMyDiveUI + macOS SwiftUI preview app..."
swift build --package-path "$ROOT/Packages/OhMyDiveUI"

if command -v xcodebuild >/dev/null 2>&1 && xcodebuild -showsdks 2>/dev/null | grep -q 'iphoneos'; then
  if command -v xcodegen >/dev/null 2>&1; then
    echo "==> Syncing OhMyDiveMobile.xcodeproj via XcodeGen..."
    (cd "$ROOT" && xcodegen generate)
  fi
  if [ -d "$ROOT/OhMyDiveMobile.xcodeproj" ]; then
    echo "==> [3/4] Building iOS 27+ Device SDK (OhMyDive + OhMyDiveWidgets)..."
    xcodebuild -project "$ROOT/OhMyDiveMobile.xcodeproj" \
      -scheme OhMyDive \
      -destination 'generic/platform=iOS' \
      CODE_SIGNING_ALLOWED=NO \
      build -quiet

    echo "==> [4/4] Building iOS Simulator SDK (OhMyDive + OhMyDiveWidgets)..."
    xcodebuild -project "$ROOT/OhMyDiveMobile.xcodeproj" \
      -scheme OhMyDive \
      -destination 'generic/platform=iOS Simulator' \
      CODE_SIGNING_ALLOWED=NO \
      build -quiet
  else
    echo "==> [3/4] OhMyDiveMobile.xcodeproj missing; falling back to Swift syntax check..."
    swiftc -parse \
      "$ROOT/App/OhMyDiveMobileApp.swift" \
      "$ROOT/App/InProcessScreenCaptureManager.swift" \
      "$ROOT/App/VoiceInputManager.swift" \
      "$ROOT/App/LiveActivityController.swift" \
      "$ROOT/WidgetExtension/OhMyDiveLiveActivity.swift"
  fi
else
  echo "==> [3/4] Xcode iOS SDK unavailable; checking Swift syntax only..."
  swiftc -parse \
    "$ROOT/App/OhMyDiveMobileApp.swift" \
    "$ROOT/App/InProcessScreenCaptureManager.swift" \
    "$ROOT/App/VoiceInputManager.swift" \
    "$ROOT/App/LiveActivityController.swift" \
    "$ROOT/WidgetExtension/OhMyDiveLiveActivity.swift"
fi

echo "✅ All iOS checks passed!"
