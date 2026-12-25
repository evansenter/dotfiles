#!/bin/bash
# Full install tests: run the real bootstrap.sh and uninstall.sh against an
# empty HOME, to catch bugs in how the steps fit together. test-bootstrap.sh
# covers the steps one at a time.
#
# Run with: ./tests/test-install.sh (part of `make test-bootstrap`)

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT

FAILED=0
CHECKS=0
check() { # NAME COMMAND...
    local name="$1"
    shift
    ((++CHECKS))
    if "$@"; then
        echo $'\e[32m✓\e[0m' "$name"
    else
        echo $'\e[31m✗\e[0m' "$name"
        ((++FAILED))
    fi
}

# Stand-ins for everything that reaches past HOME: the network, launchd, package
# managers, cron and the login shell. Exported functions, not a PATH directory,
# because bootstrap puts Homebrew at the front of PATH and would find the real
# ones. Each logs its call to $CALLS.
cat > "$WORK/stubs.sh" <<'STUBS'
_log() { echo "$*" >> "$CALLS"; }
for tool in brew npm npx gcloud launchctl crontab chsh sudo git gh cargo pip3 defaults killall \
    bat batcat obsidian-mcp-server; do
    eval "$tool() { _log $tool \"\$@\"; }"
    export -f "${tool?}"
done
curl() {
    _log curl "$@"
    while [[ $# -gt 0 ]]; do
        [[ "$1" == -o ]] && echo stub > "$2"
        shift
    done
    # Like a dropped connection: a partial file, then an error
    [[ -z "${CURL_FAILS:-}" ]] || return 22
}
# Remember what was registered, so a second run sees it
_registry() {
    local tool="$1"
    shift
    _log "$tool" "$@"
    if [[ "$1 $2" == "mcp list" ]]; then
        cat "$HOME/.$tool-mcp" 2>/dev/null || true
    elif [[ "$1" == mcp ]]; then
        case "$*" in
            *" github "*) echo "github: stub" >> "$HOME/.$tool-mcp" ;;
            *" obsidian "*) echo "obsidian: stub" >> "$HOME/.$tool-mcp" ;;
        esac
    fi
}
claude() { _registry claude "$@"; }
agy() { _registry agy "$@"; }
ya() { _log ya "$@"; [[ "$*" != "pkg list" ]] || echo catppuccin-mocha; }
export -f _log curl _registry claude agy ya
STUBS

# run HOME HOSTNAME SCRIPT [ARGS...]: a clean environment, so nothing from this
# machine (tokens, INSTALL_AI, the real HOME) leaks in, and an unexpected prompt
# fails instead of hanging.
run() {
    local home="$1" host="$2"
    shift 2
    env -i HOME="$home" HOSTNAME="$host" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        INSTALL_AI=true CALLS="$WORK/calls" CURL_FAILS="${CURL_FAILS:-}" \
        /bin/bash -c 'source "$1"; shift; exec "$@"' _ "$WORK/stubs.sh" "$@" > "$WORK/out" 2>&1 < /dev/null
}

links() { find "$1" -type l -exec sh -c 'for l; do echo "$l -> $(readlink "$l")"; done' _ {} + | sort; }

