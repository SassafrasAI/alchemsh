defmodule Alchemsh.Executor do
  @moduledoc false

  alias Alchemsh.Expand
  alias Alchemsh.Parser.{Command, ElixirStage, Pipeline, Script, Word}
  alias Alchemsh.Quote
  alias Alchemsh.Result
  alias Alchemsh.Which

  def run(%Script{seqs: seqs, background: background}, ctx, opts \\ []) do
    opts = if background, do: Keyword.put(opts, :mode, :background), else: opts
    prev_psub = Process.put(:alchemsh_proc_sub_files, [])

    try do
      case run_seqs(seqs, ctx, opts, nil) do
        {:ok, %Result{} = result, ctx} ->
          {:shell, result, %{ctx | last_status: result.status, last_result: result}}

        {:ok, nil, ctx} ->
          {:shell, %Result{}, ctx}

        {:ok, value, ctx} ->
          {:elixir, value, %{ctx | last_status: 0}}

        {:error, message, ctx} ->
          {:error, message, %{ctx | last_status: 1}}

        {:exit, code, ctx} ->
          {:exit, code, ctx}
      end
    after
      files = Process.get(:alchemsh_proc_sub_files, [])
      Enum.each(files, &File.rm/1)

      if prev_psub == nil do
        Process.delete(:alchemsh_proc_sub_files)
      else
        Process.put(:alchemsh_proc_sub_files, prev_psub)
      end
    end
  end

  def run_command(command, ctx, opts, input) do
    run_stage(command, ctx, opts, input, seen(opts))
  end

  defp run_seqs([], ctx, _opts, previous), do: {:ok, previous, ctx}

  defp run_seqs([{op, pipeline} | rest], ctx, opts, previous) do
    if run_op?(op, previous) do
      case run_pipeline(pipeline, ctx, opts, nil) do
        {:ok, value, ctx} -> run_seqs(rest, touch(ctx, value), opts, combine(previous, value))
        other -> other
      end
    else
      run_seqs(rest, ctx, opts, previous)
    end
  end

  defp run_op?(:then, _), do: true
  defp run_op?(:and, previous), do: status_of(previous) == 0
  defp run_op?(:or, previous), do: status_of(previous) != 0
  defp run_op?(_, _), do: true

  defp status_of(nil), do: 0
  defp status_of(%Result{status: status}), do: status
  defp status_of(_), do: 0

  defp touch(ctx, %Result{status: status}), do: %{ctx | last_status: status}
  defp touch(ctx, _), do: %{ctx | last_status: 0}

  # Non-streaming commands keep earlier stdout so `echo a && echo b` shows both.
  defp combine(%Result{streamed: false, out: previous}, %Result{streamed: false} = result) do
    %{result | out: (previous || "") <> (result.out || "")}
  end

  defp combine(_previous, value), do: value

  defp run_pipeline(%Pipeline{stages: [stage]}, ctx, opts, input)
       when input in [nil, ""] do
    # Single-stage commands go through run_stage so simple external commands
    # can use the direct execve fast path without spawning /bin/sh.
    run_stage(stage, ctx, opts, input, seen(opts))
  end

  defp run_pipeline(%Pipeline{stages: stages}, ctx, opts, input) do
    mode = Keyword.get(opts, :mode, :foreground)

    if input in [nil, ""] and pure?(stages, ctx, opts) do
      if mode != :capture and Alchemsh.Proc.server_available?() and length(stages) <= 32 do
        run_native_pipeline(stages, ctx, opts)
      else
        run_shell_pipeline(stages, ctx, opts)
      end
    else
      run_stages(stages, ctx, opts, input)
    end
  end

  defp run_shell_pipeline(stages, ctx, opts) do
    case render_pipeline(stages, ctx) do
      {:ok, script, ctx} ->
        script = wrap(script, Keyword.get(opts, :mode, :foreground))
        Alchemsh.Proc.run(script, ctx, Keyword.put(opts, :command, script))

      other ->
        other
    end
  end

  defp run_native_pipeline(stages, ctx, opts) do
    case prepare_native_stages(stages, ctx) do
      {:ok, specs, temps, ctx} ->
        mode = Keyword.get(opts, :mode, :foreground)
        label = Enum.map_join(specs, " | ", fn %{argv: a} -> Enum.join(a, " ") end)

        try do
          case Alchemsh.Proc.run_pipeline(specs, ctx, Keyword.put(opts, :command, label)) do
            :fallback -> run_shell_pipeline(stages, ctx, opts)
            other -> other
          end
        after
          if mode != :background, do: Enum.each(temps, &File.rm/1)
        end

      :fallback ->
        run_shell_pipeline(stages, ctx, opts)

      {:error, _, _} = err ->
        err
    end
  end

  defp prepare_native_stages(stages, ctx) do
    Enum.reduce_while(stages, {:ok, [], [], ctx}, fn stage, {:ok, acc, temps, ctx} ->
      case prepare_native_stage(stage, ctx) do
        {:ok, spec, stage_temps, ctx} ->
          {:cont, {:ok, [spec | acc], temps ++ stage_temps, ctx}}

        :fallback ->
          Enum.each(temps, &File.rm/1)
          {:halt, :fallback}

        {:error, _, _} = err ->
          Enum.each(temps, &File.rm/1)
          {:halt, err}
      end
    end)
    |> case do
      {:ok, specs, temps, ctx} -> {:ok, Enum.reverse(specs), temps, ctx}
      other -> other
    end
  end

  defp prepare_native_stage(%Command{words: words, redirects: redirects, assigns: assigns}, ctx) do
    with {:ok, extra_env, ctx} <- expand_assigns(assigns, ctx),
         {:ok, argv, ctx} <- Expand.expand_words(words, ctx),
         {:ok, redirs, temps, ctx} <- expand_native_redirs(redirects, ctx) do
      case argv do
        [] ->
          Enum.each(temps, &File.rm/1)
          {:error, "empty command", ctx}

        [cmd | _] ->
          lookup_ctx = apply_temp_path(ctx, extra_env)

          case Which.find(cmd, lookup_ctx) do
            nil ->
              Enum.each(temps, &File.rm/1)
              :fallback

            exe ->
              {:ok, %{exe: exe, argv: argv, redirs: redirs, env: extra_env}, temps, ctx}
          end
      end
    end
  end

  defp expand_native_redirs(redirects, ctx) do
    Enum.reduce_while(redirects, {:ok, [], [], ctx}, fn redir, {:ok, acc, temps, ctx} ->
      case expand_native_redir(redir, ctx) do
        {:ok, encoded, maybe_tmp, ctx} ->
          next_temps = if maybe_tmp, do: [maybe_tmp | temps], else: temps
          {:cont, {:ok, [encoded | acc], next_temps, ctx}}

        {:error, _, _} = err ->
          Enum.each(temps, &File.rm/1)
          {:halt, err}
      end
    end)
    |> case do
      {:ok, redirs, temps, ctx} -> {:ok, Enum.reverse(redirs), temps, ctx}
      other -> other
    end
  end

  defp expand_native_redir({:err_to_out, nil}, ctx), do: {:ok, {8, ""}, nil, ctx}
  defp expand_native_redir({:out_to_err, nil}, ctx), do: {:ok, {9, ""}, nil, ctx}

  defp expand_native_redir({:herestring, word}, ctx) do
    case Expand.expand_word(word, ctx) do
      {:ok, values, ctx} ->
        path = Path.join(System.tmp_dir!(), "alchemsh-hs-#{System.unique_integer([:positive])}")
        File.write!(path, Enum.join(values, " ") <> "\n")
        {:ok, {1, path}, path, ctx}

      {:error, _, _} = err ->
        err
    end
  end

  defp expand_native_redir({:heredoc, {body, quoted}}, ctx) do
    case expand_heredoc_body(body, quoted, ctx) do
      {:ok, text, ctx} ->
        path = Path.join(System.tmp_dir!(), "alchemsh-hd-#{System.unique_integer([:positive])}")
        File.write!(path, text)
        {:ok, {1, path}, path, ctx}

      {:error, _, _} = err ->
        err
    end
  end

  defp expand_native_redir({kind, word}, ctx) do
    case Expand.expand_word(word, ctx) do
      {:ok, [target], ctx} ->
        path = Which.expand_path(target, ctx)
        {:ok, {redir_code(kind), path}, nil, ctx}

      {:ok, [], ctx} ->
        {:error, "missing redirect target", ctx}

      {:ok, _many, ctx} ->
        {:error, "ambiguous redirect", ctx}

      {:error, _, _} = err ->
        err
    end
  end

  defp redir_code(:in), do: 1
  defp redir_code(:out), do: 2
  defp redir_code(:append), do: 3
  defp redir_code(:err), do: 4
  defp redir_code(:err_append), do: 5
  defp redir_code(:all), do: 6
  defp redir_code(:all_append), do: 7

  defp pure?(stages, ctx, opts) do
    Enum.all?(stages, &external_stage?(&1, ctx, opts))
  end

  defp external_stage?(%Command{words: [%Word{parts: [{:raw, name}]} | _]}, ctx, opts) do
    plain = not String.contains?(name, ["$", "@", "#", "*", "?", "["])

    plain and not Which.builtin?(name) and
      not (Keyword.get(opts, :aliases, true) and Map.has_key?(ctx.aliases, name))
  end

  defp external_stage?(_, _, _), do: false

  defp run_stages([stage], ctx, opts, input) do
    run_stage(stage, ctx, opts, input, seen(opts))
  end

  defp run_stages([%Command{redirects: [], assigns: assigns} = cmd, %ElixirStage{source: source} = next_stage | rest], ctx, opts, input)
       when input in [nil, ""] do
    if Regex.match?(~r/\bstream\b/, source) and streamable_command?(cmd, ctx, opts) do
      run_stream_stage(cmd, assigns, next_stage, rest, ctx, opts)
    else
      run_eager_stage(cmd, [next_stage | rest], ctx, opts, input)
    end
  end

  defp run_stages([stage | rest], ctx, opts, input) do
    run_eager_stage(stage, rest, ctx, opts, input)
  end

  defp run_eager_stage(stage, rest, ctx, opts, input) do
    capture = Keyword.put(opts, :mode, :capture)

    case run_stage(stage, ctx, capture, input, seen(opts)) do
      {:ok, %Result{status: 0} = result, ctx} ->
        run_stages(rest, ctx, opts, result.out || "")

      {:ok, %Result{} = result, ctx} ->
        {:ok, result, %{ctx | last_status: result.status}}

      {:ok, value, ctx} ->
        run_stages(rest, ctx, opts, value)

      other ->
        other
    end
  end

  defp streamable_command?(%Command{words: [%Word{parts: [{:raw, name}]} | _]}, ctx, opts) do
    external_stage?(%Command{words: [%Word{parts: [{:raw, name}]}]}, ctx, opts) and
      Which.find(name, ctx) != nil
  end

  defp streamable_command?(_, _, _), do: false

  defp run_stream_stage(cmd, assigns, %ElixirStage{source: source}, rest, ctx, opts) do
    with {:ok, extra_env, ctx} <- expand_assigns(assigns, ctx),
         {:ok, [prog | _] = argv, ctx} <- Expand.expand_words(cmd.words, ctx) do
      lookup_ctx = apply_temp_path(ctx, extra_env)

      case Which.find(prog, lookup_ctx) do
        nil ->
          run_eager_stage(cmd, [%ElixirStage{source: source} | rest], ctx, opts, nil)

        exe ->
          stream = Alchemsh.Stream.lines(exe, argv, ctx, extra_env)
          {ctx, added} = add_stream_bind(ctx, stream)

          case Alchemsh.Evaluator.eval(source, ctx, nested: true) do
            {:ok, value, ctx} ->
              ctx = drop_added(ctx, added)
              value = apply_fun(value, stream)
              if rest == [], do: {:ok, value, ctx}, else: run_stages(rest, ctx, opts, value)

            {:error, message, ctx} ->
              {:error, message, drop_added(ctx, added)}
          end
      end
    end
  end

  defp add_stream_bind(ctx, stream) do
    {binding, added} = add_bind(ctx.binding, [], :stream, stream)
    {%{ctx | binding: binding}, added}
  end

  defp run_stage(%ElixirStage{source: source}, ctx, _opts, input, _seen) do
    {ctx, added} = inject(ctx, input)

    case Alchemsh.Evaluator.eval(source, ctx, nested: true) do
      {:ok, value, ctx} ->
        {:ok, apply_fun(value, input), drop_added(ctx, added)}

      {:error, message, ctx} ->
        {:error, message, drop_added(ctx, added)}
    end
  end

  defp run_stage(%Command{words: [], assigns: assigns}, ctx, _opts, _input, _seen) do
    apply_assigns(assigns, ctx)
  end

  defp run_stage(%Command{words: [first | rest]} = command, ctx, opts, input, seen) do
    case Expand.expand_word(first, ctx) do
      {:ok, [], ctx} ->
        {:error, "empty command", ctx}

      {:ok, [name | extra], ctx} ->
        words = extra_words(extra) ++ rest
        dispatch(name, words, command, ctx, opts, input, seen)

      {:error, _, _} = error ->
        error
    end
  end

  defp dispatch(name, words, command, ctx, opts, input, seen) do
    alias_on = Keyword.get(opts, :aliases, true)

    cond do
      MapSet.member?(seen, name) ->
        {:error, "recursive alias: #{name}", ctx}

      alias_on and match?({:fun, _}, Map.get(ctx.aliases, name)) ->
        run_fun(name, words, ctx, opts, input)

      alias_on and match?({:cmd, _}, Map.get(ctx.aliases, name)) ->
        {:cmd, text} = Map.get(ctx.aliases, name)
        run_alias(name, text, words, command, ctx, opts, input, seen)

      Which.builtin?(name) ->
        run_builtin(name, words, command, ctx, opts)

      ctx.config.auto_cd and words == [] and Which.directory?(name, ctx) ->
        Alchemsh.Builtins.dispatch("cd", [name], ctx, opts)

      true ->
        external(%{command | words: [lit_word(name) | words]}, ctx, opts, input)
    end
  end

  defp run_builtin(name, words, command, ctx, opts) do
    case Expand.expand_words(words, ctx) do
      {:ok, args, ctx} ->
        opts = Keyword.put(opts, :redirects, command.redirects)

        case Alchemsh.Builtins.dispatch(name, args, ctx, opts) do
          {:ok, %Result{} = result, ctx} ->
            redirect_result(result, command.redirects, ctx)

          other ->
            other
        end

      {:error, _, _} = error ->
        error
    end
  end

  defp run_fun(name, words, ctx, opts, input) do
    {:fun, fun} = Map.get(ctx.aliases, name)

    case Expand.expand_words(words, ctx) do
      {:ok, args, ctx} ->
        argv = [name | args]

        case call_fun(fun, %{args: args, stdin: input_bytes(input)}, ctx, opts) do
          {:ok, value, ctx} ->
            value_result(value, argv, ctx)

          {:interrupted, ctx} ->
            IO.write(:stderr, "^C\n")
            {:ok, %Result{status: 130, out: "", argv: argv}, %{ctx | last_status: 130}}

          {:error, _, _} = error ->
            error
        end

      {:error, _, _} = error ->
        error
    end
  end

  # Function aliases behave like shell functions: they run against the live
  # session (`Alchemsh.current/0`), and whatever they commit (`put_env/2`,
  # `cd/1`, `alias/2`, ...) persists after they return. Top-level foreground
  # calls on a terminal run under the SIGINT watch so Ctrl-C interrupts them.
  defp call_fun(fun, arg, ctx, opts) do
    interruptible =
      Keyword.get(opts, :mode, :foreground) == :foreground and
        not Keyword.get(opts, :nested, false) and Alchemsh.Proc.tty?()

    with true <- interruptible,
         {:ok, sock} <- Alchemsh.Proc.watch_interrupt() do
      call_fun_watched(fun, arg, ctx, sock)
    else
      _ -> call_fun_direct(fun, arg, ctx)
    end
  end

  defp call_fun_direct(fun, arg, ctx) do
    Alchemsh.commit(ctx)
    value = fun.(arg)
    {:ok, value, Alchemsh.current()}
  rescue
    error -> {:error, Exception.message(error), ctx}
  end

  defp call_fun_watched(fun, arg, ctx, sock) do
    parent = self()
    tag = make_ref()
    {pid, mon} = spawn_monitor(fn -> send(parent, {tag, call_fun_direct(fun, arg, ctx)}) end)

    try do
      receive do
        {^tag, result} ->
          Process.demonitor(mon, [:flush])
          result

        {:DOWN, ^mon, :process, ^pid, reason} ->
          {:error, "alias crashed: #{inspect(reason)}", ctx}

        {:tcp, ^sock, <<1::32-big-signed>>} ->
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^mon, :process, ^pid, _} -> :ok
          after
            200 -> :ok
          end

          {:interrupted, ctx}
      end
    after
      Alchemsh.Proc.unwatch_interrupt(sock)
    end
  end

  defp run_alias(name, text, words, command, ctx, opts, input, seen) do
    case Expand.expand_words(words, ctx) do
      {:ok, args, ctx} ->
        suffix = Enum.map_join(args, " ", &Quote.sh/1)
        source = String.trim(text <> " " <> suffix)
        opts = Keyword.put(opts, :alias_seen, MapSet.put(seen, name))

        case Alchemsh.Parser.parse(source) do
          {:ok, %Script{seqs: [{_op, pipeline}]}} ->
            stages = attach_alias_redirects(pipeline.stages, command.redirects)
            run_stages(stages, ctx, opts, input)

          {:ok, %Script{seqs: seqs}} ->
            run_seqs(seqs, ctx, opts, nil)

          {:error, message} ->
            {:error, message, ctx}

          {:incomplete, _} ->
            {:error, "incomplete alias: #{name}", ctx}
        end

      {:error, _, _} = error ->
        error
    end
  end

  defp attach_alias_redirects([%Command{} = command | rest], redirects) do
    [%{command | redirects: command.redirects ++ redirects} | rest]
  end

  defp attach_alias_redirects(stages, _redirects), do: stages

  defp external(%Command{redirects: [], assigns: assigns, words: words}, ctx, opts, input)
       when input in [nil, ""] do
    with {:ok, extra_env, ctx} <- expand_assigns(assigns, ctx),
         {:ok, argv, ctx} <- Expand.expand_words(words, ctx) do
      case argv do
        [] ->
          {:error, "empty command", ctx}

        [cmd | _] ->
          lookup_ctx = apply_temp_path(ctx, extra_env)

          case Which.find(cmd, lookup_ctx) do
            nil ->
              # Fall back to /bin/sh using already-expanded args to avoid double-expanding.
              lit_cmd = %Command{
                words: Enum.map(argv, &lit_word/1),
                redirects: [],
                assigns: Enum.map(extra_env, fn {k, v} -> {k, lit_word(v)} end)
              }

              case external_via_shell(lit_cmd, ctx, opts, input) do
                {:ok, %Result{status: 127} = res, next_ctx} ->
                  next_ctx = handle_not_found(cmd, next_ctx, opts)
                  {:ok, res, next_ctx}

                other ->
                  other
              end

            executable ->
              Alchemsh.Proc.run_direct(
                executable,
                argv,
                ctx,
                opts |> Keyword.put(:env, extra_env) |> Keyword.put(:command, Enum.join(argv, " "))
              )
          end
      end
    end
  end

  defp external(command, ctx, opts, input) do
    mode = Keyword.get(opts, :mode, :foreground)

    if input in [nil, ""] and mode != :capture and Alchemsh.Proc.server_available?() do
      run_native_pipeline([command], ctx, opts)
    else
      external_via_shell(command, ctx, opts, input)
    end
  end

  defp external_via_shell(command, ctx, opts, input) do
    mode = Keyword.get(opts, :mode, :foreground)

    case extract_herestring(command, ctx) do
      {:ok, command, hs_input, ctx} ->
        effective_input = hs_input || input
        {command, temp} = attach_stdin(command, effective_input)

        try do
          case render_command(command, ctx) do
            {:ok, script, ctx} ->
              script = wrap(script, mode)
              Alchemsh.Proc.run(script, ctx, Keyword.put(opts, :command, script))

            other ->
              other
          end
        after
          if temp && mode != :background, do: File.rm(temp)
        end

      {:error, _, _} = err ->
        err
    end
  end

  defp extract_herestring(%Command{redirects: redirects} = command, ctx) do
    {inlines, rest} =
      Enum.split_with(redirects, fn
        {:herestring, _} -> true
        {:heredoc, _} -> true
        _ -> false
      end)

    case inlines do
      [] ->
        {:ok, command, nil, ctx}

      _ ->
        case List.last(inlines) do
          {:herestring, word} ->
            case Expand.expand_word(word, ctx) do
              {:ok, values, ctx} ->
                text = Enum.join(values, " ") <> "\n"
                {:ok, %{command | redirects: rest}, text, ctx}

              {:error, _, _} = err ->
                err
            end

          {:heredoc, {body, quoted}} ->
            case expand_heredoc_body(body, quoted, ctx) do
              {:ok, text, ctx} ->
                {:ok, %{command | redirects: rest}, text, ctx}

              {:error, _, _} = err ->
                err
            end
        end
    end
  end

  defp expand_heredoc_body(body, true, ctx), do: {:ok, body, ctx}
  defp expand_heredoc_body(body, false, ctx), do: Expand.expand_dquote(body, ctx)

  defp expand_assigns(assigns, ctx) do
    Enum.reduce_while(assigns, {:ok, [], ctx}, fn {name, word}, {:ok, acc, ctx} ->
      if name =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/ do
        case Expand.expand_word(word, ctx) do
          {:ok, values, ctx} ->
            {:cont, {:ok, [{name, Enum.join(values, " ")} | acc], ctx}}

          other ->
            {:halt, other}
        end
      else
        {:halt, {:error, "bad assignment: #{name}", ctx}}
      end
    end)
    |> case do
      {:ok, pairs, ctx} -> {:ok, Enum.reverse(pairs), ctx}
      other -> other
    end
  end

  defp apply_temp_path(ctx, extra_env) do
    case List.keyfind(extra_env, "PATH", 0) do
      {"PATH", path_str} ->
        %{ctx | env: Map.put(ctx.env, "PATH", Alchemsh.Context.split_path(path_str))}

      nil ->
        ctx
    end
  end

  defp attach_stdin(command, input) when input in [nil, ""], do: {command, nil}

  defp attach_stdin(%Command{redirects: redirects} = command, input) do
    if Enum.any?(redirects, &match?({:in, _}, &1)) do
      {command, nil}
    else
      path = Path.join(System.tmp_dir!(), "alchemsh-stdin-#{System.unique_integer([:positive])}")
      File.write!(path, input_bytes(input))
      {%{command | redirects: [{:in, lit_word(path)} | redirects]}, path}
    end
  end

  defp apply_assigns(assigns, ctx) do
    Enum.reduce_while(assigns, {:ok, ctx}, fn {name, word}, {:ok, ctx} ->
      case Expand.expand_word(word, ctx) do
        {:ok, values, ctx} ->
          {:cont, {:ok, Alchemsh.Context.put_env(ctx, name, Enum.join(values, " "))}}

        {:error, message, ctx} ->
          {:halt, {:error, message, ctx}}
      end
    end)
    |> case do
      {:ok, ctx} -> {:ok, %Result{status: 0, out: ""}, ctx}
      other -> other
    end
  end

  defp render_pipeline(stages, ctx) do
    Enum.reduce_while(stages, {:ok, [], ctx}, fn stage, {:ok, acc, ctx} ->
      case render_command(stage, ctx) do
        {:ok, text, ctx} -> {:cont, {:ok, [text | acc], ctx}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:ok, parts, ctx} -> {:ok, parts |> Enum.reverse() |> Enum.join(" | "), ctx}
      other -> other
    end
  end

  defp render_command(%Command{words: words, redirects: redirects, assigns: assigns}, ctx) do
    with {:ok, prefix, ctx} <- render_assigns(assigns, ctx),
         {:ok, argv, ctx} <- Expand.expand_words(words, ctx),
         {:ok, suffix, ctx} <- render_redirs(redirects, ctx) do
      if argv == [] do
        {:error, "empty command", ctx}
      else
        body = Enum.map_join(argv, " ", &Quote.sh/1)
        {:ok, prefix <> body <> suffix, ctx}
      end
    end
  end

  defp render_assigns(assigns, ctx) do
    Enum.reduce_while(assigns, {:ok, "", ctx}, fn {name, word}, {:ok, acc, ctx} ->
      if name =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/ do
        case Expand.expand_word(word, ctx) do
          {:ok, values, ctx} ->
            piece = name <> "=" <> Quote.sh(Enum.join(values, " ")) <> " "
            {:cont, {:ok, acc <> piece, ctx}}

          other ->
            {:halt, other}
        end
      else
        {:halt, {:error, "bad assignment: #{name}", ctx}}
      end
    end)
  end

  defp render_redirs(redirects, ctx) do
    Enum.reduce_while(redirects, {:ok, "", ctx}, fn redirect, {:ok, acc, ctx} ->
      case redirect_piece(redirect, ctx) do
        {:ok, text, ctx} -> {:cont, {:ok, acc <> text, ctx}}
        other -> {:halt, other}
      end
    end)
  end

  defp redirect_piece({kind, nil}, ctx) when kind in [:err_to_out, :out_to_err] do
    {:ok, redir_text(kind, nil), ctx}
  end

  defp redirect_piece({:heredoc, {body, quoted}}, ctx) do
    case expand_heredoc_body(body, quoted, ctx) do
      {:ok, text, ctx} ->
        path = Path.join(System.tmp_dir!(), "alchemsh-hd-#{System.unique_integer([:positive])}")
        File.write!(path, text)
        {:ok, " < " <> Quote.sh(path), ctx}

      {:error, _, _} = error ->
        error
    end
  end

  defp redirect_piece({:herestring, word}, ctx) do
    case Expand.expand_word(word, ctx) do
      {:ok, values, ctx} ->
        text = Enum.join(values, " ")
        {:ok, " <<< " <> Quote.sh(text), ctx}

      {:error, _, _} = error ->
        error
    end
  end

  defp redirect_piece({kind, word}, ctx) do
    case Expand.expand_word(word, ctx) do
      {:ok, [target], ctx} -> {:ok, redir_text(kind, target), ctx}
      {:ok, [], ctx} -> {:error, "missing redirect target", ctx}
      {:ok, _many, ctx} -> {:error, "ambiguous redirect", ctx}
      {:error, _, _} = error -> error
    end
  end

  defp redir_text(:out, target), do: " > " <> Quote.sh(target)
  defp redir_text(:append, target), do: " >> " <> Quote.sh(target)
  defp redir_text(:err, target), do: " 2> " <> Quote.sh(target)
  defp redir_text(:err_append, target), do: " 2>> " <> Quote.sh(target)
  defp redir_text(:all, target), do: " > " <> Quote.sh(target) <> " 2>&1"
  defp redir_text(:all_append, target), do: " >> " <> Quote.sh(target) <> " 2>&1"
  defp redir_text(:in, target), do: " < " <> Quote.sh(target)
  defp redir_text(:err_to_out, _), do: " 2>&1"
  defp redir_text(:out_to_err, _), do: " >&2"

  defp redirect_result(result, [], ctx), do: {:ok, result, ctx}

  defp redirect_result(result, redirects, ctx) do
    Enum.reduce_while(redirects, {:ok, result, ctx}, fn redirect, {:ok, result, ctx} ->
      case write_redirect(redirect, result, ctx) do
        {:ok, result, ctx} -> {:cont, {:ok, result, ctx}}
        other -> {:halt, other}
      end
    end)
  end

  defp write_redirect({kind, word}, result, ctx)
       when kind in [:out, :append, :all, :all_append] do
    case Expand.expand_word(word, ctx) do
      {:ok, [target], ctx} ->
        path = Which.expand_path(target, ctx)
        data = result.out || ""
        write = if kind in [:append, :all_append], do: [:append], else: []

        case File.write(path, data, write) do
          :ok -> {:ok, %{result | out: ""}, ctx}
          {:error, reason} -> {:error, "#{target}: #{:file.format_error(reason)}", ctx}
        end

      {:ok, _, ctx} ->
        {:error, "ambiguous redirect", ctx}

      {:error, _, _} = error ->
        error
    end
  end

  defp write_redirect(_, result, ctx), do: {:ok, result, ctx}

  defp wrap(body, :capture) do
    "exec 0</dev/null\nset -f\ncommand set -o pipefail 2>/dev/null || true\n" <> body
  end

  defp wrap(body, _mode) do
    "set -f\ncommand set -o pipefail 2>/dev/null || true\n" <> body
  end

  defp inject(ctx, input) do
    lines = lines_of(input)
    {binding, added} = add_bind(ctx.binding, [], :input, input)
    {binding, added} = add_bind(binding, added, :lines, lines)
    {%{ctx | binding: binding}, added}
  end

  defp add_bind(binding, added, name, value) do
    if Keyword.has_key?(binding, name) do
      {binding, added}
    else
      {[{name, value} | binding], [name | added]}
    end
  end

  defp drop_added(ctx, added), do: %{ctx | binding: Keyword.drop(ctx.binding, added)}

  defp apply_fun(fun, input) when is_function(fun, 1), do: fun.(input)
  defp apply_fun(fun, input) when is_function(fun, 2), do: fun.(input, lines_of(input))
  defp apply_fun(value, _input), do: value

  defp lines_of(%Result{} = result), do: Result.lines(result)

  defp lines_of(text) when is_binary(text) do
    text |> String.split("\n") |> drop_blank()
  end

  defp lines_of(list) when is_list(list), do: list
  defp lines_of(_), do: []

  defp drop_blank(lines) do
    case List.last(lines) do
      "" -> Enum.drop(lines, -1)
      _ -> lines
    end
  end

  defp input_bytes(nil), do: ""
  defp input_bytes(%Result{out: out}), do: out || ""
  defp input_bytes(text) when is_binary(text), do: text

  defp input_bytes(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: Enum.join(list, "\n"), else: inspect(list)
  end

  defp input_bytes(other), do: inspect(other)

  defp value_result(%Result{} = result, _argv, ctx), do: {:ok, result, ctx}

  defp value_result(text, argv, ctx) when is_binary(text),
    do: {:ok, %Result{out: text, argv: argv}, ctx}

  defp value_result(nil, argv, ctx), do: {:ok, %Result{out: "", argv: argv}, ctx}

  defp value_result(other, argv, ctx) do
    {:ok, %Result{out: inspect(other) <> "\n", argv: argv}, ctx}
  end

  defp handle_not_found(cmd, ctx, opts) do
    unless Keyword.get(opts, :mode) == :capture do
      hint = Alchemsh.Suggest.format_hint(cmd, ctx)
      if hint != "", do: IO.puts(:stderr, "alchemsh: #{cmd}: command not found#{hint}")
    end

    funs = Map.get(ctx.hooks || %{}, :not_found, [])

    Enum.reduce(funs, ctx, fn fun, acc ->
      try do
        case fun.(cmd, acc) do
          %Alchemsh.Context{} = next -> next
          _ -> acc
        end
      rescue
        _ -> acc
      end
    end)
  end

  defp extra_words(values), do: Enum.map(values, &lit_word/1)
  defp lit_word(text), do: %Word{parts: [{:lit, text}]}
  defp seen(opts), do: Keyword.get(opts, :alias_seen, MapSet.new())
end
