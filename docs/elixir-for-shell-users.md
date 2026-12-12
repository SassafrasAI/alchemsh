# Elixir for Shell Users

If you live in Bash, Zsh, Fish, or Python/xonsh and have never written a line of Elixir, this guide is for you. You do not need to learn web frameworks, OTP supervision trees, or functional programming theory to get immediate value from `alchemsh`. You only need a small, practical subset of Elixir -- the parts that turn messy terminal output into real data structures you can filter, group, inspect, and feed straight back into Unix commands.

Every example in this guide runs directly at the `alchemsh` prompt. Throughout the examples:

- Lines without a prefix are what you type at the prompt.
- Lines starting with `=>` show the Elixir value `alchemsh` prints back (using Elixir's `inspect/2` formatter).
- Plain output without `=>` is standard terminal output from a Unix command or `IO.puts/1`.

---

## 1. What is Elixir (and why put it in your shell?)

Elixir is a modern, readable programming language that runs on the **BEAM** -- the Erlang virtual machine originally built for telecom switches that had to stay up for years while handling millions of simultaneous connections.

Putting Elixir inside an interactive Unix shell solves four everyday pains that traditional shells have carried since the 1970s:

1. **Immutable structured data instead of brittle text slicing.**
   In Bash, everything is a flat byte string. The moment a filename has a space, a CSV field has a comma inside quotes, or a JSON response has nested keys, you end up chaining `awk`, `sed`, `cut`, `tr`, and `jq` while praying your quoting holds. In `alchemsh`, data stays structured -- lists stay lists, maps stay maps, numbers stay integers, and `$PATH` is an actual list of directory strings. Every value is **immutable**: transforming a list or map produces a new value instead of mutating something out from under you.

2. **Lightweight concurrency in one line.**
   The BEAM does not need OS `fork()` calls to run things in parallel. Its processes are tiny VM-managed tasks (a few kilobytes each). You can fan out across 50 git repositories, 200 files, or a list of SSH hosts with a single `pmap(...)` or `ssh_map(...)` call -- no `xargs -P` quoting traps, no temp files to collect results.

3. **Pattern matching built into the language.**
   Elixir's `=` operator does not just assign variables; it verifies the shape of data and unpacks it at the same time. You can pull keys out of a parsed config map, assert that a command exited `0`, split a list into its newest item and the rest, or even decode binary file headers like ELF or PNG in one expression.

4. **Zero dependency hell.**
   `alchemsh` itself has zero external Hex dependencies -- just Elixir's standard library and one small C helper for terminal/job control. Out of the box, your prompt already has `JSON`, `Regex`, `File`, `Path`, `Enum`, `Stream`, and auto-imported shell helpers (`lines`, `glob`, `table`, `from_json`, `to_json`, `csv`, `kv`, `jsonl`, `regex_table`, `hexdump`, `pmap`, `retry`, `memo`, `stash`).

A quick note on output: when an Elixir expression returns a value, `alchemsh` prints `=> <value>`. If a function returns a multi-line formatted string (like `table()` or `hexdump()`), `inspect` displays literal `\n` characters so you can see the raw string. Pipe it into `|> IO.puts()` whenever you want clean rendered lines on screen:

```elixir
[%{cmd: "git", ok: true}, %{cmd: "rg", ok: true}] |> table()
=> "cmd | ok  \n----+-----\ngit | true\nrg  | true"

[%{cmd: "git", ok: true}, %{cmd: "rg", ok: true}] |> table() |> IO.puts()
cmd | ok
----+-----
git | true
rg  | true
=> :ok
```

---

## 2. The Two Pipes: `|` vs `|>`

This is the single most important concept in `alchemsh`. Once `|` and `|>` click, everything else feels natural.

### `|` is the Unix and Bridge Pipe

Between two Unix commands, `|` works exactly like Bash or Zsh (running a native OS `pipe()`/`dup2()` pipeline):

```sh
ps aux | grep beam | wc -l
```

When the right-hand side of `|` is Elixir, `|` **bridges** stdout from the Unix command into Elixir using three special names:

| Bridge stage | What it hands to Elixir | When to use it |
| --- | --- | --- |
| `cmd \| lines` | A **list of strings**, one per line (trailing blank line removed) | Most line-oriented tools (`ls`, `git log`, `ps`, `grep`) |
| `cmd \| input` | A **single raw string** (exact stdout bytes, including trailing `\n`) | Whole-file text, raw formatting, or custom splitting |
| `cmd \| stream` | A **lazy `Stream`** of lines backed by an isolated Erlang port | Huge directory walks (`find`), log tails, or infinite producers (`yes`) |

You can also pipe a Unix command directly into an Elixir expression that references `input` or `lines`, or into 1-argument function captures:

```elixir
echo hello | String.upcase(input)
=> "HELLO\n"

echo "  hello  " | &String.trim/1 | &String.upcase/1
=> "HELLO"
```

### `|>` is the Elixir Value Pipe

`|>` takes the **Elixir value** on its left and inserts it as the **first argument** to the function call on its right.

These two expressions are completely identical:

```elixir
Enum.take(["a", "b", "c", "d"], 2)
=> ["a", "b"]

["a", "b", "c", "d"] |> Enum.take(2)
=> ["a", "b"]
```

`|>` lets you read data transformations left-to-right instead of nesting parentheses inside-out:

```elixir
# Nested (hard to read)
Enum.join(Enum.map(Enum.take(["a", "b", "c"], 2), &String.upcase/1), ", ")

# Piped with |> (reads like a shell pipeline)
["a", "b", "c"] |> Enum.take(2) |> Enum.map(&String.upcase/1) |> Enum.join(", ")
=> "A, B"
```

**Shortcut:** If a Unix command sits directly on the left of `|>` (with no `|` bridge), `alchemsh` automatically captures its stdout string (with trailing newlines stripped) and passes that string into the Elixir pipe:

```elixir
cat /etc/os-release |> kv()
=> %{"ID" => "arch", "NAME" => "Arch Linux", "PRETTY_NAME" => "Arch Linux", ...}
```

### Before and After: Bash vs `alchemsh`

#### Example 1: First 5 entries in a directory

In Bash:

```sh
ls | head -n 5
```

In `alchemsh`:

```elixir
ls | lines |> Enum.take(5)
=> ["AGENTS.md", "LICENSE", "Makefile", "README.md", "alchemsh"]
```

Why bother when `head -n 5` is shorter? Because `head -n 5` gives you dead text on stdout, while `ls | lines |> Enum.take(5)` gives you a real Elixir list. Three things you can immediately do with that return value:

```elixir
# 1. Inspect file sizes of just those 5 entries as a table
ls | lines |> Enum.take(5) |> Enum.map(&%{name: &1, bytes: File.stat!(&1).size}) |> table() |> IO.puts()
bytes | name
------+----------
4820  | AGENTS.md
1495  | LICENSE
912   | Makefile
16420 | README.md
340   | alchemsh
=> :ok

# 2. Save the list (using ~o() on the right of =) and splat it safely into a Unix command
top5 = ~o(ls) |> lines() |> Enum.take(5)
wc -l @{top5}

# 3. Export the list straight to JSON for another tool or API
ls | lines |> Enum.take(5) |> to_json()
=> "[\"AGENTS.md\",\"LICENSE\",\"Makefile\",\"README.md\",\"alchemsh\"]"
```

#### Example 2: Lazy streaming over huge or infinite output

In Bash:

```sh
find . -type f -name '*.ex' | head -n 10
```

In `alchemsh`, `lines` collects **all** output into memory before the next stage runs -- which would hang forever on `yes y` or waste seconds on a million-file `find`. Use `stream` instead:

```elixir
find . -type f | stream |> Stream.filter(&String.ends_with?(&1, ".ex")) |> Enum.take(10)
=> ["./lib/alchemsh.ex", "./lib/alchemsh/autoenv.ex", "./lib/alchemsh/builtins.ex", ...]
```

And on an infinite command:

```elixir
yes y | stream |> Enum.take(5)
=> ["y", "y", "y", "y", "y"]
```

`Stream.filter/2` is lazy -- it does nothing until `Enum.take/2` pulls items. The instant the 10th match (or 5th `"y"`) arrives, `alchemsh` terminates the subprocess port immediately. Three things you can do with a `stream` pipeline:

```elixir
# 1. Grab the first 5 files larger than 10 KB without scanning the entire disk
find . -type f | stream |> Stream.filter(&(File.stat!(&1).size > 10_000)) |> Enum.take(5)

# 2. Extract matching error lines from a huge log file lazily, stopping after 20 hits
cat /var/log/app.log | stream |> Stream.filter(&String.contains?(&1, "ERROR")) |> Enum.take(20)

# 3. Stream-transform lines (strip leading "./") before taking 5
find . -type f | stream |> Stream.map(&String.trim_leading(&1, "./")) |> Enum.take(5)
```

#### Example 3: Filtering process lists without `grep` matching itself

In Bash:

```sh
ps aux | grep '[b]eam' | wc -l
```

In `alchemsh`:

```elixir
ps aux | lines |> Enum.filter(&String.contains?(&1, "beam")) |> Enum.count()
=> 2
```

And because you already have the filtered list before counting, you can do more than count:

```elixir
# 1. Keep the matching lines and inspect them cleanly
ps aux | lines |> Enum.filter(&String.contains?(&1, "beam")) |> Enum.join("\n") |> IO.puts()

# 2. Check whether any beam process is running (returns true/false)
ps aux | lines |> Enum.any?(&String.contains?(&1, "beam"))
=> true

# 3. Extract the PID (2nd column) of every matching process
ps aux | lines |> Enum.filter(&String.contains?(&1, "beam")) |> Enum.map(&(String.split(&1) |> Enum.at(1)))
=> ["4821", "9012"]
```

---

## 3. Core Data Types Through Real Shell Examples

Elixir has a small, consistent set of data types. Here is each one taught through real terminal data.

### Strings and Binaries

In Elixir, double-quoted strings like `"hello"` are UTF-8 encoded **binaries**. (Single-quoted `'hello'` is an Erlang charlist -- a list of integer codepoints -- which you will rarely need in shell work; always reach for double quotes `"..."`.)

String concatenation uses `<>`, and string interpolation inside double quotes uses `#{...}`:

```elixir
branch = $(git branch --show-current)
=> "main"

"deploying branch #{branch} at " <> $(date +%H:%M)
=> "deploying branch main at 14:32"
```

#### `String.trim/1`

Strips leading and trailing whitespace (spaces, tabs, newlines):

```elixir
echo "   release-2026-04   " | input |> String.trim()
=> "release-2026-04"
```

What you can do with it:

```elixir
# 1. Remove a specific suffix or prefix
String.trim_trailing("foo.tar.gz", ".tar.gz")
=> "foo"

# 2. Clean every line in a list
~o(cat hosts.txt) |> lines() |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

# 3. Build a clean tag name for git
tag = ~o(echo " v1.4.2 ") |> String.trim()
git tag #{tag}
```

#### `String.split/1` and `String.split/2`

With 1 argument, splits on any whitespace (discarding empty pieces). With 2 arguments, splits on an exact separator or regex:

```elixir
uname -a |> String.split()
=> ["Linux", "workstation", "6.12.8-arch1-1", "#1", "SMP", "PREEMPT_DYNAMIC", ...]
```

What you can do with it:

```elixir
# 1. Split a PATH-like string or /etc/passwd line on ":"
head -n 1 /etc/passwd |> String.split(":")
=> ["root", "x", "0", "0", "root", "/root", "/bin/bash"]

# 2. Split into at most 2 parts (great for "key=val=with=equals")
String.split("DATABASE_URL=postgres://host/db?ssl=true", "=", parts: 2)
=> ["DATABASE_URL", "postgres://host/db?ssl=true"]

# 3. Pull a specific column by index (0-based; negative indexes count from the end!)
head -n 1 /etc/passwd |> String.split(":") |> Enum.at(-1)
=> "/bin/bash"
```

#### `String.contains?/2` and `String.replace/3`

```elixir
String.contains?("6.12.8-arch1-1", "arch")
=> true

# Second argument can be a LIST of substrings (matches if ANY is present)
String.contains?("error: timeout on db1", ["error", "fatal", "panic"])
=> true

String.replace("backup_2025_01.sql", "2025", "2026")
=> "backup_2026_01.sql"
```

What you can do with them:

```elixir
# 1. Rename a list of filenames in memory before running mv
glob("*.jpeg") |> Enum.map(fn f -> {f, String.replace(f, ".jpeg", ".jpg")} end)
=> [{"/tmp/a.jpeg", "/tmp/a.jpg"}, {"/tmp/b.jpeg", "/tmp/b.jpg"}]

# 2. Filter log lines matching multiple severities at once
cat app.log | lines |> Enum.filter(&String.contains?(&1, ["WARN", "ERROR"]))

# 3. Normalize whitespace in a command output line
String.replace("foo    bar\t\tbaz", ~r/\s+/, " ")
=> "foo bar baz"
```

#### Regular Expressions (`~r/.../` and `regex_table/2`)

Regex literals use the `~r/.../` sigil (add `i` for case-insensitive: `~r/error/i`).

```elixir
Regex.named_captures(~r/(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)/, ~o(uname -r))
=> %{"major" => "6", "minor" => "12", "patch" => "8"}
```

For multi-line command output, `alchemsh` includes `regex_table/2`, which runs a regex against every non-empty line, skips non-matches, and collects named capture maps (or positional lists if there are no named groups):

```elixir
cat /etc/passwd |> regex_table(~r/^(?<user>[^:]+):x:(?<uid>\d+):(?<gid>\d+):[^:]*:(?<home>[^:]+):(?<shell>.+)$/) |> Enum.take(3)
=> [
  %{"gid" => "0", "home" => "/root", "shell" => "/bin/bash", "uid" => "0", "user" => "root"},
  %{"gid" => "1", "home" => "/", "shell" => "/usr/bin/nologin", "uid" => "1", "user" => "bin"},
  %{"gid" => "2", "home" => "/", "shell" => "/usr/bin/nologin", "uid" => "2", "user" => "daemon"}
]
```

Three things you can immediately do with that return value:

```elixir
# 1. Find all accounts with real login shells and render as a table
cat /etc/passwd |> regex_table(~r/^(?<user>[^:]+):x:(?<uid>\d+):[^:]*:[^:]*:(?<home>[^:]+):(?<shell>.+)$/) |> Enum.reject(&String.ends_with?(&1["shell"], "nologin")) |> table() |> IO.puts()

# 2. Count how many users share each login shell
cat /etc/passwd |> regex_table(~r/^(?<user>[^:]+):.*:(?<shell>[^:]+)$/) |> Enum.frequencies_by(&(&1["shell"]))
=> %{"/bin/bash" => 2, "/usr/bin/nologin" => 38, "/bin/false" => 3}

# 3. Extract just usernames with UID >= 1000
cat /etc/passwd |> regex_table(~r/^(?<user>[^:]+):x:(?<uid>\d+):/) |> Enum.filter(&(String.to_integer(&1["uid"]) >= 1000)) |> Enum.map(&(&1["user"]))
=> ["osintowl", "nobody"]
```

---

### Lists

Lists are ordered sequences written in brackets: `["a", "b", "c"]`. In `alchemsh`, you get lists constantly:

- From any command via `| lines`: `ls | lines`
- From `glob/1` (expands globs relative to your current directory and returns sorted absolute paths): `glob("lib/**/*.ex")`
- From `$PATH` (and any `*PATH` environment variable), which `alchemsh` automatically stores as an Elixir list!

```elixir
Enum.take($PATH, 4)
=> ["/home/you/.local/bin", "/usr/local/sbin", "/usr/local/bin", "/usr/bin"]

glob("lib/**/*.ex") |> Enum.take(3)
=> ["/var/tank/projects/alchemsh/lib/alchemsh.ex", "/var/tank/projects/alchemsh/lib/alchemsh/autoenv.ex", "/var/tank/projects/alchemsh/lib/alchemsh/builtins.ex"]
```

Here are the six `Enum` workhorses you will use every day:

#### `Enum.filter/2` (keep items where the function returns truthy)

```elixir
glob("lib/**/*.ex") |> Enum.filter(&(File.stat!(&1).size > 10_000))
=> ["/var/tank/projects/alchemsh/lib/alchemsh/builtins.ex", "/var/tank/projects/alchemsh/lib/alchemsh/editor.ex", ...]
```

What you can do with it:

```elixir
# 1. Count how many files exceed 10 KB
glob("lib/**/*.ex") |> Enum.filter(&(File.stat!(&1).size > 10_000)) |> Enum.count()
=> 9

# 2. Open those big files in your editor by splatting the list
big = glob("lib/**/*.ex") |> Enum.filter(&(File.stat!(&1).size > 10_000))
wc -l @{big}

# 3. Invert the predicate with Enum.reject/2 (find tiny files <= 10 KB)
glob("lib/**/*.ex") |> Enum.reject(&(File.stat!(&1).size > 10_000)) |> Enum.map(&Path.basename/1)
```

#### `Enum.map/2` (transform every item into a new list of the same length)

```elixir
glob("lib/**/*.ex") |> Enum.map(&Path.basename/1) |> Enum.take(4)
=> ["alchemsh.ex", "autoenv.ex", "builtins.ex", "classifier.ex"]
```

What you can do with it:

```elixir
# 1. Turn file paths into rich maps with basename and byte size
glob("lib/**/*.ex") |> Enum.map(&%{file: Path.basename(&1), bytes: File.stat!(&1).size}) |> Enum.take(3)
=> [%{bytes: 6180, file: "alchemsh.ex"}, %{bytes: 7940, file: "autoenv.ex"}, %{bytes: 14120, file: "builtins.ex"}]

# 2. Check which directories on $PATH actually exist on disk
paths = $PATH
paths |> Enum.map(&%{dir: &1, exists: File.dir?(&1)}) |> table() |> IO.puts()

# 3. Build a comma-separated summary string
glob("lib/alchemsh/p*.ex") |> Enum.map(&Path.basename/1) |> Enum.join(", ")
=> "parser.ex, parsers.ex, preprocessor.ex, proc.ex, prompt.ex"
```

#### `Enum.sort_by/3` (sort by any computed key, `:asc` or `:desc`)

```elixir
glob("lib/**/*.ex") |> Enum.sort_by(&(File.stat!(&1).size), :desc) |> Enum.take(3) |> Enum.map(&Path.basename/1)
=> ["executor.ex", "editor.ex", "expand.ex"]
```

What you can do with it:

```elixir
# 1. Show the 5 largest files with their sizes in a neat table
glob("lib/**/*.ex") |> Enum.map(&%{file: Path.basename(&1), kb: Float.round(File.stat!(&1).size / 1024, 1)}) |> Enum.sort_by(&(&1.kb), :desc) |> Enum.take(5) |> table() |> IO.puts()

# 2. Sort by modification time (most recently edited first)
glob("lib/**/*.ex") |> Enum.sort_by(&(File.stat!(&1).mtime), :desc) |> Enum.take(5) |> Enum.map(&Path.basename/1)

# 3. Grab the single largest file directly with Enum.max_by/2
glob("lib/**/*.ex") |> Enum.max_by(&(File.stat!(&1).size)) |> Path.basename()
=> "executor.ex"
```

#### `Enum.frequencies/1` (instant `sort | uniq -c`)

Returns a map of `%{item => count}`:

```elixir
glob("**/*") |> Enum.filter(&File.regular?/1) |> Enum.map(&Path.extname/1) |> Enum.frequencies()
=> %{"" => 4, ".c" => 1, ".ex" => 31, ".exs" => 14, ".md" => 3, ".py" => 1}
```

What you can do with that map:

```elixir
# 1. Sort the histogram from most common to least common
glob("**/*") |> Enum.filter(&File.regular?/1) |> Enum.map(&Path.extname/1) |> Enum.frequencies() |> Enum.sort_by(&elem(&1, 1), :desc)
=> [{".ex", 31}, {".exs", 14}, {"", 4}, {".md", 3}, {".c", 1}, {".py", 1}]

# 2. Render the histogram as an ASCII table
glob("**/*") |> Enum.filter(&File.regular?/1) |> Enum.map(&Path.extname/1) |> Enum.frequencies() |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.map(fn {ext, n} -> %{ext: ext, count: n} end) |> table() |> IO.puts()

# 3. Count commits per author in git history
git log -n 50 --format="%an" | lines |> Enum.frequencies() |> Enum.sort_by(&elem(&1, 1), :desc)
```

#### `Enum.group_by/2` (bucket items into a map of `%{key => [items...]}`)

```elixir
ls | lines |> Enum.group_by(&(File.stat!(&1).type))
=> %{
  directory: ["bin", "c_src", "docs", "lib", "priv", "test"],
  regular: ["AGENTS.md", "LICENSE", "Makefile", "README.md", "mix.exs"],
  symlink: ["alchemsh"]
}
```

What you can do with that grouped map:

```elixir
# 1. Pull out just one bucket by key (grabbing the map above with v())
grouped = v()
grouped.directory
=> ["bin", "c_src", "docs", "lib", "priv", "test"]

# 2. Summarize the count of each bucket
ls | lines |> Enum.group_by(&(File.stat!(&1).type)) |> Map.new(fn {k, v} -> {k, length(v)} end)
=> %{directory: 6, regular: 5, symlink: 1}

# 3. Total bytes per file extension in the current directory
ls | lines |> Enum.filter(&File.regular?/1) |> Enum.group_by(&Path.extname/1) |> Map.new(fn {ext, files} -> {ext, files |> Enum.map(&(File.stat!(&1).size)) |> Enum.sum()} end)
```

#### `Enum.count/1` and `Enum.count/2`

Counts all items, or counts only items matching a condition (so you do not even need a separate `Enum.filter`!):

```elixir
glob("lib/**/*.ex") |> Enum.count()
=> 31

glob("lib/**/*.ex") |> Enum.count(&(File.stat!(&1).size > 10_000))
=> 9
```

What you can do with it:

```elixir
# 1. Compute percentage of files matching a condition
files = glob("lib/**/*.ex")
big = Enum.count(files, &(File.stat!(&1).size > 10_000))
"#{big}/#{length(files)} files are over 10 KB"
=> "9/31 files are over 10 KB"

# 2. Count dirty lines in git status
git status --short | lines |> Enum.count()
=> 2

# 3. Count directories in $PATH that actually exist
Enum.count($PATH, &File.dir?/1)
=> 11
```

---

### Maps (and a 30-Second Intro to Atoms)

Before maps, meet **atoms**: words starting with a colon like `:ok`, `:error`, `:regular`, `:directory`, `:asc`, `:desc`. Think of atoms as lightweight named constants (like symbols in Ruby or enum tags in Rust). Their name *is* their value. Note that `true`, `false`, and `nil` are also atoms in Elixir.

A **map** is a key-value dictionary written with `%{...}`. Maps come in two flavors depending on what kind of keys they use:

1. **String-keyed maps** (from external data like JSON, CSV, `kv()`, and `regex_table()`):
   - Written `%{"ID" => "arch", "NAME" => "Arch Linux"}`
   - Accessed with **brackets**: `m["ID"]` (returns `nil` if the key is missing; never crashes!)
2. **Atom-keyed maps** (from Elixir code you write yourself, or structs):
   - Written `%{name: "mix.exs", size: 1024}` (shorthand for `%{:name => "mix.exs", :size => 1024}`)
   - Accessed with **dot notation** `m.name` (raises `KeyError` if missing -- great for catching typos) OR brackets `m[:name]` (returns `nil` if missing).

**Rule of thumb:** Dot notation (`m.key`) ONLY works for **atom keys**. For data parsed from JSON, CSV, `kv()`, or `regex_table()`, keys are strings, so always use `m["key"]`!

#### Real-world maps from `kv()`, `from_json()`, and `csv()`

**1. `kv()` -- parse `KEY=VALUE` or `Key: Value` files (like `/etc/os-release`, `.env`, HTTP headers):**

```elixir
os = ~o(cat /etc/os-release) |> kv()
=> %{
  "ANSI_COLOR" => "38;2;23;147;209",
  "BUILD_ID" => "rolling",
  "HOME_URL" => "https://archlinux.org/",
  "ID" => "arch",
  "NAME" => "Arch Linux",
  "PRETTY_NAME" => "Arch Linux"
}
```

Three things you can do with `os`:

```elixir
# 1. Read specific string keys
os["PRETTY_NAME"]
=> "Arch Linux"

# 2. Keep only the keys you care about with Map.take/2
Map.take(os, ["ID", "PRETTY_NAME", "HOME_URL"])
=> %{"HOME_URL" => "https://archlinux.org/", "ID" => "arch", "PRETTY_NAME" => "Arch Linux"}

# 3. List all available keys sorted alphabetically
Map.keys(os) |> Enum.sort()
=> ["ANSI_COLOR", "BUILD_ID", "HOME_URL", "ID", "NAME", "PRETTY_NAME"]
```

**2. `from_json()` -- decode JSON from any CLI tool (like `gh`, `curl`, `docker`, `kubectl`):**

```elixir
repos = ~o(gh repo list --limit 10 --json name,visibility,stargazerCount) |> from_json()
=> [
  %{"name" => "alchemsh", "stargazerCount" => 128, "visibility" => "PUBLIC"},
  %{"name" => "dotfiles", "stargazerCount" => 14, "visibility" => "PUBLIC"},
  %{"name" => "infra", "stargazerCount" => 0, "visibility" => "PRIVATE"}
]
```

Three things you can do with `repos`:

```elixir
# 1. Filter to public repos, sort by stars descending, and print as a table
repos |> Enum.filter(&(&1["visibility"] == "PUBLIC")) |> Enum.sort_by(&(&1["stargazerCount"]), :desc) |> table() |> IO.puts()
name     | stargazerCount | visibility
---------+----------------+-----------
alchemsh | 128            | PUBLIC
dotfiles | 14             | PUBLIC
=> :ok

# 2. Build a quick name -> stars lookup map with Map.new/2
Map.new(repos, fn r -> {r["name"], r["stargazerCount"]} end)
=> %{"alchemsh" => 128, "dotfiles" => 14, "infra" => 0}

# 3. Sum stars across all listed repos
repos |> Enum.map(&(&1["stargazerCount"])) |> Enum.sum()
=> 142
```

**3. `csv()` -- RFC-4180 CSV/TSV parser (handles quoted commas, escaped quotes, and multi-line cells):**

Suppose `servers.csv` contains:

```text
host,role,region,note
web-1,web,us-east,"primary, active"
web-2,web,us-west,standby
db-1,db,us-east,"postgres 17"
```

```elixir
servers = ~o(cat servers.csv) |> csv()
=> [
  %{"host" => "web-1", "note" => "primary, active", "region" => "us-east", "role" => "web"},
  %{"host" => "web-2", "note" => "standby", "region" => "us-west", "role" => "web"},
  %{"host" => "db-1", "note" => "postgres 17", "region" => "us-east", "role" => "db"}
]
```

(Need TSV? Pass `csv(delimiter: "\t")`. No header row? Pass `csv(headers: false)` to get a list of row lists.)

Three things you can do with `servers`:

```elixir
# 1. Display only selected columns as an aligned table
servers |> Enum.map(&Map.take(&1, ["host", "role", "region"])) |> table() |> IO.puts()
host  | region  | role
------+---------+-----
web-1 | us-east | web
web-2 | us-west | web
db-1  | us-east | db
=> :ok

# 2. Pull the hostnames in us-east into a list
east_hosts = servers |> Enum.filter(&(&1["region"] == "us-east")) |> Enum.map(&(&1["host"]))
=> ["web-1", "db-1"]

# 3. Run an SSH command across those filtered hosts in parallel
ssh_map(east_hosts, "uptime") |> table() |> IO.puts()
```

---

### Tuples and Structs

#### Tuples: `{a, b}`

A **tuple** is a fixed-size positional container written in curly braces. Unlike lists, tuples are small (usually 2-4 elements) and are used to tag results or group pairs.

The most common tuple pattern in all of Elixir is **`{:ok, value}` vs `{:error, reason}`**:

```elixir
File.read("/etc/hostname")
=> {:ok, "workstation\n"}

File.read("/no/such/file")
=> {:error, :enoent}
```

Whenever an Elixir function has a sibling ending in `!` (like `File.read!/1` or `File.stat!/1`), the `!` means "unwrap `{:ok, value}` directly, or raise an exception on error." Use the `!` version for quick interactive one-liners; use the non-bang version when you want to handle missing files gracefully:

```elixir
# 1. Handle ok/error cleanly with case
case File.read(".tool-versions") do
  {:ok, text} -> lines(text)
  {:error, :enoent} -> []
end

# 2. Inspect a tuple element by 0-based index with elem/2
elem(File.read("/etc/hostname"), 1) |> String.trim()
=> "workstation"

# 3. Filter a list of paths to only those you can actually read
["/etc/hostname", "/etc/shadow", "/missing"] |> Enum.map(&{&1, File.read(&1)}) |> Enum.filter(&match?({_, {:ok, _}}, &1))
```

#### Structs: `%ModuleName{field: value}`

A **struct** is a map with a fixed set of atom keys and a type name. Because all struct keys are atoms, you always access them with dot notation (`s.size`, `res.status`).

Two structs you will meet constantly in `alchemsh`:

**1. `%File.Stat{}` from `File.stat!/1`:**

```elixir
s = File.stat!("mix.exs")
=> %File.Stat{
  size: 742,
  type: :regular,
  access: :read_write,
  atime: {{2026, 4, 12}, {10, 15, 22}},
  mtime: {{2026, 4, 11}, {18, 40, 5}},
  ctime: {{2026, 4, 11}, {18, 40, 5}},
  mode: 33188,
  links: 1,
  uid: 1000,
  gid: 1000,
  ...
}
```

Three things you can do with `s`:

```elixir
# 1. Print Unix permissions in octal (last 4 digits)
Integer.to_string(s.mode, 8) |> String.slice(-4, 4)
=> "0644"

# 2. Check file type (:regular, :directory, :symlink) and size
{s.type, s.size}
=> {:regular, 742}

# 3. Turn an entire directory into a sortable ls -l table
ls | lines |> Enum.map(fn f -> st = File.stat!(f); %{name: f, type: st.type, size: st.size} end) |> Enum.sort_by(&(&1.size), :desc) |> table() |> IO.puts()
```

**2. `%Alchemsh.Result{status, out, argv, streamed}` from `~p(cmd)` or `last_result()`:**

```elixir
res = ~p(git status --short)
=> %Alchemsh.Result{status: 0, out: nil, argv: ["/bin/sh", "-c", "git status --short"], streamed: true}
```

Note how `out` works on `%Alchemsh.Result{}`: when a command runs interactively in the foreground, it streams directly to your terminal so `streamed: true` and `out: nil`. When a command's output was captured (in a script, builtin, or non-TTY run), `out` holds the captured stdout string. (If you always want the captured stdout string in an Elixir variable, use `~o(cmd)` -- covered in Section 5.)

Three things you can do with `res`:

```elixir
# 1. Check exit status without crashing your pipeline
Alchemsh.Result.ok?(res)
=> true

# 2. Branch cleanly on exit code (great for git diff --quiet, grep -q, test, curl)
case ~p(git diff --quiet) do
  %{status: 0} -> "working tree clean"
  %{status: 1} -> "uncommitted changes"
  %{status: code} -> "git failed with #{code}"
end

# 3. Retry a flaky command automatically when status != 0 (retry/3 checks %Alchemsh.Result{})
retry(3, [backoff: 500], fn -> ~p(curl -sf https://example.com) end)
```

---

### Anonymous Functions and Capture Shorthand (`fn` vs `&`)

If you have ever looked at Elixir code and wondered "what on earth does `&(&1.size > 1000)` mean?", here is the entire mystery solved in 60 seconds.

Functions like `Enum.filter/2` and `Enum.map/2` take a **function** as their second argument -- telling `Enum` what to do with each item. You can write that function in three ways:

#### 1. Full anonymous function: `fn arg -> body end`

Explicit, easy to read, works for multi-step logic:

```elixir
ls | lines |> Enum.filter(fn f -> File.stat!(f).size > 1000 end)
```

If you need to call an anonymous function stored in a variable, Elixir uses a dot before the parentheses:

```elixir
is_big = fn f -> File.stat!(f).size > 1000 end
is_big.("README.md")
=> true
```

#### 2. Capture shorthand with `&` and `&1`

`&(...)` is simply a shorter way to write `fn ... -> ... end`, where `&1` is the 1st argument, `&2` is the 2nd argument, and so on -- just like `$1` and `$2` in `awk` or Bash functions!

| Full `fn` form | Capture `&` shorthand | Meaning |
| --- | --- | --- |
| `fn x -> x.size > 1000 end` | `&(&1.size > 1000)` | "a function taking 1 arg (`&1`) that checks if `&1.size > 1000`" |
| `fn f -> String.ends_with?(f, ".ex") end` | `&String.ends_with?(&1, ".ex")` | "a function calling `String.ends_with?` with the item as arg 1" |
| `fn a, b -> a + b end` | `&(&1 + &2)` | "a function taking 2 args and adding them" |
| `fn f -> %{name: f, size: File.stat!(f).size} end` | `&%{name: &1, size: File.stat!(&1).size}` | "a function building a map from `&1`" |

#### 3. Named function capture with arity: `&Module.fun/N`

When your anonymous function would just pass `&1` straight to an existing function unchanged -- like `fn f -> File.stat!(f) end` -- you can point directly to that function by adding `/1` (its **arity**, or number of arguments):

| Full `fn` form | Named capture |
| --- | --- |
| `fn f -> File.stat!(f) end` | `&File.stat!/1` |
| `fn s -> String.trim(s) end` | `&String.trim/1` |
| `fn p -> Path.basename(p) end` | `&Path.basename/1` |
| `fn m -> Map.keys(m) end` | `&Map.keys/1` |

Why does Elixir require `/1`? Because in Elixir, `String.split/1` (split on whitespace) and `String.split/2` (split on a given delimiter) are two distinct functions. Writing `&String.split/1` tells Elixir exactly which one you mean.

**Two small rules for `&(...)`:**
- You must use at least `&1` inside `&(...)`.
- You cannot nest `&(...)` inside another `&(...)`. Whenever logic gets nested or takes two steps, switch to `fn x -> ... end` -- it is always clearer.

---

## 4. Pattern Matching: The Feature You Didn't Know Your Shell Needed

In Bash or Python, `=` only means "put the value on the right into the variable on the left."

In Elixir, `=` is the **match operator**. It does two jobs at once:
1. It **verifies** that the right side has the exact structure described on the left side.
2. It **binds** any variables on the left side to the matching pieces on the right side.

If the structure does not match, Elixir raises a `MatchError` immediately instead of silently producing empty strings or `None` downstream. Use `_` as a wildcard for any piece you want to ignore.

> **One `alchemsh` syntax rule to remember:** When a line starts with an Elixir pattern match (`lhs = ...`), put `~o(cmd)` or `~p(cmd)` on the right-hand side instead of a bare shell command. Alternatively, run the shell pipeline first (`cat /etc/os-release |> kv()`) and match against `v()` on the next line.

### 1. Destructuring Maps

A map pattern only needs to list the keys you care about -- extra keys in the map are ignored automatically:

```elixir
%{"ID" => id, "PRETTY_NAME" => name} = ~o(cat /etc/os-release) |> kv()
=> %{"ID" => "arch", "NAME" => "Arch Linux", "PRETTY_NAME" => "Arch Linux", ...}
```

Or interactively in two quick steps using `v()` (the last Elixir value):

```elixir
cat /etc/os-release |> kv()
%{"ID" => id, "PRETTY_NAME" => name} = v()
```

Now `id` is `"arch"` and `name` is `"Arch Linux"`. Three things you can do right away:

```elixir
# 1. Splice the unpacked variables straight into a shell command
echo "Running #{name} (#{id})"
Running Arch Linux (arch)

# 2. Branch on the distro ID cleanly
case id do
  "arch" -> "pacman -Syu"
  "ubuntu" -> "apt update && apt upgrade"
  "fedora" -> "dnf upgrade"
  other -> "unknown distro: #{other}"
end
=> "pacman -Syu"

# 3. Re-match another key later from the stashed map or v()
os = ~o(cat /etc/os-release) |> kv()
%{"HOME_URL" => url} = os
url
=> "https://archlinux.org/"
```

### 2. Destructuring Command Results

Match `status: 0` directly to turn a command into a built-in assertion:

```elixir
%{status: 0, out: out} = ~p(git status --short)
=> %Alchemsh.Result{status: 0, out: nil, argv: ["/bin/sh", "-c", "git status --short"], streamed: true}
```

If you run that outside a git repo, `git` exits `128` and the match fails immediately with `no match of right hand side value: %Alchemsh.Result{status: 128, ...}` -- no silent continuation like a Bash script that forgot `set -e`.

Three things you can do with result pattern matching:

```elixir
# 1. Match specific non-zero exit codes in a case expression
case ~p(grep -q "TODO" README.md) do
  %{status: 0} -> "found TODOs"
  %{status: 1} -> "no TODOs found"
  %{status: code} -> "grep error: #{code}"
end

# 2. Assert a command succeeds AND capture its output string cleanly with ~o()
out = ~o(git status --short)
lines(out) |> Enum.count()

# 3. Combine with retry/3 to assert eventual success
%{status: 0} = retry(3, [backoff: 500], fn -> ~p(curl -sf https://example.com) end)
```

### 3. Destructuring Lists (`[head | tail]`)

Every non-empty list in Elixir can be split into its first element (`head`) and the remaining list (`tail`) with `[head | tail]`. (Note: the `|` inside `[...]` is Elixir's list cons operator, NOT a shell pipe -- `alchemsh` tracks bracket nesting so it never confuses the two.)

```elixir
[newest | older] = ~o(ls -t) |> lines()
=> ["mix.exs", "README.md", "AGENTS.md", "Makefile", "LICENSE"]
```

Now `newest` is `"mix.exs"` and `older` is `["README.md", "AGENTS.md", "Makefile", "LICENSE"]`. If the directory were empty (`[]`), the match would fail cleanly instead of letting you accidentally operate on an empty string.

Three things you can do with `newest` and `older`:

```elixir
# 1. Inspect the most recently modified file immediately
head -n 20 #{newest}

# 2. Grab the top 2 newest files in one match
[first, second | rest] = ~o(ls -t) |> lines()
diff -u #{second} #{first}

# 3. Keep the 5 newest backup files and delete the rest safely
[newest | older] = ~o(ls -t /tmp/backups) |> lines()
to_delete = Enum.drop([newest | older], 5)
echo "Would delete #{length(to_delete)} old backups"
```

### 4. Destructuring Raw Binary File Headers

This is where shell users' jaws usually drop. Elixir can pattern-match **individual bytes and bit widths** directly out of binary files using `<<...>>`:

```elixir
<<0x7F, "ELF", class, _::binary>> = File.read!("/bin/ls")
```

Here is what that single line asserts and extracts:
- `0x7F` -- byte 0 must be hex `7F`
- `"ELF"` -- bytes 1..3 must be the ASCII bytes `E`, `L`, `F`
- `class` -- bind byte 4 as an unsigned integer (`1` = 32-bit, `2` = 64-bit)
- `_::binary` -- ignore all remaining bytes in the file

If `/bin/ls` were a shell script instead of an ELF binary, this would immediately raise `MatchError`. When it succeeds, `class` is bound to `2`. Three things you can do with binary matching:

```elixir
# 1. Decode the ELF architecture class and endianness (byte 5: 1 = little, 2 = big)
<<0x7F, "ELF", class, endian, _::binary>> = File.read!("/bin/ls")
%{bits: if(class == 2, do: 64, else: 32), endian: if(endian == 1, do: :little, else: :big)}
=> %{bits: 64, endian: :little}

# 2. Read pixel dimensions straight out of a PNG header (big-endian 32-bit ints)
<<0x89, "PNG", 13, 10, 26, 10, _::binary-size(8), width::32, height::32, _::binary>> = File.read!("screenshot.png")
"#{width}x#{height}"
=> "1920x1080"

# 3. Visually inspect the first 64 bytes of any binary with alchemsh's built-in hexdump()
File.read!("/bin/ls") |> hexdump(limit: 64) |> IO.puts()
00000000  7f 45 4c 46 02 01 01 00  00 00 00 00 00 00 00 00  |.ELF............|
00000010  03 00 3e 00 01 00 00 00  ...
```

*(Bonus: If you already have a variable `expected = 2` and want to match against its existing value instead of rebinding it, prefix it with the pin operator `^`: `<<0x7F, "ELF", ^expected, _::binary>> = File.read!("/bin/ls")`.)*

---

## 5. Going Back and Forth Between Shell and Elixir

In `alchemsh`, shell commands and Elixir code live in the same session, sharing the same working directory, environment, and variables. Here is every bridge between the two worlds.

### Shell -> Elixir (Running Commands Inside Elixir)

| Syntax | Returns | On non-zero exit | Best used for |
| --- | --- | --- | --- |
| `$(cmd)` or `` `cmd` `` | Stdout string (trailing `\n` stripped) | Raises `Alchemsh.Error` (default) | Quick assignments and standalone calls (`sha = $(git rev-parse --short HEAD)`) |
| `~o(cmd)` | Stdout string (trailing `\n` stripped) | Raises `Alchemsh.Error` (default) | Inside `\|>` pipelines, `fn` blocks, pattern matches, and when interpolating `#{var}` into `cmd` |
| `~p(cmd)` | `%Alchemsh.Result{status, out, argv, streamed}` | Never raises (check `res.status`) | Inspecting exit codes, `case` branching, and `retry/3` |
| `$[cmd]` or `~x(cmd)` | `nil` (runs in foreground straight to terminal) | Prints normally; sets `$?` | Forcing a Unix command, or running side-effecting commands inside loops |

Examples in action:

```elixir
# Quick capture with $(...)
sha = $(git rev-parse --short HEAD)
=> "a4f91c2"

# Capture inside a pipeline or anonymous function with ~o(...) -- supports #{var} interpolation!
dirs = glob("/var/tank/projects/*") |> Enum.filter(&File.dir?/1)
dirs |> pmap(&%{dir: Path.basename(&1), branch: ~o(git -C "#{&1}" branch --show-current)}) |> table() |> IO.puts()

# Inspect exit status without raising via ~p(...)
res = ~p(test -f mix.exs)
res.status == 0
=> true

# Run a command interactively in the foreground via $[...] or ~x(...)
$[ls -la]
Enum.each(["api", "web"], fn dir -> ~x(git -C #{dir} status --short) end)
```

> **Tip (`~o(...)` vs `$(...)`):** `$(cmd)` and `$VAR` are rewritten by `alchemsh`'s preprocessor on standalone Elixir expressions (like `x = $(whoami)`, `String.trim($(hostname))`, `Enum.take($PATH, 5)`). Whenever your line uses Elixir syntax blocks like `|>`, `%{...}`, `fn ... end`, or `case ... end`, prefer `~o(cmd)` / `~p(cmd)` / `~x(cmd)` -- they are native Elixir sigils and work everywhere without exception.

### Elixir -> Shell (Pushing Elixir Values Into Commands)

Inside any shell command, you have two splice operators:

#### `#{expr}` -- Splice a Single Value

Evaluates an Elixir expression and inserts its string representation (bare or inside double quotes):

```elixir
tag = "v0.3.0"
echo "releasing #{tag}"
releasing v0.3.0

echo "2 + 2 is #{2 + 2}"
2 + 2 is 4
```

If `expr` evaluates to a list, `#{expr}` refuses with an error (`cannot expand a list in #{}; use @{...} to splat`) so you never accidentally smash a list into one broken argument.

#### `@{expr}` -- Splat a List Into Separate Arguments

Evaluates an Elixir list and passes **each element as its own shell argument**, preserving spaces inside filenames:

```elixir
files = ["my report.txt", "q4 notes.txt"]
wc -l @{files}
```

Unlike Bash's unquoted `$(...)` or `$files` (which splits `"my report.txt"` into `"my"` and `"report.txt"` unless you wrestle with `IFS` and arrays), `@{files}` hands `wc` two intact arguments: `"my report.txt"` and `"q4 notes.txt"`.

One helpful detail: `#{...}` and `@{...}` evaluate against your bound variables and standard Elixir modules (`Enum`, `Path`, `String`, `File`), so bind auto-imported helpers like `glob(...)` to a variable first:

```elixir
ex_files = glob("lib/**/*.ex")
wc -l @{ex_files}

# Standard library modules work directly inside @{...} too:
wc -l @{Path.wildcard("lib/alchemsh/p*.ex")}
```

### Environment Variables and `$PATH` Manipulation

In Elixir expressions, `$VAR` reads from the session environment and `$VAR = value` writes to both the session and the OS environment (so child processes immediately see the change):

```elixir
$APP_ENV = "staging"
=> "staging"

echo $APP_ENV
staging
```

Best of all, `$PATH` (and any variable ending in `PATH`, like `$MANPATH` or `$PYTHONPATH`) is exposed as a **real Elixir list** -- and automatically joined with `:` when exported to Unix programs:

```elixir
# Inspect the first 5 entries
Enum.take($PATH, 5)
=> ["/home/you/.local/bin", "/usr/local/sbin", "/usr/local/bin", "/usr/bin", "/bin"]

# Prepend a directory (no colon gymnastics!)
$PATH = ["/opt/mybin" | $PATH]

# Deduplicate $PATH in place
$PATH = Enum.uniq($PATH)

# Remove directories that do not exist on disk
$PATH = Enum.filter($PATH, &File.dir?/1)

# Need to pipe $PATH with |>? Bind it to a variable first (or call Alchemsh.get_env("PATH"))
paths = $PATH
paths |> Enum.filter(&String.contains?(&1, "local"))
=> ["/home/you/.local/bin", "/usr/local/sbin", "/usr/local/bin"]
```

---

## 6. Bash-to-alchemsh Rosetta Stone

| Task | Bash / jq / awk / xargs | `alchemsh` |
| --- | --- | --- |
| First 5 lines as data | `ls \| head -n 5` | `ls \| lines \|> Enum.take(5)` |
| Filter matching lines | `ps aux \| grep beam` | `ps aux \| lines \|> Enum.filter(&String.contains?(&1, "beam"))` |
| Count matching lines | `ps aux \| grep -c '[b]eam'` | `ps aux \| lines \|> Enum.count(&String.contains?(&1, "beam"))` |
| Frequency histogram | `git log --format="%an" \| sort \| uniq -c \| sort -rn` | `git log --format="%an" \| lines \|> Enum.frequencies() \|> Enum.sort_by(&elem(&1, 1), :desc)` |
| Parse JSON field | `jq -r '.name' package.json` | `cat package.json \|> from_json() \|> Map.get("name")` |
| Filter JSON array to table | `gh repo list ... \| jq ... \| column -t` | `gh repo list --limit 10 --json name,visibility \|> from_json() \|> table() \|> IO.puts()` |
| Parse JSONL / NDJSON logs | `jq -c 'select(.level=="error")' app.jsonl` | `cat app.jsonl \|> jsonl() \|> Enum.filter(&(&1["level"] == "error"))` |
| Parse CSV safely (quoted commas) | *(breaks in `awk -F,`, needs Python)* | `cat data.csv \|> csv() \|> table() \|> IO.puts()` |
| Parse `KEY=VALUE` config | `grep ^ID= /etc/os-release \| cut -d= -f2` | `cat /etc/os-release \|> kv() \|> Map.get("ID")` |
| Extract columns via regex | `ps aux \| awk '{print $1, $2, $3}'` | `ps aux \|> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\S+)/) \|> table() \|> IO.puts()` |
| Find files larger than 1 MB | `find . -type f -size +1M` | `glob("**/*") \|> Enum.filter(&(File.regular?(&1) and File.stat!(&1).size > 1_000_000))` |
| Lazy early-stop on huge `find` | `find . -name '*.ex' \| head -n 10` | `find . -type f \| stream \|> Stream.filter(&String.ends_with?(&1, ".ex")) \|> Enum.take(10)` |
| Run across items in parallel | `printf ... \| xargs -P 8 -I {} ...` | `items \|> pmap(&~o(git -C "#{&1}" branch --show-current))` |
| Retry a flaky command | `for i in 1 2 3; do cmd && break; sleep $i; done` | `retry(3, [backoff: 500], fn -> ~p(curl -sf https://example.com) end)` |
| Safe filenames with spaces | `find . -name '*.txt' -print0 \| xargs -0 wc -l` | `wc -l @{Path.wildcard("**/*.txt")}` |
| Prepend + dedup `PATH` | `case ":$PATH:" in ...` | `$PATH = Enum.uniq(["/opt/bin" \| $PATH])` |
| Cache slow CLI call for 5 min | *(manual `/tmp` file + `mtime` check)* | `memo(:repos, [ttl: 300_000], fn -> ~o(gh repo list --json name) \|> from_json() end)` |

### Worked Recipes

#### Recipe 1: Top 5 largest Elixir source files by line count (computed in parallel)

```elixir
top = glob("lib/**/*.ex") |> pmap(&%{file: Path.basename(&1), lines: File.read!(&1) |> lines() |> length(), bytes: File.stat!(&1).size}) |> Enum.sort_by(&(&1.lines), :desc) |> Enum.take(5)
=> [
  %{bytes: 25940, file: "executor.ex", lines: 814},
  %{bytes: 18720, file: "expand.ex", lines: 619},
  %{bytes: 16810, file: "proc.ex", lines: 536},
  %{bytes: 15290, file: "store.ex", lines: 479},
  %{bytes: 13180, file: "text.ex", lines: 459}
]
```

What you can do with `top`:

```elixir
# 1. Print it as a clean table
top |> table() |> IO.puts()
bytes | file        | lines
------+-------------+------
25940 | executor.ex | 814
18720 | expand.ex   | 619
16810 | proc.ex     | 536
15290 | store.ex    | 479
13180 | text.ex     | 459
=> :ok

# 2. Sum the lines across those top 5 files
top |> Enum.map(&(&1.lines)) |> Enum.sum()
=> 2907

# 3. Write a JSON report directly to disk
File.write!("/tmp/top5.json", to_json(top))
=> :ok
```

#### Recipe 2: Top 5 CPU-consuming processes from `ps aux`

```elixir
procs = ~o(ps aux) |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\S+)\s+(?<mem>\S+).*?(?<cmd>\S+)$/) |> Enum.sort_by(&(String.to_float(&1["cpu"])), :desc) |> Enum.take(5)
=> [
  %{"cmd" => "beam.smp", "cpu" => "4.2", "mem" => "1.1", "pid" => "18421", "user" => "osintowl"},
  %{"cmd" => "firefox", "cpu" => "2.8", "mem" => "6.4", "pid" => "4210", "user" => "osintowl"},
  ...
]
```

What you can do with `procs`:

```elixir
# 1. Display as an aligned table
procs |> table() |> IO.puts()

# 2. Grab just the PIDs exceeding 2.0% CPU
procs |> Enum.filter(&(String.to_float(&1["cpu"]) > 2.0)) |> Enum.map(&(&1["pid"]))
=> ["18421", "4210"]

# 3. Group all processes by user and count them
~o(ps aux) |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+/) |> Enum.frequencies_by(&(&1["user"]))
```

#### Recipe 3: Parallel git status dashboard across all repos in a workspace

```elixir
repos = glob("/var/tank/projects/*") |> Enum.filter(&File.dir?(Path.join(&1, ".git")))
summary = pmap(repos, fn dir -> %{repo: Path.basename(dir), branch: ~o(git -C "#{dir}" branch --show-current), dirty: ~o(git -C "#{dir}" status --short) |> lines() |> length()} end)
=> [
  %{branch: "main", dirty: 0, repo: "alchemsh"},
  %{branch: "feat/cache", dirty: 3, repo: "api-server"},
  %{branch: "main", dirty: 1, repo: "dotfiles"}
]
```

What you can do with `summary`:

```elixir
# 1. Show only dirty repos in a table
summary |> Enum.filter(&(&1.dirty > 0)) |> table() |> IO.puts()
branch     | dirty | repo
-----------+-------+-----------
feat/cache | 3     | api-server
main       | 1     | dotfiles
=> :ok

# 2. Stash the result in session ETS memory so you can pull it back later even after running 50 other commands
stash(:repo_summary, summary)
fetch(:repo_summary) |> Enum.count(&(&1.dirty == 0))
=> 1
```

#### Recipe 4: Cache an expensive CLI query for 5 minutes with `memo/3`

```elixir
repos = memo(:gh_repos, [ttl: 300_000], fn -> ~o(gh repo list --limit 50 --json name,visibility,updatedAt) |> from_json() end)
```

The first call runs `gh`; every call for the next 5 minutes returns instantly from in-memory ETS. Force a refresh anytime with `memo(:gh_repos, [ttl: 300_000, force: true], fn -> ... end)` or evict it with `unmemo(:gh_repos)`.

---

## 7. When Something Goes Wrong

You will make typos, forget whether a map has string keys or atom keys, forget to assign a slow query to a variable, or accidentally write an infinite loop. `alchemsh` gives you five interactive tools to recover cleanly without losing your place.

### 1. `v()` -- Grab the Last Elixir Value

Forgot to assign the result of a 10-second `pmap` or `gh` query to a variable? `v()` returns the last evaluated Elixir value immediately:

```elixir
gh repo list --limit 30 --json name,visibility,stargazerCount |> from_json()
# Oops, forgot `repos = ...`! Grab it without re-running gh:
repos = v()
repos |> Enum.count()
=> 30

# Or stash it into session ETS storage
stash(:repos, v())
```

### 2. `last_result()` -- Inspect the Last Shell Command

Returns the `%Alchemsh.Result{status, out, argv, streamed}` struct from your most recent shell command, showing its exit code and the exact `argv` executed after variable and glob expansion:

```elixir
ls nonexistent_file
ls: cannot access 'nonexistent_file': No such file or directory

last_result()
=> %Alchemsh.Result{status: 2, out: nil, argv: ["/bin/sh", "-c", "ls nonexistent_file"], streamed: true}
```

### 3. `h` -- Built-In Offline Documentation

You never need to leave your terminal to remember argument order or options. `h` prints Elixir's built-in docs for any module or function:

```elixir
h Enum.group_by
# Prints full signature, description, and examples for Enum.group_by/2 and Enum.group_by/3

h Enum.sort_by
h String.split
h Path
```

### 4. `i` -- Inspect Any Value's Type and Shape

Not sure why `m.id` failed with `KeyError`, or whether a value is a list, binary, map, or struct? Call `i`:

```elixir
os = ~o(cat /etc/os-release) |> kv()
i os
# Term
#   %{"ID" => "arch", "NAME" => "Arch Linux", ...}
# Data type
#   Map
# Reference modules
#   Map

i File.stat!("mix.exs")
# Data type
#   File.Stat
# Reference modules
#   File.Stat, Map
```

Seeing `Data type: Map` with `"ID" => ...` tells you immediately: "those keys are strings, so I need `os["ID"]`, not `os.ID`."

### 5. `Ctrl-C` Kills Runaway Elixir Loops Without Losing Your Session

What if you accidentally evaluate an infinite loop or try to realize an infinite stream?

```elixir
important = "do not lose me"
Stream.cycle([1, 2, 3]) |> Enum.to_list()
# Press Ctrl-C!
^C
```

`alchemsh` runs every interactive Elixir expression inside an isolated worker process monitored by `alchemsh_exec`. When you press `Ctrl-C`, `alchemsh` kills only the runaway worker, prints `^C`, sets `$?` to `130`, and restores your session state untouched:

```elixir
important
=> "do not lose me"
```

Your variables, `$PATH`, working directory, aliases, and ETS `stash()` entries are all still right where you left them.

### Quick First-Week Troubleshooting Table

| Symptom | Cause | Fix |
| --- | --- | --- |
| `KeyError: key :id not found` | Using dot access (`m.id`) on a string-keyed map (from `from_json`, `csv`, `kv`, `regex_table`) | Use brackets: `m["id"]` or `m["ID"]` |
| Output shows literal `\n` inside quotes | `table()` / `hexdump()` returns a string, and the REPL prints strings with `inspect` | Pipe into `\|> IO.puts()` |
| Syntax error on `x = cat file \|> kv()` | Bare shell commands are not valid on the right side of Elixir `=` | Use `~o(...)`: `x = ~o(cat file) \|> kv()`, or run `cat file \|> kv()` then `x = v()` |
| `cannot expand a list in #{}` | Passed a list to `#{files}` in a shell command | Use splat syntax: `@{files}` |
| `Alchemsh.Error: command exited 1` | `~o(cmd)` and `$(cmd)` raise on non-zero exit by default | Use `~p(cmd)` to inspect `res.status`, or disable globally with `Alchemsh.config(raise_on_error: false)` |
| Forgot the name of an `Enum` or `String` function | New to Elixir stdlib | Run `h Enum` or `h String`, or press `Tab` after `Enum.` / `String.` |
