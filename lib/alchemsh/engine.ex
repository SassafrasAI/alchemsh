defmodule Alchemsh.Engine do
  @moduledoc """
  Evaluate one shell line.

  A line is Elixir or a pipeline. `echo hi |> String.trim()` is rewritten so
  the shell command's stdout is what the Elixir pipe receives.
  """

  alias Alchemsh.Context

  def eval(line, ctx, opts \\ []) when is_binary(line) do
    opts =
      Keyword.merge([mode: :foreground, record: true, nested: false, save_history: false], opts)

    Alchemsh.commit(ctx)
    ctx = if opts[:nested], do: ctx, else: Context.sync_cwd(ctx)

    with {:ok, expanded} <- history(line, ctx, opts) do
      expanded = if opts[:nested], do: expanded, else: rewrite_pipe(expanded, ctx)

      case Alchemsh.Classifier.classify(expanded, ctx) do
        :empty ->
          {:empty, ctx}

        {:continue, kind} ->
          {:continue, kind, ctx}

        {:error, message} ->
          {:error, message, ctx}

        :elixir ->
          ctx = remember(ctx, expanded, opts)
          eval_elixir(expanded, ctx, opts)

        :shell ->
          ctx = remember(ctx, expanded, opts)
          eval_shell(expanded, ctx, opts)
      end
    else
      {:error, message} -> {:error, message, ctx}
    end
  end

  def run_source(source, ctx, opts \\ []) when is_binary(source) do
    opts = Keyword.merge([record: false], opts)
    consume(String.split(source, "\n"), ctx, nil, nil, opts)
  end

  defp consume([], ctx, nil, last, _opts), do: {:ok, last, ctx}
  defp consume([], ctx, _partial, _last, _opts), do: {:error, "incomplete expression", ctx}

  defp consume([line | rest], ctx, partial, last, opts) do
    chunk = if partial, do: partial <> "\n" <> line, else: line

    case eval(chunk, ctx, opts) do
      {:continue, _kind, ctx} ->
        consume(rest, ctx, chunk, last, opts)

      {:empty, ctx} ->
        next = if partial, do: chunk, else: nil
        consume(rest, ctx, next, last, opts)

      {:error, message, ctx} ->
        {:error, message, ctx}

      {:exit, code, ctx} ->
        {:exit, code, ctx}

      {:interrupted, ctx} ->
        {:error, "interrupted", ctx}

      {:elixir, value, ctx} ->
        if opts[:print], do: print_value(value)
        consume(rest, ctx, nil, {:elixir, value}, opts)

      {:shell, result, ctx} ->
        if opts[:print], do: print_shell(result)
        consume(rest, ctx, nil, {:shell, result}, opts)
    end
  end

  defp eval_elixir(line, ctx, opts) do
    result =
      if opts[:nested] do
        Alchemsh.Evaluator.eval(line, ctx, opts)
      else
        Alchemsh.Evaluator.eval_interruptible(line, ctx, opts)
      end

    case result do
      {:ok, value, ctx} -> {:elixir, value, ctx}
      {:interrupted, ctx} -> {:interrupted, ctx}
      {:error, message, ctx} -> {:error, message, %{ctx | last_status: 1}}
    end
  end

  defp eval_shell(line, ctx, opts) do
    case Alchemsh.Parser.parse(line) do
      {:ok, script} -> Alchemsh.Executor.run(script, ctx, opts)
      {:incomplete, _} -> {:continue, :shell, ctx}
      {:error, message} -> {:error, message, ctx}
    end
  end

  defp rewrite_pipe(line, ctx) do
    case Alchemsh.Text.split_elixir_pipe(line) do
      {left, right} ->
        command = String.trim(left)

        if command != "" and Alchemsh.Classifier.classify(command, ctx) == :shell do
          "Alchemsh.capture(" <> inspect(command) <> ") |> " <> right
        else
          line
        end

      _ ->
        line
    end
  end

  defp history(line, ctx, opts) do
    if Keyword.get(opts, :nested, false) do
      {:ok, line}
    else
      expand_history(line, ctx)
    end
  end

  defp expand_history(line, ctx) do
    case Regex.run(~r/^\s*(!!|!-?\d+)(.*)$/s, line) do
      nil ->
        {:ok, line}

      [_, bang, rest] ->
        case lookup(bang, ctx.history) do
          nil -> {:error, "event not found: #{bang}"}
          hit -> {:ok, hit <> rest}
        end
    end
  end

  defp lookup("!!", history), do: List.last(history)

  defp lookup("!" <> number, history) do
    case Integer.parse(number) do
      {n, ""} when n < 0 -> Enum.at(history, length(history) + n)
      {n, ""} when n > 0 -> Enum.at(history, n - 1)
      _ -> nil
    end
  end

  defp print_value(nil), do: :ok
  defp print_value(value), do: IO.puts(inspect(value))

  defp print_shell(%Alchemsh.Result{streamed: true, out: out})
       when is_binary(out) and out != "" do
    IO.write(out)
  end

  defp print_shell(%Alchemsh.Result{streamed: true}), do: :ok
  defp print_shell(%Alchemsh.Result{out: out}) when is_binary(out), do: IO.write(out)
  defp print_shell(_), do: :ok

  defp remember(ctx, line, opts) do
    line = String.trim(line)

    cond do
      not Keyword.get(opts, :record, true) ->
        ctx

      line == "" or List.last(ctx.history) == line ->
        ctx

      true ->
        history = trim_history(ctx.history ++ [line])
        ctx = %{ctx | history: history}
        if opts[:save_history], do: Alchemsh.History.append(ctx, line), else: ctx
    end
  end

  defp trim_history(history) do
    max = Alchemsh.History.max_entries()
    if length(history) > max, do: Enum.take(history, -max), else: history
  end
end
