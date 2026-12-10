#!/bin/bash
# Checks for statusline.sh. End-to-end cases run against throwaway tmux servers (never your own
# sessions); most report a limit that reset 52s ago, so a resume is due ~8s later (reset + 60s).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
state="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume"
dir=$(mktemp -d)
trap 'tmux -L car-a kill-server 2>/dev/null; tmux -L car-b kill-server 2>/dev/null
      rm -rf "$dir" "$state"/pane-car-*' EXIT
cp /bin/bash "$dir/claude"   # fake Claude: pane_current_command reads "claude"
export CAR_SYNC=$dir/no-sync.curl   # never post to a real dashboard from tests
fails=0
now=$(date +%s)
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }

# limit_line <uuid> [iso-time] [text] → a transcript entry like the one Claude Code writes
limit_line() {
  jq -cn --arg u "$1" --arg t "${2:-}" --arg x "${3:-You have hit your 5-hour limit}" \
    '{type:"assistant", error:"rate_limit", isApiErrorMessage:true, uuid:$u, timestamp:$t,
      message:{content:[{type:"text", text:$x}]}}'
}
REPLY='{"type":"assistant","message":{"content":[{"type":"text","text":"done"}]}}'
USER='{"type":"user","message":{"content":"keep going"}}'

# new_pane <server> <name> [cmd] → starts a session (default: fake claude); prints "<socket> <pane>"
new_pane() {
  tmux -L "$1" new-session -d -s "$2" "${3:-$dir/claude -c 'while read x; do echo got:\$x; done'}"
  sleep 0.5
  echo "$(tmux -L "$1" display -p -t "$2" '#{socket_path}') $(tmux -L "$1" display -p -t "$2" '#{pane_id}')"
}
# status <socket> <pane> <transcript> [5h%] [5h resets_at] → one status line refresh
status() {
  local json="{\"transcript_path\":\"$3\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":${4:-100},\"resets_at\":${5:-$((now-52))}},\"seven_day\":{\"used_percentage\":30,\"resets_at\":$((now+99999))}}}"
  TMUX="$1,1,0" TMUX_PANE=$2 "$here/statusline.sh" <<<"$json"
}
mark() { echo "$state/pane-${1##*/}-${2#%}"; }
fire_of() { cut -d' ' -f1 "$(mark "$1" "$2")" 2>/dev/null; }
cancel() { local m; m=$(mark "$1" "$2"); kill "$(cut -d' ' -f2 "$m")" 2>/dev/null; rm -f "$m"; }
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
typed_count() { tmux -S "$1" capture-pane -p -t "$2" | grep -cx 'got:resume'; }
typed() { (( $(typed_count "$1" "$2") > 0 )); }

echo "-- reset time parsed from the limit message (real messages from Dec 8-9)"
eval "$(sed -n '/^reset_from_text()/,/^}/p' "$here/statusline.sh")"
check "'resets 4am' after 00:45 → 04:00 same day (= real resets_at)" \
  '[[ $(reset_from_text "You have hit your 5-hour limit · resets 4am (Asia/Dhaka) · out of usage credits" 2026-12-08T18:45:52.671Z) == 1796767200 ]]'
check "'resets 10:40pm' after 20:02 → 22:40 same day" \
  '[[ $(reset_from_text "resets 10:40pm (Asia/Dhaka)" 2026-12-08T14:02:56.206Z) == $(TZ=Asia/Dhaka date -d "2026-12-08 22:40" +%s) ]]'
check "'resets 1:40am' after 23:00 → next day" \
  '[[ $(reset_from_text "resets 1:40am (Asia/Dhaka)" 2026-12-08T17:00:00Z) == $(TZ=Asia/Dhaka date -d "2026-12-09 01:40" +%s) ]]'
check "unparseable message → no time" '! reset_from_text "You have hit your limit" 2026-12-08T17:00:00Z'

