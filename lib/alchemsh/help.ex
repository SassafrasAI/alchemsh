defmodule Alchemsh.Help do
  @moduledoc """
  Built-in interactive help system for `alchemsh` builtins, auto-imported
  Elixir helpers, and shell concepts (`help`, `help memo`, `help(:cols)`).
  """

  alias Alchemsh.Suggest

  @entries %{
    # -- Core & Display Helpers --
    "v" => %{
      kind: :helper,
      category: :core,
      sig: "v()",
      summary: "Return the last evaluated Elixir value in this session.",
      examples: [
        "stat() |> top(5, :size) |> show()",
        "v() |> pluck(:name)"
      ],
      see_also: ["last_result", "show", "stash"]
    },
    "last_result" => %{
      kind: :helper,
      category: :core,
      sig: "last_result()",
      summary: "Return the last shell %Alchemsh.Result{status, out, argv, streamed}.",
      examples: [
        "ls -la",
        "last_result().status"
      ],
      see_also: ["v"]
    },
    "lines" => %{
      kind: :helper,
      category: :core,
      sig: "lines(input) | cmd | lines",
      summary: "Split a string or %Alchemsh.Result{} into a list of line strings (dropping one trailing newline).",
      examples: [
        "ls | lines |> Enum.take(5)",
        "~o(git status --short) |> lines() |> length()"
      ],
      see_also: ["stream", "cols", "where"]
    },
    "glob" => %{
      kind: :helper,
      category: :core,
      sig: "glob(pattern)",
      summary: "Expand a wildcard glob pattern (including **) relative to cwd and return sorted paths.",
      examples: [
        "glob(\"lib/**/*.ex\")",
        "wc -l @{glob(\"lib/**/*.ex\")}"
      ],
      see_also: ["stat", "pmap"]
    },
    "table" => %{
      kind: :helper,
      category: :core,
      sig: "table(rows, opts \\\\ [])",
      summary: "Format a list of maps, lists, or tuples into an aligned plain-ASCII table string.",
      options: [
        "max_col: integer | :infinity (default :infinity) - truncate wide cells with \"...\""
      ],
      examples: [
        "[%{name: \"a\", n: 1}, %{name: \"b\", n: 2}] |> table() |> IO.puts()",
        "ps aux |> cols() |> top(5, \"%MEM\") |> table(max_col: 40)"
      ],
      see_also: ["show", "cols", "pick"]
    },
    "show" => %{
      kind: :helper,
      category: :core,
      sig: "show(data, opts \\\\ [])",
      summary: "Print a clean table (for maps / lists of maps) or raw text (for strings) and return data unchanged so v() and bindings keep the structured value without noisy inspect output.",
      options: [
        "max_col: integer | :infinity (default 64) - maximum cell width for tables"
      ],
      examples: [
        "ps aux |> cols() |> top(5, \"%MEM\") |> show()",
        "os = cat /etc/os-release |> kv() |> show()",
        "File.read!(\"priv/alchemsh_exec\") |> hexdump(limit: 64) |> show()",
        "v() |> show(max_col: :infinity)"
      ],
      see_also: ["table", "v", "pick"]
    },

    # -- Terse Data Pipeline Helpers --
    "stat" => %{
      kind: :helper,
      category: :data,
      sig: "stat() | stat(path_or_glob_or_paths)",
      summary: "Stat files into clean maps: %{name, type, size, mtime, mode}. Plain `stat file` still runs /usr/bin/stat; `stat()` and `|> stat()` run this helper.",
      examples: [
        "stat() |> top(5, :size) |> show()",
        "stat(\"**/*\") |> where(:type, :regular) |> top(10, :size) |> show()",
        "ls | lines |> stat() |> where(:size, &(&1 > 1000)) |> show()",
        "stat(\"README.md\")"
      ],
      see_also: ["glob", "where", "top", "pick", "show"]
    },
    "cols" => %{
      kind: :helper,
      category: :data,
      sig: "cols(input, opts \\\\ [])",
      summary: "Parse headered whitespace-aligned Unix tables (ps aux, df -h, docker ps, kubectl get pods) into a list of maps with zero regex. Preserves spaces in the final column and auto-merges two-word tail headers like \"Mounted on\".",
      options: [
        "headers: true (default) | false | [\"col1\", \"col2\", ...] - column names",
        "wide: true | false (default false) - split on 2+ spaces (for docker ps, kubectl)",
        "skip: integer (default 0) - leading non-empty lines to skip before headers"
      ],
      examples: [
        "ps aux |> cols() |> top(5, \"%MEM\") |> pick([\"USER\", \"PID\", \"%MEM\", \"COMMAND\"]) |> show()",
        "df -h |> cols() |> top(5, \"Use%\") |> show()",
        "docker ps |> cols(wide: true) |> pick([\"NAMES\", \"IMAGE\", \"STATUS\"]) |> show()"
      ],
      see_also: ["regex_table", "top", "where", "pick", "tally", "show"]
    },
    "where" => %{
      kind: :helper,
      category: :data,
      sig: "where(enum, regex_or_fn) | where(enum, key, matcher)",
      summary: "Filter a list by regex/predicate (2-arity) or filter maps where `key` (string or atom lookup) matches an exact value, %Regex{}, or 1-arity predicate (3-arity).",
      examples: [
        "stat() |> where(:type, :regular) |> show()",
        "ps aux |> cols() |> where(\"COMMAND\", ~r/beam/) |> show()",
        "stat() |> where(:size, &(&1 > 4096)) |> show()",
        "ls | lines |> where(~r/\\.ex$/)"
      ],
      see_also: ["pick", "pluck", "top", "bottom", "tally"]
    },
    "pick" => %{
      kind: :helper,
      category: :data,
      sig: "pick(rows_or_map, keys)",
      summary: "Keep only the specified keys (columns) from a single map or every map in a list.",
      examples: [
        "ps aux |> cols() |> pick([\"USER\", \"PID\", \"%MEM\", \"COMMAND\"]) |> show()",
        "open(\"/etc/os-release\") |> pick([\"ID\", \"NAME\"])"
      ],
      see_also: ["pluck", "where", "show"]
    },
    "pluck" => %{
      kind: :helper,
      category: :data,
      sig: "pluck(rows, key)",
      summary: "Extract a single column `key` from a list of maps into a flat list (ready for Enum.sum/1 or @{list} splatting).",
      examples: [
        "files = stat(\"*.ex\") |> pluck(:name)",
        "wc -l @{files}",
        "stat() |> pluck(:size) |> Enum.sum()"
      ],
      see_also: ["pick", "where", "top"]
    },
    "top" => %{
      kind: :helper,
      category: :data,
      sig: "top(enum, n) | top(enum, n, key_or_fn)",
      summary: "Sort descending and take the first `n` items. Automatically sorts numeric strings (including trailing %, like \"12.4\" or \"85%\") numerically.",
      examples: [
        "stat(\"**/*\") |> top(10, :size) |> show()",
        "ps aux |> cols() |> top(5, \"%MEM\") |> show()",
        "df -h |> cols() |> top(5, \"Use%\") |> show()"
      ],
      see_also: ["bottom", "where", "pick", "show"]
    },
    "bottom" => %{
      kind: :helper,
      category: :data,
      sig: "bottom(enum, n) | bottom(enum, n, key_or_fn)",
      summary: "Sort ascending (with smart numeric/percentage comparison) and take the first `n` items.",
      examples: [
        "stat() |> where(:type, :regular) |> bottom(5, :size) |> show()",
        "bottom([9, 2, 7, 1], 2)"
      ],
      see_also: ["top", "where", "show"]
    },
    "tally" => %{
      kind: :helper,
      category: :data,
      sig: "tally(enum) | tally(enum, key)",
      summary: "Count frequencies of items (1-arity) or field `key` across maps (2-arity), returned as [%{value: k, count: n}, ...] sorted by count descending.",
      examples: [
        "ps aux |> cols() |> tally(\"USER\") |> show()",
        "git log --format=\"%an\" | lines |> tally() |> top(10, :count) |> show()",
        "cat events.jsonl |> jsonl() |> where(\"level\", \"error\") |> tally(\"path\") |> show()"
      ],
      see_also: ["where", "top", "show"]
    },

    # -- Parsers, Formats, File I/O, Clipboard --
    "open" => %{
      kind: :helper,
      category: :formats,
      sig: "open(path, opts \\\\ [])",
      summary: "Read a file and auto-parse by extension or :format (.json, .jsonl/.ndjson, .csv, .tsv, .toml, .env/.ini/.properties/os-release, or raw text fallback).",
      options: [
        "format: :json | :jsonl | :csv | :tsv | :toml | :kv | :text - override extension detection",
        "All csv/2 and kv/2 options (headers:, delimiter:, sep:) are forwarded"
      ],
      examples: [
        "open(\"Cargo.toml\")",
        "open(\"package.json\")[\"dependencies\"] |> show()",
        "open(\"sales.csv\") |> tally(\"status\") |> show()",
        "open(\"/etc/os-release\") |> show()"
      ],
      see_also: ["save", "from_json", "from_toml", "csv", "kv"]
    },
    "save" => %{
      kind: :helper,
      category: :formats,
      sig: "save(data, path, opts \\\\ [])",
      summary: "Auto-encode Elixir data by extension or :format (.json, .jsonl, .csv, .tsv, .toml, .env, or text) and write to disk.",
      options: [
        "format: :json | :jsonl | :csv | :tsv | :toml | :kv | :text - override extension detection",
        "mkdir: true | false (default false) - create missing parent directories"
      ],
      examples: [
        "stat() |> top(10, :size) |> save(\"/tmp/largest.csv\")",
        "open(\"/etc/os-release\") |> save(\"/tmp/os.json\")",
        "save(%{\"app\" => %{\"port\" => 4000}}, \"config.toml\")"
      ],
      see_also: ["open", "to_json", "to_csv", "to_toml"]
    },
    "from_json" => %{
      kind: :helper,
      category: :formats,
      sig: "from_json(input)",
      summary: "Decode a JSON string or %Alchemsh.Result{} using Elixir's stdlib JSON module.",
      examples: [
        "gh repo list --json name,visibility |> from_json() |> show()",
        "cat package.json |> from_json() |> Map.get(\"version\")"
      ],
      see_also: ["to_json", "jsonl", "open"]
    },
    "to_json" => %{
      kind: :helper,
      category: :formats,
      sig: "to_json(term)",
      summary: "Encode an Elixir term (map, list, string, number, boolean) to a JSON string.",
      examples: [
        "cat /etc/os-release |> kv() |> to_json() |> IO.puts()",
        "stat() |> top(5, :size) |> to_json() |> clip()"
      ],
      see_also: ["from_json", "save", "clip"]
    },
    "from_toml" => %{
      kind: :helper,
      category: :formats,
      sig: "from_toml(input)",
      summary: "Parse TOML text (or %Alchemsh.Result{}) into nested Elixir maps using alchemsh's zero-dep TOML parser.",
      examples: [
        "cat Cargo.toml |> from_toml()",
        "cat ~/.config/starship.toml |> from_toml()"
      ],
      see_also: ["to_toml", "open", "save"]
    },
    "to_toml" => %{
      kind: :helper,
      category: :formats,
      sig: "to_toml(map)",
      summary: "Serialize an Elixir map into deterministic TOML text.",
      examples: [
        "%{\"server\" => %{\"host\" => \"127.0.0.1\", \"port\" => 8080}} |> to_toml() |> show()"
      ],
      see_also: ["from_toml", "save"]
    },
    "csv" => %{
      kind: :helper,
      category: :formats,
      sig: "csv(input, opts \\\\ [])",
      summary: "Parse RFC-4180 CSV or TSV text (handles quoted commas, escaped quotes, multiline fields) into maps or row lists.",
      options: [
        "headers: true (default) | false - use row 1 as map keys, or return list of lists",
        "delimiter: \",\" (default) - field separator (e.g. \"\\t\" for TSV)"
      ],
      examples: [
        "cat report.csv |> csv() |> tally(\"status\") |> show()",
        "cat data.tsv |> csv(delimiter: \"\\t\") |> show()"
      ],
      see_also: ["to_csv", "open", "cols"]
    },
    "to_csv" => %{
      kind: :helper,
      category: :formats,
      sig: "to_csv(rows, opts \\\\ [])",
      summary: "Encode a list of maps or lists into RFC-4180 CSV/TSV text.",
      options: [
        "headers: true (default) | false | [keys]",
        "delimiter: \",\" (default)"
      ],
      examples: [
        "stat() |> top(5, :size) |> to_csv() |> show()"
      ],
      see_also: ["csv", "save"]
    },
    "jsonl" => %{
      kind: :helper,
      category: :formats,
      sig: "jsonl(input)",
      summary: "Parse newline-delimited JSON (JSONL / NDJSON) into a list of decoded Elixir terms, skipping blank lines.",
      examples: [
        "cat events.jsonl |> jsonl() |> where(\"level\", \"error\") |> tally(\"path\") |> show()"
      ],
      see_also: ["from_json", "open", "save"]
    },
    "kv" => %{
      kind: :helper,
      category: :formats,
      sig: "kv(input, opts \\\\ [])",
      summary: "Parse KEY=VALUE or Key: Value lines (skipping blanks/# comments and stripping surrounding quotes) into a string-keyed map.",
      options: [
        "sep: :auto (default, prefers '=' before ':') | \"=\" | \":\""
      ],
      examples: [
        "os = cat /etc/os-release |> kv() |> show()",
        "cat /proc/meminfo |> kv(sep: \":\") |> pick([\"MemTotal\", \"MemAvailable\"]) |> show()"
      ],
      see_also: ["open", "pick", "show"]
    },
    "regex_table" => %{
      kind: :helper,
      category: :formats,
      sig: "regex_table(input, %Regex{})",
      summary: "Match each non-empty line against a regex. Named captures (?<name>...) produce maps; unnamed captures produce lists. Non-matching lines are skipped.",
      examples: [
        "cat /etc/passwd |> regex_table(~r/^(?<user>[^:]+):x:(?<uid>\\d+):/) |> show()"
      ],
      see_also: ["cols", "where", "show"]
    },
    "hexdump" => %{
      kind: :helper,
      category: :formats,
      sig: "hexdump(data, opts \\\\ [])",
      summary: "Format binary data as a canonical plain-ASCII hex + |ascii| dump.",
      options: [
        "limit: integer | :infinity (default 512) - max bytes to display",
        "width: integer (default 16) - bytes per line"
      ],
      examples: [
        "File.read!(\"priv/alchemsh_exec\") |> hexdump(limit: 64) |> show()",
        "File.read!(\"a.bin\") |> hexdump(limit: :infinity, width: 8) |> show()"
      ],
      see_also: ["show"]
    },
    "clip" => %{
      kind: :helper,
      category: :formats,
      sig: "clip(data, opts \\\\ [])",
      summary: "Copy data (string, table for [map()], JSON for map) to the system clipboard (wl-copy, pbcopy, xclip, xsel) and return data unchanged.",
      examples: [
        "open(\"/etc/os-release\") |> to_json() |> clip()",
        "stat() |> top(5, :size) |> clip() |> show()"
      ],
      see_also: ["paste", "show"]
    },
    "paste" => %{
      kind: :helper,
      category: :formats,
      sig: "paste(opts \\\\ [])",
      summary: "Read text from the system clipboard (wl-paste, pbpaste, xclip, xsel).",
      options: [
        "trim: true | false (default false) - strip trailing newline"
      ],
      examples: [
        "paste() |> from_json() |> show()",
        "paste(trim: true)"
      ],
      see_also: ["clip"]
    },

    # -- ETS Store, Memoization, Concurrency, Retries, Hot-Reload --
    "memo" => %{
      kind: :helper,
      category: :store,
      sig: "memo(key, fun) | memo(key, opts, fun)",
      summary: "Cache the result of 0-arity `fun.()` in the session ETS table (:alchemsh_store) with monotonic-time TTL expiry. Repeat calls return instantly from memory until the TTL expires.",
      options: [
        "ttl: integer ms | :infinity (default 300_000 = 5 minutes)",
        "force: true | false (default false) - bypass cache and recompute"
      ],
      examples: [
        "repos = memo(:gh_repos, fn -> ~o(gh repo list --limit 50 --json name) |> from_json() end)",
        "memo(:gh_repos, [ttl: 60_000], fn -> ~o(gh repo list --json name) |> from_json() end)",
        "memo(:gh_repos, [force: true], fn -> ~o(gh repo list --json name) |> from_json() end)"
      ],
      see_also: ["unmemo", "clear_memo", "stash", "fetch", "retry"]
    },
    "unmemo" => %{
      kind: :helper,
      category: :store,
      sig: "unmemo(key)",
      summary: "Evict a single cached entry from the ETS memo table.",
      examples: ["unmemo(:gh_repos)"],
      see_also: ["memo", "clear_memo"]
    },
    "clear_memo" => %{
      kind: :helper,
      category: :store,
      sig: "clear_memo()",
      summary: "Delete all memoized entries from ETS while keeping stashed entries intact.",
      examples: ["clear_memo()"],
      see_also: ["memo", "unmemo", "stash"]
    },
    "stash" => %{
      kind: :helper,
      category: :store,
      sig: "stash(key, value)",
      summary: "Store any Elixir term (maps, lists, structs, binaries) under `key` in the session ETS table and return `value`.",
      examples: [
        "cat /etc/os-release |> kv() |> then(&stash(:os, &1))",
        "stash(:top_files, stat() |> top(5, :size))"
      ],
      see_also: ["fetch", "unstash", "stashed", "memo"]
    },
    "fetch" => %{
      kind: :helper,
      category: :store,
      sig: "fetch(key, default \\\\ nil)",
      summary: "Retrieve a previously stashed value from ETS, or return `default` if missing.",
      examples: [
        "fetch(:os) |> show()",
        "fetch(:missing, %{})"
      ],
      see_also: ["stash", "unstash", "stashed"]
    },
    "unstash" => %{
      kind: :helper,
      category: :store,
      sig: "unstash(key)",
      summary: "Delete `key` from the session ETS stash.",
      examples: ["unstash(:os)"],
      see_also: ["stash", "fetch", "stashed"]
    },
    "stashed" => %{
      kind: :helper,
      category: :store,
      sig: "stashed()",
      summary: "List all stashed ETS entries as [%{key, type, preview}, ...] ready for show().",
      examples: ["stashed() |> show()"],
      see_also: ["stash", "fetch", "unstash"]
    },
    "pmap" => %{
      kind: :helper,
      category: :store,
      sig: "pmap(enum, fun, opts \\\\ [])",
      summary: "Run `fun` across `enum` concurrently using BEAM Task.async_stream/3.",
      options: [
        "concurrency: integer (default schedulers_online * 2)",
        "timeout: integer ms | :infinity (default 30_000)",
        "ordered: true (default) | false",
        "on_error: :raise (default) | :tuple (returns {:error, reason} per failed item)"
      ],
      examples: [
        "glob(\"/var/tank/projects/sassafras/*\") |> pmap(&%{repo: Path.basename(&1), branch: ~o(git -C \#{&1} branch --show-current)}, concurrency: 12) |> show()",
        "urls |> pmap(&~p(curl -sf \#{&1}), on_error: :tuple)"
      ],
      see_also: ["retry", "memo", "ssh_map"]
    },
    "retry" => %{
      kind: :helper,
      category: :store,
      sig: "retry(attempts, fun) | retry(attempts, opts, fun)",
      summary: "Retry a 0-arity `fun.()` up to `attempts` times on raised exception, {:error, _}, or non-zero %Alchemsh.Result{}.",
      options: [
        "backoff: integer ms (default 250) - initial delay",
        "factor: number (default 2) - exponential multiplier",
        "jitter: true | false (default false) - randomize delay by 0.5..1.0"
      ],
      examples: [
        "retry(3, fn -> ~p(curl -sf https://api.github.com/zen) end)",
        "retry(4, [backoff: 500, factor: 2, jitter: true], fn -> ~p(curl -sf https://example.com) end)"
      ],
      see_also: ["pmap", "memo"]
    },
    "reload" => %{
      kind: :helper,
      category: :store,
      sig: "reload(opts \\\\ [])",
      summary: "Compile and hot-swap personal Elixir modules in ~/.config/alchemsh/lib/**/*.ex without losing bindings, history, stashes, or running services.",
      options: [
        "dir: path (default ~/.config/alchemsh/lib)"
      ],
      examples: [
        "reload()",
        "reload(dir: \"./scripts\")"
      ],
      see_also: ["deps"]
    },

    # -- OTP Services & File Watchers --
    "supervise" => %{
      kind: :helper,
      category: :otp,
      sig: "supervise(name, command, opts \\\\ [])",
      summary: "Start a background OS command under alchemsh's OTP DynamicSupervisor with automatic crash restarts and ring-buffered stdout+stderr logs.",
      options: [
        "restart: :on_failure (default) | :always | :never",
        "backoff_ms: integer (default 500)",
        "max_restarts: integer (default 10)",
        "max_logs: integer lines (default 500)",
        "cwd: path (default current cwd)",
        "env: map | keyword merged with session env (nil value deletes key)"
      ],
      examples: [
        "supervise(:api, \"mix phx.server\")",
        "supervise(:tunnel, \"ssh -N -L 5432:127.0.0.1:5432 prod\", restart: :always, backoff_ms: 2_000)"
      ],
      see_also: ["services", "logs", "restart_service", "stop_service", "on_change"]
    },
    "services" => %{
      kind: :helper,
      category: :otp,
      sig: "services()",
      summary: "List all OTP-supervised background services with status, OS PID, restart count, and command.",
      examples: ["services() |> show()"],
      see_also: ["supervise", "logs", "restart_service", "stop_service"]
    },
    "logs" => %{
      kind: :helper,
      category: :otp,
      sig: "logs(name, opts \\\\ [])",
      summary: "Read ring-buffered stdout+stderr lines for a supervised service or file watcher.",
      options: [
        "tail: integer | :all (default 50)"
      ],
      examples: [
        "logs(:api, tail: 40) |> show()",
        "logs(:api, tail: :all) |> lines() |> where(~r/ERROR/) |> show()"
      ],
      see_also: ["supervise", "services", "on_change"]
    },
    "restart_service" => %{
      kind: :helper,
      category: :otp,
      sig: "restart_service(name)",
      summary: "Cleanly terminate descendant OS processes, reset the restart counter, and respawn a supervised service.",
      examples: ["restart_service(:api)"],
      see_also: ["supervise", "stop_service", "services"]
    },
    "stop_service" => %{
      kind: :helper,
      category: :otp,
      sig: "stop_service(name)",
      summary: "Stop and remove a supervised service, cleanly terminating descendant OS processes.",
      examples: ["stop_service(:api)"],
      see_also: ["supervise", "restart_service", "services"]
    },
    "on_change" => %{
      kind: :helper,
      category: :otp,
      sig: "on_change(glob, action, opts \\\\ []) | on_change(name, glob, action, opts \\\\ [])",
      summary: "Start a zero-dep OTP file watcher that polls `glob` (mtime + size) and runs a shell command string or 0-/1-arity Elixir function on changes.",
      options: [
        "interval_ms: integer (default 500, min 10)",
        "max_logs: integer (default 500)",
        "cwd: path",
        "env: map | keyword"
      ],
      examples: [
        "on_change(:tests, \"lib/**/*.ex\", \"mix test\")",
        "on_change(:notify, \"config/*.exs\", fn files -> IO.puts(\"Changed: \#{Enum.join(files, \", \")}\") end)"
      ],
      see_also: ["watchers", "stop_watcher", "logs", "supervise"]
    },
    "watchers" => %{
      kind: :helper,
      category: :otp,
      sig: "watchers()",
      summary: "List active OTP file watchers with name, glob, run count, and status.",
      examples: ["watchers() |> show()"],
      see_also: ["on_change", "stop_watcher", "logs"]
    },
    "stop_watcher" => %{
      kind: :helper,
      category: :otp,
      sig: "stop_watcher(name)",
      summary: "Stop and remove an active OTP file watcher.",
      examples: ["stop_watcher(:tests)"],
      see_also: ["on_change", "watchers"]
    },

    # -- Distributed BEAM Clustering & RPC --
    "attach" => %{
      kind: :helper,
      category: :cluster,
      sig: "attach(target, opts \\\\ [])",
      summary: "Connect this shell as a live distributed Erlang peer to `target` (auto-starts local distribution with shortnames or longnames inferred from `target`).",
      options: [
        "cookie: atom | string - sets local and per-node cookie",
        "name: atom | string - custom local node name"
      ],
      examples: [
        "attach(:\"aeon@127.0.0.1\", cookie: :my_cookie)",
        "nodes() |> pmap(&node_info/1) |> show()"
      ],
      see_also: ["detach", "nodes", "rpc", "multicall", "remote_eval", "node_info"]
    },
    "detach" => %{
      kind: :helper,
      category: :cluster,
      sig: "detach(target)",
      summary: "Disconnect from a connected remote BEAM node.",
      examples: ["detach(:\"aeon@127.0.0.1\")"],
      see_also: ["attach", "nodes"]
    },
    "nodes" => %{
      kind: :helper,
      category: :cluster,
      sig: "nodes()",
      summary: "Return the local node followed by all connected cluster peers ([node() | Node.list()]).",
      examples: ["nodes()"],
      see_also: ["attach", "node_info", "multicall"]
    },
    "rpc" => %{
      kind: :helper,
      category: :cluster,
      sig: "rpc(target, mod, fun, args \\\\ [], timeout \\\\ 15_000)",
      summary: "Execute :rpc.call/5 on `target` and return {:ok, value} or {:error, reason}.",
      examples: ["{:ok, mem} = rpc(:\"aeon@127.0.0.1\", :erlang, :memory, [])"],
      see_also: ["multicall", "remote_eval", "attach"]
    },
    "multicall" => %{
      kind: :helper,
      category: :cluster,
      sig: "multicall(mod, fun, args \\\\ [], opts \\\\ [])",
      summary: "Run an RPC in parallel across all connected nodes (or :nodes opt), returning [%{node, ok, result}] ready for show().",
      options: [
        "nodes: [node()] (default nodes())",
        "timeout: integer ms (default 15_000)"
      ],
      examples: ["multicall(:erlang, :system_info, [:process_count]) |> show()"],
      see_also: ["rpc", "nodes", "node_info"]
    },
    "remote_eval" => %{
      kind: :helper,
      category: :cluster,
      sig: "remote_eval(target, code, opts \\\\ [])",
      summary: "Evaluate an Elixir code string on a remote BEAM node and return {:ok, value} or {:error, reason}.",
      options: ["timeout: integer ms (default 15_000)"],
      examples: ["remote_eval(:\"aeon@127.0.0.1\", \"length(Process.list())\")"],
      see_also: ["rpc", "attach", "node_info"]
    },
    "node_info" => %{
      kind: :helper,
      category: :cluster,
      sig: "node_info(target \\\\ node())",
      summary: "Collect runtime metrics (memory_mb, processes, schedulers, run_queue, uptime_s, otp) for local or remote BEAM node.",
      examples: [
        "node_info() |> show()",
        "nodes() |> pmap(&node_info/1) |> show()"
      ],
      see_also: ["attach", "nodes", "multicall"]
    },

    # -- Portable SSH & Fleet Ops --
    "ssh_run" => %{
      kind: :helper,
      category: :ssh,
      sig: "ssh_run(host, command, opts \\\\ [])",
      summary: "Run a command on a remote host via SSH (with automatic ControlMaster connection multiplexing).",
      options: [
        "multiplex: true (default) | false, persist: 60, port:, user:, identity:, stderr_to_stdout: false"
      ],
      examples: ["ssh_run(\"prod\", \"uptime\")"],
      see_also: ["ssh_stream", "ssh_map", "ssh"]
    },
    "ssh_stream" => %{
      kind: :helper,
      category: :ssh,
      sig: "ssh_stream(host, command, opts \\\\ [])",
      summary: "Lazily stream stdout lines from a remote SSH command; stops the remote command via SIGPIPE when Enum.take finishes.",
      examples: [
        "ssh_stream(\"prod\", \"journalctl -f -u myapp\") |> Stream.filter(&String.contains?(&1, \"ERROR\")) |> Enum.take(5)"
      ],
      see_also: ["ssh_run", "ssh_map", "stream"]
    },
    "ssh_map" => %{
      kind: :helper,
      category: :ssh,
      sig: "ssh_map(hosts, command, opts \\\\ [])",
      summary: "Run a command across multiple hosts in parallel with SSH multiplexing, returning [%{host, status, out}] ready for show().",
      options: [
        "max_concurrency: integer (default 8)",
        "timeout: integer ms (default 30_000)"
      ],
      examples: [
        "ssh_map([\"web1\", \"web2\", \"db1\"], \"uptime\") |> show()"
      ],
      see_also: ["ssh_run", "ssh_stream", "pmap"]
    },

    # -- Foreign Shell & Python Venv --
    "source_sh" => %{
      kind: :helper,
      category: :foreign,
      sig: "source_sh(path, opts \\\\ []) | source-sh <file> [args...]",
      summary: "Source a POSIX/Bash script in a subshell, diff env -0 and pwd, and merge exported vars, $PATH updates, unsets, and cd directly into the live alchemsh session.",
      options: [
        "shell: path (default bash if found, else /bin/sh)",
        "args: [String.t()] - positional args passed to script",
        "apply: true (default) | false"
      ],
      examples: [
        "source-sh ~/.cargo/env",
        "source_sh(\".venv/bin/activate\")"
      ],
      see_also: ["source-sh", "env_from", "activate_venv", "source"]
    },
    "env_from" => %{
      kind: :helper,
      category: :foreign,
      sig: "env_from(command, opts \\\\ [])",
      summary: "Evaluate a POSIX/Bash command (or eval: true for commands that print export statements like `ssh-agent -s`) and apply its env diff to the live session.",
      options: [
        "eval: true | false (default false) - eval stdout of command",
        "shell: path, apply: true (default) | false"
      ],
      examples: [
        "env_from(\"export FOO=bar\")",
        "env_from(\"ssh-agent -s\", eval: true)"
      ],
      see_also: ["source_sh", "source-sh"]
    },
    "activate_venv" => %{
      kind: :helper,
      category: :foreign,
      sig: "activate_venv(dir \\\\ nil, opts \\\\ [])",
      summary: "Pure-Elixir fast activation of a Python .venv or venv directory (sets VIRTUAL_ENV and prepends bin/ to $PATH). Enable automatic activation on cd with `set auto_venv on`.",
      examples: [
        "activate_venv()",
        "set auto_venv on"
      ],
      see_also: ["deactivate_venv", "source_sh", "set"]
    },
    "deactivate_venv" => %{
      kind: :helper,
      category: :foreign,
      sig: "deactivate_venv(opts \\\\ [])",
      summary: "Deactivate the active Python virtualenv and restore $PATH, VIRTUAL_ENV, and PYTHONHOME.",
      examples: ["deactivate_venv()"],
      see_also: ["activate_venv", "set"]
    },

    # -- Shell Builtins --
    "cd" => %{
      kind: :builtin,
      category: :builtin,
      sig: "cd [dir | -]",
      summary: "Change directory (defaults to $HOME; `-` jumps to $OLDPWD). Updates PWD/OLDPWD, runs on_chdir hooks, auto-venv (if enabled), and trusted AutoEnv sync.",
      examples: ["cd /var/tank/projects", "cd -", "cd"],
      see_also: ["pwd", "pushd", "popd", "z", "trust"]
    },
    "pwd" => %{
      kind: :builtin,
      category: :builtin,
      sig: "pwd",
      summary: "Print the current working directory.",
      examples: ["pwd"],
      see_also: ["cd", "dirs"]
    },
    "pushd" => %{
      kind: :builtin,
      category: :builtin,
      sig: "pushd [dir]",
      summary: "Push cwd onto the directory stack and cd to `dir` (with no args, swaps top of stack with cwd).",
      examples: ["pushd /tmp", "popd"],
      see_also: ["popd", "dirs", "cd"]
    },
    "popd" => %{
      kind: :builtin,
      category: :builtin,
      sig: "popd",
      summary: "Pop the top directory from the directory stack and cd into it.",
      examples: ["popd"],
      see_also: ["pushd", "dirs"]
    },
    "dirs" => %{
      kind: :builtin,
      category: :builtin,
      sig: "dirs",
      summary: "Print the directory stack (current directory followed by pushed directories).",
      examples: ["dirs"],
      see_also: ["pushd", "popd"]
    },
    "z" => %{
      kind: :builtin,
      category: :builtin,
      sig: "z [query]",
      summary: "Jump to the highest-ranked frecent directory matching `query` from history metadata (or print top 10 frecent directories with no args).",
      examples: ["z alchem", "z"],
      see_also: ["cd", "history"]
    },
    "export" => %{
      kind: :builtin,
      category: :builtin,
      sig: "export [NAME=VAL ...]",
      summary: "Export environment variables (or list all exported vars when given no args). PATH and *PATH vars are stored as real Elixir lists.",
      examples: ["export EDITOR=nvim", "export"],
      see_also: ["unset", "source-sh"]
    },
    "unset" => %{
      kind: :builtin,
      category: :builtin,
      sig: "unset NAME...",
      summary: "Remove one or more environment variables from the session and OS environment.",
      examples: ["unset MY_TOKEN"],
      see_also: ["export"]
    },
    "alias" => %{
      kind: :builtin,
      category: :builtin,
      sig: "alias [name [command...]] | Alchemsh.alias(name, cmd_or_fun)",
      summary: "Define, inspect, or list command aliases (or Elixir function aliases via Alchemsh.alias/2).",
      examples: ["alias ll ls -la", "alias ll", "alias"],
      see_also: ["unalias", "abbr", "command"]
    },
    "unalias" => %{
      kind: :builtin,
      category: :builtin,
      sig: "unalias name...",
      summary: "Delete one or more aliases.",
      examples: ["unalias ll"],
      see_also: ["alias"]
    },
    "abbr" => %{
      kind: :builtin,
      category: :builtin,
      sig: "abbr [name [expansion...]]",
      summary: "Fish-style inline abbreviations that expand on Space or Enter so full commands remain visible and recorded in history.",
      examples: ["abbr gs git status", "abbr gd git diff", "abbr"],
      see_also: ["unabbr", "alias"]
    },
    "unabbr" => %{
      kind: :builtin,
      category: :builtin,
      sig: "unabbr name...",
      summary: "Delete one or more abbreviations.",
      examples: ["unabbr gs"],
      see_also: ["abbr"]
    },
    "bind" => %{
      kind: :builtin,
      category: :builtin,
      sig: "bind [key [command...]] | Alchemsh.bind(spec, target)",
      summary: "Bind a key chord (e.g. `alt-g`, `ctrl-x ctrl-g`, `c-j`) to a shell command, editor action atom, or Elixir buffer widget function.",
      examples: [
        "bind alt-g git status",
        "Alchemsh.bind(\"alt-t\", :transpose)",
        "Alchemsh.bind(\"alt-s\", fn buf -> \"sudo \" <> buf end)",
        "bind"
      ],
      see_also: ["unbind", "keys"]
    },
    "unbind" => %{
      kind: :builtin,
      category: :builtin,
      sig: "unbind key...",
      summary: "Remove one or more custom keybindings.",
      examples: ["unbind alt-g"],
      see_also: ["bind", "keys"]
    },
    "source" => %{
      kind: :builtin,
      category: :builtin,
      sig: "source file",
      summary: "Evaluate an alchemsh script file line-by-line inside the current session. (For Bash/POSIX scripts, use `source-sh`.)",
      examples: ["source ~/.config/alchemsh/init.exs"],
      see_also: ["source-sh", "reload"]
    },
    "source-sh" => %{
      kind: :builtin,
      category: :builtin,
      sig: "source-sh file [args...]",
      summary: "Source a POSIX/Bash script in a subshell and merge its env, $PATH, unsets, and cd changes into the live alchemsh session.",
      examples: ["source-sh .venv/bin/activate", "source-sh ~/.cargo/env"],
      see_also: ["source_sh", "env_from", "source"]
    },
    "trust" => %{
      kind: :builtin,
      category: :builtin,
      sig: "trust [dir | --list]",
      summary: "Approve project-local .env / .alchemsh.exs in `dir` (default cwd) by recording its SHA-256 hash in ~/.config/alchemsh/trusted_dirs.json and loading it immediately. Leaving the directory restores prior env.",
      examples: ["trust", "trust --list"],
      see_also: ["untrust", "allow", "deny"]
    },
    "allow" => %{
      kind: :builtin,
      category: :builtin,
      sig: "allow [dir | --list]",
      summary: "Exact synonym for `trust`.",
      examples: ["allow"],
      see_also: ["trust", "untrust"]
    },
    "untrust" => %{
      kind: :builtin,
      category: :builtin,
      sig: "untrust [dir]",
      summary: "Revoke AutoEnv trust for `dir` (default cwd) and restore prior environment variables and aliases.",
      examples: ["untrust"],
      see_also: ["trust", "deny"]
    },
    "deny" => %{
      kind: :builtin,
      category: :builtin,
      sig: "deny [dir]",
      summary: "Exact synonym for `untrust`.",
      examples: ["deny"],
      see_also: ["untrust", "trust"]
    },
    "history" => %{
      kind: :builtin,
      category: :builtin,
      sig: "history [n | pattern]",
      summary: "Show command history (last `n` entries, or filtered by substring). Use Ctrl-R for fuzzy search with * wildcards, Ctrl-O (cwd), and Ctrl-S (ok status). History is stored in ~/.alchemsh_history.jsonl, or in $ALCHEMSH_HISTFILE when set.",
      examples: ["history 20", "history git"],
      see_also: ["z", "keys"]
    },
    "jobs" => %{
      kind: :builtin,
      category: :builtin,
      sig: "jobs",
      summary: "List background and Ctrl-Z stopped POSIX jobs.",
      examples: ["jobs"],
      see_also: ["fg", "bg", "disown", "services"]
    },
    "fg" => %{
      kind: :builtin,
      category: :builtin,
      sig: "fg [%id | id]",
      summary: "Resume a stopped or background job in the foreground with terminal control.",
      examples: ["fg", "fg %1"],
      see_also: ["jobs", "bg", "disown"]
    },
    "bg" => %{
      kind: :builtin,
      category: :builtin,
      sig: "bg [%id | id]",
      summary: "Resume a stopped job in the background.",
      examples: ["bg", "bg %1"],
      see_also: ["jobs", "fg", "disown"]
    },
    "disown" => %{
      kind: :builtin,
      category: :builtin,
      sig: "disown [%id | id]",
      summary: "Remove a job from alchemsh's job table without killing it.",
      examples: ["disown %1"],
      see_also: ["jobs", "fg", "bg"]
    },
    "which" => %{
      kind: :builtin,
      category: :builtin,
      sig: "which name",
      summary: "Show whether `name` resolves to a shell builtin, alias, or executable path on $PATH.",
      examples: ["which git", "which cd"],
      see_also: ["type", "command"]
    },
    "type" => %{
      kind: :builtin,
      category: :builtin,
      sig: "type name",
      summary: "Exact synonym for `which`.",
      examples: ["type ls"],
      see_also: ["which"]
    },
    "set" => %{
      kind: :builtin,
      category: :builtin,
      sig: "set [option on|off|auto|carapace|fish]",
      summary: "Inspect or toggle interactive shell options.",
      options: [
        "auto_cd (on|off)            - type a directory name to cd into it",
        "starship (auto|on|off)      - Starship prompt integration",
        "shell_integration (on|off)  - OSC 7/133/0 terminal markers",
        "transient_prompt (on|off)   - collapse submitted multiline prompt to > ",
        "rprompt (on|off)            - right-aligned duration/exit status prompt",
        "external_completer (auto|carapace|fish|off) - external CLI completer",
        "auto_venv (on|off)          - auto-activate Python .venv on cd",
        "vi_mode (on|off)            - Vi normal/insert line editing",
        "highlight (on|off)          - live syntax highlighting",
        "autosuggest (on|off)        - fish-style inline history suffix",
        "git_dirty (on|off)          - dirty marker in built-in prompt"
      ],
      examples: ["set", "set transient_prompt on", "set auto_venv on", "set vi_mode on"],
      see_also: ["config"]
    },
    "command" => %{
      kind: :builtin,
      category: :builtin,
      sig: "command name [args...]",
      summary: "Execute `name` bypassing any alias with the same name.",
      examples: ["command ls -la"],
      see_also: ["alias", "which"]
    },
    "help" => %{
      kind: :builtin,
      category: :builtin,
      sig: "help [topic] | help(:topic)",
      summary: "Show the overview (no args) or detailed usage, options, and examples for any builtin, helper, or concept.",
      examples: ["help", "help memo", "help cols", "help supervise", "help keys"],
      see_also: ["set", "keys", "pipes", "sigils"]
    },
    "exit" => %{
      kind: :builtin,
      category: :builtin,
      sig: "exit [code]",
      summary: "Exit alchemsh with integer status `code` (defaults to last_status).",
      examples: ["exit", "exit 0"],
      see_also: ["quit"]
    },
    "quit" => %{
      kind: :builtin,
      category: :builtin,
      sig: "quit [code]",
      summary: "Exact synonym for `exit`.",
      examples: ["quit"],
      see_also: ["exit"]
    },
    "true" => %{
      kind: :builtin,
      category: :builtin,
      sig: "true",
      summary: "Return exit status 0 (use `command true` or `true && ...` since bare `true` is an Elixir boolean).",
      examples: ["true && echo ok"],
      see_also: ["false"]
    },
    "false" => %{
      kind: :builtin,
      category: :builtin,
      sig: "false",
      summary: "Return exit status 1 (use `command false` or `false || ...` since bare `false` is an Elixir boolean).",
      examples: ["false || echo fallback"],
      see_also: ["true"]
    },

    # -- Concept Topics --
    "pipes" => %{
      kind: :topic,
      category: :topic,
      sig: "cmd | lines |> ... | cmd | stream |> ... | cmd |> fn()",
      summary: "Bridge Unix stdout into Elixir: `|` hands output to `lines` (list), `input` (raw string), or `stream` (lazy port Stream); `|>` captures stdout and pipes into any Elixir function.",
      examples: [
        "cat /etc/os-release |> kv() |> show()",
        "ls | lines |> stat() |> top(5, :size) |> show()",
        "yes y | stream |> Enum.take(5)"
      ],
      see_also: ["sigils", "stream", "lines", "cols"]
    },
    "sigils" => %{
      kind: :topic,
      category: :topic,
      sig: "~o(cmd) / $(cmd) | ~p(cmd) | ~x(cmd) / $[cmd] | \#{expr} | @{list}",
      summary: "Run shell commands inside Elixir (~o captures stdout, ~p returns %Result{}, ~x runs foreground) and splice Elixir back into shell (\#{expr} single value, @{list} splats args).",
      examples: [
        "branch = ~o(git branch --show-current)",
        "res = ~p(curl -sf https://example.com)",
        "files = stat(\"*.ex\") |> pluck(:name); wc -l @{files}"
      ],
      see_also: ["pipes"]
    },
    "stream" => %{
      kind: :topic,
      category: :topic,
      sig: "cmd | stream |> Stream... |> Enum.take(n)",
      summary: "Lazy pull-driven Erlang port stream in an isolated owner process. Closes the OS pipe (SIGPIPE) as soon as downstream halts -- O(1) memory even on infinite producers like `yes`.",
      examples: [
        "yes y | stream |> Enum.take(3)",
        "find / -type f | stream |> Stream.filter(&String.ends_with?(&1, \".conf\")) |> Enum.take(5)"
      ],
      see_also: ["pipes", "lines", "ssh_stream"]
    },
    "keys" => %{
      kind: :topic,
      category: :topic,
      sig: "Interactive line-editor keybindings",
      summary: "Emacs defaults + optional Vi mode (`set vi_mode on`) + user `bind` chords.",
      options: [
        "Ctrl-R            - fuzzy history search (Ctrl-O: cwd, Ctrl-S: ok status, * globs)",
        "Ctrl-T            - fuzzy file picker (inserts path at cursor)",
        "Alt-C             - fuzzy directory jumper",
        "Ctrl-X Ctrl-E / Alt-E - edit buffer in $EDITOR",
        "Alt-.             - insert/cycle last argument from previous commands",
        "Ctrl-Y / Ctrl-_   - yank from kill ring / undo last edit",
        "Right / Ctrl-Right- accept full / next word of autosuggestion",
        "Up / Down         - prefix-filtered history search when line is non-empty",
        "Ctrl-L / Ctrl-C   - clear screen / interrupt command or Elixir loop"
      ],
      examples: [
        "bind alt-g git status",
        "set vi_mode on"
      ],
      see_also: ["bind", "unbind", "set"]
    },
    "config" => %{
      kind: :topic,
      category: :topic,
      sig: "Alchemsh.config(opts) | ~/.config/alchemsh/init.exs",
      summary: "Configure shell behavior in ~/.config/alchemsh/init.exs, plugins/*.exs, personal lib/*.ex, or live via `set`.",
      examples: [
        "Alchemsh.config(transient_prompt: true, auto_venv: true)",
        "Alchemsh.rprompt(fn ctx -> \"exit \#{ctx.last_status}\" end)"
      ],
      see_also: ["set", "bind", "reload"]
    },
    "deps" => %{
      kind: :topic,
      category: :topic,
      sig: "Alchemsh.deps(specs, opts \\\\ []) | Alchemsh.loaded_deps()",
      summary: "Install and load Hex or local Mix path dependencies at runtime with content-hashed caching in ~/.cache/alchemsh/deps (instant reload on subsequent shells).",
      examples: [
        "Alchemsh.deps([{:req, \"~> 0.5\"}])",
        "Alchemsh.loaded_deps()"
      ],
      see_also: ["reload", "config"]
    },
    "ssh" => %{
      kind: :topic,
      category: :topic,
      sig: "alchemsh ssh [ssh-opts] [--no-config] [--bundle out.tar.gz] <host>",
      summary: "Bootstrap and launch alchemsh (with your init.exs and plugins) on remote hosts via cached tarball upload, or run multiplexed fleet ops via ssh_run/ssh_stream/ssh_map.",
      examples: [
        "alchemsh ssh user@host",
        "ssh_map([\"web1\", \"web2\"], \"uptime\") |> show()"
      ],
      see_also: ["ssh_run", "ssh_stream", "ssh_map"]
    }
  }

  @doc "Return all sorted help topic names (for Tab completion and lookup)."
  def topics, do: @entries |> Map.keys() |> Enum.sort()

  @doc "Render help output for `[]` (overview) or `[topic | _]`."
  def render([]), do: {:ok, overview()}

  def render([raw | _]) do
    name = normalize_topic(raw)

    case Map.fetch(@entries, name) do
      {:ok, entry} ->
        {:ok, format_entry(name, entry)}

      :error ->
        hint = suggest_topic(name)
        {:error, "help: unknown topic '#{name}'#{hint}\nRun 'help' for a list of topics.\n"}
    end
  end

  @doc "Render detailed help string for one topic (atom or binary), or overview if nil."
  def topic(nil), do: overview()

  def topic(name) do
    case render([to_string(name)]) do
      {:ok, text} -> text
      {:error, text} -> text
    end
  end

  @doc "Concise categorized overview printed by bare `help`."
  def overview do
    """
    alchemsh help -- run 'help <name>' for details, options, and examples
    (e.g. 'help memo', 'help cols', 'help supervise', 'help keys', 'help set')

    Builtins:
      Navigation:   cd  pwd  pushd  popd  dirs  z
      Env & Shell:  export  unset  source  source-sh  set  command  which  type
      Shortcuts:    alias  unalias  abbr  unabbr  bind  unbind
      Auto-Env:     trust  untrust  allow  deny
      Jobs & Core:  jobs  fg  bg  disown  history  help  exit  quit  true  false

    Auto-Imported Elixir Helpers:
      Data & View:  stat  cols  where  pick  pluck  top  bottom  tally  table  show
      Formats/IO:   open  save  from_json  to_json  from_toml  to_toml  csv  to_csv
                    jsonl  kv  regex_table  hexdump  clip  paste  lines  glob
      ETS & Async:  memo  unmemo  clear_memo  stash  fetch  unstash  stashed
                    pmap  retry  reload  v  last_result
      OTP & Watch:  supervise  services  logs  restart_service  stop_service
                    on_change  watchers  stop_watcher
      BEAM Cluster: attach  detach  nodes  rpc  multicall  remote_eval  node_info
      SSH & Venv:   ssh_run  ssh_stream  ssh_map  source_sh  env_from
                    activate_venv  deactivate_venv

    Concepts:
      pipes  sigils  stream  keys  config  deps  ssh
    """
  end

  defp format_entry(name, entry) do
    kind_label =
      case entry.kind do
        :builtin -> "shell builtin"
        :helper -> "auto-imported Elixir helper"
        :topic -> "topic"
      end

    sections = [
      "#{name} (#{kind_label})",
      "  Usage: #{entry.sig}",
      "",
      "  #{entry.summary}"
    ]

    sections =
      case Map.get(entry, :options, []) do
        [] ->
          sections

        opts ->
          sections ++ ["", "  Options:"] ++ Enum.map(opts, &("    " <> &1))
      end

    sections =
      case Map.get(entry, :examples, []) do
        [] ->
          sections

        examples ->
          sections ++ ["", "  Examples:"] ++ Enum.map(examples, &("    " <> &1))
      end

    sections =
      case Map.get(entry, :see_also, []) do
        [] -> sections
        refs -> sections ++ ["", "  See also: " <> Enum.join(refs, ", ")]
      end

    Enum.join(sections, "\n") <> "\n"
  end

  defp normalize_topic(raw) do
    raw
    |> to_string()
    |> String.trim()
    |> String.trim_leading(":")
    |> String.replace(~r/\/\d+$/, "")
    |> String.trim_trailing("()")
  end

  defp suggest_topic(name) do
    len = String.length(name)

    max_dist =
      cond do
        len <= 3 -> 1
        len <= 7 -> 2
        true -> 3
      end

    matches =
      topics()
      |> Enum.flat_map(fn cand ->
        d = Suggest.distance(name, cand)
        if d > 0 and d <= max_dist, do: [{d, abs(len - String.length(cand)), cand}], else: []
      end)
      |> Enum.sort()
      |> Enum.take(3)
      |> Enum.map(&elem(&1, 2))

    case matches do
      [] -> ""
      list -> " (did you mean: #{Enum.join(list, ", ")}?)"
    end
  end
end
