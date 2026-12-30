#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/ConcordBar.app"
PLIST="$HOME/Library/LaunchAgents/com.circlecrop.ConcordBar.plist"

if [[ ! -x "$APP/Contents/MacOS/ConcordBar" ]]; then
  echo "App not built yet. Run ./build.sh first." >&2
  exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.circlecrop.ConcordBar</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP/Contents/MacOS/ConcordBar</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/com.circlecrop.ConcordBar" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed and started LaunchAgent: $PLIST"
