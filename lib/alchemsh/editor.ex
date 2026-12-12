defmodule Alchemsh.Editor do
  @moduledoc """
  Pure line-editor state. The REPL feeds it keys from `Alchemsh.Keys`.
  Supports single- and multi-line editing, fish-style history autosuggestions,
  word navigation, and Ctrl-R reverse incremental search.
  """

  defstruct buffer: "",
            cursor: 0,
            history: [],
            history_tuple: {},
            index: nil,
            draft: "",
            search: nil

  def new(history \\ []) when is_list(history) do
    %__MODULE__{history: history, history_tuple: List.to_tuple(history)}
  end

  @doc """
  Return the autosuggestion suffix from the most recent matching history entry,
  or `""` when none applies.
  """
  def suggestion(%__MODULE__{search: s}) when not is_nil(s), do: ""
  def suggestion(%__MODULE__{buffer: ""}), do: ""

  def suggestion(%__MODULE__{buffer: buf, cursor: cursor, history_tuple: tuple}) do
    len = String.length(buf)

    if cursor == len and not String.contains?(buf, "\n") do
      find_prefix_suggestion(tuple, buf, len, tuple_size(tuple) - 1)
    else
      ""
    end
  end

  defp find_prefix_suggestion(_tuple, _buf, _len, idx) when idx < 0, do: ""

  defp find_prefix_suggestion(tuple, buf, len, idx) do
    entry = elem(tuple, idx)

    if String.starts_with?(entry, buf) and String.length(entry) > len and
         not String.contains?(entry, "\n") do
      String.slice(entry, len, String.length(entry) - len)
    else
      find_prefix_suggestion(tuple, buf, len, idx - 1)
    end
  end

  # Reverse incremental search mode (Ctrl-R)
  def handle(%__MODULE__{search: %{query: query, match_idx: idx, saved_buffer: saved}} = state, action) do
    case action do
      :search ->
        start = if idx, do: idx - 1, else: tuple_size(state.history_tuple) - 1
        update_search(state, query, start)

      {:insert, text} ->
        new_query = query <> text
        start = idx || tuple_size(state.history_tuple) - 1
        update_search(state, new_query, start)

      :backspace ->
        new_query =
          if query == "", do: "", else: String.slice(query, 0, String.length(query) - 1)

        update_search(state, new_query, tuple_size(state.history_tuple) - 1)

      :enter ->
        {:submit, state.buffer}

      action when action in [:cancel, :escape] ->
        %{state | buffer: saved, cursor: String.length(saved), search: nil}

      :interrupt ->
        %{state | buffer: "", cursor: 0, index: nil, draft: "", search: nil}

      :eof ->
        %{state | buffer: saved, cursor: String.length(saved), search: nil}

      other ->
        handle(%{state | search: nil}, other)
    end
  end

  def handle(%__MODULE__{} = state, :search) do
    search = %{query: "", match_idx: nil, saved_buffer: state.buffer}
    %{state | search: search}
  end

  def handle(%__MODULE__{} = state, {:insert, text}) do
    {left, right} = split(state)
    %{state | buffer: left <> text <> right, cursor: state.cursor + String.length(text)}
  end

  def handle(%__MODULE__{} = state, :newline) do
    handle(state, {:insert, "\n"})
  end

  def handle(%__MODULE__{cursor: cursor} = state, :left) do
    %{state | cursor: max(cursor - 1, 0)}
  end

  def handle(state, :right) do
    len = String.length(state.buffer)

    if state.cursor >= len do
      case suggestion(state) do
        "" -> state
        sugg -> handle(state, {:insert, sugg})
      end
    else
      %{state | cursor: state.cursor + 1}
    end
  end

  def handle(state, :word_left) do
    {left, _right} = split(state)
    trimmed = String.replace(left, ~r/\S*\s*$/u, "")
    %{state | cursor: String.length(trimmed)}
  end

  def handle(state, :word_right) do
    len = String.length(state.buffer)

    if state.cursor >= len do
      case suggestion(state) do
        "" ->
          state

        sugg ->
          piece =
            case Regex.run(~r/^\s*\S+/u, sugg) do
              [match] -> match
              _ -> sugg
            end

          handle(state, {:insert, piece})
      end
    else
      {_left, right} = split(state)

      step =
        case Regex.run(~r/^\s*\S+/u, right) do
          [match] -> String.length(match)
          _ -> String.length(right)
        end

      %{state | cursor: state.cursor + step}
    end
  end

  def handle(state, :home) do
    if String.contains?(state.buffer, "\n") do
      {left, _right} = split(state)

      case find_last_newline(left) do
        nil -> %{state | cursor: 0}
        pos when pos + 1 == state.cursor -> %{state | cursor: 0}
        pos -> %{state | cursor: pos + 1}
      end
    else
      %{state | cursor: 0}
    end
  end

  def handle(state, :end) do
    len = String.length(state.buffer)

    cond do
      String.contains?(state.buffer, "\n") ->
        {_left, right} = split(state)

        case :binary.match(right, "\n") do
          :nomatch -> %{state | cursor: len}
          {0, _} -> %{state | cursor: len}
          {pos, _} -> %{state | cursor: state.cursor + String.length(binary_part(right, 0, pos))}
        end

      state.cursor >= len ->
        case suggestion(state) do
          "" -> state
          sugg -> handle(state, {:insert, sugg})
        end

      true ->
        %{state | cursor: len}
    end
  end

  def handle(%__MODULE__{cursor: 0} = state, :backspace), do: state

  def handle(state, :backspace) do
    {left, right} = split(state)
    left = String.slice(left, 0, String.length(left) - 1)
    %{state | buffer: left <> right, cursor: state.cursor - 1}
  end

  def handle(state, :delete) do
    {left, right} = split(state)

    if right == "" do
      state
    else
      <<_ch::utf8, rest::binary>> = right
      %{state | buffer: left <> rest}
    end
  end

  def handle(state, :kill_end) do
    {left, _right} = split(state)
    %{state | buffer: left, cursor: String.length(left)}
  end

  def handle(state, :kill_start) do
    {_left, right} = split(state)
    %{state | buffer: right, cursor: 0}
  end

  def handle(state, :kill_word) do
    {left, right} = split(state)
    trimmed = String.replace(left, ~r/\s*\S+\s*$/u, "")
    %{state | buffer: trimmed <> right, cursor: String.length(trimmed)}
  end

  def handle(state, :kill_word_forward) do
    {left, right} = split(state)
    trimmed = String.replace(right, ~r/^\s*\S+/u, "")
    %{state | buffer: left <> trimmed}
  end

  def handle(%__MODULE__{cursor: c} = state, :transpose) when c > 0 do
    len = String.length(state.buffer)

    if len < 2 do
      state
    else
      pos = if c == len, do: c - 1, else: c
      a = String.at(state.buffer, pos - 1)
      b = String.at(state.buffer, pos)
      before = String.slice(state.buffer, 0, pos - 1)
      after_part = String.slice(state.buffer, pos + 1, len)
      %{state | buffer: before <> b <> a <> after_part, cursor: min(pos + 1, len)}
    end
  end

  def handle(state, :transpose), do: state

  def handle(state, :interrupt) do
    %{state | buffer: "", cursor: 0, index: nil, draft: "", search: nil}
  end

  def handle(%__MODULE__{buffer: ""} = state, :eof), do: {:eof, state}
  def handle(state, :eof), do: handle(state, :delete)
  def handle(state, :enter), do: {:submit, state.buffer}
  def handle(state, action) when action in [:ignore, :clear, :cancel, :escape, :shift_tab], do: state

  def handle(state, :up) do
    case move_line_up(state) do
      {:ok, moved} ->
        moved

      :boundary ->
        history_up(state)
    end
  end

  def handle(state, :down) do
    case move_line_down(state) do
      {:ok, moved} ->
        moved

      :boundary ->
        history_down(state)
    end
  end

  defp history_up(state) do
    size = tuple_size(state.history_tuple)

    if size == 0 do
      state
    else
      index = max((state.index || size) - 1, 0)
      entry = elem(state.history_tuple, index)
      draft = if state.index == nil, do: state.buffer, else: state.draft
      %{state | buffer: entry, cursor: String.length(entry), index: index, draft: draft}
    end
  end

  defp history_down(%__MODULE__{index: nil} = state), do: state

  defp history_down(state) do
    index = state.index + 1
    size = tuple_size(state.history_tuple)

    if index >= size do
      %{state | buffer: state.draft, cursor: String.length(state.draft), index: nil}
    else
      entry = elem(state.history_tuple, index)
      %{state | buffer: entry, cursor: String.length(entry), index: index}
    end
  end

  defp move_line_up(state) do
    if not String.contains?(state.buffer, "\n") do
      :boundary
    else
      lines = String.split(state.buffer, "\n")
      {line_idx, col, offsets} = cursor_line_col(lines, state.cursor)

      if line_idx == 0 do
        :boundary
      else
        prev_line = Enum.at(lines, line_idx - 1)
        prev_offset = Enum.at(offsets, line_idx - 1)
        new_cursor = prev_offset + min(col, String.length(prev_line))
        {:ok, %{state | cursor: new_cursor}}
      end
    end
  end

  defp move_line_down(state) do
    if not String.contains?(state.buffer, "\n") do
      :boundary
    else
      lines = String.split(state.buffer, "\n")
      {line_idx, col, offsets} = cursor_line_col(lines, state.cursor)

      if line_idx >= length(lines) - 1 do
        :boundary
      else
        next_line = Enum.at(lines, line_idx + 1)
        next_offset = Enum.at(offsets, line_idx + 1)
        new_cursor = next_offset + min(col, String.length(next_line))
        {:ok, %{state | cursor: new_cursor}}
      end
    end
  end

  defp cursor_line_col(lines, cursor) do
    {offsets_rev, _} =
      Enum.reduce(lines, {[], 0}, fn line, {acc, off} ->
        {[off | acc], off + String.length(line) + 1}
      end)

    offsets = Enum.reverse(offsets_rev)

    {line_idx, col} =
      lines
      |> Enum.zip(offsets)
      |> Enum.with_index()
      |> Enum.find_value({length(lines) - 1, 0}, fn {{line, off}, idx} ->
        len = String.length(line)
        if cursor >= off and cursor <= off + len, do: {idx, cursor - off}
      end)

    {line_idx, col, offsets}
  end

  defp find_last_newline(str) do
    case String.split(str, "\n") do
      [_only] -> nil
      parts -> String.length(str) - String.length(List.last(parts)) - 1
    end
  end

  def complete(state, replacements) when is_list(replacements) do
    token = current_token(state)

    case Enum.uniq(replacements) do
      [] ->
        {state, []}

      [one] ->
        {replace_token(state, one), []}

      many ->
        common = common_prefix(many)

        state =
          if String.length(common) > String.length(token) do
            replace_token(state, common)
          else
            state
          end

        {state, Enum.sort(many)}
    end
  end

  def current_token(state) do
    {head, _tail} = split(state)
    {_prefix, token} = split_token(head)
    token
  end

  def replace_token(state, replacement) do
    {head, tail} = split(state)
    {prefix, _token} = split_token(head)
    head = prefix <> replacement
    %{state | buffer: head <> tail, cursor: String.length(head)}
  end

  defp update_search(state, query, start_idx) do
    found = find_history_backwards(state.history_tuple, query, start_idx)

    case found do
      nil ->
        %{state | search: %{state.search | query: query, match_idx: nil}}

      {idx, entry} ->
        %{
          state
          | buffer: entry,
            cursor: String.length(entry),
            search: %{state.search | query: query, match_idx: idx}
        }
    end
  end

  defp find_history_backwards(_tuple, "", _idx), do: nil
  defp find_history_backwards(_tuple, _query, idx) when idx < 0, do: nil

  defp find_history_backwards(tuple, query, idx) do
    entry = elem(tuple, idx)

    if String.contains?(entry, query) do
      {idx, entry}
    else
      find_history_backwards(tuple, query, idx - 1)
    end
  end

  defp split(state), do: String.split_at(state.buffer, state.cursor)

  defp split_token(head) do
    case Regex.run(~r/^(.*\s)?(\S*)$/s, head) do
      [_, prefix, token] -> {prefix, token}
      _ -> {"", head}
    end
  end

  defp common_prefix([_ | _] = list) do
    min = Enum.min(list)
    max = Enum.max(list)
    length = String.length(min)

    index =
      Enum.find(0..length, length, fn index ->
        String.at(min, index) != String.at(max, index)
      end)

    String.slice(min, 0, index)
  end
end