echo "-- usage budget math (pure, no tmux)"
# status_budget <json> → status line output (outside tmux: nothing scheduled). Uses the real clock,
# so the inputs below are chosen to round the same with a second or two of drift.
status_budget() { TMUX= TMUX_PANE= "$here/statusline.sh" <<<"$1"; }
# helper to build json
j() { jq -cn --argjson p5 "$1" --argjson r5 "$2" --argjson p7 "$3" --argjson r7 "$4" \
  '{rate_limits:{five_hour:{used_percentage:$p5,resets_at:$r5},seven_day:{used_percentage:$p7,resets_at:$r7}}}'; }

# expected values: left = 100 - used; pace = left * min(per, T) / T  (per = 1h for 5h, 5h for 7d)
out=$(status_budget "$(j 41 $((now+7200)) 18 $((now+432000)))")
check "budget normal: 59% over 2h, 82% over 5d" '[[ "$out" == *" · left 5h 59% @29.5%/h 7d 82% @3.4%/5h" ]]'
out=$(status_budget "$(j 80 $((now+3600)) 95 $((now+86400)))")
check "budget weekly-tight: 5% over 24h → 1.04%/5h" '[[ "$out" == *" 5h 20% @20%/h 7d 5% @1%/5h" ]]'
out=$(status_budget "$(j 100 $((now+3600)) 10 $((now+432000)))")
check "budget 5h exhausted, 7d still paced" '[[ "$out" == *" 5h 0% @0%/h 7d 90% @3.8%/5h" ]]'
out=$(status_budget "$(j 50 $((now+1800)) 0 $((now+1800)))")
check "budget reset sooner than the per-period: pace capped at what is left" '[[ "$out" == *" 5h 50% @50%/h 7d 100% @100%/5h" ]]'
out=$(status_budget "$(j 41 $((now+7200)) 18 0)")
check "budget missing 7d reset: remaining only" '[[ "$out" == *" 5h 59% @29.5%/h 7d 82%" ]]'
out=$(status_budget "$(j 41 0 18 $((now+432000)))")
check "budget missing 5h reset: remaining only" '[[ "$out" == *" · left 5h 59% 7d 82% @3.4%/5h" ]]'
out=$(status_budget "$(j 50 $((now-10)) 50 $((now-10)))")
check "budget past resets: windows are fresh, no rate" '[[ "$out" == *" · left 5h 100% 7d 100%" ]]'
out=$(status_budget "$(j 150 $((now+3600)) -5 $((now+36000)))")
check "budget clamps percentages" '[[ "$out" == *" 5h 0% @0%/h 7d 100% @50%/5h" ]]'
out=$(status_budget '{}')
check "budget no rate-limit data: no suffix" '[[ "$out" != *"left"* ]]'

echo "-- dashboard sync (fake curl records each post)"
mkdir -p "$dir/bin"; printf '#!/bin/bash\ncat >/dev/null; echo "$*" >> %q\n' "$dir/posts" > "$dir/bin/curl"; chmod +x "$dir/bin/curl"
printf 'url = "https://example.invalid/api/usage"\nheader = "CF-Access-Client-Secret: t0ken"\n' > "$dir/sync.curl"
sj() { jq -cn --argjson p "$1" '{session_id:"synctest-1",rate_limits:{five_hour:{used_percentage:$p,resets_at:0}}}'; }
spost() { PATH="$dir/bin:$PATH" CAR_SYNC="$dir/sync.curl" TMUX= TMUX_PANE= "$here/statusline.sh" <<<"$(sj "$1")" >/dev/null; sleep 0.3; }
rm -f "$state/sync-synctest-1"; spost 10; spost 10; spost 10
check "sync: identical refreshes post once" '[[ $(wc -l < "$dir/posts") == 1 ]]'
spost 11
check "sync: a change posts again" '[[ $(wc -l < "$dir/posts") == 2 ]]'
check "sync: secret not in curl argv" '! grep -q t0ken "$dir/posts"'
check "sync: body carries the session and usage" 'grep -q "\"session\":\"synctest\".*\"p5\":11" "$dir/posts"'
rm -f "$state/sync-synctest-1"

