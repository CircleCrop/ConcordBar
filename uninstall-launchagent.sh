#!/usr/bin/env bash
set -euo pipefail

PLIST="$HOME/Library/LaunchAgents/com.circlecrop.ConcordBar.plist"
launchctl bootout "gui/$(id -u)/com.circlecrop.ConcordBar" 2>/dev/null || true
rm -f "$PLIST"
echo "Uninstalled LaunchAgent: $PLIST"
