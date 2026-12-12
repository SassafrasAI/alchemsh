defmodule Alchemsh.Helpers do
  @moduledoc """
  Ergonomic helpers auto-imported in alchemsh Elixir sessions.
  """

  alias Alchemsh.Result

  @doc "Display interactive alchemsh help overview or detailed usage/examples for `topic`."
  def help(topic \\ nil), do: topic |> Alchemsh.Help.topic() |> show()

  @doc "Return the last evaluated Elixir value."
  def v, do: Alchemsh.current().last_value

  @doc "Return the last shell `Alchemsh.Result`."
  def last_result, do: Alchemsh.current().last_result

  @doc "Run a command on a remote host via SSH (with ControlMaster multiplexing)."
  def ssh_run(host, command, opts \\ []), do: Alchemsh.SSH.run(host, command, opts)

  @doc "Stream stdout lines lazily from a remote command over SSH."
  def ssh_stream(host, command, opts \\ []), do: Alchemsh.SSH.stream(host, command, opts)

  @doc "Run a command across multiple hosts in parallel, returning rows ready for `table/1`."
  def ssh_map(hosts, command, opts \\ []), do: Alchemsh.SSH.map(hosts, command, opts)

  # OTP supervised services & file watchers
  @doc "Start a background command under alchemsh's OTP DynamicSupervisor with crash restarts and ring-buffered logs."
  def supervise(name, command, opts \\ []), do: Alchemsh.Services.start(name, command, opts)
  @doc "Stop and remove an OTP-supervised service (cleanly terminating descendant OS processes)."
  def stop_service(name), do: Alchemsh.Services.stop(name)
  @doc "Restart an OTP-supervised service and reset its restart counter."
  def restart_service(name), do: Alchemsh.Services.restart(name)
  @doc "Read buffered stdout+stderr lines for a supervised service or watcher (opts: `tail: 50 | :all`)."
  def logs(name, opts \\ []), do: Alchemsh.Services.logs(name, opts)
  @doc "List all OTP-supervised services as maps ready for `show/1`."
  def services, do: Alchemsh.Services.list()

  @doc "Watch files matching `glob` and run a shell command or 0-/1-arity Elixir function on change."
  def on_change(a, b), do: Alchemsh.Services.on_change(a, b)
  @doc "Watch files matching `glob` with options or explicit watcher name."
  def on_change(a, b, c), do: Alchemsh.Services.on_change(a, b, c)
  @doc "Watch files matching `glob` with explicit name, action, and options (`interval_ms:`, `max_logs:`, `cwd:`, `env:`)."
  def on_change(a, b, c, d), do: Alchemsh.Services.on_change(a, b, c, d)
  @doc "Stop and remove an active OTP file watcher."
  def stop_watcher(name), do: Alchemsh.Services.stop_watcher(name)
  @doc "List active OTP file watchers as maps ready for `show/1`."
  def watchers, do: Alchemsh.Services.watchers()

  # Distributed BEAM clustering & RPC
  @doc "Connect this shell to a live distributed Erlang/Elixir node (opts: `cookie:`, `name:`)."
  def attach(target, opts \\ []), do: Alchemsh.Cluster.attach(target, opts)
  @doc "Disconnect from a connected remote BEAM node."
  def detach(target), do: Alchemsh.Cluster.detach(target)
  @doc "List the local node followed by all connected cluster peer nodes."
  def nodes, do: Alchemsh.Cluster.nodes()
  @doc "Execute an RPC (`:rpc.call/5`) on `target`, returning `{:ok, value}` or `{:error, reason}`."
  def rpc(target, mod, fun, args \\ [], timeout \\ 15_000), do: Alchemsh.Cluster.rpc(target, mod, fun, args, timeout)
  @doc "Run an RPC in parallel across connected nodes, returning rows ready for `show/1`."
  def multicall(mod, fun, args \\ [], opts \\ []), do: Alchemsh.Cluster.multicall(mod, fun, args, opts)
  @doc "Evaluate an Elixir code string on a remote BEAM node."
  def remote_eval(target, code, opts \\ []), do: Alchemsh.Cluster.remote_eval(target, code, opts)
  @doc "Collect runtime metrics (memory, processes, schedulers, run_queue, uptime, otp) for a BEAM node."
  def node_info(target \\ node()), do: Alchemsh.Cluster.node_info(target)

  # ETS stash, TTL memoization, concurrency, retries, and hot-reload
  @doc "Store any Elixir value under `key` in the session ETS stash and return it."
  def stash(key, value), do: Alchemsh.Store.stash(key, value)
  @doc "Retrieve a stashed value from session ETS, or `default` if missing."
  def fetch(key, default \\ nil), do: Alchemsh.Store.fetch(key, default)
  @doc "Remove `key` from the session ETS stash."
  def unstash(key), do: Alchemsh.Store.unstash(key)
  @doc "List all stashed ETS entries as maps ready for `show/1`."
  def stashed, do: Alchemsh.Store.stashed()
  @doc "Cache the result of 0-arity `fun.()` in ETS under `key` (default TTL 300_000 ms)."
  def memo(key, fun) when is_function(fun, 0), do: Alchemsh.Store.memo(key, fun)
  @doc "Cache `fun.()` in ETS under `key` with options (`[ttl: ms | :infinity, force: boolean]`)."
  def memo(key, opts, fun), do: Alchemsh.Store.memo(key, opts, fun)
  @doc "Evict a single memoized key from ETS."
  def unmemo(key), do: Alchemsh.Store.unmemo(key)
  @doc "Clear all memoized entries from ETS (preserving stashed values)."
  def clear_memo, do: Alchemsh.Store.clear_memo()
  @doc "Run `fun` across `enum` concurrently via `Task.async_stream/3` (opts: `concurrency:`, `timeout:`, `ordered:`, `on_error:`)."
  def pmap(enum, fun, opts \\ []), do: Alchemsh.Store.pmap(enum, fun, opts)
  @doc "Retry 0-arity `fun.()` up to `attempts` times with exponential backoff."
  def retry(attempts, fun) when is_function(fun, 0), do: Alchemsh.Store.retry(attempts, fun)
  @doc "Retry 0-arity `fun.()` up to `attempts` times with options (`[backoff: 250, factor: 2, jitter: false]`)."
  def retry(attempts, opts, fun), do: Alchemsh.Store.retry(attempts, opts, fun)
  @doc "Compile and hot-reload personal Elixir modules in `~/.config/alchemsh/lib/**/*.ex`."
  def reload(opts \\ []), do: Alchemsh.Store.reload(opts)

  # Binary & structured text parsers
  @doc "Format binary data as a canonical plain-ASCII hex + ASCII dump (opts: `limit: 512 | :infinity`, `width: 16`)."
  def hexdump(data, opts \\ []), do: Alchemsh.Parsers.hexdump(data, opts)
  @doc "Parse newline-delimited JSON (JSONL / NDJSON) into a list of Elixir terms."
  def jsonl(input), do: Alchemsh.Parsers.jsonl(input)
  @doc "Parse RFC-4180 CSV or TSV text into maps or row lists (opts: `headers: true`, `delimiter: \",\"`)."
  def csv(input, opts \\ []), do: Alchemsh.Parsers.csv(input, opts)
  @doc "Encode a list of maps or lists into RFC-4180 CSV or TSV text."
  def to_csv(rows, opts \\ []), do: Alchemsh.IOFormats.to_csv(rows, opts)
  @doc "Parse TOML text into nested Elixir maps."
  def from_toml(input), do: Alchemsh.IOFormats.parse_toml(input)
  @doc "Serialize an Elixir map into TOML text."
  def to_toml(map), do: Alchemsh.IOFormats.encode_toml(map)
  @doc "Parse `KEY=VALUE` or `Key: Value` lines into a string-keyed map (opts: `sep: :auto | \"=\" | \":\"`)."
  def kv(input, opts \\ []), do: Alchemsh.Parsers.kv(input, opts)
  @doc "Extract named capture maps or positional capture lists from matching lines."
  def regex_table(input, regex), do: Alchemsh.Parsers.regex_table(input, regex)
  @doc "Parse headered whitespace-aligned Unix tables (`ps aux`, `df -h`, `docker ps`) into maps with zero regex."
  def cols(input, opts \\ []), do: Alchemsh.Parsers.cols(input, opts)

  # Auto-format file I/O and system clipboard
  @doc "Read and auto-parse a file by extension (`.json`, `.jsonl`, `.csv`, `.tsv`, `.toml`, `.env`, or raw text)."
  def open(path, opts \\ []), do: Alchemsh.IOFormats.open(path, opts)
  @doc "Auto-encode Elixir data by extension (`.json`, `.jsonl`, `.csv`, `.tsv`, `.toml`, `.env`) and write to `path`."
  def save(data, path, opts \\ []), do: Alchemsh.IOFormats.save(data, path, opts)
  @doc "Copy `data` to the system clipboard (`wl-copy`, `pbcopy`, `xclip`, `xsel`) and return `data` unchanged."
  def clip(data, opts \\ []), do: Alchemsh.IOFormats.clip(data, opts)
  @doc "Read text from the system clipboard (`wl-paste`, `pbpaste`, `xclip`, `xsel`)."
  def paste(opts \\ []), do: Alchemsh.IOFormats.paste(opts)

  # Foreign POSIX shell sourcing and virtualenv activation
  @doc "Source a POSIX/Bash script in a subshell and merge its env, `$PATH`, and `cd` changes into this session."
  def source_sh(path, opts \\ []), do: Alchemsh.Foreign.source_sh(path, opts)
  @doc "Run a POSIX shell command (or `eval: true` for export-printing tools like `ssh-agent -s`) and apply its env diff."
  def env_from(command, opts \\ []), do: Alchemsh.Foreign.env_from(command, opts)
  @doc "Activate a Python `.venv`/`venv` directory in pure Elixir (`VIRTUAL_ENV` + `$PATH`)."
  def activate_venv(dir \\ nil, opts \\ []), do: Alchemsh.Foreign.activate_venv(dir, opts)
  @doc "Deactivate the active Python virtualenv and restore `$PATH` and `VIRTUAL_ENV`."
  def deactivate_venv(opts \\ []), do: Alchemsh.Foreign.deactivate_venv(opts)

  # Terse shell-data pipeline helpers

  @doc """
  Stat files and return clean maps (`%{name, type, size, mtime, mode}`).

  - `stat()` stats all entries in the current directory.
  - `stat(pattern)` with glob wildcards (`*`, `?`, `[`, `{`) stats all matches.
  - `stat(path)` stats a single file or directory and returns one map.
  - `stat(paths)` stats an enumerable of paths (e.g. `ls | lines |> stat()`).
  """
  def stat do
    ctx = Alchemsh.current()

    ctx.cwd
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(&Path.join(ctx.cwd, &1))
    |> stat_paths(ctx.cwd)
  end

  def stat(path) when is_binary(path) do
    ctx = Alchemsh.current()

    if glob_pattern?(path) do
      path |> glob() |> stat_paths(ctx.cwd)
    else
      full = resolve_path(path, ctx.cwd)

      case stat_one(full, ctx.cwd) do
        {:ok, row} -> row
        {:error, reason} -> raise File.Error, reason: reason, action: "read file stats", path: full
      end
    end
  end

  def stat(paths) do
    ctx = Alchemsh.current()
    paths |> Enum.map(&resolve_path(&1, ctx.cwd)) |> stat_paths(ctx.cwd)
  end

  @doc """
  Filter an enumerable by predicate or regex (2-arity), or filter a list of maps
  where `key` matches an exact value, regex, or 1-arity predicate (3-arity).
  """
  def where(enum, %Regex{} = regex) do
    Enum.filter(enum, fn item -> not is_nil(item) and Regex.match?(regex, to_string(item)) end)
  end

  def where(enum, fun) when is_function(fun, 1), do: Enum.filter(enum, fun)

  def where(enum, key, matcher) do
    Enum.filter(enum, fn
      row when is_map(row) ->
        case fetch_field(row, key) do
          {:ok, val} -> match_field?(val, matcher)
          :error -> false
        end

      _ ->
        false
    end)
  end

  @doc """
  Keep only the requested keys from a map or from every map in a list.
  """
  def pick(map, keys) when is_map(map) and is_list(keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      case fetch_field_with_key(map, key) do
        {:ok, actual_key, val} -> Map.put(acc, actual_key, val)
        :error -> acc
      end
    end)
  end

  def pick(rows, keys) when is_list(keys) do
    Enum.map(rows, fn
      row when is_map(row) -> pick(row, keys)
      other -> other
    end)
  end

  @doc """
  Extract a single column `key` from a list of maps into a plain list.
  """
  def pluck(rows, key) do
    Enum.map(rows, fn
      row when is_map(row) ->
        case fetch_field(row, key) do
          {:ok, val} -> val
          :error -> nil
        end

      other ->
        other
    end)
  end

  @doc """
  Sort descending (automatically comparing numeric strings like `"12.4"` or
  `"85%"` numerically) and take the first `n` items.
  """
  def top(enum, n) when is_integer(n) and n >= 0 do
    enum |> sort_smart(& &1, :desc) |> Enum.take(n)
  end

  def top(enum, n, key_or_fun) when is_integer(n) and n >= 0 do
    enum |> sort_smart(extractor(key_or_fun), :desc) |> Enum.take(n)
  end

  @doc """
  Sort ascending (automatically comparing numeric strings numerically) and take
  the first `n` items.
  """
  def bottom(enum, n) when is_integer(n) and n >= 0 do
    enum |> sort_smart(& &1, :asc) |> Enum.take(n)
  end

  def bottom(enum, n, key_or_fun) when is_integer(n) and n >= 0 do
    enum |> sort_smart(extractor(key_or_fun), :asc) |> Enum.take(n)
  end

  @doc """
  Count frequencies of items (1-arity) or of field `key` across maps (2-arity),
  returning `[%{value: k, count: n}, ...]` sorted by count descending.
  """
  def tally(enum) do
    enum
    |> Enum.frequencies()
    |> Enum.map(fn {k, count} -> %{value: k, count: count} end)
    |> Enum.sort_by(fn %{value: v, count: c} -> {-c, to_string(v)} end)
  end

  def tally(enum, key) do
    enum
    |> pluck(key)
    |> tally()
  end

  @doc """
  Print a clean plain-ASCII view (aligned table for lists of maps or maps, raw
  text for binaries) and return `data` unchanged so `v()` and bindings keep the
  structured Elixir value without duplicate REPL inspect noise.

  Options:
    * `:max_col` - maximum cell width for table rendering (default `64`; pass
      `:infinity` to disable truncation).
  """
  def show(data, opts \\ []) do
    rendered = render_show(data, opts)
    if rendered != "", do: IO.puts(rendered)
    Process.put(:alchemsh_shown, {:ok, data})
    data
  end

  @doc "Split a string or `Alchemsh.Result` into non-trailing-blank lines."
  def lines(%Result{} = result), do: Result.lines(result)

  def lines(text) when is_binary(text) do
    case String.split(text, "\n") do
      [""] ->
        []

      list ->
        if List.last(list) == "", do: Enum.drop(list, -1), else: list
    end
  end

  def lines(enum), do: Enum.to_list(enum)

  @doc "Decode JSON text (or `Alchemsh.Result`) using Elixir's stdlib JSON module."
  def from_json(%Result{out: out}), do: from_json(out || "")
  def from_json(text) when is_binary(text), do: JSON.decode!(text)

  @doc "Encode an Elixir term to JSON."
  def to_json(term), do: JSON.encode!(term) |> IO.iodata_to_binary()

  @doc "Expand a glob pattern relative to the current shell directory."
  def glob(pattern) when is_binary(pattern) do
    ctx = Alchemsh.current()
    full = if Path.type(pattern) == :absolute, do: pattern, else: Path.join(ctx.cwd, pattern)
    Path.wildcard(full) |> Enum.sort()
  end

  @doc "Format a list of maps or rows as an aligned plain-ASCII table."
  def table(rows, opts \\ [])
  def table([], _opts), do: ""

  def table([%{} | _] = rows, opts) do
    max_col = Keyword.get(opts, :max_col, :infinity)

    headers =
      rows
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.sort_by(&to_string/1)

    header_strs = Enum.map(headers, &to_string/1)

    body =
      Enum.map(rows, fn row ->
        Enum.map(headers, fn k -> row |> Map.get(k, "") |> format_cell() |> truncate_cell(max_col) end)
      end)

    render_table(header_strs, body)
  end

  def table(rows, opts) when is_list(rows) do
    max_col = Keyword.get(opts, :max_col, :infinity)

    body =
      Enum.map(rows, fn
        row when is_list(row) -> Enum.map(row, &(format_cell(&1) |> truncate_cell(max_col)))
        row when is_tuple(row) -> row |> Tuple.to_list() |> Enum.map(&(format_cell(&1) |> truncate_cell(max_col)))
        other -> [other |> format_cell() |> truncate_cell(max_col)]
      end)

    render_table(nil, body)
  end

  defp render_table(headers, rows) do
    all = if headers, do: [headers | rows], else: rows
    col_count = all |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

    padded =
      Enum.map(all, fn row ->
        row ++ List.duplicate("", col_count - length(row))
      end)

    widths =
      for idx <- 0..(col_count - 1) do
        padded |> Enum.map(&(Enum.at(&1, idx) |> String.length())) |> Enum.max(fn -> 0 end)
      end

    format_row = fn row ->
      row
      |> Enum.zip(widths)
      |> Enum.map_join(" | ", fn {cell, w} -> String.pad_trailing(cell, w) end)
    end

    case headers do
      nil ->
        Enum.map_join(padded, "\n", format_row)

      _ ->
        [h | rest] = padded
        sep = Enum.map_join(widths, "-+-", &String.duplicate("-", &1))
        Enum.join([format_row.(h), sep | Enum.map(rest, format_row)], "\n")
    end
  end

  defp format_cell(nil), do: ""
  defp format_cell(v) when is_binary(v), do: v
  defp format_cell(v) when is_number(v) or is_atom(v), do: to_string(v)
  defp format_cell(v), do: inspect(v)

  # -- Private helpers for stat/where/pick/pluck/top/bottom/show --

  defp glob_pattern?(path) do
    String.contains?(path, ["*", "?", "[", "{"])
  end

  defp resolve_path(path, cwd) do
    if Path.type(path) == :absolute, do: path, else: Path.join(cwd, path)
  end

  defp stat_paths(paths, cwd) do
    Enum.flat_map(paths, fn full ->
      case stat_one(full, cwd) do
        {:ok, row} -> [row]
        {:error, _} -> []
      end
    end)
  end

  defp stat_one(full, cwd) do
    stat_res =
      case File.stat(full) do
        {:ok, info} -> {:ok, info}
        {:error, _} -> File.lstat(full)
      end

    case stat_res do
      {:ok, %File.Stat{} = s} ->
        rel = Path.relative_to(full, cwd)

        {:ok,
         %{
           name: rel,
           type: s.type,
           size: s.size,
           mtime: format_mtime(s.mtime),
           mode: format_mode(s.mode)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp format_mtime({{y, m, d}, {hh, mm, ss}}) do
    "#{pad4(y)}-#{pad2(m)}-#{pad2(d)} #{pad2(hh)}:#{pad2(mm)}:#{pad2(ss)}"
  end

  defp format_mtime(other), do: inspect(other)

  defp format_mode(mode) when is_integer(mode) do
    mode
    |> Bitwise.band(0o7777)
    |> Integer.to_string(8)
    |> String.pad_leading(4, "0")
  end

  defp format_mode(_), do: ""

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
  defp pad4(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")

  defp fetch_field(map, key) do
    case fetch_field_with_key(map, key) do
      {:ok, _k, val} -> {:ok, val}
      :error -> :error
    end
  end

  defp fetch_field_with_key(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} ->
        {:ok, key, val}

      :error when is_atom(key) ->
        str = Atom.to_string(key)

        case Map.fetch(map, str) do
          {:ok, val} -> {:ok, str, val}
          :error -> :error
        end

      :error when is_binary(key) ->
        try do
          atom = String.to_existing_atom(key)

          case Map.fetch(map, atom) do
            {:ok, val} -> {:ok, atom, val}
            :error -> :error
          end
        rescue
          ArgumentError -> :error
        end

      :error ->
        :error
    end
  end

  defp match_field?(val, %Regex{} = regex) do
    not is_nil(val) and Regex.match?(regex, to_string(val))
  end

  defp match_field?(val, fun) when is_function(fun, 1), do: !!fun.(val)
  defp match_field?(val, expected), do: val == expected

  defp extractor(fun) when is_function(fun, 1), do: fun

  defp extractor(key) do
    fn
      row when is_map(row) ->
        case fetch_field(row, key) do
          {:ok, val} -> val
          :error -> nil
        end

      other ->
        other
    end
  end

  defp sort_smart(enum, key_fn, dir) do
    items = Enum.to_list(enum)
    pairs = Enum.map(items, fn item -> {item, key_fn.(item)} end)
    parsed = Enum.map(pairs, fn {item, raw} -> {item, raw, parse_sortable_number(raw)} end)

    numeric? =
      parsed != [] and
        Enum.all?(parsed, fn
          {_item, _raw, {:ok, _}} -> true
          _ -> false
        end)

    sorter = if dir == :desc, do: :desc, else: :asc

    if numeric? do
      parsed
      |> Enum.sort_by(fn {_item, _raw, {:ok, num}} -> num end, sorter)
      |> Enum.map(&elem(&1, 0))
    else
      pairs
      |> Enum.sort_by(fn {_item, raw} -> raw end, sorter)
      |> Enum.map(&elem(&1, 0))
    end
  end

  defp parse_sortable_number(n) when is_number(n), do: {:ok, n * 1.0}

  defp parse_sortable_number(bin) when is_binary(bin) do
    trimmed = bin |> String.trim() |> String.trim_trailing("%")

    case Float.parse(trimmed) do
      {num, ""} -> {:ok, num}
      _ -> :error
    end
  end

  defp parse_sortable_number(_), do: :error

  defp truncate_cell(str, :infinity), do: str

  defp truncate_cell(str, max) when is_integer(max) and max > 3 do
    if String.length(str) > max do
      String.slice(str, 0, max - 3) <> "..."
    else
      str
    end
  end

  defp truncate_cell(str, _), do: str

  defp render_show([], _opts), do: "(empty)"

  defp render_show([%{} | _] = rows, opts) do
    table(rows, max_col: Keyword.get(opts, :max_col, 64))
  end

  defp render_show(%Result{out: out}, _opts) when is_binary(out), do: String.trim_trailing(out, "\n")
  defp render_show(%Result{}, _opts), do: ""

  defp render_show(map, opts) when is_map(map) and not is_struct(map) do
    if map_size(map) == 0 do
      "(empty)"
    else
      map
      |> Map.to_list()
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.map(fn {k, v} -> %{key: k, value: v} end)
      |> table(max_col: Keyword.get(opts, :max_col, 64))
    end
  end

  defp render_show(bin, _opts) when is_binary(bin), do: String.trim_trailing(bin, "\n")

  defp render_show([first | _] = rows, opts) when is_list(first) or is_tuple(first) do
    table(rows, max_col: Keyword.get(opts, :max_col, 64))
  end

  defp render_show(rows, _opts) when is_list(rows) do
    Enum.map_join(rows, "\n", &format_cell/1)
  end

  defp render_show(other, _opts), do: inspect(other, pretty: true, limit: 50)
end
