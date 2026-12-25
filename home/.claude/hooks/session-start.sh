#!/bin/bash
# Session start hook: Names the zellij tab after the directory
#
# Input (via stdin): JSON with session_id, transcript_path, cwd, permission_mode, source
# Output: None (zellij side effect only)

set -euo pipefail

cat >/dev/null # consume stdin

[[ -z "${ZELLIJ:-}" ]] && exit 0

DIR_NAME="${PWD##*/}"
if [[ "$PWD" == */.worktrees/* ]]; then
    worktree_parent="${PWD%/.worktrees/*}"
    DIR_NAME="${worktree_parent##*/} (${PWD##*/})"
fi
zellij action rename-tab "$DIR_NAME" >/dev/null 2>&1 || true
