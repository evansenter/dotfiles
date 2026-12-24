#!/bin/bash
# Stop hook: runs every check that can block the end of a turn, one after
# another, and returns at most one block decision with all their reasons.
#
# Why one script: Claude Code runs the hooks for an event in parallel. As
# separate Stop hooks, drain-directed-events.sh could mark events as read and
# then lose out to the other hook's block, so nobody would see them.
#
# The drain runs last because it consumes what it surfaces: nothing slow may
# sit between that and printing the result. The insight check can wait up to 2s
# for the transcript, so keep it first even though that delays the drain.
#
# NEVER block the session on error: a check that fails counts as silent.

set -euo pipefail

INPUT=$(cat)
HOOKS_DIR=$(dirname "$0")

insight=$("$HOOKS_DIR/enforce-insight-publish.sh" <<<"$INPUT") || insight=""
events=$("$HOOKS_DIR/drain-directed-events.sh" <<<"$INPUT") || events=""

if [[ -n "$insight" && -n "$events" ]]; then
    # Both checks need jq to print anything, so it is available here.
    jq -s '{decision: "block", reason: (map(.reason) | join("\n\n"))}' <<<"$events$insight" ||
        printf '%s\n' "$events"
elif [[ -n "$events$insight" ]]; then
    printf '%s\n' "$events$insight"
fi

exit 0
