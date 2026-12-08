# claude-auto-resume

Auto-resume a blocked [Claude Code](https://claude.com/claude-code) session **60s after its usage limit resets**, using the exact reset epoch Claude Code already exposes to status line scripts.

- ~40 lines of Bash · deps: `bash`, `jq`, `tmux`, GNU `date`
- no API calls, no tokens, no daemon, no cron
- per-pane: multiple concurrent Claude sessions are handled independently

```
5h 41% ↻04:00 · 7d 18%                          # normal
5h 100% ↻04:00 · 7d 18% · auto-resume 04:01     # blocked → "resume⏎" typed at 04:01
```

## Quick start

```bash
git clone git@github.com:intelQong/claude-auto-resume.git ~/claude-auto-resume
cd ~/claude-auto-resume
./install.sh   # symlinks statusline.sh → ~/.claude/bin/, sets statusLine in ~/.claude/settings.json
./test.sh      # e2e check in a throwaway tmux session → PASS
```

Run `claude` inside tmux. That's it.

<details>
<summary>Manual install</summary>

```bash
install -Dm755 statusline.sh ~/.claude/bin/statusline.sh
jq '.statusLine={"type":"command","command":"~/.claude/bin/statusline.sh"}' \
  ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
```
</details>

## How it works

```
claude ──stdin JSON──▶ statusline.sh ──(window ≥100%)──▶ setsid waiter ──(resets_at+60s)──▶ tmux send-keys "resume" Enter
```

1. **Input.** Claude Code runs the `statusLine` command on each UI update and passes session JSON on stdin. The relevant part:

   ```json
   "rate_limits": {
     "five_hour": { "used_percentage": 100, "resets_at": 1796767200 },
     "seven_day": { "used_percentage": 18,  "resets_at": 1796781600 }
   }
   ```

   `resets_at` is a Unix epoch taken from the API's rate-limit headers, so the reset time is exact, not scraped from the "resets at 5pm" text.

2. **Target.** `target = max(resets_at)` over windows with `used_percentage >= 100`. If both windows are full, the script waits for the later one. `fire = target + 60`.

3. **Routing.** The status line process inherits `$TMUX_PANE` from Claude Code, so the keystrokes go to the pane that's blocked.

4. **Waiter.** A detached `setsid bash` polls `date +%s` once per second until `fire`. This keeps it accurate to about 1s across VM suspend and NTP clock changes. Before typing, it checks that `#{pane_current_command} == claude`. It then sends `resume` and Enter as two `send-keys` calls 300 ms apart, so the TUI doesn't treat them as a paste.

5. **Dedup.** Each pane has a marker file containing `<fire_epoch> <waiter_pid>`. If a refresh computes the same fire time, nothing happens. If the fire time changed, the old waiter is killed (after checking the PID is numeric) and a new one replaces it.

Full design notes and edge cases: [`docs/how-it-works.md`](docs/how-it-works.md).

## State

| Path | Content |
|---|---|
| `${XDG_RUNTIME_DIR:-~/.cache}/claude-auto-resume/` | private state dir, mode `700` |
| `…/pane-<N>` | `<fire_epoch> <waiter_pid>` for tmux pane `%N`; removed after firing |

The state dir is per-user on purpose: a world-writable `/tmp` would let other users plant markers or PIDs.

## Layout

```
statusline.sh          status line renderer + scheduler + waiter
install.sh             symlink + settings.json registration (writes settings.json.bak)
test.sh                e2e: fake `claude` in tmux, asserts single job + keystroke delivery
docs/how-it-works.md   design, data flow, edge cases
```

## Debugging

```bash
# render only (no scheduling: under 100%)
echo '{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":'$(( $(date +%s) + 3600 ))'}}}' | ./statusline.sh

# pending jobs
grep . "${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-* 2>/dev/null

# cancel a pending job for pane %N
f="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume/pane-N"; kill "$(cut -d' ' -f2 "$f")"; rm "$f"
```

To see the exact payload your Claude Code version sends, temporarily set `statusLine.command` to `tee /tmp/sl.json`.

## Limitations

- **Requires tmux.** Outside tmux the status line still renders, but nothing is scheduled.
- **Doesn't survive a reboot.** The waiter and the state dir are lost; send any message manually after the reset.
- **Subscription only.** API-key sessions have no `rate_limits`, which read as `0%`, so the script never fires.
- **Depends on a status line refresh.** Scheduling happens the next time Claude Code redraws the status line after the limit is hit.
- **Tested against Claude Code 2.1.339.** Older builds without `rate_limits` degrade to a plain status line.

## Uninstall

```bash
jq 'del(.statusLine)' ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
rm ~/.claude/bin/statusline.sh
```
