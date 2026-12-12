defmodule Alchemsh.Services do
  @moduledoc """
  Lazy OTP-supervised background shell services and file watchers.

  `Alchemsh.Services.Supervisor` (`DynamicSupervisor`) and
  `Alchemsh.Services.Registry` (`Registry`) are started lazily on first use,
  adding zero startup overhead when services or watchers are unused.
  """

  alias Alchemsh.Context
  alias Alchemsh.Services.Watcher
  alias Alchemsh.Services.Worker

  @supervisor Alchemsh.Services.Supervisor
  @registry Alchemsh.Services.Registry

  @doc """
  Ensure the service registry and dynamic supervisor are running.
  """
  def ensure_started do
    ensure_registry()
    ensure_supervisor()
    :ok
  end

  @doc """
  Start a supervised background shell service under `name`.

  Options:
  - `:restart` - `:always | :on_failure | :never` (default `:on_failure`)
  - `:backoff_ms` - delay before restarting after exit (default `500`)
  - `:max_restarts` - maximum automatic restarts before marking `:crashed` (default `10`)
  - `:max_logs` - maximum log lines kept in the ring buffer (default `500`)
  - `:cwd` - working directory (default current shell cwd)
  - `:env` - extra environment variables (map or list of `{key, value}` pairs)
  """
  def start(name, command, opts \\ [])
      when (is_atom(name) or is_binary(name)) and is_binary(command) and is_list(opts) do
    key = normalize_name(name)
    restart_policy = Keyword.get(opts, :restart, :on_failure)

    cond do
      key == "" ->
        {:error, :invalid_name}

      restart_policy not in [:always, :on_failure, :never] ->
        {:error, {:invalid_restart_policy, restart_policy}}

      true ->
        ensure_started()

        case lookup(:service, key) do
          {:ok, _pid} ->
            {:error, :already_started}

          :error ->
            ctx = Alchemsh.current()
            cwd = Keyword.get_lazy(opts, :cwd, fn -> ctx.cwd || File.cwd!() end)
            env = merge_env(ctx, Keyword.get(opts, :env))

            worker_opts = [
              name: name,
              key: key,
              command: command,
              restart: restart_policy,
              backoff_ms: max(Keyword.get(opts, :backoff_ms, 500), 0),
              max_restarts: max(Keyword.get(opts, :max_restarts, 10), 0),
              max_logs: max(Keyword.get(opts, :max_logs, 500), 1),
              cwd: cwd,
              env: env
            ]

            case DynamicSupervisor.start_child(@supervisor, {Worker, worker_opts}) do
              {:ok, pid} -> {:ok, pid}
              {:error, {:already_started, _pid}} -> {:error, :already_started}
              {:error, reason} -> {:error, reason}
            end
        end
    end
  end

  @doc """
  Cleanly stop and remove a supervised service.
  """
  def stop(name) when is_atom(name) or is_binary(name) do
    case lookup(:service, normalize_name(name)) do
      {:ok, pid} -> terminate_child(pid)
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Restart a supervised service and reset its restart counter.
  """
  def restart(name) when is_atom(name) or is_binary(name) do
    case lookup(:service, normalize_name(name)) do
      {:ok, pid} -> safe_call(pid, :restart)
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Return buffered stdout/stderr lines for a service (or watcher) joined by `"\\n"`.

  Options:
  - `:tail` - number of trailing lines to return (default `50`), or `:all`
  """
  def logs(name, opts \\ []) when (is_atom(name) or is_binary(name)) and is_list(opts) do
    key = normalize_name(name)
    tail = Keyword.get(opts, :tail, 50)

    case lookup(:service, key) do
      {:ok, pid} ->
        safe_call(pid, {:logs, tail})

      :error ->
        case lookup(:watcher, key) do
          {:ok, pid} -> safe_call(pid, {:logs, tail})
          :error -> {:error, :not_found}
        end
    end
  end

  @doc """
  List all supervised services as maps sorted by name, ready for `table/1`.
  """
  def list do
    :service
    |> registered_pids()
    |> Enum.flat_map(fn pid ->
      case safe_call(pid, :info) do
        %{} = info -> [info]
        _ -> []
      end
    end)
    |> Enum.sort_by(&to_string(&1.name))
  end

  @doc """
  Start a polling file watcher that runs a shell command or callback on changes.

  Supports:
  - `on_change("lib/**/*.ex", "mix test")`
  - `on_change("lib/**/*.ex", "mix test", interval_ms: 200)`
  - `on_change(:tests, "lib/**/*.ex", fn files -> ... end, interval_ms: 200)`
  """
  def on_change(name_or_glob, glob_or_action, maybe_action \\ nil, opts \\ []) do
    {name, glob, action, watcher_opts} =
      parse_on_change_args(name_or_glob, glob_or_action, maybe_action, opts)

    key = normalize_name(name)

    cond do
      key == "" ->
        {:error, :invalid_name}

      not is_binary(glob) ->
        {:error, :invalid_glob}

      not valid_action?(action) ->
        {:error, :invalid_action}

      true ->
        ensure_started()

        case lookup(:watcher, key) do
          {:ok, _pid} ->
            {:error, :already_started}

          :error ->
            ctx = Alchemsh.current()
            cwd = Keyword.get_lazy(watcher_opts, :cwd, fn -> ctx.cwd || File.cwd!() end)
            env = merge_env(ctx, Keyword.get(watcher_opts, :env))

            child_opts = [
              name: name,
              key: key,
              glob: glob,
              action: action,
              interval_ms: max(Keyword.get(watcher_opts, :interval_ms, 500), 10),
              max_logs: max(Keyword.get(watcher_opts, :max_logs, 500), 1),
              cwd: cwd,
              env: env
            ]

            case DynamicSupervisor.start_child(@supervisor, {Watcher, child_opts}) do
              {:ok, pid} -> {:ok, pid}
              {:error, {:already_started, _pid}} -> {:error, :already_started}
              {:error, reason} -> {:error, reason}
            end
        end
    end
  end

  @doc """
  Cleanly stop and remove a file watcher.
  """
  def stop_watcher(name) when is_atom(name) or is_binary(name) do
    case lookup(:watcher, normalize_name(name)) do
      {:ok, pid} -> terminate_child(pid)
      :error -> {:error, :not_found}
    end
  end

  @doc """
  List all active file watchers as maps sorted by name, ready for `table/1`.
  """
  def watchers do
    :watcher
    |> registered_pids()
    |> Enum.flat_map(fn pid ->
      case safe_call(pid, :info) do
        %{} = info -> [info]
        _ -> []
      end
    end)
    |> Enum.sort_by(&to_string(&1.name))
  end

  @doc """
  Stop all running services and watchers cleanly.
  """
  def stop_all do
    case Process.whereis(@supervisor) do
      nil ->
        :ok

      _sup ->
        for {_, pid, _, _} <- DynamicSupervisor.which_children(@supervisor), is_pid(pid) do
          DynamicSupervisor.terminate_child(@supervisor, pid)
        end

        :ok
    end
  end

  @doc false
  def push_log(queue, count, max_logs, line) do
    queue = :queue.in(line, queue)

    if count >= max_logs do
      {{:value, _dropped}, trimmed} = :queue.out(queue)
      {trimmed, count}
    else
      {queue, count + 1}
    end
  end

  @doc false
  def format_logs(queue, partial_line, tail) do
    lines = :queue.to_list(queue)

    lines =
      case partial_line do
        [] -> lines
        chunks -> lines ++ [IO.iodata_to_binary(Enum.reverse(chunks))]
      end

    selected =
      case tail do
        :all -> lines
        n when is_integer(n) and n <= 0 -> []
        n when is_integer(n) -> Enum.take(lines, -n)
        _ -> Enum.take(lines, -50)
      end

    Enum.join(selected, "\n")
  end

  @doc false
  def normalize_name(name) when is_atom(name), do: Atom.to_string(name)
  def normalize_name(name) when is_binary(name), do: name
  def normalize_name(_), do: ""

  defp parse_on_change_args(glob, action, nil, opts) do
    {glob, glob, action, opts}
  end

  defp parse_on_change_args(glob, action, inline_opts, opts) when is_list(inline_opts) do
    {glob, glob, action, Keyword.merge(inline_opts, opts)}
  end

  defp parse_on_change_args(name, glob, action, opts) do
    {name, glob, action, opts}
  end

  defp valid_action?(action) when is_binary(action), do: true
  defp valid_action?(action) when is_function(action, 0), do: true
  defp valid_action?(action) when is_function(action, 1), do: true
  defp valid_action?(_), do: false

  defp ensure_registry do
    case Process.whereis(@registry) do
      nil ->
        case Registry.start_link(keys: :unique, name: @registry) do
          {:ok, pid} ->
            Process.unlink(pid)
            :ok

          {:error, {:already_started, _pid}} ->
            :ok
        end

      _pid ->
        :ok
    end
  end

  defp ensure_supervisor do
    case Process.whereis(@supervisor) do
      nil ->
        case DynamicSupervisor.start_link(strategy: :one_for_one, name: @supervisor) do
          {:ok, pid} ->
            Process.unlink(pid)
            :ok

          {:error, {:already_started, _pid}} ->
            :ok
        end

      _pid ->
        :ok
    end
  end

  defp lookup(kind, key) do
    case Process.whereis(@registry) do
      nil ->
        :error

      _reg ->
        case Registry.lookup(@registry, {kind, key}) do
          [{pid, _value}] -> {:ok, pid}
          [] -> :error
        end
    end
  end

  defp registered_pids(kind) do
    case Process.whereis(@registry) do
      nil ->
        []

      _reg ->
        Registry.select(@registry, [{{{kind, :_}, :"$1", :_}, [], [:"$1"]}])
    end
  end

  defp terminate_child(pid) do
    case Process.whereis(@supervisor) do
      nil ->
        {:error, :not_found}

      _sup ->
        case DynamicSupervisor.terminate_child(@supervisor, pid) do
          :ok -> :ok
          {:error, :not_found} -> {:error, :not_found}
        end
    end
  end

  defp safe_call(pid, request) do
    try do
      GenServer.call(pid, request, 5_000)
    catch
      :exit, _ -> {:error, :not_found}
    end
  end

  defp merge_env(ctx, nil), do: Context.export_env(ctx)

  defp merge_env(ctx, extra) when is_map(extra) or is_list(extra) do
    base = Context.export_env(ctx) |> Map.new()

    extra
    |> Enum.reduce(base, fn {k, v}, acc ->
      key = to_string(k)

      if is_nil(v) do
        Map.delete(acc, key)
      else
        Map.put(acc, key, Context.export_string(key, v))
      end
    end)
    |> Map.to_list()
  end
