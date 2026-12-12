defmodule Alchemsh.Expand do
  @moduledoc """
  Expand shell words: variables, command substitution, Elixir splices, and globs.

  Single-quoted text is already a literal part. Double quotes expand but do
  not split or glob. An unquoted `$(cmd)` splits on whitespace. `${VAR}` and
  `$VAR` that are missing become empty. `@{expr}` splats a list into fields.
  """

  alias Alchemsh.Parser.Word

  def expand_words(words, ctx) when is_list(words) do
    Enum.reduce_while(words, {:ok, [], ctx}, fn word, {:ok, acc, ctx} ->
      case expand_word(word, ctx) do
        {:ok, fields, ctx} -> {:cont, {:ok, acc ++ fields, ctx}}
        {:error, _, _} = err -> {:halt, err}
      end
    end)
  end

  def expand_word(%Word{parts: parts}, ctx) do
    case consume(apply_tilde(parts, ctx), ctx, [], empty_open()) do
      {:ok, done, open, ctx} -> {:ok, finalize(done, open, ctx), ctx}
      {:error, msg, ctx} -> {:error, msg, ctx}
    end
  end

  def expand_word(text, ctx) when is_binary(text) do
    expand_word(%Word{parts: [{:raw, text}]}, ctx)
  end

  defp apply_tilde([{:raw, "~"} | rest], ctx) do
    [{:lit, Alchemsh.Which.home(ctx)} | rest]
  end

  defp apply_tilde([{:raw, "~/" <> rest} | tail], ctx) do
    [{:lit, Alchemsh.Which.home(ctx)}, {:raw, "/" <> rest} | tail]
  end

  defp apply_tilde(parts, _ctx), do: parts

  defp empty_open, do: {[], false, false}

  defp consume([], ctx, done, open), do: {:ok, done, open, ctx}

  defp consume([{:lit, text} | rest], ctx, done, {io, glob, quoted}) do
    consume(rest, ctx, done, {[text | io], glob, quoted})
  end

  defp consume([{:dquote, text} | rest], ctx, done, {io, glob, _quoted}) do
    case expand_quoted(text, ctx) do
      {:ok, bin, ctx} -> consume(rest, ctx, done, {[bin | io], glob, true})
      {:error, _, _} = err -> err
    end
  end

  defp consume([{:raw, text} | rest], ctx, done, open) do
    case expand_raw(text, ctx) do
      {:ok, chunks, ctx} ->
        {done, open} = splice(done, open, chunks)
        consume(rest, ctx, done, open)

      {:error, _, _} = err ->
        err
    end
  end

  defp splice(done, open, []), do: {done, open}

  defp splice(done, {io, glob, quoted}, [{text, chunk_glob} | rest]) do
    open = {[text | io], glob or chunk_glob, quoted}

    case rest do
      [] ->
        {done, open}

      _ ->
        done = [seal(open) | done]
        {middle, [last]} = Enum.split(rest, -1)
        done = Enum.reduce(middle, done, &[seal_chunk(&1) | &2])
        {last_text, last_glob} = last
        {done, {[last_text], last_glob, false}}
    end
  end

  defp seal({io, glob, quoted}), do: {IO.iodata_to_binary(Enum.reverse(io)), glob, quoted}
  defp seal_chunk({text, glob}), do: {text, glob, false}

  defp finalize(done, open, ctx) do
    [seal(open) | done]
    |> Enum.reverse()
    |> Enum.flat_map(fn {text, glob, quoted} ->
      fields = if glob, do: wildcard(text, ctx), else: [text]
      Enum.filter(fields, fn field -> field != "" or quoted end)
    end)
  end

  defp wildcard(pattern, ctx) do
    absolute? = Path.type(pattern) == :absolute
    full = if absolute?, do: pattern, else: Path.join(ctx.cwd, pattern)

    case Path.wildcard(full) do
      [] ->
        [pattern]

      matches ->
        matches
        |> Enum.map(fn path ->
          if absolute?, do: path, else: relative_to(path, ctx.cwd)
        end)
        |> Enum.sort()
    end
  end

  defp relative_to(path, cwd) do
    prefix = String.trim_trailing(cwd, "/") <> "/"

    if String.starts_with?(path, prefix) do
      String.trim_leading(path, prefix)
    else
      path
    end
  end

  defp expand_quoted(text, ctx) do
    case tokenize(text) do
      {:ok, tokens} ->
        case reduce_quoted(tokens, ctx, []) do
          {:ok, bin, ctx} -> {:ok, IO.iodata_to_binary(Enum.reverse(bin)), ctx}
          other -> other
        end

      {:error, msg} ->
        {:error, msg, ctx}
    end
  end

  defp reduce_quoted([], ctx, acc), do: {:ok, acc, ctx}

  defp reduce_quoted([token | rest], ctx, acc) do
    case quoted_piece(token, ctx) do
      {:ok, text, ctx} -> reduce_quoted(rest, ctx, [text | acc])
      {:error, _, _} = err -> err
    end
  end

  defp quoted_piece({:text, text}, ctx), do: {:ok, text, ctx}
  defp quoted_piece(:status, ctx), do: {:ok, Integer.to_string(ctx.last_status), ctx}

  defp quoted_piece({:param, name}, ctx) do
    {:ok, param_string(ctx, name), ctx}
  end

  defp quoted_piece({:capture, cmd}, ctx) do
    case capture(cmd, ctx) do
      {:ok, text, ctx} -> {:ok, text, ctx}
      other -> other
    end
  end

  defp quoted_piece({:hash, expr}, ctx) do
    case hash_string(expr, ctx) do
      {:ok, text, ctx} -> {:ok, text, ctx}
      other -> other
    end
  end

  defp quoted_piece({:splat, expr}, ctx) do
    case splat_values(expr, ctx) do
      {:ok, values, ctx} -> {:ok, Enum.join(values, " "), ctx}
      other -> other
    end
  end

  defp expand_raw(text, ctx) do
    case tokenize(text) do
      {:ok, tokens} -> reduce_raw(tokens, ctx, [], [], false)
      {:error, msg} -> {:error, msg, ctx}
    end
  end

  defp reduce_raw([], ctx, done, io, glob) do
    {:ok, Enum.reverse([{IO.iodata_to_binary(Enum.reverse(io)), glob} | done]), ctx}
  end

  defp reduce_raw([{:capture, cmd} | rest], ctx, done, io, glob) do
    case capture(cmd, ctx) do
      {:ok, text, ctx} ->
        parts = String.split(text, ~r/\s+/, trim: true)
        {done, io, glob} = split_into(done, io, glob, parts)
        reduce_raw(rest, ctx, done, io, glob)

      {:error, _, _} = err ->
        err
    end
  end

  defp reduce_raw([{:splat, expr} | rest], ctx, done, io, glob) do
    case splat_values(expr, ctx) do
      {:ok, values, ctx} ->
        {done, io, glob} = split_into(done, io, glob, values)
        reduce_raw(rest, ctx, done, io, glob)

      {:error, _, _} = err ->
        err
    end
  end

  defp reduce_raw([token | rest], ctx, done, io, glob) do
    case quoted_piece(token, ctx) do
      {:ok, text, ctx} ->
        reduce_raw(rest, ctx, done, [text | io], glob or glob?(text))

      {:error, _, _} = err ->
        err
    end
  end

  defp split_into(done, io, glob, []) do
    {done, io, glob}
  end

  defp split_into(done, io, glob, [first | rest]) do
    io = [first | io]
    glob = glob or glob?(first)

    case rest do
      [] ->
        {done, io, glob}

      _ ->
        done = [{IO.iodata_to_binary(Enum.reverse(io)), glob} | done]
        {middle, [last]} = Enum.split(rest, -1)

        done =
          Enum.reduce(middle, done, fn chunk, acc ->
            [{chunk, glob?(chunk)} | acc]
          end)

        {done, [last], glob?(last)}
    end
  end

  defp param_string(ctx, name) do
    case Alchemsh.Context.get_env(ctx, name) do
      nil -> ""
      value -> Alchemsh.Context.export_string(name, value)
    end
  end

  defp capture(cmd, ctx) do
    case Alchemsh.Engine.eval(cmd, ctx, mode: :capture, record: false, nested: true) do
      {:shell, %Alchemsh.Result{status: status, out: out}, ctx} ->
        ctx = %{ctx | last_status: status}

        if status == 0 do
          {:ok, strip_newlines(out || ""), ctx}
        else
          {:error, "command exited #{status}: #{String.trim(cmd)}", ctx}
        end

      {:elixir, value, ctx} ->
        {:ok, stringify(value), ctx}

      {:error, msg, ctx} ->
        {:error, msg, ctx}

      {:empty, ctx} ->
        {:ok, "", ctx}

      other ->
        {:error, "bad command substitution: #{inspect(elem(other, 0))}", ctx}
    end
  end

  defp hash_string(expr, ctx) do
    case eval_splice(expr, ctx) do
      {:ok, value, ctx} when is_list(value) ->
        {:error, "cannot expand a list in \#{}; use @{...} to splat", ctx}

      {:ok, value, ctx} when is_binary(value) ->
        {:ok, value, ctx}

      {:ok, value, ctx} ->
        try do
          {:ok, to_string(value), ctx}
        rescue
          _ -> {:error, "cannot expand #{inspect(value)}", ctx}
        end

      other ->
        other
    end
  end

  defp splat_values(expr, ctx) do
    case eval_splice(expr, ctx) do
      {:ok, value, ctx} when is_list(value) ->
        {:ok, Enum.map(value, &to_string/1), ctx}

      {:ok, value, ctx} when is_binary(value) ->
        {:ok, [value], ctx}

      {:ok, %Alchemsh.Result{out: out}, ctx} ->
        {:ok, String.split(out || "", ~r/\s+/, trim: true), ctx}

      {:ok, value, ctx} ->
        {:ok, [to_string(value)], ctx}

      other ->
        other
    end
  end

  defp eval_splice(expr, ctx) do
    Alchemsh.Evaluator.eval(expr, ctx, nested: true, imports: false)
  end

  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: to_string(value)

  defp strip_newlines(text) do
    String.replace(text, ~r/\n+\z/, "")
  end

  defp glob?(text) when is_binary(text), do: String.contains?(text, ["*", "?", "["])
  defp glob?(_), do: false

  defp tokenize(bin), do: scan(bin, [])

  defp scan(<<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp scan(<<"\\">>, _acc), do: {:error, "trailing backslash"}

  defp scan(<<"\\", ch::utf8, rest::binary>>, acc) do
    scan(rest, [{:text, <<ch::utf8>>} | acc])
  end

  defp scan(<<"$?", rest::binary>>, acc), do: scan(rest, [:status | acc])

  defp scan(<<"$(", rest::binary>>, acc) do
    case take_group(rest, ?(, ?)) do
      {:ok, body, rest} -> scan(rest, [{:capture, body} | acc])
      {:error, msg} -> {:error, msg}
    end
  end

  defp scan(<<"${", rest::binary>>, acc) do
    {name, rest} = take_ident(rest)

    cond do
      name == "" -> {:error, "bad ${\} expansion"}
      String.starts_with?(rest, "}") -> scan(binary_drop(rest, 1), [{:param, name} | acc])
      true -> {:error, "unclosed ${\}"}
    end
  end

  defp scan(<<"$", rest::binary>>, acc) do
    case take_ident(rest) do
      {"", rest} -> scan(rest, [{:text, "$"} | acc])
      {name, rest} -> scan(rest, [{:param, name} | acc])
    end
  end

  defp scan(<<"\#{", rest::binary>>, acc) do
    case take_group(rest, ?{, ?}) do
      {:ok, body, rest} -> scan(rest, [{:hash, body} | acc])
      {:error, msg} -> {:error, msg}
    end
  end

  defp scan(<<"@{", rest::binary>>, acc) do
    case take_group(rest, ?{, ?}) do
      {:ok, body, rest} -> scan(rest, [{:splat, body} | acc])
      {:error, msg} -> {:error, msg}
    end
  end

  defp scan(bin, acc) do
    {text, rest} = take_plain(bin, [])
    scan(rest, [{:text, text} | acc])
  end

  defp take_plain(bin, acc) do
    cond do
      bin == "" ->
        {IO.iodata_to_binary(Enum.reverse(acc)), ""}

      String.starts_with?(bin, ["\\", "$?", "$(", "${", "$", "\#{", "@{"]) ->
        {IO.iodata_to_binary(Enum.reverse(acc)), bin}

      true ->
        <<ch::utf8, rest::binary>> = bin
        take_plain(rest, [<<ch::utf8>> | acc])
    end
  end

  defp take_ident(bin), do: take_ident(bin, [])

  defp take_ident(<<ch, rest::binary>>, acc)
       when ch in ?A..?Z or ch in ?a..?z or ch in ?0..?9 or ch == ?_ do
    take_ident(rest, [ch | acc])
  end

  defp take_ident(rest, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp take_group(input, open, close) do
    case take_group(input, open, close, 1, :code, false, []) do
      {:ok, body, rest} -> {:ok, body, rest}
      :eof -> {:error, "unclosed substitution"}
    end
  end

  defp take_group(<<>>, _open, _close, _depth, _mode, _esc, _acc), do: :eof

  defp take_group(<<ch::utf8, rest::binary>>, open, close, depth, mode, true, acc) do
    take_group(rest, open, close, depth, mode, false, [<<ch::utf8>> | acc])
  end

  defp take_group(<<"\\", rest::binary>>, open, close, depth, mode, false, acc)
       when mode != ?' do
    take_group(rest, open, close, depth, mode, true, ["\\" | acc])
  end

  defp take_group(<<ch, rest::binary>>, open, close, depth, :code, false, acc) when ch == close do
    if depth == 1 do
      {:ok, IO.iodata_to_binary(Enum.reverse(acc)), rest}
    else
      take_group(rest, open, close, depth - 1, :code, false, [<<ch>> | acc])
    end
  end

  defp take_group(<<ch, rest::binary>>, open, close, depth, :code, false, acc) when ch == open do
    take_group(rest, open, close, depth + 1, :code, false, [<<ch>> | acc])
  end

  defp take_group(<<ch, rest::binary>>, open, close, depth, :code, false, acc)
       when ch in [?', ?"] do
    take_group(rest, open, close, depth, ch, false, [<<ch>> | acc])
  end

  defp take_group(<<ch, rest::binary>>, open, close, depth, mode, false, acc)
       when mode in [?', ?"] and ch == mode do
    take_group(rest, open, close, depth, :code, false, [<<ch>> | acc])
  end

  defp take_group(<<ch::utf8, rest::binary>>, open, close, depth, mode, false, acc) do
    take_group(rest, open, close, depth, mode, false, [<<ch::utf8>> | acc])
  end

  defp binary_drop(bin, n), do: binary_part(bin, n, byte_size(bin) - n)
end
