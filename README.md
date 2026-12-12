# alchemsh

`alchemsh` is an interactive Unix shell whose language is Elixir. A line that is Elixir runs as Elixir. A line that names a program, a builtin, or a pipeline runs that program. The two share a directory, an environment, and the values you bind.

It is the same idea as [xonsh](https://xon.sh), which is a Python shell, applied to Elixir. [Toolshed](https://github.com/elixir-toolshed/toolshed) only adds helpers such as `cmd/1` inside IEx. `alchemsh` is the shell: pipes, redirects, the environment, and programs that take the terminal.

## Install

Elixir 1.15 or newer. Unix. No Hex dependencies.

```sh
mix escript.build
gcc -O2 -o priv/alchemsh_exec c_src/alchemsh_exec.c
bin/alchemsh
```

`bin/alchemsh` is the terminal entry point. It stays in the session that owns the tty and starts the Erlang VM as its child, so Ctrl-C and Ctrl-Z reach the program you launched. Running the escript directly still evaluates lines, and stdout is captured instead of being lent to the program.

`mix escript.install` works after `mix escript.build` if you want the escript on `PATH`. A startup file `~/.alchemsh.exs` is evaluated as Elixir when the shell starts. Skip it with `--no-rc`.

```sh
alchemsh -c 'echo hi'
alchemsh script.exs
```

If stdin is not a terminal, `alchemsh` reads it as a script. `-i` forces the prompt.

`bin/alchemsh` compiles `c_src/alchemsh_exec.c` with `gcc` into `~/.cache/alchemsh` when `priv/alchemsh_exec` is missing. Without `gcc`, or without a terminal, commands still run and their stdout is captured.

## Language

Elixir stays Elixir when the names are Elixir names:

```elixir
x = 40 + 2
import Enum, only: [map: 2]
map([1, 2], &(&1 * 2))
String.upcase("hi")
```

Programs look like they do in a normal shell. The choice is made before anything runs, from the parsed line plus the current binding, imports, aliases, and `PATH`.

```sh
echo hello
ls -la
git status
echo hello | tr a-z A-Z
echo a && echo b
echo hi > out.txt
echo hi >> out.txt
cat < out.txt
false || echo yes
```

`ls -la` is a call Elixir can parse, but `ls` is a program and `-la` is a flag, so it runs `ls`. `length([1, 2])` is Elixir because `length/1` is imported. A bare name you have bound (`x = 1`, then `x`) stays Elixir. Force the program with `$[ls]`.

`true` and `false` alone are the Elixir atoms. `false && echo hi` is the shell, and the shell `false` returns status 1.

A directory name changes to that directory when `auto_cd` is on (the default). `set auto_cd off` disables it.

### Elixir and programs in one line

`$(cmd)` and `` `cmd` `` capture stdout and strip trailing newlines. `$[cmd]` runs in the foreground and returns `nil`. Inside Elixir, `$NAME` reads the environment and `$NAME = value` writes it.

```elixir
host = $(hostname)
files = String.split($(ls), "\n")
echo hi |> String.trim() |> String.upcase()
```

`echo hi |> String.trim()` captures `echo` and pipes the string into Elixir. A shell `|` can also land in Elixir. The stage sees `input` and `lines`:

```elixir
echo hi | String.trim(input) |> String.upcase()
echo hi | &String.trim/1
ls | lines |> Enum.take(5)
```

Sigils, after the shell imports them for you:

| Sigil | Meaning |
| --- | --- |
| `~o(echo hi)` | captured stdout |
| `~x(ls)` | foreground, returns `nil` |
| `~p(ls)` | an `Alchemsh.Result` |

`Alchemsh.capture/1`, `exec/1`, and `run/1` are the same operations as functions. A captured command that exits non-zero raises `Alchemsh.Error`.

### Environment

`$PATH` is a list, as in xonsh. It is joined with `:` for programs.

```elixir
echo $PATH
$PATH = ["/usr/bin", "/bin"]
export FOO=bar
echo $FOO
```

`FOO=bar` on its own updates the shell. `FOO=bar echo hi` sets `FOO` only for that program. `$?` is the previous status. Missing names expand to empty in shell words and to `nil` in Elixir.

`~` and globs (`*`, `?`, `[]`) expand in unquoted words. A glob that matches nothing stays literal. Single quotes are literal. Double quotes expand variables and do not glob.

### Aliases and builtins

```sh
alias ll echo hello
ll there
```

From Elixir, a function alias receives `%{args: args, stdin: stdin}` and can return a string, an `Alchemsh.Result`, or anything else (`inspect` is used):

```elixir
Alchemsh.alias("hi", fn %{args: args} -> Enum.join(args, " ") end)
```

Builtins: `cd`, `pwd`, `export`, `unset`, `alias`, `unalias`, `jobs`, `fg`, `bg`, `disown`, `exit`, `quit`, `which`, `type`, `source`, `history`, `help`, `set`, `command`, `true`, `false`.

`command echo` skips aliases. `exit` and `quit` leave the shell. `exit(reason)` is still `Kernel.exit/1`.

The prompt shows the host, the directory, the git branch (read from `.git/HEAD`, with no subprocess), and the last status when it is not zero. The line editor supports the usual keys, history (`!!`, `!n`, `!-n`), and tab completion for commands, files, modules, and bound names. History is stored in `~/.alchemsh_history`.

## From Elixir code

```elixir
ctx = Alchemsh.Context.new()
{:shell, %Alchemsh.Result{out: out}, ctx} = Alchemsh.Engine.eval("echo hi", ctx)
{:elixir, 3, ctx} = Alchemsh.Engine.eval("1 + 2", ctx)
```

The interactive shell prints program output as the program wrote it. It prints other values with a `⇒` prefix and hides `nil`.

## Limits

This is a Unix shell, not a POSIX clone.

- Here-documents and mid-line `&` are not implemented. A trailing `&` backgrounds the whole line.
- Job control needs `bin/alchemsh`, the C helper, and a terminal. The helper is the parent of the VM because an Erlang port is started in a new session and cannot take the tty. Ctrl-Z stops a foreground program. `fg` of a stopped job continues it. `fg` of a job that is still running only waits; the helper already owns that wait.
- An Elixir stage in a `|` pipeline does not take shell redirects.
- `1 | 2` at the top level is treated as a shell pipe. Keep type unions inside `@type` or a quote.
- The escript does not carry a compiled helper. Build `priv/alchemsh_exec`, or let `bin/alchemsh` compile it into the cache.

## License

MIT. See `LICENSE`.

xonsh is a separate project. `alchemsh` does not include xonsh source.
