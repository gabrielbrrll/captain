#!/usr/bin/env bash
# Stop Binnacle and remove the binary + launch agent. Keeps your data by default.
set -euo pipefail

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/com.binnacle.menubar" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.binnacle.menubar.plist"
rm -rf "$HOME/.local/share/binnacle/bin"

echo "✓ Binnacle stopped and removed."
echo "  Your history is kept at ~/.local/share/binnacle (db + digests)."
echo "  To erase everything:"
echo "    rm -rf ~/.local/share/binnacle ~/.cache/binnacle ~/.config/binnacle"
