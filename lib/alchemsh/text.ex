defmodule Alchemsh.Text do
  @moduledoc false

  @doc """
  `:closed`, or `{:incomplete, reason}` when a quote or `$(...)` is still open.
  A trailing unescaped backslash is also incomplete.
  """
  def balance(input) when is_binary(input) do
    case parse_heredoc(input) do
      {:incomplete, :heredoc} ->
        {:incomplete, :heredoc}

      {:ok, header, _body, _quoted} ->
        case walk(header) do
          {:incomplete, reason} -> {:incomplete, reason}
          {:ok, _, _} -> :closed
        end

      :none ->
        case walk(input) do
          {:incomplete, reason} -> {:incomplete, reason}
          {:ok, _, _} -> :closed
        end
    end
  end

  @doc """
  Detect and extract a heredoc (`<<EOF`, `<<'EOF'`, `<<-EOF`) from `input`.
  Returns `:none`, `{:incomplete, :heredoc}`, or `{:ok, header_without_op, body, quoted?}`.
  """
  def parse_heredoc(input) when is_binary(input) do
    [first | rest] = String.split(input, "\n")
    unquoted_first = strip_quoted(first)

    cond do
      match = Regex.run(~r/(?<!<)<<(-?)\s*'([^']+)'/, first) ->
        [full, dash, delim] = match
        extract_heredoc_body(first, rest, full, delim, dash == "-", true)

      match = Regex.run(~r/(?<!<)<<(-?)\s*"([^"]+)"/, first) ->
        [full, dash, delim] = match
        extract_heredoc_body(first, rest, full, delim, dash == "-", true)

      match = Regex.run(~r/(?<!<)<<(-?)\s*([A-Za-z_][A-Za-z0-9_]*)/, unquoted_first) ->
        [full, dash, delim] = match
        extract_heredoc_body(first, rest, full, delim, dash == "-", false)

      true ->
        :none
    end
  end

  def has_heredoc?(input) when is_binary(input) do
    parse_heredoc(input) != :none
  end

  defp extract_heredoc_body(_first, [], _full, _delim, _strip_tabs, _quoted) do
    {:incomplete, :heredoc}
  end

  defp extract_heredoc_body(first, rest, full, delim, strip_tabs, quoted) do
    idx =
      Enum.find_index(rest, fn line ->
        candidate = if strip_tabs, do: String.trim_leading(line, "\t"), else: line
        candidate == delim
      end)

    case idx do
      nil ->
        {:incomplete, :heredoc}

      pos ->
        body_lines =
          rest
          |> Enum.take(pos)
          |> Enum.map(fn line ->
            if strip_tabs, do: String.trim_leading(line, "\t"), else: line
          end)

        body = if body_lines == [], do: "", else: Enum.join(body_lines, "\n") <> "\n"
        header = String.replace(first, full, "", global: false)
        {:ok, header, body, quoted}
    end
  end

  @doc """
  Split on top-level `&&`, `||`, and `;`. The first segment is tagged `:then`.
  """
  def split_and_or(input) when is_binary(input) do
    case cuts(input, &and_or_or_semi/2) do
      {:incomplete, _} = err ->
        err

      {:ok, marks} ->
        segs =
          segments(input, marks, :then)
          |> Enum.reject(fn {op, seg} -> op == :then and seg == "" end)

        {:ok, segs}
    end
  end

  @doc """
  Split on top-level `&&` / `||` only (not `;`).
  """
  def split_logical(input) when is_binary(input) do
    case cuts(input, &and_or/2) do
      {:incomplete, _} = err -> err
      {:ok, marks} -> {:ok, segments(input, marks, :then)}
    end
  end

  @doc """
  Split on a top-level `|` pipe. `||` and `|>` are not pipes.
  """
  def split_pipes(input) when is_binary(input) do
    case cuts(input, &pipe/2) do
      {:incomplete, _} = err -> err
      {:ok, marks} -> {:ok, Enum.map(segments(input, marks, :pipe), &elem(&1, 1))}
    end
  end

  @doc """
  Split on the first top-level `|>`. Returns `{left, right}` or `:none`.
  """
  def split_elixir_pipe(input) when is_binary(input) do
    case cuts(input, &elixir_pipe/2) do
      {:incomplete, _} = err ->
        err

      {:ok, []} ->
        :none

      {:ok, [{:pipe_op, index, len} | _]} ->
        left = binary_part(input, 0, index)
        right = binary_part(input, index + len, byte_size(input) - index - len)
        {left, right}
    end
  end

  @doc """
  Return `input` with single- and double-quoted regions blanked out so keyword
  heuristics never match text inside string arguments.
  """
  def strip_quoted(input) when is_binary(input) do
    strip_quoted(input, :code, false, [])
  end

  defp strip_quoted(<<>>, _mode, _esc, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp strip_quoted(<<_ch::utf8, rest::binary>>, mode, true, acc) do
    strip_quoted(rest, mode, false, [" " | acc])
  end

  defp strip_quoted(<<"\\", rest::binary>>, mode, false, acc) when mode != :sq do
    strip_quoted(rest, mode, true, [" " | acc])
  end

  defp strip_quoted(<<"'", rest::binary>>, :code, false, acc) do
    strip_quoted(rest, :sq, false, [" " | acc])
  end

  defp strip_quoted(<<"'", rest::binary>>, :sq, false, acc) do
    strip_quoted(rest, :code, false, [" " | acc])
  end

  defp strip_quoted(<<"\"", rest::binary>>, :code, false, acc) do
    strip_quoted(rest, :dq, false, [" " | acc])
  end

  defp strip_quoted(<<"\"", rest::binary>>, :dq, false, acc) do
    strip_quoted(rest, :code, false, [" " | acc])
  end

  defp strip_quoted(<<ch::utf8, rest::binary>>, :code, false, acc) do
    strip_quoted(rest, :code, false, [<<ch::utf8>> | acc])
  end

  defp strip_quoted(<<_ch::utf8, rest::binary>>, mode, false, acc) do
    strip_quoted(rest, mode, false, [" " | acc])
  end

  @doc """
  Drop a trailing unquoted background `&`, leaving `&&`, `2>&1`, and `&capture` untouched.
  """
  def strip_background(input) when is_binary(input) do
    case walk(input, &trailing_amp/2) do
      {:incomplete, reason} ->
        {:incomplete, reason}

      {:ok, _, marks} ->
        trimmed = String.trim_trailing(input)
        size = byte_size(trimmed)

        case List.last(marks) do
          {:amp, idx, 1} when idx == size - 1 ->
            body = String.trim_trailing(binary_part(trimmed, 0, idx))
            {:ok, {body, true}}

          _ ->
            {:ok, {input, false}}
        end
    end
  end

  @doc """
  First command word, after any leading `NAME=value` assignments.
  """
  def command_name(input) when is_binary(input) do
    case next_word(String.trim_leading(input)) do
      nil ->
        nil

      {word, rest} ->
        if assignment?(word), do: command_name(rest), else: word_text(word)
    end
  end

  def assignment?(word) when is_binary(word) do
    String.match?(word_text(word), ~r/^[A-Za-z_][A-Za-z0-9_]*=/s)
  end

  defp and_or(rest, _prev) do
    cond do
      String.starts_with?(rest, "&&") -> {:ok, :and, 2}
      String.starts_with?(rest, "||") -> {:ok, :or, 2}
      true -> :no
    end
  end

  defp and_or_or_semi(rest, prev) do
    case and_or(rest, prev) do
      :no ->
        if String.starts_with?(rest, ";"), do: {:ok, :then, 1}, else: :no

      other ->
        other
    end
  end

  defp trailing_amp(rest, prev) do
    cond do
      prev in [?&, ?>] -> :no
      String.starts_with?(rest, "&&") -> :no
      String.starts_with?(rest, "&>") -> :no
      String.starts_with?(rest, "&") -> {:ok, :amp, 1}
      true -> :no
    end
  end

  defp elixir_pipe(rest, _prev) do
    if String.starts_with?(rest, "|>"), do: {:ok, :pipe_op, 2}, else: :no
  end

  defp pipe(rest, prev) do
    cond do
      prev == ?| -> :no
      String.starts_with?(rest, "||") -> :no
      String.starts_with?(rest, "|>") -> :no
      String.starts_with?(rest, "|") -> {:ok, :pipe, 1}
      true -> :no
    end
  end

  defp cuts(input, matcher) do
    case walk(input, matcher) do
      {:incomplete, reason} -> {:incomplete, reason}
      {:ok, _state, marks} -> {:ok, marks}
    end
  end

  defp segments(input, marks, first_op) do
    do_segments(input, marks, 0, first_op, [])
  end

  defp do_segments(input, [], start, op, acc) do
    seg = String.trim(binary_part(input, start, byte_size(input) - start))
    Enum.reverse([{op, seg} | acc])
  end

  defp do_segments(input, [{op, index, len} | rest], start, current, acc) do
    seg = String.trim(binary_part(input, start, index - start))
    do_segments(input, rest, index + len, op, [{current, seg} | acc])
  end

  defp walk(input, matcher \\ fn _, _ -> :no end) do
    walk(input, 0, byte_size(input), initial_state(), matcher, [])
  end

  # `stack` holds nested contexts: `:code` (base), `:sq`, `:dq`, `:cmd` (`$(...)`),
  # `:brace` (`{...}` / `#{...}` / `@{...}` / `${...}`), `:comment`.
  defp initial_state, do: %{stack: [:code], escape: false, prev: 0}

  defp walk(_input, i, size, state, _matcher, marks) when i >= size do
    cond do
      state.escape -> {:incomplete, :escape}
      hd(state.stack) in [:sq, :dq] -> {:incomplete, :quote}
      :cmd in state.stack -> {:incomplete, :substitution}
      :brace in state.stack -> {:incomplete, :substitution}
      true -> {:ok, state, Enum.reverse(marks)}
    end
  end

  defp walk(input, i, size, state, matcher, marks) do
    rest = binary_part(input, i, size - i)
    {char, bytes} = next_char(rest)
    top = state.stack == [:code] and not state.escape

    marks =
      if top do
        case matcher.(rest, state.prev) do
          {:ok, op, len} -> [{op, i, len} | marks]
          :no -> marks
        end
      else
        marks
      end

    {next_state, step} = advance(state, rest, char, bytes)
    walk(input, i + step, size, next_state, matcher, marks)
  end

  defp advance(%{escape: true} = state, _rest, char, bytes) do
    {%{state | escape: false, prev: char}, bytes}
  end

  defp advance(%{stack: [:comment | tail]} = state, _rest, ?\n, bytes) do
    {%{state | stack: tail, prev: ?\n}, bytes}
  end

  defp advance(%{stack: [:comment | _]} = state, _rest, char, bytes) do
    {%{state | prev: char}, bytes}
  end

  defp advance(%{stack: [:sq | tail]} = state, _rest, ?', bytes) do
    {%{state | stack: tail, prev: ?'}, bytes}
  end

  defp advance(%{stack: [:sq | _]} = state, _rest, char, bytes) do
    {%{state | prev: char}, bytes}
  end

  defp advance(%{stack: [:dq | _]} = state, _rest, ?\\, bytes) do
    {%{state | escape: true, prev: ?\\}, bytes}
  end

  defp advance(%{stack: [:dq | tail]} = state, _rest, ?", bytes) do
    {%{state | stack: tail, prev: ?"}, bytes}
  end

  defp advance(%{stack: [:dq | _] = stack} = state, <<"$(", _::binary>>, _char, _bytes) do
    {%{state | stack: [:cmd | stack], prev: ?(}, 2}
  end

  defp advance(%{stack: [:dq | _] = stack} = state, <<prefix::binary-size(2), _::binary>>, _char, _bytes)
       when prefix in ["\#{", "@{", "${"] do
    {%{state | stack: [:brace | stack], prev: ?{}, 2}
  end

  defp advance(%{stack: [:dq | _]} = state, _rest, char, bytes) do
    {%{state | prev: char}, bytes}
  end

  # Inside :code, :cmd, :brace, :bracket, or :paren
  defp advance(%{stack: [mode | _]} = state, _rest, ?\\, bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | escape: true, prev: ?\\}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, _rest, ?', bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:sq | stack], prev: ?'}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, _rest, ?", bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:dq | stack], prev: ?"}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, <<"$(", _::binary>>, _char, _bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:cmd | stack], prev: ?(}, 2}
  end

  defp advance(%{stack: [mode | _] = stack} = state, <<"<(", _::binary>>, _char, _bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:cmd | stack], prev: ?(}, 2}
  end

  defp advance(%{stack: [mode | _] = stack} = state, <<prefix::binary-size(2), _::binary>>, _char, _bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] and prefix in ["\#{", "@{", "${"] do
    {%{state | stack: [:brace | stack], prev: ?{}, 2}
  end

  defp advance(%{stack: [:code | _] = stack, prev: prev} = state, <<"#", _::binary>>, ?#, bytes)
       when prev in [0, ?\s, ?\t, ?\n, ?;, ?&, ?|] do
    {%{state | stack: [:comment | stack], prev: ?#}, bytes}
  end

  defp advance(%{stack: [:cmd | tail]} = state, _rest, ?), bytes) do
    {%{state | stack: tail, prev: ?)}, bytes}
  end

  defp advance(%{stack: [:cmd | _] = stack} = state, _rest, ?(, bytes) do
    {%{state | stack: [:cmd | stack], prev: ?(}, bytes}
  end

  defp advance(%{stack: [:paren | tail]} = state, _rest, ?), bytes) do
    {%{state | stack: tail, prev: ?)}, bytes}
  end

  defp advance(%{stack: [:brace | tail]} = state, _rest, ?}, bytes) do
    {%{state | stack: tail, prev: ?}}, bytes}
  end

  defp advance(%{stack: [:bracket | tail]} = state, _rest, ?], bytes) do
    {%{state | stack: tail, prev: ?]}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, _rest, ?(, bytes)
       when mode in [:code, :brace, :bracket, :paren] do
    {%{state | stack: [:paren | stack], prev: ?(}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, _rest, ?{, bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:brace | stack], prev: ?{}, bytes}
  end

  defp advance(%{stack: [mode | _] = stack} = state, _rest, ?[, bytes)
       when mode in [:code, :cmd, :brace, :bracket, :paren] do
    {%{state | stack: [:bracket | stack], prev: ?[}, bytes}
  end

  defp advance(state, _rest, char, bytes) do
    {%{state | prev: char}, bytes}
  end

  defp next_char(<<c::utf8, _::binary>>), do: {c, byte_size(<<c::utf8>>)}
  defp next_char(_), do: {0, 1}

  defp next_word(""), do: nil

  defp next_word(input) do
    {word, rest} = read_word(input, [])
    if word == "", do: nil, else: {IO.iodata_to_binary(word), String.trim_leading(rest)}
  end

  defp read_word(<<"'", rest::binary>>, acc), do: read_until(rest, ?', acc)
  defp read_word(<<"\"", rest::binary>>, acc), do: read_until(rest, ?", acc)
  defp read_word(<<" ", rest::binary>>, acc), do: {Enum.reverse(acc), rest}
  defp read_word(<<"\t", rest::binary>>, acc), do: {Enum.reverse(acc), rest}
  defp read_word(<<";", rest::binary>>, acc), do: {Enum.reverse(acc), ";" <> rest}
  defp read_word("", acc), do: {Enum.reverse(acc), ""}

  defp read_word(<<c::utf8, rest::binary>>, acc), do: read_word(rest, [<<c::utf8>> | acc])

  defp read_until(bin, quote, acc) do
    case :binary.match(bin, <<quote>>) do
      :nomatch ->
        {Enum.reverse([bin | acc]), ""}

      {pos, _} ->
        inner = binary_part(bin, 0, pos)
        rest = binary_part(bin, pos + 1, byte_size(bin) - pos - 1)
        read_word(rest, [inner | acc])
    end
  end

  defp word_text(word) do
    word |> String.replace("'", "") |> String.replace("\"", "")
  end
end
