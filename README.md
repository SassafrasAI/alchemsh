# alchemsh

**An interactive Unix shell powered by Elixir and OTP.**

`alchemsh` is a daily-driver Unix shell where normal shell commands and the full Elixir programming language share a single session: one working directory, one environment (`$PATH` as a real list), one set of bindings, one history, and full POSIX job control.

- **Never heard of Elixir?** Think of `alchemsh` as a Unix shell where command output does not have to stay trapped as flat, whitespace-fragile text. Instead of wrestling with `awk`, `sed`, `cut`, `xargs -P`, `jq`, and Bash quoting edge cases, you pipe command output straight into real lists, maps, tables, and parallel tasks -- while still running `ls`, `git`, `grep`, `ssh`, and Starship exactly as you expect. See [Elixir for Shell Users](docs/elixir-for-shell-users.md).
- **Already an Elixir / BEAM developer?** You get real OTP inside your shell: a `DynamicSupervisor` managing background dev services and log ring buffers (`supervise`/`logs`/`services`), lazy `Stream.resource` subprocess pipes with `SIGPIPE` backpressure (`stream`), parallel `Task.async_stream` fan-out (`pmap`), ETS-backed TTL caching and term stashing (`memo`/`stash`), distributed `Node.connect` and `:rpc.multicall` into live production or Nerves nodes (`attach`/`rpc`/`node_info`), binary bitstring pattern matching (`<<...>>` + `hexdump`), hot-reloadable personal modules (`reload`), and cached `Mix.install` / Hex deps (`Alchemsh.deps`).

Core `alchemsh` has **zero Hex dependencies** (pure Elixir 1.18+ stdlib + one self-contained C helper `c_src/alchemsh_exec.c`) and is licensed under **BSD-3-Clause**.

---

## Documentation Map

| Guide | Who it is for |
| --- | --- |
| [README.md](README.md) (this file) | Overview, quick start, worked tours, and links |
| [docs/elixir-for-shell-users.md](docs/elixir-for-shell-users.md) | Bash/Zsh/Fish/Python users who have never used Elixir |
| [docs/recipes.md](docs/recipes.md) | Deep real-world cookbook: disk triage, JSON/CSV/KV/logs, multi-repo git, fleet SSH, OTP services, live BEAM debugging, binary forensics |
| [docs/reference.md](docs/reference.md) | Complete reference: CLI flags, classifier rules, grammar, every builtin, every helper signature, Emacs/Vi keybindings, config, and C helper protocol |
| [AGENTS.md](AGENTS.md) | Contributor & coding-agent architecture invariants and module map |
| [skills/alchemsh/SKILL.md](skills/alchemsh/SKILL.md) | Claude Code skill that teaches AI agents how to use alchemsh (`make install-skill`) |

---

## Why Put Elixir Inside a Unix Shell?

Traditional shells treat everything as byte streams. That is great for `cat a | grep b`, and painful the moment you want to:
- Parse key-value files, JSON, CSV, or logs without chaining five regexes
- Filter, group, sort, or join structured records
- Run a command across 20 repositories or 10 servers in parallel
- Keep a dev server running with automatic restart and inspectable logs
- Stop a runaway script with `Ctrl-C` without losing your shell variables
- Load a real HTTP client or HTML parser without fighting Python virtualenvs

### Side-by-Side Taste

| Task | Traditional Shell | alchemsh |
| --- | --- | --- |
| Top 5 largest files | `find . -type f -printf '%s %p\n' \| sort -nr \| head -5` (GNU-only flags, breaks on newlines) | `stat("**/*") \|> where(:type, :regular) \|> top(5, :size) \|> show()` |
| Top 5 memory-hungry processes | `ps aux --sort=-%mem \| head -6` (GNU-only, raw text) | `ps aux \|> cols() \|> top(5, "%MEM") \|> pick(["USER", "PID", "%MEM", "COMMAND"]) \|> show()` |
| Count processes per user | `ps aux \| awk 'NR>1 {c[$1]++} END {for (u in c) print c[u], u}' \| sort -nr` | `ps aux \|> cols() \|> tally("USER") \|> show()` |
| Read `/etc/os-release` safely | `. /etc/os-release && echo "$ID $PRETTY_NAME"` (executes arbitrary shell code!) | `os = cat /etc/os-release \|> kv(); echo "#{os["ID"]} #{os["PRETTY_NAME"]}"` |
| Stop after 5 matches from an infinite stream | Buffer traps or `SIGPIPE` surprises | `yes y \| stream \|> Enum.take(5)` |
| Run a dev server with crash restarts + logs | `my_server > /tmp/log 2>&1 &` (dies silently, leaks PID) | `supervise(:api, "mix phx.server")` then `logs(:api, tail: 40) \|> show()` |
| Query a live Elixir/Phoenix node | Open a separate `iex --remsh`, copy-paste output | `attach(:"aeon@127.0.0.1", cookie: :secret)` then `nodes() \|> pmap(&node_info/1) \|> show()` |