end

defmodule Alchemsh.Services.Worker do
  @moduledoc """
  GenServer managing a single supervised OS shell service via an Erlang Port.
  """

  use GenServer, restart: :temporary

  alias Alchemsh.Services

  @registry Alchemsh.Services.Registry

  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {@registry, {:service, key}}})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      name: Keyword.fetch!(opts, :name),
      key: Keyword.fetch!(opts, :key),
      command: Keyword.fetch!(opts, :command),
      cwd: Keyword.fetch!(opts, :cwd),
      env: Keyword.fetch!(opts, :env),
      restart_policy: Keyword.get(opts, :restart, :on_failure),
      backoff_ms: Keyword.get(opts, :backoff_ms, 500),
      max_restarts: Keyword.get(opts, :max_restarts, 10),
      max_logs: Keyword.get(opts, :max_logs, 500),
      logs: :queue.new(),
      log_count: 0,
      partial_line: [],
      status: :running,
      restarts: 0,
      last_exit: nil,
      started_at: nil,
      port: nil,
      os_pid: nil,
      restart_timer: nil
    }

    {:ok, spawn_port(state)}
  end

  @impl true
  def handle_call(:restart, _from, state) do
    state = cancel_timer(state)
    cleanup_port(state.port, state.os_pid)

    reset_state = %{
      state
      | port: nil,
        os_pid: nil,
        restarts: 0,
        last_exit: nil,
        partial_line: []
    }

    {:reply, :ok, spawn_port(reset_state)}
  end

  def handle_call({:logs, tail}, _from, state) do
    {:reply, Services.format_logs(state.logs, state.partial_line, tail), state}
  end

  def handle_call(:info, _from, state) do
    info = %{
      name: state.name,
      status: state.status,
      restarts: state.restarts,
      os_pid: state.os_pid,
      command: state.command
    }

    {:reply, info, state}
  end

  @impl true
  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = IO.iodata_to_binary(Enum.reverse([chunk | state.partial_line]))
    {logs, log_count} = Services.push_log(state.logs, state.log_count, state.max_logs, line)
    {:noreply, %{state | logs: logs, log_count: log_count, partial_line: []}}
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | partial_line: [chunk | state.partial_line]}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    state = flush_partial(state)
    state = %{state | port: nil, os_pid: nil, last_exit: code}

    should_restart? =
      state.restart_policy == :always or
        (state.restart_policy == :on_failure and code != 0)

    cond do
      should_restart? and state.restarts < state.max_restarts ->
        timer = Process.send_after(self(), :do_restart, state.backoff_ms)
        {:noreply, %{state | status: :restarting, restart_timer: timer}}

      code == 0 ->
        {:noreply, %{state | status: :stopped}}

      true ->
        {:noreply, %{state | status: :crashed}}
    end
  end

  def handle_info(:do_restart, %{status: :restarting} = state) do
    state = %{state | restarts: state.restarts + 1, restart_timer: nil}
    {:noreply, spawn_port(state)}
  end

  def handle_info(:do_restart, state) do
    {:noreply, %{state | restart_timer: nil}}
  end

  def handle_info({old_port, _msg}, state) when is_port(old_port) do
    {:noreply, state}
  end

  def handle_info({:EXIT, old_port, _reason}, state) when is_port(old_port) do
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    _ = cancel_timer(state)
    cleanup_port(state.port, state.os_pid)
    Registry.unregister(@registry, {:service, state.key})
    :ok
  end

  defp spawn_port(state) do
    state = cancel_timer(state)

    port_env =
      Enum.map(state.env, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 16_384},
        {:args, ["-c", state.command]},
        {:cd, String.to_charlist(state.cwd)},
        {:env, port_env}
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    %{
      state
      | port: port,
        os_pid: os_pid,
        status: :running,
        started_at: System.system_time(:second),
        partial_line: []
    }
  end

  defp flush_partial(%{partial_line: []} = state), do: state

  defp flush_partial(state) do
    line = IO.iodata_to_binary(Enum.reverse(state.partial_line))
    {logs, log_count} = Services.push_log(state.logs, state.log_count, state.max_logs, line)
    %{state | logs: logs, log_count: log_count, partial_line: []}
  end

  defp cancel_timer(%{restart_timer: nil} = state), do: state

  defp cancel_timer(%{restart_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | restart_timer: nil}
  end

  defp cleanup_port(port, os_pid) do
    pids =
      if is_integer(os_pid) do
        descendant_pids(os_pid) ++ [os_pid]
      else
        []
      end

    send_signal(pids, "-TERM")
    close_port(port)

    case alive_pids(pids) do
      [] ->
        :ok

      still_alive ->
        Process.sleep(20)

        case alive_pids(still_alive) do
          [] -> :ok
          stubborn -> send_signal(stubborn, "-KILL")
        end
    end
  end

  defp close_port(port) when is_port(port) do
    if Port.info(port) != nil do
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp close_port(_), do: :ok

  defp descendant_pids(root_pid) do
    case System.find_executable("ps") do
      nil ->
        []

      ps ->
        case System.cmd(ps, ["-eo", "pid=,ppid="], stderr_to_stdout: true) do
          {out, 0} ->
            children_map =
              out
              |> String.split("\n", trim: true)
              |> Enum.reduce(%{}, fn line, acc ->
                case String.split(line) do
                  [pid_s, ppid_s] ->
                    with {pid, ""} <- Integer.parse(pid_s),
                         {ppid, ""} <- Integer.parse(ppid_s) do
                      Map.update(acc, ppid, [pid], &[pid | &1])
                    else
                      _ -> acc
                    end

                  _ ->
                    acc
                end
              end)

            collect_descendants([root_pid], children_map, [])

          _ ->
            []
        end
    end
  end

  defp collect_descendants([], _children_map, acc), do: acc

  defp collect_descendants([pid | rest], children_map, acc) do
    kids = Map.get(children_map, pid, [])
    collect_descendants(kids ++ rest, children_map, kids ++ acc)
  end

  defp send_signal([], _sig), do: :ok

  defp send_signal(pids, sig) do
    case System.find_executable("kill") do
      nil ->
        :ok

      kill ->
        args = [sig | Enum.map(pids, &Integer.to_string/1)]
        _ = System.cmd(kill, args, stderr_to_stdout: true)
        :ok
    end
  end

  defp alive_pids([]), do: []

  defp alive_pids(pids) do
    case System.find_executable("kill") do
      nil ->
        []

      kill ->
        Enum.filter(pids, fn pid ->
          case System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
            {_, 0} -> true
            _ -> false
          end
        end)
    end
  end
end

defmodule Alchemsh.Services.Watcher do
  @moduledoc """
  GenServer polling a file glob and invoking a callback or shell command on changes.
  """

  use GenServer, restart: :temporary

  alias Alchemsh.Services

  @registry Alchemsh.Services.Registry

  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {@registry, {:watcher, key}}})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    glob = Keyword.fetch!(opts, :glob)
    cwd = Keyword.fetch!(opts, :cwd)
    interval_ms = Keyword.get(opts, :interval_ms, 500)
    full_glob = if Path.type(glob) == :absolute, do: glob, else: Path.join(cwd, glob)

    snapshot = take_snapshot(full_glob)
    timer = Process.send_after(self(), :poll, interval_ms)

    state = %{
      name: Keyword.fetch!(opts, :name),
      key: Keyword.fetch!(opts, :key),
      glob: glob,
      full_glob: full_glob,
      action: Keyword.fetch!(opts, :action),
      interval_ms: interval_ms,
      cwd: cwd,
      env: Keyword.fetch!(opts, :env),
      snapshot: snapshot,
      runs: 0,
      status: :watching,
      logs: :queue.new(),
      log_count: 0,
      max_logs: Keyword.get(opts, :max_logs, 500),
      timer: timer
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:logs, tail}, _from, state) do
    {:reply, Services.format_logs(state.logs, [], tail), state}
  end

  def handle_call(:info, _from, state) do
    info = %{
      name: state.name,
      glob: state.glob,
      runs: state.runs,
      status: state.status
    }

    {:reply, info, state}
  end

  @impl true
  def handle_info(:poll, state) do
    new_snapshot = take_snapshot(state.full_glob)
    changed = diff_snapshots(state.snapshot, new_snapshot)
    state = %{state | snapshot: new_snapshot}

    state =
      if changed != [] do
        run_action(state, changed)
      else
        state
      end

    timer = Process.send_after(self(), :poll, state.interval_ms)
    {:noreply, %{state | timer: timer}}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    Registry.unregister(@registry, {:watcher, state.key})
    :ok
  end

  defp take_snapshot(full_glob) do
    full_glob
    |> Path.wildcard()
    |> Enum.reduce(%{}, fn path, acc ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime, size: size}} ->
          Map.put(acc, path, {mtime, size})

        {:error, _} ->
          acc
      end
    end)
  end

  defp diff_snapshots(old, new) do
    keys = MapSet.union(MapSet.new(Map.keys(old)), MapSet.new(Map.keys(new)))

    keys
    |> Enum.filter(fn path -> Map.get(old, path) != Map.get(new, path) end)
    |> Enum.sort()
  end

  defp run_action(state, changed) do
    state = %{state | runs: state.runs + 1}

    case state.action do
      fun when is_function(fun, 1) ->
        invoke_callback(state, fn -> fun.(changed) end)

      fun when is_function(fun, 0) ->
        invoke_callback(state, fun)

      cmd when is_binary(cmd) ->
        run_shell_command(state, cmd)
    end
  end

  defp invoke_callback(state, fun) do
    try do
      fun.()
      state
    rescue
      e ->
        append_log(state, "watcher error: #{Exception.message(e)}")
    catch
      kind, reason ->
        append_log(state, "watcher #{kind}: #{inspect(reason)}")
    end
  end

  defp run_shell_command(state, cmd) do
    {out, _status} =
      System.cmd("/bin/sh", ["-c", cmd],
        cd: state.cwd,
        env: state.env,
        stderr_to_stdout: true
      )

    out
    |> split_lines()
    |> Enum.reduce(state, fn line, acc -> append_log(acc, line) end)
  end

  defp split_lines(""), do: []

  defp split_lines(text) do
    lines = String.split(text, "\n")
    if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
  end

  defp append_log(state, line) do
    {logs, log_count} = Services.push_log(state.logs, state.log_count, state.max_logs, line)
    %{state | logs: logs, log_count: log_count}
  end
end
