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
      expanded = if opts[:nested], do: expanded, else: expand_abbrev(expanded, ctx)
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
        if opts[:print] and not ctx.last_shown, do: print_value(value)
        consume(rest, %{ctx | last_shown: false}, nil, {:elixir, value}, opts)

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
      {:error, message, ctx} ->
        {message, ctx} = maybe_suggest_not_found(line, message, ctx)
        {:error, message, %{ctx | last_status: 1}}
    end
  end

  defp maybe_suggest_not_found(line, message, ctx) do
    trimmed = String.trim(line)

    case String.split(trimmed, ~r/\s+/, parts: 2, trim: true) do
      [cmd | _] ->
        if String.match?(cmd, ~r/^[a-zA-Z_][a-zA-Z0-9_.-]*$/) and
             not String.contains?(trimmed, ["(", "=", "|>", "."]) and
             not Keyword.has_key?(ctx.binding || [], String.to_atom(cmd)) do
          hint = Alchemsh.Suggest.format_hint(cmd, ctx)
          ctx = run_not_found_hooks(cmd, ctx)
          {message <> hint, ctx}
        else
          {message, ctx}
        end

      _ ->
        {message, ctx}
    end
  rescue
    _ -> {message, ctx}
  end

  defp run_not_found_hooks(cmd, ctx) do
    funs = Map.get(ctx.hooks || %{}, :not_found, [])

    Enum.reduce(funs, ctx, fn fun, acc ->
      try do
        case fun.(cmd, acc) do
          %Context{} = next -> next
          _ -> acc
        end
      rescue
        _ -> acc
      end
    end)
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

        cond do
          command != "" and not trailing_elixir_pipe_stage?(command, ctx) and
              Alchemsh.Classifier.classify(command, ctx) == :shell ->
            "Alchemsh.capture(" <> inspect(command) <> ") |> " <> right

          match = Regex.run(~r/^(\s*[a-z_][\w]*\s*=\s*)(?!=)(.+)$/s, left) ->
            [_, lhs, rhs] = match
            rhs_cmd = String.trim(rhs)

            if rhs_cmd != "" and not trailing_elixir_pipe_stage?(rhs_cmd, ctx) and
                 Alchemsh.Classifier.classify(rhs_cmd, ctx) == :shell do
              lhs <> "Alchemsh.capture(" <> inspect(rhs_cmd) <> ") |> " <> right
            else
              line
            end

          true ->
            line
        end

      _ ->
        line
    end
  end

  # Leave `ls | lines |> Enum.take(5)` and `yes y | stream |> Enum.take(3)`
  # intact so Parser splits on `|` and treats the RHS as an ElixirStage.
  defp trailing_elixir_pipe_stage?(left, _ctx) do
    case Alchemsh.Text.split_pipes(left) do
      {:ok, segs} when length(segs) > 1 ->
        last = segs |> List.last() |> String.trim()
        last in ["input", "lines", "stream"] or Alchemsh.Parser.elixir_stage?(last)

      _ ->
        false
    end
  end

  defp history(line, ctx, opts) do
    if Keyword.get(opts, :nested, false) do
      {:ok, line}
    else
      expand_history(line, ctx)
    end
  end

  defp expand_abbrev(line, %{abbrevs: abbrevs}) when map_size(abbrevs) == 0, do: line

  defp expand_abbrev(line, %{abbrevs: abbrevs}) do
    case Regex.run(~r/^(\s*)(\S+)(.*)$/s, line) do
      [_, lead, word, rest] ->
        case Map.fetch(abbrevs, word) do
          {:ok, expansion} -> lead <> expansion <> rest
          :error -> line
        end

      _ ->
        line
    end
  end

  defp expand_history(line, ctx) do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(trimmed, "^") ->
        expand_quick_sub(trimmed, ctx.history)

      match = Regex.run(~r/^\s*(!!|!-?\d+)(.*)$/s, line) ->
        [_, bang, rest] = match

        case lookup(bang, ctx.history) do
          nil -> {:error, "event not found: #{bang}"}
          hit -> expand_word_designators(hit <> rest, ctx.history)
        end

      true ->
        expand_word_designators(line, ctx.history)
    end
  end

  defp expand_quick_sub(line, history) do
    case String.split(line, "^") do
      ["", old, new | _] when old != "" ->
        case List.last(history) do
          nil ->
            {:error, "event not found: #{line}"}

          prev ->
            if String.contains?(prev, old) do
              {:ok, String.replace(prev, old, new, global: false)}
            else
              {:error, "substitution failed: #{old}"}
            end
        end

      _ ->
        {:ok, line}
    end
  end

  defp expand_word_designators(line, history) do
    if String.contains?(line, ["!$", "!*"]) do
      case List.last(history) do
        nil ->
          {:error, "event not found"}

        prev ->
          tokens = OptionParser.split(prev)
          last_arg = List.last(tokens) || ""
          all_args = tokens |> Enum.drop(1) |> Enum.join(" ")

          expanded =
            line
            |> replace_unquoted("!$", last_arg)
            |> replace_unquoted("!*", all_args)

          {:ok, expanded}
      end
    else
      {:ok, line}
    end
  end

  defp replace_unquoted(line, needle, replacement) do
    do_replace_unquoted(line, needle, replacement, :code, [])
  end

  defp do_replace_unquoted(<<>>, _needle, _rep, _mode, acc),
    do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_replace_unquoted(<<"'", rest::binary>>, needle, rep, :code, acc) do
    do_replace_unquoted(rest, needle, rep, :sq, ["'" | acc])
  end

  defp do_replace_unquoted(<<"'", rest::binary>>, needle, rep, :sq, acc) do
    do_replace_unquoted(rest, needle, rep, :code, ["'" | acc])
  end

  defp do_replace_unquoted(bin, needle, rep, :code, acc) do
    if String.starts_with?(bin, needle) do
      rest = binary_part(bin, byte_size(needle), byte_size(bin) - byte_size(needle))
      do_replace_unquoted(rest, needle, rep, :code, [rep | acc])
    else
      <<ch::utf8, rest::binary>> = bin
      do_replace_unquoted(rest, needle, rep, :code, [<<ch::utf8>> | acc])
    end
  end

  defp do_replace_unquoted(<<ch::utf8, rest::binary>>, needle, rep, mode, acc) do
    do_replace_unquoted(rest, needle, rep, mode, [<<ch::utf8>> | acc])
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

        meta_entry = %{
          "ts" => System.os_time(:second),
          "cwd" => ctx.cwd || "",
          "cmd" => line,
          "status" => ctx.last_status || 0,
          "ms" => ctx.last_duration_ms || 0
        }

        ctx = %{ctx | history: history, history_meta: trim_history(ctx.history_meta ++ [meta_entry])}
        if opts[:save_history], do: Alchemsh.History.append(ctx, line, meta_entry), else: ctx
    end
  end

  defp trim_history(history) do
    max = Alchemsh.History.max_entries()
    if length(history) > max, do: Enum.take(history, -max), else: history
  end
end