---

## Quick Start

### Requirements
- Elixir 1.18+ (for stdlib `JSON`) and Erlang/OTP 27+
- Unix (Linux or macOS)
- `gcc` (or `cc`) to compile `priv/alchemsh_exec`
- Optional: `starship` (automatically detected for prompt rendering)

### Build and Run

```sh
git clone https://github.com/SassafrasAI/alchemsh.git
cd alchemsh
make build
./alchemsh
```

Install onto your `PATH` (defaults to `~/.local/bin/alchemsh`; override with `PREFIX=/usr/local`):

```sh
make install
alchemsh
```

Teach Claude Code (or any agent that reads `SKILL.md` skills) how to use alchemsh:

```sh
make install-skill   # copies skills/alchemsh to ~/.claude/skills/alchemsh (SKILLDIR=... to override)
```

> Daily-driver tip: keep `/bin/bash` (or `/bin/sh`) as your OS login shell so desktop/system startup scripts stay standard, and configure your terminal emulator (`foot`, `ghostty`, `kitty`, `alacritty`, `wezterm`) to launch `~/.local/bin/alchemsh`.

### CLI Modes

```sh
alchemsh                                 # interactive REPL (or stdin script if not a TTY)
alchemsh -c 'cat /etc/os-release |> kv()' # run one expression/command
alchemsh script.exs                      # execute a script file
alchemsh -l                              # accept POSIX login-shell flag
alchemsh --no-rc                         # skip ~/.config/alchemsh/{lib,init.exs,plugins}
alchemsh ssh user@host                   # bootstrap and run alchemsh on a remote host
alchemsh --version
```

---

## Elixir in 60 Seconds (If You Have Never Used Elixir)

You only need five small ideas to become dangerously productive in `alchemsh`:

1. **`|` vs `|>` (the two pipes):**
   - `|` bridges **Unix -> Elixir**. It feeds stdout into the Elixir stage as `lines` (a list of strings), `input` (the raw string), or `stream` (a lazy line-by-line stream).
   - `|>` chains **Elixir -> Elixir**. `a |> f(b)` simply means `f(a, b)` -- it passes the value on the left as the first argument to the function on the right.
2. **Real data structures:**
   - **Lists:** `["a", "b", "c"]` (what `lines`, `glob(...)`, and `$PATH` give you).
   - **Maps:** `%{"ID" => "omarchy", "NAME" => "Omarchy"}` or `%{host: "web1", ok: true}` (what `kv()`, `from_json()`, `csv()`, and `regex_table()` give you). Read string keys with `m["ID"]` and atom keys with `m.host`.
   - **Structs:** Typed maps like `%File.Stat{size: 4695, type: :regular}` or `%Alchemsh.Result{status: 0, out: "hi\n"}`.
3. **Inline anonymous functions (`fn` and `&`):**
   - `fn f -> File.stat!(f).size end` is a function taking `f`.
   - `&File.stat!(&1).size` is the exact same function using `&1` as shorthand for the first argument.
   - `&File.stat!/1` passes the existing 1-argument function `File.stat!` directly.
4. **Pattern matching (`=`):**
   - `=` does not just assign; it unpacks shapes: `%{"ID" => id, "PRETTY_NAME" => name} = os` extracts both fields at once, and `[first | rest] = ls -t | lines` grabs the newest file and the remaining list.
5. **Splicing Elixir back into Unix commands:**
   - `#{expr}` inserts one Elixir value into a shell argument: `echo "distro: #{os["ID"]}"`.
   - `@{expr}` splats an Elixir list into separate shell arguments: `wc -l @{files}`.

