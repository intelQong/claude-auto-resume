# claude-auto-resume

Automatically resume a [Claude Code](https://claude.com/claude-code) session after a usage limit resets.

When a session hits its 5-hour or weekly usage limit, `claude-auto-resume` reads the **exact reset time** that Claude Code itself reports, waits until **one minute after the reset**, then types `resume` and presses Enter in that session's terminal.

It's a single Bash script with no API calls, no credentials, and no daemon.

```
5h 41% ↻04:00 · 7d 18%                         normal
5h 100% ↻04:00 · 7d 18% · auto-resume 04:01    limit hit, resume scheduled
```

## Requirements

| Requirement | Why |
|---|---|
| Linux (or macOS with GNU `date`) | `date -d @epoch` is used for formatting |
| Claude Code with `rate_limits` in status line input | source of the exact reset time (verified on 2.1.339) |
| `tmux` | keystrokes are delivered with `tmux send-keys` |
| `jq` | parses the status line JSON |

> Claude Code must run **inside tmux**. Outside tmux the status line still works, but nothing gets scheduled.

## Install

```bash
git clone git@github.com:intelQong/claude-auto-resume.git ~/claude-auto-resume
~/claude-auto-resume/install.sh
```

The installer:
1. symlinks `statusline.sh` to `~/.claude/bin/statusline.sh`
2. sets `statusLine` in `~/.claude/settings.json` (backup saved as `settings.json.bak`)

Sessions that are already running pick up the new status line when settings reload. New sessions use it right away.

### Manual install

```bash
cp statusline.sh ~/.claude/bin/ && chmod +x ~/.claude/bin/statusline.sh
```

Then add the following to `~/.claude/settings.json`:

```json
"statusLine": { "type": "command", "command": "~/.claude/bin/statusline.sh" }
```

## Usage

There's nothing to run. Use Claude Code in tmux as usual. When a limit is reached:

- the status line shows `auto-resume HH:MM` (reset time + 1 minute)
- at that minute, `resume` + Enter is typed into the pane

To cancel a pending resume, run:

```bash
kill "$(cut -d' ' -f2 "${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-<pane-number>)"; rm "${XDG_RUNTIME_DIR:-$HOME/.cache}"/claude-auto-resume/pane-<pane-number>
```

The pane number is `$TMUX_PANE` without the `%`.

## Testing

```bash
./test.sh   # prints PASS
```

The test starts a fake `claude` process in a throwaway tmux session and reports a limit that reset 52 seconds ago. It then checks two things: that `resume` arrives in the pane about 8 seconds later, and that a repeated status line update doesn't schedule a second job.

## Documentation

See [docs/how-it-works.md](docs/how-it-works.md) for the design, data flow, edge cases, and known limits.

## Uninstall

```bash
jq 'del(.statusLine)' ~/.claude/settings.json > ~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json
rm ~/.claude/bin/statusline.sh
```
