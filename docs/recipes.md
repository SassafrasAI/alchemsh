# alchemsh Recipes and Cookbook

Practical, copy-pasteable pipelines and patterns for using `alchemsh` as both a daily Unix shell and a live Elixir/OTP workbench.

Every recipe below uses auto-imported helpers from `Alchemsh.Helpers`, `Alchemsh.Sigils`, and `Alchemsh`, plus Elixir's standard library. Every example is structured as a progression: run the command, inspect the exact Elixir data shape you get back, and then filter, transform, export, or act on it.

## Quick Interop Cheat Sheet

Before diving into recipes, keep these four bridges between Unix and Elixir in mind:

| Syntax | Direction | What it produces |
| --- | --- | --- |
| `cmd \|> Elixir.fn()` | Shell -> Elixir | Captures `cmd` stdout (trailing newline stripped) and pipes the binary into Elixir |
| `cmd \| lines \|> ...` | Shell -> Elixir | Splits stdout into a list of line strings |
| `cmd \| stream \|> ...` | Shell -> Elixir | Lazy pull-driven `Stream` of lines backed by an isolated Erlang port |
| `~o(cmd)` / `$(cmd)` | Shell -> Elixir | Captures stdout string inside Elixir (raises `Alchemsh.Error` on non-zero exit unless `raise_on_error: false`) |
| `~p(cmd)` / `Alchemsh.run/1` | Shell -> Elixir | Returns `%Alchemsh.Result{status, out, argv, streamed}` without raising |
| `~x(cmd)` / `$[cmd]` | Shell -> Elixir | Runs `cmd` in the foreground and returns `nil` |
| `cmd "#{expr}"` / `cmd @{list}` | Elixir -> Shell | `#{expr}` splices one value into a shell word; `@{list}` splats a list into separate arguments |

Two REPL habits that pay off immediately:
- End any display pipeline with `|> show()` instead of `|> table() |> IO.puts()`. `show()` prints a clean aligned table (or raw text for `hexdump`/`logs`), truncates huge cells to 64 chars (`show(max_col: :infinity)` for full text), suppresses noisy REPL `inspect` output, AND still returns the original structured data so `v()` and variable bindings keep the real Elixir list or map.
- Use the terse shell-data helpers (`stat`, `cols`, `where`, `pick`, `pluck`, `top`, `bottom`, `tally`) for 1-line queries, and drop into full `Enum`/`Stream`/OTP whenever you want custom transformations.

## Contents

