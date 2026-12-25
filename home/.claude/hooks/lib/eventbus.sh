#!/bin/bash
# Shared setup for every hook that talks to the agent-event-bus.
#
# This file is meant to be SOURCED, not executed. It loads ~/.extra and provides:
#   eb                 func: agent-event-bus-cli, pointed at AGENT_EVENT_BUS_URL if set
#   eb_have_deps       func: returns 0 iff agent-event-bus-cli AND jq are present
#   eb_repo_name       func: the repo name behind a directory, as used in repo:<name>
#   eb_fetch_events    func: the incremental event read
#   EB_EXCLUDE         canonical denylist of noisy event types
#
# The last two keep prompt-events.sh (consumes) and drain-directed-events.sh
# (peeks, then consumes) from diverging.
#
# Symlink note: bootstrap symlinks the whole hooks/ dir, so lib/ rides along.
# Hooks source this via: "${0%/*}/lib/eventbus.sh".
#
# Callers run under `set -euo pipefail`; this lib must be safe under it.

# Source user's environment for AGENT_EVENT_BUS_URL, defensively (PR #314 pattern).
# ~/.extra is user-edited and untracked; a stray unset var or non-zero line must
# not abort the hook under set -euo pipefail.
if [[ -f ~/.extra ]]; then
    set +eu
    # shellcheck source=/dev/null
    source ~/.extra
    set -eu
fi

# Run the CLI against AGENT_EVENT_BUS_URL if set (e.g. remote Tailscale endpoint).
eb() {
    if [[ -n "${AGENT_EVENT_BUS_URL:-}" ]]; then
        agent-event-bus-cli --url "$AGENT_EVENT_BUS_URL" "$@"
    else
        agent-event-bus-cli "$@"
    fi
}

# Usage: eb_repo_name DIR
# Worktrees report their main repo's name. Falls back to the directory's name.
eb_repo_name() {
    local dir="$1" common top=""
    # Absolute in worktrees, relative in regular repos
    common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) || common=""
    if [[ "$common" == /* ]]; then
        top=$(dirname "$common")
    elif [[ -n "$common" ]]; then
        top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=""
    fi
    basename "${top:-$dir}"
}

# Canonical denylist of noisy event types. Both hooks MUST use this one list.
#
# Why not the bus's server-side --min-level (agent-event-bus#129)? The drain
# hook's bounded consume (peek N filtered events, then consume with
# --limit N) relies on --exclude being CLIENT-side: the server's --limit and
# the peeked count then refer to the same raw event window. --min-level
# filters server-side BUT the raw batch still advances the cursor, so a
# consume bounded to the filtered count would advance past a different raw
# window than the peek saw - risking consumed-but-never-surfaced events.
# Migrate to --min-level only once the bus grows an explicit cursor-ack
# primitive (advance-to <id>); until then this list must stay in sync with
# the bus's lifecycle level (EVENT_TYPE_SIGNAL_LEVELS in server.py).
EB_EXCLUDE="session_registered,session_unregistered,ci_watching,task_started,ci_rerun,parallel_work_started"

# Graceful-degradation guard: caller should `eb_have_deps || exit 0`.
# Returns 0 iff both the CLI and jq are available.
eb_have_deps() {
    command -v agent-event-bus-cli >/dev/null 2>&1 && command -v jq >/dev/null 2>&1
}

# Fetch events for a session via the CLI.
#
# Usage: eb_fetch_events SESSION_ID PEEK FORMAT ORDER [LIMIT]
#   SESSION_ID  required (used for cursor tracking; client-id == session-id)
#   PEEK        "peek" -> non-consuming (--peek); anything else -> consuming
#   FORMAT      "json" -> --json; anything else -> default text rendering
#   ORDER       "asc" | "desc" (default asc)
#   LIMIT       max events to fetch (default 20). A consuming read advances the
#               cursor past everything it returns — pass the exact count you
#               intend to consume when bounding to a previously peeked set.
#
# Always uses --resume so the server tracks the per-session high-water cursor.
# JSON output is a top-level object: {"events":[{id,event_type,payload,
# channel,session_id}, ...], "next_cursor": ...}. Text output is the CLI's human format.
# Emits the CLI's stdout on success; empty string on any failure (never errors).
eb_fetch_events() {
    local session_id="$1" peek="${2:-consume}" format="${3:-text}" order="${4:-asc}" limit="${5:-20}"
    local flags=(--resume --session-id "$session_id" --order "$order" --exclude "$EB_EXCLUDE" --timeout 200 --limit "$limit")
    [[ "$peek" == "peek" ]] && flags+=(--peek)
    [[ "$format" == "json" ]] && flags+=(--json)
    eb events "${flags[@]}" 2>/dev/null || true
}
