---
name: juliaserver
description: Use when running Julia code, scripts or tests. Runs them in a persistent Julia session (jls/juliaserver) instead of a fresh `julia` process, so packages stay loaded and Revise picks up edits. Covers launch, eval, run, exit codes, timeouts, interrupts and long runs.
---

# juliaserver (jls)

`jls` keeps a Julia REPL running in tmux, with Revise.jl loaded. Loading packages again in a
fresh `julia` costs seconds to minutes, so run Julia through `jls`, never raw `julia`.
The person can attach to the same session (`jls attach .`) and see everything you run.

## Start

- `jls launch .` starts a session for the project in the current directory and returns when
  it is ready. Run it once if a command says the session is not running. Do not fall back to
  raw `julia`.
- Do not `jls kill` or relaunch a running session unless the project's dependencies changed
  (Pkg add/rm/up) or the session is broken. Revise reloads source edits without a restart.
- Several agents can use one session at the same time. Requests queue, and each caller gets
  only its own output.

## Run code

- `jls eval . 'expr'` evaluates code in `Main` and prints its output and value, as the REPL
  would. Use it for one-off expressions; no scratch file needed.
- Multi-line code goes on stdin, which avoids shell quoting problems:

  ```bash
  jls eval . <<'JL'
  using Statistics
  x = rand(100)
  (mean(x), std(x))
  JL
  ```

- `jls run . script.jl --await` runs a script, waits, and prints its complete output. The
  script runs in a fresh `JLSClientModule` (inspect results with `JLSClientModule.x`); add
  `-m` to run it in `Main`. Arguments after the flags go to the script's `ARGS`.
- Tests: `jls run . test/runtests.jl --await --timeout 1800` when the test dependencies are in
  the session's environment; otherwise activate them first (e.g. with TestEnv.jl, if installed).
- Pkg: prefer `jls eval . 'using Pkg; Pkg.add("Foo")'` over Pkg-mode keystrokes.

## Exit codes (eval, run --await, wait)

| Code | Meaning | What to do |
|------|---------|------------|
| 0 | The code finished without throwing | Still read the output for failed tests and warnings |
| 1 | Timeout, or a usage error | The code keeps running. `jls wait . --timeout N` to wait more, or `jls send . interrupt` to stop it |
| 2 | The code threw an error, or was interrupted | The output ends with the error and stacktrace |
| 3 | Julia is not running (crashed or exited) | Read the last lines it prints, fix the cause, `jls launch .` |

## Timeouts and long runs

- Always pass `--timeout SECS` to `eval`, `run --await` and `wait` for anything that can run
  long: about twice the expected time, plus precompilation in a fresh session or worktree.
  A command without a timeout can block forever if the code hangs.
- For runs of more than a few minutes, run the same command in the background if your
  harness can notify you when it exits (for example a background shell or a monitor), and
  keep the `--timeout`. Do not poll in a loop.
- A run started without waiting (`jls run . script.jl`, `jls send . 'code'`) can be collected
  later with `jls wait . --timeout N` (exit codes above), then `jls print .` for its output.

## Other commands

- `jls send . interrupt`: Ctrl+C. Stops the running code; the session and its state survive.
- `jls print .`: the complete output of the last eval/run/send. `jls print . 100`: the last
  100 lines of the terminal.
- `jls list`, `jls info`: running sessions, with busy/idle state and memory.
- `jls attach .`: interactive REPL for the person (detach with Ctrl+b d). Not for agents.

Targets: `.` is the session for the current directory; `@env` or a path also work, and so
does a name given with `jls launch . --name NAME`.
