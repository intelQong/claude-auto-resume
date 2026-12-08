# How it works

## Overview

```
Claude Code ──(JSON on stdin, every status line refresh)──▶ statusline.sh
                                                              │
                         any window at 100%? ── no ──▶ print status line, exit
                                 │ yes
                                 ▼
                  target = latest resets_at among full windows
                  fire   = target + 60s
                                 │
             already scheduled for this pane at this time? ── yes ──▶ exit
                                 │ no
                                 ▼
          kill stale job (if any) → spawn detached waiter → write marker
                                                              │
                         waiter: poll wall clock every 1s until fire
                                 │
               pane still running `claude`? ── no ──▶ do nothing
                                 │ yes
                                 ▼
                  tmux send-keys "resume" ⏎  → remove marker
```

## 1. Where the reset time comes from

Claude Code runs the configured [status line](https://docs.claude.com/en/docs/claude-code/statusline) command whenever the conversation updates, and passes it a JSON document on stdin. That document includes the account's live rate-limit state:

```json
"rate_limits": {
  "five_hour": { "used_percentage": 100, "resets_at": 1796767200 },
  "seven_day": { "used_percentage": 18,  "resets_at": 1796781600 }
}
```

`resets_at` is a Unix epoch in seconds. Claude Code takes it from the API's rate-limit response headers. This makes it the authoritative reset time, so there's no need to scrape the "limit reached, resets at 5pm" message, which is rounded and depends on locale.

No API requests are made and no credentials are read. The script only uses data that Claude Code already gives to every status line.

## 2. Choosing the target time

Both windows are checked:

| 5-hour | 7-day | Resume at |
|---|---|---|
| 100% | < 100% | 5-hour `resets_at` + 60s |
| < 100% | 100% | 7-day `resets_at` + 60s |
| 100% | 100% | the **later** of the two + 60s |

If both windows are full, the 5-hour reset alone doesn't unblock the session, so the script waits for whichever reset comes last.

The extra 60 seconds covers clock skew between the VM and Anthropic's servers, and gives the limit time to clear on the server side.

## 3. Delivering the keystrokes

The status line command is a child process of Claude Code, so it inherits `$TMUX_PANE`, the ID of the pane that session is running in. The script uses that ID to send keys back to the right pane, even when several Claude sessions are open in different tabs.

At fire time:

```bash
tmux send-keys -t "$pane" -l resume   # literal text
sleep 0.3                              # let the TUI register the input
tmux send-keys -t "$pane" Enter
```

The text and Enter are sent separately, with a short pause between them. If they arrive in the same burst, the TUI can treat them as a paste and leave the Enter unsubmitted.

## 4. The waiter process

- **Detached:** it's started with `setsid` and its stdio is redirected, so it survives after the status line command exits and doesn't hold Claude Code's pipe open.
- **Wall-clock polling:** it checks `date +%s` every second instead of running `sleep <duration>` once. A single long sleep runs late if the VM is suspended or the clock is adjusted (NTP). Polling keeps the fire time within about 1 second of the target.
- **Safety check:** before typing, it confirms that the pane's foreground command is still `claude`. If the session was closed and the pane now runs a shell or an editor, nothing is typed.

## 5. De-duplication

The status line refreshes often, so the script must not start a new waiter on every refresh. Each pane has a marker file:

```
"${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-<pane-number>    →    "<fire-epoch> <waiter-pid>"
```

- If the marker shows the same fire time, the script does nothing.
- If it shows a different fire time (for example, the weekly window also filled up), the old waiter is killed and replaced.
- The waiter deletes the marker after it fires. The status line uses the marker to show `auto-resume HH:MM`.

## Edge cases and limits

| Situation | Behavior |
|---|---|
| Claude Code not inside tmux | Status line works; no resume is scheduled |
| Session closed before reset | Pane check fails, nothing is typed |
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
| `test.sh` | End-to-end test using a fake `claude` process in tmux |
