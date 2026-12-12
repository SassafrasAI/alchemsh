defmodule Alchemsh.Prompt do
  @moduledoc false

  def info(ctx) do
    user = Alchemsh.Context.get_env(ctx, "USER") || "user"
    host = hostname()
    cwd = pretty_cwd(ctx)
    branch = git_branch(ctx.cwd)
    status = if ctx.last_status == 0, do: "", else: " [#{ctx.last_status}]"
    git = if branch, do: " (#{branch})", else: ""
    "#{user}@#{host} #{cwd}#{git}#{status}"
  end

  def mark(_ctx \\ nil), do: "> "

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
