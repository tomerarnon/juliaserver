# juliaserver

**Keep Julia sessions alive in tmux so you never wait for compilation again.**

Solves the "time to first plot" and the "I have too many REPLs open" problem. Launch a Julia REPL once, then run scripts against it all day, forget it exists, use it again when you need it next week. Code changes reload instantly via Revise.jl, plots and interactive GUIs (e.g. with Makie, Plots) stay open between runs, session can be attached to when interaction is helpful, then detached from.

## Install

```bash
git clone https://github.com/tomerarnon/juliaserver
cd juliaserver
make install    # installs to ~/.local/bin, sets up jls alias and tab completion
```

Requires **tmux** and **Julia** (1.10+). Install Revise.jl for auto-reloading: `julia -e 'using Pkg; Pkg.add("Revise")'`

`make install` creates `jls` as an alias for `juliaserver`. All examples below use `jls`.

## Quick Start

```bash
cd ~/projects/myproject
jls launch .                      # start a session for this project

jls eval . 'sum(1:10)'            # evaluate code, print the value
jls run . script.jl -o            # run a script, show output
# edit script.jl... changes auto-reload via Revise!
jls run . script.jl -o            # run again instantly

jls print                         # check output from last command
jls send . 'x = 42'               # run code without waiting
jls attach .                      # drop into the REPL interactively
                                  # Ctrl+b d to detach (session keeps running)
jls kill .                        # done for the day
```

## Commands

Every command accepts a **target** to identify which session to use: `.` (current directory), `@env` (named environment), a path, or a named session label. If omitted, the global session is used.

### Core

#### `launch`

Start a Julia REPL session in tmux.

```bash
jls launch                        # global environment
jls launch .                      # current project
jls launch @dev                   # named environment
```

**Named sessions** with `--name`/`-n` let you run multiple sessions for the same project:

```bash
jls launch . --name analysis      # creates "julia_analysis"
jls launch . --name server        # creates "julia_server"
```

After launch, use the name directly with any command:

```bash
jls run analysis script.jl
jls print analysis
jls kill server
```

#### `eval`

Evaluate Julia code in `Main`, wait for it, and print its output and value the way the REPL does. Pass the code as one argument, or on stdin for multi-line code.

```bash
jls eval . 'sum(1:10)'            # prints 55
jls eval . 'x = 42;'              # trailing ; hides the value
jls eval . --timeout 60 <<'JL'
using Statistics
mean(rand(100))
JL
```

#### `run`

Run a script in an existing session. Scripts run in an isolated module by default to prevent namespace pollution.

```bash
jls run . script.jl               # current project session
jls run . script.jl -o            # run and show output
jls run . script.jl -m            # run in Main namespace (not isolated)
jls run . script.jl -a            # run and attach to session
jls run . script.jl arg1 arg2     # pass arguments via ARGS
```

| Flag | Short | Description |
|------|-------|-------------|
| `--output`, `--await` | `-o` | Wait for the script and print its output |
| `--timeout SECS` | | With `-o`, give up waiting after SECS (the script keeps running) |
| `--run-in-main` | `-m` | Run in Main namespace instead of isolated module |
| `--attach` | `-a` | Attach to session after sending the script |
| `--no-color` | | Strip ANSI color codes from output |

**When to use each mode:**
- **Isolated (default)**: One-off scripts, analyses, plots, testing
- **Main (`-m`)**: Defining utilities, loading data into REPL, interactive development

#### `print`

View the complete output of the last `eval`, `run` or `send`, including any error and its stacktrace.

```bash
jls print                         # output from last command
jls print 50                      # last 50 lines of the terminal
jls print . --no-color > log.txt  # save to file
```

#### `send`

Send Julia code to run in Main without waiting for it, or send Ctrl+C. Collect the result later with `wait` and `print`. Code that starts with `]`, `;` or `?` (Pkg, shell and help modes), or any code with `--raw`, is typed into the REPL as keystrokes instead.

```bash
jls send . 'using Plots'          # load a package
jls send . ']st'                  # Pkg mode
jls send . interrupt              # Ctrl+C to stop running code
```

#### `attach`

