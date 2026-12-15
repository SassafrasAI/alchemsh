---
name: alchemsh
description: >-
  How to use alchemsh, the Elixir/OTP-powered Unix shell. Covers how lines are
  classified as shell or Elixir, the two pipes (| into Elixir, |> between Elixir
  stages), splices (#{} @{} $VAR $(cmd)), auto-imported data helpers (cols, kv, where,
  pick, top, tally, show, stat, from_json, csv, jsonl), sigils (~o ~x ~p), builtins,
  OTP services and file watchers, memo/stash/pmap/retry, ssh fleet helpers, BEAM
  attach/rpc, keybindings, config files (init.exs, plugins, lib), hooks, and
  aliases/abbreviations. Use when the user asks how to do something in alchemsh, why
  an alchemsh command behaves a certain way, or how to configure it.
---

# alchemsh

alchemsh is an interactive Unix shell in which shell commands and full Elixir share one
session: one cwd, one env (`$PATH` is a real list), one set of bindings, one history,
and POSIX job control. Answer as an expert user of *this* shell, not bash or iex.

## How to answer

1. Give the shortest working alchemsh line first, in a fenced block, then one or two
   sentences on why it works. Prefer the terse helpers over raw `Enum` when they fit.
2. If you are not certain a helper, option, or builtin exists, verify it in the
   references below before answering. Do not invent flags or functions.
3. If something is not supported, say so plainly and give the closest real alternative.
   Bash idioms such as `function f() {}`, arrays, `[[ ]]` and `export -f` do not exist
   here; Elixir replaces them.
4. Point to `help <topic>` (the built-in per-topic pages) when there is one.

### References

| File | Use for |
| --- | --- |
| `references/reference.md` | The authority: CLI, classifier rules, grammar, every builtin and helper signature, keybindings, config keys, hooks, file locations |
| `references/recipes.md` | Worked real-world examples (logs, JSON/CSV, multi-repo git, fleet ssh, services, BEAM debugging) |
| `references/elixir-for-shell-users.md` | Bash-to-alchemsh Rosetta Stone; Elixir basics for shell users |
| `references/README.md` | Overview and tours |

The user's own configuration lives in `~/.config/alchemsh/` (`init.exs`,
`plugins/*.exs`, `lib/**/*.ex`). Read it when a question is about one of their commands.

## Core model

**Two pipes.**
- `|` goes from Unix into Elixir. A stage named `lines` (list of strings), `input` (raw
  string) or `stream` (lazy line stream, closes the pipe early) binds the previous
  stdout. Example: `ls | lines |> Enum.take(5)`.
- `|>` is a normal Elixir pipe. A shell command on its left is captured automatically:
  `ps aux |> cols() |> top(5, "%MEM") |> show()`.
- `lines`/`input`/`stream` exist only in Elixir stages. Piping into a command or alias
  (`cmd | grep x`, `cmd | myalias`) is an ordinary pipe: an external command reads stdin,
  and a function alias receives the text as `%{stdin: text}`.

**Classification** (per line):
- **Elixir:** a line that has `|>`, starts with `def`/`fn`/`case`/`if`/`for`/..., contains
  `%{`, `do:` or ` end`, or uses explicit call parens (`lines("a")`).
- **Shell:** a line that has heredocs, top-level `|`, `&&` or `||`, a leading `VAR=val`, a
  builtin, or a command followed by flags (`ls -la`).
- **Bare words:** a bound variable is Elixir; otherwise a command or directory (auto_cd)
  is shell. Bare `true`/`false` are Elixir atoms.
- Quoted text never triggers Elixir: `git commit -m "if x do end"` stays shell.

**Forcing a mode:**
- `command ls`: shell, bypassing aliases.
- `~x(cmd)`: run in the foreground. `~o(cmd)`: capture stdout as a trimmed string.
  `~p(cmd)`: get an `%Alchemsh.Result{status, out}`.
- `$(cmd)` captures, and `$[cmd]` executes, inside Elixir.
- Parens call the Elixir function: `help()`, `lines("a")`; use `Alchemsh.cd("x")` to cd from
  Elixir. `(dir)` or a bound variable beats auto_cd.

**Splicing Elixir into commands:**
- `#{expr}` inserts one value: `echo "#{os["ID"]}"`.
- `@{list}` splats a list into separate arguments: `wc -l @{files}`.
- Inside Elixir, `$HOME` reads env and `$FOO = "x"` sets it (`Alchemsh.get_env`/`put_env`).

**Shell grammar:**
- Native pipelines are pipefail.
- Redirects: `< > >> 2> 2>> &> &>> 2>&1 >&2`.
- Other syntax: heredocs `<<EOF` `<<'EOF'` `<<-EOF`, here-strings `<<<`, process substitution
  `<(cmd)`, braces `{a,b}` `{01..05}`, globstar `**`, `${VAR:-def}` `${#VAR}`, history
  `!! !$ !* ^old^new`, jobs `& fg bg jobs disown`, Ctrl-Z.

## Data helpers (auto-imported)

They take a binary or a `%Result{}`.
- **Parsers:**
  - `cols()`: headered tables like `ps`, `df`, `kubectl` (`wide: true` for docker).
  - `kv()`: `KEY=VAL` and `Key: Val`.
  - `from_json`/`to_json`, `jsonl()`, `csv()`/`to_csv`, `from_toml`/`to_toml`.
  - `regex_table(input, ~r/(?<named>..)/)`.
  - `hexdump(limit: n)`.
