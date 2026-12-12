defmodule Alchemsh.Parser do
  @moduledoc """
  Parse a shell line into pipelines.

  Quoting follows the shell: single quotes are literal, double quotes expand,
  and a backslash escapes the next character. `&&`, `||`, `;`, `|`, redirects,
  and a trailing `&` are recognized only outside quotes and substitutions.
  """

  defmodule Word do
    @moduledoc false
    defstruct parts: []
  end

  defmodule Command do
    @moduledoc false
    defstruct words: [], redirects: [], assigns: []
  end

  defmodule ElixirStage do
    @moduledoc false
    defstruct source: "", redirects: []
  end

  defmodule Pipeline do
    @moduledoc false
    defstruct stages: []
  end

  defmodule Script do
    @moduledoc false
    defstruct seqs: [], background: false
  end

  @type word :: %Word{parts: [part]}
  @type part :: {:lit, binary} | {:raw, binary} | {:dquote, binary}
  @type redirect :: {atom, word | nil}

  @doc """
  Parse `line` as a shell script.

  Returns `{:ok, script}`, `{:incomplete, reason}`, or `{:error, message}`.
  Elixir pipeline stages are returned as raw source; the engine decides later
  whether a stage is Elixir or a process.
  """
  def parse(line) when is_binary(line) do
    case Alchemsh.Text.parse_heredoc(line) do
      {:incomplete, :heredoc} ->
        {:incomplete, :heredoc}

      {:ok, header, body, quoted} ->
        case parse_body(header) do
          {:ok, %Script{seqs: [{op, %Pipeline{stages: [%Command{} = cmd | rest_stages]}} | rest_seqs]} = script} ->
            redir = {:heredoc, {body, quoted}}
            cmd = %{cmd | redirects: cmd.redirects ++ [redir]}
            {:ok, %{script | seqs: [{op, %Pipeline{stages: [cmd | rest_stages]}} | rest_seqs]}}

          other ->
            other
        end

      :none ->
        parse_body(line)
    end
  end

  defp parse_body(line) do
    with {:ok, {body, background}} <- Alchemsh.Text.strip_background(line),
         {:ok, seqs} <- Alchemsh.Text.split_and_or(body),
         {:ok, parsed} <- parse_seqs(seqs) do
      {:ok, %Script{seqs: parsed, background: background}}
    else
      {:incomplete, reason} -> {:incomplete, reason}
      {:error, _} = err -> err
    end
  end

  defp parse_seqs(seqs) do
    Enum.reduce_while(seqs, {:ok, []}, fn {op, segment}, {:ok, acc} ->
      case parse_pipeline(segment) do
        {:ok, pipeline} -> {:cont, {:ok, [{op, pipeline} | acc]}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end
  end

  defp parse_pipeline(segment) do
    with {:ok, stages} <- Alchemsh.Text.split_pipes(segment) do
      stages
      |> Enum.reduce_while({:ok, []}, fn stage, {:ok, acc} ->
        case parse_stage(stage) do
          {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
          other -> {:halt, other}
        end
      end)
      |> case do
        {:ok, []} -> {:error, "empty command"}
        {:ok, acc} -> {:ok, %Pipeline{stages: Enum.reverse(acc)}}
        other -> other
      end
    end
  end

  @doc """
  Parse one pipeline stage into a command or an Elixir stage.
  """
  def parse_stage(segment) do
    segment = String.trim(segment)

    cond do
      segment == "" ->
        {:error, "empty pipeline stage"}

      elixir_stage?(segment) ->
        {:ok, %ElixirStage{source: segment}}

      true ->
        parse_command(segment)
    end
  end

  @doc """
  A stage is Elixir when it is a capture, a remote call, or a `|>` pipeline,
  rather than a program name.
  """
  def elixir_stage?(segment) do
    s = String.trim(segment)

    cond do
      s == "" -> false
      s in ["input", "lines", "stream"] -> true
      String.starts_with?(s, "&") -> true
      String.starts_with?(s, "fn ") or String.starts_with?(s, "fn(") -> true
      String.contains?(Alchemsh.Text.strip_quoted(s), "|>") -> true
      String.match?(s, ~r/^[A-Z][\w]*(\.[A-Z\w]+)*\./) -> true
      String.match?(s, ~r/^[a-z_][\w]*\s*\(/) -> true
      true -> false
    end
  end

  @doc """
  Tokenize a command segment into words, assignments, and redirects.
  """
  def parse_command(segment) do
    case lex(segment) do
      {:incomplete, _} = err ->
        err

      {:error, _} = err ->
        err

      {:ok, tokens} ->
        build_command(tokens)
    end
  end

  defp build_command(tokens) do
    {assigns, words, redirs, rest} = gather(tokens, [], [], [])

    cond do
      rest == [:missing_target] ->
        {:error, "missing redirect target"}

      rest != [] ->
        {:error, "unexpected token in command"}

      words == [] and assigns == [] ->
        {:error, "empty command"}

      true ->
        {:ok,
         %Command{
           words: Enum.reverse(words),
           assigns: Enum.reverse(assigns),
           redirects: Enum.reverse(redirs)
         }}
    end
  end

  defp gather([], assigns, words, redirs), do: {assigns, words, redirs, []}

  defp gather([{:redir, kind} | rest], assigns, words, redirs) do
    needs_target = kind not in [:err_to_out, :out_to_err]

    case rest do
      [{:word, word} | tail] when needs_target ->
        gather(tail, assigns, words, [{kind, word} | redirs])

      _ when needs_target ->
        {assigns, words, redirs, [:missing_target]}

      _ ->
        gather(rest, assigns, words, [{kind, nil} | redirs])
    end
  end

  defp gather([{:word, word} | rest], assigns, words, redirs) do
    if words == [] and assignment_word?(word) do
      gather(rest, [split_assign(word) | assigns], words, redirs)
    else
      gather(rest, assigns, [word | words], redirs)
    end
  end

  defp assignment_word?(%Word{parts: [{:raw, text} | _]}) do
    String.match?(text, ~r/^[A-Za-z_][A-Za-z0-9_]*=/s)
  end

  defp assignment_word?(_), do: false

  defp split_assign(%Word{parts: [{:raw, text} | rest]}) do
    [name, value] = String.split(text, "=", parts: 2)

    value_parts =
      case {value, rest} do
        {"", [_ | _]} -> rest
        _ -> [{:raw, value} | rest]
      end

    {name, %Word{parts: value_parts}}
  end

  defp lex(input), do: lex(input, 0, byte_size(input), [])

  defp lex(_input, i, size, acc) when i >= size, do: {:ok, Enum.reverse(acc)}

  defp lex(input, i, size, acc) do
    rest = binary_part(input, i, size - i)

    cond do
      String.starts_with?(rest, " ") or String.starts_with?(rest, "\t") or
          String.starts_with?(rest, "\n") ->
        lex(input, i + 1, size, acc)

      match?({:ok, _, _}, op_at(rest)) ->
        {:ok, op, len} = op_at(rest)
        lex(input, i + len, size, [op | acc])

      String.starts_with?(rest, "&") ->
        {:error, "unexpected &"}

      String.starts_with?(rest, "|") ->
        {:error, "unexpected |"}

      String.starts_with?(rest, "#") and not String.starts_with?(rest, "\#{") ->
        {:ok, Enum.reverse(acc)}

      true ->
        case read_word(input, i, size, []) do
          {:incomplete, _} = err ->
            err

          {:error, _} = err ->
            err

          {:ok, word, next} ->
            lex(input, next, size, [{:word, %Word{parts: Enum.reverse(word)}} | acc])
        end
    end
  end

  defp op_at(rest) do
    cond do
      String.starts_with?(rest, "<<<") -> {:ok, {:redir, :herestring}, 3}
      String.starts_with?(rest, "&>>") -> {:ok, {:redir, :all_append}, 3}
      String.starts_with?(rest, "2>>") -> {:ok, {:redir, :err_append}, 3}
      String.starts_with?(rest, "2>&1") -> {:ok, {:redir, :err_to_out}, 4}
      String.starts_with?(rest, "1>&2") -> {:ok, {:redir, :out_to_err}, 4}
      String.starts_with?(rest, ">&2") -> {:ok, {:redir, :out_to_err}, 3}
      String.starts_with?(rest, ">>") -> {:ok, {:redir, :append}, 2}
      String.starts_with?(rest, "2>") -> {:ok, {:redir, :err}, 2}
      String.starts_with?(rest, "&>") -> {:ok, {:redir, :all}, 2}
      String.starts_with?(rest, ">") -> {:ok, {:redir, :out}, 1}
      String.starts_with?(rest, "<(") -> :no
      String.starts_with?(rest, "<") -> {:ok, {:redir, :in}, 1}
      true -> :no
    end
  end

  defp read_word(_input, i, size, acc) when i >= size do
    if acc == [], do: {:ok, [{:raw, ""}], i}, else: {:ok, acc, i}
  end

  defp read_word(input, i, size, acc) do
    rest = binary_part(input, i, size - i)

    cond do
      rest == "" ->
        {:ok, acc, i}

      String.starts_with?(rest, " ") or String.starts_with?(rest, "\t") or
          String.starts_with?(rest, "\n") ->
        {:ok, acc, i}

      String.starts_with?(rest, "'") ->
        read_quoted(input, i + 1, size, ?', :lit, acc)

      String.starts_with?(rest, "\"") ->
        read_quoted(input, i + 1, size, ?", :dquote, acc)

      match?({:ok, _, _}, op_at(rest)) ->
        {:ok, acc, i}

      String.starts_with?(rest, "\\") ->
        if i + 1 >= size do
          {:incomplete, :escape}
        else
          after_bs = binary_part(input, i + 1, size - i - 1)
          <<ch::utf8, _::binary>> = after_bs
          n = byte_size(<<ch::utf8>>)
          read_word(input, i + 1 + n, size, [{:lit, <<ch::utf8>>} | acc])
        end

      true ->
        case take_raw(input, i, size, []) do
          {:incomplete, _} = err ->
            err

          {:ok, text, next} ->
            if next == i do
              {:error, "unexpected character"}
            else
              read_word(input, next, size, [{:raw, text} | acc])
            end
        end
    end
  end

  defp take_raw(_input, i, size, acc) when i >= size,
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc)), i}

  defp take_raw(input, i, size, acc) do
    rest = binary_part(input, i, size - i)

    cond do
      String.starts_with?(rest, "$(") ->
        take_raw_group(input, i + 2, size, ?(, ?), ["$(" | acc])

      String.starts_with?(rest, "<(") ->
        take_raw_group(input, i + 2, size, ?(, ?), ["<(" | acc])

      String.starts_with?(rest, "\#{") ->
        take_raw_group(input, i + 2, size, ?{, ?}, ["\#{" | acc])

      String.starts_with?(rest, "@{") ->
        take_raw_group(input, i + 2, size, ?{, ?}, ["@{" | acc])

      String.starts_with?(rest, "${") ->
        take_raw_group(input, i + 2, size, ?{, ?}, ["${" | acc])

      true ->
        <<ch::utf8, _::binary>> = rest

        if ch in ~c" \t\n'\"\\<>|&" or match?({:ok, _, _}, op_at(rest)) do
          {:ok, IO.iodata_to_binary(Enum.reverse(acc)), i}
        else
          n = byte_size(<<ch::utf8>>)
          take_raw(input, i + n, size, [<<ch::utf8>> | acc])
        end
    end
  end

  defp take_raw_group(input, i, size, open, close, acc) do
    case consume_group(input, i, size, open, close, 1, :code, false, acc) do
      {:ok, acc, next} -> take_raw(input, next, size, acc)
      {:incomplete, _} = err -> err
    end
  end

  defp consume_group(_input, i, size, _open, _close, _depth, _mode, _esc, _acc) when i >= size do
    {:incomplete, :substitution}
  end

  defp consume_group(input, i, size, open, close, depth, mode, true, acc) do
    rest = binary_part(input, i, size - i)
    <<ch::utf8, _::binary>> = rest
    n = byte_size(<<ch::utf8>>)
    consume_group(input, i + n, size, open, close, depth, mode, false, [<<ch::utf8>> | acc])
  end

  defp consume_group(input, i, size, open, close, depth, mode, false, acc) do
    rest = binary_part(input, i, size - i)
    <<ch::utf8, _::binary>> = rest
    n = byte_size(<<ch::utf8>>)

    cond do
      ch == ?\\ and mode != ?' ->
        consume_group(input, i + n, size, open, close, depth, mode, true, ["\\" | acc])

      mode == :code and ch == close ->
        if depth == 1 do
          {:ok, [<<ch::utf8>> | acc], i + n}
        else
          consume_group(input, i + n, size, open, close, depth - 1, :code, false, [<<ch::utf8>> | acc])
        end

      mode == :code and ch == open ->
        consume_group(input, i + n, size, open, close, depth + 1, :code, false, [<<ch::utf8>> | acc])

      mode == :code and ch in [?', ?"] ->
        consume_group(input, i + n, size, open, close, depth, ch, false, [<<ch::utf8>> | acc])

      mode in [?', ?"] and ch == mode ->
        consume_group(input, i + n, size, open, close, depth, :code, false, [<<ch::utf8>> | acc])

      true ->
        consume_group(input, i + n, size, open, close, depth, mode, false, [<<ch::utf8>> | acc])
    end
  end

  defp read_quoted(input, i, size, quote, kind, acc) do
    case find_quote(input, i, size, quote, []) do
      {:incomplete, _} = err -> err
      {:ok, text, next} -> read_word(input, next, size, [{kind, text} | acc])
    end
  end

  defp find_quote(_input, i, size, _quote, _acc) when i >= size, do: {:incomplete, :quote}

  defp find_quote(input, i, size, quote, acc) do
    rest = binary_part(input, i, size - i)
    <<ch::utf8, _::binary>> = rest
    n = byte_size(<<ch::utf8>>)

    cond do
      ch == ?\\ and quote == ?" ->
        if i + n >= size do
          {:incomplete, :escape}
        else
          after_bs = binary_part(input, i + n, size - i - n)
          <<nxt::utf8, _::binary>> = after_bs
          nn = byte_size(<<nxt::utf8>>)
          # Keep the backslash. Expansion treats it as a literal escape so
          # "\$HOME" stays `$HOME` instead of becoming a variable.
          find_quote(input, i + n + nn, size, quote, [<<nxt::utf8>>, "\\" | acc])
        end

      ch == quote ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc)), i + n}

      true ->
        find_quote(input, i + n, size, quote, [<<ch::utf8>> | acc])
    end
  end
end
