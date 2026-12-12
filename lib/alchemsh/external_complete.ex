defmodule Alchemsh.ExternalComplete do
  @moduledoc """
  External tab-completion adapters for Carapace and Fish with ETS TTL caching
  and strict per-invocation timeouts so Tab completion never hangs.
  """

  alias Alchemsh.Context
  alias Alchemsh.Which

  @table :alchemsh_ext_complete
  @default_timeout_ms 250
  @default_ttl_ms 5_000

  @type candidate_meta :: {String.t(), String.t()}

  @doc """
  Return sorted, deduplicated completion strings from the configured external
  completer backend (`:auto`, `:carapace`, `:fish`, or `false`).
  """
  @spec candidates(String.t(), [String.t()], String.t(), Context.t(), keyword()) :: [String.t()]
  def candidates(cmd, args_before_cursor, prefix, ctx, opts \\ []) do
    cmd
    |> candidates_with_meta(args_before_cursor, prefix, ctx, opts)
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  Return sorted, deduplicated `{value, description}` completion tuples from the
  configured external completer backend (`:auto`, `:carapace`, `:fish`, or `false`).
  """
  @spec candidates_with_meta(String.t(), [String.t()], String.t(), Context.t(), keyword()) ::
          [candidate_meta()]
  def candidates_with_meta(cmd, args_before_cursor, prefix, ctx, opts \\ [])

  def candidates_with_meta(cmd, args_before_cursor, prefix, %Context{} = ctx, opts)
      when is_binary(cmd) and cmd != "" and is_list(args_before_cursor) and is_binary(prefix) and
             is_list(opts) do
    case select_backend(ctx, opts) do
      :none ->
        []

      {backend, bin} ->
        args = Enum.map(args_before_cursor, &to_string/1)
        fetch_cached(backend, bin, cmd, args, prefix, ctx, opts)
    end
  rescue
    _ -> []
  end

  def candidates_with_meta(_cmd, _args_before_cursor, _prefix, _ctx, _opts), do: []

  @doc """
  Clear all cached external completion entries from the ETS table.
  """
  @spec clear_cache() :: :ok
  def clear_cache do
    case :ets.whereis(@table) do
      :undefined -> :ok
      tid -> :ets.delete_all_objects(tid)
    end

    :ok
  end

  # -- Backend Selection --

  defp select_backend(ctx, opts) do
    mode =
      if Keyword.has_key?(opts, :backend) do
        Keyword.get(opts, :backend)
      else
        Map.get(ctx.config || %{}, :external_completer, :auto)
      end

    case mode do
      false ->
        :none

      :carapace ->
        pick_bin(:carapace, ctx, opts)

      :fish ->
        pick_bin(:fish, ctx, opts)

      :auto ->
        case pick_bin(:carapace, ctx, opts) do
          {:carapace, _bin} = found -> found
          :none -> pick_bin(:fish, ctx, opts)
        end

      _ ->
        :none
    end
  end

  defp pick_bin(backend, ctx, opts) do
    bin =
      if Keyword.has_key?(opts, backend) do
        Keyword.get(opts, backend)
      else
        Which.find(Atom.to_string(backend), ctx)
      end

    if is_binary(bin) and bin != "" and Which.executable?(bin) do
      {backend, bin}
    else
      :none
    end
  end

  # -- ETS TTL Cache --

  defp fetch_cached(backend, bin, cmd, args, prefix, ctx, opts) do
    use_cache = Keyword.get(opts, :cache, true) == true
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    key = {backend, cmd, args, prefix}

    if use_cache do
      table = ensure_table()

      case lookup_cache(table, key) do
        {:hit, items} ->
          items

        :miss ->
          items = run_backend(backend, bin, cmd, args, prefix, ctx, opts)
          store_cache(table, key, items, ttl_ms)
          items
      end
    else
      run_backend(backend, bin, cmd, args, prefix, ctx, opts)
    end
  end

  defp lookup_cache(table, key) do
    case :ets.lookup(table, key) do
      [{^key, expires_at, items}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:hit, items}
        else
          :ets.delete(table, key)
          :miss
        end

      [] ->
        :miss
    end
  end

  defp store_cache(table, key, items, ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(table, {key, expires_at, items})
    :ok
  end

  defp store_cache(_table, _key, _items, _ttl_ms), do: :ok

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined -> create_table()
      tid -> tid
    end
  end

  defp create_table do
    parent = self()
    ref = make_ref()

    spawn(fn ->
      result =
        try do
          tid =
            :ets.new(@table, [
              :named_table,
              :public,
              :set,
              read_concurrency: true,
              write_concurrency: true
            ])

          {:ok, tid}
        rescue
          ArgumentError -> :exists
        end

      send(parent, {ref, result})

      case result do
        {:ok, _tid} ->
          receive do
            :stop -> :ok
          end

        :exists ->
          :ok
      end
    end)

    receive do
      {^ref, {:ok, tid}} ->
        tid

      {^ref, :exists} ->
        case :ets.whereis(@table) do
          :undefined -> create_table()
          tid -> tid
        end
    end
  end

  # -- Backend Runners --

  defp run_backend(:carapace, bin, cmd, args, prefix, ctx, opts) do
    argv = [cmd, "export", cmd] ++ args ++ [prefix]
    timeout_ms = timeout_option(opts)

    case exec_with_timeout(bin, argv, ctx, timeout_ms) do
      {:ok, output} -> parse_carapace_json(output)
      :error -> []
    end
  end

  defp run_backend(:fish, bin, cmd, args, prefix, ctx, opts) do
    cmdline = build_fish_cmdline(cmd, args, prefix)
    fish_script = "complete -C " <> fish_quote(cmdline)
    argv = ["--no-config", "-c", fish_script]
    timeout_ms = timeout_option(opts)

    case exec_with_timeout(bin, argv, ctx, timeout_ms) do
      {:ok, output} -> parse_fish_tsv(output)
      :error -> []
    end
  end

  defp timeout_option(opts) do
    case Keyword.get(opts, :timeout_ms, @default_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_timeout_ms
    end
  end

  defp exec_with_timeout(bin, argv, ctx, timeout_ms) do
    cmd_opts = build_cmd_opts(ctx)
    parent = self()
    ref = make_ref()

    {pid, mon_ref} =
      spawn_monitor(fn ->
        result =
          try do
            case System.cmd(bin, argv, cmd_opts) do
              {out, 0} when is_binary(out) -> {:ok, out}
              _ -> :error
            end
          rescue
            _ -> :error
          catch
            _, _ -> :error
          end

        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon_ref, [:flush])
        result

      {:DOWN, ^mon_ref, :process, ^pid, _reason} ->
        :error
    after
      timeout_ms ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^mon_ref, :process, ^pid, _reason} -> :ok
        after
          50 -> Process.demonitor(mon_ref, [:flush])
        end

        :error
    end
  end

  defp build_cmd_opts(ctx) do
    env = Context.export_env(ctx)
    base = [env: env]

    if is_binary(ctx.cwd) and File.dir?(ctx.cwd) do
      Keyword.put(base, :cd, ctx.cwd)
    else
      base
    end
  end

  # -- Parsers --

  defp parse_carapace_json(output) when is_binary(output) do
    trimmed = String.trim(output)

    if trimmed == "" do
      []
    else
      case JSON.decode(trimmed) do
        {:ok, %{"values" => values}} when is_list(values) ->
          values
          |> Enum.flat_map(&extract_carapace_entry/1)
          |> normalize_candidates()

        _ ->
          []
      end
    end
  rescue
    _ -> []
  end

  defp extract_carapace_entry(%{"value" => value} = entry)
       when is_binary(value) and value != "" do
    desc =
      case Map.get(entry, "description") do
        text when is_binary(text) -> String.trim(text)
        _ -> ""
      end

    [{value, desc}]
  end

  defp extract_carapace_entry(_), do: []

  defp parse_fish_tsv(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      clean = String.trim_trailing(line, "\r")

      case String.split(clean, "\t", parts: 2) do
        [value, desc] when value != "" ->
          [{value, String.trim(desc)}]

        [value] when value != "" ->
          [{value, ""}]

        _ ->
          []
      end
    end)
    |> normalize_candidates()
  end

  defp normalize_candidates(entries) do
    entries
    |> Enum.reduce(%{}, fn {value, desc}, acc ->
      case Map.fetch(acc, value) do
        {:ok, existing} when existing != "" -> acc
        _ -> Map.put(acc, value, desc)
      end
    end)
    |> Enum.sort_by(fn {value, _desc} -> value end)
  end

  # -- Fish Quoting --

  defp build_fish_cmdline(cmd, args, prefix) do
    parts = [cmd | args] |> Enum.map(&fish_word/1)
    Enum.join(parts, " ") <> " " <> prefix
  end

  defp fish_word(word) do
    if String.contains?(word, [" ", "\t", "\n", "'", "\"", "\\", ";", "|", "&", "$", "(", ")"]) do
      fish_quote(word)
    else
      word
    end
  end

  defp fish_quote(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("'", "\\'")

    "'" <> escaped <> "'"
  end
end
