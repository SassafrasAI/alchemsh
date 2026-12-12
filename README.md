# alchemsh

`alchemsh` is an interactive Unix shell whose language is Elixir. A line that is Elixir runs as Elixir. A line that names a program, a builtin, or a pipeline runs that program. Both share a directory, environment, variable bindings, and structured history.

It applies the `xonsh` hybrid shell model to Elixir and the BEAM, with zero Hex dependencies.

## Build and Install

Requirements: Elixir 1.18+ (for stdlib `JSON`), Unix, `gcc`.

```sh
make build
bin/alchemsh
```

To install into `~/.local/bin/alchemsh`:

```sh
make install
```

Non-interactive and login-shell flags:

```sh
alchemsh -c 'echo hi'
alchemsh script.exs
alchemsh -l
alchemsh --no-rc
alchemsh --version
```

## Language and Interop

Elixir runs as Elixir when names are Elixir names:

```elixir
x = 40 + 2
import Enum, only: [map: 2]
map([1, 2], &(&1 * 2))
v()
```

Programs run like a standard shell (with direct `execve` for simple commands):

```sh
ls --all
git commit -m "at the end"
echo a; echo b
echo {a,b}.ex
echo {01..05}
echo ${FOO:-default}
echo ${#HOME}
tr a-z A-Z <<< "hello"
echo hello | tr a-z A-Z
echo hi > out.txt
```

### Elixir and Shell in One Line

- `$(cmd)` and `` `cmd` `` capture stdout and strip trailing newlines.
- `$[cmd]` runs in the foreground and returns `nil`.
- `#{expr}` interpolates an Elixir expression into a shell word; `@{expr}` splats a list into separate arguments.
- `echo hi |> String.trim() |> String.upcase()` captures `echo` and pipes into Elixir.
- `yes y | stream |> Enum.take(5)` streams lines lazily from a subprocess port and closes the pipe immediately when downstream halts.
- `echo hi | String.trim(input)` and `ls | lines |> Enum.take(5)` bind `input` and `lines`.
- Auto-imported helpers: `lines/1`, `from_json/1`, `to_json/1`, `table/1`, `glob/1`, `v/0`, `last_result/0`, plus sigils `~o(cmd)`, `~x(cmd)`, `~p(cmd)`.

## Interactive Editor and Completion

- **Starship prompt support**: auto-detects `starship` on `PATH` (passing exit status, duration, jobs, terminal width, path, and Vi keymap). Toggle with `set starship on|off|auto`, `Alchemsh.config(starship: false)`, or `ALCHEMSH_STARSHIP=0`.
- **Live syntax highlighting** with color-coded shell vs. Elixir prompt marker (`> `).
- **Fish-style autosuggestions** from history (`Right`/`End` accepts full suggestion, `Ctrl-Right`/`Alt-F` accepts one word).
- **Fuzzy history & directory pickers**: `Ctrl-R` opens a multi-line fuzzy history picker (`Ctrl-O` toggles current-directory filter, `Up`/`Down` selects, `Tab`/`Right` edits, `Enter` runs); `Alt-C` opens a fuzzy directory jumper over frecent + local directories.
- **Multi-line editing, bracketed paste & Vi mode** (`Alt-Enter`/`Shift-Enter` inserts a newline; `Up`/`Down` navigates lines before walking history; `Ctrl-C` cancels multi-line input and interrupts runaway Elixir evaluations; `Alchemsh.config(vi_mode: true)` enables Vi normal/insert mode).
- **Live `SIGWINCH` resize redraw** and full terminal job control (`Ctrl-Z`, `jobs`, `fg`, `bg`, `disown`), with native C multi-stage `pipe()`/`dup2()` pipelines and fd redirects.
- **Context-aware tab completion & interactive menu**: press `Tab` repeatedly (or arrows/`Shift-Tab`) to highlight and pick candidates across cached `$PATH` commands, `git` subcommands and branches/tags, `mix` tasks, `ssh` hosts, `cd` directories only, `kill` PIDs, `$VAR`/`${VAR}`, `--help` flags, Elixir modules/functions, and bound map/struct keys (`ctx.<Tab>`).

## Builtins and History

Builtins: `cd`, `pwd`, `pushd`, `popd`, `dirs`, `z`, `export`, `unset`, `alias`, `unalias`, `abbr`, `unabbr`, `history`, `jobs`, `fg`, `bg`, `disown`, `exit`, `quit`, `which`, `type`, `source`, `help`, `set`, `command`, `true`, `false`.

