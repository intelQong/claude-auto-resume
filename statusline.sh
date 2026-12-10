#!/bin/bash
# Status line + auto-resume for Claude Code in tmux (bash 5+, jq, tmux, GNU date, procps).
# When this session is actually stopped by a usage limit (the transcript's last message is a
# rate_limit error), type `resume` + Enter into its tmux pane 60s after the limit resets.
# Backup to Claude Code's built-in auto-continue: if that is armed, it gets to go first.
in=$(cat)
# private per-user state dir (not world-writable /tmp): nobody else can plant markers or PIDs
state="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume"
mkdir -p -m 700 "$state"
# \x1f, not tab: tab is IFS whitespace, so an empty field would shift the ones after it
IFS=$'\x1f' read -r p5 r5 p7 r7 transcript sid cwd < <(jq -r '[.rate_limits.five_hour.used_percentage // 0,
  .rate_limits.five_hour.resets_at // 0, .rate_limits.seven_day.used_percentage // 0,
  .rate_limits.seven_day.resets_at // 0, .transcript_path // "", .session_id // "",
  .workspace.current_dir // .cwd // ""] | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' <<<"$in")

# If the transcript's last user/assistant message is a usage-limit error (Claude stopped on the
# limit and nobody has continued since), print "<id>\t<timestamp>\t<text>". Skips half-written lines.
limit_error() {
  [[ -f $1 ]] && tail -n 200 "$1" | jq -Rrs '[split("\n")[] | fromjson? |
    select(.type == "user" or .type == "assistant")] | last | select(.error == "rate_limit") |
    [.uuid // .timestamp // "limit", .timestamp // "",
     (.message.content | if type == "array" then .[0].text // "" else tostring end)] | @tsv' | grep .
}

# "You've hit your 5-hour limit · resets 4am (Asia/Dhaka)" + error time $2 → epoch of the first
# such clock time after the error. Minute-precise; the caller snaps it to the exact resets_at.
reset_from_text() {
  local re='resets ([0-9]{1,2}(:[0-9]{2})?[ap]m) \(([^)]+)\)' when tz err day t
  [[ $1 =~ $re ]] || return 1
  when=${BASH_REMATCH[1]} tz=${BASH_REMATCH[3]}
  err=$(date -d "$2" +%s 2>/dev/null) && day=$(TZ=$tz date -d "@$err" +%F) &&
    t=$(TZ=$tz date -d "$day $when" +%s 2>/dev/null) || return 1
  (( t > err )) || t=$(TZ=$tz date -d "$(date -d "$day +1 day" +%F) $when" +%s)
  echo "$t"
}

# Each tmux server has its own pane numbering, so key state by server socket + pane.
SOCK=${TMUX%%,*}
tm() { tmux ${SOCK:+-S "$SOCK"} "$@"; }
# Foreground process group of the pane's terminal: identifies this exact Claude process, so a
# Claude restarted in the same pane is never typed into.
fg_group() { ps -o tpgid= -p "$(tm display -p -t "$1" '#{pane_pid}' 2>/dev/null)" 2>/dev/null | tr -d ' '; }
export -f limit_error tm fg_group

key=
[[ -n $TMUX_PANE ]] && key="pane-${SOCK##*/}-${TMUX_PANE#%}"
mark="$state/$key"
# Start time of PID $1 (clock ticks since boot, set at fork). PID + start time name one process
# for good, so a reused PID never matches. Checked before every kill.
started() { local s; read -r s 2>/dev/null < "/proc/$1/stat" && s=${s##*) } && set -- $s && echo "${20}"; }
ours() { [[ $1 =~ ^[0-9]+$ && -n $2 && $(started "$1") == "$2" ]]; }

err= ets= etext=
[[ -n $key ]] && IFS=$'\t' read -r err ets etext < <(limit_error "$transcript")
read -r _ mpid merr mstart 2>/dev/null < "$mark"
ours "$mpid" "$mstart" || mpid=

if [[ -n $err && ( $err != "$merr" || -z $mpid ) ]]; then
  # A new limit error: decide the fire time ONCE, from the data at the moment Claude stopped.
  # Later refreshes must not move it: at the reset itself Claude Code reports the old window as
  # 0% with a past resets_at, which would otherwise look like "wait for the next reset".
  target=0
  # 1. exact: the latest reset among full windows (a 5h reset doesn't help if the week is full)
  (( ${p5%.*} >= 100 && r5 > target )) && target=$r5
  (( ${p7%.*} >= 100 && r7 > target )) && target=$r7
  # 2. the error's own "resets 4am (Asia/Dhaka)", snapped to the exact resets_at it names
  if (( target == 0 )) && t=$(reset_from_text "$etext" "$ets"); then
    target=$t
    for r in $r5 $r7; do (( r - t < 60 && t - r < 60 )) && target=$r; done
  fi
  # 3. last resort: the next upcoming reset (if wrong, the resume is rejected and reschedules)
  if (( target == 0 )); then
    for r in $r5 $r7; do (( r > EPOCHSECONDS && (target == 0 || r < target) )) && target=$r; done
  fi

  if (( target > 0 )); then
    fire=$((target + 60))   # a target already in the past fires right away
    # A resume typed here <10 min ago was rejected again: back off instead of retrying each minute.
    [[ -n $(find "$mark.fired" -mmin -10 2>/dev/null) ]] && (( fire < EPOCHSECONDS + 600 )) &&
      fire=$((EPOCHSECONDS + 600))
    [[ -n $mpid ]] && kill "$mpid"   # waiter for an older limit error
    FIRE=$fire PANE=$TMUX_PANE SOCK=$SOCK FG=$(fg_group "$TMUX_PANE") T=$transcript ERR=$err \
    MARK=$mark GRACE=${CAR_GRACE:-300} setsid bash -c '
      # poll the wall clock instead of one long sleep: stays exact across VM suspend/clock drift
      while (( EPOCHSECONDS < FIRE )); do sleep 1; done
      # Claude Code'"'"'s own auto-continue (autoContinueAtUsageLimit) is the default; this is the
      # backup. While its banner is on screen, give it up to GRACE more seconds to continue.
      while (( EPOCHSECONDS < FIRE + GRACE )) &&
            [[ $(limit_error "$T" | cut -f1) == "$ERR" ]] &&
            tm capture-pane -p -t "$PANE" 2>/dev/null |
              grep -qE "set to continue automatically|Continuing automatically|Continuing shortly"; do
        sleep 1
      done
      read -r _ owner _ 2>/dev/null < "$MARK"
      # Type only if this is still the scheduled job (not a duplicate from a racing refresh), the
      # same Claude process is in the foreground, and it is still stopped on the same error.
      if [[ $owner == $$ && -n $FG && $(fg_group "$PANE") == "$FG" &&
            $(limit_error "$T" | cut -f1) == "$ERR" ]]; then
        tm send-keys -t "$PANE" -l resume && sleep 0.3 && tm send-keys -t "$PANE" Enter
        touch "$MARK.fired"
      fi
      [[ $owner == $$ ]] && rm -f "$MARK"
    ' >/dev/null 2>&1 </dev/null &
    echo "$fire $! $err $(started $!)" > "$mark"
  fi
elif [[ -z $err && -f $mark ]]; then
  # Not blocked any more (e.g. you continued manually): cancel the pending resume.
  [[ -n $mpid ]] && kill "$mpid"
  rm -f "$mark"
fi

# Usage budget (local math only): what is left of each cap and the even pace that spends exactly
# that by its reset. 5h-% and 7d-% are different caps (absolute sizes aren't exposed): never mixed.
budget_suffix() {
  awk -v p5="$p5" -v r5="$r5" -v p7="$p7" -v r7="$r7" -v now="$EPOCHSECONDS" '
  function clamp(x) { return x < 0 ? 0 : x > 100 ? 100 : x }
  function num(x, s) { s = sprintf("%.1f", x); sub(/\.0$/, "", s); return s }
  # left = 100 - used, but a window whose reset has passed is fresh (Claude Code may still send the
  # old used %). pace = left spread evenly over the time to reset, per `per` seconds, capped at
  # left (no more than what remains can be spent before the reset).
  function side(name, p, r, per, unit,    left, t, o) {
    if (r <= 0 && p <= 0) return ""
    left = (r > 0 && r <= now) ? 100 : 100 - clamp(p)
    o = " " name " " num(left) "%"
    t = r - now
    if (t > 0) o = o " @" num(left * (per < t ? per : t) / t) "%/" unit
    return o
  }
  BEGIN {
    p5 += 0; r5 += 0; p7 += 0; r7 += 0; now += 0
    out = side("5h", p5, r5, 3600, "h") side("7d", p7, r7, 18000, "5h")
    if (out != "") print " · left" out
  }'
}

# Optional: post usage to your own dashboard (README, "Live dashboard"). Off unless sync.curl
# exists: a curl config file holding the endpoint `url` and auth `header` lines, so no secret is
# ever in argv. Sends when something changed, else every 60s; never blocks the status line.
sync=${CAR_SYNC:-$HOME/.config/claude-auto-resume/sync.curl}
if [[ -r $sync ]]; then
  resume=0; [[ -n $key && -f $mark ]] && resume=$(cut -d' ' -f1 "$mark")
  body=$(jq -cn --arg host "${HOSTNAME:-$(hostname)}" --arg session "${sid:0:8}" --arg project "${cwd##*/}" \
    --arg p5 "$p5" --arg r5 "$r5" --arg p7 "$p7" --arg r7 "$r7" --arg blocked "$err" --arg resume "$resume" \
    '{host:$host, session:$session, project:$project, p5:($p5|tonumber? // 0), r5:($r5|tonumber? // 0),
      p7:($p7|tonumber? // 0), r7:($r7|tonumber? // 0), blocked:($blocked != ""), resume:($resume|tonumber? // 0)}')
  last="$state/sync-${sid//[^A-Za-z0-9-]/}"
  lt=0 lb=; { read -r lt; read -r lb; } 2>/dev/null < "$last"
  if [[ $body != "$lb" ]] || (( EPOCHSECONDS - ${lt:-0} >= 60 )); then
    printf '%s\n%s\n' "$EPOCHSECONDS" "$body" > "$last"
    curl -sS -m 5 -K "$sync" -H 'Content-Type: application/json' --data-binary "$body" >/dev/null 2>&1 </dev/null &
    find "$state" -maxdepth 1 -name 'sync-*' -mmin +1440 -delete 2>/dev/null
  fi
fi

fmt() { date -d "@$1" +%H:%M; }
line="5h ${p5}%"; (( r5 )) && line+=" ↻$(fmt "$r5")"; line+=" · 7d ${p7}%"
line+="$(budget_suffix)"
[[ -n $key && -f $mark ]] && line+=" · auto-resume $(fmt "$(cut -d' ' -f1 "$mark")")"
echo "$line"
