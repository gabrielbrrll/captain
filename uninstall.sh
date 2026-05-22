#!/usr/bin/env bash
# Stop Captain and remove the binary + launch agent. Keeps your data by default.
set -euo pipefail

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/com.captain.menubar" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.captain.menubar.plist"
rm -rf "$HOME/.local/share/captain/bin"

echo "✓ Captain stopped and removed."
echo "  Your history is kept at ~/.local/share/captain (db + digests)."
echo "  To erase everything:"
echo "    rm -rf ~/.local/share/captain ~/.cache/captain ~/.config/captain"