Want the full newcomer walkthrough with a Bash-to-alchemsh Rosetta Stone? Read [docs/elixir-for-shell-users.md](docs/elixir-for-shell-users.md).

---

## Worked Tour: What You Can Actually Do

Below are concrete, end-to-end examples showing not just how to call each helper, but **what data you get back and what you can do with it next**.

### 1. Everyday Data Pipelines Without `awk`/`jq`/`sed` (`cols`, `kv`, `from_json`, `csv`, `jsonl`)

`alchemsh` ships terse, composable data helpers (`cols`, `stat`, `where`, `pick`, `pluck`, `top`, `bottom`, `tally`, `show`) so daily shell tasks stay short -- while full Elixir (`Enum`, `Stream`, pattern matching, OTP) is always right underneath when you need custom logic.

`show()` prints a clean aligned table (truncating super-wide cells to 64 chars by default) **and** returns the original structured data unchanged, so `v()` and variable bindings still hold the real Elixir list or map with zero extra noise.

Start with `/etc/os-release` (or `git config -l`, HTTP headers, `systemctl show`):

```elixir
# Parse KEY=VALUE lines into a real Elixir map and display it cleanly
os = cat /etc/os-release |> kv() |> show()

# Extract fields directly or via pattern matching
os["ID"]
%{"ID" => id, "PRETTY_NAME" => pretty} = os

# Keep only a few keys or export to JSON / ETS stash
os |> pick(["ID", "NAME", "BUILD_ID"]) |> to_json() |> show()
stash(:os_info, os)

# Splice fields straight back into Unix commands
echo "Host #{$(hostname)} runs #{os["PRETTY_NAME"]} (#{os["ID"]})"

# Branch logic in scripts or ~/.config/alchemsh/init.exs
if os["ID"] == "omarchy", do: abbr("up", "yay -Syu")
```

The exact same 1-line flow works on `ps aux`, `df -h`, GitHub CLI JSON, CSVs, and JSONL logs:

```elixir
# Headered Unix tables (ps, df, docker, kubectl) -> ZERO regex
ps aux |> cols() |> top(5, "%MEM") |> pick(["USER", "PID", "%MEM", "COMMAND"]) |> show()
ps aux |> cols() |> tally("USER") |> show()
df -h |> cols() |> top(5, "Use%") |> show()

# GitHub CLI JSON -> filter -> pick -> display
repos = gh repo list --limit 50 --json name,visibility,isArchived |> from_json()
repos |> where("visibility", "PUBLIC") |> where("isArchived", false) |> show()

# RFC-4180 CSV -> count rows per status
cat report.csv |> csv() |> tally("status") |> show()

# JSONL event logs -> count errors by endpoint
cat events.jsonl |> jsonl() |> where("level", "error") |> tally("path") |> show()

# Auto-format open() / save() (JSON, JSONL, CSV, TSV, TOML, KV) + clipboard
cfg = open("Cargo.toml")
open("/etc/os-release") |> pick(["ID", "NAME"]) |> to_json() |> clip()
paste() |> from_json() |> show()

# Source POSIX/Bash scripts & activate Python .venv directly into your live session
source-sh ~/.cargo/env
source_sh(".venv/bin/activate")
set auto_venv on

# Process substitution <(cmd)
diff <(sort a.txt) <(sort b.txt)
```

### 2. Filesystem Pipelines, Lazy Streams, and Binary Inspection

```elixir
# Top 5 largest regular files in the current tree (no GNU find flags, no File.stat! boilerplate)
stat("**/*") |> where(:type, :regular) |> top(5, :size) |> pick([:name, :size]) |> show()

# Or pipe any Unix path generator straight into stat()
ls | lines |> stat() |> where(:size, &(&1 > 1000)) |> top(10, :size) |> show()

# Grab just the filenames from the last shown table via v() and splat into wc
files = v() |> pluck(:name)
wc -l @{files}

# Lazy streaming over huge or infinite producers:
# `stream` runs the command in an isolated pull-driven port owner and closes
# the OS pipe (SIGPIPE) the instant Enum.take/2 finishes -- O(1) memory.
yes y | stream |> Enum.take(5)
find /var/tank/projects -type f | stream |> Stream.filter(&String.ends_with?(&1, ".ex")) |> Enum.take(10)

# Canonical hex + ASCII dump AND native Elixir binary bitstring pattern matching
File.read!("priv/alchemsh_exec") |> hexdump(limit: 128) |> show()

# Check ELF magic header directly via bitstring matching
<<0x7F, "ELF", bits, endian, _::binary>> = File.read!("priv/alchemsh_exec")
%{arch_bits: if(bits == 2, do: 64, else: 32), endian: if(endian == 1, do: :little, else: :big)}
```

