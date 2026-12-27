#!/usr/bin/env bash
# macOS install for claude-jira-worker. Copies the worker into ~/.claude-worker, renders the launchd
# template into ~/Library/LaunchAgents, and PRINTS the launchctl commands - it never loads the job.
# env.ps1 (Jira token) and config.ps1 (project settings) are never created or overwritten: create them
# yourself from env.ps1.example and config.ps1.example.
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
WORKER="$HOME/.claude-worker"
LABEL="com.mariusz.claude-jira-worker"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Newest installed nvm Node 20.x - the worker's builds need Node 20 ahead of any other node on PATH.
NODE_BIN="$(ls -d "$HOME"/.nvm/versions/node/v20.*/bin 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -z "$NODE_BIN" ] || [ ! -x "$NODE_BIN/node" ]; then
    echo "error: no Node 20 under ~/.nvm/versions/node (nvm install 20)" >&2
    exit 1
fi

mkdir -p "$WORKER/logs" "$HOME/Library/LaunchAgents"
cp "$REPO/run.ps1" "$REPO/worker-lib.ps1" "$REPO/worker-flow.ps1" "$REPO/worker-loop.sh" \
   "$REPO/dispatcher-prompt.md" "$REPO/worker-mcp.json" "$REPO/worker-settings.json" "$REPO/config.ps1.example" "$WORKER/"

sed -e "s|__HOME__|$HOME|g" -e "s|__NODE_BIN__|$NODE_BIN|g" \
    "$REPO/launchd/$LABEL.plist.template" > "$PLIST"
plutil -lint "$PLIST"

echo "Installed to $WORKER, agent rendered to $PLIST (Node: $NODE_BIN)."
[ -f "$WORKER/env.ps1" ] || echo "Missing: $WORKER/env.ps1 - create it from env.ps1.example before loading the job."
[ -f "$WORKER/config.ps1" ] || echo "Missing: $WORKER/config.ps1 - create it from config.ps1.example before loading the job."
echo "Start (runs a tick at once, then every 3 minutes):"
echo "  launchctl enable gui/$(id -u)/$LABEL && launchctl bootstrap gui/$(id -u) \"$PLIST\""
echo "Restart a loaded job:"
echo "  launchctl kickstart -k gui/$(id -u)/$LABEL"
echo "Stop, and stay stopped after the next login:"
echo "  launchctl bootout gui/$(id -u)/$LABEL; launchctl disable gui/$(id -u)/$LABEL"
