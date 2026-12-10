#!/bin/bash
# Install Claude Utilities (statusline.sh): status line + usage budget + auto-resume.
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
# Default: Claude Code's built-in auto-continue at the usage-limit reset (the key behind /config's
# "Continue automatically at usage limit"). statusline.sh is the backup if that doesn't fire.
jq '.statusLine={"type":"command","command":"~/.claude/bin/statusline.sh"}
    | .autoContinueAtUsageLimit=true' "$settings.bak" > "$settings"
echo "Installed Claude Utilities (status line + usage budget + auto-resume). Backup of previous settings: $settings.bak"
