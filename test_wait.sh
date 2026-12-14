#!/usr/bin/env bash
# Integration tests for juliaserver wait command
# Uses a real tmux session with PS1="julia> " to mimic Julia REPL

set -uo pipefail

TEST_SESSION="julia_test_wait_$$"
JLS="./juliaserver"
PASS=0
FAIL=0
ERRORS=""

# ============================================================================
# Test Helpers
# ============================================================================

setup() {
    # Create a tmux session that mimics a Julia REPL
    tmux new-session -d -s "$TEST_SESSION"
    sleep 0.3
    # Set prompt to look like Julia REPL
    tmux send-keys -t "$TEST_SESSION" 'export PS1="julia> "' C-m
    sleep 0.5
    # Clear to get a clean pane
    tmux send-keys -t "$TEST_SESSION" 'clear' C-m
    # Wait until the cursor sits on the fake prompt (slow CI machines need more than 0.3s).
    local i
    for i in $(seq 1 50); do
        local y
        y=$(tmux display-message -t "$TEST_SESSION" -p '#{cursor_y}')
        tmux capture-pane -t "$TEST_SESSION" -p -S "$y" -E "$y" | grep -q '^julia>' && break
        sleep 0.1
    done
}

teardown() {
    tmux kill-session -t "$TEST_SESSION" 2>/dev/null || true
}

assert_exit_code() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  PASS: $desc"
        ((PASS++))
    else
        echo "  FAIL: $desc (expected exit code $expected, got $actual)"
        ((FAIL++))
        ERRORS="${ERRORS}\n  - $desc"
    fi
}

assert_output_contains() {
    local desc="$1" expected="$2" output="$3"
    if echo "$output" | grep -q "$expected"; then
        echo "  PASS: $desc"
        ((PASS++))
    else
        echo "  FAIL: $desc (output missing '$expected')"
        ((FAIL++))
        ERRORS="${ERRORS}\n  - $desc"
    fi
}

assert_ge() {
    local desc="$1" actual="$2" min="$3"
    if [[ "$actual" -ge "$min" ]]; then
        echo "  PASS: $desc (${actual} >= ${min})"
        ((PASS++))
    else
        echo "  FAIL: $desc (${actual} < ${min})"
        ((FAIL++))
        ERRORS="${ERRORS}\n  - $desc"
    fi
}

assert_le() {
    local desc="$1" actual="$2" max="$3"
    if [[ "$actual" -le "$max" ]]; then
        echo "  PASS: $desc (${actual} <= ${max})"
        ((PASS++))
    else
        echo "  FAIL: $desc (${actual} > ${max})"
        ((FAIL++))
        ERRORS="${ERRORS}\n  - $desc"
    fi
}

# ============================================================================
# Tests for: jls wait
# ============================================================================

test_wait_returns_when_idle() {
    echo "TEST: wait returns 0 when session is idle"
    local output
    output=$($JLS wait "$TEST_SESSION" --timeout 5 2>&1)
    local rc=$?
    assert_exit_code "exit code is 0" 0 "$rc"
    assert_output_contains "prints completion message" "idle" "$output"
}

test_wait_blocks_until_done() {
    echo "TEST: wait blocks until command finishes"
    # Send a 2-second sleep command
    tmux send-keys -t "$TEST_SESSION" 'sleep 2' C-m
    sleep 0.3  # let it start executing

    local start end elapsed output
    start=$(date +%s)
    output=$($JLS wait "$TEST_SESSION" --timeout 10 2>&1)
    local rc=$?
    end=$(date +%s)
    elapsed=$((end - start))

    assert_exit_code "exit code is 0" 0 "$rc"
    assert_ge "waited at least 1s" "$elapsed" 1
    assert_output_contains "prints completion message" "completed" "$output"
}

test_wait_timeout() {
    echo "TEST: wait times out and returns 1"
    # Send a long-running command
    tmux send-keys -t "$TEST_SESSION" 'sleep 60' C-m
    sleep 0.3  # let it start

    local start end elapsed output
    start=$(date +%s)
    output=$($JLS wait "$TEST_SESSION" --timeout 2 2>&1)
    local rc=$?
    end=$(date +%s)
    elapsed=$((end - start))

    assert_exit_code "exit code is 1 on timeout" 1 "$rc"
    assert_le "didn't wait much longer than timeout" "$elapsed" 4
    assert_output_contains "prints timeout message" "Timeout" "$output"

    # Clean up - interrupt the sleep
    tmux send-keys -t "$TEST_SESSION" C-c
    sleep 0.5
}

test_wait_nonexistent_session() {
    echo "TEST: wait returns 1 for nonexistent session"
    local output
    output=$($JLS wait "julia_nonexistent_session" --timeout 1 2>&1)
    local rc=$?
    assert_exit_code "exit code is 1" 1 "$rc"
    assert_output_contains "prints error message" "not found" "$output"
}

