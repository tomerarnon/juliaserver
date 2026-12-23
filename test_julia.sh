#!/usr/bin/env bash
# Integration tests for juliaserver against a real Julia session in tmux.
# Needs julia and tmux on PATH. Run with: make test-julia

set -uo pipefail

JLS="$(cd "$(dirname "$0")" && pwd)/juliaserver"
NAME="jlstest$$"
SESSION="julia_$NAME"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/jls_test.XXXXXX") || exit 1
export JLS_STATE_DIR="$WORK/state"
# A private tmux server, so the tests never touch the user's.
unset TMUX
export TMUX_TMPDIR="$WORK"
PASS=0
FAIL=0
ERRORS=""

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); ERRORS="$ERRORS\n  - $1"; }

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then pass "$desc"; else fail "$desc (expected '$expected', got '$actual')"; fi
}

assert_contains() {
    local desc="$1" expected="$2" output="$3"
    if [[ "$output" == *"$expected"* ]]; then pass "$desc"; else fail "$desc (output missing '$expected')"; fi
}

assert_not_contains() {
    local desc="$1" unexpected="$2" output="$3"
    if [[ "$output" != *"$unexpected"* ]]; then pass "$desc"; else fail "$desc (output has '$unexpected')"; fi
}

assert_le() {
    local desc="$1" actual="$2" max="$3"
    if [[ "$actual" -le "$max" ]]; then pass "$desc ($actual <= $max)"; else fail "$desc ($actual > $max)"; fi
}

