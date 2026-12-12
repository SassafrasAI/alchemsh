defmodule Alchemsh.Editor do
  @moduledoc """
  Pure line-editor state. The REPL feeds it keys from `Alchemsh.Keys`.

  Supports single- and multi-line editing, fish-style history autosuggestions,
  interactive tab completion menu, word navigation, Ctrl-R reverse incremental
  search, and optional Vi editing mode (`vi_mode: true`).
  """

  defstruct buffer: "",
            cursor: 0,
            history: [],
            history_tuple: {},
            history_meta: [],
            cwd: "",
            index: nil,
            draft: "",
            prefix_search: false,
            kill_ring: [],
            undo_stack: [],
            last_arg_state: nil,
            search: nil,
            menu: nil,
            vi_mode: false,
            mode: :insert,
            pending_op: nil

  def new(history \\ [], opts \\ []) when is_list(history) do
    vi = Keyword.get(opts, :vi_mode, false)
    meta = Keyword.get(opts, :history_meta, [])
    cwd = Keyword.get(opts, :cwd, "")

    %__MODULE__{
      history: history,
      history_tuple: List.to_tuple(history),
      history_meta: meta,
      cwd: cwd,
      vi_mode: vi,
      mode: :insert
    }
  end

  @doc """
  Open the interactive fuzzy directory picker (Alt-C) over `dirs`.
  """
  def open_dir_picker(%__MODULE__{} = state, dirs) when is_list(dirs) do
    unique_dirs = Enum.uniq(dirs)

    search = %{
      kind: :dir,
      query: "",
      matches: Enum.take(unique_dirs, 8),
      selected: 0,
      cwd_only: false,
      status_ok_only: false,
      saved_buffer: state.buffer,
      saved_cursor: state.cursor,
      pool: unique_dirs
    }

    %{state | search: search, menu: nil}
  end

  @doc """
  Open the interactive fuzzy file picker (Ctrl-T) over `files`.
  """
  def open_file_picker(%__MODULE__{} = state, files) when is_list(files) do
    unique_files = Enum.uniq(files)

    search = %{
      kind: :file,
      query: "",
      matches: Enum.take(unique_files, 8),
      selected: 0,
      cwd_only: false,
      status_ok_only: false,
      saved_buffer: state.buffer,
      saved_cursor: state.cursor,
      pool: unique_files
    }

    %{state | search: search, menu: nil}
  end

  @doc """
  Fuzzy match score (higher is better, `nil` means no match).
  Supports multi-term space-separated queries and subsequence matching.
  """
  def fuzzy_score(text, query) when is_binary(text) and is_binary(query) do
    q = String.trim(query)

    if q == "" do
      0
    else
      t_down = String.downcase(text)
      terms = String.split(String.downcase(q), ~r/\s+/, trim: true)

      Enum.reduce_while(terms, 0, fn term, acc ->
        case score_term(t_down, term) do
          nil -> {:halt, nil}
          s -> {:cont, acc + s}
        end
      end)
    end
  end

  defp score_term(text, term) do
    cond do
      String.contains?(term, "*") ->
        glob_score(text, term)

      String.starts_with?(text, term) ->
        1200 - byte_size(text)

      String.contains?(text, term) ->
        1000 - byte_size(text)

      true ->
        subsequence_score(text, term, 0, 0, false)
    end
  end

  defp glob_score(text, term) do
    pattern =
      term
      |> String.split("*")
      |> Enum.map_join(".*", &Regex.escape/1)

    case Regex.compile(pattern) do
      {:ok, re} ->
        if Regex.match?(re, text), do: 1100 - byte_size(text), else: nil

      _ ->
        nil
    end
  end

  defp subsequence_score(_text, "", score, _pos, _run), do: score
  defp subsequence_score("", _term, _score, _pos, _run), do: nil

  defp subsequence_score(<<c::utf8, trest::binary>>, <<c::utf8, qrest::binary>>, score, pos, run) do
    bonus = if run, do: 15, else: 5
    subsequence_score(trest, qrest, score + bonus, pos + 1, true)
  end

  defp subsequence_score(<<_::utf8, trest::binary>>, term, score, pos, _run) do
    subsequence_score(trest, term, score - 1, pos + 1, false)
  end

  @doc """
  Return the autosuggestion suffix from the most recent matching history entry,
  or `""` when none applies.
  """
  def suggestion(%__MODULE__{search: s}) when not is_nil(s), do: ""
  def suggestion(%__MODULE__{menu: m}) when not is_nil(m), do: ""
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

  # Interactive completion menu mode
  def handle(%__MODULE__{menu: %{items: items, index: idx, orig_buffer: orig, orig_cursor: orig_c}} = state, action) do
    count = length(items)

    case action do
      a when a in [:tab, :right, :down] ->
        next = if idx == nil, do: 0, else: rem(idx + 1, count)
        select_menu_item(state, items, next)

      a when a in [:shift_tab, :left, :up] ->
        next = if idx == nil, do: count - 1, else: rem(idx - 1 + count, count)
        select_menu_item(state, items, next)

      :enter ->
        %{state | menu: nil}

      a when a in [:escape, :cancel] ->
        %{state | buffer: orig, cursor: orig_c, menu: nil}

      :interrupt ->
        %{state | buffer: "", cursor: 0, index: nil, draft: "", menu: nil}

      other ->
        handle(%{state | menu: nil}, other)
    end
  end

  # Fuzzy history / directory picker mode (Ctrl-R / Alt-C)
  def handle(
        %__MODULE__{
          search:
            %{
              kind: kind,
              query: query,
              matches: matches,
              selected: sel,
              saved_buffer: saved,
              saved_cursor: saved_c
            } = s
        } = state,
        action
      ) do
    count = length(matches)

    case action do
      a when a in [:search, :down] ->
        if count == 0 do
          state
        else
          next = rem(sel + 1, count)
          apply_picker_selection(state, %{s | selected: next})
        end

      :up ->
        if count == 0 do
          state
        else
          next = rem(sel - 1 + count, count)
          apply_picker_selection(state, %{s | selected: next})
        end

      :toggle_filter when kind == :history ->
        refresh_picker(state, %{s | cwd_only: not s.cwd_only})

      :toggle_status_filter when kind == :history ->
        refresh_picker(state, %{s | status_ok_only: not Map.get(s, :status_ok_only, false)})

      {:insert, text} ->
        refresh_picker(state, %{s | query: query <> text, selected: 0})

      :backspace ->
        new_q = if query == "", do: "", else: String.slice(query, 0, String.length(query) - 1)
        refresh_picker(state, %{s | query: new_q, selected: 0})

      :enter ->
        chosen = Enum.at(matches, sel)

        case {kind, chosen} do
          {:dir, nil} ->
            %{state | buffer: saved, cursor: saved_c, search: nil}

          {:dir, dir} ->
            {:submit, "cd " <> Alchemsh.Quote.sh(dir)}

          {:file, nil} ->
            %{state | buffer: saved, cursor: saved_c, search: nil}

          {:file, file} ->
            insert_picked_file(%{state | buffer: saved, cursor: saved_c, search: nil}, file)

          {:history, nil} ->
            {:submit, state.buffer}

          {:history, cmd} ->
            {:submit, cmd}
        end

      a when a in [:tab, :right] ->
        case {kind, Enum.at(matches, sel)} do
          {:dir, dir} when is_binary(dir) ->
            line = "cd " <> Alchemsh.Quote.sh(dir)
            %{state | buffer: line, cursor: String.length(line), search: nil}

          {:file, file} when is_binary(file) ->
            insert_picked_file(%{state | buffer: saved, cursor: saved_c, search: nil}, file)

          {:history, cmd} when is_binary(cmd) ->
            %{state | buffer: cmd, cursor: String.length(cmd), search: nil}

          _ ->
            %{state | search: nil}
        end

      a when a in [:cancel, :escape, :eof] ->
        %{state | buffer: saved, cursor: saved_c, search: nil}

      :interrupt ->
        %{state | buffer: "", cursor: 0, index: nil, draft: "", search: nil}

      other ->
        handle(%{state | search: nil}, other)
    end
  end

  # Vi normal mode
  def handle(%__MODULE__{vi_mode: true, mode: :normal} = state, action) do
    handle_vi_normal(state, action)
  end

  # Entering Vi normal mode on Esc when vi_mode is enabled
  def handle(%__MODULE__{vi_mode: true, mode: :insert} = state, :escape) do
    %{state | mode: :normal, pending_op: nil, cursor: max(state.cursor - 1, 0)}
  end

  def handle(%__MODULE__{} = state, :search) do
    s = %{
      kind: :history,
      query: "",
      matches: [],
      selected: 0,
      cwd_only: false,
      status_ok_only: false,
      saved_buffer: state.buffer,
      saved_cursor: state.cursor,
      pool: nil
    }

    refresh_picker(state, s)
  end

  def handle(%__MODULE__{} = state, {:insert, text}) do
    state = push_undo(state)
    {left, right} = split(state)

    %{
      state
      | buffer: left <> text <> right,
        cursor: state.cursor + String.length(text),
        last_arg_state: nil
    }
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
    state = push_undo(state)
    {left, right} = split(state)
    left = String.slice(left, 0, String.length(left) - 1)
    %{state | buffer: left <> right, cursor: state.cursor - 1, last_arg_state: nil}
  end

  def handle(state, :delete) do
    {left, right} = split(state)

    if right == "" do
      state
    else
      state = push_undo(state)
      <<_ch::utf8, rest::binary>> = right
      %{state | buffer: left <> rest, last_arg_state: nil}
    end
  end

  def handle(state, :kill_end) do
    {left, right} = split(state)

    if right == "" do
      state
    else
      state = state |> push_undo() |> push_kill(right)
      %{state | buffer: left, cursor: String.length(left), last_arg_state: nil}
    end
  end

  def handle(state, :kill_start) do
    {left, right} = split(state)

    if left == "" do
      state
    else
      state = state |> push_undo() |> push_kill(left)
      %{state | buffer: right, cursor: 0, last_arg_state: nil}
    end
  end

  def handle(state, :kill_word) do
    {left, right} = split(state)
    trimmed = String.replace(left, ~r/\s*\S+\s*$/u, "")
    killed = String.slice(left, String.length(trimmed), String.length(left))

    if killed == "" do
      state
    else
      state = state |> push_undo() |> push_kill(killed)
      %{state | buffer: trimmed <> right, cursor: String.length(trimmed), last_arg_state: nil}
    end
  end

  def handle(state, :kill_word_forward) do
    {left, right} = split(state)
    trimmed = String.replace(right, ~r/^\s*\S+/u, "")
    killed = String.slice(right, 0, String.length(right) - String.length(trimmed))

    if killed == "" do
      state
    else
      state = state |> push_undo() |> push_kill(killed)
      %{state | buffer: left <> trimmed, last_arg_state: nil}
    end
  end

  def handle(%__MODULE__{kill_ring: [top | _]} = state, :yank) do
    handle(state, {:insert, top})
  end

  def handle(state, :yank), do: state

  def handle(%__MODULE__{undo_stack: [{prev_buf, prev_cur} | rest]} = state, :undo) do
    %{state | buffer: prev_buf, cursor: prev_cur, undo_stack: rest, last_arg_state: nil}
  end

  def handle(state, :undo), do: state

  def handle(state, :last_arg) do
    insert_last_arg(state)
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
    %{state | buffer: "", cursor: 0, index: nil, draft: "", search: nil, menu: nil, mode: :insert, pending_op: nil}
  end

  def handle(%__MODULE__{buffer: ""} = state, :eof), do: {:eof, state}
  def handle(state, :eof), do: handle(state, :delete)
  def handle(state, :enter), do: {:submit, state.buffer}
  def handle(state, action)
      when action in [
             :ignore,
             :clear,
             :cancel,
             :escape,
             :shift_tab,
             :dir_picker,
             :file_picker,
             :edit_external,
             :ctrl_x,
             :toggle_filter,
             :toggle_status_filter
           ],
      do: state

  def handle(state, {:key, _}), do: state

  def handle(state, :up) do
    case move_line_up(state) do
      {:ok, moved} -> moved
      :boundary -> history_up(state)
    end
  end

  def handle(state, :down) do
    case move_line_down(state) do
      {:ok, moved} -> moved
      :boundary -> history_down(state)
    end
  end

  defp handle_vi_normal(%__MODULE__{pending_op: :d} = state, {:insert, "d"}) do
    %{state | buffer: "", cursor: 0, pending_op: nil}
  end

  defp handle_vi_normal(%__MODULE__{pending_op: :d} = state, {:insert, "w"}) do
    %{handle(%{state | mode: :insert}, :kill_word_forward) | mode: :normal, pending_op: nil}
  end

  defp handle_vi_normal(%__MODULE__{pending_op: :c} = state, {:insert, "w"}) do
    %{handle(%{state | mode: :insert}, :kill_word_forward) | mode: :insert, pending_op: nil}
  end

  defp handle_vi_normal(%__MODULE__{pending_op: :c} = state, {:insert, "c"}) do
    %{state | buffer: "", cursor: 0, mode: :insert, pending_op: nil}
  end

  defp handle_vi_normal(%__MODULE__{pending_op: op} = state, _other) when not is_nil(op) do
    %{state | pending_op: nil}
  end

  defp handle_vi_normal(state, {:insert, "i"}), do: %{state | mode: :insert}
  defp handle_vi_normal(state, {:insert, "I"}), do: %{handle(%{state | mode: :insert}, :home) | mode: :insert}
  defp handle_vi_normal(state, {:insert, "a"}), do: %{state | mode: :insert, cursor: min(state.cursor + 1, String.length(state.buffer))}
  defp handle_vi_normal(state, {:insert, "A"}), do: %{state | mode: :insert, cursor: String.length(state.buffer)}
  defp handle_vi_normal(state, {:insert, "h"}), do: %{state | cursor: max(state.cursor - 1, 0)}
  defp handle_vi_normal(state, {:insert, "l"}), do: %{state | cursor: min(state.cursor + 1, max(String.length(state.buffer) - 1, 0))}
  defp handle_vi_normal(state, {:insert, "k"}), do: %{handle(%{state | mode: :insert}, :up) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "j"}), do: %{handle(%{state | mode: :insert}, :down) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "w"}), do: %{handle(%{state | mode: :insert}, :word_right) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "b"}), do: %{handle(%{state | mode: :insert}, :word_left) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "0"}), do: %{handle(%{state | mode: :insert}, :home) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "$"}), do: %{state | cursor: max(String.length(state.buffer) - 1, 0)}
  defp handle_vi_normal(state, {:insert, "x"}), do: %{handle(%{state | mode: :insert}, :delete) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "D"}), do: %{handle(%{state | mode: :insert}, :kill_end) | mode: :normal}
  defp handle_vi_normal(state, {:insert, "C"}), do: %{handle(%{state | mode: :insert}, :kill_end) | mode: :insert}
  defp handle_vi_normal(state, {:insert, "d"}), do: %{state | pending_op: :d}
  defp handle_vi_normal(state, {:insert, "c"}), do: %{state | pending_op: :c}
  defp handle_vi_normal(state, :enter), do: {:submit, state.buffer}
  defp handle_vi_normal(state, :interrupt), do: handle(%{state | mode: :insert}, :interrupt)
  defp handle_vi_normal(state, :eof), do: handle(%{state | mode: :insert}, :eof)
  defp handle_vi_normal(state, :search), do: handle(%{state | mode: :insert}, :search)
  defp handle_vi_normal(state, a) when a in [:left, :right, :up, :down, :home, :end],
    do: %{handle(%{state | mode: :insert}, a) | mode: :normal}
  defp handle_vi_normal(state, _), do: state

  defp select_menu_item(state, items, next_idx) do
    chosen = Enum.at(items, next_idx)
    base = %{state | buffer: state.menu.orig_buffer, cursor: state.menu.orig_cursor}
    updated = replace_token(base, chosen)
    %{updated | menu: %{state.menu | index: next_idx}}
  end

  defp history_up(state) do
    size = tuple_size(state.history_tuple)

    if size == 0 do
      state
    else
      {draft, prefix?} =
        if state.index == nil do
          d = state.buffer
          p? = d != "" and not String.contains?(d, "\n")
          {d, p?}
        else
          {state.draft, state.prefix_search}
        end

      start = (state.index || size) - 1

      next_idx =
        cond do
          prefix? ->
            case find_prev_prefix(state.history_tuple, draft, start) do
              nil when state.index == nil -> max(start, 0)
              nil -> state.index
              found -> found
            end

          true ->
            max(start, 0)
        end

      if next_idx == nil do
        state
      else
        entry = elem(state.history_tuple, next_idx)
        use_prefix = prefix? and String.starts_with?(entry, draft)

        %{
          state
          | buffer: entry,
            cursor: String.length(entry),
            index: next_idx,
            draft: draft,
            prefix_search: use_prefix,
            last_arg_state: nil
        }
      end
    end
  end

  defp history_down(%__MODULE__{index: nil} = state), do: state

  defp history_down(state) do
    size = tuple_size(state.history_tuple)

    next_idx =
      if state.prefix_search do
        find_next_prefix(state.history_tuple, state.draft, state.index + 1, size)
      else
        if state.index + 1 < size, do: state.index + 1, else: nil
      end

    case next_idx do
      nil ->
        %{
          state
          | buffer: state.draft,
            cursor: String.length(state.draft),
            index: nil,
            prefix_search: false,
            last_arg_state: nil
        }

      idx ->
        entry = elem(state.history_tuple, idx)
        %{state | buffer: entry, cursor: String.length(entry), index: idx, last_arg_state: nil}
    end
  end

  defp find_prev_prefix(_tuple, _prefix, idx) when idx < 0, do: nil

  defp find_prev_prefix(tuple, prefix, idx) do
    if String.starts_with?(elem(tuple, idx), prefix),
      do: idx,
      else: find_prev_prefix(tuple, prefix, idx - 1)
  end

  defp find_next_prefix(_tuple, _prefix, idx, size) when idx >= size, do: nil

  defp find_next_prefix(tuple, prefix, idx, size) do
    if String.starts_with?(elem(tuple, idx), prefix),
      do: idx,
      else: find_next_prefix(tuple, prefix, idx + 1, size)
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
        {%{state | menu: nil}, []}

      [one] ->
        {%{replace_token(state, one) | menu: nil}, []}

      many ->
        sorted = Enum.sort(many)
        common = common_prefix(sorted)

        state =
          if String.length(common) > String.length(token) do
            replace_token(state, common)
          else
            state
          end

        menu = %{
          items: sorted,
          index: nil,
          orig_buffer: state.buffer,
          orig_cursor: state.cursor
        }

        {%{state | menu: menu}, sorted}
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

  defp refresh_picker(state, %{kind: kind, pool: pool, query: q} = s)
       when kind in [:dir, :file] do
    matches = rank_fuzzy(pool, q, 8)
    s = %{s | matches: matches, selected: 0}
    %{state | search: s}
  end

  defp refresh_picker(state, %{kind: :history, query: q, cwd_only: cwd_only} = s) do
    status_ok_only = Map.get(s, :status_ok_only, false)
    pool = history_pool(state, cwd_only, status_ok_only)
    matches = rank_fuzzy(pool, q, 8)
    apply_picker_selection(state, %{s | matches: matches, selected: 0})
  end

  defp apply_picker_selection(state, %{kind: :history, matches: matches, selected: sel} = s) do
    case Enum.at(matches, sel) do
      nil ->
        %{state | search: s}

      cmd ->
        %{state | buffer: cmd, cursor: String.length(cmd), search: s}
    end
  end

  defp apply_picker_selection(state, s), do: %{state | search: s}

  defp history_pool(state, cwd_only, status_ok_only) do
    if state.history_meta != [] and (cwd_only or status_ok_only) do
      state.history_meta
      |> Enum.filter(fn entry ->
        cwd_match = not cwd_only or state.cwd == "" or entry["cwd"] == state.cwd
        ok_match = not status_ok_only or (entry["status"] || 0) == 0
        cwd_match and ok_match
      end)
      |> Enum.map(& &1["cmd"])
      |> Enum.reverse()
      |> Enum.uniq()
    else
      state.history
      |> Enum.reverse()
      |> Enum.uniq()
    end
  end

  defp push_undo(state) do
    entry = {state.buffer, state.cursor}
    stack = [entry | Enum.take(state.undo_stack, 49)]
    %{state | undo_stack: stack}
  end

  defp push_kill(state, ""), do: state

  defp push_kill(state, text) do
    %{state | kill_ring: [text | Enum.take(state.kill_ring, 19)]}
  end

  defp insert_picked_file(state, file) do
    rendered =
      if String.match?(file, ~r/[\s'"\\$|&;<>()\[\]{}*?~`#]/),
        do: Alchemsh.Quote.sh(file),
        else: file

    {left, _right} = split(state)
    sep = if left != "" and not String.ends_with?(left, [" ", "\t", "\n", "=", "/", "\""]), do: " ", else: ""
    handle(state, {:insert, sep <> rendered})
  end

  defp insert_last_arg(state) do
    size = tuple_size(state.history_tuple)

    if size == 0 do
      state
    else
      {base_buf, base_cur, next_idx} =
        case state.last_arg_state do
          {buf, cur, prev_idx} when prev_idx > 0 -> {buf, cur, prev_idx - 1}
          {buf, cur, _} -> {buf, cur, size - 1}
          nil -> {state.buffer, state.cursor, size - 1}
        end

      case find_last_arg_from(state.history_tuple, next_idx) do
        nil ->
          state

        {idx, arg} ->
          state = if state.last_arg_state == nil, do: push_undo(state), else: state
          {left, right} = String.split_at(base_buf, base_cur)
          next_buf = left <> arg <> right

          %{
            state
            | buffer: next_buf,
              cursor: base_cur + String.length(arg),
              last_arg_state: {base_buf, base_cur, idx}
          }
      end
    end
  end

  defp find_last_arg_from(_tuple, idx) when idx < 0, do: nil

  defp find_last_arg_from(tuple, idx) do
    entry = elem(tuple, idx)
    tokens = String.split(String.trim(entry), ~r/\s+/, trim: true)

    case List.last(tokens) do
      nil -> find_last_arg_from(tuple, idx - 1)
      arg -> {idx, arg}
    end
  end

  defp rank_fuzzy(pool, "", limit), do: Enum.take(pool, limit)

  defp rank_fuzzy(pool, query, limit) do
    pool
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, recency_idx} ->
      case fuzzy_score(item, query) do
        nil -> []
        score -> [{score, -recency_idx, item}]
      end
    end)
    |> Enum.sort_by(fn {score, recency, _item} -> {-score, -recency} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 2))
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
