#!/bin/bash
# Tests for Claude Code hooks
#
# Run with: ./tests/test-hooks.sh
# Or via make: make test-hooks

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOKS_DIR="$SCRIPT_DIR/../home/.claude/hooks"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Colors
RED=$'\e[31m'
GREEN=$'\e[32m'
RESET=$'\e[0m'

# Test helper functions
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

# Create a temporary directory for test isolation
setup_test_env() {
    TEST_TMP=$(mktemp -d)
    export PATH="$TEST_TMP/bin:$PATH"
    mkdir -p "$TEST_TMP/bin" "$TEST_TMP/tmp"
    export TMPDIR="$TEST_TMP/tmp" # keep the hooks away from the caches live sessions use
}

teardown_test_env() {
    rm -rf "$TEST_TMP"
}

# ============================================================================
# session-start.sh tests
# ============================================================================

test_session_start_syntax() {
    bash -n "$HOOKS_DIR/session-start.sh"
}

test_session_start_silent_outside_zellij() {
    local output
    output=$(echo '{}' | env -u ZELLIJ bash "$HOOKS_DIR/session-start.sh" 2>&1) && [[ -z "$output" ]]
}

test_session_start_names_tab() {
    local stub="$TEST_TMP/tab-bin" calls="$TEST_TMP/tab.calls"
    mkdir -p "$stub" "$TEST_TMP/myrepo/.worktrees/feature"
    printf '#!/bin/bash\necho "$*" >> "%s"\n' "$calls" > "$stub/zellij"
    chmod +x "$stub/zellij"
    local dir
    for dir in myrepo myrepo/.worktrees/feature; do
        (cd "$TEST_TMP/$dir" && echo '{}' | ZELLIJ=0 PATH="$stub:$PATH" bash "$HOOKS_DIR/session-start.sh") || return 1
    done
    [[ "$(cat "$calls")" == $'action rename-tab myrepo\naction rename-tab myrepo (feature)' ]]
}

test_settings_hooks_exist() {
    # Claude Code reports an error on every event for a missing script
    local cmds cmd
    cmds=$(jq -r '.hooks[][].hooks[].command' "$HOOKS_DIR/../settings.json") && [[ -n "$cmds" ]] || return 1
    while read -r cmd; do
        cmd="${cmd%% *}"
        [[ -x "$HOOKS_DIR/${cmd##*/}" ]] || return 1
    done <<<"$cmds"
}

# ============================================================================
# statusline-command.sh tests
# ============================================================================

STATUSLINE_SCRIPT="$SCRIPT_DIR/../home/.claude/statusline-command.sh"

test_statusline_syntax() {
    bash -n "$STATUSLINE_SCRIPT"
}

test_statusline_handles_empty_input() {
    local exit_code=0
    echo '' | bash "$STATUSLINE_SCRIPT" 2>/dev/null || exit_code=$?

    # Should exit with error (exit 1) for empty input
    [[ $exit_code -eq 1 ]]
}

# Usage: run_statusline JSON [CACHE_ROOT]
run_statusline() {
    STATUSLINE_NO_LINKS="${NO_LINKS:-}" TMPDIR="${2:-$TMPDIR}" PATH="$TEST_TMP/statusline-bin:$PATH" \
        bash "$STATUSLINE_SCRIPT" <<< "$1" 2>/dev/null
}

# Drop colors and hyperlinks
strip_ansi() { sed -E $'s/\e\\]8;;[^\e]*\e\\\\//g; s/\e\\[[0-9;]*m//g'; }

test_statusline_basic_output() {
    local dir="$TEST_TMP/plain-dir" output
    mkdir -p "$dir"
    # used_percentage is absent or null early in a session
    output=$(run_statusline '{"workspace":{"current_dir":"'"$dir"'"},"context_window":{"used_percentage":null},"model":{"id":"test-model"}}' | strip_ansi)
    [[ "$output" == "[plain-dir] test-model 0%" ]]
}

test_statusline_worktree_format() {
    local output
    output=$(run_statusline '{"workspace":{"current_dir":"/tmp","git_worktree":"issue-268","repo":{"host":"github.com","owner":"o","name":"rust-genai"}},"model":{"id":"m"},"context_window":{"used_percentage":81.7}}')
    [[ "$output" == *$'\e]8;;https://github.com/o/rust-genai\e\\'* ]] &&
        [[ "$output" == *$'\e[31m81%'* ]] &&
        [[ "$(strip_ansi <<< "$output")" == "[rust-genai (issue-268)] m 81%" ]] || return 1
    # STATUSLINE_NO_LINKS drops the hyperlinks
    output=$(NO_LINKS=1 run_statusline '{"workspace":{"current_dir":"/tmp","repo":{"host":"github.com","owner":"o","name":"r"}}}')
    [[ "$output" != *$'\e]8;;'* && "$output" == *tmp* ]]
}

