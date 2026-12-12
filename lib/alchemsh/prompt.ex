defmodule Alchemsh.Prompt do
  @moduledoc false

  @git_status_timeout_ms 60

  def info(%{prompt_fn: fun} = ctx) when is_function(fun, 1) do
    to_string(fun.(ctx))
  rescue
    _ -> default_info(ctx)
  end

  def info(ctx), do: default_info(ctx)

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
