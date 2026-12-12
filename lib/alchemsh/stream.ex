defmodule Alchemsh.Stream do
  @moduledoc """
  Lazy line-oriented subprocess streams backed by Erlang ports.

  When downstream consumers halt early (e.g. `yes | stream |> Enum.take(5)`),
  the port is closed immediately so the OS terminates the producer via SIGPIPE.
  """

  alias Alchemsh.Context

  def lines(executable, argv, ctx, extra_env \\ [])
      when is_binary(executable) and is_list(argv) do
    Stream.resource(
      fn -> start_port(executable, argv, ctx, extra_env) end,
      &next_line/1,
      &close_port/1
    )
  end

  defp start_port(executable, argv, ctx, extra_env) do
    env =
      ctx
      |> merged_env(extra_env)
      |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, 65_536},
        {:args, tl(argv)},
        {:cd, String.to_charlist(ctx.cwd || File.cwd!())},
        {:env, env}
      ])

    {port, [], false}
  end

  defp next_line({_port, _acc, true} = state), do: {:halt, state}

  defp next_line({port, acc, false}) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        line = IO.iodata_to_binary(Enum.reverse([chunk | acc]))
        {[line], {port, [], false}}

      {^port, {:data, {:noeol, chunk}}} ->
        next_line({port, [chunk | acc], false})

      {^port, {:exit_status, _status}} ->
        case acc do
          [] -> {:halt, {port, [], true}}
          _ -> {[IO.iodata_to_binary(Enum.reverse(acc))], {port, [], true}}
        end
    end
  end

  defp close_port({port, _acc, done}) do
    if not done and Port.info(port) != nil do
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end

    drain(port)
    :ok
  end

  defp drain(port) do
    receive do
      {^port, _} -> drain(port)
    after
      0 -> :ok
    end
  end

  defp merged_env(ctx, []), do: Context.export_env(ctx)

  defp merged_env(ctx, extra_env) do
    base = Context.export_env(ctx) |> Map.new()

    extra_env
    |> Enum.reduce(base, fn {k, v}, acc -> Map.put(acc, k, v) end)
    |> Map.to_list()
  end
end
