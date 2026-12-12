defmodule Alchemsh.Store do
  @moduledoc """
  Session-scoped ETS stash, TTL memoization, concurrency/resilience primitives
  (`pmap/3`, `retry/3`), and hot-reloadable personal modules under
  `~/.config/alchemsh/lib/*.ex`.
  """

  alias Alchemsh.REPL
  alias Alchemsh.Result

  @table :alchemsh_store
  @default_ttl_ms 300_000
  @default_timeout_ms 30_000
  @default_backoff_ms 250
  @default_backoff_factor 2

  # -- ETS Stash --

  @doc """
  Store `value` under `key` in the session ETS stash and return `value`.
  """
  def stash(key, value) do
    :ets.insert(ensure_table(), {{:stash, key}, value})
    value
  end

  @doc """
  Retrieve the stashed value for `key`, or `default` if not present.
  """
  def fetch(key, default \\ nil) do
    case :ets.lookup(ensure_table(), {:stash, key}) do
      [{{:stash, ^key}, value}] -> value
      [] -> default
    end
  end

  @doc """
  Remove `key` from the session ETS stash.
  """
  def unstash(key) do
    :ets.delete(ensure_table(), {:stash, key})
    :ok
  end

  @doc """
  List all stashed entries as maps (`%{key, type, preview}`) sorted by key,
  ready to pipe into `table/1`.
  """
  def stashed do
    ensure_table()
    |> :ets.match_object({{:stash, :_}, :_})
    |> Enum.map(fn {{:stash, key}, val} ->
      %{key: key, type: type_name(val), preview: short_inspect(val)}
    end)
    |> Enum.sort_by(& &1.key)
  end

  # -- TTL Memoization --

  @doc """
  Memoize the result of `fun.()` under `key` with the default TTL (300_000 ms).
  """
  def memo(key, fun) when is_function(fun, 0) do
    memo(key, [], fun)
  end

  @doc """
  Memoize the result of `fun.()` under `key`.

  Options:
    * `:ttl` - time-to-live in milliseconds or `:infinity` (default `300_000`)
    * `:force` - bypass any cached value and recompute (default `false`)
  """
  def memo(key, opts, fun) when is_list(opts) and is_function(fun, 0) do
    table = ensure_table()
    ttl = Keyword.get(opts, :ttl, @default_ttl_ms)
    force = Keyword.get(opts, :force, false) == true

    if not force do
      case lookup_memo(table, key) do
        {:hit, value} -> value
        :miss -> compute_and_store_memo(table, key, ttl, fun)
      end
    else
      compute_and_store_memo(table, key, ttl, fun)
    end
  end

  @doc """
  Evict a single memoized entry by `key`.
  """
  def unmemo(key) do
    :ets.delete(ensure_table(), {:memo, key})
    :ok
  end

  @doc """
  Clear all memoized entries while preserving stashed values.
  """
  def clear_memo do
    :ets.match_delete(ensure_table(), {{:memo, :_}, :_, :_})
    :ok
  end

  @doc """
  Clear all stashed and memoized entries.
  """
  def clear_all do
    :ets.delete_all_objects(ensure_table())
    :ok
  end

  # -- Concurrency & Resilience --

  @doc """
  Map `fun` over `enum` concurrently using `Task.async_stream/3`.

  Options:
    * `:concurrency` - max parallel tasks (default `System.schedulers_online() * 2`)
    * `:timeout` - per-item timeout in ms (default `30_000`)
    * `:ordered` - preserve input order (default `true`)
    * `:on_error` - `:raise` (default) or `:tuple` (returns `{:error, reason}` on failure)
  """
  def pmap(enum, fun, opts \\ []) when is_function(fun, 1) and is_list(opts) do
    concurrency =
      Keyword.get(opts, :concurrency, System.schedulers_online() * 2)

    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    ordered = Keyword.get(opts, :ordered, true)
    on_error = Keyword.get(opts, :on_error, :raise)

    wrapped = fn item ->
      try do
        {:__alchemsh_pmap_ok__, fun.(item)}
      rescue
        error -> {:__alchemsh_pmap_error__, {:exception, error, __STACKTRACE__}}
      catch
        :exit, reason -> {:__alchemsh_pmap_error__, {:exit, reason}}
        :throw, value -> {:__alchemsh_pmap_error__, {:throw, value}}
      end
    end

    enum
    |> Task.async_stream(wrapped,
      max_concurrency: concurrency,
      timeout: timeout,
      ordered: ordered,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, {:__alchemsh_pmap_ok__, value}} ->
        value

      {:ok, {:__alchemsh_pmap_error__, {:exception, error, stacktrace}}} ->
        handle_pmap_exception(on_error, error, stacktrace)

      {:ok, {:__alchemsh_pmap_error__, {:exit, reason}}} ->
        handle_pmap_exit(on_error, reason)

      {:ok, {:__alchemsh_pmap_error__, {:throw, value}}} ->
        handle_pmap_exit(on_error, {:nocatch, value})

      {:exit, reason} ->
        handle_pmap_exit(on_error, reason)
    end)
  end

  @doc """
  Run `fun.()` up to `attempts` times with default exponential backoff.
  """
  def retry(attempts, fun) when is_integer(attempts) and attempts >= 1 and is_function(fun, 0) do
    retry(attempts, [], fun)
  end

  @doc """
  Run `fun.()` up to `attempts` times, retrying on raised exceptions,
  `{:error, _}` tuples, or non-zero `%Alchemsh.Result{}` structs.

  Options:
    * `:backoff` - initial delay in ms (default `250`), multiplied by `:factor` each attempt
    * `:factor` - backoff multiplier (default `2`)
    * `:jitter` - randomize sleep duration when `true` (default `false`)
  """
  def retry(attempts, opts, fun)
      when is_integer(attempts) and attempts >= 1 and is_list(opts) and is_function(fun, 0) do
    backoff = Keyword.get(opts, :backoff, @default_backoff_ms)
    factor = Keyword.get(opts, :factor, @default_backoff_factor)
    jitter = Keyword.get(opts, :jitter, false) == true

    do_retry(1, attempts, backoff, factor, jitter, fun)
  end

  # -- Hot-Reloadable Personal Modules --

  @doc """
  Return the personal modules directory (`~/.config/alchemsh/lib`).
  """
  def lib_dir(ctx \\ nil) do
    Path.join(REPL.config_dir(ctx || Alchemsh.current()), "lib")
  end

  @doc """
  Compile and hot-reload all `*.ex` files under `lib_dir/0` (or `opts[:dir]`).

  Returns `{:ok, loaded_modules}` or `{:error, message}`.
  """
  def reload(opts \\ []) when is_list(opts) do
    dir = Keyword.get(opts, :dir) || lib_dir()

    if File.dir?(dir) do
      files =
        dir
        |> Path.join("**/*.ex")
        |> Path.wildcard()
        |> Enum.sort()

      case files do
        [] ->
          {:ok, []}

        _ ->
          compile_with_reload_options(files)
      end
    else
      {:ok, []}
    end
  end

  # -- Private Helpers --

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

  defp lookup_memo(table, key) do
    case :ets.lookup(table, {:memo, key}) do
      [{{:memo, ^key}, :infinity, value}] ->
        {:hit, value}

      [{{:memo, ^key}, expires_at, value}] when is_integer(expires_at) ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:hit, value}
        else
          :ets.delete(table, {:memo, key})
          :miss
        end

      [] ->
        :miss
    end
  end

  defp compute_and_store_memo(table, key, ttl, fun) do
    value = fun.()
    expires_at = compute_expiry(ttl)
    :ets.insert(table, {{:memo, key}, expires_at, value})
    value
  end

  defp compute_expiry(:infinity), do: :infinity

  defp compute_expiry(ms) when is_integer(ms) do
    System.monotonic_time(:millisecond) + ms
  end

  defp compute_expiry(other) do
    raise ArgumentError, "invalid :ttl option for memo/3: #{inspect(other)}"
  end

  defp handle_pmap_exception(:tuple, error, _stacktrace), do: {:error, error}

  defp handle_pmap_exception(_on_error, error, stacktrace) do
    reraise error, stacktrace
  end

  defp handle_pmap_exit(:tuple, reason), do: {:error, reason}

  defp handle_pmap_exit(_on_error, reason) do
    raise Alchemsh.Error, message: "pmap task failed: #{inspect(reason)}"
  end

  defp do_retry(attempt, max_attempts, delay, factor, jitter, fun) do
    outcome =
      try do
        {:value, fun.()}
      rescue
        error -> {:raised, error, __STACKTRACE__}
      end

    case outcome do
      {:raised, error, stacktrace} ->
        if attempt < max_attempts do
          sleep_backoff(delay, jitter)
          do_retry(attempt + 1, max_attempts, next_delay(delay, factor), factor, jitter, fun)
        else
          reraise error, stacktrace
        end

      {:value, {:error, _} = err} ->
        if attempt < max_attempts do
          sleep_backoff(delay, jitter)
          do_retry(attempt + 1, max_attempts, next_delay(delay, factor), factor, jitter, fun)
        else
          err
        end

      {:value, %Result{status: status} = res} when status != 0 ->
        if attempt < max_attempts do
          sleep_backoff(delay, jitter)
          do_retry(attempt + 1, max_attempts, next_delay(delay, factor), factor, jitter, fun)
        else
          res
        end

      {:value, value} ->
        value
    end
  end

  defp sleep_backoff(delay, _jitter) when not is_number(delay) or delay <= 0, do: :ok

  defp sleep_backoff(delay, true) do
    ms = delay |> Kernel.*(0.5 + :rand.uniform() * 0.5) |> round() |> max(1)
    Process.sleep(ms)
  end

  defp sleep_backoff(delay, false) do
    Process.sleep(round(delay))
  end

  defp next_delay(delay, factor) when is_number(delay) and is_number(factor) do
    round(delay * factor)
  end

  defp compile_with_reload_options(files) do
    prev_ignore = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      compile_files(files)
    after
      Code.put_compiler_option(:ignore_module_conflict, prev_ignore)
    end
  end

  defp compile_files(files) do
    result =
      Enum.reduce_while(files, {:ok, []}, fn file, {:ok, acc} ->
        case compile_one(file) do
          {:ok, mods} -> {:cont, {:ok, acc ++ mods}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)

    case result do
      {:ok, mods} -> {:ok, Enum.uniq(mods)}
      {:error, _} = err -> err
    end
  end

  defp compile_one(file) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_file(file)}
        rescue
          error -> {:error, Exception.message(error)}
        catch
          kind, reason -> {:error, Exception.format(kind, reason)}
        end
      end)

    case result do
      {:ok, compiled} ->
        {:ok, Enum.map(compiled, fn {mod, _bytecode} -> mod end)}

      {:error, message} ->
        {:error, format_compile_error(file, message, diagnostics)}
    end
  end

  defp format_compile_error(file, message, diagnostics) do
    errors =
      diagnostics
      |> Enum.filter(&(Map.get(&1, :severity) == :error))
      |> Enum.map(&Map.get(&1, :message))
      |> Enum.reject(&is_nil/1)

    detail =
      case errors do
        [] -> message
        list -> Enum.join(list, "; ")
      end

    if String.contains?(detail, file) do
      detail
    else
      "#{file}: #{detail}"
    end
  end

  defp type_name(nil), do: "nil"
  defp type_name(val) when is_boolean(val), do: "boolean"
  defp type_name(val) when is_atom(val), do: "atom"
  defp type_name(val) when is_integer(val), do: "integer"
  defp type_name(val) when is_float(val), do: "float"
  defp type_name(val) when is_binary(val), do: if(String.valid?(val), do: "string", else: "binary")
  defp type_name(val) when is_bitstring(val), do: "bitstring"
  defp type_name(val) when is_list(val), do: "list"
  defp type_name(val) when is_tuple(val), do: "tuple"
  defp type_name(%{__struct__: mod}) when is_atom(mod), do: inspect(mod)
  defp type_name(val) when is_map(val), do: "map"
  defp type_name(val) when is_function(val), do: "function"
  defp type_name(val) when is_pid(val), do: "pid"
  defp type_name(val) when is_port(val), do: "port"
  defp type_name(val) when is_reference(val), do: "reference"

  defp short_inspect(val, max_len \\ 60) do
    text =
      val
      |> inspect(limit: 10, printable_limit: 60)
      |> String.replace(~r/\s+/, " ")

    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 3) <> "..."
    else
      text
    end
  end
end
