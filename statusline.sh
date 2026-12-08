#!/bin/bash
# Status line + auto-resume. Claude Code passes exact reset epochs in rate_limits.*.resets_at.
# When a window hits 100%, schedule `resume` + Enter into this tmux pane 60s after the reset.
in=$(cat)
read -r p5 r5 p7 r7 < <(jq -r '[.rate_limits.five_hour.used_percentage // 0, .rate_limits.five_hour.resets_at // 0,
  .rate_limits.seven_day.used_percentage // 0, .rate_limits.seven_day.resets_at // 0] | @tsv' <<<"$in")

# Blocked until the LATEST reset among full windows (a 5h reset doesn't help if the week is full).
target=0
(( ${p5%.*} >= 100 && r5 > target )) && target=$r5
(( ${p7%.*} >= 100 && r7 > target )) && target=$r7

if (( target > 0 )) && [[ -n $TMUX_PANE ]]; then
  fire=$((target + 60))
  mark="/tmp/claude-resume-${TMUX_PANE#%}"
  if [[ "$(cut -d' ' -f1 "$mark" 2>/dev/null)" != "$fire" ]]; then
    [[ -f $mark ]] && kill "$(cut -d' ' -f2 "$mark")" 2>/dev/null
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
[[ -f /tmp/claude-resume-${TMUX_PANE#%} ]] && line+=" · auto-resume $(fmt "$(cut -d' ' -f1 /tmp/claude-resume-${TMUX_PANE#%})")"
echo "$line"