# ============================================================================
# Tests for: Julia exiting (the pane falls back to a shell with no julia> prompt)
# ============================================================================

set_prompt() {
    tmux send-keys -t "$TEST_SESSION" "export PS1='$1'" C-m
    sleep 0.3
    tmux send-keys -t "$TEST_SESSION" 'clear' C-m
    sleep 0.3
}

test_wait_julia_exits_midwait() {
    echo "TEST: wait returns 3 when Julia exits while it waits"
    # A busy command, after which the prompt is no longer julia>: as when Julia crashes or
    # exits and the shell takes the pane back. Before the fix, wait polled forever.
    tmux send-keys -t "$TEST_SESSION" "sleep 2; PS1='$ '" C-m
    sleep 0.3

    local start end elapsed output
    start=$(date +%s)
    output=$($JLS wait "$TEST_SESSION" --timeout 10 2>&1)
    local rc=$?
    end=$(date +%s)
    elapsed=$((end - start))

    assert_exit_code "exit code is 3" 3 "$rc"
    assert_le "returned soon after the exit, not at the timeout" "$elapsed" 5
    assert_output_contains "says Julia is not running" "not running" "$output"
    set_prompt 'julia> '
}

test_wait_julia_already_gone() {
    echo "TEST: wait returns 3 at once when Julia has already exited"
    set_prompt '$ '
    local start end elapsed output
    start=$(date +%s)
    output=$($JLS wait "$TEST_SESSION" --timeout 10 2>&1)
    local rc=$?
    end=$(date +%s)
    elapsed=$((end - start))

    assert_exit_code "exit code is 3" 3 "$rc"
    assert_le "returned at once" "$elapsed" 2
    assert_output_contains "shows the session's last lines" "Last lines" "$output"
    set_prompt 'julia> '
}

test_run_julia_gone() {
    echo "TEST: run returns 3 and sends nothing when Julia has exited"
    set_prompt '$ '
    local script="/tmp/test_wait_gone_$$.jl"
    echo 'println("should not run")' > "$script"
    local output
    # run takes the session's short name (julia_<name> → <name>) as its target.
    output=$($JLS run "${TEST_SESSION#julia_}" "$script" -o 2>&1)
    local rc=$?
    local pane
    pane=$(tmux capture-pane -t "$TEST_SESSION" -p)

    assert_exit_code "exit code is 3" 3 "$rc"
    assert_output_contains "says Julia is not running" "not running" "$output"
    if [[ "$pane" == *include* ]]; then
        echo "  FAIL: the include command was sent to the shell"
        FAIL=$((FAIL + 1))
        ERRORS="$ERRORS\n  - run sent the script to a session without Julia"
    else
        echo "  PASS: nothing was sent to the shell"
        PASS=$((PASS + 1))
    fi
    rm -f "$script"
    set_prompt 'julia> '
}

test_wait_error_exit() {
    echo "TEST: wait returns 2 when the last command's output has a Julia ERROR: line"
    tmux send-keys -t "$TEST_SESSION" 'echo "ERROR: UndefVarError: x not defined"' C-m
    sleep 0.5
    local output
    output=$($JLS wait "$TEST_SESSION" --timeout 5 2>&1)
    local rc=$?
    assert_exit_code "exit code is 2" 2 "$rc"
    assert_output_contains "says the output has an error" "ERROR: line" "$output"

    echo "TEST: wait returns 0 again once a later command succeeds"
    tmux send-keys -t "$TEST_SESSION" 'echo "an earlier ERROR: is not at line start"' C-m
    sleep 0.5
    output=$($JLS wait "$TEST_SESSION" --timeout 5 2>&1)
    rc=$?
    assert_exit_code "exit code is 0" 0 "$rc"
    set_prompt 'julia> '
}

test_run_timeout() {
    echo "TEST: run --await --timeout gives up and returns 1 while the command runs on"
    local script="/tmp/test_wait_timeout_$$.jl"
    echo 'println("unused")' > "$script"
    # Keep the session busy, so the sent script cannot finish before the timeout.
    tmux send-keys -t "$TEST_SESSION" 'sleep 4' C-m
    sleep 0.3
    local start end elapsed output
    start=$(date +%s)
    output=$($JLS run "${TEST_SESSION#julia_}" "$script" --await --timeout 1 2>&1)
    local rc=$?
    end=$(date +%s)
    elapsed=$((end - start))
    assert_exit_code "exit code is 1" 1 "$rc"
    assert_le "returned at the timeout, not when the command ended" "$elapsed" 3
    assert_output_contains "says it timed out" "Timeout" "$output"

    echo "TEST: run accepts --timeout=SECS"
    start=$(date +%s)
    output=$($JLS run "${TEST_SESSION#julia_}" "$script" -o --timeout=1 2>&1)
    rc=$?
    end=$(date +%s)
    elapsed=$((end - start))
    assert_exit_code "exit code is 1" 1 "$rc"
    assert_le "returned at the timeout" "$elapsed" 3

    # Let the busy command and the queued input finish before the next test.
    $JLS wait "$TEST_SESSION" --timeout 10 >/dev/null 2>&1
    rm -f "$script"
    set_prompt 'julia> '
}

