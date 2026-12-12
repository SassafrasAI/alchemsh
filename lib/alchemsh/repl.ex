defmodule Alchemsh.REPL do
  @moduledoc false

  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.History
  alias Alchemsh.Prompt
  alias Alchemsh.Reader
  alias Alchemsh.Result

  def start(ctx \\ nil, opts \\ []) do
    Process.flag(:trap_exit, true)
    ctx = ctx || Context.new()
    ctx = History.load(ctx)
    ctx = if Keyword.get(opts, :rc, true), do: load_rc(ctx), else: ctx
    ctx = if Map.get(ctx.config, :auto_venv, false), do: Alchemsh.Foreign.venv_chdir_hook(ctx, nil), else: ctx
    ctx = Alchemsh.AutoEnv.sync(ctx)
    loop(ctx, nil, opts)
  end

  defp loop(ctx, pending, opts) do
    ctx = Alchemsh.Proc.reap(ctx)
    ctx = if pending == nil, do: History.sync(ctx), else: ctx
    ctx = if pending == nil, do: run_hooks(ctx, :precmd, []), else: ctx

    {prompt, read_opts} =
      if pending == nil do
        rendered = Prompt.render(ctx)

        prompt_osc =
          if Prompt.shell_integration_enabled?(ctx) do
            cwd = ctx.cwd || File.cwd!()
            title = "alchemsh: " <> Path.basename(cwd)
            IO.iodata_to_binary([Prompt.osc7(cwd), Prompt.osc0(title), Prompt.osc133(:prompt_start)])
          else
            ""
          end

        {rendered.prompt,
         [
           styled_prompt: rendered.styled,
           continuation: rendered.continuation,
           header: rendered.header,
           rprompt: rendered.rprompt,
           prompt_osc: prompt_osc
         ]}
      else
        cont = Process.get(:alchemsh_starship_cont) || "... "
        {cont, [styled_prompt: Prompt.starship_enabled?(ctx), continuation: cont, header: nil, rprompt: "", prompt_osc: ""]}
      end

    case Reader.read(prompt, ctx, read_opts) do
      {:eof, ctx} ->
        System.halt(ctx.last_status || 0)

      {:interrupt, ctx} ->
        if Prompt.shell_integration_enabled?(ctx), do: IO.write(Prompt.osc133_done(130))
        loop(%{ctx | last_status: 130, last_duration_ms: 0}, nil, opts)

      {:line, line, ctx} ->
        text = if pending, do: pending <> "\n" <> line, else: line
        step(text, ctx, opts, pending)
    end
  end

  defp step(text, ctx, opts, pending) do
    ctx = Alchemsh.commit(ctx)
    t0 = System.monotonic_time(:millisecond)

    if pending == nil and Prompt.shell_integration_enabled?(ctx) do
      IO.write([Prompt.osc0("alchemsh: " <> String.trim(text)), Prompt.osc133(:cmd_start)])
    end

    case Engine.eval(text, ctx, save_history: pending == nil) do
      {:continue, _kind, ctx} ->
        loop(ctx, text, opts)

      {:empty, ctx} ->
        loop(ctx, pending, opts)

      {:error, message, ctx} ->
        dur = System.monotonic_time(:millisecond) - t0
        IO.puts(:stderr, "alchemsh: #{message}")
        if Prompt.shell_integration_enabled?(ctx), do: IO.write(Prompt.osc133_done(1))
        ctx = %{ctx | last_status: 1, last_duration_ms: dur}
        ctx = run_hooks(ctx, :postcmd, [text, 1, dur])
        loop(ctx, nil, opts)

      {:exit, code, _ctx} ->
        System.halt(code)

      {:interrupted, ctx} ->
        dur = System.monotonic_time(:millisecond) - t0
        IO.puts(:stderr, "^C")
        if Prompt.shell_integration_enabled?(ctx), do: IO.write(Prompt.osc133_done(130))
        ctx = %{ctx | last_status: 130, last_duration_ms: dur}
        ctx = run_hooks(ctx, :postcmd, [text, 130, dur])
        loop(ctx, nil, opts)

      {:elixir, value, ctx} ->
        dur = System.monotonic_time(:millisecond) - t0
        unless ctx.last_shown, do: show_elixir(value)
        if Prompt.shell_integration_enabled?(ctx), do: IO.write(Prompt.osc133_done(ctx.last_status || 0))
        ctx = %{ctx | last_duration_ms: dur, last_shown: false}
        ctx = run_hooks(ctx, :postcmd, [text, ctx.last_status, dur])
        loop(ctx, nil, opts)

      {:shell, result, ctx} ->
        dur = System.monotonic_time(:millisecond) - t0
        show_shell(result)
        if Prompt.shell_integration_enabled?(ctx), do: IO.write(Prompt.osc133_done(result.status || 0))
        ctx = %{ctx | last_duration_ms: dur}
        ctx = run_hooks(ctx, :postcmd, [text, result.status, dur])
        loop(ctx, nil, opts)
    end
  end

  defp run_hooks(ctx, event, args) do
    funs = Map.get(ctx.hooks || %{}, event, [])

    Enum.reduce(funs, ctx, fn fun, acc ->
      try do
        case apply(fun, [acc | args]) do
          %Context{} = next -> next
          _ -> acc
        end
      rescue
        _ -> acc
      end
    end)
  end

  def load_rc(ctx) do
    _ = load_personal_lib(ctx)
    ctx = load_init_file(ctx)
    load_plugins(ctx)
  end

  defp load_personal_lib(ctx) do
    dir = Alchemsh.Store.lib_dir(ctx)

    if File.dir?(dir) do
      case Alchemsh.Store.reload(dir: dir) do
        {:ok, _mods} -> :ok
        {:error, msg} -> IO.puts(:stderr, "alchemsh: #{dir}: #{msg}")
      end
    else
      :ok
    end
  end

  def config_dir(ctx) do
    case Alchemsh.Context.get_env(ctx, "XDG_CONFIG_HOME") do
      dir when is_binary(dir) and dir != "" ->
        Path.join(dir, "alchemsh")

      _ ->
        Path.join([Alchemsh.Which.home(ctx), ".config", "alchemsh"])
    end
  end

  defp load_init_file(ctx) do
    xdg_init = Path.join(config_dir(ctx), "init.exs")
    legacy_rc = Path.join(Alchemsh.Which.home(ctx), ".alchemsh.exs")

    cond do
      File.regular?(xdg_init) -> eval_rc_file(xdg_init, ctx)
      File.regular?(legacy_rc) -> eval_rc_file(legacy_rc, ctx)
      true -> ctx
    end
  end

  defp load_plugins(ctx) do
    plugins_dir = Path.join(config_dir(ctx), "plugins")

    case File.ls(plugins_dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".exs"))
        |> Enum.sort()
        |> Enum.reduce(ctx, fn file, acc ->
          eval_rc_file(Path.join(plugins_dir, file), acc)
        end)

      _ ->
        ctx
    end
  end

  defp eval_rc_file(path, ctx) do
    case File.read(path) do
      {:ok, source} ->
        case Alchemsh.Evaluator.eval(source, ctx) do
          {:ok, _value, ctx} ->
            ctx

          {:error, message, ctx} ->
            IO.puts(:stderr, "alchemsh: #{path}: #{message}")
            ctx
        end

      {:error, reason} ->
        IO.puts(:stderr, "alchemsh: #{path}: #{:file.format_error(reason)}")
        ctx
    end
  end

  defp show_elixir(nil), do: :ok

  defp show_elixir(value) do
    text = inspect(value, pretty: true, limit: 50, printable_limit: 80)

    if Alchemsh.Proc.stdout_tty?() do
      IO.puts(IO.ANSI.faint() <> "=> " <> text <> IO.ANSI.reset())
    else
      IO.puts("=> " <> text)
    end
  end

  defp show_shell(%Result{out: out}) when is_binary(out) and out != "", do: IO.write(out)
  defp show_shell(_result), do: :ok
end