echo "-- end to end"
# 1. blocked by the limit → resume typed; a repeat refresh must not schedule a second job
read -r s1 p1 < <(new_pane car-a blocked); printf '%s\n%s\n' "$USER" "$(limit_line e1)" > "$dir/t1"
status "$s1" "$p1" "$dir/t1" >/dev/null; pid=$(cut -d' ' -f2 "$(mark "$s1" "$p1")")
status "$s1" "$p1" "$dir/t1" >/dev/null
check "blocked: one job scheduled" '[[ $(cut -d" " -f2 "$(mark "$s1" "$p1")") == "$pid" ]] && kill -0 "$pid"'

# 2. 5h window at 100% but Claude was not stopped (last message is a normal reply) → nothing
read -r s2 p2 < <(new_pane car-a not-blocked); printf '%s\n%s\n' "$USER" "$REPLY" > "$dir/t2"
status "$s2" "$p2" "$dir/t2" >/dev/null
check "not blocked: nothing scheduled" '[[ ! -e $(mark "$s2" "$p2") ]]'

# 3. blocked, then you continue manually and the status line refreshes → job cancelled
read -r s3 p3 < <(new_pane car-a continued-refresh); printf '%s\n' "$(limit_line e3)" > "$dir/t3"
status "$s3" "$p3" "$dir/t3" >/dev/null; echo "$USER" >> "$dir/t3"; status "$s3" "$p3" "$dir/t3" >/dev/null
check "continued + refresh: job cancelled" '[[ ! -e $(mark "$s3" "$p3") ]]'

# 4. blocked, then you continue but no refresh happens before fire time → fire-time check skips
read -r s4 p4 < <(new_pane car-a continued-norefresh); printf '%s\n' "$(limit_line e4)" > "$dir/t4"
status "$s4" "$p4" "$dir/t4" >/dev/null; echo "$USER" >> "$dir/t4"

# 5. no window at 100% and no parseable time in the message → next upcoming reset (weekly)
read -r s5 p5 < <(new_pane car-a pct-missing); printf '%s\n' "$(limit_line e5)" > "$dir/t5"
status "$s5" "$p5" "$dir/t5" 99 >/dev/null
check "no %/no text: next upcoming reset" '[[ $(fire_of "$s5" "$p5") == $((now+99999+60)) ]]'
cancel "$s5" "$p5"

# 6. a second tmux server (its own pane numbering, own socket) → still delivered to the right pane
read -r s6 p6 < <(new_pane car-b other-server); printf '%s\n' "$(limit_line e6)" > "$dir/t6"
status "$s6" "$p6" "$dir/t6" >/dev/null
check "second server: separate state key" '[[ -e $(mark "$s6" "$p6") && $(mark "$s6" "$p6") != $(mark "$s1" "$p1") ]]'

# 7. regression (Dec 9, 04:00): the refresh at the 5h reset reports 0% with a past resets_at.
#    The job must stay locked to the original reset, not jump to the weekly reset.
read -r s7 p7 < <(new_pane car-a reset-refresh); printf '%s\n' "$(limit_line e7)" > "$dir/t7"
status "$s7" "$p7" "$dir/t7" >/dev/null; fire7=$(fire_of "$s7" "$p7")
status "$s7" "$p7" "$dir/t7" 0 >/dev/null
check "reset refresh: fire time unchanged" '[[ $(fire_of "$s7" "$p7") == "$fire7" && $fire7 == $((now-52+60)) ]]'

# 8. regression (Dec 9, stuck session): first seen only AFTER the reset (0%, no usable resets_at).
#    The message's own "resets <time>" must be used, not the weekly reset.
r8=$(( (now-52) / 60 * 60 ))   # the message is minute-precise
read -r s8 p8 < <(new_pane car-a after-reset)
limit_line e8 "$(iso $((now-3600)))" "You've hit your 5-hour limit · resets $(TZ=UTC date -d "@$r8" +%-I:%M%P) (UTC)" > "$dir/t8"
status "$s8" "$p8" "$dir/t8" 0 0 >/dev/null
check "after reset: target from message text" '[[ $(fire_of "$s8" "$p8") == $((r8+60)) ]]'