test_run_timeout_needs_value() {
    echo "TEST: run --timeout without a value is an error"
    local script="/tmp/test_wait_novalue_$$.jl"
    echo 'println("unused")' > "$script"
    local output
    output=$($JLS run "${TEST_SESSION#julia_}" "$script" -o --timeout 2>&1)
    local rc=$?
    assert_exit_code "exit code is 1" 1 "$rc"
    assert_output_contains "says a value is needed" "requires a value" "$output"
    rm -f "$script"
}

# ============================================================================
# Tests for: jls run -o (waits for completion)
# ============================================================================

test_run_output_waits() {
    echo "TEST: run -o waits for command to finish before showing output"
    # Create a tiny script that sleeps then prints
    local script="/tmp/test_wait_$$.jl"
    echo 'sleep 2; println("hello from wait test")' > "$script"

    # We can't actually run Julia (no session with real Julia), but we can
    # verify the old sleep-1 behavior is gone by checking that run -o
    # accepts the same args. Full integration test requires real Julia.
    # For now, just verify the flag is accepted.
    echo "  SKIP: requires real Julia session (tested manually)"
}

# ============================================================================
# Tests for: the session lock
# ============================================================================

test_lock_excludes() {
    echo "TEST: the session lock lets one process in at a time"
    # Separate processes that exit at once, as concurrent jls calls do. Each takes the lock,
    # reads a counter, and writes it back plus one; a lost update means two held the lock.
    local state
    state=$(mktemp -d "${TMPDIR:-/tmp}/jls_lock.XXXXXX")
    local i
    for i in $(seq 1 30); do
        JLS_STATE_DIR="$state" bash -c '
            source "$1"
            _lock s 0
            f="$(_state_dir s)/count"
            n=$(cat "$f" 2>/dev/null || echo 0)
            echo $((n + 1)) > "$f"
            _unlock' _ "$JLS" &
    done
    wait
    local count
    count=$(cat "$state/juliaserver-$UID/s/count")
    if [[ "$count" == 30 ]]; then
        echo "  PASS: no lost updates (30 of 30)"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: lost updates ($count of 30)"
        FAIL=$((FAIL + 1))
        ERRORS="$ERRORS\n  - the session lock let two processes in"
    fi
    rm -rf "$state"
}

test_lock_timeout() {
    echo "TEST: a held lock times out instead of blocking forever"
    local state
    state=$(mktemp -d "${TMPDIR:-/tmp}/jls_lock.XXXXXX")
    # The holder's own child must not inherit the lock's descriptor (9>&-), or the child keeps
    # the lock after the holder dies. jls's own children while it holds the lock (tmux,
    # cat, a 0.1s sleep) live for milliseconds.
    JLS_STATE_DIR="$state" bash -c 'source "$1"; _lock s 0; touch "$2"; sleep 4 9>&-' _ "$JLS" "$state/held" &
    local holder=$!
    local i
    for i in $(seq 1 100); do [[ -f "$state/held" ]] && break; sleep 0.05; done
    local start=$SECONDS rc=0
    JLS_STATE_DIR="$state" bash -c 'source "$1"; _lock s "$(_deadline_for 1)"' _ "$JLS" || rc=$?
    assert_exit_code "exit code is 1" 1 "$rc"
    assert_le "gave up near the timeout" $((SECONDS - start)) 3
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    echo "TEST: a lock is free once its holder is killed"
    rc=0
    JLS_STATE_DIR="$state" bash -c 'source "$1"; _lock s "$(_deadline_for 1)"' _ "$JLS" || rc=$?
    assert_exit_code "exit code is 0" 0 "$rc"
    rm -rf "$state"
}

# ============================================================================
# Run
# ============================================================================

trap teardown EXIT
echo "Setting up test session..."
setup
echo ""

test_wait_returns_when_idle
echo ""
test_wait_blocks_until_done
echo ""
test_wait_timeout
echo ""
test_wait_nonexistent_session
echo ""
test_wait_julia_exits_midwait
echo ""
test_wait_julia_already_gone
echo ""
test_run_julia_gone
echo ""
test_wait_error_exit
echo ""
test_run_timeout
echo ""
test_run_timeout_needs_value
echo ""
test_run_output_waits
echo ""
test_lock_excludes
echo ""
test_lock_timeout

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
if [[ -n "$ERRORS" ]]; then
    echo -e "Failures:$ERRORS"
fi
echo "========================================"
[[ $FAIL -eq 0 ]] || exit 1
