defmodule Alchemsh.Prompt do
  @moduledoc """
  Prompt rendering with automatic Starship support and a built-in fallback.

  When `starship` is installed and `config.starship` is `:auto` (default) or
  `true`, `alchemsh` delegates prompt rendering to `starship prompt` with
  `STARSHIP_SHELL=ion` (clean raw ANSI without bash/zsh escape wrappers) and
  passes exit status, command duration, job count, terminal width, path, and
  Vi keymap. Disable via `set starship off`, `Alchemsh.config(starship: false)`,
  or `ALCHEMSH_STARSHIP=0`.
  """

  @git_status_timeout_ms 60
  @starship_timeout_ms 500
  @ansi_re ~r/\e\[[0-9;?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)/

  @doc """
  Render the prompt for `ctx`. Returns:
    `%{header: binary | nil, prompt: binary, rprompt: binary, continuation: binary, styled: boolean}`
  """
  def render(ctx, opts \\ []) do
    rendered =
      if starship_enabled?(ctx) do
        case render_starship(ctx, opts) do
          {:ok, r} -> r
          :error -> render_builtin(ctx)
        end
      else
        render_builtin(ctx)
      end

    Map.put(rendered, :rprompt, rprompt(ctx))
  end

  @doc """
  Render an optional right-aligned prompt segment (duration / status or custom
  `ctx.rprompt_fn`).
  """
  def rprompt(%{rprompt_fn: fun} = ctx) when is_function(fun, 1) do
    to_string(fun.(ctx))
  rescue
    _ -> ""
  end

  def rprompt(ctx) do
    if Map.get(ctx.config, :rprompt, true) and not starship_enabled?(ctx) do
      parts = []

      parts =
        if (ctx.last_duration_ms || 0) >= 500 do
          [format_rprompt_duration(ctx.last_duration_ms) | parts]
        else
          parts
        end

      parts =
        if (ctx.last_status || 0) != 0 do
          ["exit #{ctx.last_status}" | parts]
        else
          parts
        end

      case parts do
        [] ->
          ""

        items ->
          text = Enum.join(items, " | ")

          if Alchemsh.Proc.stdout_tty?() do
            IO.ANSI.faint() <> text <> IO.ANSI.reset()
          else
            text
          end
      end
    else
      ""
    end
  end

  @doc "True when OSC 7 / OSC 133 / OSC 0 shell integration should be emitted."
  def shell_integration_enabled?(ctx) do
    setting = Map.get(ctx.config, :shell_integration, true)
    term = Alchemsh.Context.get_env(ctx, "TERM") || System.get_env("TERM")
    setting != false and term != "dumb" and Alchemsh.Proc.stdout_tty?()
  end

  @doc "OSC 7 working directory notification (`file://host/path`)."
  def osc7(cwd) when is_binary(cwd) do
    host =
      case :inet.gethostname() do
        {:ok, name} -> List.to_string(name)
        _ -> "localhost"
      end

    "\e]7;file://" <> host <> URI.encode(cwd, &(&1 == ?/ or URI.char_unreserved?(&1))) <> "\e\\"
  end

  @doc "OSC 133 FinalTerm semantic prompt markers (:prompt_start, :input_start, :cmd_start)."
  def osc133(:prompt_start), do: "\e]133;A\e\\"
  def osc133(:input_start), do: "\e]133;B\e\\"
  def osc133(:cmd_start), do: "\e]133;C\e\\"

  @doc "OSC 133;D;<exit_code> command completion marker."
  def osc133_done(status) when is_integer(status), do: "\e]133;D;#{status}\e\\"
  def osc133_done(_), do: "\e]133;D;0\e\\"

  @doc "OSC 0 terminal window/tab title."
  def osc0(title) when is_binary(title) do
    clean = title |> String.replace(~r/[\x00-\x1f\x7f]/, " ") |> String.slice(0, 80)
    "\e]0;" <> clean <> "\a"
  end

  defp format_rprompt_duration(ms) when ms >= 60_000 do
    mins = div(ms, 60_000)
    secs = rem(ms, 60_000) / 1000.0
    "#{mins}m#{Float.round(secs, 1)}s"
  end

  defp format_rprompt_duration(ms) when ms >= 1000 do
    "#{Float.round(ms / 1000.0, 1)}s"
  end

  defp format_rprompt_duration(ms), do: "#{ms}ms"

  def starship_enabled?(ctx) do
    setting = Map.get(ctx.config, :starship, :auto)
    env_override = Alchemsh.Context.get_env(ctx, "ALCHEMSH_STARSHIP") || System.get_env("ALCHEMSH_STARSHIP")
    term = Alchemsh.Context.get_env(ctx, "TERM") || System.get_env("TERM")

    cond do
      ctx.prompt_fn != nil -> false
      setting == false -> false
      env_override in ["0", "false", "off"] -> false
      term == "dumb" -> false
      not Alchemsh.Proc.stdout_tty?() -> false
      setting in [true, :auto] -> Alchemsh.Which.find("starship", ctx) != nil
      true -> false
    end
  end

  def info(%{prompt_fn: fun} = ctx) when is_function(fun, 1) do
    to_string(fun.(ctx))
  rescue
    _ -> default_info(ctx)
  end

  def info(ctx), do: default_info(ctx)

  def mark(_ctx \\ nil), do: "> "

  def styled_mark(prompt, mode) do
    if Alchemsh.Proc.stdout_tty?() do
      case mode do
        :shell -> IO.ANSI.green() <> prompt <> IO.ANSI.reset()
        :elixir -> IO.ANSI.cyan() <> prompt <> IO.ANSI.reset()
        _ -> prompt
      end
    else
      prompt
    end
  end

  @doc "Remove ANSI CSI and OSC escape sequences from `text`."
  def strip_ansi(text) when is_binary(text) do
    Regex.replace(@ansi_re, text, "")
  end

  @doc "Compute approximate visible terminal column width of `text`."
  def visible_width(text) when is_binary(text) do
    text
    |> strip_ansi()
    |> String.graphemes()
    |> Enum.reduce(0, fn g, acc -> acc + grapheme_width(g) end)
  end

  @doc false
  def split_starship_output(output) when is_binary(output) do
    # Split on the last newline: earlier lines print above the editor; the final
    # line is the live prompt managed by Reader.
    case :binary.matches(output, "\n") do
      [] ->
        {nil, output}

      matches ->
        {pos, 1} = List.last(matches)
        header = binary_part(output, 0, pos)
        prompt = binary_part(output, pos + 1, byte_size(output) - pos - 1)
        {header, prompt}
    end
  end

  defp render_builtin(ctx) do
    %{
      header: info(ctx),
      prompt: mark(ctx),
      continuation: "... ",
      styled: false
    }
  end

  defp render_starship(ctx, opts) do
    case Alchemsh.Which.find("starship", ctx) do
      nil ->
        :error

      exe ->
        cols = Keyword.get_lazy(opts, :cols, fn -> elem(Alchemsh.Proc.winsize(), 1) end)
        keymap = Keyword.get(opts, :keymap, "viins")
        cwd = ctx.cwd || File.cwd!()

        args = [
          "prompt",
          "--status=#{ctx.last_status || 0}",
          "--cmd-duration=#{ctx.last_duration_ms || 0}",
          "--jobs=#{length(ctx.jobs)}",
          "--terminal-width=#{cols}",
          "--path=#{cwd}",
          "--logical-path=#{cwd}",
          "--keymap=#{keymap}"
        ]

        env =
          Alchemsh.Context.export_env(ctx)
          |> Map.new()
          |> Map.put("STARSHIP_SHELL", "ion")
          |> Map.put("PWD", cwd)
          |> Map.to_list()

        case run_starship_cmd(exe, args, cwd, env) do
          {:ok, out} when out != "" ->
            {header, prompt} = split_starship_output(out)
            cont = starship_continuation(exe, cwd, env)
            {:ok, %{header: header, prompt: prompt, continuation: cont, styled: true}}

          _ ->
            :error
        end
    end
  end

  defp starship_continuation(exe, cwd, env) do
    case Process.get(:alchemsh_starship_cont) do
      cont when is_binary(cont) ->
        cont

      _ ->
        cont =
          case run_starship_cmd(exe, ["prompt", "--continuation"], cwd, env) do
            {:ok, out} when out != "" -> out
            _ -> "... "
          end

        Process.put(:alchemsh_starship_cont, cont)
        cont
    end
  end

  defp run_starship_cmd(exe, args, cwd, env) do
    task =
      Task.async(fn ->
        try do
          case System.cmd(exe, args, cd: cwd, env: env, stderr_to_stdout: false) do
            {out, 0} -> {:ok, out}
            _ -> :error
          end
        rescue
          _ -> :error
        end
      end)

    case Task.yield(task, @starship_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, out}} -> {:ok, out}
      _ -> :error
    end
  end

  defp grapheme_width(<<cp::utf8, _::binary>>) do
    cond do
      cp < 0x20 -> 0
      # Combining diacritical marks
      cp >= 0x0300 and cp <= 0x036F -> 0
      # Zero-width joiner / variation selectors
      cp in [0x200B, 0x200C, 0x200D, 0xFE0E, 0xFE0F] -> 0
      # Common wide CJK / fullwidth / emoji ranges
      (cp >= 0x1100 and cp <= 0x115F) or
          (cp >= 0x2E80 and cp <= 0x9FFF) or
          (cp >= 0xAC00 and cp <= 0xD7A3) or
          (cp >= 0xF900 and cp <= 0xFAFF) or
          (cp >= 0xFF01 and cp <= 0xFF60) or
          (cp >= 0x1F300 and cp <= 0x1FAFF) ->
        2

      true ->
        1
    end
  end

  defp grapheme_width(_), do: 1

  defp default_info(ctx) do
    user = Alchemsh.Context.get_env(ctx, "USER") || "user"
    host = hostname()
    cwd = pretty_cwd(ctx)
    git = format_git(ctx)
    jobs = if ctx.jobs == [], do: "", else: " jobs:#{length(ctx.jobs)}"
    dur = format_duration(ctx.last_duration_ms)
    status = if ctx.last_status == 0, do: "", else: " [#{ctx.last_status}]"

    if Alchemsh.Proc.stdout_tty?() do
      IO.ANSI.cyan() <>
        "#{user}@#{host}" <>
        IO.ANSI.reset() <>
        " " <>
        IO.ANSI.blue() <>
        cwd <>
        IO.ANSI.reset() <>
        if(git != "", do: IO.ANSI.magenta() <> git <> IO.ANSI.reset(), else: "") <>
        if(jobs != "", do: IO.ANSI.yellow() <> jobs <> IO.ANSI.reset(), else: "") <>
        if(dur != "", do: IO.ANSI.faint() <> dur <> IO.ANSI.reset(), else: "") <>
        if(status != "", do: IO.ANSI.red() <> status <> IO.ANSI.reset(), else: "")
    else
      "#{user}@#{host} #{cwd}#{git}#{jobs}#{dur}#{status}"
    end
  end

  defp format_duration(ms) when is_integer(ms) and ms >= 1_000 do
    secs = ms / 1_000
    " #{:erlang.float_to_binary(secs, decimals: 1)}s"
  end

  defp format_duration(_), do: ""

  defp format_git(ctx) do
    case git_branch(ctx.cwd) do
      nil ->
        ""

      branch ->
        dirty =
          if Map.get(ctx.config, :git_dirty, true) and Alchemsh.Proc.stdout_tty?() do
            if git_dirty?(ctx.cwd), do: "*", else: ""
          else
            ""
          end

        " (#{branch}#{dirty})"
    end
  end

  defp git_dirty?(cwd) do
    task =
      Task.async(fn ->
        case System.cmd("git", ["status", "--porcelain", "--untracked-files=no"],
               cd: cwd,
               stderr_to_stdout: true
             ) do
          {out, 0} -> out != ""
          _ -> false
        end
      end)

    case Task.yield(task, @git_status_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> false
    end
  rescue
    _ -> false
  end

  defp hostname do
    case Process.get(:alchemsh_hostname) do
      host when is_binary(host) ->
        host

      _ ->
        host =
          try do
            {:ok, h} = :inet.gethostname()
            List.to_string(h)
          rescue
            _ -> "localhost"
          end

        Process.put(:alchemsh_hostname, host)
        host
    end
  end

  defp pretty_cwd(ctx) do
    cwd = ctx.cwd || "/"
    home = Alchemsh.Which.home(ctx)

    cond do
      cwd == home -> "~"
      String.starts_with?(cwd, home <> "/") -> "~/" <> String.trim_leading(cwd, home <> "/")
      true -> cwd
    end
  end

  def git_branch(nil), do: nil

  def git_branch(cwd) do
    case find_git(cwd) do
      nil -> nil
      git -> read_head(git)
    end
  end

  defp find_git(dir) do
    git = Path.join(dir, ".git")

    cond do
      File.dir?(git) or File.regular?(git) -> git
      dir == "/" or dir == "." -> nil
      true -> find_git(Path.dirname(dir))
    end
  end

  defp read_head(git) do
    head =
      cond do
        File.dir?(git) ->
          File.read(Path.join(git, "HEAD"))

        File.regular?(git) ->
          case File.read(git) do
            {:ok, "gitdir: " <> rest} ->
              gitdir = Path.expand(String.trim(rest), Path.dirname(git))
              File.read(Path.join(gitdir, "HEAD"))

            other ->
              other
          end

        true ->
          :error
      end

    case head do
      {:ok, "ref: refs/heads/" <> branch} -> String.trim(branch)
      {:ok, sha} -> String.slice(String.trim(sha), 0, 7)
      _ -> nil
    end
  end
end
