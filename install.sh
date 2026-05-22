#!/usr/bin/env bash
# Build Binnacle, install the binary, and load it as a login launch agent.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
PREFIX="$HOME/.local/share/binnacle"
AGENT="$HOME/Library/LaunchAgents/com.binnacle.menubar.plist"
UID_NUM="$(id -u)"

echo "==> Building Binnacle (release)…"
swift build -c release --package-path "$REPO_DIR"

echo "==> Installing binary to $PREFIX/bin"
mkdir -p "$PREFIX/bin" "$HOME/.cache/binnacle"
cp "$REPO_DIR/.build/release/Binnacle" "$PREFIX/bin/Binnacle"

echo "==> Installing launch agent"
sed "s#__HOME__#$HOME#g" \
    "$REPO_DIR/launchd/com.binnacle.menubar.plist.template" > "$AGENT"
launchctl bootout "gui/$UID_NUM/com.binnacle.menubar" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$AGENT"

echo
echo "✓ Binnacle is running — look for the ship's wheel in your menu bar (top-right)."
echo "  Optional config:  mkdir -p ~/.config/binnacle && cp '$REPO_DIR/config.example.json' ~/.config/binnacle/config.json"
echo "  Uninstall:        '$REPO_DIR/uninstall.sh'"