1. [Filesystem, Disk Triage, and Binary Forensics](#1-filesystem-disk-triage-and-binary-forensics)
2. [Structured Data Pipelines (`kv`, `csv`, `jsonl`, `from_json`, `regex_table`)](#2-structured-data-pipelines-kv-csv-jsonl-from_json-regex_table)
3. [Concurrent Multi-Repo and Parallel Ops (`pmap`, `retry`, `memo`, `stash`)](#3-concurrent-multi-repo-and-parallel-ops-pmap-retry-memo-stash)
4. [OTP-Supervised Dev Services and Watchers (`supervise`, `logs`, `on_change`)](#4-otp-supervised-dev-services-and-watchers-supervise-logs-on_change)
5. [Portable SSH and Fleet Automation (`alchemsh ssh`, `ssh_run`, `ssh_stream`, `ssh_map`)](#5-portable-ssh-and-fleet-automation-alchemsh-ssh-ssh_run-ssh_stream-ssh_map)
6. [Live Distributed BEAM Debugging](#6-live-distributed-beam-debugging)
7. [Hex Packages, Personal Toolkits, and Hot-Reloading (`Alchemsh.deps`, `lib/`, `reload`)](#7-hex-packages-personal-toolkits-and-hot-reloading-alchemshdeps-lib-reload)
8. [Project Switching with Trusted Auto-Env (`trust` / `untrust`)](#8-project-switching-with-trusted-auto-env-trust--untrust)

---

## 1. Filesystem, Disk Triage, and Binary Forensics

### 1.1 Top-N Largest Files via `stat/1`

**Problem:** Find the biggest files in a project or directory tree without fighting `du`/`sort`/`awk` flag differences across Linux and macOS, and keep the paths as structured data for follow-up inspection.

**Step 1 -- One-line triage with `stat`, `where`, `top`, and `show`:**

```elixir
top_files = stat("**/*") |> where(:type, :regular) |> top(10, :size) |> pick([:name, :size, :mtime]) |> show()
```

Or pipe any Unix command straight into `stat()`:

```elixir
ls | lines |> stat() |> where(:size, &(&1 > 1000)) |> top(5, :size) |> show()
```

**Data shape returned:** `top_files` (and `v()`) is a list of maps:
```elixir
[
  %{mtime: "2026-12-11 22:30:00", name: "priv/alchemsh.escript", size: 1_825_730},
  %{mtime: "2026-12-11 22:10:00", name: "priv/alchemsh_exec", size: 41_216}
]
```

**Step 2 -- Slice, sum, or act on the result:**

```elixir
# Total size of those 10 files in MB
top_files |> pluck(:size) |> Enum.sum() |> then(&Float.round(&1 / 1_048_576, 2))

# Inspect just the files over 1 MB using Unix `file` via @{} list splatting
big = top_files |> where(:size, &(&1 > 1_048_576)) |> pluck(:name)
file @{big}
```

---

### 1.2 Group Disk Usage by File Extension

**Problem:** See which file types (`.beam`, `.log`, `.png`, `.json`, etc.) are eating disk space in a repository or build directory.

**Step 1 -- Group by extension and summarize into a table:**

```elixir
by_ext =
  glob("**/*")
  |> Enum.filter(&File.regular?/1)
  |> Enum.group_by(fn path ->
    case Path.extname(path) do
      "" -> "(none)"
      ext -> String.downcase(ext)
    end
  end)
  |> Enum.map(fn {ext, paths} ->
    total = Enum.sum_by(paths, &File.stat!(&1).size)
    %{
      ext: ext,
      files: length(paths),
      total_kb: Float.round(total / 1024, 1),
      avg_kb: Float.round(total / max(length(paths), 1) / 1024, 1)
    }
  end)
  |> Enum.sort_by(& &1.total_kb, :desc)

by_ext |> Enum.take(15) |> table() |> IO.puts()
```

**Data shape returned:** A list of summary maps sorted by `total_kb` descending:
```elixir
[
  %{avg_kb: 2394.4, ext: ".escript", files: 1, total_kb: 2394.4},
  %{avg_kb: 11.2, ext: ".ex", files: 34, total_kb: 380.8}
]
```

**Step 2 -- Export a JSON disk audit report or drill into one extension:**

```elixir
# Save the summary as JSON
File.write!("/tmp/disk_by_ext.json", to_json(by_ext))

# Drill into the top offending extension
top_ext = hd(by_ext).ext
glob("**/*#{top_ext}") |> Enum.take(5)
```

---

### 1.3 Lazy `stream` Scanning of Huge Directory Trees

**Problem:** `glob("**/*")` or `cmd | lines` materializes the full list in memory before the next stage runs. On a multi-million-file mount (`/var`, `/nix/store`, `node_modules`), you want constant memory and instant short-circuiting as soon as you find what you need.

`cmd | stream` runs the subprocess in an isolated pull-driven owner process. The moment `Enum.take/2` or `Enum.find/2` finishes, `alchemsh` closes the port and terminates the producer immediately.

**Step 1 -- Stop after the first 10 large files without walking the whole tree:**

```elixir
find /var/log -type f 2>/dev/null | stream
|> Stream.map(fn path ->
  case File.stat(path) do
    {:ok, %{size: size}} -> {:ok, %{mb: Float.round(size / 1_048_576, 2), path: path}}
    _ -> :skip
  end
end)
|> Stream.filter(&match?({:ok, %{mb: mb}} when mb >= 10.0, &1))
|> Stream.map(fn {:ok, row} -> row end)
|> Enum.take(10)
|> tap(&(table(&1) |> IO.puts()))
```

**Data shape returned:** At most 10 maps (`%{mb: float, path: string}`). `find` is killed immediately after match #10.

**Step 2 -- Stream-search huge logs for the first 5 unique error classes:**

```elixir
find /var/log -name "*.log" -type f 2>/dev/null | stream
|> Stream.flat_map(fn path ->
  case File.open(path, [:read]) do
    {:ok, io} ->
      File.close(io)
      File.stream!(path) |> Stream.map(&{path, &1})

    _ ->
      []
  end
end)
|> Stream.filter(fn {_path, line} -> String.contains?(line, "ERROR") end)
|> Stream.map(fn {path, line} -> %{file: Path.basename(path), line: String.trim(line)} end)
|> Enum.take(5)
|> table()
|> IO.puts()
```

---

### 1.4 Binary Forensics with `hexdump/2` and Bitstring Pattern Matching

**Problem:** Quickly inspect file headers, verify binary formats, or classify unknown files by magic bytes using Elixir's native binary pattern matching alongside canonical hex dumps.

**Step 1 -- Inspect raw bytes with `hexdump/2`:**

`hexdump/2` accepts either a binary or `%Alchemsh.Result{}` and supports `limit:` (default `512`, or `:infinity`) and `width:` (default `16`).

```elixir
File.read!("priv/alchemsh_exec") |> hexdump(limit: 64) |> IO.puts()
```

Output shape (plain ASCII string):
```text
00000000  7f 45 4c 46 02 01 01 00  00 00 00 00 00 00 00 00  |.ELF............|
00000010  03 00 3e 00 01 00 00 00  40 24 00 00 00 00 00 00  |..>.....@$......|
00000020  40 00 00 00 00 00 00 00  b8 98 00 00 00 00 00 00  |@...............|
00000030  00 00 00 00 40 00 38 00  0d 00 40 00 1f 00 1e 00  |....@.8...@.....|
... (41152 more bytes)
```

You can also pipe a shell command straight into `hexdump/2`:

```elixir
head -c 32 /bin/sh |> hexdump(width: 8) |> IO.puts()
```

**Step 2 -- Decode ELF headers directly with Elixir bitstring pattern matching:**

```elixir
parse_elf = fn path ->
  case File.open(path, [:read, :binary], &IO.binread(&1, 20)) do
    {:ok, <<0x7F, "ELF", class, endian, _ver, _abi, _pad::binary-size(8), type::little-16, machine::little-16>>} ->
      %{
        path: path,
        bits: if(class == 2, do: 64, else: 32),
        endian: if(endian == 1, do: :little, else: :big),
        type: Map.get(%{1 => :rel, 2 => :exec, 3 => :dyn, 4 => :core}, type, type),
        machine: Map.get(%{0x3E => :x86_64, 0xB7 => :aarch64, 0xF3 => :riscv}, machine, machine)
      }

    _ ->
      nil
  end
end

glob("/usr/bin/*")
|> Enum.take(30)
|> Enum.map(parse_elf)
|> Enum.reject(&is_nil/1)
|> Enum.take(10)
|> table()
|> IO.puts()
```

**Step 3 -- Classify a directory of artifacts by magic bytes (ELF, PNG, ZIP, PDF, gzip, Shebang):**

```elixir
identify = fn path ->
  head =
    case File.open(path, [:read, :binary], &IO.binread(&1, 16)) do
      {:ok, bin} when is_binary(bin) -> bin
      _ -> <<>>
    end

  kind =
    case head do
      <<0x7F, "ELF", _::binary>> -> :elf
      <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>> -> :png
      <<"PK", 0x03, 0x04, _::binary>> -> :zip
      <<"%PDF-", ver::binary-size(3), _::binary>> -> "pdf-#{ver}"
      <<0x1F, 0x8B, _::binary>> -> :gzip
      <<"#!", _::binary>> -> :script
      _ -> :other
    end

  %{file: Path.basename(path), kind: kind, bytes: File.stat!(path).size}
end

glob("*")
|> Enum.filter(&File.regular?/1)
|> Enum.map(identify)
|> tap(&(table(&1) |> IO.puts()))
```

**Next step:** Filter mismatched extensions (for example, files claiming to be `.png` whose `kind != :png`):

```elixir
v() |> Enum.filter(fn %{file: f, kind: k} -> String.ends_with?(f, ".png") and k != :png end)
```

---

### 1.5 Safe Batch Renaming (Preview First, Execute Second, Rollback Ready)

**Problem:** Rename a batch of files (normalizing spaces to underscores, lowercasing, adding dates/prefixes) without risking data loss from a mistyped `sed` or `for` loop.

**Step 1 -- Build a rename plan, check for collisions, and preview with `table()`:**

```elixir
plan =
  glob("*.JPG")
  |> Enum.map(fn src ->
    base = Path.basename(src)
    clean =
      base
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "_")
      |> String.replace(~r/_+/, "_")

    %{from: base, to: clean}
  end)
  |> Enum.reject(&(&1.from == &1.to))

# Verify no two sources map to the same destination
dupes = plan |> Enum.frequencies_by(& &1.to) |> Enum.filter(fn {_, n} -> n > 1 end)
IO.puts("Planned renames: #{length(plan)}, collisions: #{length(dupes)}")
plan |> table() |> IO.puts()
```

**Step 2 -- Stash the plan so you can undo if needed, then execute:**

You can splice single filenames into shell commands via `#{}` inside `~x(...)` (quoting with `Alchemsh.Quote.sh/1` so spaces and special characters are always safe) or call `File.rename!/2` directly:

```elixir
stash(:last_rename_plan, plan)

# Execute safely via `mv -n` (no-clobber) using Elixir interpolation
for %{from: src, to: dst} <- plan do
  ~x(mv -n #{Alchemsh.Quote.sh(src)} #{Alchemsh.Quote.sh(dst)})
end
```

You can also test a single rename interactively at the shell prompt using `#{}` directly on a bound variable:

```elixir
%{from: src, to: dst} = hd(plan)
mv -v "#{src}" "#{dst}"
```

**Step 3 -- Roll back the entire batch from the stash:**

```elixir
for %{from: src, to: dst} <- fetch(:last_rename_plan, []) do
  ~x(mv -n #{Alchemsh.Quote.sh(dst)} #{Alchemsh.Quote.sh(src)})
end
```

---

## 2. Structured Data Pipelines (`kv`, `csv`, `jsonl`, `from_json`, `regex_table`)

All five parsers accept either a raw binary string or `%Alchemsh.Result{}`, so they work equally well after `cmd |> parser()`, `File.read!("...") |> parser()`, or `ssh_run(...) |> parser()`.

### 2.1 Deep Walkthrough: `cat /etc/os-release |> kv()`

**Problem:** Parse Unix `KEY=VALUE` or `Key: Value` files (`/etc/os-release`, `.env`, `git config`, `systemd` unit files, `lscpu`, `/proc/meminfo`, HTTP headers) into native maps you can pattern match, filter, export, and compare across hosts.

`kv/2` strips blank lines, skips `#` comments, strips matching surrounding single or double quotes, and auto-detects `=` vs `:` per line (override with `sep: "="` or `sep: ":"`).

**Step 1 -- Parse and inspect the map:**

```elixir
os = cat /etc/os-release |> kv()
```

**Data shape returned:** A string-keyed Elixir map:
```elixir
%{
  "ANSI_COLOR" => "38;2;23;147;209",
  "BUILD_ID" => "rolling",
  "HOME_URL" => "https://archlinux.org/",
  "ID" => "arch",
  "NAME" => "Arch Linux",
  "PRETTY_NAME" => "Arch Linux"
}
```

**Step 2 -- Pattern match and destructure directly:**

```elixir
%{"ID" => distro, "PRETTY_NAME" => pretty} = os
"Running #{pretty} (id=#{distro})"
```

**Step 3 -- Filter keys and render as a two-column table:**

```elixir
os
|> Enum.filter(fn {k, _v} -> String.ends_with?(k, "_URL") or k in ["ID", "PRETTY_NAME"] end)
|> Enum.sort()
|> Enum.map(fn {k, v} -> %{key: k, value: v} end)
|> table()
|> IO.puts()
```

**Step 4 -- Export to JSON (file or stdout):**

```elixir
os |> Map.take(["ID", "VERSION_ID", "PRETTY_NAME"]) |> to_json()
# => "{\"ID\":\"arch\",\"PRETTY_NAME\":\"Arch Linux\"}"

File.write!("/tmp/host-os.json", to_json(os))
```

**Step 5 -- Use `kv()` inside `~/.config/alchemsh/init.exs` for distro-aware aliases:**

```elixir
os = if File.regular?("/etc/os-release"), do: File.read!("/etc/os-release") |> kv(), else: %{}

case os["ID"] do
  "arch" -> Alchemsh.alias("pkg-up", "sudo pacman -Syu")
  id when id in ["ubuntu", "debian"] -> Alchemsh.alias("pkg-up", "sudo apt update && sudo apt upgrade")
  "fedora" -> Alchemsh.alias("pkg-up", "sudo dnf upgrade")
  _ -> :ok
end
```

**Step 6 -- Compare `/etc/os-release` across a whole fleet in one pipeline:**

```elixir
ssh_map(["web1", "web2", "db1", "worker1"], "cat /etc/os-release")
|> Enum.map(fn
  %{host: host, status: 0, out: out} ->
    info = kv(out)
    %{host: host, id: info["ID"], version: info["VERSION_ID"] || info["BUILD_ID"], name: info["PRETTY_NAME"]}

  %{host: host, status: code} ->
    %{host: host, id: "error", version: "exit #{code}", name: ""}
end)
|> table()
|> IO.puts()
```

**Bonus -- Colon-delimited system info (`/proc/meminfo`, `lscpu`):**

```elixir
mem = cat /proc/meminfo |> kv(sep: ":")
Map.take(mem, ["MemTotal", "MemFree", "MemAvailable", "Buffers", "Cached"])
```

---

### 2.2 Process Triage with `cols/2` (and `regex_table/2` for irregular text)

**Problem:** Turn columnar Unix tool output (`ps aux`, `df -h`, `docker ps`, `kubectl get pods`, `ss -tulpn`) into structured maps without brittle `awk '{print $2}'` field counting or hand-written regexes.

**Step 1 -- One-line triage with `cols()` (zero regex):**

`cols()` reads line 1 as headers and preserves spaces in the final column (`COMMAND`, `Mounted on`, etc.). `top()` automatically sorts numeric strings like `"12.4"` or `"85%"` numerically:

```elixir
# Top 10 memory and CPU consumers
procs = ps aux |> cols()
procs |> top(10, "%MEM") |> pick(["USER", "PID", "%MEM", "COMMAND"]) |> show()
procs |> top(10, "%CPU") |> pick(["USER", "PID", "%CPU", "COMMAND"]) |> show()

# Count processes per user
procs |> tally("USER") |> show()

# Works on df -h and docker ps (use wide: true when columns have internal spaces)
df -h |> cols() |> top(5, "Use%") |> show()
docker ps |> cols(wide: true) |> pick(["NAMES", "IMAGE", "STATUS"]) |> show()
```

**Step 2 -- Safely inspect and kill matching PIDs:**

```elixir
# Always inspect targets first
targets = procs |> where("COMMAND", ~r/stale_worker/) |> pick(["USER", "PID", "COMMAND"]) |> show()

# Extract PIDs with pluck() and splat into `kill` with @{}
pids = targets |> pluck("PID")
kill -TERM @{pids}
```

**Step 3 -- Need custom typed casting or irregular non-headered logs? Drop into `regex_table/2` + `Enum`:**

When the regex passed to `regex_table/2` contains named captures (`(?<name>...)`), `regex_table/2` returns a list of string-keyed maps and silently skips non-matching lines:

```elixir
typed =
  ps aux
  |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\d+\.\d+)\s+(?<mem>\d+\.\d+)\s+\d+\s+(?<rss>\d+)\s+\S+\s+(?<stat>\S+)\s+\S+\s+\S+\s+(?<cmd>.+)$/)
  |> Enum.map(fn row ->
    %{
      user: row["user"],
      pid: String.to_integer(row["pid"]),
      cpu: String.to_float(row["cpu"]),
      rss_mb: Float.round(String.to_integer(row["rss"]) / 1024, 1)
    }
  end)

typed
|> Enum.group_by(& &1.user)
|> Enum.map(fn {user, list} ->
  %{
    user: user,
    procs: length(list),
    cpu_pct: Float.round(Enum.sum_by(list, & &1.cpu), 1),
    rss_mb: Float.round(Enum.sum_by(list, & &1.rss_mb), 1)
  }
end)
|> top(10, :rss_mb)
|> show()
```

---

### 2.3 RFC-4180 CSV and TSV Analysis

**Problem:** Filter, aggregate, and convert CSV or TSV files (including quoted fields with embedded commas and newlines) without installing Python/pandas or fighting `awk -F,`.

`csv/2` options:
- `headers: true` (default) uses row 1 as map keys and returns a list of maps; `headers: false` returns a list of row lists.
- `delimiter: ","` (default); pass `delimiter: "\t"` for TSV or `delimiter: ";"` for semicolon-delimited exports.

**Step 1 -- Load and inspect a CSV:**

```elixir
sales = File.read!("sales.csv") |> csv()
sales |> Enum.take(5) |> table() |> IO.puts()
```

**Data shape returned:**
```elixir
[
  %{"amount" => "149.50", "region" => "us-east", "status" => "paid"},
  %{"amount" => "89.00", "region" => "eu-west", "status" => "refunded"}
]
```

**Step 2 -- Filter, cast numbers, and compute sums and averages by group:**

```elixir
summary =
  sales
  |> Enum.filter(&(&1["status"] == "paid"))
  |> Enum.group_by(& &1["region"])
  |> Enum.map(fn {region, rows} ->
    amounts = Enum.map(rows, &String.to_float(&1["amount"]))
    total = Enum.sum(amounts)
    count = length(amounts)
    %{
      region: region,
      orders: count,
      total: Float.round(total, 2),
      avg: Float.round(total / max(count, 1), 2)
    }
  end)
  |> Enum.sort_by(& &1.total, :desc)

summary |> table() |> IO.puts()
```

**Step 3 -- Parse a headerless TSV and write a cleaned CSV or JSON file:**

```elixir
# Headerless TSV -> positional row lists
rows = File.read!("metrics.tsv") |> csv(delimiter: "\t", headers: false)

# Export our aggregated summary to JSON
File.write!("summary.json", to_json(summary))

# Or write a transformed CSV directly
csv_lines =
  ["region,orders,total,avg" |
    Enum.map(summary, fn r -> "#{r.region},#{r.orders},#{r.total},#{r.avg}" end)]

File.write!("summary.csv", Enum.join(csv_lines, "\n") <> "\n")
```

---

### 2.4 JSONL / NDJSON Log Triage

**Problem:** Slice structured application logs, `alchemsh` history (`~/.alchemsh_history.jsonl`), or cloud audit streams in JSONL format to pinpoint failing endpoints and latency spikes.

**Step 1 -- Parse a JSONL file and inspect error entries:**

```elixir
events = File.read!("api.jsonl") |> jsonl()

errors = Enum.filter(events, fn e -> (e["status"] || 0) >= 500 end)
length(errors)
```

**Data shape returned:** List of decoded JSON maps from Elixir's stdlib `JSON.decode!/1`. Blank lines are skipped automatically.

**Step 2 -- Group errors by status + endpoint and compute counts and p95/average latency:**

```elixir
errors
|> Enum.group_by(fn e -> {e["status"], e["method"], e["path"]} end)
|> Enum.map(fn {{status, method, path}, group} ->
  durs = Enum.map(group, &(&1["duration_ms"] || 0)) |> Enum.sort()
  p95 = Enum.at(durs, trunc(length(durs) * 0.95)) || 0
  avg = Float.round(Enum.sum(durs) / max(length(durs), 1), 1)
  %{status: status, method: method, path: path, count: length(group), avg_ms: avg, p95_ms: p95}
end)
|> Enum.sort_by(& &1.count, :desc)
|> table()
|> IO.puts()
```

**Step 3 -- Audit your own `alchemsh` command history (which is stored as JSONL):**

```elixir
File.read!(Path.expand("~/.alchemsh_history.jsonl"))
|> jsonl()
|> Enum.filter(&(&1["status"] != 0))
|> Enum.take(-15)
|> Enum.map(fn e -> %{status: e["status"], ms: e["ms"], cwd: Path.basename(e["cwd"]), cmd: String.slice(e["cmd"], 0, 50)} end)
|> table()
|> IO.puts()
```

**Step 4 -- Stream multi-gigabyte JSONL files lazily without loading the whole file:**

```elixir
File.stream!("huge.jsonl")
|> Stream.map(&String.trim/1)
|> Stream.reject(&(&1 == ""))
|> Stream.map(&from_json/1)
|> Stream.filter(&(&1["level"] == "error"))
|> Enum.take(20)
|> table()
|> IO.puts()
```

---

### 2.5 GitHub CLI and JSON API Pipelines (`from_json` + `memo`)

**Problem:** Query `gh`, `kubectl`, `aws`, or `curl` JSON APIs repeatedly during an investigation without hammering rate limits or re-waiting for network round-trips.

**Step 1 -- Fetch, decode, and cache for 5 minutes with `memo/3`:**

```elixir
repos =
  memo(:gh_repos, [ttl: 300_000], fn ->
    ~o(gh repo list --limit 100 --json name,visibility,isArchived,pushedAt,stargazerCount,primaryLanguage)
    |> from_json()
  end)
```

**Data shape returned:** List of string-keyed maps returned by `gh`. Calling the same `memo(:gh_repos, ...)` expression again within `300_000` ms returns instantly from the in-memory ETS table.

**Step 2 -- Filter active repositories and print a clean summary table:**

```elixir
active =
  repos
  |> Enum.reject(& &1["isArchived"])
  |> Enum.map(fn r ->
    %{
      name: r["name"],
      vis: r["visibility"],
      lang: get_in(r, ["primaryLanguage", "name"]) || "-",
      stars: r["stargazerCount"],
      pushed: String.slice(r["pushedAt"] || "", 0, 10)
    }
  end)
  |> Enum.sort_by(& &1.pushed, :desc)

active |> Enum.take(15) |> table() |> IO.puts()
```

**Step 3 -- Generate a Markdown table or JSON report from the cached data:**

```elixir
md_rows =
  Enum.map(active, fn r ->
    "| #{r.name} | #{r.vis} | #{r.lang} | #{r.stars} | #{r.pushed} |"
  end)

report =
  Enum.join(["| Repo | Visibility | Language | Stars | Last Push |", "| --- | --- | --- | --- | --- |" | md_rows], "\n")

File.write!("/tmp/repos_report.md", report <> "\n")
```

Force a fresh fetch whenever you want via `memo(:gh_repos, [ttl: 300_000, force: true], fn -> ... end)` or `unmemo(:gh_repos)`.

---

## 3. Concurrent Multi-Repo and Parallel Ops (`pmap`, `retry`, `memo`, `stash`)

### 3.1 Auditing an Entire Workspace of Git Repos in Parallel

**Problem:** Check branch, dirty file count, ahead/behind status, and latest commit across dozens of git repositories in under a second instead of running a slow sequential `for` loop.

`pmap/3` maps concurrently via `Task.async_stream/3` with options:
- `concurrency:` (default `System.schedulers_online() * 2`)
- `timeout:` (default `30_000` ms)
- `ordered:` (default `true`)
- `on_error:` (`:raise` default, or `:tuple` returning `{:error, reason}` per failed item)

**Step 1 -- Fan out across every git repo in a workspace:**

```elixir
repo_audit =
  Path.expand("~/projects/*")
  |> glob()
  |> Enum.filter(&File.dir?(Path.join(&1, ".git")))
  |> pmap(fn dir ->
    q = Alchemsh.Quote.sh(dir)
    branch = ~o(git -C #{q} branch --show-current)
    dirty = ~o(git -C #{q} status --porcelain) |> lines() |> length()
    last = ~o(git -C #{q} log -1 --format="%h %cr %s")
    %{
      repo: Path.basename(dir),
      branch: if(branch == "", do: "(detached)", else: branch),
      dirty: dirty,
      latest: String.slice(last, 0, 48)
    }
  end, concurrency: 8)

repo_audit |> table() |> IO.puts()
```

**Data shape returned:** List of maps ordered identically to the input directories:
```elixir
[
  %{branch: "main", dirty: 0, latest: "a1b2c3d 2 hours ago Fix parser edge case", repo: "alchemsh"},
  %{branch: "feat/auth", dirty: 3, latest: "e4f5g6h 1 day ago WIP token refresh", repo: "backend"}
]
```

**Step 2 -- Filter to only dirty repos or non-main branches:**

```elixir
repo_audit
|> Enum.filter(fn r -> r.dirty > 0 or r.branch not in ["main", "master"] end)
|> table()
|> IO.puts()
```

---

### 3.2 Bounded-Concurrency Batch File Processing

**Problem:** Hash, compress, transcode, or lint hundreds of files in parallel without spawning 500 OS processes at once or losing track of which single file failed.

**Step 1 -- Compute SHA-256 digests across files with bounded concurrency and per-item error capture:**

```elixir
results =
  glob("assets/**/*")
  |> Enum.filter(&File.regular?/1)
  |> pmap(fn path ->
    hash =
      File.stream!(path, 65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    %{path: Path.relative_to_cwd(path), sha256: String.slice(hash, 0, 16), full: hash}
  end, concurrency: 4, timeout: 60_000, on_error: :tuple)
```

**Step 2 -- Separate successes from failures and spot duplicate files by content hash:**

```elixir
{failed, ok_rows} = Enum.split_with(results, &match?({:error, _}, &1))
IO.puts("Processed #{length(ok_rows)} files, #{length(failed)} errors")

# Find exact duplicate files
ok_rows
|> Enum.group_by(& &1.full)
|> Enum.filter(fn {_hash, group} -> length(group) > 1 end)
|> Enum.map(fn {hash, group} -> %{sha256: String.slice(hash, 0, 12), copies: length(group), files: Enum.map_join(group, ", ", & &1.path)} end)
|> table()
|> IO.puts()
```

---

### 3.3 Resilient Network and API Calls (`retry` + `memo`)

**Problem:** Wrap flaky HTTP endpoints, container registry pulls, or cloud CLI commands in exponential backoff while caching successful responses so downstream exploration is instant.

`retry/2` and `retry/3` automatically retry when `fun.()` raises an exception, returns `{:error, _}`, or returns a non-zero `%Alchemsh.Result{}` (such as from `~p(...)` or `ssh_run/3`). Options: `backoff:` (initial delay ms, default `250`), `factor:` (multiplier, default `2`), and `jitter:` (`true`/`false`, default `false`).

**Step 1 -- Combine `memo` and `retry` around a flaky API call:**

```elixir
fetch_releases = fn repo ->
  memo({:releases, repo}, [ttl: 120_000], fn ->
    res =
      retry(3, [backoff: 500, factor: 2, jitter: true], fn ->
        ~p(curl -sfS https://api.github.com/repos/#{repo}/releases?per_page=5)
      end)

    case res do
      %{status: 0, out: body} -> from_json(body)
      %{status: code} -> {:error, {:http_failed, code}}
    end
  end)
end

releases = fetch_releases.("elixir-lang/elixir")
```

**Step 2 -- Summarize the cached result into a table:**

```elixir
releases
|> Enum.map(fn r -> %{tag: r["tag_name"], date: String.slice(r["published_at"] || "", 0, 10), prerelease: r["prerelease"]} end)
|> table()
|> IO.puts()
```

**Step 3 -- Cache management helpers:**

```elixir
unmemo({:releases, "elixir-lang/elixir"})   # evict one entry
clear_memo()                                # evict all memoized entries (keeps stashed values!)
```

---

### 3.4 Typed Session Scratchpad with `stash` / `fetch` / `stashed`

**Problem:** During a long debugging session, `v()` only holds the very last Elixir value, and shell variables only hold strings. You want a named, typed, in-memory ETS scratchpad that survives across commands and never loses lists, maps, integers, or structs.

**Step 1 -- Stash datasets as you explore:**

```elixir
cat /etc/os-release |> kv() |> then(&stash(:os, &1))
ps aux |> regex_table(~r/^(?<user>\S+)\s+(?<pid>\d+)\s+(?<cpu>\d+\.\d+)/) |> then(&stash(:procs, &1))
stash(:incident_id, "INC-4021")
```

`stash/2` returns the stored value, so it composes cleanly inside pipelines.

**Step 2 -- Inspect everything currently in your scratchpad:**

```elixir
stashed() |> table() |> IO.puts()
```

**Data shape returned by `stashed/0`:**
```elixir
[
  %{key: :incident_id, preview: "\"INC-4021\"", type: "string"},
  %{key: :os, preview: "%{\"ID\" => \"arch\", ...}", type: "map"},
  %{key: :procs, preview: "[%{\"cpu\" => \"0.0\", \"pid\" => \"1\", ...}]", type: "list"}
]
```

**Step 3 -- Combine stashed items into a single bundle, then clean up:**

```elixir
bundle = %{
  incident: fetch(:incident_id),
  os: fetch(:os),
  proc_count: length(fetch(:procs, []))
}

File.write!("/tmp/#{bundle.incident}.json", to_json(bundle))
unstash(:procs)
```

---

## 4. OTP-Supervised Dev Services and Watchers (`supervise`, `logs`, `on_change`)

### 4.1 Running a Full Local Dev Stack Inside One Shell

**Problem:** Instead of juggling four tmux panes for your API server, background worker, tunnel, and frontend dev server -- and manually restarting them when one crashes -- run them under `alchemsh`'s lazy OTP `DynamicSupervisor`.

`supervise/3` options:
- `restart:` `:on_failure` (default), `:always`, or `:never`
- `backoff_ms:` delay before automatic restart (default `500`)
- `max_restarts:` cap before marking `:crashed` (default `10`)
- `max_logs:` ring-buffer line count (default `500`)
- `cwd:` working directory (default current shell cwd)
- `env:` extra env map or keyword/tuple list

**Step 1 -- Boot the stack from one session:**

```elixir
supervise(:api, "mix phx.server",
  restart: :on_failure,
  backoff_ms: 1_000,
  max_logs: 1_000,
  env: %{"PORT" => "4000", "MIX_ENV" => "dev"}
)

supervise(:worker, "mix run --no-halt -e MyApp.Worker.loop()",
  restart: :always,
  backoff_ms: 500
)

supervise(:tunnel, "ssh -N -L 5433:db.internal:5432 bastion",
  restart: :always,
  backoff_ms: 2_000,
  max_restarts: 20
)
```

**Step 2 -- Check service status, OS PIDs, and restart counts:**

```elixir
services() |> table() |> IO.puts()
```

**Data shape returned by `services/0`:**
```elixir
[
  %{command: "mix phx.server", name: :api, os_pid: 41820, restarts: 0, status: :running},
  %{command: "ssh -N -L 5433:db.internal:5432 bastion", name: :tunnel, os_pid: 41845, restarts: 1, status: :running},
  %{command: "mix run --no-halt -e MyApp.Worker.loop()", name: :worker, os_pid: 41831, restarts: 0, status: :running}
]
```

**Step 3 -- Tail logs, filter them with Elixir parsers, and manage lifecycle:**

```elixir
# Last 40 lines of combined stdout/stderr
logs(:api, tail: 40) |> IO.puts()

# Or search all buffered lines for errors (works with jsonl() or regex_table() too!)
logs(:api, tail: :all)
|> lines()
|> Enum.filter(&String.contains?(&1, ["[error]", "500"]))
|> Enum.take(-10)
|> Enum.join("\n")
|> IO.puts()

# Restart one service (also resets its restart counter to 0)
restart_service(:api)

# Cleanly stop one service (sends SIGTERM to the entire descendant tree, then SIGKILL if needed)
stop_service(:tunnel)

# Or tear down every running service and watcher at once
Alchemsh.Services.stop_all()
```

---

### 4.2 Auto-Testing and Custom Callbacks with `on_change`

**Problem:** Re-run tests, rebuild assets, or restart a supervised service automatically whenever files matching a glob change -- without installing `entr` or `watchexec`.

`on_change` supports both unnamed and named watchers, and accepts a shell command string, a 0-arity function, or a 1-arity function receiving the sorted list of changed file paths. Options: `interval_ms:` (default `500`), `max_logs:` (default `500`), `cwd:`, and `env:`.

**Step 1 -- Run a shell test command on file save:**

```elixir
on_change(:tests, "lib/**/*.ex", "mix test --failed", interval_ms: 300)
```

Output from each run is captured in the watcher's ring buffer, so you can inspect it anytime with `logs/2`:

```elixir
logs(:tests, tail: 30) |> IO.puts()
```

**Step 2 -- Run a smart Elixir callback using the exact list of changed files:**

```elixir
on_change(:smart_test, "{lib,test}/**/*.{ex,exs}", fn changed_files ->
  test_files =
    changed_files
    |> Enum.map(fn path ->
      if String.ends_with?(path, "_test.exs") do
        path
      else
        path
        |> String.replace("/lib/", "/test/")
        |> String.replace_suffix(".ex", "_test.exs")
      end
    end)
    |> Enum.filter(&File.regular?/1)
    |> Enum.uniq()

  case test_files do
    [] ->
      IO.puts("[watch] changed: #{Enum.map_join(changed_files, ", ", &Path.basename/1)}")

    files ->
      {out, _status} = System.cmd("mix", ["test" | files], stderr_to_stdout: true)
      IO.puts(out)
  end
end, interval_ms: 400)
```

**Step 3 -- Chain a watcher to restart a supervised service automatically:**

```elixir
on_change(:reload_api, "config/*.exs", fn files ->
  IO.puts("[watch] config changed (#{length(files)} files), restarting :api")
  restart_service(:api)
end, interval_ms: 500)
```

**Step 4 -- Inspect and stop watchers:**

```elixir
watchers() |> table() |> IO.puts()
# => list of %{glob: ..., name: ..., runs: ..., status: :watching}

stop_watcher(:tests)
```

---

## 5. Portable SSH and Fleet Automation (`alchemsh ssh`, `ssh_run`, `ssh_stream`, `ssh_map`)

### 5.1 Carrying Your Shell, `init.exs`, and Plugins to Remote Hosts

**Problem:** Logging into a fresh server drops you into stock `bash` without your aliases, plugins, or Elixir pipelines. `alchemsh ssh` packs `alchemsh` plus your local `~/.config/alchemsh/init.exs` and `plugins/*.exs` into a deterministic SHA-256 tagged cache under `~/.cache/alchemsh/<tag>/` on the remote host, compiles `alchemsh_exec` if `gcc`/`cc` is available, and launches interactively.

**Step 1 -- Connect with your full config:**

```sh
# First connect uploads the bundle; subsequent connects reuse the cached tag immediately
alchemsh ssh deploy@prod-01

# Standard SSH flags (-p, -i, -l, -F, -o, -J, -v, -A, -4, -6) and --ssh-opt work as expected
alchemsh ssh -p 2222 -J bastion deploy@prod-01
alchemsh ssh --ssh-opt ForwardAgent=yes deploy@prod-01

# Connect with a clean shell (skip bundling local init.exs and plugins)
alchemsh ssh --no-config deploy@prod-01

# Pass arguments through to the remote alchemsh invocation after --
alchemsh ssh deploy@prod-01 -- -c "cat /etc/os-release |> kv() |> to_json() |> IO.puts()"
```

**Step 2 -- Build a portable offline bundle for air-gapped hosts:**

```sh
alchemsh ssh --bundle /tmp/alchemsh-portable.tar.gz
# => wrote bundle /tmp/alchemsh-portable.tar.gz (tag 0.2.0-a1b2c3d4e5f6)

# Or without local config for sharing with teammates
alchemsh ssh --no-config --bundle /tmp/alchemsh-clean.tar.gz
```

On the offline machine (which needs Erlang/Elixir installed), extract the tarball into a directory and run `./bin/alchemsh`.

---

### 5.2 Parallel Fleet Audits with `ssh_map` and Parsers

**Problem:** Gather OS versions, uptime, disk pressure, or listening ports across a fleet of servers in parallel and turn the results into one clean table.

`ssh_map/3` uses SSH `ControlMaster` multiplexing (`~/.cache/alchemsh/ssh/cm-%C`, persisted 60s by default) and `Task.async_stream/3`. Options: `max_concurrency:` (default `8`), `timeout:` (default `30_000`), `multiplex:` (default `true`), `persist:` (default `60`), `port:`, `user:`, `identity:`, and `ssh_opts:`.

Each row returned has shape `%{host: host, status: status, out: trimmed_out}` (timeouts return `%{host: host, status: 124, out: "timeout"}`).

**Step 1 -- Quick parallel uptime and kernel check:**

```elixir
fleet = ["web1", "web2", "db1", "worker1"]

ssh_map(fleet, "uname -r && uptime -p")
|> Enum.map(fn %{host: h, status: s, out: out} ->
  case lines(out) do
    [kernel, up | _] -> %{host: h, status: s, kernel: kernel, uptime: up}
    _ -> %{host: h, status: s, kernel: "-", uptime: out}
  end
end)
|> table()
|> IO.puts()
```

**Step 2 -- Fleet-wide disk usage audit combining `ssh_map` + `regex_table`:**

```elixir
disk_re = ~r/^(?<fs>\S+)\s+(?<size>\S+)\s+(?<used>\S+)\s+(?<avail>\S+)\s+(?<pct>\d+)%\s+(?<mount>\S+)$/

fleet_disks =
  ssh_map(fleet, "df -hP -x tmpfs -x devtmpfs", max_concurrency: 10, timeout: 15_000)
  |> Enum.flat_map(fn
    %{host: host, status: 0, out: out} ->
      out
      |> regex_table(disk_re)
      |> Enum.map(fn row ->
        %{
          host: host,
          mount: row["mount"],
          used: row["used"],
          avail: row["avail"],
          pct: String.to_integer(row["pct"])
        }
      end)

    %{host: host, status: code, out: out} ->
      [%{host: host, mount: "ERROR (#{code})", used: "-", avail: out, pct: -1}]
  end)

# Show any filesystem at or above 80% full
fleet_disks
|> Enum.filter(&(&1.pct >= 80 or &1.pct < 0))
|> Enum.sort_by(& &1.pct, :desc)
|> table()
|> IO.puts()
```

**Step 3 -- Audit open listening TCP ports across the fleet:**

```elixir
port_re = ~r/^LISTEN\s+\d+\s+\d+\s+(?<addr>\S+):(?<port>\d+)\s+\S+(?:\s+users:\(\("(?<proc>[^"]+)")?/

ssh_map(fleet, "ss -Htlpn", user: "ops")
|> Enum.flat_map(fn
  %{host: host, status: 0, out: out} ->
    out
    |> regex_table(port_re)
    |> Enum.map(fn r -> %{host: host, addr: r["addr"], port: String.to_integer(r["port"]), proc: r["proc"] || "-"} end)

  %{host: host, status: code} ->
    [%{host: host, addr: "exit #{code}", port: 0, proc: "-"}]
end)
|> Enum.sort_by(&{&1.port, &1.host})
|> table()
|> IO.puts()
```

---

### 5.3 Lazy Remote Log Tailing with `ssh_stream` and Multiplexed `ssh_run`

**Problem:** Tail a live remote `journalctl -f` stream, filter for specific failures in Elixir, and disconnect cleanly the instant you collect enough samples -- without leaving orphan SSH processes behind.

**Step 1 -- Lazy live tail with early stop:**

```elixir
ssh_stream("prod-01", "journalctl -u myapp -f -o json")
|> Stream.map(&from_json/1)
|> Stream.filter(fn entry -> (entry["PRIORITY"] || "6") <= "3" end)
|> Stream.map(fn e ->
  %{
    unit: e["_SYSTEMD_UNIT"],
    prio: e["PRIORITY"],
    msg: String.slice(to_string(e["MESSAGE"]), 0, 70)
  }
end)
|> Enum.take(10)
|> tap(&(table(&1) |> IO.puts()))
```

Because `ssh_stream/3` is a pull-driven `Alchemsh.Stream`, `Enum.take(10)` closes the SSH port immediately after the 10th matching error arrives.

**Step 2 -- Fast follow-up commands over the same ControlMaster socket with `ssh_run/3`:**

```elixir
# Reuses the warm ControlMaster connection from ~/.cache/alchemsh/ssh/
res = ssh_run("prod-01", "systemctl show myapp --property=ActiveState,NRestarts,MemoryCurrent")
res |> kv(sep: "=")
# => %{"ActiveState" => "active", "MemoryCurrent" => "142606336", "NRestarts" => "0"}
```

---

## 6. Live Distributed BEAM Debugging

### 6.1 Attaching to Running Phoenix, Elixir, or Nerves Nodes

**Problem:** Inspect a live Erlang/Elixir release or local `iex --name` node directly from your shell without opening a separate remote console, while keeping full access to local files, `table()`, `stash()`, and Unix tools.

`attach/2` inspects the target node name automatically:
- A dot after `@` (e.g. `:"app@127.0.0.1"` or `"app@prod.internal"`) starts local distribution in `:longnames` mode.
- No dot after `@` (e.g. `:"app@myhost"`) starts local distribution in `:shortnames` mode.
- Options: `cookie:` (atom or string, sets per-node cookie) and `name:` (custom local node name).

**Step 1 -- Attach to one or more nodes:**

```elixir
attach(:"app@127.0.0.1", cookie: :my_release_cookie)
# => {:ok, :"app@127.0.0.1"}

# Attach a second node in the same cluster
attach(:"worker@127.0.0.1", cookie: :my_release_cookie)

# List local node plus all connected peers
nodes()
# => [:"alchemsh_12345@127.0.0.1", :"app@127.0.0.1", :"worker@127.0.0.1"]
```

(Make sure `epmd` is running; if not, `attach/2` returns `{:error, :epmd_not_running}` instead of crashing your shell.)

When you are finished, disconnect cleanly with `detach(:"app@127.0.0.1")`.

---

### 6.2 Cluster-Wide Health Table

**Problem:** Get a live one-line-per-node snapshot of memory, process count, online schedulers, run queue depth, uptime, and OTP version across the entire connected cluster.

```elixir
health = nodes() |> pmap(&node_info/1)
health |> table() |> IO.puts()
```

**Data shape returned by `node_info/1`:**
```elixir
[
  %{memory_mb: 58.42, node: :"alchemsh_12345@127.0.0.1", otp: "27", processes: 94, run_queue: 0, schedulers: 16, uptime_s: 412},
  %{memory_mb: 312.85, node: :"app@127.0.0.1", otp: "27", processes: 1420, run_queue: 2, schedulers: 16, uptime_s: 86410}
]
```

**Alert on elevated run queues or high memory:**

```elixir
health |> Enum.filter(fn n -> (n.run_queue || 0) > 4 or (n.memory_mb || 0) > 1024 end)
```

---

### 6.3 Live Introspection with `rpc`, `multicall`, and `remote_eval`

**Problem:** Diagnose memory leaks, backed-up mailboxes, ETS growth, or stuck GenServer state on a live production or staging node.

- `rpc(target, mod, fun, args \\ [], timeout \\ 15_000)` returns `{:ok, value}` or `{:error, reason}`.
- `multicall(mod, fun, args \\ [], opts \\ [])` runs in parallel across `opts[:nodes]` (defaults to `nodes/0`) and returns `[%{node: n, ok: bool, result: val}]` ready for `table/1`.
- `remote_eval(target, code, opts \\ [])` evaluates an Elixir string on `target` via `Code.eval_string/1` and returns `{:ok, value}` or `{:error, reason}`.

**Step 1 -- Compare process counts across all nodes with `multicall/4`:**

```elixir
multicall(:erlang, :system_info, [:process_count], timeout: 5_000)
|> table()
|> IO.puts()
```

**Step 2 -- Find the top 10 processes by memory and mailbox queue length on a target node:**

```elixir
target = :"app@127.0.0.1"

{:ok, top_procs} =
  remote_eval(target, """
  Process.list()
  |> Enum.flat_map(fn pid ->
    case Process.info(pid, [:registered_name, :memory, :message_queue_len, :current_function]) do
      nil -> []
      info ->
        [%{
          pid: inspect(pid),
          name: (if info[:registered_name] == [], do: "-", else: inspect(info[:registered_name])),
          mem_kb: Float.round(info[:memory] / 1024, 1),
          qlen: info[:message_queue_len],
          current: inspect(info[:current_function])
        }]
    end
  end)
  |> Enum.sort_by(& &1.mem_kb, :desc)
  |> Enum.take(10)
  """)

top_procs |> table() |> IO.puts()
```

**Step 3 -- Inspect the largest ETS tables on a remote node:**

```elixir
{:ok, ets_tables} =
  remote_eval(target, """
  word_size = :erlang.system_info(:wordsize)

  :ets.all()
  |> Enum.flat_map(fn tid ->
    case :ets.info(tid) do
      :undefined -> []
      info ->
        [%{
          name: inspect(info[:name]),
          type: info[:type],
          size: info[:size],
          mem_kb: Float.round(info[:memory] * word_size / 1024, 1),
          owner: inspect(info[:owner])
        }]
    end
  end)
  |> Enum.sort_by(& &1.mem_kb, :desc)
  |> Enum.take(15)
  """)

ets_tables |> table() |> IO.puts()
```

**Step 4 -- Inspect a named GenServer's state via `rpc/5`:**

```elixir
{:ok, state} = rpc(target, :sys, :get_state, [MyApp.RateLimiter], 5_000)
stash(:rate_limiter_state, state)
Map.keys(state)
```

---

### 6.4 Piping Live BEAM Telemetry to Local JSON, CSV, and Unix Tools

**Problem:** Capture before/after snapshots during a load test, diff them locally, or feed live BEAM metrics into local files and Unix tools.

**Step 1 -- Snapshot, wait, diff memory growth per node:**

```elixir
# Baseline snapshot
stash(:beam_before, nodes() |> pmap(&node_info/1))

# ... run load test or trigger workload ...

# Compare after vs before
before_map = fetch(:beam_before) |> Map.new(&{&1.node, &1})

nodes()
|> pmap(&node_info/1)
|> Enum.map(fn curr ->
  prev = Map.get(before_map, curr.node, curr)
  %{
    node: curr.node,
    mem_before: prev.memory_mb,
    mem_after: curr.memory_mb,
    mem_delta_mb: Float.round((curr.memory_mb || 0) - (prev.memory_mb || 0), 2),
    proc_delta: (curr.processes || 0) - (prev.processes || 0)
  }
end)
|> tap(&(table(&1) |> IO.puts()))
```

**Step 2 -- Export live telemetry to local JSON and inspect with `jq`:**

```elixir
File.write!("/tmp/cluster_snapshot.json", to_json(%{
  captured_at: DateTime.utc_now() |> DateTime.to_iso8601(),
  nodes: nodes() |> pmap(&node_info/1),
  top_procs: top_procs
}))

jq '.nodes[] | {node, memory_mb, processes}' /tmp/cluster_snapshot.json
```

---

## 7. Hex Packages, Personal Toolkits, and Hot-Reloading (`Alchemsh.deps`, `lib/`, `reload`)

`alchemsh` itself has zero Hex dependencies in core, so upgrades never break. When you want Hex packages or your own Elixir libraries in your shell, load them dynamically at runtime with `Alchemsh.deps/2` or drop `.ex` files into `~/.config/alchemsh/lib/`.

### 7.1 Turning Hex Packages into Interactive Shell Commands and Aliases

**Problem:** Use battle-tested Hex libraries (`:req` for HTTP, `:floki` for HTML parsing) interactively or as first-class shell commands without maintaining a separate Mix project.

`Alchemsh.deps/2` resolves and compiles specs once via `Mix.install/2` into `~/.cache/alchemsh/deps/<sha256>/install`, then writes a `manifest.json`. Every future shell launch loads the precompiled `.beam` paths directly from disk without booting Mix. Options: `verbose: true`, `force: true`, `cache_dir: path`.

**Step 1 -- Load `:req` and `:floki` in `~/.config/alchemsh/init.exs` (or right in the REPL):**

```elixir
Alchemsh.deps([
  {:req, "~> 0.5"},
  {:floki, "~> 0.36"}
], verbose: true)

Alchemsh.loaded_deps()
# => [:req, :floki]
```

**Step 2 -- Use them interactively in pipelines:**

```elixir
Req.get!("https://elixir-lang.org").body
|> Floki.parse_document!()
|> Floki.find("a")
|> Enum.map(fn a ->
  %{text: Floki.text(a) |> String.trim(), href: Floki.attribute(a, "href") |> List.first("")}
end)
|> Enum.reject(&(&1.text == "" or &1.href == ""))
|> Enum.take(10)
|> table()
|> IO.puts()
```

**Step 3 -- Wrap them as reusable shell commands with `Alchemsh.alias/2`:**

Function aliases receive `%{args: args, stdin: stdin}` and can return a binary, `%Alchemsh.Result{}`, `nil`, or any Elixir term.

```elixir
Alchemsh.alias("http-get", fn %{args: [url | _]} ->
  resp = Req.get!(url)
  "HTTP #{resp.status}\n" <>
    (if is_binary(resp.body), do: resp.body, else: to_json(resp.body)) <> "\n"
end)

Alchemsh.alias("css", fn %{args: [selector | _], stdin: html} ->
  html
  |> Floki.parse_document!()
  |> Floki.find(selector)
  |> Enum.map_join("\n", &(Floki.text(&1) |> String.trim()))
  |> Kernel.<>("\n")
end)
```

Now both behave like native Unix commands in pipelines:

```sh
http-get https://elixir-lang.org | css "h1, h2"
```

---

### 7.2 Loading a Local Mix Library via `path:`

**Problem:** Call functions from your own local Elixir library directly inside your shell while developing it.

`Alchemsh.deps/2` automatically fingerprints `mix.exs` and every file under `lib/` (size + mtime) into the cache key, so editing the local library automatically invalidates and recompiles on the next `Alchemsh.deps/2` call.

```elixir
Alchemsh.deps([
  {:my_internal_sdk, path: "~/projects/my_internal_sdk"}
])

MyInternalSdk.health_check("staging") |> table() |> IO.puts()
```

Clear the entire dependency cache at any time with `Alchemsh.Deps.clear_cache()`.

---

### 7.3 Personal Toolkit in `~/.config/alchemsh/lib/` with Live `reload()`

**Problem:** Keep a personal library of shell helpers, domain parsers, and report formatters compiled automatically at startup, and iterate on them live without restarting your shell or losing your session state (`stash`, `services`, `binding`).

Every `*.ex` file under `~/.config/alchemsh/lib/**/*.ex` is compiled when `alchemsh` starts (unless `--no-rc` is passed).

**Step 1 -- Create `~/.config/alchemsh/lib/my_tools.ex`:**

```elixir
defmodule MyTools do
  import Alchemsh.Helpers
  import Alchemsh.Sigils

  def ports do
    ~o(ss -Htlpn)
    |> regex_table(~r/^LISTEN\s+\d+\s+\d+\s+(?<addr>\S+):(?<port>\d+)/)
    |> Enum.map(fn r -> %{addr: r["addr"], port: String.to_integer(r["port"])} end)
    |> Enum.sort_by(& &1.port)
  end

  def git_hotspots(limit \\ 10) do
    ~o(git log --pretty=format: --name-only -n 200)
    |> lines()
    |> Enum.reject(&(&1 == ""))
    |> Enum.frequencies()
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(limit)
    |> Enum.map(fn {file, commits} -> %{commits: commits, file: file} end)
  end
end
```

**Step 2 -- Hot-reload live inside your running shell:**

```elixir
reload()
# => {:ok, [MyTools]}

MyTools.git_hotspots(10) |> table() |> IO.puts()
```

**Step 3 -- Edit `my_tools.ex` and reload again (or watch it automatically):**

```elixir
# Add a new function to ~/.config/alchemsh/lib/my_tools.ex, then:
reload()
# => {:ok, [MyTools]}

# Or auto-reload whenever you save any file in ~/.config/alchemsh/lib/!
on_change(:my_lib, Path.expand("~/.config/alchemsh/lib/**/*.ex"), fn _files ->
  case reload() do
    {:ok, mods} -> IO.puts("[reload] compiled: #{inspect(mods)}")
    {:error, msg} -> IO.puts(:stderr, "[reload] error: #{msg}")
  end
end, interval_ms: 500)
```

---

## 8. Project Switching with Trusted Auto-Env (`trust` / `untrust`)

### 8.1 Setting Up Per-Project `.env` and `.alchemsh.exs`

**Problem:** Automatically switch `DATABASE_URL`, API endpoints, `MIX_ENV`, and project-specific helper commands when you `cd` into a repository, without trusting untrusted code from cloned repos.

When you `cd` into any directory (or any subdirectory beneath it, walking up to `$HOME` or `/`), `alchemsh` checks for `.env` and `.alchemsh.exs`. Neither file is ever loaded until you explicitly trust the directory.

**Step 1 -- Add a project `.env` (supports `KEY=VALUE`, `export KEY=VALUE`, single/double quotes, and `#` comments):**

```sh
# ~/projects/billing/.env
DATABASE_URL="postgres://postgres:postgres@localhost:5432/billing_dev"
REDIS_URL="redis://localhost:6379/2"
MIX_ENV=dev
PORT=4040
```

**Step 2 -- Add a project `.alchemsh.exs` with project-scoped aliases and helpers:**

```elixir
# ~/projects/billing/.alchemsh.exs
Alchemsh.alias("db-psql", "psql $DATABASE_URL")
Alchemsh.alias("db-reset", "mix ecto.reset")

Alchemsh.alias("billing-routes", fn %{args: filter} ->
  out = ~o(mix phx.routes)
  case filter do
    [term | _] -> out |> lines() |> Enum.filter(&String.contains?(&1, term)) |> Enum.join("\n") |> Kernel.<>("\n")
    [] -> out <> "\n"
  end
end)

# Inline abbreviations can also be registered here (note: env vars and aliases
# are automatically restored on `cd` away; abbreviations persist in the session)
Alchemsh.abbr("mt", "mix test")
```

---

### 8.2 SHA-256 Trust Workflow and Clean Unloading

**Step 1 -- Enter the project directory:**

```sh
cd ~/projects/billing
# stderr: alchemsh: untrusted env in /home/you/projects/billing (run 'trust' to allow)
```

Nothing has executed yet: `$DATABASE_URL` is still unset and `db-psql` does not exist.

**Step 2 -- Inspect the files, then trust the directory:**

```sh
cat .env
cat .alchemsh.exs

trust
# => trusted /home/you/projects/billing
```

(`allow` is a builtin alias for `trust`, and `deny` is a builtin alias for `untrust`. You can also call `Alchemsh.trust/1` and `Alchemsh.untrust/1` from Elixir.)

`alchemsh` writes the canonical directory path plus the SHA-256 digests of `.env` and `.alchemsh.exs` into `~/.config/alchemsh/trusted_dirs.json` and immediately applies both files:

```sh
echo $DATABASE_URL
# => postgres://postgres:postgres@localhost:5432/billing_dev

billing-routes invoices
```

**Step 3 -- Verify tamper protection when a file changes:**

If a `git pull` or teammate modifies `.env` or `.alchemsh.exs`, the stored SHA-256 digest no longer matches. On the next `cd` into the project, `alchemsh` refuses to run the modified file and prints the untrusted warning again until you review and re-run `trust`.

**Step 4 -- Watch environment variables and aliases cleanly restore when you `cd` away:**

```sh
# Subdirectories keep the project environment active
cd lib/billing
echo $PORT
# => 4040

# Leaving the project restores previous values and unsets newly added vars & aliases
cd ~
echo "${DATABASE_URL:-unset}"
# => unset

alias db-psql
# => alias: db-psql: not found
```

**Step 5 -- Audit or revoke trusted directories:**

```sh
# List every trusted project directory
trust --list

# Revoke trust for the current directory (or pass a specific path) and immediately restore env/aliases
untrust ~/projects/billing
```
