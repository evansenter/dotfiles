#!/bin/bash
# PostToolUseFailure hook: Detects recurring error patterns via event bus
#
# Input (via stdin): JSON with session_id, cwd, tool_name, tool_input, error, is_interrupt
# Output: JSON with additionalContext when recurring pattern detected (≥3 in 24h)
#
# Uses event bus as a cross-session error tally. Publishes error_pattern events,
# then queries for matches. If threshold met, injects context back to Claude.

set -euo pipefail

# shellcheck source=lib/eventbus.sh
source "${0%/*}/lib/eventbus.sh"

# Read input (must consume stdin before any exit)
INPUT=$(cat)

# Check for required dependencies
eb_have_deps || exit 0

# Parse input
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // ""')
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // ""')
ERROR=$(echo "$INPUT" | jq -r '.error // ""')
IS_INTERRUPT=$(echo "$INPUT" | jq -r '.is_interrupt // false')
CWD=$(echo "$INPUT" | jq -r '.cwd // ""')

[[ -z "$SESSION_ID" ]] && exit 0
[[ -z "$TOOL_NAME" ]] && exit 0
[[ -z "$ERROR" ]] && exit 0
[[ -z "$CWD" ]] && CWD="$PWD"

# Skip benign errors
[[ "$IS_INTERRUPT" == "true" ]] && exit 0

# Skip expected exploration errors
case "$TOOL_NAME:$ERROR" in
    Grep:*"No files found"*|Grep:*"No matches"*) exit 0 ;;
    Glob:*"No files found"*|Glob:*"No matches"*) exit 0 ;;
    Read:*"does not exist"*|Read:*"No such file"*) exit 0 ;;
esac

REPO_NAME=$(eb_repo_name "$CWD")

# Build pattern signature: tool_name + first 80 chars of error
ERROR_PREFIX="${ERROR:0:80}"
SIGNATURE="${TOOL_NAME}:${ERROR_PREFIX}"

# Publish error_pattern event to event bus
eb publish \
    --type="error_pattern" \
    --payload="$SIGNATURE" \
    --session-id="$SESSION_ID" \
    --channel="repo:${REPO_NAME}" \
    &>/dev/null || true # stdout must hold only the JSON below

# Query event bus for matching error_pattern events across ALL sessions
# Uses --channel (not --session-id) to get cross-session results
MATCH_COUNT=$(eb events --json \
    --channel="repo:${REPO_NAME}" \
    --include "error_pattern" \
    --limit 50 \
    --timeout 200 \
    2>/dev/null |
    # Whole signature: many errors share a first line such as "Exit code 1"
    jq --arg sig "$SIGNATURE" '[.events[] | select(.payload == $sig)] | length' 2>/dev/null) || MATCH_COUNT=0

# If threshold met, inject additionalContext (use jq for safe JSON escaping)
THRESHOLD=3
if [[ "${MATCH_COUNT:-0}" -ge "$THRESHOLD" ]]; then
    MESSAGE="Recurring error (${MATCH_COUNT} occurrences in recent sessions): ${TOOL_NAME} -- ${ERROR_PREFIX}. This pattern keeps happening. Consider investigating the root cause or creating a memory entry to prevent it."
    jq -n --arg msg "$MESSAGE" '{"hookSpecificOutput": {"hookEventName": "PostToolUseFailure", "additionalContext": $msg}}'
fi
