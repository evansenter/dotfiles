#!/bin/bash
# Tests for bootstrap.sh
#
# Run with: ./tests/test-bootstrap.sh
# Or via make: make test-bootstrap

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
BOOTSTRAP="$SCRIPT_DIR/../bootstrap.sh"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Colors
RED=$'\e[31m'
GREEN=$'\e[32m'
RESET=$'\e[0m'

pass() {
    ((++TESTS_PASSED))
    echo "${GREEN}✓${RESET} $1"
}

fail() {
    ((++TESTS_FAILED))
    echo "${RED}✗${RESET} $1"
    if [[ -n "${2:-}" ]]; then
        echo "  Error: $2"
    fi
}

run_test() {
    local name="$1"
    local cmd="$2"
    ((++TESTS_RUN))

    if eval "$cmd" 2>/dev/null; then
        pass "$name"
    else
        fail "$name" "Command failed"
    fi
}

# Assert none of the given files match a pattern.
#
# `! grep -qi pat f1 f2` would also invert grep's *error* exit (2, e.g. a file
# that has been renamed away), turning a broken guard into a silent pass. Check
# each file exists and grep them one at a time so the guard stays honest as the
# tree changes around it.
assert_no_match_in_files() {
    local pattern="$1"
    shift
    local file
    for file in "$@"; do
        # Distinguish "the tree moved under the guard" from "the pattern came
        # back" — run_test drops stderr, so this has to go to stdout.
        [[ -f "$file" ]] || { echo "  (guard target missing: $file)"; return 1; }
        if grep -qiE "$pattern" "$file"; then
            return 1
        fi
    done
    return 0
}

# ============================================================================
# Stale-link cleanup
# ============================================================================

# Runs "$2" in a subshell with bootstrap's real functions and HOME set to "$1".
_with_bootstrap() {
    (
        export HOME="$1" BOOTSTRAP_SOURCE_ONLY=1
        # shellcheck source=/dev/null
        source "$BOOTSTRAP"
        eval "$2"
    )
}

