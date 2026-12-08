#!/bin/bash
# Status line + auto-resume. Claude Code passes exact reset epochs in rate_limits.*.resets_at.
# Only when the session is actually stopped by a usage limit (its last transcript message is a
# rate_limit error) is `resume` + Enter scheduled into this tmux pane, 60s after the reset.
in=$(cat)
# private per-user state dir (not world-writable /tmp): nobody else can plant markers or PIDs
state="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume"
mkdir -p -m 700 "$state"
IFS=$'\t' read -r p5 r5 p7 r7 transcript < <(jq -r '[.rate_limits.five_hour.used_percentage // 0,
  .rate_limits.five_hour.resets_at // 0, .rate_limits.seven_day.used_percentage // 0,
  .rate_limits.seven_day.resets_at // 0, .transcript_path // ""] | @tsv' <<<"$in")

# Exit 0 if the transcript's last user/assistant message is a usage-limit error, i.e. Claude
# stopped on the limit and nobody has continued since. Tolerates a half-written last line.
limit_blocked() {
  [[ -f $1 ]] && tail -n 200 "$1" | jq -Rrs '[split("\n")[] | fromjson? |
    select(.type == "user" or .type == "assistant")] | last | .error // ""' | grep -qx rate_limit
}
export -f limit_blocked

# Each tmux server has its own pane numbering, so key state by server socket + pane.
sock=${TMUX%%,*}
key=
[[ -n $TMUX_PANE ]] && key="pane-${sock##*/}-${TMUX_PANE#%}"
mark="$state/$key"
tm() { tmux ${sock:+-S "$sock"} "$@"; }

target=0
if [[ -n $key ]] && limit_blocked "$transcript"; then
  # Wait for the LATEST reset among full windows (a 5h reset doesn't help if the week is full).
  (( ${p5%.*} >= 100 && r5 > target )) && target=$r5
  (( ${p7%.*} >= 100 && r7 > target )) && target=$r7
  # Percentages unavailable/rounded below 100: fall back to the next upcoming reset. If that
  # wasn't the binding window, the resume hits the limit again and reschedules itself.
  if (( target == 0 )); then
    now=$(date +%s)
    for r in $r5 $r7; do (( r > now && (target == 0 || r < target) )) && target=$r; done
  fi
fi

if (( target > 0 )); then
  fire=$((target + 60))
  if [[ "$(cut -d' ' -f1 "$mark" 2>/dev/null)" != "$fire" ]]; then
    old=$(cut -d' ' -f2 "$mark" 2>/dev/null)
    [[ $old =~ ^[0-9]+$ ]] && kill "$old" 2>/dev/null
    cmd=$(tm display -p -t "$TMUX_PANE" '#{pane_current_command}')  # Claude's process name here
    FIRE=$fire PANE=$TMUX_PANE SOCK=$sock CMD=$cmd T=$transcript MARK=$mark setsid bash -c '
      tm() { tmux ${SOCK:+-S "$SOCK"} "$@"; }
      # poll the wall clock instead of one long sleep: stays exact across VM suspend/clock drift
      while (( $(date +%s) < FIRE )); do sleep 1; done
      # re-check at fire time: same program still in the pane, and still stopped on the limit
      [[ $(tm display -p -t "$PANE" "#{pane_current_command}" 2>/dev/null) == "$CMD" ]] &&
        limit_blocked "$T" &&
        tm send-keys -t "$PANE" -l resume && sleep 0.3 && tm send-keys -t "$PANE" Enter
      rm -f "$MARK"
    ' >/dev/null 2>&1 </dev/null &
    echo "$fire $!" > "$mark"
  fi
elif [[ -f $mark ]]; then
  # Not blocked any more (e.g. you continued manually): cancel the pending resume.
  old=$(cut -d' ' -f2 "$mark")
  [[ $old =~ ^[0-9]+$ ]] && kill "$old" 2>/dev/null
  rm -f "$mark"
fi

fmt() { date -d "@$1" +%H:%M; }
line="5h ${p5}% ↻$(fmt "$r5") · 7d ${p7}%"
[[ -n $key && -f $mark ]] && line+=" · auto-resume $(fmt "$(cut -d' ' -f1 "$mark")")"
echo "$line"
