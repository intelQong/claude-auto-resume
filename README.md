# claude-auto-resume

Auto-resume a [Claude Code](https://claude.com/claude-code) session that was **stopped by its usage limit**, **60s after the limit resets**, using the exact reset epoch Claude Code already exposes to status line scripts. Sessions that still have usage left are never touched.

- ~40 lines of Bash · deps: `bash`, `jq`, `tmux`, GNU `date`
- no API calls, no tokens, no daemon, no cron
- per-pane, per-tmux-server: every Claude session in every tmux session is handled independently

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
claude ──stdin JSON──▶ statusline.sh ──(stopped by limit?)──▶ setsid waiter ──(resets_at+60s, still stopped?)──▶ tmux send-keys "resume" Enter
```

1. **Input.** Claude Code runs the `statusLine` command on each UI update and passes session JSON on stdin. The relevant part:

   ```json
   "rate_limits": {
     "five_hour": { "used_percentage": 100, "resets_at": 1796767200 },
     "seven_day": { "used_percentage": 18,  "resets_at": 1796781600 }
   }
   ```

   `resets_at` is a Unix epoch taken from the API's rate-limit headers, so the reset time is exact, not scraped from the "resets at 5pm" text.

2. **Gate: was Claude actually stopped?** The payload also carries `transcript_path`. When Claude stops on a usage limit, its transcript gets an assistant entry with `"error": "rate_limit"`. The script only acts if the **last user/assistant entry** is that error. A window at 100% alone isn't enough: if you're still working, for example on extra usage, nothing is scheduled.

3. **Target.** `target = max(resets_at)` over windows with `used_percentage >= 100`. If both windows are full, it waits for the later one. If Claude was stopped but no window reports ≥100% (rounding or missing data), it falls back to the next upcoming `resets_at`. If that guess is wrong, the resume hits the limit again and reschedules itself. `fire = target + 60`. The fire time is **computed once per limit error** (keyed by the error entry's `uuid`) and never moved by later refreshes. At the reset itself, Claude Code reports the old window as 0% with a past `resets_at`, so recomputing then would wrongly jump to the next (weekly) reset.

4. **Routing.** The status line process inherits `$TMUX` (server socket) and `$TMUX_PANE` from Claude Code. Every tmux call uses `-S <socket>`, so keystrokes reach the right pane on the right server, including sessions on separate servers (`tmux -L …`).

5. **Waiter.** A detached `setsid bash` polls `date +%s` once per second until `fire`, which keeps it accurate to about 1s across VM suspend and NTP clock changes. Before typing it re-checks two things: the pane still runs the same program it ran at scheduling time, and the transcript still ends in the *same* limit error. If either fails, nothing is typed. It sends `resume` and Enter as two `send-keys` calls 300 ms apart, so the TUI doesn't treat them as a paste.

6. **Dedup and cancel.** Each pane has a marker file containing `<fire_epoch> <waiter_pid> <error_uuid>`. While that waiter is alive and the transcript still ends in that error, refreshes change nothing. A *new* limit error replaces the old waiter (after checking the PID is numeric). If a refresh shows the session is no longer stopped, for example because you continued manually, the pending waiter is killed.

Full design notes and edge cases: [`docs/how-it-works.md`](docs/how-it-works.md).

## State

| Path | Content |
|---|---|
| `${XDG_RUNTIME_DIR:-~/.cache}/claude-auto-resume/` | private state dir, mode `700` |
| `…/pane-<server>-<N>` | `<fire_epoch> <waiter_pid> <error_uuid>` for pane `%N` on tmux server `<server>` (socket name); removed after firing or cancel |

The state dir is per-user on purpose: a world-writable `/tmp` would let other users plant markers or PIDs.

## Layout

```
statusline.sh          status line renderer + scheduler + waiter
install.sh             symlink + settings.json registration (writes settings.json.bak)
test.sh                e2e on throwaway tmux servers: blocked / not blocked / continued / reset refresh / 2nd server
docs/how-it-works.md   design, data flow, edge cases
```

## Debugging

```bash
# render only (no scheduling: under 100%)
echo '{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":'$(( $(date +%s) + 3600 ))'}}}' | ./statusline.sh

# pending jobs
grep . "${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-* 2>/dev/null   # pane-<server>-<N>: <fire_epoch> <pid> <error_uuid>

# is a session stopped on the limit? (prints rate_limit if so)
tail -n 200 ~/.claude/projects/<project>/<session>.jsonl | jq -Rrs '[split("\n")[] | fromjson? | select(.type=="user" or .type=="assistant")] | last | .error // "-"' 

# cancel a pending job for pane %N on the default server
f="${XDG_RUNTIME_DIR:-$HOME/.cache}/claude-auto-resume/pane-default-N"; kill "$(cut -d' ' -f2 "$f")"; rm "$f"
```

To see the exact payload your Claude Code version sends, temporarily set `statusLine.command` to `tee /tmp/sl.json`.

## Limitations

- **Requires tmux.** Outside tmux the status line still renders, but nothing is scheduled.
- **Doesn't survive a reboot.** The waiter and the state dir are lost; send any message manually after the reset.
- **Subscription only.** API-key sessions have no `rate_limits`, which read as `0%`, so the script never fires.
- **Depends on the transcript format.** The "stopped" check relies on Claude Code writing `"error":"rate_limit"` to the session transcript (verified on real transcripts from 2.1.339).
- **Depends on a status line refresh.** Scheduling happens the next time Claude Code redraws the status line after the limit is hit.
- **Tested against Claude Code 2.1.339.** Older builds without `rate_limits` degrade to a plain status line.

## Uninstall

```bash
jq 'del(.statusLine)' ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
rm ~/.claude/bin/statusline.sh
```
