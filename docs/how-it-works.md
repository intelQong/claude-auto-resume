# How it works

## Overview

`statusline.sh` does two local-only things from the same status-line JSON:

1. **Usage budget (display only).** Computes what is left of the 5h/7d caps and the even pace that lasts until each reset and appends it to the status line. No state, no network.
2. **Auto-resume (tmux only).** When the transcript shows the session is actually stopped by a usage limit, schedules a `resume` keystroke after reset + 60s.

```
Claude Code ──(JSON on stdin, every status line refresh)──▶ statusline.sh
                                                              ├─▶ compute budget suffix (pure math) → print status line
                                                              │
      in tmux, and transcript's last message is a rate_limit error?
                     │ no ──▶ cancel pending job for this pane (if any)
                     │ yes
                     ▼
      live job already scheduled for this same error (uuid)? ── yes ──▶ keep it
                     │ no
                     ▼
      target = latest resets_at among full windows
            else the message's "resets 4am (TZ)", snapped to resets_at
            else the next upcoming resets_at
      fire   = target + 60s   (≥10 min out if a resume here was just rejected)
                     │
      kill stale job (if any) → spawn detached waiter → write marker
                     │
      waiter: poll wall clock every 1s until fire
                     │
      built-in auto-continue banner on screen? ── yes ──▶ wait up to 5 min while the
                     │                                    transcript still ends in the error
                     ▼
      still the job named in the marker AND same Claude process in the foreground
      AND transcript still ends in the SAME limit error?
                     │ no ──▶ do nothing
                     │ yes
                     ▼
      tmux -S <socket> send-keys "resume" ⏎  → touch .fired, remove marker
```

## 1. Where the reset time comes from

