defmodule Alchemsh.Cluster do
  @moduledoc """
  Distributed BEAM node management, RPC, remote evaluation, and introspection.
  """

  @default_timeout 15_000

  @doc """
  Ensure the local BEAM node has distribution started.

  If the node is already alive, returns `{:ok, node()}`. Otherwise starts
  distribution via `:net_kernel.start/2` with a unique local node name for the
  given `name_type` (`:shortnames` or `:longnames`), optionally setting the
  node cookie when `:cookie` is provided in `opts`.

  Returns `{:ok, node()}` or `{:error, reason}` without crashing when `epmd`
  is not running.
  """
  def ensure_distributed(name_type \\ :shortnames, opts \\ [])
      when name_type in [:shortnames, :longnames] and is_list(opts) do
    if Node.alive?() do
      {:ok, node()}
    else
      local_name = local_node_name(name_type, opts)

      try do
        case :net_kernel.start(local_name, %{name_domain: name_type}) do
          {:ok, _pid} ->
            maybe_set_local_cookie(Keyword.get(opts, :cookie))
            {:ok, node()}

          {:error, {:already_started, _pid}} ->
            maybe_set_local_cookie(Keyword.get(opts, :cookie))
            {:ok, node()}

          {:error, reason} ->
            {:error, normalize_start_error(reason)}
        end
      rescue
        e -> {:error, e}
      catch
        :exit, reason -> {:error, normalize_start_error(reason)}
      end
    end
  end

  @doc """
  Detect `:longnames` or `:shortnames` for a target node name.

  Returns `:longnames` when the host part after `@` contains a dot (for example
  `:"app@127.0.0.1"` or `"app@prod.internal"`), otherwise `:shortnames`.
  """
  def name_type_for(target_node) when is_atom(target_node) or is_binary(target_node) do
    case String.split(to_string(target_node), "@", parts: 2) do
      [_name, host] ->
        if String.contains?(host, "."), do: :longnames, else: :shortnames

      _ ->
        :shortnames
    end
  end

  @doc """
  Attach to a target distributed BEAM node (atom or string).

  Ensures local distribution is started with the matching name type, optionally
  configures a per-node cookie via `:cookie`, and connects with `Node.connect/1`.
  """
  def attach(target, opts \\ [])
      when (is_atom(target) or is_binary(target)) and is_list(opts) do
    target_atom = to_node(target)
    name_type = name_type_for(target_atom)

    with {:ok, _local} <- ensure_distributed(name_type, opts) do
      case Keyword.get(opts, :cookie) do
        nil -> :ok
        cookie -> Node.set_cookie(target_atom, to_cookie(cookie))
      end

      case Node.connect(target_atom) do
        true -> {:ok, target_atom}
        false -> {:error, :connect_failed}
        :ignored -> {:error, :not_distributed}
      end
    end
  end

  @doc """
  Disconnect from a connected BEAM node.

  Returns `:ok` on disconnect, or `{:error, :not_connected}` if the node was
  not connected or distribution is not active.
  """
  def detach(target) when is_atom(target) or is_binary(target) do
    case Node.disconnect(to_node(target)) do
      true -> :ok
      false -> {:error, :not_connected}
      :ignored -> {:error, :not_connected}
    end
  end

  @doc """
  Return the local node followed by all connected peer nodes.
  """
  def nodes do
    [node() | Node.list()]
  end

  @doc """
  Execute an RPC call on `target` via `:rpc.call/5`.

  Converts `{:badrpc, reason}` into `{:error, reason}` and wraps successful
  return values in `{:ok, value}`.
  """
  def rpc(target, mod, fun, args \\ [], timeout \\ @default_timeout)
      when (is_atom(target) or is_binary(target)) and is_atom(mod) and is_atom(fun) and
             is_list(args) do
    case :rpc.call(to_node(target), mod, fun, args, timeout) do
      {:badrpc, reason} -> {:error, reason}
      value -> {:ok, value}
    end
  end

  @doc """
  Execute `mod.fun(args...)` across multiple nodes in parallel via `Task.async_stream/3`.

  Options:
  - `:nodes` - list of target nodes (defaults to `nodes/0`)
  - `:timeout` - per-node RPC timeout in milliseconds (defaults to `15_000`)

  Returns a list of `%{node: n, ok: boolean, result: value_or_error}` maps
  ready for `Alchemsh.Helpers.table/1`.
  """
  def multicall(mod, fun, args \\ [], opts \\ [])
      when is_atom(mod) and is_atom(fun) and is_list(args) and is_list(opts) do
    targets = opts |> Keyword.get(:nodes, nodes()) |> Enum.map(&to_node/1)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    stream_timeout = if is_integer(timeout), do: timeout + 1_000, else: timeout

    results =
      targets
      |> Task.async_stream(
        fn target -> rpc(target, mod, fun, args, timeout) end,
        ordered: true,
        timeout: stream_timeout,
        on_timeout: :kill_task
      )
      |> Enum.to_list()

    Enum.zip_with(targets, results, fn target, entry ->
      case entry do
        {:ok, {:ok, value}} -> %{node: target, ok: true, result: value}
        {:ok, {:error, reason}} -> %{node: target, ok: false, result: reason}
        {:exit, reason} -> %{node: target, ok: false, result: reason}
      end
    end)
  end

  @doc """
  Evaluate an Elixir code string on `target` via `Code.eval_string/1`.

  Returns `{:ok, value}` on success or `{:error, reason}` on failure.
  """
  def remote_eval(target, code, opts \\ [])
      when (is_atom(target) or is_binary(target)) and is_binary(code) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case rpc(target, Code, :eval_string, [code], timeout) do
      {:ok, {value, _binding}} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Collect runtime metrics for `target` (defaults to `node()`).

  Returns a map with `:node`, `:memory_mb`, `:processes`, `:schedulers`,
  `:run_queue`, `:uptime_s`, and `:otp` ready for `Alchemsh.Helpers.table/1`.
  """
  def node_info(target \\ node()) when is_atom(target) or is_binary(target) do
    target_atom = to_node(target)

    if target_atom == node() do
      local_node_info(target_atom)
    else
      remote_node_info(target_atom)
    end
  end

  defp local_node_info(target_atom) do
    {wall_ms, _} = :erlang.statistics(:wall_clock)

    %{
      node: target_atom,
      memory_mb: bytes_to_mb(:erlang.memory(:total)),
      processes: :erlang.system_info(:process_count),
      schedulers: :erlang.system_info(:schedulers_online),
      run_queue: :erlang.statistics(:run_queue),
      uptime_s: div(wall_ms, 1_000),
      otp: :erlang.system_info(:otp_release) |> List.to_string()
    }
  end

  defp remote_node_info(target_atom) do
    with {:ok, memory_bytes} <- rpc(target_atom, :erlang, :memory, [:total]),
         {:ok, processes} <- rpc(target_atom, :erlang, :system_info, [:process_count]),
         {:ok, schedulers} <- rpc(target_atom, :erlang, :system_info, [:schedulers_online]),
         {:ok, run_queue} <- rpc(target_atom, :erlang, :statistics, [:run_queue]),
         {:ok, {wall_ms, _}} <- rpc(target_atom, :erlang, :statistics, [:wall_clock]),
         {:ok, otp_release} <- rpc(target_atom, :erlang, :system_info, [:otp_release]) do
      %{
        node: target_atom,
        memory_mb: bytes_to_mb(memory_bytes),
        processes: processes,
        schedulers: schedulers,
        run_queue: run_queue,
        uptime_s: div(wall_ms, 1_000),
        otp: List.to_string(otp_release)
      }
    else
      {:error, reason} ->
        %{
          node: target_atom,
          memory_mb: nil,
          processes: nil,
          schedulers: nil,
          run_queue: nil,
          uptime_s: nil,
          otp: nil,
          error: reason
        }
    end
  end

  defp bytes_to_mb(bytes) when is_number(bytes) do
    Float.round(bytes / 1_048_576, 2)
  end

  defp local_node_name(name_type, opts) do
    case Keyword.get(opts, :name) do
      nil ->
        pid = System.pid()

        case name_type do
          :shortnames -> String.to_atom("alchemsh_#{pid}")
          :longnames -> String.to_atom("alchemsh_#{pid}@127.0.0.1")
        end

      custom ->
        to_node(custom)
    end
  end

  defp maybe_set_local_cookie(nil), do: :ok

  defp maybe_set_local_cookie(cookie) do
    Node.set_cookie(to_cookie(cookie))
    :ok
  end

  defp to_node(target) when is_atom(target), do: target
  defp to_node(target) when is_binary(target), do: target |> String.trim() |> String.to_atom()

  defp to_cookie(cookie) when is_atom(cookie), do: cookie
  defp to_cookie(cookie) when is_binary(cookie), do: String.to_atom(cookie)

  defp normalize_start_error(
         {:shutdown, {:failed_to_start_child, :net_kernel, {:EXIT, :nodistribution}}}
       ) do
    :epmd_not_running
  end

  defp normalize_start_error(
         {{:shutdown, {:failed_to_start_child, :net_kernel, {:EXIT, :nodistribution}}}, _}
       ) do
    :epmd_not_running
  end

  defp normalize_start_error(reason), do: reason
end