dump_state() {
    # Show the session's request files and terminal, to debug a failure.
    local dir="$JLS_STATE_DIR/juliaserver-$UID/$SESSION"
    [[ -d "$JLS_STATE_DIR" ]] && dir=$(find "$JLS_STATE_DIR" -maxdepth 2 -name "$SESSION" | head -1)
    echo "  --- state: $dir"
    local f
    for f in "$dir"/runs/*.req; do
        local b="${f%.req}"
        echo "  $(basename "$b"): src=[$(tr '\n' ' ' < "$b.src" | cut -c1-60)] status=$(cat "$b.status" 2>/dev/null) sent=$(cat "$b.sent" 2>/dev/null) started=$([[ -f $b.started ]] && echo y)"
    done
    echo "  --- pane:"
    tmux capture-pane -t "$SESSION" -p -J -S -60 | grep -v '^$' | tail -40 | sed 's/^/  | /'
}

cleanup() {
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    tmux kill-session -t "julia_${NAME}_legacy" 2>/dev/null || true
    tmux kill-session -t "julia_${NAME}_env" 2>/dev/null || true
    tmux kill-session -t "julia_${NAME}_deaf" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT


test_repl_modes() {
    echo "TEST: a request still runs when the REPL was left in help?> or shell> mode"
    local key out rc
    for key in '?' ';'; do
        tmux send-keys -t "$SESSION" -l "$key"
        sleep 0.5
        out=$("$JLS" eval "$NAME" '3 + 3' --timeout 20 2>&1); rc=$?
        assert_eq "after '$key': exit code is 0" 0 "$rc"
        assert_eq "after '$key': output" "6" "$out"
    done
}

test_revise() {
    echo "TEST: Revise picks up an edited source file between requests"
    if [[ "$("$JLS" eval "$NAME" 'isdefined(Main, :Revise)' 2>&1)" != true ]]; then
        echo "  SKIP: Revise.jl is not installed"
        return
    fi
    local pkg="$WORK/RevTest"
    mkdir -p "$pkg/src"
    printf 'name = "RevTest"\nuuid = "4c1b1a5e-1f2a-4b1e-9b8e-0a1b2c3d4e5f"\nversion = "0.1.0"\n' > "$pkg/Project.toml"
    printf 'module RevTest\nanswer() = 1\nend\n' > "$pkg/src/RevTest.jl"
    local out
    # The first load prints a precompilation note before the value.
    out=$("$JLS" eval "$NAME" "pushfirst!(LOAD_PATH, \"$WORK\"); using RevTest; RevTest.answer()" --timeout 120 2>&1)
    assert_eq "first version" "1" "$(echo "$out" | tail -1)"
    sleep 1.1  # file systems with 1s mtime resolution
    printf 'module RevTest\nanswer() = 2\nend\n' > "$pkg/src/RevTest.jl"
    sleep 0.5
    out=$("$JLS" eval "$NAME" 'RevTest.answer()' --timeout 30 2>&1)
    assert_eq "edited version, no restart" "2" "$out"
}

test_gui_display_wins() {
    echo "TEST: a display pushed by a package (e.g. a plot window) still gets the value"
    local marker="$WORK/gui_shown"
    local out rc
    out=$("$JLS" eval "$NAME" "struct FakeFig end
struct FakeGUI <: AbstractDisplay end
Base.display(::FakeGUI, ::FakeFig) = (write(\"$marker\", \"shown\"); nothing)
pushdisplay(FakeGUI());" 2>&1)
    out=$("$JLS" eval "$NAME" 'FakeFig()' 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "the package display showed it" "shown" "$(cat "$marker" 2>/dev/null)"
    assert_eq "nothing was printed as text" "" "$out"
    out=$("$JLS" eval "$NAME" '[1, 2]' 2>&1)
    assert_contains "values the package cannot show are still printed" "2-element Vector{Int64}" "$out"
    "$JLS" eval "$NAME" 'popdisplay(); nothing' > /dev/null 2>&1
}

test_session_commands() {
    echo "TEST: list, info and print N"
    local out
    out=$("$JLS" list 2>&1)
    assert_contains "list shows the session" "$SESSION" "$out"
    out=$("$JLS" info "$NAME" 2>&1)
    assert_contains "info shows the session" "Session: $SESSION" "$out"
    assert_contains "info says idle" "Status: idle" "$out"
    assert_contains "info finds the Julia process" "Processes: 1" "$out"
    "$JLS" send "$NAME" 'sleep(3)' > /dev/null 2>&1
    sleep 0.5
    out=$("$JLS" info "$NAME" 2>&1)
    assert_contains "info says busy while a request runs" "Status: busy (r" "$out"
    "$JLS" wait "$NAME" --timeout 20 > /dev/null 2>&1
    out=$("$JLS" print "$NAME" 5 2>&1)
    assert_contains "print N shows the terminal" "julia>" "$out"
}

test_kill() {
    echo "TEST: kill ends the session and removes its state; killall reports none left"
    local dir
    dir=$(find "$JLS_STATE_DIR" -maxdepth 2 -name "$SESSION" | head -1)
    local out rc
    out=$("$JLS" kill "$NAME" 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    if tmux has-session -t "$SESSION" 2>/dev/null; then fail "the tmux session is gone"; else pass "the tmux session is gone"; fi
    if [[ -n "$dir" && ! -d "$dir" ]]; then pass "the state directory is removed"; else fail "the state directory is removed ($dir)"; fi
    out=$("$JLS" eval "$NAME" '1' 2>&1); rc=$?
    assert_eq "eval on a killed session exits 1" 1 "$rc"
    assert_contains "and says it is not running" "not running" "$out"
}

# ============================================================================

test_launch() {
    echo "TEST: launch waits until the session is ready"
    local out rc
    out=$(cd "$WORK" && "$JLS" launch --name "$NAME" --timeout 300 < /dev/null 2>&1)
    rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_contains "says it is ready" "is ready" "$out"
}

test_caller_environment() {
    echo "TEST: a session gets the caller's JULIA* variables, not the tmux server's"
    local name="${NAME}_env" out rc
    tmux set-environment -g JULIA_JLS_STALE "from-server="  # a trailing = must survive
    tmux set-environment -g JULIA_JLS_BOTH from-server
    # Stands for a shell startup file that sets a variable the caller does not have.
    tmux set-option -g default-command "env JULIA_JLS_RC=from-rc /bin/sh"
    mkdir -p "$WORK/marker-path"
    out=$(cd "$WORK" && PATH="$PATH:$WORK/marker-path" JULIA_JLS_BOTH="it's \$HOME; from caller" "$JLS" launch --name "$name" --timeout 300 < /dev/null 2>&1)
    rc=$?
    assert_eq "launch exits 0" 0 "$rc"
    out=$("$JLS" eval "$name" 'print(get(ENV, "JULIA_JLS_BOTH", "unset"))' 2>&1)
    assert_eq "the caller's value wins" "it's \$HOME; from caller" "$out"
    out=$("$JLS" eval "$name" 'print(get(ENV, "JULIA_JLS_STALE", "unset"))' 2>&1)
    assert_eq "the server's leftover is removed" "unset" "$out"
    out=$("$JLS" eval "$name" 'print(get(ENV, "JULIA_JLS_RC", "unset"))' 2>&1)
    assert_eq "a startup file's variable survives" "from-rc" "$out"
    out=$("$JLS" eval "$name" 'print(last(split(ENV["PATH"], ":")))' 2>&1)
    assert_eq "the caller's PATH is used" "$WORK/marker-path" "$out"
    "$JLS" kill "$name" > /dev/null 2>&1
    tmux set-option -g -u default-command
    tmux set-environment -g -u JULIA_JLS_STALE
    tmux set-environment -g -u JULIA_JLS_BOTH
}

test_launch_repairs_deaf_julia() {
    echo "TEST: a Julia that starts with SIGINT ignored can still be interrupted"
    if [[ "$(uname)" != Darwin ]]; then
        echo "  SKIP: the startup race is specific to macOS"
        return
    fi
    local name="${NAME}_deaf" out rc julia
    julia=$(command -v julia)
    mkdir -p "$WORK/bin"
    # A julia that really does ignore SIGINT at startup, as after Julia's startup race.
    printf 'ccall(:signal, Ptr{Cvoid}, (Cint, Ptr{Cvoid}), 2, Ptr{Cvoid}(1))\ntouch("%s/bin/was_deaf")\n' "$WORK" > "$WORK/bin/deaf.jl"
    printf '#!/bin/sh\nexec "%s" -L "%s/bin/deaf.jl" "$@"\n' "$julia" "$WORK" > "$WORK/bin/julia"
    chmod +x "$WORK/bin/julia"
    out=$(cd "$WORK" && PATH="$WORK/bin:$PATH" "$JLS" launch --name "$name" --timeout 300 < /dev/null 2>&1)
    rc=$?
    assert_eq "launch exits 0" 0 "$rc"
    assert_not_contains "no warning" "ignores interrupts" "$out"
    assert_eq "Julia did start with SIGINT ignored" yes "$([[ -f "$WORK/bin/was_deaf" ]] && echo yes)"
    "$JLS" eval "$name" 'sleep(60)' > "$WORK/deaf.txt" 2>&1 &
    local pid=$!
    sleep 5
    "$JLS" send "$name" interrupt > /dev/null
    wait $pid
    assert_eq "the session can be interrupted" 2 "$?"
    assert_contains "by the interrupt" "InterruptException" "$(cat "$WORK/deaf.txt")"
    assert_eq "and survives it" "2" "$("$JLS" eval "$name" '1 + 1' 2>&1)"
    "$JLS" kill "$name" > /dev/null 2>&1
}

test_eval_value() {
    echo "TEST: eval prints the value like the REPL and exits 0"
    local out rc
    out=$("$JLS" eval "$NAME" 'sum(1:10)' 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "output is the value" "55" "$out"

    out=$("$JLS" eval "$NAME" 'y = 41;' 2>&1); rc=$?
    assert_eq "a trailing semicolon hides the value" "" "$out"
    out=$("$JLS" eval "$NAME" 'y + 1' 2>&1)
    assert_eq "state persists between calls" "42" "$out"
}

test_eval_stdin() {
    echo "TEST: eval reads multi-line code from stdin"
    local out rc
    out=$("$JLS" eval "$NAME" 2>&1 <<'JL'
s = 0
for i in 1:4
    global s += i
end
println("s = ", s)
JL
)
    rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "output" "s = 10" "$out"
}

test_eval_error() {
    echo "TEST: eval exits 2 on an error and shows it without wrapper frames"
    local out rc
    out=$("$JLS" eval "$NAME" 'println("before"); error("boom")' 2>&1); rc=$?
    assert_eq "exit code is 2" 2 "$rc"
    assert_contains "output before the error is kept" "before" "$out"
    assert_contains "shows the error" "ERROR: boom" "$out"
    assert_contains "shows the user's frame" "top-level scope" "$out"
    assert_not_contains "no wrapper frames" "JLSServer" "$out"
    assert_not_contains "no include_string frames" "include_string" "$out"
}

test_logging_and_display() {
    echo "TEST: logging, stderr and display() are captured"
    local out
    out=$("$JLS" eval "$NAME" '@info "info msg"; @warn "warn msg"; println(stderr, "to stderr"); display([1 2]); nothing' 2>&1)
    assert_contains "@info" "info msg" "$out"
    assert_contains "@warn" "warn msg" "$out"
    assert_contains "stderr" "to stderr" "$out"
    assert_contains "display" "1×2 Matrix{Int64}" "$out"
}

test_long_output() {
    echo "TEST: long output and long lines are complete (no 80-column wrap, no history limit)"
    local script="$WORK/long.jl"
    cat > "$script" <<'JL'
println("x"^1000)
for i in 1:20000
    println("line ", i)
end
JL
    local out rc
    out=$("$JLS" run "$NAME" "$script" --await 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "line count" 20001 "$(echo "$out" | wc -l | tr -d ' ')"
    local first="${out%%$'\n'*}"
    assert_eq "first line is 1000 characters" 1000 "${#first}"
    assert_eq "last line" "line 20000" "$(echo "$out" | tail -1)"
}

test_run_module_and_args() {
    echo "TEST: run isolates the script in JLSClientModule and passes ARGS"
    local script="$WORK/args.jl"
    printf 'z = 7\nprintln(ARGS)\nprintln(@__MODULE__)\n' > "$script"
    local out rc
    out=$("$JLS" run "$NAME" "$script" -o a "b c" 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_contains "ARGS" '["a", "b c"]' "$out"
    assert_contains "module" "JLSClientModule" "$out"
    assert_not_contains "no replacing-module warning" "replacing module" "$out"
    out=$("$JLS" eval "$NAME" 'JLSClientModule.z' 2>&1)
    assert_eq "results stay inspectable" "7" "$out"

    out=$("$JLS" run "$NAME" "$script" -o 2>&1)
    assert_contains "a run without args gets empty ARGS" 'String[]' "$out"
    assert_not_contains "still no replacing-module warning" "replacing module" "$out"

    echo "TEST: run -m runs in Main"
    out=$("$JLS" run "$NAME" "$script" -m -o 2>&1)
    assert_contains "module is Main" "Main" "$out"
    out=$("$JLS" eval "$NAME" 'z' 2>&1)
    assert_eq "defines z in Main" "7" "$out"
}

test_script_path_with_quote() {
    echo "TEST: a script path with a quote and spaces works"
    local script="$WORK/it's a \"test\".jl"
    echo 'println("quoted path ok")' > "$script"
    local out rc
    out=$("$JLS" run "$NAME" "$script" -o 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "output" "quoted path ok" "$out"
}

test_script_error() {
    echo "TEST: run --await exits 2 on an error in the script"
    local script="$WORK/err.jl"
    printf 'f(x) = x < 0 ? throw(DomainError(x)) : x\nf(-1)\n' > "$script"
    local out rc
    out=$("$JLS" run "$NAME" "$script" --await 2>&1); rc=$?
    assert_eq "exit code is 2" 2 "$rc"
    assert_contains "shows the error" "DomainError" "$out"
    assert_contains "points at the script" "err.jl:2" "$out"
    assert_not_contains "no warnings while printing the error" "WARNING" "$out"
}

test_concurrent_callers() {
    echo "TEST: concurrent callers each get only their own output"
    local k
    for k in 1 2 3 4; do
        "$JLS" eval "$NAME" "for i in 1:3; println(\"caller $k step \$i\"); sleep(0.2); end; $k" > "$WORK/conc$k.txt" 2>&1 &
    done
    wait
    for k in 1 2 3 4; do
        local out others
        out=$(cat "$WORK/conc$k.txt")
        others=$(echo "$out" | grep -c "caller [^$k]" || true)
        assert_eq "caller $k has its three lines" 3 "$(echo "$out" | grep -c "caller $k step")"
        assert_eq "caller $k has no other caller's lines" 0 "$others"
        assert_eq "caller $k ends with its value" "$k" "$(echo "$out" | tail -1)"
    done
    if [[ $FAIL -gt 0 ]]; then
        for k in 1 2 3 4; do echo "  --- caller $k output:"; sed 's/^/  | /' "$WORK/conc$k.txt"; done
        dump_state
    fi
}

test_timeout_then_wait() {
    echo "TEST: eval --timeout exits 1 and the code keeps running; wait and print get the result"
    local start out rc
    start=$SECONDS
    out=$("$JLS" eval "$NAME" 'sleep(3); println("finished late")' --timeout 1 2>&1); rc=$?
    assert_eq "exit code is 1" 1 "$rc"
    assert_le "returned near the timeout" $((SECONDS - start)) 3
    assert_contains "says it timed out" "Timeout" "$out"
    out=$("$JLS" wait "$NAME" --timeout 20 2>&1); rc=$?
    assert_eq "wait exits 0" 0 "$rc"
    out=$("$JLS" print "$NAME" 2>&1)
    assert_eq "print shows the late output" "finished late" "$out"
}

test_send_queues() {
    echo "TEST: send returns at once; a following eval waits its turn"
    local start out rc
    start=$SECONDS
    "$JLS" send "$NAME" 'sleep(2); println("first")' > /dev/null 2>&1
    assert_le "send returned at once" $((SECONDS - start)) 1
    out=$("$JLS" eval "$NAME" 'println("second")' 2>&1); rc=$?
    assert_eq "eval exit code is 0" 0 "$rc"
    assert_eq "eval sees only its own output" "second" "$out"
}

test_interrupt() {
    echo "TEST: interrupt stops a running eval, which exits 2; the session survives"
    "$JLS" eval "$NAME" 'sleep(60)' > "$WORK/intr.txt" 2>&1 &
    local pid=$!
    sleep 2
    "$JLS" send "$NAME" interrupt > /dev/null
    wait $pid
    local rc=$?
    assert_eq "exit code is 2" 2 "$rc"
    assert_contains "reports the interrupt" "InterruptException" "$(cat "$WORK/intr.txt")"
    assert_contains "status is interrupted" "interrupted" "$(cat "$WORK/intr.txt")"
    assert_eq "session still works" "2" "$("$JLS" eval "$NAME" '1 + 1' 2>&1)"
}

test_legacy_session() {
    echo "TEST: a session started without the wrapper gets it on first use"
    local legacy="julia_${NAME}_legacy"
    tmux new-session -d -s "$legacy" -c "$WORK" -e "PWD=$WORK"
    tmux send-keys -t "$legacy" "cd '$WORK' && julia" Enter
    # Wait for the old-style session's julia> prompt, as a running session would have.
    local i
    for i in $(seq 1 600); do
        tmux capture-pane -t "$legacy" -p | grep -q '^julia>' && break
        sleep 0.2
    done
    local out rc
    out=$("$JLS" eval "$legacy" 'println("injected")' --timeout 120 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "output" "injected" "$out"
    tmux kill-session -t "$legacy"
}

test_julia_exit() {
    echo "TEST: eval exits 3 when Julia exits; later calls also exit 3"
    local out rc
    out=$("$JLS" eval "$NAME" 'exit()' --timeout 30 2>&1); rc=$?
    assert_eq "exit code is 3" 3 "$rc"
    assert_contains "says Julia is not running" "not running" "$out"
    out=$("$JLS" eval "$NAME" '1' --timeout 5 2>&1); rc=$?
    assert_eq "next eval exits 3" 3 "$rc"
}


test_repl_modes() {
    echo "TEST: a request still runs when the REPL was left in help?> or shell> mode"
    local key out rc
    for key in '?' ';'; do
        tmux send-keys -t "$SESSION" -l "$key"
        sleep 0.5
        out=$("$JLS" eval "$NAME" '3 + 3' --timeout 20 2>&1); rc=$?
        assert_eq "after '$key': exit code is 0" 0 "$rc"
        assert_eq "after '$key': output" "6" "$out"
    done
}

test_revise() {
    echo "TEST: Revise picks up an edited source file between requests"
    if [[ "$("$JLS" eval "$NAME" 'isdefined(Main, :Revise)' 2>&1)" != true ]]; then
        echo "  SKIP: Revise.jl is not installed"
        return
    fi
    local pkg="$WORK/RevTest"
    mkdir -p "$pkg/src"
    printf 'name = "RevTest"\nuuid = "4c1b1a5e-1f2a-4b1e-9b8e-0a1b2c3d4e5f"\nversion = "0.1.0"\n' > "$pkg/Project.toml"
    printf 'module RevTest\nanswer() = 1\nend\n' > "$pkg/src/RevTest.jl"
    local out
    # The first load prints a precompilation note before the value.
    out=$("$JLS" eval "$NAME" "pushfirst!(LOAD_PATH, \"$WORK\"); using RevTest; RevTest.answer()" --timeout 120 2>&1)
    assert_eq "first version" "1" "$(echo "$out" | tail -1)"
    sleep 1.1  # file systems with 1s mtime resolution
    printf 'module RevTest\nanswer() = 2\nend\n' > "$pkg/src/RevTest.jl"
    sleep 0.5
    out=$("$JLS" eval "$NAME" 'RevTest.answer()' --timeout 30 2>&1)
    assert_eq "edited version, no restart" "2" "$out"
}

test_gui_display_wins() {
    echo "TEST: a display pushed by a package (e.g. a plot window) still gets the value"
    local marker="$WORK/gui_shown"
    local out rc
    out=$("$JLS" eval "$NAME" "struct FakeFig end
struct FakeGUI <: AbstractDisplay end
Base.display(::FakeGUI, ::FakeFig) = (write(\"$marker\", \"shown\"); nothing)
pushdisplay(FakeGUI());" 2>&1)
    out=$("$JLS" eval "$NAME" 'FakeFig()' 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    assert_eq "the package display showed it" "shown" "$(cat "$marker" 2>/dev/null)"
    assert_eq "nothing was printed as text" "" "$out"
    out=$("$JLS" eval "$NAME" '[1, 2]' 2>&1)
    assert_contains "values the package cannot show are still printed" "2-element Vector{Int64}" "$out"
    "$JLS" eval "$NAME" 'popdisplay(); nothing' > /dev/null 2>&1
}

test_session_commands() {
    echo "TEST: list, info and print N"
    local out
    out=$("$JLS" list 2>&1)
    assert_contains "list shows the session" "$SESSION" "$out"
    out=$("$JLS" info "$NAME" 2>&1)
    assert_contains "info shows the session" "Session: $SESSION" "$out"
    assert_contains "info says idle" "Status: idle" "$out"
    assert_contains "info finds the Julia process" "Processes: 1" "$out"
    "$JLS" send "$NAME" 'sleep(3)' > /dev/null 2>&1
    sleep 0.5
    out=$("$JLS" info "$NAME" 2>&1)
    assert_contains "info says busy while a request runs" "Status: busy (r" "$out"
    "$JLS" wait "$NAME" --timeout 20 > /dev/null 2>&1
    out=$("$JLS" print "$NAME" 5 2>&1)
    assert_contains "print N shows the terminal" "julia>" "$out"
}

test_kill() {
    echo "TEST: kill ends the session and removes its state; killall reports none left"
    local dir
    dir=$(find "$JLS_STATE_DIR" -maxdepth 2 -name "$SESSION" | head -1)
    local out rc
    out=$("$JLS" kill "$NAME" 2>&1); rc=$?
    assert_eq "exit code is 0" 0 "$rc"
    if tmux has-session -t "$SESSION" 2>/dev/null; then fail "the tmux session is gone"; else pass "the tmux session is gone"; fi
    if [[ -n "$dir" && ! -d "$dir" ]]; then pass "the state directory is removed"; else fail "the state directory is removed ($dir)"; fi
    out=$("$JLS" eval "$NAME" '1' 2>&1); rc=$?
    assert_eq "eval on a killed session exits 1" 1 "$rc"
    assert_contains "and says it is not running" "not running" "$out"
}

# ============================================================================

test_launch
for t in test_caller_environment test_launch_repairs_deaf_julia test_eval_value test_eval_stdin test_eval_error test_logging_and_display test_long_output \
         test_run_module_and_args test_script_path_with_quote test_script_error test_concurrent_callers \
         test_timeout_then_wait test_send_queues test_interrupt test_repl_modes test_revise \
         test_gui_display_wins test_session_commands test_legacy_session test_julia_exit; do
    echo ""
    $t
done

# A second session, to test kill after the first one has exited.
echo ""
"$JLS" launch --name "$NAME" --timeout 300 < /dev/null > /dev/null 2>&1
test_kill

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
if [[ -n "$ERRORS" ]]; then
    echo -e "Failures:$ERRORS"
fi
echo "========================================"
[[ $FAIL -eq 0 ]]
