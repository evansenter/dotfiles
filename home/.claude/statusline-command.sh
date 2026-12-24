#!/usr/bin/env bash
# Claude Code status line:
#   [repo/session]:branch ✓/✗/↻ →#issues ● model context%
#
# Claude Code sends the repo, worktree, PR number and context use as JSON on
# stdin (https://code.claude.com/docs/en/statusline). Two things come from
# elsewhere: the session name, which session-start.sh caches, and the PR's CI
# status and linked issues, which a background `gh` call caches.
#
# Try it: echo '{"workspace":{"current_dir":"'"$PWD"'"}}' | ~/.claude/statusline-command.sh

input=$(cat)
[[ -z "$input" ]] && exit 1

# \x1f, not a tab: `read` merges consecutive tabs, so an empty field would shift the rest
IFS=$'\x1f' read -r cwd worktree host owner repo pr session_id model context_pct < <(
    jq -r '[.workspace.current_dir, .workspace.git_worktree,
            .workspace.repo.host, .workspace.repo.owner, .workspace.repo.name,
            .pr.number, .session_id, (.model.display_name // .model.id),
            ((.context_window.used_percentage // 0) | floor)]
           | map(. // "" | tostring) | join("\u001f")' <<<"$input" 2>/dev/null
)
[[ -z "$cwd" ]] && exit 1

RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' BLUE=$'\e[34m'
MAGENTA=$'\e[35m' CYAN=$'\e[36m' GRAY=$'\e[90m' RESET=$'\e[0m'
cache_root="${TMPDIR:-/tmp}"

# link URL TEXT: clickable text (OSC 8), or plain text without a URL or with
# STATUSLINE_NO_LINKS set (see .exports)
link() {
    if [[ -n "$1" && -z "${STATUSLINE_NO_LINKS:-}" ]]; then printf '\e]8;;%s\e\\%s\e]8;;\e\\' "$1" "$2"; else printf '%s' "$2"; fi
}

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# --- [repo/session] ---
repo_url=""
[[ -n "$repo" ]] && repo_url="https://$host/$owner/$repo"
name="${cwd##*/}"
[[ -n "$worktree" ]] && name="${repo:-$name} ($worktree)"
line="[${CYAN}$(link "$repo_url" "$name")${RESET}"
if [[ -n "$session_id" ]]; then
    session_name=$(cat "$cache_root/claude-statusline/$session_id" 2>/dev/null)
    if [[ -n "$session_name" ]]; then
        line+="/${MAGENTA}${session_name}${RESET}"
    else
        line+="/${YELLOW}no-session${RESET}"
    fi
fi
line+="]"

# --- git: branch (unless default) and uncommitted changes ---
branch=$(git -C "$cwd" branch --show-current 2>/dev/null)
dirty=false
if git -C "$cwd" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    git -C "$cwd" diff --quiet HEAD 2>/dev/null || dirty=true
fi
[[ -n "$branch" && "$branch" != main && "$branch" != master ]] && line+=":${BLUE}${branch}${RESET}"

# --- PR: CI status and linked issues ---
# Refreshed in the background when older than 30s, so a slow or offline gh never
# delays the line. Touching the file first keeps renders from piling up calls.
ci="" issues=""
if [[ -n "$pr" && -n "$repo" ]] && command -v gh >/dev/null 2>&1; then
    cache_dir="$cache_root/claude-statusline-gh"
    cache="$cache_dir/${owner//\//_}_${repo}_${pr}"
    if (($(date +%s) - $(mtime "$cache") >= 30)); then
        mkdir -p "$cache_dir" && chmod 700 "$cache_dir" && touch "$cache"
        (
            # `pr checks` keeps only the newest run of each check. It exits non-zero
            # for failing or pending checks, so only `pr view` signals an error; that
            # empties the cache rather than leaving an old result on show.
            # The time limit keeps calls from piling up on a stalled network.
            limit=()
            for t in timeout gtimeout; do command -v $t >/dev/null && limit=("$t" 10) && break; done
            pr_args=("$pr" -R "$host/$owner/$repo")
            ci=$(${limit[@]+"${limit[@]}"} gh pr checks "${pr_args[@]}" --json bucket --jq '
                map(.bucket) | if length == 0 then "none"
                    elif any(. == "fail" or . == "cancel") then "fail"
                    elif any(. == "pending") then "pending"
                    else "pass" end')
            if issues=$(${limit[@]+"${limit[@]}"} gh pr view "${pr_args[@]}" --json body --jq '
                [.body // "" | scan("(?i)(?:fixes|closes|resolves|addresses) #([0-9]+)")[0]]
                | unique | join(" ")'); then
                printf '%s\n%s\n' "$ci" "$issues" >"$cache.$$"
            else
                : >"$cache.$$"
            fi
            mv -f "$cache.$$" "$cache"
        ) >/dev/null 2>&1 </dev/null &
    fi
    { read -r ci; read -r issues; } <"$cache" 2>/dev/null
fi
[[ -z "$issues" && "$branch" =~ (issue|fix|bug|feat|feature|closes|resolves)[-/]([0-9]+) ]] && issues="${BASH_REMATCH[2]}"

# The CI result is for the pushed commit, so hide it while there are local changes
if [[ "$dirty" == false ]]; then
    case "$ci" in
        pass) line+=" ${GREEN}✓${RESET}" ;;
        fail) line+=" ${RED}✗${RESET}" ;;
        pending) line+=" ${YELLOW}↻${RESET}" ;;
    esac
fi
if [[ -n "$issues" ]]; then
    links=""
    for n in $issues; do links+="${links:+,}$(link "${repo_url:+$repo_url/issues/$n}" "#$n")"; done
    line+=" ${CYAN}→${links}${RESET}"
fi
[[ "$dirty" == true ]] && line+=" ${YELLOW}●${RESET}"

# --- model and context use (yellow from 50%, red from 80%) ---
if [[ -n "$model" ]]; then
    color="$GRAY"
    ((context_pct >= 50)) && color="$YELLOW"
    ((context_pct >= 80)) && color="$RED"
    line+=" ${GRAY}${model}${RESET} ${color}${context_pct}%${RESET}"
fi

printf '%s' "$line"
