#!/bin/bash
# End-to-end check: fakes a "claude" process in a tmux pane, reports a limit that reset
# 52s ago, and asserts that `resume` is typed into the pane ~8s later (reset + 60s).
set -euo pipefail
dir=$(mktemp -d); trap 'tmux kill-session -t car-test 2>/dev/null; rm -rf "$dir"' EXIT
cp /bin/bash "$dir/claude"   # pane_current_command must read "claude"
tmux new-session -d -s car-test "$dir/claude -c 'read x; echo got:\$x; sleep 30'"
sleep 1
pane=$(tmux display -p -t car-test '#{pane_id}')
now=$(date +%s)
json="{\"rate_limits\":{\"five_hour\":{\"used_percentage\":100,\"resets_at\":$((now-52))},\"seven_day\":{\"used_percentage\":30,\"resets_at\":$((now+99999))}}}"
script="$(dirname "$0")/statusline.sh"
TMUX_PANE=$pane "$script" <<<"$json"
TMUX_PANE=$pane "$script" <<<"$json" >/dev/null   # must not schedule twice
[[ $(pgrep -fc "< $((now+8)) ") == 1 ]] || { echo "FAIL: expected exactly one scheduled job"; exit 1; }
sleep 12
tmux capture-pane -p -t "$pane" | grep -q '^got:resume$' && echo PASS || { echo "FAIL: resume not typed"; exit 1; }
