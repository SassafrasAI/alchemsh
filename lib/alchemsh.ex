defmodule Alchemsh do
  @moduledoc """
  An Elixir shell that also runs Unix programs.

  `Alchemsh.CLI` starts the interactive shell. Inside Elixir code, call
  `capture/1`, `exec/1`, and `run/1`, or use the `~o`, `~x`, and `~p` sigils.
  """

  alias Alchemsh.Context
  alias Alchemsh.Result

  @ctx_key :alchemsh_ctx

  def current do
    Process.get(@ctx_key) || Context.new()
  end

  def commit(%Context{} = ctx) do
    Process.put(@ctx_key, ctx)
    ctx
  end

  @doc """
  Run `command` and return its stdout with trailing newlines removed.

  A non-zero status raises `Alchemsh.Error` when `raise_on_error` is set,
  which is the default.
  """
  def capture(command) when is_binary(command) do
    case Alchemsh.Engine.eval(command, current(), mode: :capture, record: false, nested: true) do
      {:shell, %Result{status: status, out: out}, ctx} ->
        ctx = %{ctx | last_status: status}
        commit(ctx)
        Process.put(:alchemsh_status_touched, true)
        text = strip(out || "")

        if status != 0 and Map.get(ctx.config, :raise_on_error, true) do
          raise Alchemsh.Error, message: "command exited #{status}: #{command}", status: status
        else
          text
        end

      {:elixir, value, ctx} ->
        commit(ctx)
        Process.put(:alchemsh_status_touched, true)
        to_string(value)

      {:error, message, ctx} ->
        commit(%{ctx | last_status: 1})
        Process.put(:alchemsh_status_touched, true)
        raise Alchemsh.Error, message: message, status: 1

      {:empty, ctx} ->
        commit(ctx)
        ""
    end
  end

  @doc """
  Run `command` in the foreground and return `nil`.
  """
  def exec(command) when is_binary(command) do
    result = run(command)
    if is_binary(result.out) and result.out != "", do: IO.write(result.out)
    nil
  end

  @doc """
  Run `command` and return an `Alchemsh.Result`.
  """
  def run(command) when is_binary(command) do
    case Alchemsh.Engine.eval(command, current(), mode: :foreground, record: false, nested: true) do
      {:shell, result, ctx} ->
        commit(ctx)
        result

      {:elixir, value, ctx} ->
        commit(ctx)
        %Result{status: ctx.last_status, out: inspect(value)}

      {:error, message, ctx} ->
        commit(%{ctx | last_status: 1})
        %Result{status: 1, out: message}

      {:empty, ctx} ->
        commit(ctx)
        %Result{}

      {:exit, code, ctx} ->
        commit(%{ctx | last_status: code})
        %Result{status: code}

      {:continue, _kind, ctx} ->
        commit(ctx)
        %Result{status: 1, out: "incomplete command"}
    end
  end

  def get_env(name) when is_binary(name) do
    Context.get_env(current(), name)
  end

  def put_env(name, value) when is_binary(name) do
    commit(Context.put_env(current(), name, value))
    Process.put(:alchemsh_status_touched, true)
    value
  end

  def alias(name, command) when is_binary(name) and is_binary(command) do
    put_alias(name, {:cmd, command})
  end

  def alias(name, fun) when is_binary(name) and is_function(fun, 1) do
    put_alias(name, {:fun, fun})
  end

  def unalias(name) when is_binary(name) do
    ctx = current()
    commit(%{ctx | aliases: Map.delete(ctx.aliases, name)})
    :ok
  end

  def cd(path) when is_binary(path) do
    case Alchemsh.Builtins.dispatch("cd", [path], current(), []) do
      {:ok, _result, ctx} ->
        commit(ctx)
        ctx.cwd

      {:error, message, ctx} ->
        commit(ctx)
        raise Alchemsh.Error, message: message
    end
  end

  defp put_alias(name, value) do
    ctx = current()
    commit(%{ctx | aliases: Map.put(ctx.aliases, name, value)})
    value
  end

  defp strip(text), do: String.replace(text, ~r/\n+\z/, "")
end
