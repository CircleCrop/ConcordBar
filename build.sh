#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/ConcordBar.app"
MACOS="$APP/Contents/MacOS"

rm -rf "$APP"
mkdir -p "$MACOS"

swiftc -O -whole-module-optimization \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework Foundation \
  -framework Security \
  "$ROOT/Sources/ConfigManager.swift" \
  "$ROOT/Sources/CoreClient.swift" \
  "$ROOT/Sources/CoreSupervisor.swift" \
  "$ROOT/Sources/SystemProxy.swift" \
  "$ROOT/Sources/AppDelegate.swift" \
  "$ROOT/Sources/main.swift" \
  -o "$MACOS/ConcordBar"

cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$MACOS/ConcordBar"

# Strip debug symbols for minimal binary footprint.
strip -x "$MACOS/ConcordBar" || true
codesign --force --sign - "$APP"

echo "Built: $APP"
ls -lh "$MACOS/ConcordBar"