### 3. Parallel Fan-Out, Retries, ETS Caching, and Term Stashing

Because `alchemsh` runs on the BEAM, spawning dozens of concurrent workers is trivial and cheap:

```elixir
# Audit every git repo in a directory in parallel
glob("/var/tank/projects/sassafras/*")
|> where(&File.dir?(Path.join(&1, ".git")))
|> pmap(fn dir ->
  %{
    repo: Path.basename(dir),
    branch: ~o(git -C #{dir} branch --show-current),
    dirty: ~o(git -C #{dir} status --porcelain) |> lines() |> length()
  }
end, concurrency: 12)
|> show()

# Retry flaky network/API commands with exponential backoff (250ms, 500ms, 1000ms)
res = retry(3, [backoff: 250], fn -> ~p(curl -sf https://api.github.com/zen) end)

# Cache expensive CLI/API queries in ETS with a 5-minute TTL
repos = memo(:gh_repos, [ttl: 300_000], fn -> ~o(gh repo list --limit 100 --json name,url) |> from_json() end)

# Stash arbitrary Elixir terms (maps, structs, lists, binaries) across commands
stash(:audit, repos)
fetch(:audit) |> length()
stashed() |> show()
```

### 4. OTP-Supervised Services and File Watchers

Stop losing background dev servers behind fragile `&` PIDs. `alchemsh` embeds a lazy OTP `DynamicSupervisor` and `Registry` for long-lived shell processes:

```elixir
# Start supervised services with automatic crash restart and ring-buffered logs
supervise(:api, "mix phx.server", restart: :on_failure, backoff_ms: 500)
supervise(:tunnel, "ssh -N -L 5432:127.0.0.1:5432 prod", restart: :always, backoff_ms: 2_000)

# Inspect status, OS PID, and restart count as a table
services() |> show()

# Read captured stdout+stderr without leaving your shell
logs(:api, tail: 40) |> show()

# Restart or stop cleanly (tears down descendant OS processes cleanly)
restart_service(:api)
stop_service(:tunnel)

# Lightweight OTP file watchers (zero external tools required)
on_change(:tests, "lib/**/*.ex", "mix test")
on_change(:notify, "config/*.exs", fn changed -> IO.puts("Edited: #{Enum.join(changed, ", ")}") end)
watchers() |> show()
stop_watcher(:tests)
```

### 5. Live Distributed BEAM Attachment (For OTP & Elixir Systems)

Connect your shell directly to any running Phoenix, Elixir, or Nerves node as a real Erlang cluster peer:

```elixir
# Automatically starts local distribution (shortnames or longnames inferred from target)
attach(:"aeon@127.0.0.1", cookie: :my_cookie)

# Inspect memory, process count, schedulers, run queue, and uptime across all connected nodes
nodes() |> pmap(&node_info/1) |> show()

# Run RPCs or evaluate Elixir code remotely and pipe results into local tools
{:ok, mem} = rpc(:"aeon@127.0.0.1", :erlang, :memory, [])
{:ok, top} = remote_eval(:"aeon@127.0.0.1", """
  Process.list()
  |> Enum.map(fn p -> {p, Process.info(p, [:memory, :registered_name])} end)
  |> Enum.sort_by(fn {_, info} -> -(info[:memory] || 0) end)
  |> Enum.take(5)
""")
multicall(:erlang, :system_info, [:process_count]) |> show()
detach(:"aeon@127.0.0.1")
```

### 6. Runtime Hex Packages, Local Libraries, and Hot-Reloadable Toolkits

Load any Hex package or local Mix project into your interactive shell, aliases, `init.exs`, or scripts. Compiled `.beam` paths are cached in `~/.cache/alchemsh/deps/<sha256>/manifest.json` (auto-invalidated when local `path:` files change), so subsequent startups load in milliseconds without booting Mix:

```elixir
# Load Hex and/or local path libraries right into your live shell
Alchemsh.deps([
  {:req, "~> 0.5"},
  {:entityfingerprint, path: "/var/tank/projects/open_source/entityfingerprint"}
])

# Use them immediately or wrap them as shell command aliases
Alchemsh.alias("norm", fn %{args: args} ->
  args |> Enum.join(" ") |> EntityFingerprint.normalize() |> Kernel.<>("\n")
end)
```

Standard `Mix.install/2` also works directly inside scripts and interactive prompts.

For personal helper modules, drop `.ex` files into `~/.config/alchemsh/lib/` -- they compile automatically on shell startup and hot-swap live when you run `reload()` (keeping all bindings, stashes, history, and running services intact).

### 7. Portable SSH and Multi-Host Fleet Ops

Bring `alchemsh` -- along with your `init.exs` and `plugins/` -- to remote machines:

```sh
# Checks remote ~/.cache/alchemsh/<tag>/; uploads & compiles helper only if not cached
alchemsh ssh user@host
alchemsh ssh -p 2222 --no-config user@host

# Or create a standalone portable bundle for airgapped/offline hosts
alchemsh ssh --bundle /tmp/alchemsh-bundle.tar.gz
```

And run multiplexed (SSH ControlMaster) commands across fleets directly from Elixir:

```elixir
# Single host command or lazy remote log stream
ssh_run("prod", "uptime")
ssh_stream("prod", "journalctl -f -u myapp") |> Stream.filter(&String.contains?(&1, "ERROR")) |> Enum.take(5)

# Compare /etc/os-release across a fleet in parallel
ssh_map(["web1", "web2", "db1"], "cat /etc/os-release")
|> Enum.map(fn %{host: h, out: out} -> m = kv(out); %{host: h, distro: m["ID"], version: m["VERSION_ID"]} end)
|> show()
```

### 8. Trusted Project Auto-Env (`direnv` Built In)

`alchemsh` detects `.env` and `.alchemsh.exs` on startup and `cd`, **without ever executing untrusted files**:

```sh
cd /var/tank/projects/my_app
# stderr: alchemsh: untrusted env in /var/tank/projects/my_app (run 'trust' to allow)

trust            # records canonical path + SHA-256 hashes in ~/.config/alchemsh/trusted_dirs.json and loads immediately
trust --list     # list all trusted directories
untrust          # revoke trust and restore prior env/aliases
```

Leaving the directory automatically unsets/restores all env vars and aliases added by that project so credentials never leak across repositories. Modifying a trusted `.env` or `.alchemsh.exs` invalidates its SHA-256 hash until you explicitly re-run `trust`.

---

## Interactive Shell Polish