Attach to a session's live tmux terminal for interactive REPL use. Detach with `Ctrl+b d` — the session keeps running in the background.

```bash
jls attach .                      # attach to current project session
jls attach @dev                   # attach to @dev session
jls attach analysis               # attach to named session
```

This is useful when you need to interact with the REPL directly — explore data, use the package manager, or debug interactively — then detach and go back to running scripts headlessly.

#### `wait`

Block until the last `eval`, `run` or `send` finishes. Useful for scripting.

```bash
jls wait .                        # wait indefinitely
jls wait . --timeout 30           # wait up to 30s (exit 1 on timeout)
jls run . script.jl && jls wait . && jls print .
```

#### Exit codes

`eval`, `run -o`/`--await` and `wait` exit with:

| Code | Meaning |
|------|---------|
| 0 | The code finished without throwing |
| 1 | Timeout (the code keeps running in the session), or a usage error |
| 2 | The code threw an error or was interrupted |
| 3 | Julia is not running in the session (it crashed or exited) |

Several callers (terminals, scripts, coding agents) can use one session at once. Their requests queue in the REPL, and each gets only its own output.

### Session Management

| Command | Description |
|---------|-------------|
| `jls list` | List all running sessions |
| `jls info` | Show details (project, uptime, memory, PIDs) |
| `jls kill .` | Kill a session |
| `jls killall` | Kill all Julia sessions |

## Coding agents

`skills/juliaserver/SKILL.md` tells coding agents (Claude Code and Codex) to run Julia through `jls`, and how to read its exit codes. Install it for both with:

```bash
make install-skill                # copies it to ~/.claude/skills and ~/.codex/skills
```

## Tips

### Quick Debugging Loop

```bash
jls run . script.jl -o            # run and see output
# edit...
jls run . script.jl -o            # run again, Revise reloads changes
```

### Interrupt a Frozen GUI

```bash
jls run . plot_script.jl          # e.g. opens GUI, blocks REPL
jls send . interrupt              # Ctrl+C to unblock
```

## How It Works

### Session Naming

| Input | Session Name |
|-------|-------------|
| (none) | `julia_global` |
| `@dev` | `julia_dev` |
| `.` or path | `julia_<basename>_<hash>` |
| `--name foo` | `julia_foo` |

Named sessions (`--name`) replace the deterministic name entirely — the project is passed to Julia via `--project`, not encoded in the session name.

### Environment

Julia in a new session gets the `PATH` and `JULIA*` variables of the `jls launch` caller, not those of whoever started the tmux server. A variable that only your shell startup files set is kept. `julia` is found on `PATH`, so a shell alias or function named `julia` is not used.

### Interrupts on macOS

When the machine is busy, Julia can start in a state where Ctrl+C (`jls send interrupt`) does nothing. `jls launch` detects this and repairs the running Julia. If it warns that Julia ignores interrupts, run `jls kill` for that session and launch it again.

### Architecture

1. **`launch`** creates a tmux session and starts Julia with `--project` and a small wrapper module (`JLSServer`, preloaded with `julia -L`) that loads Revise.jl. It returns once the REPL is ready.
2. **`eval`**, **`run`** and **`send`** write the request to files in a per-session state directory (under `$TMPDIR`, or `$JLS_STATE_DIR`), then type one short line, `JLSServer.run("r12")`, into the REPL. A per-session lock keeps two callers from typing at once.
3. The wrapper runs the request and copies its stdout and stderr to a file and to the terminal. It writes a status file (`ok`, `error` or `interrupted`) last; that file is the end marker.
4. **`wait`** waits for the status file, and **`print`** prints the output file, so output is complete and exact however long it is.
5. You can still `attach` to the same REPL, and `send interrupt` still sends Ctrl+C. A session started by an older version gets the wrapper on first use.

## Troubleshooting

**"julia: command not found"** — Add Julia to your PATH: `export PATH="/path/to/julia/bin:$PATH"`

**Revise not loading** — Install in your global environment: `julia -e 'using Pkg; Pkg.add("Revise")'`

**tmux not found** — `brew install tmux` (macOS) or `sudo apt install tmux` (Ubuntu/Debian)

## Uninstall

```bash
jls killall
rm ~/.local/bin/juliaserver
```