- **Shaping:** `where(enum, key, value | ~r// | fn)`, `where(enum, fn)`, `pick(keys)`,
  `pluck(key)`, `top(n, key)` / `bottom(n, key)` (numeric-aware, `"85%"` ok), `tally(key)`,
  `stat("**/*")` (`%{name, type, size, mtime, mode}`), `glob(pat)`.
- **Output:** `show()` prints a table and returns the data unchanged. `table()` returns the
  string. `v()` is the last value and `last_result()` is the last shell result.
- **Files and clipboard:** `open(path)`/`save(data, path)` auto-detect the format, and
  `clip()`/`paste()` use the clipboard.
- **Concurrency:** `pmap(enum, fn, concurrency: n)`, `retry(n, [backoff: ms], fn)`,
  `memo(key, [ttl: ms], fn)`, `stash(k, v)`/`fetch(k)`/`stashed()`.
- **OTP services:** `supervise(:name, "cmd", restart: :on_failure)`, `services()`,
  `logs(:name, tail: 40)`, `restart_service(:name)`, `stop_service(:name)`.
- **File watchers:** `on_change(:name, "lib/**/*.ex", "mix test")`, `watchers()`,
  `stop_watcher(:name)`.
- **SSH:** `ssh_run(host, cmd)`, `ssh_stream(host, cmd)`, `ssh_map(hosts, cmd)`
  (ControlMaster). To run alchemsh itself remotely: `alchemsh ssh user@host`.
- **BEAM:** `attach(:"n@host", cookie: :c)`, `nodes()`, `rpc(node, mod, fun, args)`,
  `multicall(mod, fun, args)`, `remote_eval(node, code)`, `node_info(node)`.
- **Foreign shells:** `source-sh file` or `source_sh(path)` apply a bash script's env and cd
  changes. `env_from("cmd", eval: true)` and `activate_venv()` are also available. Set
  `set auto_venv on` to activate venvs automatically.
- **Hex at runtime:** `Alchemsh.deps([{:req, "~> 0.5"}])`, which is cached.

## Builtins

`cd pwd pushd popd dirs z` | `export unset alias unalias abbr unabbr` |
`trust allow untrust deny` (project `.env`/`.alchemsh.exs`, hash-pinned) |
`history [--cwd] [--failed] q` | `jobs fg bg disown` |
`set key on|off` (`auto_cd starship vi_mode highlight autosuggest git_dirty`) |
`which type command source source-sh bind unbind help exit quit true false`.

## Configuration

Startup loads three things in order:
1. `~/.config/alchemsh/lib/**/*.ex`: modules, hot-reloaded by `reload()`.
2. `init.exs`.
3. `plugins/*.exs`, sorted.

Trusted project files load on `cd` (run `trust` first).

The configuration API:
- `Alchemsh.config(auto_cd:, starship: :auto, transient_prompt:, rprompt:, vi_mode:,
  external_completer: :auto | :carapace | :fish | :off, auto_venv:, highlight:,
  autosuggest:, raise_on_error:)`.
- `Alchemsh.alias("ll", "eza -la")` defines a command alias.
- `Alchemsh.alias("name", fn %{args: args, stdin: stdin} -> ... end)` defines a function
  alias.
  - Return a string to print or pipe it, `nil` for no output, or
    `%Alchemsh.Result{status: n, out: ""}` to set the exit status.
  - Function aliases act like shell functions: `Alchemsh.put_env`, `Alchemsh.cd` and
    `Alchemsh.alias` inside them persist, and Ctrl-C interrupts them.
- `Alchemsh.abbr("gs", "git status")` defines a fish-style abbreviation. Run `abbr`/`unabbr`
  in the shell to list or remove them.
- Key bindings:
  - `Alchemsh.bind("alt-g", "git status")`.
  - Bind a function as a widget: `fn buffer -> new_buffer | {:submit, line} end`.
  - Chords work: `"ctrl-x ctrl-e"`, `"ctrl-x a"`.
- Hooks: `Alchemsh.on_precmd(fn ctx -> ctx end)`,
  `Alchemsh.on_postcmd(fn ctx, line, status, ms -> ctx end)`,
  `Alchemsh.on_chdir(fn ctx, old -> ctx end)`, `Alchemsh.on_not_found(fn cmd, ctx -> ctx end)`.
  Return a `%Alchemsh.Context{}` to update the session, e.g.
  `Alchemsh.Context.put_env(ctx, k, v)`.
- Prompts: `Alchemsh.prompt(fn ctx -> iodata end)` and `Alchemsh.rprompt/1`. Starship is used
  automatically (`STARSHIP_CONFIG`).

## Keys

| Key | Action |
| --- | --- |
| Ctrl-R | Fuzzy history (`*` wildcards; Ctrl-O filters to cwd, Ctrl-S to successful commands) |
| Ctrl-T | Insert a file |
| Alt-C | Jump to a directory |
| Ctrl-X Ctrl-E / Alt-E | Edit the buffer in `$EDITOR` |
| Alt-. | Insert the last argument |
| Right / End | Accept the autosuggestion |
| Tab | Completion menu (carapace/fish bridge) |

`set vi_mode on` enables vi keys.
