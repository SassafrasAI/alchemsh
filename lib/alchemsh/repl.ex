defmodule Alchemsh.REPL do
  @moduledoc false

  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.History
  alias Alchemsh.Prompt
  alias Alchemsh.Reader
  alias Alchemsh.Result

  def start(ctx \\ nil, opts \\ []) do
    Process.flag(:trap_exit, true)
    ctx = ctx || Context.new()
    ctx = History.load(ctx)
    ctx = if Keyword.get(opts, :rc, true), do: load_rc(ctx), else: ctx
    loop(ctx, nil, opts)
  end

  defp loop(ctx, pending, opts) do
    ctx = Alchemsh.Proc.reap(ctx)
    prompt = if pending, do: "... ", else: Prompt.mark()
    if pending == nil, do: IO.puts(Prompt.info(ctx))

    case Reader.read(prompt, ctx) do
      {:eof, ctx} ->
        System.halt(ctx.last_status || 0)

      {:interrupt, ctx} ->
        loop(%{ctx | last_status: 130}, nil, opts)

      {:line, line, ctx} ->
        text = if pending, do: pending <> "\n" <> line, else: line
        step(text, ctx, opts, pending)
    end
  end

  defp step(text, ctx, opts, pending) do
    ctx = Alchemsh.commit(ctx)

    case Engine.eval(text, ctx, save_history: pending == nil) do
      {:continue, _kind, ctx} ->
        loop(ctx, text, opts)

      {:empty, ctx} ->
        loop(ctx, pending, opts)

      {:error, message, ctx} ->
        IO.puts(:stderr, "alchemsh: #{message}")
        loop(%{ctx | last_status: 1}, nil, opts)

      {:exit, code, _ctx} ->
        System.halt(code)

      {:interrupted, ctx} ->
        IO.puts(:stderr, "^C")
        loop(%{ctx | last_status: 130}, nil, opts)

      {:elixir, value, ctx} ->
        show_elixir(value)
        loop(ctx, nil, opts)

      {:shell, result, ctx} ->
        show_shell(result)
        loop(ctx, nil, opts)
    end
  end

  def load_rc(ctx) do
    path = Path.join(Alchemsh.Which.home(ctx), ".alchemsh.exs")

    if File.regular?(path) do
      case File.read(path) do
        {:ok, source} ->
          case Alchemsh.Evaluator.eval(source, ctx) do
            {:ok, _value, ctx} ->
              ctx

            {:error, message, ctx} ->
              IO.puts(:stderr, "alchemsh: #{path}: #{message}")
              ctx
          end

        {:error, reason} ->
          IO.puts(:stderr, "alchemsh: #{path}: #{:file.format_error(reason)}")
          ctx
      end
    else
      ctx
    end
  end

  defp show_elixir(nil), do: :ok

  defp show_elixir(value) do
    text = inspect(value, pretty: true, limit: 50, printable_limit: 80)

    if Alchemsh.Proc.stdout_tty?() do
      IO.puts(IO.ANSI.faint() <> "=> " <> text <> IO.ANSI.reset())
    else
      IO.puts("=> " <> text)
    end
  end

  defp show_shell(%Result{out: out}) when is_binary(out) and out != "", do: IO.write(out)
  defp show_shell(_result), do: :ok
end
