#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/ConcordBar.app"
MACOS="$APP/Contents/MacOS"
HELPERS="$APP/Contents/Helpers"

SKIP_CORE=0
if [[ "${1:-}" == "--skip-core" ]]; then
  SKIP_CORE=1
fi

rm -rf "$APP"
mkdir -p "$MACOS" "$HELPERS"

swiftc -O -whole-module-optimization \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework Foundation \
  -framework Security \
  -framework UniformTypeIdentifiers \
  "$ROOT/Sources/ConfigManager.swift" \
  "$ROOT/Sources/CoreClient.swift" \
  "$ROOT/Sources/CoreSupervisor.swift" \
  "$ROOT/Sources/SystemProxy.swift" \
  "$ROOT/Sources/AppDelegate.swift" \
  "$ROOT/Sources/main.swift" \
  -o "$MACOS/ConcordBar"

cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$MACOS/ConcordBar"
strip -x "$MACOS/ConcordBar" || true

# Bundle the proxy core into Contents/Helpers so ConcordBar.app runs standalone.
if [[ "$SKIP_CORE" -eq 0 ]]; then
  CORE_SRC="${CORE_BIN:-}"
  if [[ -z "$CORE_SRC" ]]; then
    if [[ -x "/Applications/FlClash.app/Contents/MacOS/FlClashCore" ]]; then
      CORE_SRC="/Applications/FlClash.app/Contents/MacOS/FlClashCore"
    elif [[ -x "$HOME/.config/concord-bar/bin/FlClashCore" ]]; then
      CORE_SRC="$HOME/.config/concord-bar/bin/FlClashCore"
    fi
  fi

  if [[ -n "$CORE_SRC" && -x "$CORE_SRC" ]]; then
    cp "$CORE_SRC" "$HELPERS/FlClashCore"
    chmod +x "$HELPERS/FlClashCore"
    codesign --force --sign - "$HELPERS/FlClashCore"
    echo "Bundled core: $CORE_SRC -> $HELPERS/FlClashCore"
  else
    echo "WARNING: FlClashCore binary not found. Set CORE_BIN=/path/to/FlClashCore to build a standalone app." >&2
  fi
fi

codesign --force --sign - "$APP"

echo "Built: $APP"
ls -lh "$MACOS/ConcordBar"
if [[ -f "$HELPERS/FlClashCore" ]]; then
  ls -lh "$HELPERS/FlClashCore"
fi
