defmodule Alchemsh.Reader do
  @moduledoc false

  alias Alchemsh.Complete
  alias Alchemsh.Editor
  alias Alchemsh.Keys
  alias Alchemsh.Proc
  alias Alchemsh.Prompt

  @max_shown_completions 40
  @bracketed_paste_on "\e[?2004h"
  @bracketed_paste_off "\e[?2004l"
  @escape_timeout_ms 40

  def read(prompt, ctx, opts \\ []) do
    if Proc.tty?() and tty_path() do
      raw_read(prompt, ctx, opts)
    else
      if opts[:header] != nil, do: IO.write(opts[:header] <> "\n")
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

  defp raw_read(prompt, ctx, opts) do
    vi = Map.get(ctx.config, :vi_mode, false)
    styled_prompt = Keyword.get(opts, :styled_prompt, false)
    cont_prompt = Keyword.get(opts, :continuation, "... ")
    header = Keyword.get(opts, :header, nil)
    rprompt = Keyword.get(opts, :rprompt, "")
    prompt_osc = Keyword.get(opts, :prompt_osc, "")

    case Proc.open_tty_stream() do
      {:ok, sock, {_rows, cols}} ->
        Process.put(:alchemsh_tty_sock, sock)
        IO.write(@bracketed_paste_on)
        if prompt_osc != "", do: IO.write(prompt_osc)
        if header != nil, do: IO.write(header <> "\n")

        try do
          state =
            Editor.new(ctx.history,
              vi_mode: vi,
              history_meta: ctx.history_meta,
              cwd: ctx.cwd || ""
            )

          view = %{
            rows: 1,
            cursor_row: 0,
            cols: cols,
            pasting: false,
            styled_prompt: styled_prompt,
            continuation: cont_prompt,
            header: header,
            rprompt: rprompt,
            ctrl_x_pending: false,
            source_kind: :sock
          }

          view = redraw(prompt, state, view, ctx)
          stream_loop(sock, prompt, state, ctx, "", view)
        after
          IO.write(@bracketed_paste_off)
          active_sock = Process.delete(:alchemsh_tty_sock) || sock
          Proc.close_tty_stream(active_sock)
        end

      :error ->
        fallback_raw_read(prompt, ctx, vi, styled_prompt, cont_prompt, header, rprompt, prompt_osc)
    end
  end

  defp fallback_raw_read(prompt, ctx, vi, styled_prompt, cont_prompt, header, rprompt, prompt_osc) do
    case stty_save() do
      nil ->
        if header != nil, do: IO.write(header <> "\n")
        cooked(prompt, ctx)

      saved ->
        stty_raw()
        IO.write(@bracketed_paste_on)
        if prompt_osc != "", do: IO.write(prompt_osc)
        if header != nil, do: IO.write(header <> "\n")

        try do
          case open_tty() do
            nil ->
              cooked(prompt, ctx)

            dev ->
              {_rows, cols} = Proc.winsize()
              state =
                Editor.new(ctx.history,
                  vi_mode: vi,
                  history_meta: ctx.history_meta,
                  cwd: ctx.cwd || ""
                )

              view = %{
                rows: 1,
                cursor_row: 0,
                cols: cols,
                pasting: false,
                styled_prompt: styled_prompt,
                continuation: cont_prompt,
                header: header,
                rprompt: rprompt,
                ctrl_x_pending: false,
                source_kind: :file
              }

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
    timeout = if pending == "\e", do: @escape_timeout_ms, else: :infinity

    case :gen_tcp.recv(sock, 0, timeout) do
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

      {:error, :timeout} when pending == "\e" ->
        apply_actions([:escape], {:sock, sock}, prompt, state, ctx, "", view)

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

    header_out =
      cond do
        view.header == nil -> ""
        view.header == "" -> ""
        true -> String.trim_leading(view.header, "\n") <> "\n"
      end

    IO.write(["\e[2J\e[H", header_out])
    view = %{view | rows: 1, cursor_row: 0, cols: cols}
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:interrupt | _rest], _source, _prompt, _state, ctx, _pending, _view) do
    IO.write("\e[J^C\n")
    {:interrupt, ctx}
  end

  defp apply_actions([:dir_picker | rest], source, prompt, state, ctx, pending, view) do
    dirs = build_dir_pool(ctx)
    state = Editor.open_dir_picker(state, dirs)
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:file_picker | rest], source, prompt, state, ctx, pending, view) do
    files = build_file_pool(ctx)
    state = Editor.open_file_picker(state, files)
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:ctrl_x | rest], source, prompt, state, ctx, pending, view) do
    apply_actions(rest, source, prompt, state, ctx, pending, %{view | ctrl_x_pending: true})
  end

  defp apply_actions([action | rest], source, prompt, state, ctx, pending, %{ctrl_x_pending: true} = view) do
    view = %{view | ctrl_x_pending: false}
    {spec, rest} = chord_spec(action, rest)
    chord = if spec, do: "ctrl-x " <> spec, else: nil

    cond do
      chord != nil and Map.has_key?(ctx.keybindings || %{}, chord) ->
        run_user_binding(Map.fetch!(ctx.keybindings, chord), rest, source, prompt, state, ctx, pending, view)

      action == :end ->
        apply_actions([:edit_external | rest], source, prompt, state, ctx, pending, view)

      true ->
        apply_actions(rest, source, prompt, state, ctx, pending, view)
    end
  end

  defp apply_actions([:edit_external | rest], source, prompt, state, ctx, pending, view) do
    {edited, new_source} = edit_in_external_editor(state.buffer, source, ctx)
    state = %{state | buffer: edited, cursor: String.length(edited), search: nil, menu: nil}
    apply_actions(rest, new_source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:tab | rest], source, prompt, %Editor{menu: menu} = state, ctx, pending, view)
       when not is_nil(menu) do
    state = Editor.handle(state, :tab)
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([:tab | rest], source, prompt, state, ctx, pending, view) do
    state = if state.search, do: %{state | search: nil}, else: state
    replacements = Complete.candidates(state.buffer, state.cursor, ctx)
    {state, _shown} = Editor.complete(state, replacements)
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([{:insert, " "} | rest], source, prompt, state, ctx, pending, %{pasting: false} = view)
       when is_nil(state.search) and is_nil(state.menu) and state.mode == :insert do
    state = maybe_expand_abbrev(state, ctx)
    state = Editor.handle(state, {:insert, " "})
    apply_actions(rest, source, prompt, state, ctx, pending, view)
  end

  defp apply_actions([action | rest], source, prompt, state, ctx, pending, view) do
    spec = if is_nil(state.search) and is_nil(state.menu), do: Keys.action_to_spec(action), else: nil

    case spec && Map.get(ctx.keybindings || %{}, spec) do
      nil ->
        dispatch_editor_action(action, rest, source, prompt, state, ctx, pending, view)

      binding ->
        run_user_binding(binding, rest, source, prompt, state, ctx, pending, view)
    end
  end

  # The key after Ctrl-X may be a plain character (`ctrl-x g`). Typed-ahead
  # characters arrive coalesced into one insert, so only the first one belongs
  # to the chord; the rest is replayed as ordinary input.
  defp chord_spec({:insert, <<ch::utf8, more::binary>>}, rest) do
    rest = if more == "", do: rest, else: [{:insert, more} | rest]
    {String.downcase(<<ch::utf8>>), rest}
  end

  defp chord_spec(action, rest), do: {Keys.action_to_spec(action), rest}

  defp dispatch_editor_action(action, rest, source, prompt, state, ctx, pending, view) do
    state =
      if action == :enter and is_nil(state.search) and is_nil(state.menu),
        do: maybe_expand_abbrev(state, ctx),
        else: state

    case Editor.handle(state, action) do
      {:submit, line} ->
        view = if state.menu, do: redraw(prompt, %{state | menu: nil}, view, ctx), else: view
        maybe_transient_collapse(line, view, ctx)
        {:line, line, ctx}

      {:eof, _} ->
        IO.write("\e[J\n")
        {:eof, ctx}

      state ->
        apply_actions(rest, source, prompt, state, ctx, pending, view)
    end
  end

  defp run_user_binding(binding, rest, source, prompt, state, ctx, pending, view) do
    cond do
      is_atom(binding) ->
        dispatch_editor_action(binding, rest, source, prompt, state, ctx, pending, view)

      is_binary(binding) ->
        maybe_transient_collapse(binding, view, ctx)
        {:line, binding, ctx}

      is_function(binding, 1) ->
        case safe_call_binding(fn -> binding.(state.buffer) end) do
          {:submit, line} when is_binary(line) ->
            maybe_transient_collapse(line, view, ctx)
            {:line, line, ctx}

          new_buf when is_binary(new_buf) ->
            state = %{state | buffer: new_buf, cursor: String.length(new_buf)}
            apply_actions(rest, source, prompt, state, ctx, pending, view)

          _ ->
            apply_actions(rest, source, prompt, state, ctx, pending, view)
        end

      is_function(binding, 2) ->
        case safe_call_binding(fn -> binding.(state.buffer, ctx) end) do
          {:submit, line} when is_binary(line) ->
            maybe_transient_collapse(line, view, ctx)
            {:line, line, ctx}

          {:ok, new_buf, %Alchemsh.Context{} = next_ctx} when is_binary(new_buf) ->
            state = %{state | buffer: new_buf, cursor: String.length(new_buf)}
            apply_actions(rest, source, prompt, state, next_ctx, pending, view)

          new_buf when is_binary(new_buf) ->
            state = %{state | buffer: new_buf, cursor: String.length(new_buf)}
            apply_actions(rest, source, prompt, state, ctx, pending, view)

          _ ->
            apply_actions(rest, source, prompt, state, ctx, pending, view)
        end

      true ->
        apply_actions(rest, source, prompt, state, ctx, pending, view)
    end
  end

  defp safe_call_binding(fun) do
    fun.()
  rescue
    _ -> nil
  end

  defp maybe_transient_collapse(line, view, ctx) do
    if Map.get(ctx.config, :transient_prompt, false) and is_binary(view.header) and
         view.header != "" and Proc.stdout_tty?() do
      header_rows = length(String.split(view.header, "\n"))
      up_total = view.cursor_row + header_rows
      IO.write(["\e[#{up_total}A\r\e[J> ", line, "\n"])
    else
      move_down = view.rows - 1 - view.cursor_row
      if move_down > 0, do: IO.write("\e[#{move_down}B")
      IO.write("\e[J\n")
    end
  end

  defp redraw(prompt, state, view, ctx) do
    cols = max(view.cols, 20)
    eff_prompt = if state.vi_mode and state.mode == :normal, do: "[N] " <> prompt, else: prompt

    {display_prompt, styled_prompt, display_buf, rendered_buf, cursor_pos, ghost} =
      case state.search do
        %{kind: :dir, query: q} ->
          p = "(dir-picker) `#{q}': "
          {p, p, "", "", 0, ""}

        %{kind: :file, query: q} ->
          p = "(file-picker) `#{q}': "
          {p, p, "", "", 0, ""}

        %{kind: :history, query: q, cwd_only: cwd_only, matches: matches} = s ->
          ok_only = Map.get(s, :status_ok_only, false)
          scope = if cwd_only, do: "cwd", else: "all"
          scope = if ok_only, do: scope <> "|ok", else: scope
          tag = if matches == [] and q != "", do: "no match", else: scope
          p = "(history-search [#{tag}]) `#{q}': "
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

          styled_p =
            if view.styled_prompt do
              eff_prompt
            else
              Prompt.styled_mark(eff_prompt, mode)
            end

          {eff_prompt, styled_p, state.buffer, hl, state.cursor, sugg}
      end

    up = if view.cursor_row > 0, do: "\e[#{view.cursor_row}A", else: ""

    osc_b = if is_nil(state.search) and Prompt.shell_integration_enabled?(ctx), do: Prompt.osc133(:input_start), else: ""
    rprompt = if is_nil(state.search) and ghost == "", do: Map.get(view, :rprompt, ""), else: ""

    {rendered_text, buf_rows, cursor_row, cursor_col} =
      layout(
        display_prompt,
        styled_prompt <> osc_b,
        view.continuation,
        display_buf,
        rendered_buf,
        cursor_pos,
        cols,
        ghost,
        rprompt
      )

    {menu_block, menu_rows} =
      cond do
        match?(%{matches: [_ | _]}, state.search) ->
          {list_str, rows} = format_picker(state.search.matches, state.search.selected, cols)
          {"\n" <> list_str, rows}

        match?(%{items: [_ | _]}, state.menu) ->
          {grid, rows} = format_menu(state.menu.items, state.menu.index, cols)
          {"\n" <> grid, rows}

        true ->
          {"", 0}
      end

    total_rows = buf_rows + menu_rows
    last_row = total_rows - 1
    up_from_end = last_row - cursor_row
    move_up = if up_from_end > 0, do: "\e[#{up_from_end}A", else: ""
    move_right = if cursor_col > 0, do: "\e[#{cursor_col}C", else: ""

    move_to_cursor =
      if cursor_pos >= String.length(display_buf) and up_from_end == 0 and ghost == "" and rprompt == "" do
        ""
      else
        move_up <> "\r" <> move_right
      end

    IO.write([up, "\r\e[J", rendered_text, menu_block, move_to_cursor])

    %{view | rows: total_rows, cursor_row: cursor_row}
  end

  defp layout(plain_prompt, styled_prompt, cont_prompt, plain_buf, styled_buf, cursor_pos, cols, ghost, rprompt) do
    plain_lines = String.split(plain_buf, "\n")
    styled_lines = String.split(styled_buf, "\n")
    last_idx = length(plain_lines) - 1

    {rendered_lines, total_rows, _char_offset, cursor_row, cursor_col} =
      plain_lines
      |> Enum.zip(styled_lines)
      |> Enum.with_index()
      |> Enum.reduce({[], 0, 0, 0, 0}, fn {{p_line, s_line}, idx},
                                          {acc, row_acc, offset, c_row, c_col} ->
        p_styled = if idx == 0, do: styled_prompt, else: cont_prompt
        p_width = if idx == 0, do: Prompt.visible_width(plain_prompt), else: Prompt.visible_width(cont_prompt)
        line_len = String.length(p_line)
        full_len = p_width + line_len
        rows_for_line = div(max(full_len - 1, 0), cols) + 1

        {c_row, c_col} =
          if cursor_pos >= offset and cursor_pos <= offset + line_len do
            abs_col = p_width + (cursor_pos - offset)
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

        rprompt_part =
          if idx == 0 and last_idx == 0 and rprompt != "" and ghost == "" do
            rp_w = Prompt.visible_width(rprompt)
            pad = cols - full_len - rp_w

            if pad >= 2 do
              String.duplicate(" ", pad) <> rprompt
            else
              ""
            end
          else
            ""
          end

        {[p_styled <> s_line <> ghost_part <> rprompt_part | acc], row_acc + rows_for_line,
         offset + line_len + 1, c_row, c_col}
      end)

    rendered = rendered_lines |> Enum.reverse() |> Enum.join("\n")
    {rendered, max(total_rows, 1), cursor_row, cursor_col}
  end

  defp build_file_pool(ctx) do
    cwd = ctx.cwd || File.cwd!()
    walk_files(cwd, cwd, 0, []) |> Enum.reverse()
  end

  @ignored_dirs MapSet.new([".git", "_build", "deps", "node_modules", ".venv", "__pycache__", "target"])
  @max_picked_files 800
  @max_walk_depth 5

  defp walk_files(_root, _dir, depth, acc)
       when depth > @max_walk_depth or length(acc) >= @max_picked_files,
       do: acc

  defp walk_files(root, dir, depth, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while(acc, fn name, acc ->
          if length(acc) >= @max_picked_files do
            {:halt, acc}
          else
            full = Path.join(dir, name)
            rel = Path.relative_to(full, root)

            cond do
              MapSet.member?(@ignored_dirs, name) ->
                {:cont, acc}

              File.dir?(full) ->
                {:cont, walk_files(root, full, depth + 1, acc)}

              true ->
                {:cont, [rel | acc]}
            end
          end
        end)

      _ ->
        acc
    end
  end

  defp edit_in_external_editor(buffer, source, ctx) do
    editor_cmd =
      Alchemsh.Context.get_env(ctx, "VISUAL") ||
        Alchemsh.Context.get_env(ctx, "EDITOR") ||
        System.get_env("VISUAL") ||
        System.get_env("EDITOR") ||
        "vi"

    tmp = Path.join(System.tmp_dir!(), "alchemsh-edit-#{System.unique_integer([:positive])}.exs")
    File.write!(tmp, buffer)

    # Pause raw mode cleanly so the external editor owns /dev/tty
    case source do
      {:sock, sock} ->
        IO.write(@bracketed_paste_off)
        Proc.close_tty_stream(sock)

      _ ->
        :ok
    end

    try do
      parts = String.split(editor_cmd, ~r/\s+/, trim: true)

      case parts do
        [exe | args] ->
          resolved = Alchemsh.Which.find(exe, ctx) || exe
          Proc.run_direct(resolved, [exe | args ++ [tmp]], ctx, mode: :foreground)

        _ ->
          :ok
      end

      edited =
        case File.read(tmp) do
          {:ok, text} -> String.trim_trailing(text, "\n")
          _ -> buffer
        end

      new_source =
        case source do
          {:sock, _} ->
            case Proc.open_tty_stream() do
              {:ok, new_sock, _} ->
                Process.put(:alchemsh_tty_sock, new_sock)
                IO.write(@bracketed_paste_on)
                {:sock, new_sock}

              _ ->
                source
            end

          other ->
            other
        end

      {edited, new_source}
    after
      File.rm(tmp)
    end
  end

  defp build_dir_pool(ctx) do
    frecency = Alchemsh.History.top_dirs(ctx, "")
    cwd = ctx.cwd || File.cwd!()

    subdirs =
      case File.ls(cwd) do
        {:ok, names} ->
          names
          |> Enum.reject(&String.starts_with?(&1, "."))
          |> Enum.map(&Path.join(cwd, &1))
          |> Enum.filter(&File.dir?/1)
          |> Enum.sort()

        _ ->
          []
      end

    Enum.uniq(frecency ++ subdirs)
  end

  defp format_picker(matches, selected, cols) do
    max_w = max(cols - 4, 20)

    rows =
      matches
      |> Enum.with_index()
      |> Enum.map(fn {item, idx} ->
        single = item |> String.replace("\n", " ; ") |> String.slice(0, max_w)

        if idx == selected do
          IO.ANSI.reverse() <> "> " <> single <> IO.ANSI.reset()
        else
          "  " <> single
        end
      end)

    {Enum.join(rows, "\n"), length(rows)}
  end

  defp format_menu(items, selected, cols) do
    total = length(items)

    {shown, extra} =
      if total > @max_shown_completions,
        do: {Enum.take(items, @max_shown_completions), total - @max_shown_completions},
        else: {items, 0}

    max_len = shown |> Enum.map(&String.length/1) |> Enum.max(fn -> 1 end)
    col_width = min(max_len + 2, max(cols, 20))
    per_row = max(div(max(cols, 20), col_width), 1)

    rows_list =
      shown
      |> Enum.with_index()
      |> Enum.chunk_every(per_row)
      |> Enum.map(fn row ->
        row
        |> Enum.map_join("", fn {item, idx} ->
          padded = String.pad_trailing(item, col_width)

          if idx == selected do
            IO.ANSI.reverse() <> item <> IO.ANSI.reset() <> String.duplicate(" ", max(col_width - String.length(item), 0))
          else
            padded
          end
        end)
        |> String.trim_trailing()
      end)

    rows_list = if extra > 0, do: rows_list ++ ["... (#{extra} more)"], else: rows_list
    {Enum.join(rows_list, "\n"), length(rows_list)}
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
