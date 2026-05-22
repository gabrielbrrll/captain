#!/usr/bin/env bash
# Build Captain, install the binary, and load it as a login launch agent.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
PREFIX="$HOME/.local/share/captain"
AGENT="$HOME/Library/LaunchAgents/com.captain.menubar.plist"
UID_NUM="$(id -u)"

echo "==> Building Captain (release)…"
swift build -c release --package-path "$REPO_DIR"

echo "==> Installing binary to $PREFIX/bin"
mkdir -p "$PREFIX/bin" "$HOME/.cache/captain"
cp "$REPO_DIR/.build/release/Captain" "$PREFIX/bin/Captain"

echo "==> Installing launch agent"
sed "s#__HOME__#$HOME#g" \
    "$REPO_DIR/launchd/com.captain.menubar.plist.template" > "$AGENT"
launchctl bootout "gui/$UID_NUM/com.captain.menubar" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$AGENT"

echo
echo "✓ Captain is running — look for the ship's wheel in your menu bar (top-right)."
echo "  Optional config:  mkdir -p ~/.config/captain && cp '$REPO_DIR/config.example.json' ~/.config/captain/config.json"
echo "  Uninstall:        '$REPO_DIR/uninstall.sh'"