test_sweep_removes_only_our_dangling_links() {
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    local repo; repo="$(cd "$SCRIPT_DIR/.." && pwd -P)"
    local name; name="$(basename "$repo")"
    mkdir -p "$home/.bin" "$home/.hermes" "$home/.config/btop/themes" "$home/.config/mine"
    # Ours: dropped file, moved clone (home/ and vendor/), emptied directory
    ln -s "$repo/home/.gone" "$home/.gone"
    ln -s "/old/$name/home/.bin/gone" "$home/.bin/gone"
    ln -s "/old/$name/vendor/btop-catppuccin/themes/x.theme" "$home/.config/btop/themes/x.theme"
    ln -s "$repo/home/.hermes/config.yaml" "$home/.hermes/config.yaml"
    # Not ours, or still live
    ln -s "/Volumes/detached/notes" "$home/.config/mine/notes"
    ln -s "/old/$name/home/other" "$home/.config/mine/renamed"
    ln -s "$repo/home/.zshrc" "$home/.zshrc"
    echo real > "$home/.bin/script"

    _with_bootstrap "$home" sweep_dangling_symlinks >/dev/null || { rm -rf "$home"; return 1; }

    local ok=0 f
    for f in .gone .bin/gone .config/btop/themes/x.theme .hermes/config.yaml; do
        [[ -L "$home/$f" ]] && ok=1
    done
    [[ -d "$home/.hermes" ]] && ok=1
    for f in .config/mine/notes .config/mine/renamed .zshrc; do
        [[ -L "$home/$f" ]] || ok=1
    done
    [[ -f "$home/.bin/script" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_symlink_claude_dir_backs_up_real_dir() {
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    mkdir -p "$home/.claude/skills/mine"
    echo keep > "$home/.claude/skills/mine/SKILL.md"

    _with_bootstrap "$home" 'symlink_claude_dir skills' >/dev/null || { rm -rf "$home"; return 1; }

    local ok=0
    [[ -L "$home/.claude/skills" ]] || ok=1
    grep -q keep "$home"/.claude/skills.pre-dotfiles-*/mine/SKILL.md || ok=1
    rm -rf "$home"
    return $ok
}

test_github_mcp_replaces_deprecated() {
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    local stubs='claude() {
        if [[ "$1 $2" == "mcp list" ]]; then
            echo "github: npx -y @modelcontextprotocol/server-github - ok"
            echo "obsidian: http://localhost:3010/mcp (HTTP) - ok"
            echo "plugin:github:github: https://api.githubcopilot.com/mcp/ (HTTP) - ok"
        else echo "CALL $*"; fi
    }; '
    _stub_gh "$home"
    local path="PATH=\"$home/stub:\$PATH\"; "
    local with without
    with=$(_with_bootstrap "$home" "$path $stubs install_claude_mcp_servers")
    without=$(_with_bootstrap "$home" "$path $stubs export GH_FAIL=1; install_claude_mcp_servers")
    rm -rf "$home"
    [[ "$with" == *"CALL mcp remove -s user github"* ]] && \
    [[ "$with" == *"CALL mcp add-json"*"api.githubcopilot.com"* ]] && \
    [[ "$without" != *"CALL"* ]]
}

# Fake gh in $1/stub: prints a token, or fails when GH_FAIL is set
_stub_gh() {
    mkdir -p "$1/stub"
    printf '#!/bin/bash\n[[ -z "${GH_FAIL:-}" ]] || exit 1\necho tok123\n' > "$1/stub/gh"
    chmod +x "$1/stub/gh"
}

test_github_mcp_headers_helper_uses_gh() {
    # Runs the registered headersHelper, since its quoting passes through
    # bash, JSON and sh before it has to print valid JSON.
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    _stub_gh "$home"
    local stubs='claude() {
        if [[ "$1 $2" == "mcp list" ]]; then
            echo "obsidian: http://localhost:3010/mcp (HTTP) - ok"
        elif [[ "$1 $2" == "mcp add-json" ]]; then printf "%s" "$6" > "$HOME/github.json"; fi
    }; '
    local out ok=0 helper headers
    out=$(_with_bootstrap "$home" "PATH=\"$home/stub:\$PATH\"; $stubs export GH_FAIL=1; install_claude_mcp_servers")
    [[ "$out" == *"gh auth login"* ]] || ok=1
    helper=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["headersHelper"])' "$home/github.json") || ok=1
    # Absolute gh path: must work without the stub dir on PATH
    headers=$(PATH=/usr/bin:/bin sh -c "$helper")
    [[ "$headers" == '{"Authorization": "Bearer tok123"}' ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_uninstall_agents_only_with_own_links() {
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    local repo; repo="$(cd "$SCRIPT_DIR/.." && pwd -P)"
    local agent="$home/Library/LaunchAgents/com.user.cargo-sweep.plist"
    mkdir -p "$home/stub" "${agent%/*}"
    printf '#!/bin/bash\nexit 0\n' > "$home/stub/launchctl"
    chmod +x "$home/stub/launchctl"
    touch "$agent"

    # No links to this checkout: another clone owns the install, so hands off
    local ok=0
    printf y | HOME="$home" PATH="$home/stub:$PATH" "$repo/uninstall.sh" >/dev/null 2>&1 || ok=1
    [[ -f "$agent" ]] || ok=1

    # Links to this checkout: remove both
    ln -s "$repo/home/.zshrc" "$home/.zshrc"
    printf y | HOME="$home" PATH="$home/stub:$PATH" "$repo/uninstall.sh" >/dev/null 2>&1 || ok=1
    [[ ! -e "$agent" && ! -L "$home/.zshrc" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_legacy_cleanup_removes_dangling_iterm_profile() {
    # The iTerm2 dynamic profile link points into preferences/, outside the home/
    # mirror sweep_dangling_symlinks covers, so it needs its own dangling check.
    local home; home=$(mktemp -d)
    # Unguarded, an empty $home makes the paths below absolute (/Library/...),
    # aiming the sandbox at the system tree. run_test disables set -e.
    [[ -n "$home" ]] || return 1
    local dir="$home/Library/Application Support/iTerm2/DynamicProfiles"
    mkdir -p "$dir"
    ln -s "$home/gone/iTerm Profile.json" "$dir/dotfiles-profile.json"
    HOME="$home" _run_cleanup_legacy_configs || { rm -rf "$home"; return 1; }
    local ok=0
    [[ -e "$dir/dotfiles-profile.json" || -L "$dir/dotfiles-profile.json" ]] && ok=1
    rm -rf "$home"
    return $ok
}

test_legacy_cleanup_removes_sysload_agent() {
    local home; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    local agents="$home/Library/LaunchAgents" ok=0
    mkdir -p "$agents" "$home/stub"
    # Never let the real launchctl touch the live agent
    printf '#!/bin/bash\nexit 0\n' > "$home/stub/launchctl"
    chmod +x "$home/stub/launchctl"
    touch "$agents/com.evansenter.sysload.plist" "$agents/com.user.cargo-sweep.plist"
    HOME="$home" PATH="$home/stub:$PATH" _run_cleanup_legacy_configs || ok=1
    [[ ! -e "$agents/com.evansenter.sysload.plist" && -e "$agents/com.user.cargo-sweep.plist" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_legacy_cleanup_keeps_live_iterm_profile() {
    # A dynamic profile someone deliberately placed here must survive: only a
    # link whose target is gone gets reclaimed.
    local home; home=$(mktemp -d)
    # Unguarded, an empty $home makes the paths below absolute (/Library/...),
    # aiming the sandbox at the system tree. run_test disables set -e.
    [[ -n "$home" ]] || return 1
    local dir="$home/Library/Application Support/iTerm2/DynamicProfiles"
    mkdir -p "$dir"
    printf '{"Profiles":[]}\n' > "$home/real-profile.json"
    ln -s "$home/real-profile.json" "$dir/dotfiles-profile.json"
    HOME="$home" _run_cleanup_legacy_configs || { rm -rf "$home"; return 1; }
    local ok=0
    [[ -L "$dir/dotfiles-profile.json" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_iterm_snapshot_has_no_dynamic_residue() {
    # preferences/iTerm.json is refreshed by hand from the iTerm2 UI, and a raw
    # export carries the keys iTerm writes into its own prefs: a machine-specific
    # absolute path in Dynamic Profile Filename, plus Rewritable and a "Dynamic"
    # entry in Tags. Importing a snapshot with those re-seeds the dangling
    # DynamicProfiles link cleanup_legacy_configs exists to remove, so the
    # documented re-export step must not be able to reintroduce it silently.
    assert_no_match_in_files '"Dynamic Profile Filename"|"Rewritable"' \
        "$SCRIPT_DIR/../preferences/iTerm.json"
}

_run_cleanup_legacy_configs() {
    # Runs the REAL cleanup_legacy_configs against a temp HOME. Returns non-zero if
    # the function couldn't be extracted, so a reformatted header fails the negative
    # test loudly instead of passing vacuously on "nothing ran".
    local body
    body=$(sed -n '/^cleanup_legacy_configs()/,/^}/p' "$BOOTSTRAP")
    [[ -n "$body" ]] || return 1

    # Subshell: eval defines cleanup_legacy_configs globally regardless of nesting,
    # and so do the stubs — scoping them here keeps them out of later tests.
    (
        # The whisper-cli branch is the one statement that reaches outside the temp
        # HOME, and CI runs on Ubuntu with passwordless sudo — inert there only
        # because the file happens not to exist. A function shadows the PATH lookup.
        sudo() { :; }
        eval "$body"
        cleanup_legacy_configs >/dev/null 2>&1
    )
}

# ============================================================================
# Bootstrap structure tests
# ============================================================================

test_bootstrap_syntax() {
    bash -n "$BOOTSTRAP"
}

test_bootstrap_handles_cargo_sweep() {
    # bootstrap.sh should handle cargo-sweep (LaunchAgent install + legacy cron removal)
    grep -q 'cargo-sweep' "$BOOTSTRAP"
}

test_cargo_sweep_script_exists() {
    [[ -f "$SCRIPT_DIR/../home/.bin/cargo-sweep-all" ]] && \
    [[ -x "$SCRIPT_DIR/../home/.bin/cargo-sweep-all" ]]
}

test_cargo_sweep_syntax() {
    bash -n "$SCRIPT_DIR/../home/.bin/cargo-sweep-all"
}

test_configure_claude_local_settings_exists() {
    # bootstrap.sh should have the configure_claude_local_settings function
    grep -q 'configure_claude_local_settings' "$BOOTSTRAP"
}

test_sync_dotfiles_wires_agy_setup() {
    # sync_dotfiles must invoke symlink_agy_configs and install_agy_mcp_servers
    local sync_body
    sync_body=$(sed -n '/^sync_dotfiles()/,/^}/p' "$BOOTSTRAP")
    grep -q 'symlink_agy_configs' <<<"$(grep -v '^\s*#' <<<"$sync_body")" && \
    grep -q 'install_agy_mcp_servers' <<<"$(grep -v '^\s*#' <<<"$sync_body")"
}

test_prompt_ai_install_detects_installed_assistant() {
    # If claude or agy is installed, prompt_ai_install must detect it and set
    # INSTALL_AI=true even in non-interactive sessions (! -t 0)
    local stub; stub=$(mktemp -d)
    [[ -n "$stub" ]] || return 1
    touch "$stub/agy"
    chmod +x "$stub/agy"

    local ok=0
    local result
    result=$(
        PATH="$stub:$PATH"
        export INSTALL_AI=""
        eval "$(sed -n '/^prompt_ai_install() {/,/^}/p' "$BOOTSTRAP")"
        prompt_ai_install </dev/null
        echo "$INSTALL_AI"
    ) || ok=1
    [[ "$result" == "true" ]] || ok=1
    rm -rf "$stub"
    return $ok
}

_load_symlink_agy_configs() {
    local body
    body=$(sed -n '/^symlink_agy_configs() {/,/^}/p' "$BOOTSTRAP" \
        | sed -e 's|^\([[:space:]]*\)dotfiles_dir="\$(cd .*|\1dotfiles_dir="${TEST_DOTFILES_DIR:-$SCRIPT_DIR/..}"|')
    [[ -n "$body" ]] || return 1
    eval "$body"
}

test_symlink_agy_configs_behavior() {
    local fake_home; fake_home=$(mktemp -d)
    [[ -n "$fake_home" ]] || return 1
    local ok=0

    # Subshell to keep evaluated function out of global test environment
    # (a) Creates symlink pointing to dotfiles home/.claude/CLAUDE.md
    (
        _load_symlink_agy_configs || exit 1
        HOME="$fake_home" symlink_agy_configs >/dev/null
    ) || ok=1
    [[ -L "$fake_home/.gemini/GEMINI.md" ]] || ok=1
    [[ "$(readlink "$fake_home/.gemini/GEMINI.md")" == "$SCRIPT_DIR/../home/.claude/CLAUDE.md" ]] || ok=1

    # (b) Re-run is idempotent (no output)
    local output
    output=$(
        _load_symlink_agy_configs || exit 1
        HOME="$fake_home" symlink_agy_configs
    ) || ok=1
    [[ -z "$output" ]] || ok=1

    # (c) Replaces stale/wrong symlink
    ln -sf "/tmp/wrong-target" "$fake_home/.gemini/GEMINI.md"
    (
        _load_symlink_agy_configs || exit 1
        HOME="$fake_home" symlink_agy_configs >/dev/null
    ) || ok=1
    [[ "$(readlink "$fake_home/.gemini/GEMINI.md")" == "$SCRIPT_DIR/../home/.claude/CLAUDE.md" ]] || ok=1

    rm -rf "$fake_home"
    return $ok
}

test_install_agy_mcp_servers_exists() {
    grep -q 'install_agy_mcp_servers' "$BOOTSTRAP"
}

test_agents_md_symlink_exists() {
    [[ -L "$SCRIPT_DIR/../AGENTS.md" ]] && \
    [[ "$(readlink "$SCRIPT_DIR/../AGENTS.md")" == "CLAUDE.md" ]]
}

test_settings_local_skips_gateway_host() {
    # The function should skip on mac-mini (gateway host)
    grep -q 'mac-mini' "$BOOTSTRAP" && \
    grep -q 'HOSTNAME' "$BOOTSTRAP"
}

test_sync_dotfiles_no_package_install() {
    # sync_dotfiles must not call package installers directly — packages are
    # handled by the PULL guard so they only run with --pull
    local sync_body
    sync_body=$(sed -n '/^sync_dotfiles()/,/^}/p' "$BOOTSTRAP")
    ! grep -qE 'install_brew_packages|install_packages|install_apt_packages|install_steamos_packages' <<<"$(grep -v '^\s*#' <<<"$sync_body")"
}

test_no_documents_projects_refs() {
    # No tracked source files should reference ~/Documents/projects/
    # Exclude: .git, databases, logs, error files, backups, worktree settings, this test
    ! find "$SCRIPT_DIR/.." -type f \
        -not -path "*/.git/*" \
        -not -path "*/tests/test-bootstrap.sh" \
        -not -path "*/.claude/settings.local.json" \
        -not -name "*.db" \
        -not -name "*.db.*" \
        -not -name "*.log" \
        -not -name "*.err" \
        -not -name "*.stdout" \
        -print0 | \
        xargs -0 grep -l 'Documents/projects' 2>/dev/null
}

# ============================================================================
# SteamOS / Linux compatibility tests
# ============================================================================

test_steamos_detection() {
    grep -q 'is_steamos' "$BOOTSTRAP"
}

test_steamos_packages() {
    grep -q 'install_steamos_packages' "$BOOTSTRAP"
}

test_set_default_shell() {
    grep -q 'set_default_shell' "$BOOTSTRAP"
}

test_steamos_no_usr_local() {
    # install_steamos_packages should not write to /usr/local (comments ok)
    local steamos_func
    steamos_func=$(sed -n '/^install_steamos_packages()/,/^}/p' "$BOOTSTRAP")
    ! grep -q '/usr/local' <<<"$(grep -v '^\s*#' <<<"$steamos_func")"
}

# ============================================================================
# Flag combination tests
# ============================================================================

# Helper: run bootstrap.sh with args, capturing which functions are called.
# Overrides all side-effect functions with stubs that log to a temp file.
# Returns the log so tests can check which functions ran and in what order.
#
# NOTE: The argument parsing logic below is duplicated from bootstrap.sh's main
# execution block. If bootstrap.sh's flag handling changes, update this mock to
# match — otherwise tests will pass against stale logic.
run_bootstrap_with_mocks() {
    local log
    log=$(mktemp)
    local mock_script
    mock_script=$(mktemp)

    # Build a wrapper that:
    # 1. Defines stub functions that log their name
    # 2. Overrides 'read' to auto-answer 'y' (simulate confirmation)
    # 3. Sources bootstrap.sh to get function definitions
    # 4. Re-overrides the functions with stubs
    # 5. Runs the main execution block
    cat > "$mock_script" << 'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="__LOG__"

# Stub functions that log their name
update_packages() { echo "update_packages" >> "$LOG_FILE"; }
install_packages() { echo "install_packages" >> "$LOG_FILE"; }
pull_latest() { echo "pull_latest" >> "$LOG_FILE"; }
sync_dotfiles() { echo "sync_dotfiles" >> "$LOG_FILE"; }

# Override read to auto-confirm
read() { REPLY="y"; }

# Mirror bootstrap.sh argument parsing and execution logic
FORCE=false
PULL=false
for arg in "$@"; do
    case "$arg" in
        --force|-f) FORCE=true ;;
        --pull|-p) PULL=true ;;
    esac
done

if [[ "$PULL" == true ]]; then
    pull_latest
    install_packages
    update_packages
fi

if [[ "$FORCE" == true ]]; then
    sync_dotfiles
else
    read -p "confirm? " -n 1
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        sync_dotfiles
    fi
fi
WRAPPER

    # Substitute log path
    sed -i.bak "s|__LOG__|$log|g" "$mock_script"
    rm -f "${mock_script}.bak"

    chmod +x "$mock_script"
    bash "$mock_script" "$@" 2>/dev/null
    local exit_code=$?

    cat "$log"
    rm -f "$log" "$mock_script"
    return $exit_code
}

test_flag_help() {
    local output
    output=$("$BOOTSTRAP" --help 2>&1)
    grep -q "Usage:" <<<"$output" && \
    grep -q "\-f, --force" <<<"$output" && \
    grep -q "\-p, --pull" <<<"$output"
}

test_flag_force_only() {
    # --force: just sync dotfiles without prompt (no pull by default)
    local output
    output=$(run_bootstrap_with_mocks --force)
    [[ "$output" == "sync_dotfiles" ]]
}

test_flag_pull_force() {
    # --pull --force: pull, install packages, and sync dotfiles without prompt
    local output
    output=$(run_bootstrap_with_mocks --pull --force)
    local line1 line2 line3 line4
    line1=$(echo "$output" | sed -n '1p')
    line2=$(echo "$output" | sed -n '2p')
    line3=$(echo "$output" | sed -n '3p')
    line4=$(echo "$output" | sed -n '4p')
    [[ "$line1" == "pull_latest" ]] && \
    [[ "$line2" == "install_packages" ]] && \
    [[ "$line3" == "update_packages" ]] && \
    [[ "$line4" == "sync_dotfiles" ]]
}

test_flag_pull_only() {
    # --pull without --force prompts, our mock auto-confirms
    local output
    output=$(run_bootstrap_with_mocks --pull)
    local line1 line2 line3 line4
    line1=$(echo "$output" | sed -n '1p')
    line2=$(echo "$output" | sed -n '2p')
    line3=$(echo "$output" | sed -n '3p')
    line4=$(echo "$output" | sed -n '4p')
    [[ "$line1" == "pull_latest" ]] && \
    [[ "$line2" == "install_packages" ]] && \
    [[ "$line3" == "update_packages" ]] && \
    [[ "$line4" == "sync_dotfiles" ]]
}

test_flag_short_forms() {
    # -p should work identically to --pull
    local output
    output=$(run_bootstrap_with_mocks -f -p)
    local line1 line2 line3 line4
    line1=$(echo "$output" | sed -n '1p')
    line2=$(echo "$output" | sed -n '2p')
    line3=$(echo "$output" | sed -n '3p')
    line4=$(echo "$output" | sed -n '4p')
    [[ "$line1" == "pull_latest" ]] && \
    [[ "$line2" == "install_packages" ]] && \
    [[ "$line3" == "update_packages" ]] && \
    [[ "$line4" == "sync_dotfiles" ]]
}

test_flag_no_args_prompts() {
    # No flags: just sync dotfiles with prompt (mock auto-confirms), no pull
    local output
    output=$(run_bootstrap_with_mocks)
    [[ "$output" == "sync_dotfiles" ]]
}

# ============================================================================
# New-machine readiness (behavioral)
# ============================================================================

# Load the REAL is_gateway_host definition from bootstrap.sh (not a copy),
# without executing bootstrap's unguarded main.
_load_is_gateway_host() {
    eval "$(sed -n '/^is_gateway_host() {/,/^}/p' "$BOOTSTRAP")"
}

test_gateway_host_matches_plain() {
    _load_is_gateway_host
    HOSTNAME="mac-mini" is_gateway_host
}

test_gateway_host_matches_bonjour_suffix() {
    # macOS Bonjour appends -N on mDNS collision; the gate must still match.
    _load_is_gateway_host
    HOSTNAME="mac-mini-2" is_gateway_host
}

test_gateway_host_matches_fqdn() {
    _load_is_gateway_host
    HOSTNAME="mac-mini-2.tailac7b3c.ts.net" is_gateway_host
}

test_gateway_host_rejects_other() {
    _load_is_gateway_host
    ! HOSTNAME="steamdeck" is_gateway_host && ! HOSTNAME="mac-mini-laptop" is_gateway_host
}

# obsidian-mcp-start must NOT exec the server when the Obsidian REST API is down
# (the KeepAlive crash-loop). It should back off and exit non-zero instead.
test_obsidian_preflight_backs_off_when_upstream_down() {
    local wrapper="$SCRIPT_DIR/../home/.bin/obsidian-mcp-start"
    [[ -f "$wrapper" ]] || return 1
    local stub home; stub=$(mktemp -d); home=$(mktemp -d)
    printf '#!/bin/bash\nexit 1\n' > "$stub/curl"                      # upstream down
    printf '#!/bin/bash\nexit 0\n' > "$stub/sleep"                     # don't actually wait 15s
    printf '#!/bin/bash\ntouch "%s/server_ran"\n' "$home" > "$stub/obsidian-mcp-server"
    chmod +x "$stub"/*
    local rc=0
    PATH="$stub:$PATH" HOME="$home" OBSIDIAN_API_KEY="test" bash "$wrapper" >/dev/null 2>&1 || rc=$?
    local ran=1; [[ -e "$home/server_ran" ]] && ran=0
    rm -rf "$stub" "$home"
    [[ "$rc" -ne 0 && "$ran" -ne 0 ]]   # non-zero exit AND server did not run
}

test_obsidian_preflight_starts_when_upstream_up() {
    local wrapper="$SCRIPT_DIR/../home/.bin/obsidian-mcp-start"
    [[ -f "$wrapper" ]] || return 1
    local stub home; stub=$(mktemp -d); home=$(mktemp -d)
    printf '#!/bin/bash\nexit 0\n' > "$stub/curl"                      # upstream up
    printf '#!/bin/bash\ntouch "%s/server_ran"\nexit 0\n' "$home" > "$stub/obsidian-mcp-server"
    chmod +x "$stub"/*
    PATH="$stub:$PATH" HOME="$home" OBSIDIAN_API_KEY="test" bash "$wrapper" >/dev/null 2>&1 || true
    local ran=1; [[ -e "$home/server_ran" ]] && ran=0
    rm -rf "$stub" "$home"
    [[ "$ran" -eq 0 ]]   # server was exec'd
}

test_trim_logs_cuts_only_large_logs() {
    local home ok=0; home=$(mktemp -d)
    [[ -n "$home" ]] || return 1
    local dir="$home/.local/log" svc="$home/.claude/contrib/some service"
    mkdir -p "$dir" "$svc"
    seq 1 2000 > "$dir/big.err"
    seq 1 2000 > "$svc/svc.log"
    seq 1 10 > "$dir/small.log"
    seq 1 2000 > "$dir/a-unreadable.log"
    chmod 000 "$dir/a-unreadable.log"
    printf 'x%.0s' {1..2000} > "$dir/one-line.log"
    seq 1 2000 > "$svc/data.db"
    # A service keeps appending through the descriptor it already has open
    exec 7>>"$dir/big.err"
    HOME="$home" TRIM_LOGS_MAX_BYTES=1000 TRIM_LOGS_KEEP_BYTES=100 \
        bash "$SCRIPT_DIR/../home/.bin/trim-logs" >/dev/null || ok=1
    echo "after" >&7
    exec 7>&-
    [[ "$(tail -n 2 "$dir/big.err")" == $'2000\nafter' ]] || ok=1
    (( $(wc -c < "$dir/big.err") <= 110 )) || ok=1
    grep -qvE '^(1[0-9]{3}|2000|after)$' "$dir/big.err" && ok=1 # no half lines
    (( $(wc -c < "$svc/svc.log") <= 100 )) || ok=1
    [[ "$(wc -c < "$dir/one-line.log")" -eq 100 ]] || ok=1 # kept, not emptied
    [[ "$(wc -l < "$dir/small.log")" -eq 10 && "$(wc -l < "$svc/data.db")" -eq 2000 ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_review_token_check_warns_only_when_due() {
    local home stub ok=0; home=$(mktemp -d); stub="$home/.local/bin"; mkdir -p "$stub"
    # The script puts ~/.local/bin first, so these stand in for the real tools
    cat > "$stub/gh" <<'STUB'
#!/bin/bash
if [[ "$1" == repo ]]; then printf 'o/%s\n' fresh soon expired abandoned none broken last; exit; fi
case "$4" in
    o/fresh) age=100 ;; o/soon) age=340 ;; o/expired) age=367 ;;
    o/abandoned) age=400 ;; o/last) age=350 ;; o/broken) exit 1 ;;
    *) echo '[]' | jq -r "${@: -1}"; exit ;;
esac
jq -n --argjson age "$age" '[{name: "OTHER", updatedAt: "2020-01-01T00:00:00Z"},
    {name: "CLAUDE_CODE_OAUTH_TOKEN", updatedAt: (now - $age * 86400 - 60 | todate)}]' | jq -r "${@: -1}"
STUB
    printf '#!/bin/bash\necho "$@" >> "%s/bus.calls"\n' "$home" > "$stub/agent-event-bus-cli"
    chmod +x "$stub/gh" "$stub/agent-event-bus-cli"
    HOME="$home" bash "$SCRIPT_DIR/../home/.bin/check-review-tokens" >/dev/null 2>&1 || ok=1
    grep -q 'publish .*soon (25d left), expired (expired), last (15d left)\. Run' "$home/bus.calls" || ok=1
    grep -q '^notify ' "$home/bus.calls" || ok=1
    grep -qE 'fresh|abandoned|none|broken' "$home/bus.calls" && ok=1

    # Nothing due: stays silent
    rm "$home/bus.calls"
    sed -i.bak 's/fresh soon expired abandoned none broken last/fresh none/' "$stub/gh"
    HOME="$home" bash "$SCRIPT_DIR/../home/.bin/check-review-tokens" >/dev/null 2>&1 || ok=1
    [[ ! -e "$home/bus.calls" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_check_services_alerts_once_per_outage() {
    local home stub ok=0; home=$(mktemp -d); stub="$home/.local/bin"; mkdir -p "$stub"
    # Jellyfin is down while the "broken" file exists; a 405 still counts as up
    cat > "$stub/curl" <<STUB
#!/bin/bash
if [[ "\$*" == *:8096/* && -e "$home/broken" ]]; then printf 000; exit 7; fi
if [[ "\$*" == *:8081/* ]]; then printf 405; else printf 200; fi
STUB
    printf '#!/bin/bash\necho "$1 $3" >> "%s/calls"\n' "$home" > "$stub/agent-event-bus-cli"
    printf '#!/bin/bash\nexit 1\n' > "$stub/pgrep" # Obsidian closed
    chmod +x "$stub"/*
    run() { HOME="$home" CHECK_SERVICES_RETRY_DELAY=0 bash "$SCRIPT_DIR/../home/.bin/check-services" "$@"; }

    run --alert >/dev/null || ok=1
    [[ ! -e "$home/calls" ]] || ok=1                               # healthy: silent
    touch "$home/broken"
    for _ in 1 2 3; do run --alert >/dev/null || ok=1; done
    [[ "$(cat "$home/calls")" == $'publish service_down\nnotify jellyfin is down' ]] || ok=1
    grep -q '^DOWN  jellyfin' <<<"$(run)" || ok=1
    run >/dev/null && ok=1                                         # exits 1 when down
    rm "$home/broken" "$home/calls"
    for _ in 1 2; do run --alert >/dev/null || ok=1; done
    [[ "$(cat "$home/calls")" == $'publish service_recovered\nnotify jellyfin is back' ]] || ok=1
    run | grep '^off   obsidian-mcp' >/dev/null || ok=1
    unset -f run
    rm -rf "$home"
    return $ok
}

# A fake Mac for setup-server: every tool it calls logs to $1/calls instead
_stub_setup_server() {
    local home="$1" stub="$1/.local/bin" tool
    mkdir -p "$stub" "$home/Library/LaunchAgents"
    for tool in uv claude; do printf '#!/bin/bash\n' > "$stub/$tool"; done
    printf '#!/bin/bash\necho "${FAKE_HOST:-mac-mini.local}"\n' > "$stub/hostname"
    printf '#!/bin/bash\nprintf 200\n' > "$stub/curl"
    cat > "$stub/git" <<STUB
#!/bin/bash
echo "clone \${@: -1}" | sed "s|$home/||" >> "$home/calls"
mkdir -p "\${@: -1}/scripts"
printf '#!/bin/bash\necho "push \$REMOTE_URL" >> "$home/calls"\ntouch "$home/Library/LaunchAgents/com.evansenter.agent-session-analytics-push.plist"\n' \
    > "\${@: -1}/scripts/install-push-schedule.sh"
chmod +x "\${@: -1}/scripts/install-push-schedule.sh"
STUB
    cat > "$stub/make" <<STUB
#!/bin/bash
name="\$(basename "\$PWD")"
echo "make \$name" >> "$home/calls"
touch "$home/Library/LaunchAgents/com.evansenter.\$name.plist"
STUB
    cat > "$stub/tailscale" <<STUB
#!/bin/bash
case "\$1 \$2" in
    "serve status") cat "$home/served" 2>/dev/null || echo '{}' ;;
    "serve --bg") echo "serve \$4 \$5" >> "$home/calls"
        jq --arg p "\$4" --arg t "\$5" '.Web["x:443"].Handlers[\$p].Proxy = \$t' \
            <<<"\$(cat "$home/served" 2>/dev/null || echo '{}')" > "$home/served.new"
        mv "$home/served.new" "$home/served" ;;
esac
STUB
    printf '#!/bin/bash\n' > "$stub/launchctl"
    chmod +x "$stub"/*
}

test_setup_server_installs_then_leaves_alone() {
    local home ok=0; home=$(mktemp -d); _stub_setup_server "$home"
    HOME="$home" bash "$SCRIPT_DIR/../home/.bin/setup-server" >/dev/null 2>&1 <<<$'y\ny' || ok=1
    [[ "$(cat "$home/calls")" == "clone projects/agent-event-bus
clone projects/agent-session-analytics
make agent-event-bus
make agent-session-analytics
push http://localhost:8081/mcp
serve /agent-event-bus http://localhost:8080
serve /agent-session-analytics http://localhost:8081
serve /obsidian-mcp http://127.0.0.1:3010" ]] || ok=1

    # Second run, with data in place: no questions, no changes
    rm "$home/calls"
    mkdir -p "$home"/.claude/contrib/agent-{event-bus,session-analytics}
    touch "$home"/.claude/contrib/agent-{event-bus,session-analytics}/data.db
    HOME="$home" bash "$SCRIPT_DIR/../home/.bin/setup-server" >/dev/null 2>&1 </dev/null || ok=1
    [[ ! -e "$home/calls" ]] || ok=1
    rm -rf "$home"
    return $ok
}

test_setup_server_stops_before_changing_anything() {
    local home ok=0; home=$(mktemp -d); _stub_setup_server "$home"
    # No existing data and nobody saying yes to an empty database
    HOME="$home" bash "$SCRIPT_DIR/../home/.bin/setup-server" >/dev/null 2>&1 </dev/null && ok=1
    # Not the gateway
    HOME="$home" FAKE_HOST=laptop bash "$SCRIPT_DIR/../home/.bin/setup-server" >/dev/null 2>&1 <<<$'y\ny' && ok=1
    [[ ! -e "$home/calls" ]] || ok=1
    rm -rf "$home"
    return $ok
}

# Load the REAL install_launch_agent, but redirect its dotfiles_dir (derived from
# BASH_SOURCE, which eval can't satisfy) at a fixture tree. Everything else —
# __HOME__ substitution, the cmp-based idempotency guard, the launchctl reload —
# is the genuine bootstrap logic.
_load_install_launch_agent() {
    # Handles both declaration styles: the one-line `local dotfiles_dir="$(...)"`
    # and the SC2155-split `local dotfiles_dir` + `dotfiles_dir="$(cd ...)"`.
    eval "$(sed -n '/^install_launch_agent() {/,/^}/p' "$BOOTSTRAP" \
        | sed -e 's|local dotfiles_dir=.*|local dotfiles_dir="${TEST_DOTFILES_DIR:?}"|' \
              -e 's|^\([[:space:]]*\)dotfiles_dir="\$(cd .*|\1dotfiles_dir="${TEST_DOTFILES_DIR:?}"|')"
}

test_launch_agent_substitutes_home() {
    _load_install_launch_agent
    local root home stub; root=$(mktemp -d); home=$(mktemp -d); stub=$(mktemp -d)
    mkdir -p "$root/LaunchAgents"
    printf '<plist><string>__HOME__/.local/log/x.log</string></plist>\n' > "$root/LaunchAgents/test.plist"
    printf '#!/bin/bash\necho "$@" >> "%s/launchctl.calls"\nexit 0\n' "$home" > "$stub/launchctl"
    chmod +x "$stub/launchctl"
    PATH="$stub:$PATH" HOME="$home" TEST_DOTFILES_DIR="$root" install_launch_agent "test.plist" >/dev/null 2>&1
    local dest="$home/Library/LaunchAgents/test.plist" ok=0
    [[ -f "$dest" ]] || ok=1
    grep -q "$home/.local/log/x.log" "$dest" 2>/dev/null || ok=1   # __HOME__ expanded
    grep -q '__HOME__' "$dest" 2>/dev/null && ok=1                  # placeholder gone
    grep -q 'bootstrap' "$home/launchctl.calls" 2>/dev/null || ok=1 # agent (re)loaded
    rm -rf "$root" "$home" "$stub"
    return $ok
}

test_jellyfin_agent_uses_polling_file_watcher() {
    # Without it the server hangs before logging or binding 8096 on macOS 27
    grep -q '<string>1</string>' <<<"$(grep -A1 'DOTNET_USE_POLLING_FILE_WATCHER' \
        "$SCRIPT_DIR/../LaunchAgents/com.evansenter.jellyfin.plist")"
}

test_launch_agent_idempotent_on_unchanged_plist() {
    _load_install_launch_agent
    local root home stub; root=$(mktemp -d); home=$(mktemp -d); stub=$(mktemp -d)
    mkdir -p "$root/LaunchAgents"
    printf '<plist><string>__HOME__/x</string></plist>\n' > "$root/LaunchAgents/test.plist"
    printf '#!/bin/bash\necho "$@" >> "%s/launchctl.calls"\nexit 0\n' "$home" > "$stub/launchctl"
    chmod +x "$stub/launchctl"
    PATH="$stub:$PATH" HOME="$home" TEST_DOTFILES_DIR="$root" install_launch_agent "test.plist" >/dev/null 2>&1
    : > "$home/launchctl.calls"   # reset after first install
    local out
    out=$(PATH="$stub:$PATH" HOME="$home" TEST_DOTFILES_DIR="$root" install_launch_agent "test.plist" 2>&1)
    local ok=0
    grep -q 'Installing' <<<"$out" && ok=1                      # no reinstall message
    [[ -s "$home/launchctl.calls" ]] && ok=1                        # launchctl not called again
    rm -rf "$root" "$home" "$stub"
    return $ok
}

# ============================================================================
# INSTALL_AI gating
# ============================================================================
#
# INSTALL_AI controls far more than its name suggests: the Claude Code symlinks
# (hooks/commands/contrib/agents/skills), MCP registration, Brewfile.ai, and the
# pip updates all sit behind it. Two ways that used to fail silently:
# a bare `export INSTALL_AI=""` at the top of bootstrap.sh clobbered any
# inherited value, and the non-TTY branch skipped every one of those steps
# without printing a word — so a piped run looked exactly like a full install.

# Source the real bootstrap.sh (BOOTSTRAP_SOURCE_ONLY stops before arg parsing),
# then run $1. Emits the runner's combined output; stdin is /dev/null so the
# non-TTY branch is exercised regardless of how the suite itself was invoked.
_run_sourced() {
    local snippet="$1"
    local dir; dir=$(mktemp -d) || return 1
    [[ -n "$dir" ]] || return 1
    {
        printf '#!/bin/bash\n'
        printf 'set -euo pipefail\n'
        printf 'export BOOTSTRAP_SOURCE_ONLY=1\n'
        printf 'source "%s"\n' "$BOOTSTRAP"
        printf 'unset BOOTSTRAP_SOURCE_ONLY\n'
        printf '%s\n' "$snippet"
    } > "$dir/run.sh"
    bash "$dir/run.sh" 2>&1 < /dev/null
    local rc=$?
    rm -rf "$dir"
    return $rc
}

test_install_ai_env_override_survives_sourcing() {
    # The whole point of the fix: an inherited INSTALL_AI must reach
    # prompt_ai_install instead of being reset to "" at the top of the script.
    local out
    out=$(INSTALL_AI=true _run_sourced 'echo "VALUE=$INSTALL_AI"') || return 1
    grep -q '^VALUE=true$' <<< "$out"
}

test_install_ai_env_false_survives_sourcing() {
    # The opt-out direction has to work too, or "false" silently becomes a prompt.
    local out
    out=$(INSTALL_AI=false _run_sourced 'echo "VALUE=$INSTALL_AI"') || return 1
    grep -q '^VALUE=false$' <<< "$out"
}

test_install_ai_rejects_unrecognized_value() {
    # Every consumer tests `== true`, so INSTALL_AI=1 would read as opted-in to
    # the caller and as opted-out to the code. Warn and fall back to unset.
    local out
    out=$(INSTALL_AI=1 _run_sourced 'echo "VALUE=[$INSTALL_AI]"') || return 1
    grep -q "ignoring INSTALL_AI='1'" <<< "$out" && \
    grep -q '^VALUE=\[\]$' <<< "$out"
}

test_prompt_ai_install_announces_non_tty_skip() {
    # A skip is fine; a silent skip is not — it makes a partial install
    # indistinguishable from a full one.
    #
    # Empty PATH so no real claude/agy is findable: the already-installed check
    # now runs *first*, so on a developer machine that branch would win and this
    # test would assert nothing about the skip it claims to cover. Safe here
    # because sourcing has already finished and the remaining path to the skip
    # uses only builtins.
    local out
    out=$(_run_sourced 'PATH=; prompt_ai_install; echo "VALUE=$INSTALL_AI"') || return 1
    grep -qi 'skipping AI assistant setup' <<< "$out" && \
    grep -q 'INSTALL_AI=true' <<< "$out" && \
    grep -q '^VALUE=false$' <<< "$out"
}

test_install_ai_default_is_env_respecting() {
    # Guard the mechanism itself: a future edit back to `export INSTALL_AI=""`
    # would restore the clobber and defeat every test above.
    grep -q 'export INSTALL_AI="\${INSTALL_AI:-}"' "$BOOTSTRAP"
}

test_install_tailscale_env_override_survives_sourcing() {
    local out
    out=$(INSTALL_TAILSCALE=true _run_sourced 'echo "VALUE=$INSTALL_TAILSCALE"') || return 1
    grep -q '^VALUE=true$' <<< "$out"
}

test_install_tailscale_env_false_survives_sourcing() {
    local out
    out=$(INSTALL_TAILSCALE=false _run_sourced 'echo "VALUE=$INSTALL_TAILSCALE"') || return 1
    grep -q '^VALUE=false$' <<< "$out"
}

test_install_tailscale_rejects_unrecognized_value() {
    local out
    out=$(INSTALL_TAILSCALE=1 _run_sourced 'echo "VALUE=[$INSTALL_TAILSCALE]"') || return 1
    grep -q "ignoring INSTALL_TAILSCALE='1'" <<< "$out" && \
    grep -q '^VALUE=\[\]$' <<< "$out"
}

test_prompt_tailscale_install_skips_non_tty() {
    local out
    out=$(_run_sourced 'PATH=; prompt_tailscale_install; echo "VALUE=$INSTALL_TAILSCALE"') || return 1
    grep -qi 'skipping Tailscale setup' <<< "$out" && \
    grep -q 'INSTALL_TAILSCALE=true' <<< "$out" && \
    grep -q '^VALUE=false$' <<< "$out"
}

test_install_tailscale_default_is_env_respecting() {
    grep -q 'export INSTALL_TAILSCALE="\${INSTALL_TAILSCALE:-}"' "$BOOTSTRAP"
}

test_prompt_tailscale_install_detects_installed() {
    local dir; dir=$(mktemp -d) || return 1
    printf '#!/bin/sh\nexit 0\n' > "$dir/tailscale"
    chmod +x "$dir/tailscale"
    local out
    out=$(_run_sourced "PATH=\"$dir\"; prompt_tailscale_install; echo \"VALUE=\$INSTALL_TAILSCALE\"")
    local rc=$?
    rm -rf "$dir"
    [[ $rc -eq 0 ]] && grep -q '^VALUE=true$' <<< "$out"
}

test_install_ai_and_tailscale_are_independent() {
    local out
    out=$(INSTALL_AI=true _run_sourced 'PATH=; prompt_ai_install; prompt_tailscale_install; echo "AI=$INSTALL_AI TS=$INSTALL_TAILSCALE"') || return 1
    grep -q '^AI=true TS=false$' <<< "$out"
}

# ============================================================================
# Self-update re-exec tests
# ============================================================================
#
# `git pull` can rewrite bootstrap.sh mid-run. Bash reads scripts lazily by byte
# offset, so the interpreter then reads from a shifted position in new content and
# the run derails silently. pull_latest must detect that and re-exec.
#
# These load the REAL pull_latest by sourcing bootstrap.sh with BOOTSTRAP_SOURCE_ONLY,
# against a sandboxed copy plus a stubbed `git` that simulates the rewrite.

# Build a sandbox: a copy of bootstrap.sh, a `git` stub, and a runner that sources
# the copy and calls pull_latest. $1 = "rewrite" (pull mutates the script) or
# "noop". Echoes the sandbox dir.
_make_reexec_sandbox() {
    local mode="$1"
    local dir stub
    dir=$(mktemp -d); stub="$dir/bin"; mkdir -p "$stub"
    cp "$BOOTSTRAP" "$dir/bootstrap.sh"
    chmod +x "$dir/bootstrap.sh"

    # What `git pull` leaves behind in the rewrite case: a stand-in that records
    # the argv it was re-exec'd with. Reaching this proves the exec happened.
    {
        printf '#!/bin/bash\n'
        printf 'echo "$@" > "%s/reexec.args"\n' "$dir"
    } > "$dir/marker.sh"
    chmod +x "$dir/marker.sh"

    {
        printf '#!/bin/bash\n'
        printf 'echo "$@" >> "%s/git.calls"\n' "$dir"
        if [[ "$mode" == "rewrite" ]]; then
            printf '[[ "$1" == "pull" ]] && cp "%s/marker.sh" "%s/bootstrap.sh"\n' "$dir" "$dir"
        fi
        printf 'exit 0\n'
    } > "$stub/git"
    chmod +x "$stub/git"

    {
        printf '#!/bin/bash\n'
        printf 'set -euo pipefail\n'
        printf 'export BOOTSTRAP_SOURCE_ONLY=1\n'
        printf 'source "%s/bootstrap.sh" --force --pull\n' "$dir"
        printf 'unset BOOTSTRAP_SOURCE_ONLY\n'
        # Prepend the stub AFTER sourcing: bootstrap.sh evals `brew shellenv`,
        # which puts /opt/homebrew/bin in front and would shadow our fake git.
        printf 'export PATH="%s:$PATH"\n' "$stub"
        printf 'pull_latest\n'
    } > "$dir/run.sh"

    echo "$dir"
}

test_pull_latest_reexecs_when_pull_rewrites_script() {
    local dir; dir=$(_make_reexec_sandbox rewrite)
    PATH="$dir/bin:$PATH" bash "$dir/run.sh" >/dev/null 2>&1 || true
    local ok=0
    [[ -f "$dir/reexec.args" ]] || ok=1                              # re-exec happened
    grep -q -- '--force --pull' "$dir/reexec.args" 2>/dev/null || ok=1  # argv preserved
    rm -rf "$dir"
    return $ok
}

test_pull_latest_no_reexec_when_script_unchanged() {
    local dir rc=0; dir=$(_make_reexec_sandbox noop)
    PATH="$dir/bin:$PATH" bash "$dir/run.sh" >/dev/null 2>&1 || rc=$?
    local ok=0
    [[ "$rc" -eq 0 ]] || ok=1                    # returned normally, run continues
    [[ -e "$dir/reexec.args" ]] && ok=1          # did NOT re-exec
    grep -q 'pull origin main' "$dir/git.calls" 2>/dev/null || ok=1   # did still pull
    rm -rf "$dir"
    return $ok
}

# The re-exec'd process must not pull again — otherwise it re-detects a change
# against the pre-pull checksum and loops.
test_pull_latest_skips_pull_after_reexec() {
    local dir rc=0; dir=$(_make_reexec_sandbox rewrite)
    DOTFILES_BOOTSTRAP_REEXECED=1 PATH="$dir/bin:$PATH" bash "$dir/run.sh" >/dev/null 2>&1 || rc=$?
    local ok=0
    [[ "$rc" -eq 0 ]] || ok=1
    [[ -e "$dir/git.calls" ]] && ok=1            # git never invoked
    [[ -e "$dir/reexec.args" ]] && ok=1          # no second exec
    rm -rf "$dir"
    return $ok
}

# The re-exec marker is exported, so without an unset it rides along into every
# child bootstrap spawns (brew, npm, launchctl, .macos) and would make a nested
# bootstrap run silently skip its own pull.
test_pull_latest_unsets_reexec_marker() {
    local dir; dir=$(_make_reexec_sandbox noop)
    printf 'echo "marker=[${DOTFILES_BOOTSTRAP_REEXECED:-}]" > "%s/marker.state"\n' "$dir" >> "$dir/run.sh"
    DOTFILES_BOOTSTRAP_REEXECED=1 bash "$dir/run.sh" >/dev/null 2>&1 || true
    local ok=0
    grep -q 'marker=\[\]' "$dir/marker.state" 2>/dev/null || ok=1
    rm -rf "$dir"
    return $ok
}

# BOOTSTRAP_SOURCE_ONLY is only meaningful when sourced. It is also inherited by
# the re-exec'd process, so if a stray value in the environment could reach the
# top-level `return`, bash would error ("can only `return' from a function or
# sourced script") and set -e would abort the install. An executed run must
# ignore it entirely.
test_source_only_ignored_when_executed() {
    local out rc=0
    out=$(BOOTSTRAP_SOURCE_ONLY=1 "$BOOTSTRAP" --help 2>&1) || rc=$?
    [[ "$rc" -eq 0 ]] && grep -q "Usage:" <<<"$out"
}

# ============================================================================
# Run all tests
# ============================================================================

# ============================================================================
# npm-auth (~/.npmrc Artifact Registry token)
# ============================================================================
# Run home/.bin/npm-auth against a throwaway HOME with stubbed gcloud/npm.
# Stubs go first on PATH so a real gcloud (dev machine, CI image) never runs.
# NPM_AUTH_ACCOUNT / NPM_AUTH_TOKEN control the stub (empty = failure).

NPM_AUTH="$SCRIPT_DIR/../home/.bin/npm-auth"
NPM_AUTH_REGISTRY="https://us-npm.pkg.dev/artifact-foundry-prod/ah-3p-staging-npm/"

_npm_auth_sandbox() {
    local dir; dir=$(mktemp -d) || return 1
    mkdir -p "$dir/home" "$dir/stubs"
    cat > "$dir/stubs/gcloud" <<STUB
#!/bin/bash
case "\$*" in
    "config get-value account") echo "\${NPM_AUTH_ACCOUNT-user@example.com}" ;;
    "auth print-access-token") [[ -n "\${NPM_AUTH_TOKEN-tok}" ]] || exit 1; echo "\${NPM_AUTH_TOKEN-tok}" ;;
    artifacts\ print-settings\ npm*)
        echo "# Insert the following snippet into your .npmrc"
        echo ""
        echo "registry=$NPM_AUTH_REGISTRY"
        echo "${NPM_AUTH_REGISTRY#https:}:always-auth=true" ;;
    *) exit 1 ;;
esac
STUB
    printf '#!/bin/bash\nexit 0\n' > "$dir/stubs/npm"
    chmod +x "$dir/stubs/gcloud" "$dir/stubs/npm"
    echo "$dir"
}

# Usage: _npm_auth <sandbox> [args...]
_npm_auth() {
    local dir="$1"; shift
    HOME="$dir/home" PATH="$dir/stubs:$PATH" "$NPM_AUTH" "$@"
}

_file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

test_npm_auth_rewrites_stale_npmrc() {
    # Reviewer's fixture, shaped like what older versions left behind: each run
    # appended a blank line + the gcloud snippet comment + settings, so stale
    # artifact-foundry-prod lines and blank lines pile up at the end, with no
    # final newline. Unrelated config (and its interior blank line) must survive.
    local dir; dir=$(_npm_auth_sandbox) || return 1
    printf 'color=false\n\nsave-exact=true\n\n# Insert the following snippet into your .npmrc\n\nregistry=https://us-npm.pkg.dev/artifact-foundry-prod/old/\n//us-npm.pkg.dev/artifact-foundry-prod/old/:_authToken=expired\n\n# Insert the following snippet into your .npmrc\n\nregistry=https://us-npm.pkg.dev/artifact-foundry-prod/old/' \
        > "$dir/home/.npmrc"
    _npm_auth "$dir" >/dev/null || { rm -rf "$dir"; return 1; }
    local rc=0 expected
    expected=$(printf 'color=false\n\nsave-exact=true\nregistry=%s\n%s:_authToken=tok' \
        "$NPM_AUTH_REGISTRY" "${NPM_AUTH_REGISTRY#https:}")
    [[ "$(cat "$dir/home/.npmrc")" == "$expected" ]] || rc=1
    [[ "$(_file_mode "$dir/home/.npmrc")" == "600" ]] || rc=1
    rm -rf "$dir"
    return $rc
}

test_npm_auth_is_idempotent() {
    # Refreshing must replace the credential, not stack another copy of it.
    local dir; dir=$(_npm_auth_sandbox) || return 1
    printf 'color=false\n' > "$dir/home/.npmrc"
    if ! { _npm_auth "$dir" && NPM_AUTH_TOKEN=tok2 _npm_auth "$dir"; } >/dev/null; then rm -rf "$dir"; return 1; fi
    local rc=0
    [[ $(grep -c '^registry=' "$dir/home/.npmrc") -eq 1 ]] || rc=1
    [[ $(grep -c ':_authToken=' "$dir/home/.npmrc") -eq 1 ]] || rc=1
    grep -q ':_authToken=tok2$' "$dir/home/.npmrc" || rc=1
    grep -q '^color=false$' "$dir/home/.npmrc" || rc=1
    rm -rf "$dir"
    return $rc
}

test_npm_auth_creates_missing_npmrc() {
    local dir; dir=$(_npm_auth_sandbox) || return 1
    _npm_auth "$dir" >/dev/null || { rm -rf "$dir"; return 1; }
    local rc=0
    [[ $(wc -l < "$dir/home/.npmrc") -eq 2 ]] || rc=1
    [[ "$(_file_mode "$dir/home/.npmrc")" == "600" ]] || rc=1
    rm -rf "$dir"
    return $rc
}

test_npm_auth_token_failure_leaves_npmrc_unchanged() {
    # No token → don't strip the old credential and leave npm with nothing.
    local dir; dir=$(_npm_auth_sandbox) || return 1
    printf 'registry=%s\nkeep=me\n' "$NPM_AUTH_REGISTRY" > "$dir/home/.npmrc"
    local before; before=$(cat "$dir/home/.npmrc")
    local rc=0
    NPM_AUTH_TOKEN='' _npm_auth "$dir" >/dev/null 2>&1 && rc=1                 # manual: fails
    NPM_AUTH_TOKEN='' _npm_auth "$dir" --if-available >/dev/null 2>&1 || rc=1  # bootstrap: doesn't
    [[ "$(cat "$dir/home/.npmrc")" == "$before" ]] || rc=1
    # No temp files left behind next to ~/.npmrc
    [[ $(find "$dir/home" -name '.npmrc.*' | wc -l) -eq 0 ]] || rc=1
    rm -rf "$dir"
    return $rc
}

test_npm_auth_if_available_skips_quietly() {
    # Non-corp machine (no active account): bootstrap mode is a silent no-op,
    # manual mode is an error that says why.
    local dir; dir=$(_npm_auth_sandbox) || return 1
    local rc=0 out
    out=$(NPM_AUTH_ACCOUNT='' _npm_auth "$dir" --if-available 2>&1) || rc=1
    [[ -z "$out" ]] || rc=1
    [[ ! -e "$dir/home/.npmrc" ]] || rc=1
    out=$(NPM_AUTH_ACCOUNT='' _npm_auth "$dir" 2>&1) && rc=1
    grep -q 'no active gcloud account' <<< "$out" || rc=1
    rm -rf "$dir"
    return $rc
}

test_bootstrap_delegates_to_npm_auth() {
    # One implementation: bootstrap must call the helper, not carry a copy.
    grep -q 'home/.bin/npm-auth" --if-available' "$BOOTSTRAP" &&
        ! grep -q 'gcloud auth print-access-token' "$BOOTSTRAP"
}

main() {
    echo "Running bootstrap tests..."
    echo ""

    echo "=== stale-link cleanup ==="
    run_test "sweep removes only our dangling links" "test_sweep_removes_only_our_dangling_links"
    run_test "existing ~/.claude dir is kept as a backup" "test_symlink_claude_dir_backs_up_real_dir"
    run_test "uninstall leaves another clone's LaunchAgents alone" "test_uninstall_agents_only_with_own_links"
    run_test "deprecated GitHub MCP server is replaced" "test_github_mcp_replaces_deprecated"
    run_test "GitHub MCP server gets its token from gh" "test_github_mcp_headers_helper_uses_gh"
    run_test "legacy cleanup removes dangling iTerm profile link" "test_legacy_cleanup_removes_dangling_iterm_profile"
    run_test "legacy cleanup keeps live iTerm profile link" "test_legacy_cleanup_keeps_live_iterm_profile"
    run_test "legacy cleanup removes the sysload LaunchAgent" "test_legacy_cleanup_removes_sysload_agent"
    run_test "trim-logs cuts only large logs" "test_trim_logs_cuts_only_large_logs"
    run_test "review token check warns only when due" "test_review_token_check_warns_only_when_due"
    run_test "check-services alerts once per outage" "test_check_services_alerts_once_per_outage"
    run_test "setup-server installs, then leaves things alone" "test_setup_server_installs_then_leaves_alone"
    run_test "setup-server stops before changing anything" "test_setup_server_stops_before_changing_anything"
    run_test "iTerm snapshot free of dynamic-profile residue" "test_iterm_snapshot_has_no_dynamic_residue"
    echo ""

    echo "=== bootstrap structure ==="
    run_test "syntax check" "test_bootstrap_syntax"
    run_test "handles cargo-sweep setup" "test_bootstrap_handles_cargo_sweep"
    run_test "cargo-sweep script exists and executable" "test_cargo_sweep_script_exists"
    run_test "cargo-sweep script syntax" "test_cargo_sweep_syntax"
    run_test "configure_claude_local_settings exists" "test_configure_claude_local_settings_exists"
    run_test "prompt_ai_install detects installed assistant" "test_prompt_ai_install_detects_installed_assistant"
    run_test "sync_dotfiles wires agy setup" "test_sync_dotfiles_wires_agy_setup"
    run_test "symlink_agy_configs behavior" "test_symlink_agy_configs_behavior"
    run_test "install_agy_mcp_servers exists" "test_install_agy_mcp_servers_exists"
    run_test "AGENTS.md symlink exists" "test_agents_md_symlink_exists"
    run_test "settings.local.json skips gateway host" "test_settings_local_skips_gateway_host"
    run_test "sync_dotfiles has no package installers" "test_sync_dotfiles_no_package_install"
    run_test "no ~/Documents/projects references" "test_no_documents_projects_refs"
    run_test "SteamOS detection function exists" "test_steamos_detection"
    run_test "SteamOS package function exists" "test_steamos_packages"
    run_test "set_default_shell function exists" "test_set_default_shell"
    run_test "no hardcoded /usr/local in SteamOS path" "test_steamos_no_usr_local"
    echo ""

    echo "=== flag combinations ==="
    run_test "--help shows usage" "test_flag_help"
    run_test "--force syncs dotfiles without prompt" "test_flag_force_only"
    run_test "--pull --force: full pipeline no prompt" "test_flag_pull_force"
    run_test "--pull runs pull+install+update+sync" "test_flag_pull_only"
    run_test "short flags (-f -p) match long flags" "test_flag_short_forms"
    run_test "no flags: sync dotfiles with prompt" "test_flag_no_args_prompts"
    echo ""

    echo "=== new-machine readiness ==="
    run_test "host-gating matches mac-mini" "test_gateway_host_matches_plain"
    run_test "host-gating tolerates Bonjour -N suffix" "test_gateway_host_matches_bonjour_suffix"
    run_test "host-gating matches FQDN with suffix" "test_gateway_host_matches_fqdn"
    run_test "host-gating rejects non-gateway hosts" "test_gateway_host_rejects_other"
    run_test "obsidian preflight backs off when upstream down" "test_obsidian_preflight_backs_off_when_upstream_down"
    run_test "obsidian preflight starts server when upstream up" "test_obsidian_preflight_starts_when_upstream_up"
    run_test "launch agent substitutes __HOME__ and reloads" "test_launch_agent_substitutes_home"
    run_test "launch agent idempotent on unchanged plist" "test_launch_agent_idempotent_on_unchanged_plist"
    run_test "jellyfin agent uses polling file watcher" "test_jellyfin_agent_uses_polling_file_watcher"
    echo ""

    echo "=== INSTALL_AI & INSTALL_TAILSCALE gating ==="
    run_test "INSTALL_AI=true survives sourcing" "test_install_ai_env_override_survives_sourcing"
    run_test "INSTALL_AI=false survives sourcing" "test_install_ai_env_false_survives_sourcing"
    run_test "unrecognized INSTALL_AI warns and unsets" "test_install_ai_rejects_unrecognized_value"
    run_test "non-TTY skip is announced" "test_prompt_ai_install_announces_non_tty_skip"
    run_test "INSTALL_AI default honours the environment" "test_install_ai_default_is_env_respecting"
    run_test "INSTALL_TAILSCALE=true survives sourcing" "test_install_tailscale_env_override_survives_sourcing"
    run_test "INSTALL_TAILSCALE=false survives sourcing" "test_install_tailscale_env_false_survives_sourcing"
    run_test "unrecognized INSTALL_TAILSCALE warns and unsets" "test_install_tailscale_rejects_unrecognized_value"
    run_test "prompt_tailscale_install skips on non-TTY" "test_prompt_tailscale_install_skips_non_tty"
    run_test "INSTALL_TAILSCALE default honours the environment" "test_install_tailscale_default_is_env_respecting"
    run_test "prompt_tailscale_install detects installed tailscale" "test_prompt_tailscale_install_detects_installed"
    run_test "INSTALL_AI and INSTALL_TAILSCALE are independent" "test_install_ai_and_tailscale_are_independent"
    echo ""

    echo "=== npm-auth ==="
    run_test "rewrites stale ~/.npmrc fixture" "test_npm_auth_rewrites_stale_npmrc"
    run_test "refresh is idempotent" "test_npm_auth_is_idempotent"
    run_test "creates missing ~/.npmrc (mode 600)" "test_npm_auth_creates_missing_npmrc"
    run_test "token failure leaves ~/.npmrc unchanged" "test_npm_auth_token_failure_leaves_npmrc_unchanged"
    run_test "--if-available skips quietly" "test_npm_auth_if_available_skips_quietly"
    run_test "bootstrap delegates to npm-auth" "test_bootstrap_delegates_to_npm_auth"
    echo ""

    echo "=== self-update re-exec ==="
    run_test "re-execs when pull rewrites bootstrap.sh" "test_pull_latest_reexecs_when_pull_rewrites_script"
    run_test "no re-exec when script unchanged" "test_pull_latest_no_reexec_when_script_unchanged"
    run_test "skips pull after re-exec (no loop)" "test_pull_latest_skips_pull_after_reexec"
    run_test "unsets re-exec marker so children don't inherit it" "test_pull_latest_unsets_reexec_marker"
    run_test "BOOTSTRAP_SOURCE_ONLY ignored when executed" "test_source_only_ignored_when_executed"
    echo ""

    # Summary
    echo "========================================"
    echo "Tests: $TESTS_RUN | Passed: $TESTS_PASSED | Failed: $TESTS_FAILED"
    echo "========================================"

    if [[ $TESTS_FAILED -gt 0 ]]; then
        exit 1
    fi
}

main "$@"
