defmodule Alchemsh.Editor do
  @moduledoc """
  Pure line-editor state. The REPL feeds it keys from `Alchemsh.Keys`.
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
        # Accept current match and apply the navigation/editing action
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
    %{state | cursor: min(state.cursor + 1, String.length(state.buffer))}
  end

  def handle(state, :word_left) do
    {left, _right} = split(state)
    trimmed = String.replace(left, ~r/\S*\s*$/u, "")
    %{state | cursor: String.length(trimmed)}
  end

  def handle(state, :word_right) do
    {_left, right} = split(state)

    step =
      case Regex.run(~r/^\s*\S+/u, right) do
        [match] -> String.length(match)
        _ -> String.length(right)
      end

    %{state | cursor: state.cursor + step}
  end

  def handle(state, :home), do: %{state | cursor: 0}
  def handle(state, :end), do: %{state | cursor: String.length(state.buffer)}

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
  def handle(state, action) when action in [:ignore, :clear, :cancel, :escape], do: state

  def handle(state, :up) do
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

  def handle(%__MODULE__{index: nil} = state, :down), do: state

  def handle(state, :down) do
    index = state.index + 1
    size = tuple_size(state.history_tuple)

    if index >= size do
      %{state | buffer: state.draft, cursor: String.length(state.draft), index: nil}
    else
      entry = elem(state.history_tuple, index)
      %{state | buffer: entry, cursor: String.length(entry), index: index}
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