Claude Code runs the configured [status line](https://docs.claude.com/en/docs/claude-code/statusline) command whenever the conversation updates, and passes it a JSON document on stdin. That document includes the account's live rate-limit state:

```json
"rate_limits": {
  "five_hour": { "used_percentage": 100, "resets_at": 1796767200 },
  "seven_day": { "used_percentage": 18,  "resets_at": 1796781600 }
}
```

`resets_at` is a Unix epoch in seconds. Claude Code takes it from the API's rate-limit response headers, which makes it the authoritative reset time. The limit message's own text is only a fallback (section 3).

No API requests are made and no credentials are read. The script only uses data that Claude Code already gives to every status line. The one exception is opt-in: if `~/.config/claude-auto-resume/sync.curl` exists, usage is posted to *your own* endpoint (README, [Live dashboard](../README.md#live-dashboard-optional)).

## 1b. Usage budget calculation (display only)

Computed on every render from the JSON fields above. It writes no state and affects nothing else. Per window (5h, 7d), with `t = EPOCHSECONDS`:

```
U    = used_percentage, clamped to 0..100
R    = resets_at
left = 100 - U                    # % of that cap remaining
     = 100 if 0 < R <= t          # reset already passed: the window is fresh (old % may still be sent)
T    = R - t                      # seconds until reset
P    = 3600 (5h cap) | 18000 (7d cap)
pace = left × min(P, T) / T       # only when T > 0
```

Status line form: `left 5h <left>% @<pace>%/h 7d <left>% @<pace>%/5h`.

**Why this formula.** `left / T` is the constant rate that spends exactly what is left at the moment of reset; `pace` is that rate times `P`, i.e. how much to spend in the next hour (5h cap) or next 5 hours (7d cap). If the reset is sooner than `P`, `min(P, T)` caps it at `left`. It is exact and continuous: no window counting or rounding up, so it never jumps when a 5h boundary passes. (Real 5h windows start at your first message after a reset, so they are not back-to-back blocks; counting them would only be an approximation.)

**Units are intentionally separate.** 5h numbers are % of the 5-hour cap; 7d numbers are % of the 7-day cap. Claude Code does not expose absolute cap sizes, so they are never mixed.

**Edge cases.** Percentages outside 0..100 are clamped. A missing reset (`R = 0`) shows `left` without a pace (no divide-by-zero, no guess). No rate-limit data at all → no budget segment. Numbers are rounded to one decimal, `.0` dropped.

## 2. Only when Claude was actually stopped

A window at 100% doesn't by itself mean the session is stuck. You might be on extra usage, or the window might fill up just as a turn ends. The authoritative signal is the session transcript. Its path arrives in the same payload as `transcript_path`, and when Claude Code stops on a usage limit it appends:

```json
{"type":"assistant","error":"rate_limit","isApiErrorMessage":true,
 "message":{"content":[{"type":"text","text":"You've hit your 5-hour limit · resets 8:40pm"}]}}
```

The script reads the last 200 lines, keeps only `user`/`assistant` entries (skipping system, snapshot, and other bookkeeping entries), and checks whether the **last** one has `error == "rate_limit"`. Unparseable lines are skipped, so a line still being written can't cause a false result.

| Last user/assistant entry | Meaning | Action |
|---|---|---|
| `rate_limit` error | stopped by the limit, nobody has continued | schedule |
| anything else | working, or already continued | don't schedule; cancel any pending job |

The same check runs again at fire time, so a resume is never typed into a session that has moved on, even if no status line refresh happened in between.

## 3. Choosing the target time

Both windows are checked:

| 5-hour | 7-day | Resume at |
|---|---|---|
| 100% | < 100% | 5-hour `resets_at` + 60s |
| < 100% | 100% | 7-day `resets_at` + 60s |
| 100% | 100% | the **later** of the two + 60s |

If both windows are full, the 5-hour reset alone doesn't unblock the session, so the script waits for whichever reset comes last.

If Claude was stopped but neither window reports ≥100% (rounded or missing percentages, or the error is first seen after the reset), the script uses the limit message itself:

```
You've hit your 5-hour limit · resets 4am (Asia/Dhaka) · out of usage credits
```

The clock time is resolved in the named timezone as the first such time **after the error's `timestamp`**, so `4am` written at 00:45 means the same day and `1:40am` written at 23:00 means the next day. The message is only minute-precise, so if a `resets_at` lies within 60 seconds of it, that exact value is used instead. On the real Dec 9 message this gives `1796767200`, exactly the API's `resets_at`.

Only if the message has no parseable time does the target fall back to the **next upcoming** `resets_at`. If that wasn't the window that blocked it, the resume is rejected with a new `rate_limit` entry, and the next refresh schedules against the later reset.

A target already in the past (the error was first seen after its reset) fires immediately. If a resume was typed into this pane less than 10 minutes ago and Claude rejected it again, the next fire is pushed to at least 10 minutes out, so a wrong target can't cause a `resume` every minute.

### The fire time is locked per limit error

The target is computed **once**, when a new limit error first appears, from the payload at that moment. While the transcript still ends in that error (same `uuid`) and its waiter is alive, refreshes never recompute it.

This is deliberate. At the reset itself, Claude Code refreshes the status line with the old window at 0% and a `resets_at` in the past. Recomputing at that moment makes the 5-hour window look non-binding, so the fallback jumps to the next upcoming reset, the weekly one, hours later. That happened on Dec 9: a session blocked at 00:45 until 4am was rescheduled at 04:00:01 to 08:01. `test.sh` case 7 covers this.

A new limit error (for example, the resume itself is rejected because the weekly window is also full) has a new `uuid`, so it's scheduled fresh.

The extra 60 seconds covers clock skew between the VM and Anthropic's servers, and gives the limit time to clear on the server side.

## 4. Delivering the keystrokes

The status line command is a child process of Claude Code, so it inherits two variables:

- `$TMUX_PANE`: the pane this session runs in (`%12`)
- `$TMUX`: `<socket>,<server-pid>,<session>`, where the socket identifies which tmux server

Every tmux call uses `tmux -S <socket>`. This sends keys to the right pane even with several tmux sessions, several windows, or several servers (`tmux -L work`, `tmux -L personal`). Pane IDs are only unique within one server, which is why state is keyed by server and pane.

At fire time:

```bash
tmux -S "$sock" send-keys -t "$pane" -l resume   # literal text
sleep 0.3                                         # let the TUI register the input
tmux -S "$sock" send-keys -t "$pane" Enter
```

The text and Enter are sent separately, with a short pause between them. If they arrive in the same burst, the TUI can treat them as a paste and leave the Enter unsubmitted.

## 5. The waiter process

- **Detached:** it's started with `setsid` and its stdio is redirected, so it survives after the status line command exits and doesn't hold Claude Code's pipe open.
- **Wall-clock polling:** it checks `$EPOCHSECONDS` (bash 5, no subprocess) every second instead of running `sleep <duration>` once. A single long sleep runs late if the VM is suspended or the clock is adjusted (NTP). Polling keeps the fire time within about 1 second of the target.
- **Safety checks at fire time.** All three must pass, or nothing is typed:
  1. **Still the scheduled job.** The PID in the marker must be this waiter's own. Two status line refreshes racing at the moment Claude stops can each start a waiter; only the one recorded last types, and the others exit.
  2. **Same Claude process.** The foreground process group of the pane's terminal (`ps -o tpgid=` of `#{pane_pid}`) must equal the one recorded at scheduling time. If you quit Claude and started a new one in the same pane, or the pane now runs a shell or editor, it's a different group.
  3. **Still stopped.** The transcript must still end in the **same** `rate_limit` error (same `uuid`) it was scheduled for (section 2).

## 6. Built-in auto-continue first, script as backup

Claude Code ships its own "continue automatically at the usage-limit reset". It can be turned on with the `/config` entry "Continue automatically at usage limit" (settings key `autoContinueAtUsageLimit`, which `install.sh` sets to `true`) or per session via `/rate-limit-options` → "Wait here, then continue automatically…". In 2.1.339 the feature is gated per account. When it isn't enabled, neither entry appears and the setting does nothing.

To keep the two from both continuing a session:

- **Built-in continues first.** The transcript moves past the limit error, and the waiter's fire-time check (section 5) sees that and types nothing.
- **Built-in is armed but slower than reset + 60s.** At fire time the waiter looks for the built-in's banner on the pane (`tmux capture-pane`; strings `set to continue automatically`, `Continuing automatically`, `Continuing shortly`, taken from the 2.1.339 binary). While the banner is visible and the transcript still ends in the same error, it waits, up to `CAR_GRACE` seconds (default 300). It types only if the session is still stopped after that.
- **Built-in not available or not armed.** No banner, so the waiter types at reset + 60s, as before.

## 7. De-duplication and cancellation

The status line refreshes often, so the script must not start a new waiter on every refresh. Each pane has a marker file:

```
"${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-<server>-<pane-number>    →    "<fire-epoch> <waiter-pid> <error-uuid> <waiter-start-time>"
```

- If the marker's error uuid matches the transcript's current limit error and its waiter is alive, the script does nothing. The fire time is locked.
- If the transcript ends in a different limit error, or the waiter died, a new waiter replaces the old one.
- Before any `kill`, the PID is confirmed as this pane's waiter by comparing its start time (`/proc/<pid>/stat`, field 22, fixed at fork) with the one in the marker. A stale marker whose PID was reused by another process can't make the script kill that process. This check is also immediate: checking the waiter's environment instead failed when a refresh arrived before the waiter had started its own shell.
- A waiter only removes the marker if the marker still names it, so an orphaned duplicate can't delete a newer job's marker.
- If a refresh finds the session no longer stopped (section 2), the waiter is killed and the marker is removed.
- The waiter deletes the marker after it fires. The status line uses the marker to show `auto-resume HH:MM`.

## Edge cases and limits

| Situation | Behavior |
|---|---|
| Claude Code not inside tmux | Status line works; no resume is scheduled |
| Window at 100% but Claude still working (extra usage) | Not stopped, so nothing is scheduled |
| You continue manually before the reset | Next refresh cancels the job; the fire-time check also skips it |
| Several tmux sessions / windows / servers | Each pane is handled independently via its own socket + pane ID |
| Session closed before reset | Process-group check fails, nothing is typed |
| Claude quit and restarted in the same pane | Different process group, nothing is typed |
| Error first seen after the reset | Target from the message text, which is in the past, so it fires right away |
| Resume rejected again right after the reset | New error, rescheduled at least 10 minutes out |
| Unsent draft in Claude's input box | `resume` is appended and sent with it (not detected) |
| Built-in auto-continue armed and fires | Transcript moves on; the script types nothing |
| Built-in armed but never fires | Banner seen; the script waits 5 min, then types `resume` |
| Built-in not available on the account | No banner; the script types at reset + 60s |
| VM rebooted before reset | The waiter is gone, so no resume happens. Send any message after the reset to continue. |
| VM suspended across the reset | Fires within about 1s of waking |
| Older Claude Code without `rate_limits` | Values read as 0, so nothing is ever scheduled |
| API-key (non-subscription) usage | Claude Code reports no subscription windows, so nothing is scheduled |
| Status line not refreshed after limit hit | Nothing is scheduled until the next refresh |

## Files

| File | Purpose |
|---|---|
| `statusline.sh` | Status line renderer, scheduler, and waiter |
| `install.sh` | Symlinks the script and registers it in `~/.claude/settings.json` |
| `test.sh` | Message-time parser checks on real messages, plus end-to-end tests on throwaway tmux servers: blocked, not blocked, continued (with and without refresh), fallbacks, refresh at the reset and error seen after the reset (both Dec 9 regressions), restarted Claude, racing refreshes, backoff, PID reuse, second server, built-in armed (continues / never continues) |
