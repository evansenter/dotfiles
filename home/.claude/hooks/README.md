# Claude Code Hooks

Shell scripts that run at specific points in the Claude Code lifecycle. Configured in `settings.json` under the `hooks` key.

## Hook Lifecycle

| Event | Hooks |
|-------|-------|
| `SessionStart` | `session-start.sh` names the zellij tab |
| `UserPromptSubmit` | `zj-status.sh working` |
| `Notification` | `notification.sh` shows it in the zjstatus bar |
| `Stop` | `zj-status.sh waiting` |

`iterm-cc-status.sh` also runs on these and six other events (listed below). None of the hooks can block Claude.

## Hook Details

### session-start.sh
**Trigger:** `SessionStart`

**Purpose:** Rename the zellij tab to the directory name (with worktree format: `repo (branch)`).

**Input:** Consumes stdin (required) but doesn't use it.

**Output:** None (zellij side effect only)

---

### zj-status.sh
**Trigger:** `UserPromptSubmit` (with arg `working`), `Stop` (with arg `waiting`)

**Purpose:** Visual indicator of Claude's state via zjstatus notification pipe.

**Actions:**
- `working`: Send `⏳ working...` notification to zjstatus
- `waiting`: Clear zjstatus notification

**Input:** Consumes stdin (required) but doesn't use it. State passed as argument.

**Output:** None (zellij pipe commands only)

---

### iterm-cc-status.sh
**Trigger:** Every event iTerm2's integration registers on — `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `Notification`, `Stop`, `StopFailure`, `SubagentStop`.

**Purpose:** Guard for iTerm2's Claude Code status integration. iTerm2 installs `~/.config/iterm2/cc-status` (a symlink into `iTerm.app`) and writes direct calls to it into `settings.json`. Because `settings.json` is shared across machines, a direct call would fail on every event wherever iTerm2 isn't installed (Linux, SteamOS, other Macs).

**Actions:** If `cc-status` is executable, `exec` it with stdin and args untouched. Otherwise consume stdin and exit 0 silently. Override the path with `ITERM_CC_STATUS` (used by tests).

**Gotcha:** iTerm2 rewrites `settings.json` when it enables the integration: it reformats the file to `"key" : value` style and adds its own direct entries (`cc-status`, or `it2 handle-agent-hook` in newer versions, which is what `cc-status` runs, so keeping both reports every event twice). If that happens, drop iTerm's entries and keep this guard; `make test-hooks` fails while either is in `settings.json`, or if any of the events above loses its guard entry.

---

### notification.sh
**Trigger:** `Notification`

**Purpose:** Surface Claude Code notifications in the zjstatus bar — permission requests, idle "waiting for input" prompts, and background agent events (`agent_needs_input` / `agent_completed`, fired by background agents since CC v2.1.198).

**Actions:**
1. Exit silently if not inside zellij, jq is missing, or stdin isn't valid JSON
2. Parse `message` and optional `notification_type` from stdin JSON, truncating the message to 60 chars inside jq (codepoint-safe — bash slicing counts bytes under a C locale and can split multibyte chars)
3. Map to icon: `agent_completed` → ✅, permission prompts (`permission*` type, or "permission" in the raw input — permission notifications arrive untyped, and the match runs pre-truncation) → 🔐, everything else (incl. `agent_needs_input`) → 🔔
4. Send `zjstatus::notify::<icon> <message>` via zellij pipe

The notify slot is shared with `zj-status.sh` (working/waiting); notifications intentionally overwrite the working indicator. A mid-turn notification stays visible until the turn ends (`Stop` clears the slot; the next `UserPromptSubmit` rewrites it).

**Input JSON fields:** `session_id`, `cwd`, `message`, `notification_type` (background agent events only)

**Output:** None (zellij pipe side effect only)

**Exit code:** Always 0 (graceful degradation without zellij/jq, and on malformed input).

## Writing Hooks

### Requirements
- Must be executable (`chmod +x`)
- Must consume stdin (even if not used) to avoid broken pipe errors
- Should use `set -euo pipefail` for safety
- Should gracefully degrade if dependencies missing (jq, zellij)

### Input Format
All hooks receive JSON on stdin with at least:
```json
{
  "session_id": "uuid",
  "transcript_path": "/path/to/transcript.jsonl",
  "cwd": "/current/working/directory"
}
```

Additional fields vary by hook type.

### Output
- Text output is shown to Claude as context
- Use XML tags for structured data (e.g., `<build-status>`)
- Exit 0 for success (non-zero doesn't block Claude, but may show error)

### Testing
Run `make test-hooks` to test all hooks. Add tests for new hooks in `tests/test-hooks.sh`.

### Gotchas

**`SessionEnd` hooks get 1.5 seconds by default**, then are cancelled ("Hook cancelled" on exit). Set `"timeout"` on the hook in `settings.json` if it needs longer.

**jq multiline regex: prefer explicit alternation over `^`+`m` flag.** In jq 1.8.1, `scan("^pattern"; "m")` can silently fail to match at line starts, especially when `^` is near a character class. Use `match("(?:^|\\n)pattern"; "g")` instead — explicit newline alternation behaves reliably.

**"No-jq" tests: symlink `cat` + `bash` into a fake PATH, not an empty dir.** Every hook reads stdin via `cat`, which needs PATH to resolve before the `command -v jq` check runs. A truly empty PATH fails with `cat: command not found` (exit 127) before the graceful-degradation branch is reached. Fix:

```bash
local no_jq_dir="$TEST_TMP/no-jq"
mkdir -p "$no_jq_dir"
ln -sf "$(type -P cat)"  "$no_jq_dir/cat"
ln -sf "$(type -P bash)" "$no_jq_dir/bash"
env -i PATH="$no_jq_dir" HOME="$HOME" bash "$HOOKS_DIR/your-hook.sh"
```

`env -i` is load-bearing: without it, PATH inherits from the test shell, and on Debian/Ubuntu CI runners `/usr/bin/jq` would be found — the test then passes via an unrelated code path and masks regressions. Use `type -P`, not `command -v` — it bypasses shell aliases (your outer zsh may have `alias cat=bat` etc. that would break the symlink).

**Stop hooks race Claude Code's transcript writer.** If your Stop hook reads `transcript_path` and inspects the current turn's assistant output, the last `text` block may not be flushed yet when the hook runs. Empirically: 3 of 4 firings lose the race on a fast machine, with the hook seeing only the preceding `thinking` event. Any content-inspecting Stop hook needs quiescence detection before reading. A pattern that worked: poll `wc -l` every 100ms and, once the line count is stable for two samples, **gate on a content check** — keep waiting until the current turn actually contains an assistant `text` block. A line-count-only check is insufficient: a writer that hasn't started flushing the final block yet reads as "stable & empty" and the hook misses the insight. Hard-cap ~2s, but a turn that's been quiescent for ~500ms (5 stable samples) proceeds even without a text block, so pure `tool_use` turns aren't penalized. The content check is only run while the file looks settled (stable samples 2–4), bounding the per-poll `jq` cost.

## Configuration

The registrations live in the `hooks` key of [`settings.json`](../settings.json). Each event holds a list of entries, and every matching hook runs in parallel:

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "~/.claude/hooks/session-start.sh" }] }]
  }
}
```
