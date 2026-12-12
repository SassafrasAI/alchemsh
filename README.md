# alchemsh

An interactive Unix shell powered by Elixir and OTP.

Write Unix commands, pipelines, and redirects when you want a shell. Write Elixir expressions, pattern matching, lazy streams, concurrent fan-out, and OTP supervisors when you want a programming language. Both share one session: working directory, environment (`$PATH` as a list), variable bindings, aliases, history, and job control.

`alchemsh` brings the hybrid shell model popularized by [xonsh](https://xon.sh) to the BEAM, with zero Hex dependencies in core and a tiny self-contained C helper (`c_src/alchemsh_exec.c`) for terminal ownership, native multi-stage pipelines, and full POSIX job control.

---

## Highlights

- **Hybrid Elixir + Unix Shell:** Seamless dispatch between Unix commands and full Elixir evaluation in one session.
- **Zero Core Dependencies:** Pure Elixir 1.18+ stdlib + one C helper file. No Hex dependency tree to break on upgrades.
- **Native Pipelines & Job Control:** Direct `execve` for simple commands and native `pipe()`/`dup2()` multi-stage pipelines with `pipefail`, `Ctrl-Z`, `jobs`, `fg`, `bg`, `disown`, and `Ctrl-C` interrupting both external processes and runaway Elixir code.
- **Modern Interactive Editor:** Live ANSI syntax highlighting, Starship prompt auto-integration, fish-style history autosuggestions, multi-line editing, bracketed paste, live `SIGWINCH` resize redraw, interactive Tab completion menu, `Ctrl-R` fuzzy history picker, `Alt-C` fuzzy directory jumper, and optional Vi editing mode.
- **BEAM & OTP Superpowers:** Lazy `Stream` subprocess pipes, OTP-supervised background services (`supervise`/`logs`/`services`) and file watchers (`on_change`), live distributed BEAM node attachment (`attach`/`rpc`/`multicall`/`node_info`), `pmap`/`retry`, ETS-backed `memo`/`stash`, hot-reloadable personal modules (`reload`), and binary/structured parsers (`hexdump`, `jsonl`, `csv`, `kv`, `regex_table`, `table`).
- **Runtime Hex & Local Path Packages:** Load Hex or local Mix libraries dynamically into scripts, aliases, or interactive sessions via `Alchemsh.deps/2` or `Mix.install/2` with fast on-disk `.beam` caching.
- **Portable SSH & Multi-Host Automation:** Carry `alchemsh` plus your `init.exs` and plugins to remote servers with `alchemsh ssh <host>`, or run parallel ControlMaster commands with `ssh_run`/`ssh_stream`/`ssh_map`.
- **Trusted Project Auto-Env:** Built-in `direnv`-style `.env` and `.alchemsh.exs` loader gated by SHA-256 content hashes (`trust`/`untrust`), automatically restoring prior environment variables when you leave a directory.

---

## Requirements

- Elixir 1.18 or newer (uses stdlib `JSON`)
- Erlang/OTP 27 or newer
- Unix (Linux or macOS)
- `gcc` (or `cc`) for building the terminal/job-control helper `priv/alchemsh_exec`
- Optional: `starship` (auto-detected for prompt rendering)

---

## Build and Install

```sh
git clone https://github.com/SassafrasAI/alchemsh.git
cd alchemsh
make build
./alchemsh
```

To install into `~/.local/bin/alchemsh` (override with `PREFIX=/usr/local`):

```sh
make install
alchemsh
```

Note on login shells: keep `/bin/bash` (or `/bin/sh`) as your system POSIX login shell so desktop/session scripts remain unaffected, and launch `alchemsh` interactively or configure your terminal emulator (`foot`, `ghostty`, `kitty`, `alacritty`, etc.) to run `~/.local/bin/alchemsh`.

### CLI Options

```sh
alchemsh [options] [script.exs]
alchemsh ssh [ssh-options] [--no-config] [--bundle out.tar.gz] <host>
```

| Flag | Purpose |
| --- | --- |
| `-c command` | Evaluate a single command or Elixir expression and exit |
| `-i` | Force interactive REPL even if stdin is not a TTY |
| `-l`, `--login` | Accept POSIX login-shell invocation |
| `--no-rc` | Skip loading `~/.config/alchemsh/{lib,init.exs,plugins}` |
| `-v`, `--version` | Print version and exit |
| `-h`, `--help` | Show usage help and exit |

---

## Language and Dispatch

Every line is classified before execution using parsed AST structure, active Elixir bindings/imports, aliases, builtins, and cached `$PATH` lookups:

```elixir
# Valid Elixir stays Elixir
x = 40 + 2
import Enum, only: [map: 2]
map([1, 2, 3], &(&1 * 2))
v()                           # last evaluated Elixir value

# Programs, flags, paths, pipes, and redirects run as shell
ls --all
git commit -m "at the end"
cat /etc/os-release
echo a; echo b
echo hello | tr a-z A-Z
false || echo recovered
echo hi > out.txt
```

Key dispatch rules:
- Bound Elixir variables keep Elixir semantics (`x = 1`, then `x` evaluates to `1`).
- Explicit calls with parentheses stay Elixir (`length([1, 2])`, `exit(:normal)`).
- Force a Unix program explicitly with `$[cmd]` or `~x(cmd)`.
- Bare `true` and `false` are Elixir atoms; `false && echo hi` runs as shell.
- Bare directory paths (`..`, `lib/alchemsh`, `~/projects`) change directory automatically when `auto_cd` is enabled (disable with `set auto_cd off`).

---

## Shell Features

### Pipelines, Redirects, and Heredocs
Simple commands use direct `execve`; pure external multi-stage pipelines and fd redirects run natively inside `alchemsh_exec` with `pipefail` semantics and a single process group for job control:

```sh
# Native multi-stage pipeline and fd redirects
ps aux | grep beam | wc -l
cmd > out.txt 2> err.txt
cmd &> combined.log
cmd 2>&1 | grep error

# Here-strings
tr a-z A-Z <<< "hello world"

# Here-documents (unquoted expands $VAR/$(cmd), quoted is literal, <<- strips tabs)
cat <<EOF
host: $(hostname)
home: $HOME
EOF

cat <<'EOF'
literal $HOME
EOF
```

### Expansions
- **Quoting:** Single quotes are literal; double quotes expand variables and substitutions without word splitting or globbing.
- **Brace expansion:** `echo {a,b,c}.ex`, `echo {1..5}`, `echo {01..05}`, `echo {a..e}`.
- **Globs:** `*`, `?`, `[]`, and recursive globstar `**/*.ex` (unmatched globs stay literal).
- **Parameter expansion:** `$VAR`, `${VAR}`, `$?`, `${VAR:-default}`, `${VAR-default}`, `${VAR:+alt}`, `${VAR+alt}`, `${#VAR}`.
- **Tilde:** `~` and `~/...` expand from `$HOME`.
- **Assignments:** `FOO="hello world"` updates the session environment; `FOO=bar cmd` sets `FOO` only for `cmd`.

### Job Control, Directory Navigation, Abbreviations, and History
- **Job control:** Trailing `&` backgrounds a command/pipeline; `Ctrl-Z` stops foreground jobs; manage with `jobs`, `fg [%n]`, `bg [%n]`, `disown [%n]`.
- **Directory stack & frecency:** `cd`, `cd -`, `pushd`, `popd`, `dirs`, and `z <query>` (jumps to your most frecent matching directory from history).
- **Abbreviations:** `abbr gs git status` expands inline on Space/Enter so history records the full command (`unabbr gs` removes it).
- **Structured JSONL history (`~/.alchemsh_history.jsonl`):** Records timestamp, `cwd`, command, exit status, and duration.
  - `history --cwd` (current directory only), `history --failed` (non-zero exits), `history <substring>`.
  - History designators: `!!`, `!n`, `!-n`, `!$` (last arg), `!*` (all args), `^old^new` (quick substitution).

---

## Elixir and Shell Interop

### Pulling Shell Output into Elixir

| Syntax | Behavior |
| --- | --- |
| `$(cmd)` / `` `cmd` `` / `~o(cmd)` | Capture stdout (strips trailing newlines; raises `Alchemsh.Error` on non-zero status unless `raise_on_error: false`) |
| `$[cmd]` / `~x(cmd)` | Run in foreground and return `nil` |
| `~p(cmd)` / `Alchemsh.run/1` | Return `%Alchemsh.Result{status, out, argv, streamed}` |
| `cmd \|> Elixir.fn()` | Capture stdout and pipe into Elixir |
| `cmd \| lines` | Split stdout into a list of lines |
| `cmd \| input` | Pass raw stdout binary |
| `cmd \| stream \|> ...` | Lazy line-by-line `Stream` backed by an isolated Erlang port |

Examples:

```elixir
# File stats over shell output
ls | lines |> Enum.map(fn f -> s = File.stat!(f); %{name: f, type: s.type, size: s.size} end) |> table() |> IO.puts()

# Lazy streaming over infinite or huge output (closes pipe immediately on take)
yes y | stream |> Enum.take(5)
find . -type f | stream |> Stream.filter(&String.ends_with?(&1, ".ex")) |> Enum.take(10)

# Pipe directly into captures or expressions
echo hello | String.upcase(input)
echo hello | &String.trim/1 | &String.upcase/1
```

### Pushing Elixir Values into Shell Commands

```elixir
# #{expr} interpolates a single value; @{expr} splats a list into separate args
tag = "v0.2.0"
echo "release #{tag}"

files = ["mix.exs", "README.md"]
wc -l @{files}
```

### Environment as Elixir Data
`$PATH` (and any `*PATH` variable) is exposed as an Elixir list:

```elixir
Enum.take($PATH, 5)
$PATH = ["/opt/mybin" | $PATH]
$APP_ENV = "dev"
echo $APP_ENV
```

### Function Aliases

```elixir
Alchemsh.alias("shout", fn %{args: args, stdin: _stdin} ->
  args |> Enum.join(" ") |> String.upcase() |> Kernel.<>("\n")
end)
```

---

## Interactive Editor, Prompt, and Completion

### Starship Prompt Support
When `starship` is on `PATH` and stdout is a TTY, `alchemsh` automatically renders your `~/.config/starship.toml` prompt (passing `--status`, `--cmd-duration`, `--jobs`, `--terminal-width`, `--path`, `--logical-path`, `--keymap`, and `--continuation`).

Control it with:
- `set starship on|off|auto`
- `Alchemsh.config(starship: false)`
- `ALCHEMSH_STARSHIP=0`

When Starship is disabled or unavailable, `alchemsh` renders its built-in prompt showing `user@host`, path, async git branch/dirty indicator, active job count, command duration (>= 1s), and non-zero exit code.

### Keybindings

| Key | Action |
| --- | --- |
| `Ctrl-A` / `Home`, `Ctrl-E` / `End` | Start / end of line (accepts autosuggestion at end of line) |
| `Ctrl-Left` / `Alt-B`, `Ctrl-Right` / `Alt-F` | Move backward / forward by word (`Ctrl-Right` accepts one suggestion word) |
| `Ctrl-W` / `Alt-Backspace`, `Alt-D` | Kill previous / next word |
| `Ctrl-U`, `Ctrl-K`, `Ctrl-T` | Kill to start / kill to end / transpose characters |
| `Ctrl-L` | Clear screen and redraw prompt |
| `Ctrl-C` | Interrupt running command, infinite Elixir eval, or multi-line input |
| `Ctrl-D` | Delete char or exit on empty line |
| `Ctrl-R` | Open multi-line fuzzy history picker (`Ctrl-O` toggles current-directory filter, `Tab`/`Right` edits, `Enter` runs) |
| `Alt-C` | Open fuzzy directory picker over frecent + local subdirectories |
| `Tab` / `Shift-Tab` | Context-aware completion & interactive highlighted selection menu |
| `Alt-Enter` / `Shift-Enter` | Insert literal newline for multi-line editing |
| `Esc` | Cancel search/menu, or enter Vi normal mode when `vi_mode: true` |

Supports standard control bytes, Kitty CSI-u, xterm `modifyOtherKeys`, and bracketed paste.

### Context-Aware Tab Completion
- Cached `$PATH` commands, builtins, aliases, and abbreviations (including after `|`, `&&`, `||`, `;`, `$(`, `sudo`, `command`)
- `git` subcommands, local/remote branches, and tags
- `mix` standard and local tasks
- `ssh` / `scp` hosts parsed from `~/.ssh/config`
- `cd` / `pushd` directories only; `z` frecent directories
- `fg` / `bg` / `disown` job specs; `kill` PIDs from `/proc` and active jobs
- `$VAR` / `${VAR}` environment variables
- Automatic `--help` flag completion (cached per binary)
- Elixir modules, module functions (`String.up<Tab>`), local variables, and bound map/struct keys (`ctx.<Tab>`)

---

## BEAM and OTP Superpowers

All helpers below are auto-imported into interactive sessions and scripts (in addition to `IEx.Helpers.h/1` and `IEx.Helpers.i/1`):

### 1. OTP-Supervised Services and File Watchers
Run long-lived dev servers, tunnels, or daemons under a lazy OTP `DynamicSupervisor` with automatic restarts and ring-buffered logs:

```elixir
supervise(:web, "mix phx.server", restart: :on_failure, backoff_ms: 500)
services() |> table() |> IO.puts()
logs(:web, tail: 50) |> IO.puts()
restart_service(:web)
stop_service(:web)

# Lightweight file watcher
on_change(:tests, "lib/**/*.ex", "mix test")
on_change(:lint, "lib/**/*.ex", fn files -> IO.inspect(files) end, interval_ms: 300)
watchers() |> table() |> IO.puts()
stop_watcher(:tests)
```

### 2. Live Distributed BEAM Attachment and RPC
Join a distributed Erlang cluster directly from your shell to inspect or query running Elixir nodes:

```elixir
attach(:"aeon@127.0.0.1", cookie: :secret)
nodes() |> pmap(&node_info/1) |> table() |> IO.puts()
rpc(:"aeon@127.0.0.1", :erlang, :memory, [])
multicall(:erlang, :system_info, [:process_count]) |> table() |> IO.puts()
remote_eval(:"aeon@127.0.0.1", "length(Process.list())")
detach(:"aeon@127.0.0.1")
```

### 3. Concurrency, Retries, ETS Memo/Stash, and Hot-Reload
```elixir
# Parallel map across repos, files, or tasks
glob("/var/tank/projects/sassafras/*")
|> pmap(&%{repo: Path.basename(&1), branch: ~o(git -C #{&1} branch --show-current)})
|> table()
|> IO.puts()

# Exponential-backoff retries for flaky network/CLI commands
retry(3, backoff: 500, fn -> ~p(curl -sf https://example.com) end)

# In-memory ETS TTL caching and structured term stashing
memo(:repos, ttl: 300_000, fn -> ~o(gh repo list --json name,visibility) |> from_json() end)
stash(:latest, v())
fetch(:latest)
stashed() |> table() |> IO.puts()

# Hot-reload personal Elixir modules in ~/.config/alchemsh/lib/**/*.ex without restarting
reload()
```

### 4. Binary and Structured Pipeline Parsers
All parsers accept either a binary string or `%Alchemsh.Result{}`:

```elixir
File.read!("priv/alchemsh_exec") |> hexdump(limit: 128) |> IO.puts()
cat /etc/os-release |> kv()
cat data.csv |> csv() |> table() |> IO.puts()
cat events.jsonl |> jsonl()
ps aux |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\S+)/) |> Enum.take(5) |> table() |> IO.puts()
gh repo list --limit 5 --json name,visibility |> from_json() |> table() |> IO.puts()
```

---

## Hex and Local Path Packages

Load Hex packages or local Mix projects into your shell, aliases, or scripts with `Alchemsh.deps/2` (cached in `~/.cache/alchemsh/deps/` so subsequent shell startups load precompiled `.beam` paths directly without booting Mix):

```elixir
# In ~/.config/alchemsh/init.exs or a standalone script
Alchemsh.deps([
  {:req, "~> 0.5"},
  {:my_local_lib, path: "/path/to/my_local_lib"}
])

Alchemsh.loaded_deps()
```

Standard `Mix.install/2` also works directly in scripts and interactive sessions.

---

## Portable SSH and Multi-Host Automation

### Carry alchemsh to Remote Hosts
```sh
# Uploads alchemsh + your init.exs/plugins to ~/.cache/alchemsh/<tag>/ on the remote host
alchemsh ssh user@host
alchemsh ssh -p 2222 --no-config user@host

# Build a portable tar.gz bundle for offline hosts
alchemsh ssh --bundle /tmp/alchemsh-bundle.tar.gz
```

### Multi-Host Elixir Helpers (ControlMaster Multiplexed)
```elixir
ssh_run("prod", "uptime")
ssh_stream("prod", "journalctl -n 50") |> Enum.take(10)
ssh_map(["web1", "web2", "db1"], "uname -r") |> table() |> IO.puts()
```

---

## Trusted Project Auto-Env

When you start `alchemsh` or `cd` into a directory containing `.env` or `.alchemsh.exs`, `alchemsh` never executes untrusted files automatically. Instead it prints a one-line notice:

```sh
trust           # approve current directory (records SHA-256 of .env / .alchemsh.exs)
trust --list    # list trusted directories
untrust         # revoke trust and restore prior environment
```

(`allow` and `deny` are aliases for `trust` and `untrust`.) When you `cd` out of a trusted project, all environment variables and aliases introduced by that project are automatically restored or unset. If a trusted `.env` or `.alchemsh.exs` file is modified, its SHA-256 check invalidates until you run `trust` again.

---

## Configuration and Plugins

Startup files (honoring `$XDG_CONFIG_HOME`, skipped with `--no-rc`):

1. `~/.config/alchemsh/lib/**/*.ex` - personal Elixir modules compiled on startup and hot-reloadable via `reload()`
2. `~/.config/alchemsh/init.exs` (falling back to `~/.alchemsh.exs`)
3. `~/.config/alchemsh/plugins/*.exs` (loaded in sorted order)

Example `~/.config/alchemsh/init.exs`:

```elixir
Alchemsh.config(
  auto_cd: true,
  starship: :auto,
  highlight: true,
  autosuggest: true,
  git_dirty: true,
  vi_mode: false
)

Alchemsh.abbr("gs", "git status")
Alchemsh.abbr("gd", "git diff")
Alchemsh.alias("ll", "ls -la")

Alchemsh.on_chdir(fn ctx, _old -> ctx end)
```

---

## Builtins Reference

| Builtin | Description |
| --- | --- |
| `cd`, `pwd`, `pushd`, `popd`, `dirs`, `z` | Directory navigation, stack, and frecency jump |
| `export`, `unset` | Manage session and OS environment variables |
| `alias`, `unalias`, `abbr`, `unabbr` | Command/function aliases and inline abbreviations |
| `trust` (`allow`), `untrust` (`deny`) | Approve or revoke project-local `.env` / `.alchemsh.exs` |
| `jobs`, `fg`, `bg`, `disown` | Terminal job control |
| `history` | View/filter structured history (`--cwd`, `--failed`, `<query>`) |
| `set` | Toggle `auto_cd`, `starship`, `vi_mode`, `highlight`, `autosuggest` |
| `which`, `type`, `command`, `source` | Command lookup, alias bypass, and script sourcing |
| `help`, `exit`, `quit`, `true`, `false` | Shell help, exit, and boolean builtins |

---

## Architecture

```
./alchemsh -> bin/alchemsh
                 |
                 v
        priv/alchemsh_exec (--shell, owns /dev/tty & child pgrps)
                 |   Unix domain socket (opcodes 1..14)
                 v
        priv/alchemsh.escript (BEAM VM)
          |-- Reader / Keys / Editor / Highlight / Complete / Prompt
          |-- Classifier -> Evaluator (interruptible worker)
          |-- Parser / Text / Expand -> Executor (direct execve, native C pipelines, Stream ports)
          |-- Services (DynamicSupervisor) / Cluster / Store (ETS) / Deps / SSH / AutoEnv / Parsers
```

Erlang ports call `setsid()` and cannot own `/dev/tty`. Running `priv/alchemsh_exec` as the parent session process solves this cleanly: it stays in the terminal's foreground process group, handles termios/`SIGWINCH`/chunked raw reads/SIGINT watching without forking, launches commands and native multi-stage pipelines as direct children in their own process groups, and hands the terminal back cleanly on exit or `Ctrl-Z`.

---

## Testing and Contributing

See [AGENTS.md](AGENTS.md) for engineering invariants and module layout.

```sh
make build      # compile priv/alchemsh_exec + prod escript (0 warnings)
make test       # mix test --warnings-as-errors
make pty-test   # live PTY end-to-end suite (raw keys, CSI-u, paste, SIGWINCH, Ctrl-C/Z, Starship)
```

---

## License

BSD-3-Clause. See [LICENSE](LICENSE).