- **Terminal shell integration (`OSC 7`, `OSC 133`, `OSC 0`):** Reports working directory (`OSC 7`, so new splits/tabs in Ghostty, Kitty, WezTerm, and Foot inherit `cwd`), semantic prompt/command/exit markers (`OSC 133;A/B/C/D`), and dynamic window/tab titles (`OSC 0`). Toggle with `set shell_integration on|off`.
- **Starship, right prompt, and transient prompt:** Automatically integrates with `starship` on `PATH` (`STARSHIP_SHELL=ion`, accurate ANSI-stripped cursor math, full context flags), includes a built-in right prompt (`RPROMPT` showing non-zero exit + command duration, customizable via `Alchemsh.rprompt/1`), and optional `set transient_prompt on` to collapse submitted multiline prompts to `> `.
- **Live syntax highlighting and autosuggestions:** Valid shell commands (green), unknown commands (red), flags/splices (cyan), strings (yellow), pipes/redirects/Elixir keywords (magenta), Elixir modules (blue), faint inline history suffix (`Right`/`End` full, `Ctrl-Right`/`Alt-F` one word), and prefix history search on `Up`/`Down`.
- **Fuzzy pickers & live cross-terminal history:** `Ctrl-R` fuzzy history picker with Fish 4.0 `*` wildcard globbing (`git*HEAD`), `Ctrl-O` cwd filter, `Ctrl-S` ok-status filter, and incremental cross-terminal `history.jsonl` sync; `Ctrl-T` fuzzy file inserter; `Alt-C` fuzzy directory jumper.
- **Full line-editor staples & custom keybindings:** `Ctrl-X Ctrl-E` / `Alt-E` edit current buffer in `$EDITOR`, `Alt-.` insert/cycle last argument, `Ctrl-Y` kill-ring yank, `Ctrl-_` undo, optional Vi mode (`set vi_mode on`), and user keybindings via `bind` / `Alchemsh.bind/2`.
- **Interactive Tab completion + external completer bridge:** Built-in completers (`git`, `mix`, `ssh`, `cd`, `kill`, `$VAR`, `--help` flags, Elixir modules/functions, bound map keys) plus automatic `carapace` and `fish` external completer bridging (`set external_completer auto|carapace|fish|off`) for 600+ CLIs.
- **Typo suggestions & hooks:** Damerau-Levenshtein "did you mean" hints on unknown commands (`gti` -> `did you mean: git?`) plus `Alchemsh.on_not_found/1` hook.
- **Interruptible everything:** `Ctrl-C` kills foreground Unix pipelines via process groups AND kills runaway Elixir expressions (`Stream.cycle([1]) |> Enum.count()`) via an isolated worker + `SIGINT` watch while preserving your prior session state.
- **Full shell staples:** Native C multi-stage `pipe()`/`dup2()` pipelines + fd redirects (`<`, `>`, `>>`, `2>`, `2>>`, `&>`, `&>>`, `2>&1`, `>&2`), process substitution `<(cmd)`, heredocs (`<<EOF`, `<<'EOF'`, `<<-EOF`), here-strings (`<<<`), brace expansion (`{a,b}`, `{01..05}`), globstar (`**`), `${VAR:-default}`/`${#VAR}`, `pushd`/`popd`/`dirs`/`z`, `source-sh`, inline `abbr`/`unabbr`, and `!!`/`!$`/`!*`/`^old^new` history designators.

---

## Configuration and Startup

Startup order (honoring `$XDG_CONFIG_HOME`, skipped with `--no-rc`):

1. `~/.config/alchemsh/lib/**/*.ex` -- personal Elixir modules compiled on startup and hot-reloadable via `reload()`
2. `~/.config/alchemsh/init.exs` (falling back to `~/.alchemsh.exs`)
3. `~/.config/alchemsh/plugins/*.exs` (loaded in sorted order)
4. Trusted project `.env` / `.alchemsh.exs` in the initial directory (if previously approved via `trust`)

Example `~/.config/alchemsh/init.exs`:

```elixir
Alchemsh.config(
  auto_cd: true,
  starship: :auto,
  shell_integration: true,
  transient_prompt: false,
  rprompt: true,
  external_completer: :auto,
  auto_venv: false,
  highlight: true,
  autosuggest: true,
  git_dirty: true,
  vi_mode: false
)

Alchemsh.abbr("gs", "git status")
Alchemsh.abbr("gd", "git diff")
Alchemsh.alias("ll", "ls -la")
Alchemsh.bind("alt-g", "git status")

Alchemsh.on_chdir(fn ctx, _old -> ctx end)
```

---

## Architecture Overview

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

Because Erlang ports call `setsid()`, a port spawned by the BEAM cannot own `/dev/tty`. Launching `priv/alchemsh_exec` as the parent session process solves this cleanly: it retains foreground terminal ownership, handles termios/`SIGWINCH`/4KB chunked raw reads/`SIGINT` watching inline in its `poll()` loop with zero forks, launches commands and native multi-stage pipelines as direct children in their own process groups, and restores `/dev/tty` cleanly on exit or `Ctrl-Z`.

For the full C protocol specification, every builtin/helper signature, and all keybindings, see [docs/reference.md](docs/reference.md).

---

## Testing and Contributing

See [AGENTS.md](AGENTS.md) for engineering laws and module layout.

```sh
make build      # compile priv/alchemsh_exec + MIX_ENV=prod escript (0 warnings)
make test       # mix test --warnings-as-errors (164 ExUnit tests)
make pty-test   # live PTY end-to-end suite (raw keys, CSI-u, paste, SIGWINCH, Ctrl-C/Z, Starship)
```

---

## License

BSD-3-Clause. See [LICENSE](LICENSE).
