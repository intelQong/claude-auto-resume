#!/bin/bash
# End-to-end checks against throwaway tmux servers (never your own sessions).
# Every case reports a limit that reset 52s ago, so a resume would be typed ~8s later (reset + 60s).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
state="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume"
dir=$(mktemp -d)
trap 'tmux -L car-a kill-server 2>/dev/null; tmux -L car-b kill-server 2>/dev/null; rm -rf "$dir"' EXIT
cp /bin/bash "$dir/claude"   # fake Claude: pane_current_command reads "claude"
fails=0
now=$(date +%s)

LIMIT='{"type":"assistant","error":"rate_limit","isApiErrorMessage":true,"message":{"content":[{"type":"text","text":"You have hit your 5-hour limit"}]}}'
REPLY='{"type":"assistant","message":{"content":[{"type":"text","text":"done"}]}}'
USER='{"type":"user","message":{"content":"keep going"}}'

# new_pane <server> <name> → starts a fake claude session; prints "<socket> <pane>"
new_pane() {
  tmux -L "$1" new-session -d -s "$2" "$dir/claude -c 'while read x; do echo got:\$x; done'"
  sleep 0.5
  echo "$(tmux -L "$1" display -p -t "$2" '#{socket_path}') $(tmux -L "$1" display -p -t "$2" '#{pane_id}')"
}
# status <socket> <pane> <transcript> [5h%] → one status line refresh for that session
status() {
  local json="{\"transcript_path\":\"$3\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":${4:-100},\"resets_at\":$((now-52))},\"seven_day\":{\"used_percentage\":30,\"resets_at\":$((now+99999))}}}"
  TMUX="$1,1,0" TMUX_PANE=$2 "$here/statusline.sh" <<<"$json"
}
mark() { echo "$state/pane-${1##*/}-${2#%}"; }
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
typed() { tmux -S "$1" capture-pane -p -t "$2" | grep -qx 'got:resume'; }

# 1. blocked by the limit → resume typed; a repeat refresh must not schedule a second job
read -r s1 p1 < <(new_pane car-a blocked); printf '%s\n%s\n' "$USER" "$LIMIT" > "$dir/t1"
status "$s1" "$p1" "$dir/t1" >/dev/null; pid=$(cut -d' ' -f2 "$(mark "$s1" "$p1")")
status "$s1" "$p1" "$dir/t1" >/dev/null
check "blocked: one job scheduled" '[[ $(cut -d" " -f2 "$(mark "$s1" "$p1")") == "$pid" ]] && kill -0 "$pid"'

# 2. 5h window at 100% but Claude was not stopped (last message is a normal reply) → nothing
read -r s2 p2 < <(new_pane car-a not-blocked); printf '%s\n%s\n' "$USER" "$REPLY" > "$dir/t2"
status "$s2" "$p2" "$dir/t2" >/dev/null
check "not blocked: nothing scheduled" '[[ ! -e $(mark "$s2" "$p2") ]]'

# 3. blocked, then you continue manually and the status line refreshes → job cancelled
read -r s3 p3 < <(new_pane car-a continued-refresh); printf '%s\n%s\n' "$USER" "$LIMIT" > "$dir/t3"
status "$s3" "$p3" "$dir/t3" >/dev/null; echo "$USER" >> "$dir/t3"; status "$s3" "$p3" "$dir/t3" >/dev/null
check "continued + refresh: job cancelled" '[[ ! -e $(mark "$s3" "$p3") ]]'

# 4. blocked, then you continue but no refresh happens before fire time → fire-time check skips
read -r s4 p4 < <(new_pane car-a continued-norefresh); printf '%s\n%s\n' "$USER" "$LIMIT" > "$dir/t4"
status "$s4" "$p4" "$dir/t4" >/dev/null; echo "$USER" >> "$dir/t4"

# 5. limit hit with percentage reported below 100 → falls back to the next upcoming reset (weekly)
read -r s5 p5 < <(new_pane car-a pct-missing); printf '%s\n' "$LIMIT" > "$dir/t5"
status "$s5" "$p5" "$dir/t5" 99 >/dev/null
check "pct<100 but blocked: scheduled for next reset" '[[ $(cut -d" " -f1 "$(mark "$s5" "$p5")") == $((now+99999+60)) ]]'
kill "$(cut -d' ' -f2 "$(mark "$s5" "$p5")")"; rm -f "$(mark "$s5" "$p5")"

# 6. a second tmux server (its own pane numbering, own socket) → still delivered to the right pane
read -r s6 p6 < <(new_pane car-b other-server); printf '%s\n' "$LIMIT" > "$dir/t6"
status "$s6" "$p6" "$dir/t6" >/dev/null
check "second server: separate state key" '[[ -e $(mark "$s6" "$p6") && $(mark "$s6" "$p6") != $(mark "$s1" "$p1") ]]'

# 7. regression (Dec 9, 04:00): the refresh at the 5h reset reports 0% with a past resets_at.
#    The job must stay locked to the original reset, not jump to the weekly reset.
read -r s7 p7 < <(new_pane car-a reset-refresh); printf '%s\n' "$LIMIT" > "$dir/t7"
status "$s7" "$p7" "$dir/t7" >/dev/null; fire7=$(cut -d' ' -f1 "$(mark "$s7" "$p7")")
status "$s7" "$p7" "$dir/t7" 0 >/dev/null
check "reset refresh: fire time unchanged" '[[ $(cut -d" " -f1 "$(mark "$s7" "$p7")") == "$fire7" && $fire7 == $((now-52+60)) ]]'

sleep 12
check "blocked: resume typed at reset+60s" 'typed "$s1" "$p1"'
check "reset refresh: resume typed at reset+60s" 'typed "$s7" "$p7"'
check "not blocked: nothing typed" '! typed "$s2" "$p2"'
check "continued + refresh: nothing typed" '! typed "$s3" "$p3"'
check "continued, no refresh: nothing typed" '! typed "$s4" "$p4"'
check "second server: resume typed" 'typed "$s6" "$p6"'

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
