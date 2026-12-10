# Claude Utilities

Small, privacy-first utilities for [Claude Code](https://claude.com/claude-code), built on the status-line JSON Claude Code already exposes. No API calls, no tokens, no daemon, no cron. Optional: a live dashboard on your own Cloudflare Pages.

## What's included

- **Auto-resume** — resumes a session that was stopped by a usage limit, 60s after the limit resets.
- **Live dashboard (optional)** — your usage, pace and sessions on your own Cloudflare Pages site, updated within seconds. Self-hosted, opt-in; see [Live dashboard](#live-dashboard-optional).
- **Usage budget** — shows how much of each cap is left and the even pace that lasts until its reset, so one session doesn't burn through the weekly limit.

```
5h 41% ↻04:00 · 7d 18% · left 5h 59% @29.5%/h 7d 82% @3.4%/5h                    # normal
5h 100% ↻04:00 · 7d 10% · left 5h 0% @0%/h 7d 90% @3.8%/5h · auto-resume 04:01   # blocked
```

- one Bash script · deps: `bash` 5+, `jq`, `tmux`, GNU `date`, `ps` (procps)
- per-pane, per-tmux-server: every Claude session in every tmux session is handled independently

### Auto-resume

**Built-in first, this script as backup.** `install.sh` also turns on Claude Code's own auto-continue (`autoContinueAtUsageLimit`, shown in `/config` as "Continue automatically at usage limit"). When the built-in is armed, the script gives it up to 5 minutes after reset + 60s and only types `resume` if the session is still stopped. When the built-in isn't available (it's gated per account), the script resumes at reset + 60s as usual.

## Quick start

```bash
git clone git@github.com:intelQong/claude-auto-resume.git ~/claude-auto-resume
cd ~/claude-auto-resume
./install.sh   # symlinks statusline.sh → ~/.claude/bin/; sets statusLine + autoContinueAtUsageLimit
./test.sh      # parser checks + e2e scenarios on throwaway tmux servers → ALL PASS
```

Run `claude` inside tmux. That's it.

<details>
<summary>Manual install</summary>

```bash
install -Dm755 statusline.sh ~/.claude/bin/statusline.sh
jq '.statusLine={"type":"command","command":"~/.claude/bin/statusline.sh"} | .autoContinueAtUsageLimit=true' \
  ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
```
</details>

## How it works

### Usage budget (automatic, local)

The status line computes a budget from the same rate-limit fields (no extra calls/data). For each window (5h and 7d), with `U` = used %, `R` = `resets_at`, `t` = now:

```
left = 100 - clamp(U, 0, 100)        (100 if R has already passed: the window is fresh)
T    = R - t                          (seconds until reset)
pace = left × min(P, T) / T           (P = 1h for the 5h cap, 5h for the 7d cap; only when T > 0)
```

Displayed as `left 5h <left>% @<pace>%/h 7d <left>% @<pace>%/5h`.

- **`pace` is the even spend that uses exactly what's left by the reset**: stay at or under `@x%/h` and the 5h cap won't run out; average `@y%/5h` of the weekly cap per 5 hours and the week lasts. When the reset is closer than `P`, pace is capped at `left` (you can't spend more than remains).
- **Two units, never mixed:** 5h numbers are % of the 5-hour cap, 7d numbers % of the 7-day cap. Absolute cap sizes aren't exposed, so no combined "safe %" is claimed.

### Auto-resume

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

3. **Target, decided once per limit error.** Sources, in order:
   1. `max(resets_at)` over windows with `used_percentage >= 100`. This is exact; if both windows are full, it uses the later one.
   2. The limit message's own time, for example `resets 4am (Asia/Dhaka)`, resolved relative to the error's timestamp and snapped to the matching `resets_at`.
   3. The next upcoming `resets_at`.

   `fire = target + 60`, and a target already in the past fires immediately. The result is locked to the error entry's `uuid`, so later refreshes never move it. At the reset itself, Claude Code reports the old window as 0% with a past `resets_at`. Recomputing at that point is what pushed a 04:01 resume to 08:01 on Dec 9.

4. **Routing.** The status line process inherits `$TMUX` (server socket) and `$TMUX_PANE` from Claude Code. Every tmux call uses `-S <socket>`, so keystrokes reach the right pane on the right server, including sessions on separate servers (`tmux -L …`).

5. **Waiter.** A detached `setsid bash` checks `$EPOCHSECONDS` once per second until `fire`, which keeps it accurate to about 1s across VM suspend and NTP clock changes. Before typing it checks three things, and types nothing if any fails:
   1. Its PID is still the one in the marker. A duplicate waiter from racing refreshes exits silently.
   2. The pane's foreground process group (`ps -o tpgid=` of `#{pane_pid}`) is the one recorded at scheduling time. A Claude you quit and restarted in the same pane is a different process.
   3. The transcript still ends in the *same* limit error.

   **Defer to the built-in.** If the built-in's banner (`set to continue automatically`, `Continuing automatically`, `Continuing shortly`) is on screen at fire time, the waiter keeps checking the transcript each second for up to `CAR_GRACE` seconds (default 300). If the built-in continues in that time, the script types nothing.

   It sends `resume` and Enter as two `send-keys` calls 300 ms apart, so the TUI doesn't treat them as a paste.

6. **Dedup, cancel, backoff.** Each pane has a marker file containing `<fire_epoch> <waiter_pid> <error_uuid> <waiter_start_time>`. While that waiter is alive and the transcript still ends in that error, refreshes change nothing. A *new* limit error replaces the old waiter. If a refresh shows the session is no longer stopped (for example, you continued manually), the pending waiter is killed.
   - **Safe kills:** a PID is only killed if its start time in `/proc/<pid>/stat` matches the one recorded in the marker. PID + start time identify one process for good, so a reused PID is never touched.
   - **Backoff:** if a resume typed in the last 10 minutes was rejected again, the next one waits at least 10 minutes instead of retrying every minute.

Full design notes and edge cases: [`docs/how-it-works.md`](docs/how-it-works.md).

## Live dashboard (optional)

`statusline.sh` can post each usage sample to an endpoint you host, so you can watch your limits from any device. It is off unless `~/.config/claude-auto-resume/sync.curl` exists. This repo ships only the sender; the dashboard is yours.

**What is sent** (JSON `POST`, when a value changes, else every 60s as a heartbeat; in the background, 5s timeout, never blocking the status line):

```json
{"host":"devbox","session":"a1b2c3d4","project":"my-app","p5":41,"r5":1796767200,"p7":18,"r7":1797200000,"blocked":false,"resume":0}
```

`session` is the first 8 characters of the session id, `project` the working folder's name, `p5`/`p7` used %, `r5`/`r7` reset times (Unix seconds), `blocked`/`resume` the auto-resume state. Nothing from your conversations.

**`sync.curl`** is a [curl config file](https://everything.curl.dev/cmdline/configfile.html): the endpoint and its auth headers. Secrets stay in that file (keep it `chmod 600`), never on the command line, and nothing in it is executed:

```
url = "https://<your-project>.pages.dev/api/usage"
header = "CF-Access-Client-Id: <service token id>"
header = "CF-Access-Client-Secret: <service token secret>"
```

**Recommended host: Cloudflare Pages + D1 + Zero Trust (all free tier).**

1. Make a Pages project with one Pages Function at `functions/api/usage.js` and a D1 database bound as `DB`. The function stores `POST`ed samples, and answers `GET ?after=<id>` with newer samples so the page can poll every few seconds. Add a static `index.html` that renders them.
2. Put the whole site behind **Cloudflare Access** (Zero Trust → Access → Applications → Self-hosted). Cover both `<project>.pages.dev` and `*.<project>.pages.dev`, or per-deployment URLs bypass it. Add two policies:
   - *Allow*: your email, for you in the browser.
   - *Service Auth*: a service token, for `statusline.sh`. Its id and secret go in `sync.curl` as above.
3. In the function, verify the `Cf-Access-Jwt-Assertion` header against your team's certs (`https://<team>.cloudflareaccess.com/cdn-cgi/access/certs`) and the application's AUD tag. A gap in the Access setup then fails closed instead of exposing data.
4. Keep account-specific values (database id, team name, AUD) in the Pages project settings or your own untracked config, not in a public repo.

Any other endpoint works too: anything that accepts the JSON above with the headers in `sync.curl`.

## State

| Path | Content |
|---|---|
| `${XDG_RUNTIME_DIR:-~/.cache}/claude-auto-resume/` | private state dir, mode `700` |
| `…/pane-<server>-<N>` | `<fire_epoch> <waiter_pid> <error_uuid> <waiter_start_time>` for pane `%N` on tmux server `<server>` (socket name); removed after firing or cancel |
| `…/pane-<server>-<N>.fired` | touched when a resume is typed; drives the 10-minute backoff |
| `…/sync-<session>` | last time + body posted to your dashboard (only with `sync.curl`); pruned after a day |

The state dir is per-user on purpose: a world-writable `/tmp` would let other users plant markers or PIDs.

## Layout

```
statusline.sh          status line renderer + scheduler + waiter
install.sh             symlink + settings.json registration (writes settings.json.bak)
test.sh                message-time parser checks + 15 e2e scenarios on throwaway tmux servers
docs/how-it-works.md   design, data flow, edge cases
```

## Debugging

```bash
# render only (no scheduling: under 100%)
echo '{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":'$(( $(date +%s) + 3600 ))'}}}' | ./statusline.sh

# pending jobs
grep . "${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-* 2>/dev/null   # pane-<server>-<N>: <fire_epoch> <pid> <error_uuid> <start_time>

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
- **Message-time fallback covers one format.** It understands `resets 4am (TZ)` / `resets 10:40pm (TZ)`, the form used by all 65 limit messages in the author's transcripts. Other forms, such as a dated weekly reset, fall back to the next upcoming `resets_at`.
- **Unsent draft text.** If you left text in Claude's input box, `resume` is appended to it and sent with it.
- **Vim mode.** If Claude Code's vim mode is on and the input is in NORMAL mode, the keystrokes are read as vim commands.
- **Built-in auto-continue is gated per account.** In Claude Code 2.1.339 the `/config` entry and the "Wait here, then continue automatically…" choice in `/rate-limit-options` only appear when Anthropic enables the feature. Setting `autoContinueAtUsageLimit` has no effect until then, so the script does the resuming. Deferral is keyed on the banner text above, which hasn't been seen on a real limit hit yet.
- **Depends on a status line refresh.** Scheduling happens the next time Claude Code redraws the status line after the limit is hit.
- **Tested against Claude Code 2.1.339.** Older builds without `rate_limits` degrade to a plain status line.

## Uninstall

```bash
jq 'del(.statusLine)' ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
rm ~/.claude/bin/statusline.sh
```
