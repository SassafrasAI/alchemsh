# alchemsh Technical Reference Manual

Authoritative technical reference for `alchemsh` (v0.2.0), an Elixir- and
OTP-powered Unix shell with zero Hex dependencies in core.

## Table of Contents

1. [CLI Invocation and Environment Variables](#1-cli-invocation-and-environment-variables)
2. [Classification and Dispatch Rules](#2-classification-and-dispatch-rules)
3. [Shell Grammar and Expansions](#3-shell-grammar-and-expansions)
4. [Builtins Reference](#4-builtins-reference)
5. [Auto-Imported Helpers and Alchemsh Module API](#5-auto-imported-helpers-and-alchemsh-module-api)
6. [Line Editor, Keybindings, and Tab Completion](#6-line-editor-keybindings-and-tab-completion)
7. [Configuration, Startup Order, and File Locations](#7-configuration-startup-order-and-file-locations)
8. [System Architecture and alchemsh_exec Protocol](#8-system-architecture-and-alchemsh_exec-protocol)

---

## 1. CLI Invocation and Environment Variables

### 1.1 Entrypoint Wrapper (`bin/alchemsh`)

All interactive entry points (`./alchemsh`, `bin/alchemsh`, `~/.local/bin/alchemsh`)
route through the POSIX wrapper `bin/alchemsh`:

1. Resolves its own symlinks (`readlink -f`) to locate `<root>`.
2. Checks for the compiled C helper at `<root>/priv/alchemsh_exec`. If missing,
   checks `${HOME:-/tmp}/.cache/alchemsh/alchemsh_exec` and auto-compiles
   `<root>/c_src/alchemsh_exec.c` with `gcc -O2` when `gcc` is available and the
   cache binary is missing or older than the source file.
3. Requires `<root>/priv/alchemsh.escript` to be executable (built via
   `make build` or `mix escript.build`, compiled with BEAM flags
   `+sbwt none +sbwtdcpu none +sbwtdio none`).
4. If the C helper exists and stdin is a terminal (`[ -t 0 ]`), executes:
   ```sh
   exec "$exec_helper" --shell "$escript" "$@"
   ```
5. Otherwise (non-TTY stdin or no C helper available), executes the escript
   directly:
   ```sh
   exec "$escript" "$@"
   ```

### 1.2 Standard CLI Modes and Flags (`Alchemsh.CLI`)

```text
Usage: alchemsh [options] [file]
       alchemsh ssh [ssh-options] [--no-config] [--bundle out.tar.gz] <host>
```

| Flag / Argument | Behavior |
| --- | --- |
| `-c <command>` | Run `<command>` via `Alchemsh.Engine.run_source/3` (`record: false, print: true`) and exit with its status. Missing `<command>` exits with status `2`. |
| `-i` | Start the interactive REPL even when stdin is not a terminal. |
| `-l`, `--login` | Accepted as a login-shell flag (parsed into `opts.login = true`). |
| `--no-rc` | Skip loading `~/.config/alchemsh/lib/**/*.ex`, `init.exs` / `~/.alchemsh.exs`, and `plugins/*.exs`. |
| `-v`, `--version` | Print `alchemsh <version>` (for example `alchemsh 0.2.0`) and exit `0`. |
| `-h`, `--help` | Print usage text and exit `0`. |
| `-- [file]` | Stop option parsing; treat the next argument (if any) as a script file path. |
| `[file]` | Read `<file>` (resolved via `Which.expand_path/2`), run via `Engine.run_source/3`, and exit with its status. Read errors print to stderr and exit `1`. |
| *(no file, no `-c`, no `-i`)* | If `Alchemsh.Proc.tty?/0` is `true`, starts the interactive REPL; otherwise reads all of stdin (`IO.read(:eof)`) and runs it via `Engine.run_source/3`. |

Exit codes:
- `0`: Help, version, or successful command/script execution.
- `1`: Unreadable script file or runtime evaluation error (when `ctx.last_status == 0`).
- `2`: Unknown CLI flag or missing argument after `-c`.
- `<n>`: Exit status of the last executed shell command or explicit `exit <n>`.

### 1.3 `alchemsh ssh` Subcommand (`Alchemsh.SSH`)

```text
Usage: alchemsh ssh [options] [user@]host [-- remote-args...]
```

When the first CLI argument is `ssh`, `Alchemsh.CLI.main/1` dispatches directly
to `Alchemsh.SSH.connect/2` (without loading local RC files into a local REPL):

| Flag | Behavior |
| --- | --- |
| `--no-config` | Exclude local `init.exs` / `~/.alchemsh.exs` and `plugins/*.exs` from the portable bundle, and launch the remote shell with `--no-rc`. |
| `--bundle <path>`, `--bundle=<path>` | Pack a deterministic `.tar.gz` bundle to `<path>` (containing `priv/alchemsh.escript`, `c_src/alchemsh_exec.c`, `bin/alchemsh`, and by default `config/init.exs` + `config/plugins/*.exs`) without connecting to any host. Prints `wrote bundle <path> (tag <version>-<sha256_12>)`. |
| `--ssh-opt <opt>`, `--ssh-opt=<opt>` | Forward an extra SSH option. If `<opt>` starts with `-`, passed verbatim; otherwise passed as `-o <opt>`. |
| `-p`, `-i`, `-l`, `-F`, `-o`, `-J`, `-b`, `-c`, `-D`, `-E`, `-I`, `-L`, `-m`, `-O`, `-Q`, `-R`, `-S`, `-W`, `-w` | Standard OpenSSH value-taking flags forwarded to `ssh`. Both separated (`-p 2222`) and attached (`-p2222`) forms are supported. |
| `-v`, `-A`, `-4`, `-6`, `-a`, `-C`, `-f`, `-g`, `-K`, `-k`, `-M`, `-N`, `-n`, `-q`, `-s`, `-T`, `-t`, `-V`, `-X`, `-x`, `-Y`, `-y` | Standard OpenSSH boolean flags forwarded to `ssh`. Repeated verbose flags (`-vv`, `-vvv`) are also accepted. |
| `-h`, `--help` | Print `alchemsh ssh` usage and exit `0`. |
| `--` | End of SSH options; first remaining arg (if target not yet set) is `<target>`, subsequent args are forwarded to remote `alchemsh`. |

Remote bootstrap flow:
1. Computes a deterministic bundle tag `<version>-<first_12_hex_of_sha256>` over
   all bundled archive paths, file contents, and version string.
2. Checks on the remote host whether `$HOME/.cache/alchemsh/<tag>/bin/alchemsh`
   is already executable.
3. If missing, streams a temporary `.tar.gz` over stdin to the remote host,
   extracts it under `$HOME/.cache/alchemsh/<tag>`, symlinks `config` to
   `xdg/alchemsh`, and compiles `priv/alchemsh_exec` using `gcc` or `cc` if
   available on the remote host.
4. Launches remote `alchemsh` interactively in the foreground (automatically
   adding `-t` unless `-t` or `-T` was explicitly passed). When config is
   included, sets `XDG_CONFIG_HOME="$HOME/.cache/alchemsh/<tag>/xdg"`.

### 1.4 Environment Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `ALCHEMSH_SERVER` | *(unset)* | Unix domain socket path (`/tmp/alchemsh-<pid>.sock`) exported by `alchemsh_exec --shell` to the BEAM child. Enables terminal ownership, job control, native C pipelines, raw tty streaming, and `SIGINT` watching in `Alchemsh.Proc`. |
| `ALCHEMSH_SHELL` | `/bin/sh` | POSIX shell executable used by `Alchemsh.Proc` when delegating commands/pipelines to `shell -c <script>`. |
| `ALCHEMSH_CAPTURE` | *(unset)* | When set to `"1"`, `Alchemsh.Proc.stdout_tty?/0` returns `false`, disabling ANSI prompt/output styling and forcing non-TTY formatting (used by tests). |
| `ALCHEMSH_HISTFILE` | *(unset)* | History file to read and append instead of `~/.alchemsh_history.jsonl` (like bash `HISTFILE`). `~` and relative paths resolve against `HOME`, never the cwd. When set, the legacy `~/.alchemsh_history` is not read. Useful for per-project or throwaway sessions; the PTY test suite uses it so it never writes to your real history. |
| `ALCHEMSH_STARSHIP` | *(unset)* | When set to `"0"`, `"false"`, or `"off"` (checked in `ctx.env` then OS env), disables automatic Starship prompt integration regardless of `config.starship`. |
| `XDG_CONFIG_HOME` | `~/.config` | Base directory for user configuration. `alchemsh` reads/writes under `$XDG_CONFIG_HOME/alchemsh` (default `~/.config/alchemsh`). |
| `XDG_CACHE_HOME` | `~/.cache` | Base directory used by `Alchemsh.Deps.default_cache_dir/0` (`$XDG_CACHE_HOME/alchemsh/deps`, default `~/.cache/alchemsh/deps`). Note: `Alchemsh.SSH` ControlMaster sockets use `$HOME/.cache/alchemsh/ssh` unless `:cache_dir` is passed, and `bin/alchemsh` fallback helper cache uses `${HOME:-/tmp}/.cache/alchemsh/alchemsh_exec`. |
| `HOME` | `System.user_home!/0` | Used for `~` expansion, history files (`~/.alchemsh_history.jsonl`), legacy `~/.alchemsh.exs`, and as the upward traversal stop boundary for `AutoEnv`. |
| `PATH` and `*PATH` | OS env | `Alchemsh.Context.from_system/0` splits `PATH` and any variable ending in `PATH` (for example `GOPATH`, `LD_LIBRARY_PATH`) on `:` into Elixir lists of strings. Exporting to child processes joins lists back with `:`. Modifying `PATH` via `Context.put_env/3` or `delete_env/2` invalidates `Alchemsh.Which`'s 3-second lookup cache. |
| `PWD`, `OLDPWD` | Updated on `cd` | Updated automatically in `ctx.env` and OS env whenever `cd` succeeds. |
| `TERM` | OS env | If `TERM=dumb`, Starship integration is disabled. |
| `USER` | `"user"` | Displayed in the built-in fallback prompt header (`user@host`). |
| `STARSHIP_SHELL` | `"ion"` | Injected into the environment of the `starship prompt` subprocess so Starship emits raw ANSI without bash/zsh escape wrappers. |

Internal transient variables set only on child processes:
- `ALCHEMSH_BUNDLE`: temporary `.tar.gz` path passed to `/bin/sh` during `alchemsh ssh` upload.
- `ALCHEMSH_DEPS_B64` and `MIX_INSTALL_DIR`: passed to the host `elixir` subprocess during `Alchemsh.Deps.install/2` (which also clears `MIX_ENV`, `MIX_EXS`, `MIX_BUILD_PATH`, `MIX_DEPS_PATH`, and `MIX_LOCKFILE`).

---

## 2. Classification and Dispatch Rules

### 2.1 Pre-Classification Pipeline (`Alchemsh.Engine.eval/3`)

Before `Alchemsh.Classifier.classify/2` runs on a top-level line (`nested: false`),
`Alchemsh.Engine.eval/3` performs three preprocessing steps in order:

1. **History expansion (`expand_history/2`)**: Expands `^old^new`, leading `!!`
   / `!n` / `!-n`, and unquoted `!$` / `!*`.
2. **Abbreviation expansion (`expand_abbrev/2`)**: If the first whitespace-delimited
   word matches an entry in `ctx.abbrevs`, replaces that leading word with its
   expansion. (In the interactive editor, abbreviations also expand live as you
   press Space or Enter.)
3. **Shell-to-Elixir `|>` pipe rewrite (`rewrite_pipe/2`)**: Splits on the first
   top-level `|>` via `Alchemsh.Text.split_elixir_pipe/1`. If the left-hand side
   (`left`) is non-empty, does **not** end with a trailing shell-to-Elixir pipe
   stage (see below), and `Classifier.classify(left, ctx) == :shell`, the line is
   rewritten to:
   ```elixir
   Alchemsh.capture("<left>") |> <right>
   ```
   **Mixed `|` + `|>` preservation**: If `left` contains a top-level shell pipe
   `|` whose final stage is `"input"`, `"lines"`, `"stream"`, or matches
   `Parser.elixir_stage?/1` (for example `ls | lines |> Enum.take(5)` or
   `yes y | stream |> Enum.take(3)`), `rewrite_pipe/2` leaves the line untouched
   so `Classifier` routes it to `:shell` and `Parser` handles the `|` stages
   (enabling lazy `Alchemsh.Stream` execution when `stream` is referenced).

### 2.2 Step-by-Step `Alchemsh.Classifier.classify/2` Trace

`Alchemsh.Classifier.classify(line, ctx)` returns one of:
- `:empty`
- `:shell`
- `:elixir`
- `{:continue, :shell}` (incomplete shell quote, escape, substitution, or heredoc)
- `{:continue, :elixir}` (incomplete Elixir expression/block)
- `{:error, message}` (syntax error that is neither valid Elixir nor a shell command)

Exact decision trace:

1. **Empty / comment check**:
   - If `String.trim(line)` is `""` or starts with `"#"` -> `:empty`.
2. **Elixir block fast-path**:
   - Checked when `elixir_syntax?(line) and not shell_only_syntax?(line)`.
   - `elixir_syntax?/1` runs on `unquoted = Alchemsh.Text.strip_quoted(line)` so
     keywords inside single- or double-quoted strings (such as
     `git commit -m "at the end"` or `echo "if do end"`) are blanked out and
     never trigger Elixir classification. It returns `true` if `unquoted`:
     - contains `"|>"`, OR
     - trimmed-leading starts with any of: `def `, `defp `, `defmodule `, `fn `,
       `fn(`, `case `, `cond `, `if `, `unless `, `with `, `for `, `quote `,
       `receive `, `try `, OR
     - contains any of: `"%{"`, `"do:"`, `" do\n"`, `" do\r"`, `"\ndo"`, `" end"`.
   - `shell_only_syntax?/1` returns `true` if:
     - `Text.has_heredoc?(line)` is `true`, OR
     - `Text.split_pipes(line)` yields more than 1 top-level `|` segment, OR
     - `Text.split_logical(line)` yields more than 1 top-level `&&` / `||` segment.
   - Note that `Text.walk/2` tracks nested stacks (`:code`, `:sq`, `:dq`, `:cmd`,
     `:brace`, `:bracket`, `:comment`), so Elixir list cons `[h | t]` is inside
     `:bracket` and is never split as a shell pipe, and `#` only enters `:comment`
     at a word boundary (`prev` in `[0, ?\s, ?\t, ?\n, ?;, ?&, ?|]`), never for
     `#{...}` or `foo#bar`.
   - Inside `classify_elixir_block/1`:
     - Calls `Code.string_to_quoted(line)`. If `{:ok, _}` -> `:elixir`.
     - On `{:error, err}`: if `incomplete?(err)` (empty token, `"missing terminator"`,
       or `"unexpected end of expression"`) or `Text.balance(line)` is
       `{:incomplete, _}` -> `{:continue, :elixir}`.
     - Otherwise, checks `shell_forced?(line, empty_ctx())` (which catches cases
       like a shell pipe with `|>`) -> `finish_shell(line)`; else `{:error, msg}`.
3. **Forced shell check (`shell_forced?(line, ctx)`)**:
   Evaluated in strict priority order; first match wins:
   1. `shell_only_syntax?(line)` -> `true` (runs **before** `elixir_syntax?/1` so
      mixed `ls | lines |> Enum.take(5)` always goes to shell `Parser`).
   2. `explicit_call?(line)` (matches `~/^[a-z_][\w]*\s*\(/`) -> `false`.
   3. `elixir_syntax?(line)` -> `false`.
   4. `leading_assign?(line)` (matches `~/^[A-Za-z_][A-Za-z0-9_]*=\S/`) -> `true`.
   5. `semicolon_shell?(line, ctx)`: `Text.split_and_or(line)` yields 2+ segments
      and the first segment's command name is not an explicit call and is a
      builtin or `commandish?` (builtin, alias, or executable in `$PATH` / path)
      -> `true`.
   6. `bare_boolean?(name, line)`: `name` is `"true"` or `"false"` AND
      `String.trim(line) == name` -> `false`. (Bare `true`/`false` remain Elixir
      atoms; `true --help` or `false && echo hi` run as shell commands.)
   7. `builtin_word?(name)` (`Alchemsh.Which.builtin?/1`) -> `true`.
   8. `commandish?(name, ctx) and flaggy?(line)` (where `flaggy?/1` matches
      `~/^\S+\s+--?\w/`, covering both short flags like `-la` and `--long-flags`
      like `ls --color` or `git --version`) -> `true`.
   9. Otherwise `false`.
   - When `shell_forced?` returns `true`, `finish_shell/1` checks `Text.balance(line)`:
     returns `:shell` if `:closed`, or `{:continue, :shell}` if `{:incomplete, _}`.
4. **AST inspection (`Code.string_to_quoted(line)`)**:
   - **If parsing succeeds (`{:ok, ast}`)**: calls `prefer_shell?(ast, line, ctx)`:
     1. `explicit_call?(line)` -> `:elixir`.
     2. `elixir_syntax?(line)` -> `:elixir`.
     3. `proper_special?(ast)` (`alias`, `import`, `require`, `use` whose first
        argument is a module alias `{:__aliases__, _, _}`) -> `:elixir`.
     4. `auto_cd_path?(line, ctx) and not bound_var?(ast, ctx)` -> `:shell`.
        (`auto_cd_path?` requires `ctx.config.auto_cd == true`, non-empty trimmed
        line, no whitespace or `|`, `>`, `<`, `&`, `;`, and `Which.directory?/2`
        is `true`. A bound Elixir variable with the same name takes precedence
        over `auto_cd`.)
     5. `shell_ast?(ast, line, ctx)` inspects `shape(ast)`:
        - **Binary operator clause (checked first)**:
          `@binary_ops = [:>, :<, :/, :-, :+, :*, :==, :!=, :<=, :>=, :=~, :--, :++, :<>, :|]`.
          Extracts the leftmost identifier `name`. If `name` is **not** bound in
          `ctx.binding` and is `commandish?` or a builtin -> `:shell` (for
          example `ls -la`, `cat foo/bar`, `echo hi > out`). Otherwise `:elixir`
          (for example `x = 1; x + 2`).
        - **Function call `{:call, name, arity, meta}`**:
          - Builtin name -> `:shell`.
          - Imported in `ctx.lexical_env` at `{name, arity}` and not
            `flag_meta?(meta, line)` (`Keyword.has_key?(meta, :ambiguous_op)` or
            `flaggy?(line)`) -> `:elixir`.
          - `commandish?(name, ctx)` -> `:shell`.
          - Otherwise -> `:elixir`.
        - **Bare identifier `{:var, name}`**:
          - Bound in `ctx.binding` -> `:elixir`.
          - `"true"` or `"false"` -> `:elixir`.
          - Builtin or `commandish?` -> `:shell`.
          - `ctx.config.auto_cd` and `Which.directory?(word, ctx)` -> `:shell`.
          - Otherwise -> `:elixir`.
        - **Anything else (`:other`)** -> `:elixir`.
   - **If parsing fails (`{:error, err}`)**: calls `classify_error(line, err, ctx)`
     with `name = Text.command_name(line)`:
     1. `Text.balance(line)` is `{:incomplete, _}` and `commandish?(name, ctx)` ->
        `{:continue, :shell}`.
     2. `incomplete?(err)` and not `commandish?(name, ctx)` -> `{:continue, :elixir}`.
     3. `commandish?(name, ctx)` or `shell_only_syntax?(line)` -> `finish_shell(line)`.
     4. `auto_cd_path?(line, ctx)` -> `finish_shell(line)`.
     5. `splice?(line)` (contains `$` or `` ` ``) and `Code.string_to_quoted(Preprocessor.expand(line))`
        succeeds -> `:elixir`.
     6. `incomplete?(err)` -> `{:continue, :elixir}`.
     7. Otherwise -> `{:error, format_error(err)}`.

### 2.3 Forcing Shell vs Elixir Mode

| Goal | Mechanism | Example |
| --- | --- | --- |
| Force shell command (bypassing aliases/Elixir) | `command` builtin | `command ls -la`, `command true` |
| Force shell from inside Elixir | `~x(...)`, `~o(...)`, `~p(...)`, `$[...]`, `$(...)` | `~x(git status)`, `out = $(uname -a)` |
| Force shell via explicit path | Leading `/` or `./` | `/usr/bin/env`, `./script.sh` |
| Force shell via leading assignment | `VAR=val cmd` | `FOO=1 env` |
| Force Elixir call over a command of the same name | Explicit call parentheses | `lines("a\nb")`, `help()`, `Alchemsh.cd("/tmp")` |
| Force Elixir over `auto_cd` directory | Bind variable or parenthesize | `(tmp)` or `Alchemsh.cd("tmp")` |
| Force Elixir special form (`alias`/`import`/`require`/`use`) | Pass a capitalized module alias | `alias Enum, as: E` (vs shell `alias ll ls -la`) |
| Force Elixir bare boolean | Write bare `true` or `false` | `true` (Elixir); `true --help` or `command true` (shell) |

---

## 3. Shell Grammar and Expansions

### 3.1 Pipelines and Mixed Elixir Stages

Shell pipelines join stages with top-level `|` (`||` and `|>` are not shell
pipes).

Execution strategy in `Alchemsh.Executor`:
- **Single external stage without redirects/stdin**: Direct `execve` via
  `alchemsh_exec` opcodes `8`/`9` (or `System.cmd/3` in capture mode) -- no
  `/bin/sh` fork.
- **Pure multi-stage external pipeline (up to 32 stages, interactive/non-capture
  with `ALCHEMSH_SERVER`)**: Executed natively via `alchemsh_exec` opcodes
  `13`/`14` with kernel `pipe(2)` and direct `execve`, using **pipefail**
  semantics (exit code is the rightmost non-zero stage status, or `0`).
- **Fallback shell pipeline**: Executed via `$ALCHEMSH_SHELL -c` with `set -f`
  and `command set -o pipefail 2>/dev/null || true`.
- **Mixed shell + Elixir pipeline**: Any stage matching `Parser.elixir_stage?/1`
  is parsed as `%ElixirStage{}`:
  - exact names `"input"`, `"lines"`, `"stream"`
  - starts with `&`, `fn `, or `fn(`
  - contains top-level `|>` (outside quotes)
  - remote call `^[A-Z][\w]*(\.[A-Z\w]+)*\.`
  - explicit function call `^[a-z_][\w]*\s*\(`

Bindings injected into an `ElixirStage`:
- **Lazy stream mode**: When the preceding stage is an external command with no
  redirects and the Elixir stage matches `\bstream\b` (for example
  `yes y | stream |> Enum.take(3)`), `Alchemsh.Stream.lines/4` creates a lazy
  pull-driven `Stream` bound to `stream`.
- **Eager mode**: The previous stage's output is captured and bound to `input`
  (raw stdout string or previous Elixir term) and `lines` (lines list without
  trailing blank line).
- If an `ElixirStage` evaluates to a 1-arity function, it is applied to `input`
  (or `stream` in lazy mode). If it evaluates to a 2-arity function, it is
  applied to `(input, lines_of(input))`. Temporary bindings (`input`, `lines`,
  `stream`) are removed after the stage unless they were already bound in
  `ctx.binding`.

### 3.2 Lists, Conditionals, Background Jobs, and Assignments

- **Sequential (`;`)**: Runs each pipeline in order unconditionally. For
  non-streaming commands (builtins or captured mode), stdout is concatenated.
- **Logical AND (`&&`)**: Runs the next pipeline only if the previous status is `0`.
- **Logical OR (`||`)**: Runs the next pipeline only if the previous status is non-zero.
- **Background (`&`)**: A single trailing unquoted `&` (not `&&`, `&>`, `2>&1`,
  or `&capture`) launches the script in `:background` mode, prints `[<id>] <pid>`,
  and registers the job in `ctx.jobs`.
- **Leading assignments (`NAME=value`)**:
  - Alone (`FOO=bar`): persists `FOO="bar"` into `ctx.env` and the OS environment.
  - Before a command (`FOO=bar env`): scoped only to that command's environment
    (also updates temporary `PATH` lookup if `PATH=...` is specified).

### 3.3 Redirections, Here-Strings, and Heredocs

| Operator | Direction / Meaning | Native C Kind Code |
| --- | --- | --- |
| `< file` | Redirect stdin (fd 0) from `file` (`O_RDONLY`) | `1` |
| `> file` | Redirect stdout (fd 1) to `file` (`O_WRONLY\|O_CREAT\|O_TRUNC`, `0666`) | `2` |
| `>> file` | Append stdout (fd 1) to `file` (`O_WRONLY\|O_CREAT\|O_APPEND`, `0666`) | `3` |
| `2> file` | Redirect stderr (fd 2) to `file` (truncate) | `4` |
| `2>> file` | Append stderr (fd 2) to `file` | `5` |
| `&> file` | Redirect stdout and stderr to `file` (truncate) | `6` |
| `&>> file` | Append stdout and stderr to `file` | `7` |
| `2>&1` | Duplicate stdout (fd 1) onto stderr (fd 2) | `8` |
| `>&2`, `1>&2` | Duplicate stderr (fd 2) onto stdout (fd 1) | `9` |
| `<<< word` | Here-string: expands `word`, joins fields with `" "` + `"\n"`, feeds to stdin | `1` (temp file) |
| `<<DELIM` | Unquoted heredoc: expands `$VAR`, `${...}`, `$?`, `$(...)`, `#{...}`, `@{...}` in body; feeds to stdin | `1` (temp file) |
| `<<'DELIM'`, `<<"DELIM"` | Quoted heredoc: literal body with no expansions | `1` (temp file) |
| `<<-DELIM`, `<<-'DELIM'`, `<<-"DELIM"` | Tab-stripped heredoc: strips leading `\t` characters from body lines and the closing delimiter line | `1` (temp file) |

Notes on redirections:
- Redirect targets must expand to exactly one field; zero fields produce
  `missing redirect target` and multiple fields produce `ambiguous redirect`.
- Builtin stdout supports `>`, `>>`, `&>`, and `&>>`.
- Unclosed heredocs return `{:continue, :shell}` in interactive mode until the
  delimiter line is entered.

### 3.4 Quoting and Escaping

- **Single quotes (`'...'`)**: Completely literal. No backslash escapes, no
  variable/command/splice expansion, no brace expansion, no globbing.
- **Double quotes (`"..."`)**: Expands `$VAR`, `${...}`, `$?`, `$(...)`, `#{...}`,
  and `@{...}`. Backslash escapes the next character (for example `\"`, `\$`, `\\`).
  Suppresses whitespace splitting, brace expansion, and globbing, and preserves
  empty strings (`""`).
- **Backslash (`\x`) outside quotes**: Escapes the next UTF-8 character as a
  literal. A trailing unescaped `\` at end of line triggers `{:continue, :shell}`.

### 3.5 Word Expansions (`Alchemsh.Expand`)

Expansions occur in this order on each unquoted word:

1. **Tilde expansion**: Leading unquoted `~` or `~/...` expands to `HOME` from
   `ctx.env` (falling back to `System.user_home!/0`).
2. **Parameter, command, and Elixir splice expansion**:
   - **Parameters**:
     - `$VAR`, `${VAR}`: value of `VAR` in `ctx.env` (lists joined with `:`), or
       `""` if unset.
     - `$?`: `ctx.last_status` as decimal string.
     - `${VAR:-def}`: `def` if `VAR` is unset or `""`, else value of `VAR`.
     - `${VAR-def}`: `def` if `VAR` is unset (`nil`), else value of `VAR`.
     - `${VAR:+alt}`: `alt` if `VAR` is set and non-empty, else `""`.
     - `${VAR+alt}`: `alt` if `VAR` is set (even if `""`), else `""`.
     - `${#VAR}`: character length (`String.length/1`) of `VAR`'s string value (`0` if unset).
   - **Command substitution (`$(cmd)`)**: Evaluates `cmd` in capture mode and
     strips trailing newlines. Unquoted `$(cmd)` splits on whitespace (`~r/\s+/`).
     Inside double quotes, stays a single field. A non-zero exit status returns
     an error (`command exited <status>: <cmd>`).
   - **Elixir scalar interpolation (`#{expr}`)**: Evaluates `expr` as Elixir and
     converts via `to_string/1`. Returns an error if `expr` evaluates to a list
     (`cannot expand a list in #{}; use @{...} to splat`).
   - **Elixir list splat (`@{expr}`)**: Evaluates `expr` as Elixir:
     - List: splats each element (`to_string/1`) into a separate argument field
       when unquoted, or joins with `" "` inside double quotes.
     - `%Alchemsh.Result{}`: splits `out` on whitespace (`~r/\s+/`).
     - Binary / scalar: single element.
3. **Brace expansion** (unquoted fields only, applied recursively for nested braces):
   - Comma list: `{a,b,c}` -> `a`, `b`, `c`; supports prefixes/suffixes (`lib/{a,b}.ex`)
     and nested braces (`{a,{b,c}}`).
   - Integer ranges: `{1..5}`, reverse `{5..1}`, negative `{-2..2}`, and
     zero-padded `{01..05}` (pads to max width of endpoints when either endpoint
     starts with `"0"` and has length > 1).
   - Character ranges: `{a..e}`, `{Z..A}`.
4. **Glob expansion** (unquoted fields containing `*`, `?`, or `[`):
   - Supports `*`, `?`, `[...]` character classes, and `**` recursive matching
     via `Path.wildcard/1` relative to `ctx.cwd` (or absolute if the pattern is
     absolute).
   - Matches are sorted lexicographically. If nothing matches, the pattern is
     kept literally (POSIX `nullglob`-off behavior).
   - Empty unquoted fields are dropped; empty quoted fields (`""`, `''`) are kept.

### 3.6 Shell Splices Inside Elixir Code (`Alchemsh.Preprocessor`)

When a line is evaluated as Elixir, `Alchemsh.Preprocessor.expand/1` rewrites
shell splices outside strings, heredocs, sigils, comments, and `?x` character
literals (while descending into `#{...}` string/heredoc/lowercase-sigil
interpolations):

| Syntax in Elixir | Rewritten Elixir Code |
| --- | --- |
| `$NAME`, `${NAME}` | `Alchemsh.get_env("NAME")` |
| `$NAME = expr` (at nesting depth 0, ended by newline, `;`, or EOF) | `Alchemsh.put_env("NAME", expr)` |
| `$(cmd)` | `Alchemsh.capture("cmd")` |
| `` `cmd` `` | `Alchemsh.capture("cmd")` |
| `$[cmd]` | `Alchemsh.exec("cmd")` |

Command text inside `$(...)`, `` `...` ``, and `$[...]` is passed verbatim as a
string literal; variables inside it (like `$(echo $HOME)`) are expanded by the
shell when that command executes.

### 3.7 History Designators (`Alchemsh.Engine`)

Expanded on top-level lines before classification:

| Designator | Behavior |
| --- | --- |
| `!!` | Leading `!!` expands to the last history entry (plus any trailing text). |
| `!n` | Leading `!n` (`n > 0`) expands to 1-based history entry `n`. |
| `!-n` | Leading `!-n` (`n > 0`) expands to the `n`-th most recent entry (`!-1` is last). |
| `!$` | Replaced (outside single quotes) with the last token of the previous command (`OptionParser.split/1`). |
| `!*` | Replaced (outside single quotes) with all tokens after the first token of the previous command, joined with `" "`. |
| `^old^new` | Leading quick substitution: replaces the first occurrence of `old` with `new` in the previous history entry. |

Missing entries return `event not found`; failed `^old^new` returns
`substitution failed: <old>`.

---

## 4. Builtins Reference

All 31 builtin names registered in `Alchemsh.Which.builtins/0` and handled by
`Alchemsh.Builtins.dispatch/4`:

### Directory Navigation

| Builtin | Syntax | Behavior and Flags | Example |
| --- | --- | --- | --- |
| `cd` | `cd [dir \| -]` | Change directory. No args goes to `$HOME`; `-` goes to `OLDPWD`. Updates `ctx.cwd`, `ctx.oldpwd`, `PWD`, `OLDPWD`, runs `:chdir` hooks, and calls `AutoEnv.sync/1`. Status `1` on too many args or OS error. | `cd ~/src`, `cd -` |
| `pwd` | `pwd` | Print `ctx.cwd` followed by `\n`. | `pwd` |
| `pushd` | `pushd [dir]` | With `dir`: `cd` to `dir`, push previous `cwd` onto `ctx.dir_stack`, print stack via `dirs`. With no args: swap `cwd` with top of `ctx.dir_stack` (status `1` if stack empty). | `pushd /tmp`, `pushd` |
| `popd` | `popd` | Pop top of `ctx.dir_stack`, `cd` to it, and print remaining stack. Status `1` if stack is empty. | `popd` |
| `dirs` | `dirs` | Print `[ctx.cwd \| ctx.dir_stack]` separated by spaces. | `dirs` |
| `z` | `z [query...]` | Frecency directory jump powered by `Alchemsh.History.top_dirs/2` (weight `1 / sqrt(max(age_hours, 0.1))`). No args prints up to 15 top directories; with query words, `cd`s to the highest-ranked existing matching directory. Status `1` if no match. | `z alchemsh`, `z` |

### Environment, Aliases, and Abbreviations

| Builtin | Syntax | Behavior and Flags | Example |
| --- | --- | --- | --- |
| `export` | `export [NAME[=VAL] ...]` | No args prints all `ctx.env` entries sorted as `export KEY=VALUE`. With `NAME=VAL`, sets in `ctx.env` and OS env. With `NAME`, ensures `NAME` is exported (defaults to `""` if unset). | `export MIX_ENV=prod` |
| `unset` | `unset NAME [NAME ...]` | Delete each named variable from `ctx.env` and OS env. | `unset MIX_ENV` |
| `alias` | `alias [name [command...]]` | No args lists all aliases sorted (`alias name cmd` or `alias name <function>`). One arg displays that alias (status `1` if not found). Two+ args define `{:cmd, Enum.join(rest, " ")}`. | `alias ll ls -la` |
| `unalias` | `unalias name [name ...]` | Remove named aliases from `ctx.aliases`. | `unalias ll` |
| `abbr` | `abbr [name [expansion...]]` | Manage fish-style abbreviations in `ctx.abbrevs` (expanded live on Space/Enter and in `Engine.eval`). No args lists sorted; one arg shows one (status `1` if missing); two+ args set expansion. | `abbr gs git status` |
| `unabbr` | `unabbr name [name ...]` | Remove named abbreviations from `ctx.abbrevs`. | `unabbr gs` |

### Project Auto-Environment Trust (`Alchemsh.AutoEnv`)

| Builtin | Syntax | Behavior and Flags | Example |
| --- | --- | --- | --- |
| `trust` | `trust [--list \| dir]` | Record SHA-256 hashes of `.env` and `.alchemsh.exs` in `dir` (default `cwd`) into `trusted_dirs.json` and immediately apply them via `AutoEnv.sync/1`. `--list` prints all trusted canonical paths. Status `1` if not a directory or no `.env`/`.alchemsh.exs` exists. | `trust`, `trust --list` |
| `allow` | `allow [--list \| dir]` | Exact synonym for `trust`. | `allow` |
| `untrust` | `untrust [dir]` | Remove `dir` (default `cwd`) from `trusted_dirs.json` and restore prior env/aliases if `dir` is currently active. | `untrust` |
| `deny` | `deny [dir]` | Exact synonym for `untrust`. | `deny` |

### History and Job Control

| Builtin | Syntax | Behavior and Flags | Example |
| --- | --- | --- | --- |
| `history` | `history [--cwd] [--failed] [query...]` | Print 1-indexed command history. `--cwd` filters to entries recorded in the current `ctx.cwd`; `--failed` filters to entries with non-zero `status`; trailing args filter by substring match. | `history --cwd --failed git` |
| `jobs` | `jobs` | List active jobs as `[<id>]  <state>  <command>` (`:running` or `:stopped`). | `jobs` |
| `fg` | `fg [%id \| id]` | Resume a stopped or running job in the foreground (`alchemsh_exec` opcode `3`). Defaults to the most recent non-done job. Status `1` if no current job. | `fg`, `fg %1` |
| `bg` | `bg [%id \| id]` | Resume a stopped job in the background (`alchemsh_exec` opcode `4`). If already running, reports its state with status `0`. Defaults to the most recent non-done job. | `bg %1` |
| `disown` | `disown [%id \| id]` | Remove a job from `ctx.jobs` without sending a signal. Defaults to most recent non-done job. Status `1` if no current job. | `disown %1` |

### Shell Control, Introspection, and Utilities

| Builtin | Syntax | Behavior and Flags | Example |
| --- | --- | --- | --- |
| `set` | `set [key value]` | No args prints `auto_cd`, `starship`, `vi_mode`, `highlight`, `autosuggest` states. Sets `auto_cd`, `vi_mode`, `highlight`, `autosuggest`, `git_dirty` to `on\|off\|true\|false`, or `starship` to `auto\|on\|off\|true\|false`. Status `1` on invalid usage. | `set vi_mode on`, `set starship off` |
| `which` | `which name` | Report whether `name` is a shell builtin, an alias (with target), or an executable path on `$PATH`. Status `1` if missing arg or not found. | `which git` |
| `type` | `type name` | Exact synonym for `which`. | `type cd` |
| `command` | `command name [args...]` | Run `name` bypassing `ctx.aliases` (still resolves builtins and `$PATH` executables, preserving redirects). Status `1` if no args. | `command ls -la` |
| `source` | `source file` | Read `file` (expanded via `Which.expand_path/2`) and evaluate its lines in the current session via `Engine.run_source/3` (`record: false`). Status `1` if missing arg or file unreadable. | `source ./env.exs` |
| `source-sh` | `source-sh file [args...]` | Source a POSIX/Bash shell script in a subshell, diff its `env -0` and `pwd`, and apply exported variables, `$PATH` updates, unsets, and `cd` directly into the live `alchemsh` session. | `source-sh .venv/bin/activate` |
| `bind` | `bind [key [command...]]` | List custom keybindings (no args), inspect one key, or bind a key spec (`alt-g`, `ctrl-x ctrl-g`, `ctrl-x g`, `c-j`) to a shell command. After `Ctrl-X` the second key may be a control key or a plain character. For Elixir widget functions use `Alchemsh.bind/2`. | `bind alt-g git status` |
| `unbind` | `unbind key...` | Remove one or more custom keybindings. | `unbind alt-g` |
| `help` | `help [topic]` | Show categorized overview (no args) or detailed usage, options, examples, and related commands for any builtin, helper, or concept (with typo suggestions and `help <Tab>` completion). Also callable from Elixir as `help(:memo)` / `help("memo")`. | `help`, `help memo`, `help cols` |
| `exit` | `exit [code]` | Exit the shell with integer `code` (default `ctx.last_status \|\| 0`). Non-numeric arg prints error and returns status `2`. | `exit`, `exit 0` |
| `quit` | `quit [code]` | Exact synonym for `exit`. | `quit` |
| `true` | `true` | Return status `0` with no output. (Bare `true` classifies as Elixir atom; use `command true`, `true --help`, or `true && ...` for builtin.) | `true && echo ok` |
| `false` | `false` | Return status `1` with no output. (Bare `false` classifies as Elixir atom; use `command false` or `false \|\| ...` for builtin.) | `false \|\| echo fallback` |

---

## 5. Auto-Imported Helpers and Alchemsh Module API

### 5.1 Auto-Imports in Every Elixir Session

`Alchemsh.Evaluator.ensure_imports/1` automatically imports three modules into
every session's `lexical_env`:

1. `import Alchemsh.Sigils` (`~o`, `~x`, `~p`)
2. `import Alchemsh.Helpers` (all helper functions below)
3. `import IEx.Helpers, only: [h: 1, i: 1]`

If an Elixir expression mentions `"Mix."`, `Alchemsh.Evaluator` also lazily adds
the host Elixir's `mix` (and sibling `eex`) ebin paths via
`Alchemsh.Deps.ensure_mix_loaded/0`.

### 5.2 Core Data Types

- **`%Alchemsh.Result{status: 0, out: nil, argv: [], streamed: false}`**:
  - `Alchemsh.Result.ok?(result_or_status)` -> `boolean` (`status == 0`)
  - `Alchemsh.Result.lines(result)` -> `[String.t()]` (splits `out` on `\n`, drops single trailing `""`)
  - Implements `String.Chars` (`to_string/1` returns `out || ""`)
- **`Alchemsh.Error`**: exception struct with fields `[:message, status: 1]`,
  raised by `Alchemsh.capture/1` on non-zero exit when `raise_on_error: true`,
  `Alchemsh.cd/1`, `Alchemsh.deps/2`, `Alchemsh.trust/1`, `Alchemsh.SSH.stream/3`,
  and `Alchemsh.Store.pmap/3`.

### 5.3 `Alchemsh.Sigils`

| Sigil | Signature | Delegates To | Return Shape |
| --- | --- | --- | --- |
| `~o(...)` | `sigil_o(command, _mods)` | `Alchemsh.capture/1` | `String.t()` (stdout, trailing newlines stripped); raises `Alchemsh.Error` on non-zero exit if `raise_on_error: true`. |
| `~x(...)` | `sigil_x(command, _mods)` | `Alchemsh.exec/1` | `nil` (runs in foreground; writes captured output if any). |
| `~p(...)` | `sigil_p(command, _mods)` | `Alchemsh.run/1` | `%Alchemsh.Result{}`. |

### 5.4 `Alchemsh` Module API

| Function | Signature | Behavior / Options | Return Shape |
| --- | --- | --- | --- |
| `current/0` | `Alchemsh.current()` | Read current `%Alchemsh.Context{}` from process dictionary (`:alchemsh_ctx`), or create a fresh one. | `%Alchemsh.Context{}` |
| `commit/1` | `Alchemsh.commit(ctx)` | Store `%Alchemsh.Context{}` in process dictionary. | `%Alchemsh.Context{}` |
| `capture/1` | `Alchemsh.capture(command)` | Evaluate `command` with `mode: :capture, record: false, nested: true`. Strips trailing `\n+`. Raises `Alchemsh.Error` on non-zero status when `config.raise_on_error` is `true` (default). | `String.t()` |
| `exec/1` | `Alchemsh.exec(command)` | Run `command` in foreground via `run/1`; writes `result.out` to stdout if non-empty. | `nil` |
| `run/1` | `Alchemsh.run(command)` | Evaluate `command` with `mode: :foreground, record: false, nested: true`. Does not raise on non-zero exit. | `%Alchemsh.Result{}` |
| `get_env/1` | `Alchemsh.get_env(name)` | Fetch env var from `current().env` (`*PATH` vars return `[String.t()]`). | `String.t() \| [String.t()] \| nil` |
| `put_env/2` | `Alchemsh.put_env(name, value)` | Set env var in `ctx.env` and OS env; marks status touched. | `value` |
| `alias/2` | `Alchemsh.alias(name, cmd_or_fun)` | Define a command alias (`is_binary`) or 1-arity function alias (`fn %{args: [String.t()], stdin: String.t()} -> result end`). Function aliases behave like shell functions: they run against the live session, and changes they commit (`put_env/2`, `cd/1`, `alias/2`, ...) persist after they return (not if they raise). Top-level foreground calls on a terminal run under the SIGINT watch, so `Ctrl-C` interrupts them (status `130`). Return a binary to print/pipe it, a `%Alchemsh.Result{}` to set the status, or `nil` for no output. | `{:cmd, cmd} \| {:fun, fun}` |
| `unalias/1` | `Alchemsh.unalias(name)` | Delete alias `name`. | `:ok` |
| `abbr/2` | `Alchemsh.abbr(name, expansion)` | Register an interactive abbreviation. | `expansion` |
| `unabbr/1` | `Alchemsh.unabbr(name)` | Delete abbreviation `name`. | `:ok` |
| `cd/1` | `Alchemsh.cd(path)` | Change directory via `cd` builtin; raises `Alchemsh.Error` on failure. | `String.t()` (new `cwd`) |
| `prompt/1` | `Alchemsh.prompt(fun \| nil)` | Register custom header function `fn ctx -> iodata end` (disables Starship while set), or `nil` to restore default/Starship. | `:ok` |
| `rprompt/1` | `Alchemsh.rprompt(fun \| nil)` | Register custom right-prompt function `fn ctx -> iodata end`, or `nil` to restore default duration/status right prompt. | `:ok` |
| `bind/2` | `Alchemsh.bind(spec, target)` | Bind normalized key spec (`"alt-g"`, `"ctrl-x ctrl-e"`, `"c-j"`) to an editor action atom, command string, `fn buf -> new_buf end`, or `fn buf, ctx -> new_buf \| {:submit, line} \| {:ok, buf, ctx} end`. | `:ok` |
| `unbind/1` | `Alchemsh.unbind(spec)` | Remove a custom keybinding. | `:ok` |
| `config/1` | `Alchemsh.config(opts)` | Merge keyword list or map into `ctx.config` (`auto_cd`, `raise_on_error`, `highlight`, `autosuggest`, `git_dirty`, `vi_mode`, `starship`, `shell_integration`, `transient_prompt`, `rprompt`, `external_completer`, `auto_venv`). | `map()` (merged config) |
| `on_precmd/1` | `Alchemsh.on_precmd(fun)` | Append 1-arity hook `fn ctx -> ctx \| any end` run before each top-level prompt. | `:ok` |
| `on_postcmd/1` | `Alchemsh.on_postcmd(fun)` | Append 4-arity hook `fn ctx, line, status, duration_ms -> ctx \| any end` run after each command. | `:ok` |
| `on_chdir/1` | `Alchemsh.on_chdir(fun)` | Append 2-arity hook `fn ctx, old_cwd -> ctx \| any end` run after `cd`. | `:ok` |
| `on_not_found/1` | `Alchemsh.on_not_found(fun)` | Append 2-arity hook `fn cmd, ctx -> ctx \| any end` invoked on unknown command / exit 127 (alongside Damerau-Levenshtein "did you mean" hints from `Alchemsh.Suggest`). | `:ok` |
| `last_result/0` | `Alchemsh.last_result()` | Return `current().last_result`. | `%Alchemsh.Result{} \| nil` |
| `last_value/0` | `Alchemsh.last_value()` | Return `current().last_value`. | `term()` |
| `deps/2` | `Alchemsh.deps(specs, opts \\ [])` | Install and load Mix/Hex/path deps at runtime via `Alchemsh.Deps.install/2` (`:force`, `:cache_dir`, `:verbose`). Raises `Alchemsh.Error` on error. | `:ok` |
| `loaded_deps/0` | `Alchemsh.loaded_deps()` | List dependency atoms loaded in the current VM. | `[atom()]` |
| `trust/1` | `Alchemsh.trust(dir \\ nil)` | Trust `dir` (default `cwd`) for `AutoEnv`; raises `Alchemsh.Error` on failure. | `String.t()` |
| `untrust/1` | `Alchemsh.untrust(dir \\ nil)` | Untrust `dir` (default `cwd`) and restore env/aliases if active. | `String.t()` |

Additional `Alchemsh.Deps` helpers:
- `Alchemsh.Deps.clear_cache(opts \\ [])` -> `:ok | {:error, msg}` (accepts `:cache_dir`)
- `Alchemsh.Deps.cache_key(specs)` -> 64-char SHA-256 hex digest (includes Elixir version, OTP release, normalized specs, and local `:path` mtime/size fingerprints)
- `Alchemsh.Deps.default_cache_dir()` -> `$XDG_CACHE_HOME/alchemsh/deps` or `~/.cache/alchemsh/deps`
- `Alchemsh.Deps.ensure_mix_loaded()` -> `:ok | :error`

### 5.5 Auto-Imported `Alchemsh.Helpers` Reference

#### Core and Formatting Helpers

| Helper | Signature | Options / Notes | Return Shape |
| --- | --- | --- | --- |
| `v/0` | `v()` | Last evaluated Elixir value (`current().last_value`). | `term()` |
| `last_result/0` | `last_result()` | Last shell `%Alchemsh.Result{}` (`current().last_result`). | `%Alchemsh.Result{} \| nil` |
| `lines/1` | `lines(input)` | Splits `%Result{}` or binary on `"\n"` (dropping one trailing `""`); converts any `Enumerable` with `Enum.to_list/1`. | `[term()]` |
| `from_json/1` | `from_json(input)` | Decodes binary or `%Result{}` via stdlib `JSON.decode!/1`. | `term()` |
| `to_json/1` | `to_json(term)` | Encodes Elixir term to JSON binary via stdlib `JSON.encode!/1`. | `String.t()` |
| `glob/1` | `glob(pattern)` | Expands wildcard relative to `current().cwd` (or absolute) via `Path.wildcard/1`, sorted. | `[String.t()]` |
| `table/1,2` | `table(rows, opts \\ [])` | Formats `[map()]` (sorted union of keys as headers + `-+-` separator) or `[list \| tuple \| scalar]` as an aligned plain-ASCII table (`\|` column separator). Optional `:max_col` (default `:infinity`) truncates wide cells with `"..."`. Empty list returns `""`. | `String.t()` |
| `show/1,2` | `show(data, opts \\ [])` | Prints a clean plain-ASCII view (aligned table for `[map()]` / maps / nested rows, raw text for binaries, one-per-line for scalar lists, `"(empty)"` for `[]` / `%{}`) and returns `data` unchanged while suppressing duplicate REPL/CLI inspect output. `:max_col` defaults to `64` (`:infinity` disables truncation). | `data` |

#### Terse Data-Pipeline Helpers (`Alchemsh.Helpers`)

Designed for concise one-liners while staying 100% composable with `Enum`/`Stream`:

| Helper | Signature | Behavior | Return Shape |
| --- | --- | --- | --- |
| `stat/0,1` | `stat()` / `stat(path_or_glob_or_paths)` | Stats files into `%{name, type, size, mtime, mode}` maps (`mtime` formatted `"YYYY-MM-DD HH:MM:SS"`, `mode` 4-digit octal). `stat()` stats `cwd`; a string with `*`, `?`, `[`, or `{` expands via `glob/1`; a single path returns one map; an enumerable of paths (e.g. `ls \| lines \|> stat()`) stats all readable entries (falling back to `File.lstat/1` for symlinks). | `map() \| [map()]` |
| `where/2,3` | `where(enum, regex_or_fn)` / `where(enum, key, matcher)` | Filters items by regex or 1-arity predicate (2-arity), or filters maps where field `key` (string or atom lookup) matches an exact value, `%Regex{}`, or 1-arity predicate (3-arity). | `[term()]` |
| `pick/2` | `pick(rows_or_map, keys)` | Keeps only the listed `keys` (string or atom lookup) from a map or every map in a list. | `map() \| [map()]` |
| `pluck/2` | `pluck(rows, key)` | Extracts column `key` from each map into a flat list (ready for `Enum.sum/1` or `@{list}` splatting). | `[term()]` |
| `top/2,3` | `top(enum, n)` / `top(enum, n, key_or_fn)` | Sorts descending and takes `n`. Automatically sorts numeric strings (including trailing `%`, e.g. `"12.4"`, `"85%"`) numerically when all extracted values parse as numbers. | `[term()]` |
| `bottom/2,3` | `bottom(enum, n)` / `bottom(enum, n, key_or_fn)` | Ascending counterpart to `top/2,3`. | `[term()]` |
| `tally/1,2` | `tally(enum)` / `tally(enum, key)` | Counts frequencies of items (1-arity) or field `key` across maps (2-arity), sorted by `:count` descending. | `[%{value: term(), count: non_neg_integer()}]` |

#### Structured and Binary Parsers (`Alchemsh.Parsers`)

All parser helpers accept either a `binary()` or an `%Alchemsh.Result{}`.

| Helper | Signature | Options and Defaults | Return Shape |
| --- | --- | --- | --- |
| `cols/1,2` | `cols(input, opts \\ [])` | Parses headered whitespace-aligned Unix tables (`ps aux`, `df -h`, `docker ps`, `kubectl get pods`) into maps without regex. The final column absorbs remaining spaces (preserving multi-word `COMMAND` values), and two-word trailing headers like `Mounted on` merge automatically. `:headers` (`true` default, `false` for row lists, or custom `[String.t()]`), `:wide` (`true` splits on 2+ spaces for `docker ps` columns, default `false`), `:skip` (leading non-empty lines to skip, default `0`). | `[map()] \| [[String.t()]]` |
| `hexdump/2` | `hexdump(data, opts \\ [])` | `:limit` (default `512`, or `:infinity`; appends `"... (N more bytes)"` when truncated), `:width` (default `16`, positive integer). Canonical plain-ASCII hex + `\|ascii\|` output. | `String.t()` |
| `jsonl/1` | `jsonl(input)` | Splits on `\r\n` or `\n`, skips blank lines, decodes each line with `JSON.decode!/1`. | `[term()]` |
| `csv/2` | `csv(input, opts \\ [])` | RFC-4180 parser (quoted fields, embedded delimiters/newlines, `""` escapes, `\r\n`/`\n`). `:headers` (default `true`; `false` returns list of row lists), `:delimiter` (default `","`). | `[map()] \| [[String.t()]]` |
| `to_csv/2` | `to_csv(rows, opts \\ [])` | RFC-4180 CSV/TSV encoder accepting `[map()]` or `[[cell]]`. `:headers` (sorted keys by default, list, or `false`), `:delimiter` (default `","`). | `String.t()` |
| `from_toml/1` | `from_toml(input)` | Zero-dependency TOML parser supporting `[tables]`, `[[array_of_tables]]`, dotted keys, multiline/literal strings, numbers, arrays, inline tables, and comments. | `map()` |
| `to_toml/1` | `to_toml(map)` | Deterministic TOML serializer (scalars, `[section]` tables, `[[array_of_tables]]`). | `String.t()` |
| `kv/2` | `kv(input, opts \\ [])` | Parses `KEY=VALUE` and `Key: Value` lines; skips blank and `#` lines; strips matching `'...'` or `"..."` quotes. `:sep` (default `:auto` prefers `=` before `:`, or explicit string like `"="` / `":"`). | `%{String.t() => String.t()}` |
| `regex_table/2` | `regex_table(input, %Regex{})` | Matches each non-empty line. Returns `Regex.named_captures/2` maps if regex has named captures, else `Regex.run(..., capture: :all_but_first)` lists. Non-matching lines are skipped. | `[map()] \| [[String.t()]]` |

#### Auto-Format File I/O, Clipboard, and Foreign-Shell Helpers (`Alchemsh.IOFormats`, `Alchemsh.Foreign`)

| Helper | Signature | Options and Defaults | Return Shape |
| --- | --- | --- | --- |
| `open/1,2` | `open(path, opts \\ [])` | Auto-detects format by `:format` or extension (`.json`, `.jsonl`/`.ndjson`, `.csv`, `.tsv`, `.toml`, `.env`/`.ini`/`.properties`/`os-release`, raw binary fallback) and returns parsed Elixir data. | `term()` |
| `save/2,3` | `save(data, path, opts \\ [])` | Auto-encodes by `:format` or extension (`.json`, `.jsonl`, `.csv`, `.tsv`, `.toml`, `.env`, raw text) and writes to disk (`mkdir: true` creates parent dirs). | `:ok` |
| `clip/1,2` | `clip(data, opts \\ [])` | Formats `data` (binary, `[map()]` via `table/1`, map via JSON) and pipes to system clipboard (`wl-copy`, `pbcopy`, `xclip`, or `xsel`); returns `data` unchanged for mid-pipeline use. | `data` |
| `paste/0,1` | `paste(opts \\ [])` | Reads text from system clipboard (`wl-paste`, `pbpaste`, `xclip`, `xsel`). `:trim` (default `false`). | `String.t()` |
| `source_sh/1,2` | `source_sh(path, opts \\ [])` | Sources a POSIX/Bash script in a subshell, diffs `env -0` and `pwd`, and applies env/`$PATH`/`cd` changes to live session. `:shell`, `:args`, `:apply` (default `true`). | `{:ok, %{added, changed, removed, ctx}} \| {:error, String.t()}` |
| `env_from/1,2` | `env_from(command, opts \\ [])` | Evaluates a POSIX shell command (or `eval: true` for `ssh-agent -s`-style stdout) and merges its environment diff into the live session. | `{:ok, %{added, changed, removed, ctx}} \| {:error, String.t()}` |
| `activate_venv/0,1,2` | `activate_venv(dir \\ nil, opts \\ [])` | Pure-Elixir fast activation of `.venv`/`venv` (`VIRTUAL_ENV`, prepends `<venv>/bin` to `$PATH`). Automatically triggered on `cd` when `set auto_venv on`. | `{:ok, venv_path} \| {:error, String.t()}` |
| `deactivate_venv/0,1` | `deactivate_venv(opts \\ [])` | Restores `$PATH`, `VIRTUAL_ENV`, and `PYTHONHOME` from an active virtualenv. | `:ok \| {:error, String.t()}` |

#### OTP Supervised Services and File Watchers (`Alchemsh.Services`)

Backed by lazily started `Alchemsh.Services.Supervisor` (`DynamicSupervisor`,
`:one_for_one`) and `Alchemsh.Services.Registry` (`Registry`, `keys: :unique`).
Services run under `/bin/sh -c <command>` via an Erlang Port (`:stderr_to_stdout`,
`{:line, 16_384}`) and clean up descendant OS PIDs (`SIGTERM`, 20ms grace, `SIGKILL`)
on stop/restart.

| Helper | Signature | Options and Defaults | Return Shape |
| --- | --- | --- | --- |
| `supervise/3` | `supervise(name, command, opts \\ [])` | `name`: atom or binary. `:restart` (`:always \| :on_failure \| :never`, default `:on_failure`), `:backoff_ms` (default `500`), `:max_restarts` (default `10`), `:max_logs` (default `500`), `:cwd` (default `current().cwd`), `:env` (map or keyword pairs merged with `ctx.env`; `nil` value deletes key). | `{:ok, pid} \| {:error, reason}` |
| `stop_service/1` | `stop_service(name)` | Cleanly terminates supervised service and descendant processes. | `:ok \| {:error, :not_found}` |
| `restart_service/1` | `restart_service(name)` | Kills current port, resets `restarts` counter to `0`, and respawns. | `:ok \| {:error, :not_found}` |
| `logs/2` | `logs(name, opts \\ [])` | Returns buffered stdout/stderr for a service or watcher joined by `"\n"`. `:tail` (default `50`, or `:all`). | `String.t() \| {:error, :not_found}` |
| `services/0` | `services()` | Lists all services sorted by name, ready for `table/1`. Status is `:running`, `:restarting`, `:stopped`, or `:crashed`. | `[%{name, status, restarts, os_pid, command}]` |
| `on_change/2,3,4` | `on_change(glob, action)` / `on_change(glob, action, opts)` / `on_change(name, glob, action, opts \\ [])` | Polls `Path.wildcard/1` mtime+size snapshots. `action` is a shell command string, 0-arity fn, or 1-arity fn receiving sorted changed file paths. `:interval_ms` (default `500`, min `10`), `:max_logs` (default `500`), `:cwd`, `:env`. | `{:ok, pid} \| {:error, reason}` |
| `stop_watcher/1` | `stop_watcher(name)` | Stop and remove file watcher. | `:ok \| {:error, :not_found}` |
| `watchers/0` | `watchers()` | Lists active file watchers sorted by name, ready for `table/1`. | `[%{name, glob, runs, status}]` |

Also available: `Alchemsh.Services.stop_all/0` terminates all active services and
watchers.

#### Distributed BEAM Clustering and RPC (`Alchemsh.Cluster`)

Automatically starts local distribution (`:net_kernel.start/2`) on first
`attach/2`, inferring `:longnames` when the host part after `@` contains `.`
(local name `alchemsh_<os_pid>@127.0.0.1`) and `:shortnames` otherwise
(`alchemsh_<os_pid>`). Returns `{:error, :epmd_not_running}` cleanly if `epmd`
is unavailable.

| Helper | Signature | Options and Defaults | Return Shape |
| --- | --- | --- | --- |
| `attach/2` | `attach(target, opts \\ [])` | `target`: atom or string node name. `:cookie` (atom or string, sets local cookie and per-node cookie for `target`), `:name` (custom local node name). | `{:ok, node_atom} \| {:error, reason}` |
| `detach/1` | `detach(target)` | Disconnects via `Node.disconnect/1`. | `:ok \| {:error, :not_connected}` |
| `nodes/0` | `nodes()` | Local node followed by all connected peers (`[node() \| Node.list()]`). | `[node()]` |
| `rpc/5` | `rpc(target, mod, fun, args \\ [], timeout \\ 15_000)` | Calls `:rpc.call/5`, converting `{:badrpc, reason}` into `{:error, reason}`. | `{:ok, value} \| {:error, reason}` |
| `multicall/4` | `multicall(mod, fun, args \\ [], opts \\ [])` | Parallel `rpc` across nodes via `Task.async_stream/3`. `:nodes` (default `nodes()`), `:timeout` (default `15_000`). Ready for `table/1`. | `[%{node, ok, result}]` |
| `remote_eval/3` | `remote_eval(target, code, opts \\ [])` | Evaluates Elixir source string on `target` via `Code.eval_string/1`. `:timeout` (default `15_000`). | `{:ok, value} \| {:error, reason}` |
| `node_info/1` | `node_info(target \\ node())` | Collects runtime metrics for local or remote node, ready for `table/1`. | `%{node, memory_mb, processes, schedulers, run_queue, uptime_s, otp}` (adds `:error` with `nil` metrics on RPC failure) |

#### ETS Store, Memoization, Concurrency, Retries, and Hot-Reload (`Alchemsh.Store`)

| Helper | Signature | Options and Defaults | Return Shape |
| --- | --- | --- | --- |
| `stash/2` | `stash(key, value)` | Insert `{{:stash, key}, value}` into session ETS table `:alchemsh_store`. | `value` |
| `fetch/2` | `fetch(key, default \\ nil)` | Lookup stashed `key`, or `default`. | `term()` |
| `unstash/1` | `unstash(key)` | Delete stashed `key`. | `:ok` |
| `stashed/0` | `stashed()` | List all stashed items sorted by key, ready for `table/1`. | `[%{key, type, preview}]` |
| `memo/2,3` | `memo(key, fun)` / `memo(key, opts, fun)` | Cache 0-arity `fun.()` in ETS with monotonic-time expiry. `:ttl` in ms or `:infinity` (default `300_000`), `:force` (default `false`). | `term()` |
| `unmemo/1` | `unmemo(key)` | Evict a single memoized key. | `:ok` |
| `clear_memo/0` | `clear_memo()` | Delete all memoized entries while preserving stashed entries. | `:ok` |
| `pmap/3` | `pmap(enum, fun, opts \\ [])` | Concurrent map via `Task.async_stream/3`. `:concurrency` (default `System.schedulers_online() * 2`), `:timeout` (default `30_000`), `:ordered` (default `true`), `:on_error` (`:raise` default, or `:tuple` returning `{:error, reason}`). | `[term()]` |
| `retry/2,3` | `retry(attempts, fun)` / `retry(attempts, opts, fun)` | Retries 0-arity `fun.()` up to `attempts` (`>= 1`) times on raised exception, `{:error, _}`, or `%Alchemsh.Result{status: s}` where `s != 0`. `:backoff` (initial ms, default `250`), `:factor` (multiplier, default `2`), `:jitter` (boolean, default `false`; multiplies delay by `0.5..1.0`). | `term()` (last result or re-raises last exception) |
| `reload/1` | `reload(opts \\ [])` | Compiles and hot-reloads `**/*.ex` with `:ignore_module_conflict` enabled. `:dir` (default `~/.config/alchemsh/lib`). | `{:ok, [module()]} \| {:error, String.t()}` |

Also available: `Alchemsh.Store.clear_all/0` and `Alchemsh.Store.lib_dir/1`.

#### Multi-Host SSH Helpers (`Alchemsh.SSH`)

Shared options for `ssh_run/3`, `ssh_stream/3`, and `ssh_map/3`:
- `:multiplex` (default `true`): enables `ControlMaster=auto`, `ControlPersist=<persist>`, `ControlPath=<cache_dir>/cm-%C`, `BatchMode=yes` (ensuring directory mode `0o700`).
- `:persist` (default `60`): `ControlPersist` seconds.
- `:cache_dir` (default `~/.cache/alchemsh/ssh`): directory for ControlMaster sockets.
- `:port` (`-p`), `:user` (`-l`), `:identity` (`-i`), `:ssh_opts` / `:extra_opts` (list of raw flags).
- `:ssh` (override `ssh` executable path), `:ctx` (override session context).

| Helper | Signature | Additional Options | Return Shape |
| --- | --- | --- | --- |
| `ssh_run/3` | `ssh_run(host, command, opts \\ [])` | `:stderr_to_stdout` (default `false`). `command` may be a binary or list of args. | `%Alchemsh.Result{}` (`status: 127` if `ssh` missing) |
| `ssh_stream/3` | `ssh_stream(host, command, opts \\ [])` | Streams stdout lines lazily via `Alchemsh.Stream.lines/4`. Raises `Alchemsh.Error` (`status: 127`) if `ssh` missing. | `Enumerable.t()` (stream of `String.t()`) |
| `ssh_map/3` | `ssh_map(hosts, command, opts \\ [])` | `:max_concurrency` (default `8`), `:timeout` (default `30_000`, timed-out hosts get `status: 124, out: "timeout"`). Preserves host order; ready for `table/1`. | `[%{host, status, out}]` |

---

## 6. Line Editor, Keybindings, and Tab Completion

### 6.1 Architecture and Terminal Protocols (`Alchemsh.Keys`, `Alchemsh.Reader`, `Alchemsh.Editor`)

- **Raw input transport**: When `ALCHEMSH_SERVER` is active, `Reader` opens an
  `alchemsh_exec` opcode `11` stream that reads `/dev/tty` in up to 4096-byte
  chunks and pushes live `SIGWINCH` resize packets with zero forks. Without the
  helper, `Reader` falls back to `stty` (or opcodes `5..7`) and 1-byte `:file.read/2`
  on `/dev/tty`. Non-TTY stdin falls back to cooked `IO.gets/1`.
- **Escape disambiguation**: Bare `"\e"` returns `:more` in `Keys.decode/1` and
  flushes as `:escape` after a **40 ms** timeout in `Reader.stream_loop/6`.
- **Supported encodings**:
  - Legacy control bytes (`0x01`..`0x1F`, `0x7F`)
  - VT/xterm CSI (`\e[...`, bounded to 32 bytes; unknown complete sequences decode to `:ignore` so the editor never stalls)
  - SS3 (`\eOA`..`\eOF`, unknown `\eO<ch>` -> `:ignore`)
  - Alt/Meta (`\e<ch>`)
  - **Kitty keyboard protocol / CSI-u**: `\e[<code>;<mod>u` and `\e[<code>u`
  - **xterm `modifyOtherKeys`**: `\e[27;<mod>;<code>~`
  - **Bracketed paste**: enabled on read (`\e[?2004h`), disabled on exit (`\e[?2004l`); `\e[200~`..`\e[201~` sets `pasting: true`, converting Enter to literal `"\n"` and suppressing live abbreviation expansion.
  - Multi-byte UTF-8 characters (2-, 3-, and 4-byte sequences; partial sequences wait via `:more`).
- **Live highlighting (`Alchemsh.Highlight`)**: Colors shell commands green (valid
  builtin/alias/abbrev/executable/auto_cd) or red (unknown), flags/vars/splices
  cyan, strings yellow, operators/redirects magenta, comments faint; Elixir
  keywords magenta, modules blue, atoms/splices cyan, strings yellow.
- **Autosuggestions**: Faint ghost suffix from the most recent single-line
  history entry matching the current single-line buffer prefix when cursor is at
  end of line.

### 6.2 Emacs Mode Keybindings (Default, and Vi Insert Mode)

| Keys | CSI / Alt / CSI-u Forms | Action |
| --- | --- | --- |
| `Enter` | `\r`, `\n`, `\r\n`, `\e[13u` | Submit buffer (expands leading abbreviation first; inserts `\n` during bracketed paste) |
| `Alt-Enter`, `Shift-Enter` | `\e\r`, `\e\n`, `\e\r\n`, `\e[13;2u`, `\e[13;3u`, `modifyOtherKeys` | Insert literal newline (`\n`) for multiline editing |
| `Ctrl-A`, `Home` | `0x01`, `\e[H`, `\eOH`, `\e[1~`, `\e[7~` | Move to start of current line (press again on multiline buffer to jump to index `0`) |
| `Ctrl-E`, `End` | `0x05`, `\e[F`, `\eOF`, `\e[4~`, `\e[8~` | Move to end of current line (on single-line buffer at end, accepts full autosuggestion) |
| `Ctrl-B`, `Left` | `0x02`, `\e[D`, `\eOD` | Move cursor left 1 character |
| `Ctrl-F`, `Right` | `0x06`, `\e[C`, `\eOC` | Move cursor right 1 character (at end of buffer, accepts full autosuggestion) |
| `Alt-B`, `Ctrl-Left`, `Alt-Left` | `\eb`, `\eB`, `\e[1;5D`, `\e[1;3D`, `\e[5D` | Move cursor backward one word |
| `Alt-F`, `Ctrl-Right`, `Alt-Right` | `\ef`, `\eF`, `\e[1;5C`, `\e[1;3C`, `\e[5C` | Move cursor forward one word (at end of buffer, accepts next word of autosuggestion) |
| `Ctrl-P`, `Up` | `0x10`, `\e[A`, `\eOA` | Move up a line in multiline buffer, or prefix-filtered / previous history entry at top line |
| `Ctrl-N`, `Down` | `0x0E`, `\e[B`, `\eOB` | Move down a line in multiline buffer, or prefix-filtered / next history entry / restore draft at bottom line |
| `Backspace`, `Ctrl-H` | `0x7F`, `0x08` | Delete character before cursor |
| `Delete` | `\e[3~` | Delete character under cursor |
| `Ctrl-D` | `0x04` | Exit shell (`:eof`) on empty buffer; otherwise delete character under cursor |
| `Ctrl-K` | `0x0B` | Kill from cursor to end of buffer (pushes to kill ring) |
| `Ctrl-U` | `0x15` | Kill from start of buffer to cursor (pushes to kill ring) |
| `Ctrl-W`, `Alt-Backspace` | `0x17`, `\e\x7f`, `\e\x08` | Kill word backward (pushes to kill ring) |
| `Alt-D`, `Ctrl-Delete` | `\ed`, `\eD`, `\e[3;5~` | Kill word forward (pushes to kill ring) |
| `Ctrl-Y` | `0x19` | Yank most recent killed text from kill ring at cursor |
| `Ctrl-_` | `0x1F` | Undo last buffer edit (50-entry snapshot stack) |
| `Alt-.` | `\e.` | Insert last argument from previous command; press again to cycle older history |
| `Ctrl-X Ctrl-E`, `Alt-E` | `0x18 0x05`, `\ee`, `\eE` | Open current buffer in `$VISUAL` / `$EDITOR` / `vi` and reload edited content on exit |
| `Ctrl-T` | `0x14` | Open fuzzy file picker (inserts selected path at cursor) |
| `Ctrl-L` | `0x0C` | Clear screen (`\e[2J\e[H`), refresh terminal width, reprint header and prompt |
| `Ctrl-C` | `0x03` | Abort current line (`^C`, sets `last_status: 130`) |
| `Ctrl-R` | `0x12` | Open fuzzy history picker (`Ctrl-O` toggles cwd filter, `Ctrl-S` toggles status==0 filter, supports `*` wildcards) |
| `Alt-C` | `\ec`, `\eC` | Open fuzzy directory picker |
| `Tab` | `0x09` | Context-aware completion / open interactive completion menu |
| `Space` | `" "` | Insert space (expands leading abbreviation first when cursor is at end of single-word buffer and not pasting) |

### 6.3 Vi Mode Keybindings (`set vi_mode on` / `config(vi_mode: true)`)

When `vi_mode` is enabled, editing starts in `:insert` mode. Pressing `Esc`
enters `:normal` mode, prefixes the prompt with `[N] `, and moves the cursor left
by 1 (clamped to `0`).

**Vi Insert Mode**: All Emacs bindings in Section 6.2 remain active, plus `Esc`
switches to Normal mode.

**Vi Normal Mode**:

| Key | Action |
| --- | --- |
| `i` | Enter Insert mode at cursor |
| `I` | Move to start of line (`:home`) and enter Insert mode |
| `a` | Move right 1 (clamped to buffer length) and enter Insert mode |
| `A` | Move to end of buffer and enter Insert mode |
| `h`, `Left` | Move left 1 character |
| `l`, `Right` | Move right 1 character (clamped to last character) |
| `k`, `Up` | Previous line / history up (stays in Normal mode) |
| `j`, `Down` | Next line / history down (stays in Normal mode) |
| `w` | Move forward one word (stays in Normal mode) |
| `b` | Move backward one word (stays in Normal mode) |
| `0`, `Home` | Move to start of line (stays in Normal mode) |
| `$` | Move to last character of buffer |
| `End` | Move to end of line / buffer (stays in Normal mode) |
| `x` | Delete character under cursor |
| `D` | Kill to end of buffer (stays in Normal mode) |
| `C` | Kill to end of buffer and enter Insert mode |
| `dd` | Clear entire buffer (stays in Normal mode) |
| `dw` | Kill word forward (stays in Normal mode) |
| `cc` | Clear entire buffer and enter Insert mode |
| `cw` | Kill word forward and enter Insert mode |
| `Enter` | Submit buffer |
| `Ctrl-R` | Open fuzzy history picker |
| `Ctrl-C` | Clear buffer, return to Insert mode, abort line |
| `Ctrl-D` | EOF on empty buffer, else delete char under cursor |

Any unrecognized key pressed while `d` or `c` is pending cancels the pending
operator without modifying the buffer.

### 6.4 Interactive Picker and Menu Keybindings

#### `Ctrl-R` Fuzzy History Picker

Prompt: `(history-search [all|cwd|no match]) '<query>': ` showing up to 8
matches ranked by `Editor.fuzzy_score/2` (multi-term whitespace-separated query;
prefix match `1200 - len` > substring match `1000 - len` > subsequence match with
consecutive-run bonus `+15` vs `+5`, tie-broken by recency).

| Key | Action |
| --- | --- |
| Printable text | Append to fuzzy query and re-rank |
| `Backspace` | Delete last character from query |
| `Ctrl-R`, `Down` | Select next match (wraps around) |
| `Up` | Select previous match (wraps around) |
| `Ctrl-O` | Toggle scope between `[all]` and `[cwd]` (current directory entries only) |
| `Enter` | Execute selected history command immediately |
| `Tab`, `Right` | Load selected command into the line editor without executing |
| `Esc`, `Ctrl-G`, `Ctrl-D` | Cancel picker and restore original buffer/cursor |
| `Ctrl-C` | Clear buffer and exit picker |
| Any other action | Close picker and apply that action to the editor |

#### `Alt-C` Fuzzy Directory Picker

Prompt: `(dir-picker) '<query>': ` searching a deduplicated pool of frecency
directories (`History.top_dirs/2`) followed by sorted non-hidden subdirectories
of `ctx.cwd` (up to 8 matches shown).

| Key | Action |
| --- | --- |
| Printable text / `Backspace` | Filter directory pool with `fuzzy_score/2` |
| `Down`, `Ctrl-R` / `Up` | Next / previous directory |
| `Enter` | Submit `cd <shell-quoted dir>` immediately (restores saved buffer if no match) |
| `Tab`, `Right` | Insert `cd <shell-quoted dir>` into editor buffer without submitting |
| `Esc`, `Ctrl-G`, `Ctrl-D` | Cancel picker and restore saved buffer/cursor |
| `Ctrl-C` | Clear buffer and exit picker |

#### Interactive Tab Completion Menu

When `Tab` yields multiple matches, the editor inserts their longest common
prefix (if longer than the current token) and displays a multi-column grid of up
to 40 items (appending `... (N more)` if truncated).

| Key | Action |
| --- | --- |
| `Tab`, `Right`, `Down` | Select next item (wraps around) and preview in buffer |
| `Shift-Tab` (`\e[Z`), `Left`, `Up` | Select previous item (wraps around) and preview in buffer |
| `Enter` | Accept current item and close menu (remains in editor; does not submit yet) |
| `Esc`, `Ctrl-G` | Cancel menu and restore `orig_buffer` and `orig_cursor` |
| `Ctrl-C` | Clear buffer and close menu |
| Any other key | Close menu (keeping current preview) and handle that key normally |

### 6.5 Context-Aware Tab Completers (`Alchemsh.Complete`)

`Complete.candidates(buffer, cursor, ctx)` merges shell and Elixir candidates,
filters by current token prefix, deduplicates, and sorts:

| Context | Trigger Condition | Candidates Produced |
| --- | --- | --- |
| Environment variables | Token starts with `$` or `${` | Matching keys from `ctx.env` formatted as `$NAME` or `${NAME}` |
| Command position | Prefix is empty, ends with `\|`, `&&`, `\|\|`, `;`, `$(`, or equals `sudo`, `command`, `which`, `type` | Builtins + `ctx.aliases` + `ctx.abbrevs` + `$PATH` non-dotfile entries (when token non-empty; `$PATH` listing cached 5 seconds) |
| CLI flags (`--help`) | Argument token starts with `-` | Executes `<exe> --help` with a 250 ms timeout, extracts `--long-flag` and `-f` tokens, cached per executable for 60 seconds |
| `cd`, `pushd` | Argument to `cd` or `pushd` | Directories only (with trailing `/`), tilde-aware, skipping dotfiles unless typed |
| `git` | 1st arg to `git` | 31 built-in subcommands (`add`, `bisect`, `blame`, `branch`, `checkout`, `cherry-pick`, `clean`, `clone`, `commit`, `config`, `diff`, `fetch`, `grep`, `init`, `log`, `merge`, `mv`, `pull`, `push`, `rebase`, `remote`, `reset`, `restore`, `revert`, `rm`, `show`, `stash`, `status`, `switch`, `tag`, `worktree`) |
| `git <branch-cmd>` | 2nd+ arg to `checkout`, `switch`, `merge`, `rebase`, `branch`, `diff`, `log`, `push`, `pull`, `show`, `cherry-pick` | Local `refs/heads`, `refs/tags`, and `packed-refs` (supports `.git` file worktrees) + files |
| `mix` | 1st arg to `mix` | 25 built-in tasks (`app.start`, `clean`, `compile`, `credo`, `deps.*`, `dialyzer`, `do`, `docs`, `ecto.*`, `escript.*`, `format`, `help`, `hex.*`, `new`, `phx.*`, `release`, `run`, `test`) + local `lib/mix/tasks/*.ex` |
| `ssh`, `scp` | 1st arg to `ssh` or `scp` | `Host` entries parsed from `~/.ssh/config` (excluding patterns containing `*`, `?`, `!`) + files |
| `fg`, `bg`, `disown` | Argument to job-control builtin | `%<id>` for each job in `ctx.jobs` |
| `kill` | Argument to `kill` | `%<id>` for active jobs + up to 40 numeric PIDs from `/proc` |
| `unalias`, `unabbr`, `unset` | Argument to builtin | Keys of `ctx.aliases`, `ctx.abbrevs`, or `ctx.env` respectively |
| `z` | Argument to `z` | Frecency-ranked directories from `Alchemsh.History.top_dirs(ctx, token)` |
| General arguments | Any other command argument | Files and directories (directories get trailing `/`; hidden entries shown only when basename prefix is non-empty) |
| Elixir modules | `Code.Fragment.cursor_context/1` -> `{:alias, name}` | Loaded module names from `:code.all_loaded/0` |
| Elixir bindings | `{:local_or_var, name}` | Variable names in `ctx.binding` |
| Elixir module functions | `{:dot, {:alias, mod}, name}` | Exported functions from `mod.__info__(:functions)` |
| Elixir map keys | `{:dot, {:var, var}, name}` | Atom keys of bound map variable `var` (excluding `:__struct__`) |

---

## 7. Configuration, Startup Order, and File Locations

### 7.1 Startup Load Sequence

When `alchemsh` starts (unless `--no-rc` is passed):

1. **Session context initialization** (`Alchemsh.Context.new/1`):
   Copies OS environment (splitting `PATH` and `*PATH` vars into lists) and sets
   `cwd`, `oldpwd`, default `config`, and fresh Elixir `lexical_env`.
2. **RC load (`Alchemsh.REPL.load_rc/1`)** (runs for interactive REPL, `-c`,
   script files, and piped stdin unless `--no-rc`):
   1. **Personal library modules**: If `$XDG_CONFIG_HOME/alchemsh/lib` exists,
      compiles and loads all `**/*.ex` files in sorted order via
      `Alchemsh.Store.reload/1`.
   2. **Init script**: Evaluates `$XDG_CONFIG_HOME/alchemsh/init.exs` as Elixir
      if present; otherwise falls back to legacy `~/.alchemsh.exs`. (Only one
      init file is loaded; `init.exs` takes precedence.)
   3. **Plugins**: Evaluates all `*.exs` files in
      `$XDG_CONFIG_HOME/alchemsh/plugins/` in ascending alphabetical order.
3. **Interactive REPL initialization (`Alchemsh.REPL.start/2`)**:
   1. Sets `Process.flag(:trap_exit, true)`.
   2. Loads up to 2,000 history entries from `~/.alchemsh_history.jsonl` (falling
      back to legacy line-based `~/.alchemsh_history`).
   3. Runs `Alchemsh.AutoEnv.sync(ctx)` to apply trusted project `.env` and
      `.alchemsh.exs` files for the starting directory (walking upward and
      stopping at `$HOME` or `/`).

### 7.2 Configuration Keys (`Alchemsh.config/1`)

Defaults defined in `Alchemsh.Context`:

| Key | Type | Default | `set` Builtin Equivalent | Purpose |
| --- | --- | --- | --- | --- |
| `:auto_cd` | `boolean` | `true` | `set auto_cd on\|off` | Typing an existing directory path runs `cd <dir>` (unless shadowed by a bound Elixir variable). |
| `:raise_on_error` | `boolean` | `true` | *(Elixir API only)* | When `true`, `Alchemsh.capture/1` (`$(...)`, `~o(...)`) raises `Alchemsh.Error` on non-zero exit. |
| `:highlight` | `boolean` | `true` | `set highlight on\|off` | Live ANSI syntax highlighting in the interactive line editor. |
| `:autosuggest` | `boolean` | `true` | `set autosuggest on\|off` | Faint fish-style history autosuggestions in the line editor. |
| `:git_dirty` | `boolean` | `true` | `set git_dirty on\|off` | Run async `git status --porcelain --untracked-files=no` (60 ms timeout) to append `*` to branch in built-in prompt. |
| `:vi_mode` | `boolean` | `false` | `set vi_mode on\|off` | Enable Vi normal/insert modal editing in the line editor. |
| `:starship` | `:auto \| boolean` | `:auto` | `set starship auto\|on\|off` | `:auto` or `true` uses `starship prompt` when `starship` is on `$PATH`; `false` forces the built-in prompt. |

### 7.3 Lifecycle Hooks

Registered via `Alchemsh.on_precmd/1`, `Alchemsh.on_postcmd/1`, and
`Alchemsh.on_chdir/1`. Hooks run in registration order. If a hook returns a
`%Alchemsh.Context{}` struct, that updated context replaces the current one;
any other return value or raised exception leaves `ctx` unchanged.

| Hook | Registration | Signature | When Invoked |
| --- | --- | --- | --- |
| `:precmd` | `Alchemsh.on_precmd/1` | `fn ctx -> ctx \| any end` | Before rendering each top-level prompt (not continuation prompts). |
| `:postcmd` | `Alchemsh.on_postcmd/1` | `fn ctx, line, status, duration_ms -> ctx \| any end` | After each evaluated command completes, errors, or is interrupted (`status: 130`). |
| `:chdir` | `Alchemsh.on_chdir/1` | `fn ctx, old_cwd -> ctx \| any end` | Inside `cd` after `File.cd/1` succeeds and `PWD`/`OLDPWD` are updated (before `AutoEnv.sync/1`). |

### 7.4 Prompts and Starship Integration (`Alchemsh.Prompt`)

- **Custom prompt**: `Alchemsh.prompt(fn ctx -> string end)` replaces the header
  line and disables Starship. `Alchemsh.prompt(nil)` reverts to automatic
  Starship / built-in fallback.
- **Built-in fallback prompt**:
  - Header: `user@host cwd (branch*) jobs:N 1.2s [status]` (colorized on TTY:
    cyan `user@host`, blue `cwd`, magenta git branch, yellow job count, faint
    duration when `>= 1000 ms`, red non-zero exit status).
  - Prompt mark: `> ` (colored green when live-classified as `:shell`, cyan for
    `:elixir`). Continuation prompt: `... `.
  - Git branch is read directly from `.git/HEAD` (including worktree `gitdir:`
    files); dirty indicator `*` uses a 60 ms async timeout.
- **Starship integration**: Active when `ctx.prompt_fn == nil`,
  `config.starship in [:auto, true]`, `ALCHEMSH_STARSHIP` is not in
  `["0", "false", "off"]`, `TERM != "dumb"`, `stdout_tty?/0` is `true`, and
  `starship` is found in `$PATH`.
  - Invoked with `STARSHIP_SHELL=ion`, `PWD=<cwd>`, 500 ms timeout, and flags:
    - `--status=<last_status>`
    - `--cmd-duration=<last_duration_ms>`
    - `--jobs=<job_count>`
    - `--terminal-width=<cols>`
    - `--path=<cwd>`
    - `--logical-path=<cwd>`
    - `--keymap=<keymap>` (defaults to `"viins"`)
  - Multiline output is split on the final `\n`: lines above print as a static
    header, and the final line is managed live by `Reader` (using ANSI-stripped
    `Prompt.visible_width/1` for exact cursor geometry).
  - Continuation prompt is fetched once via `starship prompt --continuation` and
    cached in the process dictionary (`:alchemsh_starship_cont`).

### 7.5 File Locations Summary

| Path | Managed By | Purpose |
| --- | --- | --- |
| `~/.config/alchemsh/init.exs` | `REPL` (user-authored) | Primary startup Elixir script (honors `$XDG_CONFIG_HOME`). |
| `~/.config/alchemsh/plugins/*.exs` | `REPL` (user-authored) | Additional startup scripts loaded in sorted order. |
| `~/.config/alchemsh/lib/**/*.ex` | `Store` / `REPL` | Personal Elixir modules compiled on startup and hot-reloaded via `reload/0`. |
| `~/.config/alchemsh/trusted_dirs.json` | `AutoEnv` | JSON map of canonical project dirs -> `%{"env_sha", "exs_sha", "trusted_at"}`. |
| `~/.alchemsh.exs` | `REPL` (legacy) | Fallback startup script loaded only if `~/.config/alchemsh/init.exs` does not exist. |
| `~/.alchemsh_history.jsonl` | `History` | Append-only JSONL history (`{"ts", "cwd", "cmd", "status", "ms"}`), last 2,000 loaded. Override with `ALCHEMSH_HISTFILE`. |
| `~/.alchemsh_history` | `History` (legacy) | Legacy escaped line-based history read if `.jsonl` does not exist. |
| `~/.cache/alchemsh/deps/<sha256>/` | `Deps` | Content-addressed `Mix.install` cache (`install/` + `manifest.json`; honors `$XDG_CACHE_HOME`). |
| `~/.cache/alchemsh/ssh/cm-%C` | `SSH` | OpenSSH ControlMaster multiplexing sockets (directory mode `0o700`). |
| `~/.cache/alchemsh/<version>-<hash>/` | `SSH` (remote host) | Bootstrapped portable `alchemsh` installation on remote SSH targets. |
| `~/.cache/alchemsh/alchemsh_exec` | `bin/alchemsh` | Auto-compiled C helper fallback if `priv/alchemsh_exec` is missing. |
| `/tmp/alchemsh-<pid>.sock` | `alchemsh_exec` | Per-session Unix domain socket (unlinked on exit). |
| `/tmp/alchemsh-{hs,hd,stdin}-<id>` | `Executor` | Ephemeral temporary files for here-strings, heredocs, and piped stdin fallback (removed after non-background command finishes). |
| `<project>/.env`, `<project>/.alchemsh.exs` | `AutoEnv` | Project-local env/script files; never loaded until explicitly trusted via `trust`. |

---

## 8. System Architecture and `alchemsh_exec` Protocol

### 8.1 Why `alchemsh_exec` Is the Parent Session Process

Erlang ports call `setsid()` when spawning OS executables, which detaches any
port-spawned helper from the user's controlling terminal (`/dev/tty`). A detached
process cannot call `tcsetpgrp(2)` to hand foreground terminal control to child
process groups or recover it after `Ctrl-Z` (`SIGTSTP`).

`alchemsh` solves this by inverting the process tree:

```text
terminal session (controlling tty = /dev/tty)
  |
  +-- alchemsh_exec --shell priv/alchemsh.escript [args]   (session process, owns /dev/tty)
        |-- Unix domain socket: /tmp/alchemsh-<pid>.sock
        |-- Child 1: BEAM (priv/alchemsh.escript, ALCHEMSH_SERVER=/tmp/alchemsh-<pid>.sock)
        |-- Child 2..N: foreground/background jobs and pipeline stages (direct children)
```

Key properties of `c_src/alchemsh_exec.c`:
- **Signal handling**: Ignores `SIGINT`, `SIGQUIT`, `SIGTSTP`, `SIGTTIN`,
  `SIGTTOU`, and `SIGPIPE` in the session process; uses non-blocking self-pipes
  for `SIGCHLD`, `SIGWINCH`, and (only during opcode `12`) `SIGINT`, multiplexed
  inside a single `poll(2)` loop.
- **Direct child ownership**: Every job and every stage of a native pipeline is
  a direct child of `alchemsh_exec` (never hidden behind a short-lived worker).
  Capacity limits: `MAX_JOBS = 256`, `MAX_STAGES = 32`, `MAX_REDIRS = 32`, max
  `argv` per stage = `65536`.
- **Job control & `Ctrl-Z`**: When `waitpid(-1, &status, WNOHANG | WUNTRACED)`
  observes all alive stages of a job stopped (`WIFSTOPPED`), `alchemsh_exec`
  restores terminal ownership (`tcsetpgrp(tty_fd, shell_pgrp)`), sends status
  `148` (`128 + 20`) on the job's socket, and keeps the job in `jobs[]` so
  opcodes `3`/`4` (`fg`/`bg`) can later resume it via `kill(-pgid, SIGCONT)`.
- **Zero-fork interactive operations**: Termios get/raw/restore (`5..7`),
  `TIOCGWINSZ` (`10`), raw tty input + live `SIGWINCH` streaming (`11`), and
  `SIGINT` watching (`12`) all execute inline inside `alchemsh_exec` without
  forking.

### 8.2 Wire Framing and Complete Opcode Table (`1..14`)

All socket messages use Erlang `:gen_tcp` `{:packet, 4}` framing: a 4-byte
big-endian unsigned length prefix followed by payload bytes (maximum request
length: 8 MiB; request read timeout: 2 seconds).

Field encoding helpers:
- `u8`: 1 byte
- `u32` / `i32`: 4-byte big-endian unsigned / signed integer
- `str`: `u32 len` followed by `len` raw bytes
- `strv`: `u32 count` followed by `count` `str` values
- `env`: `u32 count` followed by `count` pairs of `(str key, str value)`

| Opcode | Name | Request Payload (after `u8 opcode`) | Reply Packet(s) | Fork? | Notes |
| --- | --- | --- | --- | --- | --- |
| `1` | Run foreground script | `i32 0`, `str cwd`, `str shell`, `str script`, `env` | 1st: `i32 pid` (`-1` on error); 2nd (on stop/exit): `i32 status` (`148` if stopped) | Yes | Forks `shell -c script` in new pgrp, grants fg tty. |
| `2` | Run background script | Same as opcode `1` | 1st: `i32 pid`; 2nd (later, async): `i32 status` | Yes | Same as `1` without `tcsetpgrp`. |
| `3` | Adopt job foreground (`fg`) | `i32 pgid`, `str cwd`, `str shell`, `str ""`, `env` | 1st: `i32 pgid` (`-1` if not found); 2nd (on stop/exit): `i32 status` | No | Calls `tcsetpgrp`, sends `SIGCONT` if stopped, binds new conn. |
| `4` | Adopt job background (`bg`) | Same as opcode `3` | 1st: `i32 pgid` (`-1` if not found); 2nd (later): `i32 status` | No | Sends `SIGCONT` if stopped without taking tty. |
| `5` | Get `/dev/tty` termios | `i32 0`, `str cwd`, `str shell`, `str ""` | Raw `struct termios` bytes (or `i32 1` on error) | No | Calls `tcgetattr(tty_fd, &modes)`. |
| `6` | Set `/dev/tty` raw mode | Same as opcode `5` | `i32 0` on success, `i32 1` on error | No | Disables canonical/echo/isig/icrnl/ixon, sets `CS8`, `OPOST\|ONLCR`, `VMIN=1, VTIME=0`. |
| `7` | Restore `/dev/tty` termios | `i32 0`, `str cwd`, `str shell`, `str raw_termios_bytes` | `i32 0` on success, `i32 1` on error | No | Requires `byte_size == sizeof(struct termios)`. |
| `8` | Direct `execve` foreground | `i32 0`, `str cwd`, `str exe`, `str ""`, `strv argv`, `env` | 1st: `i32 pid`; 2nd: `i32 status` | Yes | Direct `execve(exe, argv, envp)` without `/bin/sh`. |
| `9` | Direct `execve` background | Same as opcode `8` | 1st: `i32 pid`; 2nd (later): `i32 status` | Yes | Background direct `execve`. |
| `10` | Get window size | *(none)* | `u32 rows`, `u32 cols` (fallback `24`, `80`) | No | Queries `ioctl(tty_fd, TIOCGWINSZ)`. Avoids hanging `:io.columns/0`. |
| `11` | Raw tty input + `SIGWINCH` stream | *(none)* | Stream of event packets (see below) | No | Saves termios, enters raw mode, emits initial resize event, streams `tty_fd` chunks (`<= 4096` B) and `SIGWINCH` updates. Client sends packet `<<0>>` to stop; server restores termios and replies `<<0>>`. |
| `12` | Watch `SIGINT` | *(none)* | 1st (immediate): `i32 0`; 2nd (if `SIGINT` arrives): `i32 1` | No | Installs `on_sigint` handler while Elixir evaluates; closing socket restores `SIGINT` to `SIG_IGN`. |
| `13` | Native pipeline foreground | `str cwd`, `u32 stage_count`, repeated `stage_count` times: `(str exe, strv argv, u32 redir_count, (u8 kind, str target)*, env)` | 1st: `i32 pgid` (`-1` on error); 2nd (when all stages exit or stop): `i32 status` | Yes | Wires `pipe(2)` across stages, shared pgrp, applies redirs `1..9`, reports pipefail exit code. |
| `14` | Native pipeline background | Same as opcode `13` | 1st: `i32 pgid`; 2nd (later): `i32 status` | Yes | Background native multi-stage pipeline. |

Opcode `11` server-to-client event packet tags (first byte of packet):
- `0`: Stop acknowledgement (termios restored, socket closing).
- `1`: Raw tty bytes (`<<1, data::binary>>`, 1..4096 bytes).
- `2`: Terminal resize (`<<2, rows::32-big, cols::32-big>>`).
- `255`: Error opening or setting raw mode on `/dev/tty`.

### 8.3 Isolated Pull-Driven `Alchemsh.Stream` Port Owners

When a shell command streams into an Elixir `stream` stage (for example
`yes y | stream |> Enum.take(3)`) or via `ssh_stream/3`, `Alchemsh.Stream.lines/4`
returns a `Stream.resource/3` backed by a **dedicated owner process**:

1. **Start**: Spawns and monitors an isolated owner process that calls
   `Port.open({:spawn_executable, executable}, [:binary, :exit_status, :use_stdio, {:line, 65_536}, ...])`.
2. **Pull**: The consumer sends `{:next, ref, self()}` to the owner. The owner
   receives port `{:eol, chunk}` / `{:noeol, chunk}` messages only when asked,
   reassembling lines longer than 65,536 bytes and replying `{ref, {:line, line}}`
   or `{ref, :eof}`.
3. **Teardown**: On early halt (such as `Enum.take(3)`), `stop_owner/1`
   demonitors and calls `Process.exit(pid, :kill)` on the owner. Killing the
   owner immediately closes the Erlang port (sending EOF/`SIGPIPE` to the
   producer) and discards any buffered port messages in the owner's mailbox in
   O(1) time -- keeping the REPL process mailbox completely clean.

### 8.4 Interruptible `Alchemsh.Evaluator` Worker and `SIGINT` Watch

Top-level interactive Elixir evaluations run through
`Alchemsh.Evaluator.eval_interruptible/3`:

1. Opens an opcode `12` watch socket (`Alchemsh.Proc.watch_interrupt/0`), which
   arms `alchemsh_exec`'s `SIGINT` self-pipe and switches the socket to
   `active: true`.
2. Spawns a monitored worker process (`spawn_monitor/1`) to execute
   `Evaluator.eval(source, ctx, opts)` and send `{tag, result}` back to the REPL
   process.
3. The REPL blocks in `receive` on three events:
   - `{^tag, result}`: Demonitors worker, commits resulting `ctx` to the REPL's
     process dictionary, and returns `result`.
   - `{:DOWN, ^mon, :process, ^pid, reason}`: Returns
     `{:error, "evaluation crashed: ...", ctx}`.
   - `{:tcp, ^watch_sock, <<1::32-big-signed>>}` (`Ctrl-C` received): Immediately
     terminates the worker with `Process.exit(pid, :kill)` (waiting up to 200 ms
     for `:DOWN`), restores the pre-evaluation `ctx` with `last_status: 130`,
     and returns `{:interrupted, ctx}`.
4. In an `after` block, closes `watch_sock` (`Proc.unwatch_interrupt/1`),
   causing `alchemsh_exec` to revert `SIGINT` to `SIG_IGN`.

### 8.5 ETS Keeper Process Design (`Alchemsh.Store`)

Because `Evaluator.eval_interruptible/3` evaluates every top-level Elixir line
in a short-lived worker process (which exits upon completion or is killed on
`Ctrl-C`), any ETS table created directly by the worker would be destroyed the
instant that line finished.

`Alchemsh.Store.ensure_table/0` avoids this with a detached **ETS keeper
process**:
- On first access to `:alchemsh_store`, `create_table/0` spawns an unlinked
  keeper process that creates the table with options
  `[:named_table, :public, :set, read_concurrency: true, write_concurrency: true]`.
- The keeper sends `{ref, {:ok, tid}}` back to the caller and then blocks
  indefinitely in `receive do :stop -> :ok end`.
- Concurrent table-creation races are handled safely by catching `ArgumentError`
  (`:exists`) and looking up `:ets.whereis(:alchemsh_store)`.
- As a result, all `stash/2` and `memo/2,3` entries persist for the lifetime of
  the BEAM session across worker exits, crashes, and `Ctrl-C` interrupts.