# 9. Claude restarted in the same pane before the reset → the new session gets nothing
read -r s9 p9 < <(new_pane car-a restarted "bash --norc --noprofile -i")
tmux -S "$s9" send-keys -t "$p9" "$dir/claude -c 'read x; echo first:\$x'" Enter; sleep 0.5
printf '%s\n' "$(limit_line e9)" > "$dir/t9"; status "$s9" "$p9" "$dir/t9" >/dev/null
tmux -S "$s9" send-keys -t "$p9" bye Enter; sleep 0.3
tmux -S "$s9" send-keys -t "$p9" "$dir/claude -c 'while read x; do echo got:\$x; done'" Enter

# 10. several refreshes racing at the moment Claude stops → resume typed exactly once
read -r s10 p10 < <(new_pane car-a race); printf '%s\n' "$(limit_line e10)" > "$dir/t10"
for _ in 1 2 3 4 5; do status "$s10" "$p10" "$dir/t10" >/dev/null & done; wait

# 11. a resume was just typed here and Claude rejected it again (reset already past) → back off
read -r s11 p11 < <(new_pane car-a backoff); printf '%s\n' "$(limit_line e11)" > "$dir/t11"
touch "$(mark "$s11" "$p11").fired"; status "$s11" "$p11" "$dir/t11" >/dev/null
check "rejected resume: backs off 10 min" '(( $(fire_of "$s11" "$p11") >= now + 600 ))'
cancel "$s11" "$p11"; rm -f "$(mark "$s11" "$p11").fired"

# 12. stale PID in the marker that isn't our waiter → never killed
read -r s12 p12 < <(new_pane car-a pid-reuse); sleep 300 & victim=$!
echo "$((now+999)) $victim old-error" > "$(mark "$s12" "$p12")"
printf '%s\n' "$(limit_line e12)" > "$dir/t12"; status "$s12" "$p12" "$dir/t12" >/dev/null
check "foreign PID in marker: not killed" 'kill -0 $victim'; kill $victim

# 13. no rate-limit data (API-key session) → no bogus reset time in the status line
check "no limits data: no reset time shown" '[[ $(TMUX= TMUX_PANE= "$here/statusline.sh" <<<"{}") == "5h 0% · 7d 0%" ]]'

# 14/15. Claude Code's built-in auto-continue is armed (its banner is on screen). The script is
#        only the backup: it waits up to CAR_GRACE seconds (10 here) after reset+60s.
#        14: the built-in continues during the grace period → the script types nothing.
#        15: the built-in never continues → the script types resume once the grace period ends.
banner="$dir/claude -c 'echo Usage limit reached · set to continue automatically at 4am; while read x; do echo got:\$x; done'"
read -r s14 p14 < <(new_pane car-a builtin-continues "$banner"); printf '%s\n' "$(limit_line e14)" > "$dir/t14"
CAR_GRACE=10 status "$s14" "$p14" "$dir/t14" 100 $(( $(date +%s) - 52 )) >/dev/null
read -r s15 p15 < <(new_pane car-a builtin-silent "$banner"); printf '%s\n' "$(limit_line e15)" > "$dir/t15"
CAR_GRACE=10 status "$s15" "$p15" "$dir/t15" 100 $(( $(date +%s) - 52 )) >/dev/null

sleep 12
check "blocked: resume typed at reset+60s" 'typed "$s1" "$p1"'
check "not blocked: nothing typed" '! typed "$s2" "$p2"'
check "continued + refresh: nothing typed" '! typed "$s3" "$p3"'
check "continued, no refresh: nothing typed" '! typed "$s4" "$p4"'
check "second server: resume typed" 'typed "$s6" "$p6"'
check "reset refresh: resume typed at reset+60s" 'typed "$s7" "$p7"'
check "after reset: resume typed" 'typed "$s8" "$p8"'
check "restarted Claude: nothing typed" '! typed "$s9" "$p9"'
check "racing refreshes: typed exactly once" '[[ $(typed_count "$s10" "$p10") == 1 ]]'
check "built-in armed: backup holds off during grace" '! typed "$s14" "$p14" && ! typed "$s15" "$p15"'
echo "$REPLY" >> "$dir/t14"   # the built-in continues the session
sleep 8
check "built-in continued: backup typed nothing" '! typed "$s14" "$p14"'
check "built-in silent: backup typed resume after grace" '[[ $(typed_count "$s15" "$p15") == 1 ]]'

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