home_files_linked() {
    local home="$1" file ok=0
    while IFS= read -r file; do
        [[ "$(readlink "$home/${file#home/}")" == "$REPO/$file" ]] || { echo "  not linked: $file"; ok=1; }
    done < <(git -C "$REPO" ls-files home | grep -vE '^home/\.claude/(hooks|commands|contrib|agents|skills)/')
    for file in hooks commands contrib agents skills; do
        [[ "$(readlink "$home/.claude/$file")" == "$REPO/home/.claude/$file" ]] || { echo "  not linked: .claude/$file"; ok=1; }
    done
    return $ok
}

no_dangling_links() {
    local bad
    bad=$(find "$1" -type l ! -exec test -e {} \; -print)
    [[ -z "$bad" ]] || { echo "  $bad"; return 1; }
}

themes_linked() {
    # Themes need the submodules, which a fresh worktree doesn't have
    [[ -d "$REPO/vendor/bat-catppuccin/themes" ]] || { echo "  (skipped: submodules not checked out)"; return 0; }
    [[ -e "$1/.config/bat/themes/Catppuccin Mocha.tmTheme" && -e "$1/.config/btop/themes/catppuccin_mocha.theme" &&
        -e "$1/.config/eza/theme.yml" && -e "$1/.config/glamour/catppuccin-mocha.json" ]]
}

agents_installed() { # HOME LABEL...
    local home="$1" label plist
    shift
    [[ "$(uname)" == Darwin ]] || { [[ ! -d "$home/Library/LaunchAgents" ]]; return; }
    for label in "$@"; do
        plist="$home/Library/LaunchAgents/$label.plist"
        [[ -f "$plist" ]] && ! grep -q __HOME__ "$plist" || { echo "  bad or missing: $label"; return 1; }
        grep -q "launchctl bootstrap .*$label" "$WORK/calls" || { echo "  not loaded: $label"; return 1; }
    done
}

fresh_home() {
    H="$WORK/$1"
    mkdir -p "$H"
    : > "$WORK/calls"
}

installs() { run "$@" "$REPO/bootstrap.sh" -f || { sed 's/^/  /' "$WORK/out" | tail -15; return 1; }; }

repo_state=$(git -C "$REPO" status --porcelain)

echo "=== laptop: fresh install ==="
fresh_home laptop
echo "mine" > "$H/.zshrc"
check "completes" installs "$H" laptop
check "links every file in home/, replacing existing ones" home_files_linked "$H"
check "leaves no dangling links" no_dangling_links "$H"
check "links the themes" themes_linked "$H"
check "downloads the zellij plugins" test -s "$H/.config/zellij/plugins/zjstatus.wasm"
check "points at the gateway's session analytics" grep -q '"AGENT_SESSION_ANALYTICS_URL": "https://' "$H/.claude/settings.local.json"
check "registers the gateway's Obsidian server" grep -q 'claude mcp add .*https://.*/obsidian-mcp' "$WORK/calls"
check "registers the Antigravity servers" test "$(grep -c "agy mcp add" "$WORK/calls")" == 2
check "installs the LaunchAgents" agents_installed "$H" com.evansenter.trim-logs com.user.cargo-sweep
check "installs no packages without --pull" test -z "$(grep -E "^(brew|sudo|npm install)" "$WORK/calls")"
check "keeps gateway-only LaunchAgents off" test ! -e "$H/Library/LaunchAgents/com.evansenter.check-services.plist"

echo "=== laptop: second run ==="
before=$(links "$H")
: > "$WORK/calls"
check "completes" installs "$H" laptop
check "changes no links" test "$before" == "$(links "$H")"
check "downloads, registers and reloads nothing" test -z "$(grep -E '^(curl|launchctl)|mcp add' "$WORK/calls")"

echo "=== laptop: uninstall ==="
uninstalls() { run "$H" laptop /bin/bash -c 'printf y | "$1"' _ "$REPO/uninstall.sh"; }
check "completes" uninstalls
check "removes every link to this repo" test -z "$(links "$H" | grep -F "$REPO")"
check "removes the LaunchAgents" test -z "$(find "$H/Library/LaunchAgents" -type f 2>/dev/null)"

echo "=== gateway ==="
fresh_home gateway
check "completes" installs "$H" mac-mini
check "uses local services" test ! -e "$H/.claude/settings.local.json"
check "registers the local Obsidian server" grep -q 'claude mcp add .*http://localhost' "$WORK/calls"
check "installs the gateway LaunchAgents" agents_installed "$H" com.evansenter.check-services \
    com.evansenter.check-review-tokens com.evansenter.obsidian-mcp

echo "=== downloads failing ==="
fresh_home offline
CURL_FAILS=1
check "completes" installs "$H" laptop
check "still reaches the later steps" agents_installed "$H" com.evansenter.trim-logs
check "leaves no partial plugins" test -z "$(ls -A "$H/.config/zellij/plugins")"
CURL_FAILS=""

check "leaves the repo as it was" test "$repo_state" == "$(git -C "$REPO" status --porcelain)"

echo "========================================"
echo "Checks: $CHECKS | Failed: $FAILED"
[[ $FAILED -eq 0 ]]
