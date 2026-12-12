defmodule Alchemsh.Stream do
  @moduledoc """
  Lazy line-oriented subprocess streams backed by an isolated Erlang port owner.

  Running the port in a dedicated pull-driven owner process keeps the caller's
  mailbox clean even for high-throughput or infinite producers like `yes`.
  When downstream consumers halt early (e.g. `yes y | stream |> Enum.take(3)`),
  killing the owner closes the port and frees its mailbox in O(1) time.
  """

  alias Alchemsh.Context

  def lines(executable, argv, ctx, extra_env \\ [])
      when is_binary(executable) and is_list(argv) do
    Stream.resource(
      fn -> start_owner(executable, argv, ctx, extra_env) end,
      &pull_line/1,
      &stop_owner/1
    )
  end

  defp start_owner(executable, argv, ctx, extra_env) do
    env =
      ctx
      |> merged_env(extra_env)
      |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    cd = String.to_charlist(ctx.cwd || File.cwd!())
    args = tl(argv)

    {pid, mon} =
      spawn_monitor(fn ->
        port =
          Port.open({:spawn_executable, executable}, [
            :binary,
            :exit_status,
            :use_stdio,
            {:line, 65_536},
            {:args, args},
            {:cd, cd},
            {:env, env}
          ])

        owner_loop(port, [], false)
      end)

    {pid, mon, false}
  end

  defp owner_loop(port, acc, done) do
    receive do
      {:next, ref, caller} ->
        if done do
          send(caller, {ref, :eof})
        else
          case read_one_line(port, acc) do
            {:line, line, next_acc, next_done} ->
              send(caller, {ref, {:line, line}})
              owner_loop(port, next_acc, next_done)

            :eof ->
              send(caller, {ref, :eof})
          end
        end
    end
  end

  defp read_one_line(port, acc) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        line = IO.iodata_to_binary(Enum.reverse([chunk | acc]))
        {:line, line, [], false}

      {^port, {:data, {:noeol, chunk}}} ->
        read_one_line(port, [chunk | acc])

      {^port, {:exit_status, _status}} ->
        case acc do
          [] -> :eof
          _ -> {:line, IO.iodata_to_binary(Enum.reverse(acc)), [], true}
        end
    end
  end

  defp pull_line({_pid, _mon, true} = state), do: {:halt, state}

  defp pull_line({pid, mon, false}) do
    ref = make_ref()
    send(pid, {:next, ref, self()})

    receive do
      {^ref, {:line, line}} ->
        {[line], {pid, mon, false}}

      {^ref, :eof} ->
        {:halt, {pid, mon, true}}

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        {:halt, {pid, mon, true}}
    end
  end

  defp stop_owner({pid, mon, _done}) do
    Process.demonitor(mon, [:flush])
    Process.exit(pid, :kill)
    :ok
  end

  defp merged_env(ctx, []), do: Context.export_env(ctx)

  defp merged_env(ctx, extra_env) do
    base = Context.export_env(ctx) |> Map.new()

    extra_env
    |> Enum.reduce(base, fn {k, v}, acc -> Map.put(acc, k, v) end)
    |> Map.to_list()
  end
end
