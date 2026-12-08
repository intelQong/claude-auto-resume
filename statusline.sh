#!/bin/bash
# Status line + auto-resume. Claude Code passes exact reset epochs in rate_limits.*.resets_at.
# When a window hits 100%, schedule `resume` + Enter into this tmux pane 60s after the reset.
in=$(cat)
# private per-user state dir (not world-writable /tmp): nobody else can plant markers or PIDs
state="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume"
mkdir -p -m 700 "$state"
read -r p5 r5 p7 r7 < <(jq -r '[.rate_limits.five_hour.used_percentage // 0, .rate_limits.five_hour.resets_at // 0,
  .rate_limits.seven_day.used_percentage // 0, .rate_limits.seven_day.resets_at // 0] | @tsv' <<<"$in")

# Blocked until the LATEST reset among full windows (a 5h reset doesn't help if the week is full).
target=0
(( ${p5%.*} >= 100 && r5 > target )) && target=$r5
(( ${p7%.*} >= 100 && r7 > target )) && target=$r7

if (( target > 0 )) && [[ -n $TMUX_PANE ]]; then
  fire=$((target + 60))
  mark="$state/pane-${TMUX_PANE#%}"
  if [[ "$(cut -d' ' -f1 "$mark" 2>/dev/null)" != "$fire" ]]; then
    old=$(cut -d' ' -f2 "$mark" 2>/dev/null)
    [[ $old =~ ^[0-9]+$ ]] && kill "$old" 2>/dev/null
    pane=$TMUX_PANE
    setsid bash -c '
      # poll the wall clock instead of one long sleep: stays exact across VM suspend/clock drift
      while (( $(date +%s) < '"$fire"' )); do sleep 1; done
      [[ $(tmux display -p -t '"$pane"' "#{pane_current_command}" 2>/dev/null) == claude ]] &&
        tmux send-keys -t '"$pane"' -l resume && sleep 0.3 && tmux send-keys -t '"$pane"' Enter
      rm -f '"$mark"'
    ' >/dev/null 2>&1 </dev/null &
    echo "$fire $!" > "$mark"
  fi
fi

fmt() { date -d "@$1" +%H:%M; }
line="5h ${p5}% ↻$(fmt "$r5") · 7d ${p7}%"
m="$state/pane-${TMUX_PANE#%}"
[[ -n $TMUX_PANE && -f $m ]] && line+=" · auto-resume $(fmt "$(cut -d' ' -f1 "$m")")"
echo "$line"
