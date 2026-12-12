# AGENTS.md - alchemsh Engineering Guide

Quick reference for rules, invariants, module layout, and verification in `alchemsh`.

## Core Laws & Invariants

1. **Zero Hex Dependencies in Core**
   - `mix.exs` `deps/0` MUST stay `[]`. `alchemsh` itself compiles and runs with pure Elixir stdlib + one C file (`c_src/alchemsh_exec.c`).
   - User scripts and `init.exs` may load external Hex/path packages dynamically at runtime via `Alchemsh.deps/1` or `Mix.install/2`, never as compile-time deps of `alchemsh`.

2. **Plain ASCII Only**
   - Never put emojis or decorative Unicode pictographs in source code, UI copy, prompt defaults, CLI output, logs, tests, commit messages, or docs. Use plain ASCII (`> `, `=> `, `|`, `-`, `+`).
   - External tools (such as a user's `starship.toml`) may emit Unicode/ANSI at runtime; `Prompt.visible_width/1` and `Prompt.strip_ansi/1` must handle arbitrary UTF-8 and ANSI sequences cleanly.

3. **Terminal & Process Ownership Law (`alchemsh_exec`)**
   - Erlang ports call `setsid()`, detaching from `/dev/tty`. Therefore **every interactive entry point (`./alchemsh`, `bin/alchemsh`, `~/.local/bin/alchemsh`) MUST launch through `priv/alchemsh_exec --shell priv/alchemsh.escript`**.
   - Never place the raw escript at `./alchemsh`; the built escript lives at `priv/alchemsh.escript` and `./alchemsh` is a symlink to `bin/alchemsh`.
   - `alchemsh_exec` keeps all spawned jobs as direct children (never an intermediate dying worker) so `Ctrl-Z` stopped jobs remain adoptable via `fg`/`bg` (`kill(-pgid, SIGCONT)` + `tcsetpgrp`).
   - Termios, `TIOCGWINSZ`, raw tty streaming (`opcode 11`), and `SIGINT` watching (`opcode 12`) run inline in `alchemsh_exec`'s `poll()` loop with zero forks.
   - Never call `:io.columns/0` (it can hang waiting for terminal escape replies); always query `Proc.winsize/0` (`TIOCGWINSZ`).

4. **Line Editor & Key Decoding Laws**
   - Never use `:file.read(dev, N)` with `N > 1` on `/dev/tty` (Erlang's `prim_file` loops until all `N` bytes arrive and blocks interactive input). Chunked reads belong in `alchemsh_exec`'s `opcode 11` stream.
   - `Keys.decode/1` MUST NEVER return `:more` indefinitely on unknown CSI/SS3/Alt sequences. Unknown complete sequences decode to `:ignore`; bare `"\e"` flushes as `:escape` after 40ms in `Reader.stream_loop`.
   - Always support legacy control bytes, Kitty CSI-u (`\e[<code>;<mod>u`), and xterm `modifyOtherKeys` (`\e[27;<mod>;<code>~`).
   - `Reader.layout` MUST compute cursor geometry from ANSI-stripped visible widths (`Prompt.visible_width/1`), never raw byte/codepoint lengths containing SGR sequences.

5. **Classifier & Parser Laws**
   - In `Classifier.shape/1`, the binary operator clause (`@binary_ops`) MUST precede the generic `{name, meta, args}` clause.
   - `Classifier.elixir_syntax?/1` MUST inspect `Text.strip_quoted(line)` so quoted strings like `git commit -m "at the end"` are never misclassified as Elixir.
   - In `Classifier.shell_forced?/2`, `shell_only_syntax?/1` MUST run before `elixir_syntax?/1` so mixed pipes (`ls | lines |> Enum.take(5)`, `yes y | stream |> Enum.take(3)`) route to `Parser`.
   - `Text.walk/2` tracks nested stacks (`:code`, `:sq`, `:dq`, `:cmd`, `:brace`, `:bracket`, `:comment`) so `[h | t]` is never split as a shell pipe and `#` only starts comments at word boundaries (never for `#{...}` or `foo#bar`).

6. **Streaming & Mailbox Law**
   - Subprocess streams (`Alchemsh.Stream`) MUST run their Erlang port in an isolated pull-driven owner process so infinite/high-throughput producers (`yes`) cannot flood the REPL mailbox; killing the owner closes the port and frees its mailbox in O(1).

7. **Security Law for Auto-Env**
   - Project-local `.env` and `.alchemsh.exs` files MUST NEVER execute automatically unless the directory + content SHA-256 hash has been explicitly trusted by the user (`trust`). Leaving a trusted project directory restores prior environment variables.

## Project Structure

```
alchemsh -> bin/alchemsh       # Symlink entry point (always uses alchemsh_exec)
bin/alchemsh                   # Resolves symlinks, compiles helper if missing, execs helper
c_src/alchemsh_exec.c          # C tty/job/pipeline/signal helper (opcodes 1..14)
Makefile                       # build, test, pty-test, install, clean
lib/
  alchemsh.ex                  # Public API (capture, exec, run, deps, config, hooks, abbr, alias, prompt)
  alchemsh/
    cli.ex                     # CLI flags (-c, -i, -l/--login, --no-rc, -v, -h, ssh subcommand)
    repl.ex                    # Interactive loop, hooks, XDG init.exs & plugins/*.exs loader
    engine.ex                  # Line dispatch, history expansion, abbr expansion, pipe rewrite
    classifier.ex              # Elixir vs shell heuristic classifier
    evaluator.ex               # Interruptible worker-based Elixir eval + auto-imports
    parser.ex                  # Shell lexer/parser (pipelines, redirects, heredocs, quotes)
    text.ex                    # Balanced scanner, heredoc extraction, quote stripping
    expand.ex                  # Variable, ${VAR:-def}, brace, tilde, splice, glob expansion
    executor.ex                # Direct execve, native C pipelines, lazy streams, builtins, redirects
    proc.ex                    # Socket client for alchemsh_exec + System.cmd capture
    stream.ex                  # Pull-driven isolated port Stream.resource
    builtins.ex                # Builtin commands (cd, pushd/popd/dirs, z, abbr, set, trust, jobs, fg/bg, ...)
    context.ex                 # Session state struct (cwd, env, binding, hooks, config, history_meta, ...)
    which.ex                   # Cached $PATH lookup + builtin list
    keys.ex                    # Key/escape/UTF-8/CSI-u/modifyOtherKeys/bracketed-paste decoder
    editor.ex                  # Pure editor state (autosuggest, fuzzy search, tab menu, Vi mode, multiline)
    reader.ex                  # Raw tty loop, ANSI-aware layout/redraw, menu & fuzzy picker UI
    highlight.ex               # Live ANSI syntax highlighter
    complete.ex                # Context-aware completers (git, mix, ssh, cd, kill, $VAR, --help, map keys)
    prompt.ex                  # Starship auto-integration + built-in async git/duration prompt
    history.ex                 # Structured JSONL history + frecency directory ranking
    helpers.ex                 # Auto-imported Elixir helpers (lines, stat, cols, where, pick, pluck, top, tally, show, help, ...)
    help.ex                    # Interactive per-topic help registry (`help`, `help memo`, `help(:cols)`)
    deps.ex                    # Runtime Hex & path package loader (Alchemsh.deps / Mix.install cache)
    ssh.ex                     # Portable `alchemsh ssh` bootstrapper + ControlMaster ssh_run/ssh_stream/ssh_map
    autoenv.ex                 # Trusted project-local .env / .alchemsh.exs loader & restorer
    services.ex                # Lazy OTP DynamicSupervisor for supervised shell services & file watchers
    cluster.ex                 # Live distributed BEAM node attachment, RPC, multicall, node_info
    store.ex                   # ETS stash/TTL memo, pmap, retry, and hot-reloadable ~/.config/alchemsh/lib/*.ex
    parsers.ex                 # Canonical hexdump, jsonl, RFC-4180 csv, kv, cols, and regex_table parsers
    io_formats.ex              # Zero-dep TOML parser/encoder, CSV encoder, auto-format open/save, clip/paste
    foreign.ex                 # Foreign POSIX shell sourcing (source_sh/env_from) and Python venv activation
    external_complete.ex       # External completer bridge (carapace JSON & fish TSV) with ETS cache
    suggest.ex                 # Damerau-Levenshtein command typo suggestions ("did you mean")
    preprocessor.ex            # Rewrites $VAR, $(cmd), $[cmd], `cmd` inside Elixir
    quote.ex / result.ex / sigils.ex / error.ex
test/
  alchemsh/*_test.exs          # ExUnit unit/integration tests
  pty_smoke.py                 # Live PTY end-to-end tests (raw keys, CSI-u, paste, SIGWINCH, Ctrl-C/Z, starship)
```

## Build & Verification Commands

- `make build` - compiles `priv/alchemsh_exec` (`gcc -O2 -Wall -Wextra`, must have 0 warnings) and `MIX_ENV=prod mix escript.build` -> `priv/alchemsh.escript` (must have 0 warnings).
- `make test` - runs `mix test --warnings-as-errors`.
- `make pty-test` - runs `python3 test/pty_smoke.py` against real PTYs (both built-in and Starship prompts).
- `make install` - installs into `~/.local/lib/alchemsh` and symlinks `~/.local/bin/alchemsh`.
- Every change MUST pass `make build`, `make test`, and `make pty-test` with zero compiler warnings before committing.
