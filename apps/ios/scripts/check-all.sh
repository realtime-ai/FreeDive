#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "==> [1/3] Running OhMyDiveCore unit tests..."
swift test --package-path "$ROOT/Packages/OhMyDiveCore"

echo "==> [2/3] Building OhMyDiveUI + macOS SwiftUI preview app..."
swift build --package-path "$ROOT/Packages/OhMyDiveUI"

echo "==> [3/3] Checking iOS 27+ App & WidgetExtension Swift syntax..."
swiftc -parse \
  "$ROOT/App/OhMyDiveMobileApp.swift" \
  "$ROOT/App/InProcessScreenCaptureManager.swift" \
  "$ROOT/WidgetExtension/OhMyDiveLiveActivity.swift"

echo "✅ All checks passed!"