- **Abbreviations**: `abbr gs git status` expands inline on Space/Enter so history records the full command.
- **Structured JSONL history** (`~/.alchemsh_history.jsonl`): tracks timestamp, `cwd`, command, exit status, and duration.
  - `history --cwd` filters to the current directory.
  - `history --failed` filters to non-zero exits.
  - `z <query>` jumps to your most frecent matching directory.
  - History designators: `!!`, `!n`, `!-n`, `!$`, `!*`, `^old^new`.

## Configuration and Plugins

Startup files (skipped with `--no-rc`):

1. `~/.config/alchemsh/init.exs` (or `$XDG_CONFIG_HOME/alchemsh/init.exs`, falling back to `~/.alchemsh.exs`)
2. Any `*.exs` files in `~/.config/alchemsh/plugins/` (loaded in sorted order)

Available configuration functions inside `init.exs` or plugins:

```elixir
Alchemsh.config(auto_cd: true, starship: :auto, highlight: true, autosuggest: true, git_dirty: true, vi_mode: false)
Alchemsh.abbr("gs", "git status")
Alchemsh.alias("ll", "ls -la")
Alchemsh.prompt(fn ctx -> "#{ctx.cwd} [#{ctx.last_status}]" end)
Alchemsh.on_chdir(fn ctx, _old -> ctx end)
```

## Hex Packages, Portable SSH, and Project Auto-Env

### Hex and Local Path Dependencies
Load Hex packages or local Mix projects into interactive sessions, aliases, `init.exs`, or scripts with automatic caching under `~/.cache/alchemsh/deps`:

```elixir
Alchemsh.deps([
  {:req, "~> 0.5"},
  {:entityfingerprint, path: "/var/tank/projects/open_source/entityfingerprint"}
])
```

`Mix.install/2` also works directly in scripts and interactive sessions.

### Portable SSH and Multi-Host Helpers
Bring `alchemsh` plus your `init.exs` and plugins to any remote host:

```sh
alchemsh ssh user@host
alchemsh ssh -p 2222 --no-config user@host
alchemsh ssh --bundle /tmp/alchemsh-bundle.tar.gz
```

From Elixir (with automatic SSH ControlMaster multiplexing):

```elixir
ssh_run("prod", "uptime")
ssh_stream("prod", "journalctl -n 50") |> Enum.take(10)
ssh_map(["web1", "web2"], "uname -r") |> table() |> IO.puts()
```

### Trusted Project Auto-Env (`direnv` built in)
When you `cd` into a directory containing `.env` or `.alchemsh.exs`, `alchemsh` notifies you without executing untrusted files. Run `trust` (or `allow`) to approve that directory's content SHA-256 hash; leaving the directory automatically restores prior env vars and aliases (`untrust` / `deny` revokes, `trust --list` shows trusted dirs).

## BEAM and OTP Superpowers

All of these helpers are auto-imported into your interactive prompt and scripts:

- **OTP-supervised services & file watchers:**
  ```elixir
  supervise(:web, "mix phx.server", restart: :on_failure)
  services() |> table() |> IO.puts()
  logs(:web, tail: 30) |> IO.puts()
  restart_service(:web)
  stop_service(:web)
  on_change(:tests, "lib/**/*.ex", "mix test")
  ```
- **Distributed BEAM attachment & RPC:**
  ```elixir
  attach(:"aeon@127.0.0.1", cookie: :secret)
  nodes() |> pmap(&node_info/1) |> table() |> IO.puts()
  rpc(:"aeon@127.0.0.1", :erlang, :memory, [])
  remote_eval(:"aeon@127.0.0.1", "length(Process.list())")
  ```
- **Concurrency, retries, ETS memo/stash & hot-reloadable modules:**
  ```elixir
  glob("../*") |> pmap(&{Path.basename(&1), File.dir?(&1)}) |> table() |> IO.puts()
  retry(3, backoff: 500, fn -> ~p(curl -sf https://example.com) end)
  memo(:repos, ttl: 300_000, fn -> ~o(gh repo list --json name) |> from_json() end)
  stash(:snapshot, v())
  fetch(:snapshot)
  reload() # hot-compiles ~/.config/alchemsh/lib/**/*.ex without restarting the shell
  ```
- **Binary & structured parsers:**
  ```elixir
  File.read!("priv/alchemsh_exec") |> hexdump(limit: 128) |> IO.puts()
  cat /etc/os-release |> kv()
  cat data.csv |> csv() |> table() |> IO.puts()
  cat events.jsonl |> jsonl()
  ps aux |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\S+)/) |> Enum.take(5) |> table() |> IO.puts()
  ```

## Testing

```sh
make test
make pty-test
```

## License

MIT. See [LICENSE](LICENSE).