test_statusline_pr_status() {
    # First render has no cached PR data and must not wait for gh; the
    # background call fills the cache for the next one.
    local root="$TEST_TMP/statusline-pr" output
    mkdir -p "$root" "$TEST_TMP/statusline-bin"
    cat > "$TEST_TMP/statusline-bin/gh" << 'MOCK_GH'
#!/bin/bash
[[ -n "${GH_DOWN:-}" ]] && exit 1
case "$2" in
    checks) sleep 1; echo pending; exit 8 ;;
    view) echo "12 7" ;;
esac
MOCK_GH
    chmod +x "$TEST_TMP/statusline-bin/gh"
    local input='{"workspace":{"current_dir":"/tmp","repo":{"host":"github.com","owner":"o","name":"r"}},"pr":{"number":5}}'

    output=$(run_statusline "$input" "$root" | strip_ansi)
    [[ "$output" == "[tmp]" ]] || return 1
    for _ in {1..30}; do
        [[ -s "$root/claude-statusline-gh/o_r_5" ]] && break
        sleep 0.1
    done
    output=$(run_statusline "$input" "$root" | strip_ansi)
    [[ "$output" == "[tmp] ↻ →#12,#7" ]] || return 1

    # Once gh fails, the old result must go away instead of looking current
    touch -t 202001010000 "$root/claude-statusline-gh/o_r_5"
    GH_DOWN=1 run_statusline "$input" "$root" >/dev/null
    for _ in {1..30}; do
        [[ -s "$root/claude-statusline-gh/o_r_5" ]] || break
        sleep 0.1
    done
    output=$(run_statusline "$input" "$root" | strip_ansi)
    rm -rf "$TEST_TMP/statusline-bin"
    [[ "$output" == "[tmp]" ]]
}

test_statusline_dirty_hides_ci() {
    local root="$TEST_TMP/statusline-dirty" repo="$TEST_TMP/statusline-repo" output
    mkdir -p "$root/claude-statusline-gh" "$repo"
    git -C "$repo" init -q -b issue-42
    echo a > "$repo/f"
    git -C "$repo" add f
    git -C "$repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm x
    printf 'pass\n\n' > "$root/claude-statusline-gh/o_r_5"
    local input='{"workspace":{"current_dir":"'"$repo"'","repo":{"host":"github.com","owner":"o","name":"r"}},"pr":{"number":5}}'

    output=$(run_statusline "$input" "$root" | strip_ansi)
    # gh may be missing on the runner, which hides CI status but nothing else
    [[ "$output" == "[statusline-repo]:issue-42"*" →#42" ]] || return 1
    echo b > "$repo/f"
    output=$(run_statusline "$input" "$root" | strip_ansi)
    [[ "$output" == "[statusline-repo]:issue-42 →#42 ●" ]]
}

test_statusline_malformed_input() {
    local exit_code=0 output
    output=$(run_statusline '{"workspace":{"current_dir":"/tmp"') || exit_code=$?
    [[ $exit_code -eq 1 && -z "$output" ]]
}

# ============================================================================
# iterm-cc-status.sh tests
# ============================================================================

test_iterm_cc_status_syntax() {
    bash -n "$HOOKS_DIR/iterm-cc-status.sh"
}

test_iterm_cc_status_graceful_no_binary() {
    # Without cc-status (Linux, Macs without iTerm2), should exit silently
    local output
    local exit_code=0
    output=$(echo '{"session_id":"test"}' | ITERM_CC_STATUS="/nonexistent/cc-status" bash "$HOOKS_DIR/iterm-cc-status.sh" 2>&1) || exit_code=$?

    [[ $exit_code -eq 0 ]] && [[ -z "$output" ]]
}

test_iterm_cc_status_forwards_stdin_and_args() {
    # With cc-status present, the hook JSON and args reach it unchanged
    local tmp
    tmp=$(mktemp -d)
    printf '#!/bin/bash\necho "args=$*"\ncat\n' > "$tmp/cc-status"
    chmod +x "$tmp/cc-status"

    local output
    output=$(echo '{"session_id":"test"}' | ITERM_CC_STATUS="$tmp/cc-status" bash "$HOOKS_DIR/iterm-cc-status.sh" a b)
    rm -rf "$tmp"

    [[ "$output" == $'args=a b\n{"session_id":"test"}' ]]
}

