defmodule Alchemsh.Reader do
  @moduledoc false

  alias Alchemsh.Complete
  alias Alchemsh.Editor
  alias Alchemsh.Keys
  alias Alchemsh.Proc
  alias Alchemsh.Prompt

  @max_shown_completions 80
  @bracketed_paste_on "\e[?2004h"
  @bracketed_paste_off "\e[?2004l"

  def read(prompt, ctx) do
    if Proc.tty?() and tty_path() do
      raw_read(prompt, ctx)
    else
      cooked(prompt, ctx)
    end
  end

  defp cooked(prompt, ctx) do
    case IO.gets(prompt) do
      :eof -> {:eof, ctx}
      line when is_binary(line) -> {:line, String.trim_trailing(line, "\n"), ctx}
      _ -> {:eof, ctx}
    end
  end

  defp raw_read(prompt, ctx) do
    case Proc.open_tty_stream() do
      {:ok, sock, {_rows, cols}} ->
        IO.write(@bracketed_paste_on)

        try do
          state = Editor.new(ctx.history)
          view = %{rows: 1, cursor_row: 0, cols: cols, pasting: false}
          view = redraw(prompt, state, view, ctx)
          stream_loop(sock, prompt, state, ctx, "", view)
        after
          IO.write(@bracketed_paste_off)
          Proc.close_tty_stream(sock)
        end

      :error ->
        fallback_raw_read(prompt, ctx)
    end
  end

  defp fallback_raw_read(prompt, ctx) do
    case stty_save() do
      nil ->
        cooked(prompt, ctx)

      saved ->
        stty_raw()
        IO.write(@bracketed_paste_on)

        try do
          case open_tty() do
            nil ->
              cooked(prompt, ctx)

            dev ->
              {_rows, cols} = Proc.winsize()
              state = Editor.new(ctx.history)
              view = %{rows: 1, cursor_row: 0, cols: cols, pasting: false}
              view = redraw(prompt, state, view, ctx)
              result = file_loop(dev, prompt, state, ctx, "", view)
              close_port(dev)
              result
          end
        after
          IO.write(@bracketed_paste_off)
          stty_restore(saved)
        end
    end
  end

  defp stream_loop(sock, prompt, state, ctx, pending, view) do
    case :gen_tcp.recv(sock, 0, :infinity) do
      {:ok, <<1, data::binary>>} ->
        case Keys.decode_all(pending <> data) do
          {[], pending} ->
            stream_loop(sock, prompt, state, ctx, pending, view)

          {actions, pending} ->
            apply_actions(actions, {:sock, sock}, prompt, state, ctx, pending, view)
        end

      {:ok, <<2, _rows::32-big, cols::32-big>>} ->
        view = redraw(prompt, state, %{view | cols: max(cols, 1)}, ctx)
        stream_loop(sock, prompt, state, ctx, pending, view)

      _ ->
        {:eof, ctx}
    end
  end

  # Fallback when running without alchemsh_exec helper.
  defp file_loop(dev, prompt, state, ctx, pending, view) do
    case :file.read(dev, 1) do
      {:ok, data} ->
        case Keys.decode_all(pending <> data) do
          {[], pending} ->
            file_loop(dev, prompt, state, ctx, pending, view)

          {actions, pending} ->
            apply_actions(actions, {:file, dev}, prompt, state, ctx, pending, view)
        end

      _ ->
        {:eof, ctx}
    end
  end

  defp next_loop({:sock, sock}, prompt, state, ctx, pending, view) do
    stream_loop(sock, prompt, state, ctx, pending, view)
  end

  defp next_loop({:file, dev}, prompt, state, ctx, pending, view) do
    file_loop(dev, prompt, state, ctx, pending, view)
  end

  defp apply_actions([], source, prompt, state, ctx, pending, view) do
    view = redraw(prompt, state, view, ctx)
    next_loop(source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:paste_start | rest], source, prompt, state, ctx, pending, view) do
    apply_actions(rest, source, prompt, state, ctx, pending, %{view | pasting: true})
  end

  defp apply_actions([:paste_end | rest], source, prompt, state, ctx, pending, view) do
    apply_actions(rest, source, prompt, state, ctx, pending, %{view | pasting: false})
  end

  defp apply_actions([:enter | rest], source, prompt, state, ctx, pending, %{pasting: true} = view) do
    state = Editor.handle(state, {:insert, "\n"})
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:clear | rest], source, prompt, state, ctx, pending, view) do
    {_rows, cols} = Proc.winsize()
    IO.write(["\e[2J\e[H", Prompt.info(ctx), "\n"])
    view = %{view | rows: 1, cursor_row: 0, cols: cols}
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:interrupt | _rest], _source, _prompt, _state, ctx, _pending, _view) do
    IO.write("^C\n")
    {:interrupt, ctx}
  end

  defp apply_actions([:tab | rest], source, prompt, state, ctx, pending, view) do
    state = if state.search, do: %{state | search: nil}, else: state
    replacements = Complete.candidates(state.buffer, state.cursor, ctx)
    {state, shown} = Editor.complete(state, replacements)

    view =
      if shown != [] do
        IO.write(["\n", format_columns(shown, view.cols), "\n"])
        %{view | rows: 1, cursor_row: 0}
      else
        view
      end

    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([{:insert, " "} | rest], source, prompt, state, ctx, pending, %{pasting: false} = view)
       when is_nil(state.search) do
    state = maybe_expand_abbrev(state, ctx)
    state = Editor.handle(state, {:insert, " "})
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([action | rest], source, prompt, state, ctx, pending, view) do
    state = if action == :enter and is_nil(state.search), do: maybe_expand_abbrev(state, ctx), else: state

    case Editor.handle(state, action) do
      {:submit, line} ->
        move_down = view.rows - 1 - view.cursor_row
        if move_down > 0, do: IO.write("\e[#{move_down}B")
        IO.write("\n")
        {:line, line, ctx}

      {:eof, _} ->
        IO.write("\n")
        {:eof, ctx}

      state ->
        apply_actions(rest, source, prompt, state, ctx, pending, view)
    end
  end

  defp redraw(prompt, state, view, ctx) do
    cols = max(view.cols, 20)

    {display_prompt, styled_prompt, display_buf, rendered_buf, cursor_pos, ghost} =
      case state.search do
        %{query: q, match_idx: idx} ->
          prefix =
            if idx == nil and q != "",
              do: "(failed reverse-i-search)",
              else: "(reverse-i-search)"

          p = "#{prefix}`#{q}': "
          {p, p, state.buffer, state.buffer, String.length(state.buffer), ""}

        nil ->
          {mode, hl} =
            if Map.get(ctx.config, :highlight, true) and Proc.stdout_tty?() do
              Alchemsh.Highlight.highlight(state.buffer, ctx)
            else
              {:empty, state.buffer}
            end

          sugg =
            if Map.get(ctx.config, :autosuggest, true) and Proc.stdout_tty?() do
              Editor.suggestion(state)
            else
              ""
            end

          {prompt, Prompt.styled_mark(prompt, mode), state.buffer, hl, state.cursor, sugg}
      end

    up = if view.cursor_row > 0, do: "\e[#{view.cursor_row}A", else: ""

    {rendered_text, total_rows, cursor_row, cursor_col} =
      layout(display_prompt, styled_prompt, display_buf, rendered_buf, cursor_pos, cols, ghost)

    last_row = total_rows - 1
    up_from_end = last_row - cursor_row
    move_up = if up_from_end > 0, do: "\e[#{up_from_end}A", else: ""
    move_right = if cursor_col > 0, do: "\e[#{cursor_col}C", else: ""

    # When a ghost autosuggestion was drawn after the cursor, reposition back to cursor_col.
    move_to_cursor =
      if cursor_pos >= String.length(display_buf) and up_from_end == 0 and ghost == "" do
        ""
      else
        move_up <> "\r" <> move_right
      end

    IO.write([up, "\r\e[J", rendered_text, move_to_cursor])

    %{view | rows: total_rows, cursor_row: cursor_row}
  end

  # Compute multi-line + wrapped row geometry from plain text while emitting
  # ANSI-highlighted text + truncated faint autosuggestion on the current line.
  defp layout(plain_prompt, styled_prompt, plain_buf, styled_buf, cursor_pos, cols, ghost) do
    plain_lines = String.split(plain_buf, "\n")
    styled_lines = String.split(styled_buf, "\n")
    cont_prompt = "... "
    last_idx = length(plain_lines) - 1

    {rendered_lines, total_rows, _char_offset, cursor_row, cursor_col} =
      plain_lines
      |> Enum.zip(styled_lines)
      |> Enum.with_index()
      |> Enum.reduce({[], 0, 0, 0, 0}, fn {{p_line, s_line}, idx},
                                          {acc, row_acc, offset, c_row, c_col} ->
        p_plain = if idx == 0, do: plain_prompt, else: cont_prompt
        p_styled = if idx == 0, do: styled_prompt, else: cont_prompt
        line_len = String.length(p_line)
        full_len = String.length(p_plain) + line_len
        rows_for_line = div(max(full_len - 1, 0), cols) + 1

        {c_row, c_col} =
          if cursor_pos >= offset and cursor_pos <= offset + line_len do
            abs_col = String.length(p_plain) + (cursor_pos - offset)
            {row_acc + div(abs_col, cols), rem(abs_col, cols)}
          else
            {c_row, c_col}
          end

        ghost_part =
          if idx == last_idx and ghost != "" do
            avail = max(cols - rem(full_len, cols) - 1, 0)

            if avail > 0 do
              IO.ANSI.faint() <> String.slice(ghost, 0, avail) <> IO.ANSI.reset()
            else
              ""
            end
          else
            ""
          end

        {[p_styled <> s_line <> ghost_part | acc], row_acc + rows_for_line,
         offset + line_len + 1, c_row, c_col}
      end)

    rendered = rendered_lines |> Enum.reverse() |> Enum.join("\n")
    {rendered, max(total_rows, 1), cursor_row, cursor_col}
  end

  defp maybe_expand_abbrev(state, %{abbrevs: abbrevs}) when map_size(abbrevs) == 0, do: state

  defp maybe_expand_abbrev(state, %{abbrevs: abbrevs}) do
    if state.cursor == String.length(state.buffer) do
      trimmed = String.trim_leading(state.buffer)

      if not String.contains?(trimmed, [" ", "\t", "\n"]) do
        case Map.fetch(abbrevs, trimmed) do
          {:ok, expansion} ->
            lead_len = String.length(state.buffer) - String.length(trimmed)
            lead = String.slice(state.buffer, 0, lead_len)
            next = lead <> expansion
            %{state | buffer: next, cursor: String.length(next)}

          :error ->
            state
        end
      else
        state
      end
    else
      state
    end
  end

  defp format_columns(items, cols) do
    total = length(items)

    {shown, extra} =
      if total > @max_shown_completions,
        do: {Enum.take(items, @max_shown_completions), total - @max_shown_completions},
        else: {items, 0}

    max_len = shown |> Enum.map(&String.length/1) |> Enum.max(fn -> 1 end)
    col_width = min(max_len + 2, max(cols, 20))
    per_row = max(div(max(cols, 20), col_width), 1)

    grid =
      shown
      |> Enum.chunk_every(per_row)
      |> Enum.map_join("\n", fn row ->
        row
        |> Enum.map_join("", &String.pad_trailing(&1, col_width))
        |> String.trim_trailing()
      end)

    if extra > 0 do
      grid <> "\n... (#{extra} more)"
    else
      grid
    end
  end

  defp stty_save do
    case Proc.termios(5, "") do
      {:ok, saved} when byte_size(saved) > 16 -> {:termios, saved}
      _ -> legacy_stty_save()
    end
  end

  defp stty_raw do
    case Proc.termios(6, "") do
      {:ok, <<0::32-big-signed>>} -> :ok
      _ -> stty(["-echo", "-icanon", "-isig", "min", "1", "time", "0"])
    end
  end

  defp stty_restore({:termios, saved}) do
    Proc.termios(7, saved)
  end

  defp stty_restore(saved) when is_binary(saved) do
    stty([saved])
  end

  defp legacy_stty_save do
    case stty(["-g"]) do
      {:ok, saved} when saved != "" -> saved
      _ -> nil
    end
  end

  defp stty(args) do
    case tty_path() do
      nil ->
        nil

      device ->
        case System.cmd("stty", ["-F", device | args], stderr_to_stdout: true) do
          {out, 0} ->
            {:ok, String.trim(out)}

          _ ->
            case System.cmd("stty", ["-f", device | args], stderr_to_stdout: true) do
              {out, 0} -> {:ok, String.trim(out)}
              _ -> nil
            end
        end
    end
  end

  defp open_tty do
    case :file.open(~c"/dev/tty", [:read, :binary, :raw]) do
      {:ok, dev} -> dev
      _ -> nil
    end
  end

  defp tty_path do
    if File.exists?("/dev/tty"), do: "/dev/tty", else: nil
  end

  defp close_port(dev) do
    :file.close(dev)
  end
end
