#!/bin/bash
# Link statusline.sh into ~/.claude/bin and register it as Claude Code's status line.
set -euo pipefail
command -v jq >/dev/null || { echo "jq is required (sudo apt install jq)"; exit 1; }
command -v tmux >/dev/null || echo "warning: tmux not found; auto-resume only works inside tmux"

src="$(cd "$(dirname "$0")" && pwd)/statusline.sh"
settings="$HOME/.claude/settings.json"
mkdir -p "$HOME/.claude/bin"
chmod +x "$src"
ln -sf "$src" "$HOME/.claude/bin/statusline.sh"

[[ -f $settings ]] || echo '{}' > "$settings"
existing=$(jq -r '.statusLine.command // empty' "$settings")
if [[ -n $existing && $existing != "~/.claude/bin/statusline.sh" ]]; then
  echo "note: replacing existing status line command: $existing"
fi
cp "$settings" "$settings.bak"
jq '.statusLine={"type":"command","command":"~/.claude/bin/statusline.sh"}' "$settings.bak" > "$settings"
echo "Installed. Backup of previous settings: $settings.bak"
