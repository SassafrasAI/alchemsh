defmodule Alchemsh.Helpers do
  @moduledoc """
  Ergonomic helpers auto-imported in alchemsh Elixir sessions.
  """

  alias Alchemsh.Result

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
  def supervise(name, command, opts \\ []), do: Alchemsh.Services.start(name, command, opts)
  def stop_service(name), do: Alchemsh.Services.stop(name)
  def restart_service(name), do: Alchemsh.Services.restart(name)
  def logs(name, opts \\ []), do: Alchemsh.Services.logs(name, opts)
  def services, do: Alchemsh.Services.list()

  def on_change(a, b), do: Alchemsh.Services.on_change(a, b)
  def on_change(a, b, c), do: Alchemsh.Services.on_change(a, b, c)
  def on_change(a, b, c, d), do: Alchemsh.Services.on_change(a, b, c, d)
  def stop_watcher(name), do: Alchemsh.Services.stop_watcher(name)
  def watchers, do: Alchemsh.Services.watchers()

  # Distributed BEAM clustering & RPC
  def attach(target, opts \\ []), do: Alchemsh.Cluster.attach(target, opts)
  def detach(target), do: Alchemsh.Cluster.detach(target)
  def nodes, do: Alchemsh.Cluster.nodes()
  def rpc(target, mod, fun, args \\ [], timeout \\ 15_000), do: Alchemsh.Cluster.rpc(target, mod, fun, args, timeout)
  def multicall(mod, fun, args \\ [], opts \\ []), do: Alchemsh.Cluster.multicall(mod, fun, args, opts)
  def remote_eval(target, code, opts \\ []), do: Alchemsh.Cluster.remote_eval(target, code, opts)
  def node_info(target \\ node()), do: Alchemsh.Cluster.node_info(target)

  # ETS stash, TTL memoization, concurrency, retries, and hot-reload
  def stash(key, value), do: Alchemsh.Store.stash(key, value)
  def fetch(key, default \\ nil), do: Alchemsh.Store.fetch(key, default)
  def unstash(key), do: Alchemsh.Store.unstash(key)
  def stashed, do: Alchemsh.Store.stashed()
  def memo(key, fun) when is_function(fun, 0), do: Alchemsh.Store.memo(key, fun)
  def memo(key, opts, fun), do: Alchemsh.Store.memo(key, opts, fun)
  def unmemo(key), do: Alchemsh.Store.unmemo(key)
  def clear_memo, do: Alchemsh.Store.clear_memo()
  def pmap(enum, fun, opts \\ []), do: Alchemsh.Store.pmap(enum, fun, opts)
  def retry(attempts, fun) when is_function(fun, 0), do: Alchemsh.Store.retry(attempts, fun)
  def retry(attempts, opts, fun), do: Alchemsh.Store.retry(attempts, opts, fun)
  def reload(opts \\ []), do: Alchemsh.Store.reload(opts)

  # Binary & structured text parsers
  def hexdump(data, opts \\ []), do: Alchemsh.Parsers.hexdump(data, opts)
  def jsonl(input), do: Alchemsh.Parsers.jsonl(input)
  def csv(input, opts \\ []), do: Alchemsh.Parsers.csv(input, opts)
  def kv(input, opts \\ []), do: Alchemsh.Parsers.kv(input, opts)
  def regex_table(input, regex), do: Alchemsh.Parsers.regex_table(input, regex)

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
  def table([]), do: ""

  def table([%{} | _] = rows) do
    headers =
      rows
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.sort_by(&to_string/1)

    header_strs = Enum.map(headers, &to_string/1)

    body =
      Enum.map(rows, fn row ->
        Enum.map(headers, fn k -> format_cell(Map.get(row, k, "")) end)
      end)

    render_table(header_strs, body)
  end

  def table(rows) when is_list(rows) do
    body =
      Enum.map(rows, fn
        row when is_list(row) -> Enum.map(row, &format_cell/1)
        row when is_tuple(row) -> row |> Tuple.to_list() |> Enum.map(&format_cell/1)
        other -> [format_cell(other)]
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
end