test_iterm_cc_status_settings_use_guard() {
    # settings.json must call the guard, never iTerm's binary directly
    # (a direct path errors on every event on machines without iTerm2),
    # and every event iTerm2 registers on must keep its guard entry
    local settings="$SCRIPT_DIR/../home/.claude/settings.json"
    # `it2 handle-agent-hook` is what cc-status runs, so it would also report twice
    ! grep -qE 'iterm2/cc-status|handle-agent-hook' "$settings" || return 1

    local missing
    missing=$(jq -r '
        ["Notification","PermissionRequest","PostToolUse","PreToolUse",
         "SessionEnd","SessionStart","Stop","StopFailure","SubagentStop",
         "UserPromptSubmit"]
        - [.hooks | to_entries[]
           | select([.value[].hooks[].command] | any(endswith("hooks/iterm-cc-status.sh")))
           | .key]
        | .[]' "$settings") || return 1
    [[ -z "$missing" ]]
}

# ============================================================================
# zj-status.sh tests
# ============================================================================

test_zj_status_syntax() {
    bash -n "$HOOKS_DIR/zj-status.sh"
}

test_zj_status_graceful_no_zellij_env() {
    # Without ZELLIJ env var, should exit silently
    local output
    local exit_code=0
    output=$(echo "" | env -u ZELLIJ bash "$HOOKS_DIR/zj-status.sh" working 2>&1) || exit_code=$?

    # Should exit cleanly with no output
    [[ $exit_code -eq 0 ]] && [[ -z "$output" ]]
}

test_zj_status_consumes_stdin() {
    # Hook should consume stdin without blocking
    local exit_code=0
    (echo '{"session_id":"test"}' | env -u ZELLIJ bash "$HOOKS_DIR/zj-status.sh" working >/dev/null 2>&1) &
    local pid=$!
    sleep 1
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        exit_code=1
    else
        wait "$pid" || exit_code=$?
    fi

    [[ $exit_code -eq 0 ]]
}

# ============================================================================
# notification.sh tests
# ============================================================================

# Mock zellij binary that records its arguments, for asserting pipe payloads.
setup_mock_zellij() {
    ZJ_CAPTURE="$TEST_TMP/zj-capture.txt"
    : > "$ZJ_CAPTURE"
    cat > "$TEST_TMP/bin/zellij" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${ZJ_CAPTURE:?}"
EOF
    chmod +x "$TEST_TMP/bin/zellij"
    export ZJ_CAPTURE
}

test_notification_syntax() {
    bash -n "$HOOKS_DIR/notification.sh"
}

test_notification_graceful_no_zellij_env() {
    local output
    local exit_code=0
    output=$(echo '{"message":"hi"}' | env -u ZELLIJ bash "$HOOKS_DIR/notification.sh" 2>&1) || exit_code=$?

    [[ $exit_code -eq 0 ]] && [[ -z "$output" ]]
}

test_notification_graceful_no_jq() {
    # ZELLIJ set but no jq in PATH: must exit 0 silently before calling zellij
    local no_jq_dir="$TEST_TMP/no-jq-notification"
    mkdir -p "$no_jq_dir"
    ln -sf "$(type -P cat)" "$no_jq_dir/cat"
    ln -sf "$(type -P bash)" "$no_jq_dir/bash"

    local output
    local exit_code=0
    output=$(echo '{"message":"hi"}' | env -i PATH="$no_jq_dir" HOME="$HOME" ZELLIJ=1 bash "$HOOKS_DIR/notification.sh" 2>&1) || exit_code=$?

    [[ $exit_code -eq 0 ]] && [[ -z "$output" ]]
}

test_notification_agent_completed_icon() {
    setup_mock_zellij

    echo '{"session_id":"s1","message":"Background agent finished","notification_type":"agent_completed"}' \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    grep -qF "pipe zjstatus::notify::✅ Background agent finished" "$ZJ_CAPTURE"
}

test_notification_needs_input_icon() {
    setup_mock_zellij

    echo '{"message":"Agent needs your input","notification_type":"agent_needs_input"}' \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    grep -qF "pipe zjstatus::notify::🔔 Agent needs your input" "$ZJ_CAPTURE"
}

test_notification_default_icon() {
    setup_mock_zellij

    echo '{"message":"Waiting for your input"}' \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    grep -qF "pipe zjstatus::notify::🔔 Waiting for your input" "$ZJ_CAPTURE"
}

test_notification_untyped_permission_icon() {
    # Permission prompts arrive without notification_type — the padlock
    # must key off the message text
    setup_mock_zellij

    echo '{"message":"Claude needs your permission to use Bash"}' \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    grep -qF "pipe zjstatus::notify::🔐 Claude needs your permission to use Bash" "$ZJ_CAPTURE"
}

test_notification_permission_word_past_truncation() {
    # The padlock match runs against the raw input, so "permission" appearing
    # after the 57-char display-truncation point must still get 🔐
    setup_mock_zellij

    local prefix
    prefix=$(printf 'x%.0s' {1..70})
    echo "{\"message\":\"$prefix needs your permission to continue\"}" \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    grep -qF "pipe zjstatus::notify::🔐 " "$ZJ_CAPTURE"
}

test_notification_empty_message_no_pipe() {
    setup_mock_zellij

    echo '{"notification_type":"agent_completed"}' \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    [[ ! -s "$ZJ_CAPTURE" ]]
}

test_notification_truncates_long_message() {
    # Two-byte characters: cutting by bytes would split one or keep too few
    setup_mock_zellij

    local long_msg
    long_msg=$(printf 'é%.0s' {1..80})
    echo "{\"message\":\"$long_msg\"}" \
        | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh"

    # 57 chars + "..." — the 80-char original must not appear
    grep -qF "$(printf 'é%.0s' {1..57})..." "$ZJ_CAPTURE" \
        && ! grep -qF "$long_msg" "$ZJ_CAPTURE"
}

test_notification_malformed_json_exit_zero() {
    # Malformed stdin must not break the always-exit-0 contract (jq parse
    # errors are guarded) and must not pipe anything to zellij
    setup_mock_zellij

    local output
    local exit_code=0
    output=$(echo 'not json at all' | ZELLIJ=1 bash "$HOOKS_DIR/notification.sh" 2>&1) || exit_code=$?

    [[ $exit_code -eq 0 ]] && [[ -z "$output" ]] && [[ ! -s "$ZJ_CAPTURE" ]]
}

# ============================================================================
# Run all tests
# ============================================================================

main() {
    echo "Running hook tests..."
    echo ""

    setup_test_env
    trap teardown_test_env EXIT

    echo "=== session-start.sh ==="
    run_test "syntax check" "test_session_start_syntax"
    run_test "silent outside zellij" "test_session_start_silent_outside_zellij"
    run_test "names the tab, with worktree format" "test_session_start_names_tab"
    run_test "every hook in settings.json exists" "test_settings_hooks_exist"
    echo ""

    echo "=== statusline-command.sh ==="
    run_test "syntax check" "test_statusline_syntax"
    run_test "handles empty input" "test_statusline_handles_empty_input"
    run_test "basic output" "test_statusline_basic_output"
    run_test "worktree name, repo link, context color" "test_statusline_worktree_format"
    run_test "PR status fetched in the background" "test_statusline_pr_status"
    run_test "local changes hide CI status" "test_statusline_dirty_hides_ci"
    run_test "malformed JSON" "test_statusline_malformed_input"
    echo ""

    echo "=== zj-status.sh ==="
    run_test "syntax check" "test_zj_status_syntax"
    run_test "graceful degradation (no ZELLIJ env)" "test_zj_status_graceful_no_zellij_env"
    run_test "consumes stdin" "test_zj_status_consumes_stdin"
    echo ""

    echo "=== notification.sh ==="
    run_test "syntax check" "test_notification_syntax"
    run_test "graceful degradation (no ZELLIJ env)" "test_notification_graceful_no_zellij_env"
    run_test "graceful degradation (no jq)" "test_notification_graceful_no_jq"
    run_test "integration: agent_completed icon" "test_notification_agent_completed_icon"
    run_test "integration: agent_needs_input icon" "test_notification_needs_input_icon"
    run_test "integration: default icon (no type)" "test_notification_default_icon"
    run_test "integration: untyped permission prompt gets padlock" "test_notification_untyped_permission_icon"
    run_test "integration: permission match survives display truncation" "test_notification_permission_word_past_truncation"
    run_test "integration: empty message is a no-op" "test_notification_empty_message_no_pipe"
    run_test "integration: truncates long messages" "test_notification_truncates_long_message"
    run_test "graceful degradation (malformed JSON)" "test_notification_malformed_json_exit_zero"
    echo ""

    echo "=== iterm-cc-status.sh ==="
    run_test "syntax check" "test_iterm_cc_status_syntax"
    run_test "graceful degradation (no cc-status)" "test_iterm_cc_status_graceful_no_binary"
    run_test "forwards stdin and args to cc-status" "test_iterm_cc_status_forwards_stdin_and_args"
    run_test "settings.json uses the guard, not cc-status directly" "test_iterm_cc_status_settings_use_guard"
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
