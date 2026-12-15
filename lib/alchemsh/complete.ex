defmodule Alchemsh.Complete do
  @moduledoc """
  Context-aware tab completion for shell commands, flags, subcommands,
  environment variables, paths, and Elixir modules/functions/map keys.
  """

  alias Alchemsh.Context
  alias Alchemsh.Which

  @path_cache_key :alchemsh_complete_path_cache
  @path_cache_ttl_ms 5_000
  @flags_cache_key :alchemsh_complete_flags_cache
  @flags_cache_ttl_ms 60_000

  @git_subcommands ~w(
    add bisect blame branch checkout cherry-pick clean clone commit config diff
    fetch grep init log merge mv pull push rebase remote reset restore revert
    rm show stash status switch tag worktree
  )

  @git_branch_cmds MapSet.new(~w(checkout switch merge rebase branch diff log push pull show cherry-pick))

  @mix_tasks ~w(
    app.start clean compile credo deps.clean deps.compile deps.get deps.update
    dialyzer do docs ecto.create ecto.drop ecto.migrate ecto.reset ecto.rollback
    escript.build escript.install format help hex.info hex.outdated new
    phx.routes phx.server release run test
  )

  def candidates(buffer, cursor, ctx) when is_binary(buffer) and is_integer(cursor) do
    {head, _tail} = String.split_at(buffer, cursor)
    {prefix, token} = split_token(head)

    shell =
      cond do
        String.starts_with?(token, "${") or String.starts_with?(token, "$") ->
          env_vars(token, ctx)

        command_position?(prefix) ->
          commands(token, ctx)

        true ->
          contextual(prefix, token, ctx)
      end

    (shell ++ elixir(head, token, ctx))
    |> Enum.filter(&String.starts_with?(&1, token))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp command_position?(prefix) do
    trimmed = String.trim(prefix)

    trimmed == "" or
      String.ends_with?(trimmed, ["|", "&&", "||", ";", "$("]) or
      trimmed in ["sudo", "command", "which", "type"]
  end

  defp commands(token, ctx) do
    base = Which.builtins() ++ Map.keys(ctx.aliases) ++ Map.keys(ctx.abbrevs)

    names =
      if token == "" do
        base
      else
        base ++ path_names(ctx)
      end

    Enum.filter(names, &String.starts_with?(&1, token))
  end

  defp contextual(prefix, token, ctx) do
    cmd_words = active_command_words(prefix)

    case cmd_words do
      [cmd | args] ->
        cond do
          String.starts_with?(token, "-") ->
            ext = Alchemsh.ExternalComplete.candidates(cmd, args, token, ctx)
            if ext != [], do: ext, else: help_flags(cmd, ctx)

          cmd in ["cd", "pushd"] ->
            files(token, ctx, dirs_only: true)

          cmd == "git" ->
            complete_git(args, token, ctx)

          cmd == "mix" and args == [] ->
            complete_mix(ctx)

          cmd in ["ssh", "scp"] and args == [] ->
            ssh_hosts(ctx) ++ files(token, ctx)

          cmd in ["fg", "bg", "disown"] ->
            Enum.map(ctx.jobs, &"%#{&1.id}")

          cmd == "kill" ->
            Enum.map(ctx.jobs, &"%#{&1.id}") ++ kill_pids(token)

          cmd == "unalias" ->
            Map.keys(ctx.aliases)

          cmd == "unabbr" ->
            Map.keys(ctx.abbrevs)

          cmd == "unbind" ->
            Map.keys(ctx.keybindings || %{})

          cmd == "help" ->
            Alchemsh.Help.topics()

          cmd == "unset" ->
            Map.keys(ctx.env)

          cmd == "z" ->
            Alchemsh.History.top_dirs(ctx, token)

          true ->
            ext = Alchemsh.ExternalComplete.candidates(cmd, args, token, ctx)
            ext ++ files(token, ctx)
        end

      [] ->
        files(token, ctx)
    end
  end

  defp active_command_words(prefix) do
    segment =
      prefix
      |> String.split(~r/(?:\|\||&&|\||;|\$\()/)
      |> List.last()
      |> to_string()
      |> String.trim()

    if segment == "", do: [], else: String.split(segment, ~r/\s+/, trim: true)
  end

  defp complete_git([], _token, _ctx), do: @git_subcommands

  defp complete_git([sub | _], token, ctx) do
    if MapSet.member?(@git_branch_cmds, sub) do
      git_refs(ctx.cwd) ++ files(token, ctx)
    else
      files(token, ctx)
    end
  end

  defp git_refs(nil), do: []

  defp git_refs(cwd) do
    case find_git_dir(cwd) do
      nil ->
        []

      gitdir ->
        heads = list_refs(Path.join(gitdir, "refs/heads"))
        tags = list_refs(Path.join(gitdir, "refs/tags"))
        packed = read_packed_refs(Path.join(gitdir, "packed-refs"))
        Enum.uniq(heads ++ tags ++ packed)
    end
  end

  defp find_git_dir(dir) do
    git = Path.join(dir, ".git")

    cond do
      File.dir?(git) ->
        git

      File.regular?(git) ->
        case File.read(git) do
          {:ok, "gitdir: " <> rest} -> Path.expand(String.trim(rest), dir)
          _ -> nil
        end

      dir == "/" or dir == "." ->
        nil

      true ->
        find_git_dir(Path.dirname(dir))
    end
  end

  defp list_refs(base, prefix \\ "") do
    case File.ls(base) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          full = Path.join(base, name)
          rel = if prefix == "", do: name, else: prefix <> "/" <> name
          if File.dir?(full), do: list_refs(full, rel), else: [rel]
        end)

      _ ->
        []
    end
  end

  defp read_packed_refs(path) do
    case File.read(path) do
      {:ok, text} ->
        text
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case Regex.run(~r/^[0-9a-f]+\s+refs\/(?:heads|tags)\/(.+)$/, line) do
            [_, ref] -> [String.trim(ref)]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp complete_mix(ctx) do
    local =
      Path.wildcard(Path.join(ctx.cwd || ".", "lib/mix/tasks/*.ex"))
      |> Enum.map(fn path ->
        path |> Path.basename(".ex") |> String.replace("_", ".")
      end)

    Enum.uniq(@mix_tasks ++ local)
  end

  defp kill_pids(token) do
    list_pids()
    |> Enum.filter(&(Regex.match?(~r/^\d+$/, &1) and String.starts_with?(&1, token)))
    |> Enum.take(40)
  end

  # Linux exposes /proc; macOS and the BSDs do not, so fall back to POSIX `ps`.
  defp list_pids do
    case File.ls("/proc") do
      {:ok, entries} ->
        entries

      _ ->
        case System.find_executable("ps") do
          nil ->
            []

          ps ->
            case System.cmd(ps, ["-A", "-o", "pid="], stderr_to_stdout: true) do
              {out, 0} -> out |> String.split() |> Enum.map(&String.trim/1)
              _ -> []
            end
        end
    end
  end

  defp ssh_hosts(ctx) do
    ssh_dir = Path.join(Which.home(ctx), ".ssh")

    config_hosts =
      case File.read(Path.join(ssh_dir, "config")) do
        {:ok, text} ->
          text
          |> String.split("\n")
          |> Enum.flat_map(fn line ->
            case Regex.run(~r/^\s*Host\s+(.+)$/i, line) do
              [_, rest] ->
                rest
                |> String.split(~r/\s+/, trim: true)
                |> Enum.reject(&String.contains?(&1, ["*", "?", "!"]))

              _ ->
                []
            end
          end)

        _ ->
          []
      end

    Enum.uniq(config_hosts)
  end

  defp help_flags(cmd, ctx) do
    case Which.find(cmd, ctx) do
      nil ->
        []

      exe ->
        now = System.monotonic_time(:millisecond)
        cache = Process.get(@flags_cache_key, %{})

        case Map.get(cache, exe) do
          {exp, flags} when exp > now ->
            flags

          _ ->
            flags = parse_help_flags(exe)
            Process.put(@flags_cache_key, Map.put(cache, exe, {now + @flags_cache_ttl_ms, flags}))
            flags
        end
    end
  end

  defp parse_help_flags(exe) do
    task =
      Task.async(fn ->
        try do
          {out, _status} = System.cmd(exe, ["--help"], stderr_to_stdout: true)

          Regex.scan(~r/(?:^|[\s,\[])(--[a-zA-Z0-9][a-zA-Z0-9_-]*|-[a-zA-Z])\b/, out)
          |> Enum.map(fn [_, flag] -> flag end)
          |> Enum.uniq()
        rescue
          _ -> []
        end
      end)

    case Task.yield(task, 250) || Task.shutdown(task, :brutal_kill) do
      {:ok, flags} -> flags
      _ -> []
    end
  end

  defp env_vars(token, ctx) do
    {lead, partial, suffix} =
      case token do
        "${" <> rest -> {"${", rest, "}"}
        "$" <> rest -> {"$", rest, ""}
        _ -> {"", token, ""}
      end

    ctx.env
    |> Map.keys()
    |> Enum.filter(&String.starts_with?(&1, partial))
    |> Enum.map(&(lead <> &1 <> suffix))
  end

  defp path_names(ctx) do
    dirs = Context.path(ctx)
    now = System.monotonic_time(:millisecond)

    case Process.get(@path_cache_key) do
      {^dirs, expires_at, cached} when expires_at > now ->
        cached

      _ ->
        names =
          dirs
          |> Enum.flat_map(fn dir ->
            case File.ls(dir) do
              {:ok, list} -> Enum.reject(list, &String.starts_with?(&1, "."))
              _ -> []
            end
          end)
          |> Enum.uniq()

        Process.put(@path_cache_key, {dirs, now + @path_cache_ttl_ms, names})
        names
    end
  end

  defp files(token, ctx, opts \\ []) do
    dirs_only = Keyword.get(opts, :dirs_only, false)

    expanded =
      case token do
        "" -> ctx.cwd
        "~" -> Which.home(ctx)
        other -> Which.expand_path(other, ctx)
      end

    {dir, base, typed_dir} =
      cond do
        token == "" ->
          {ctx.cwd, "", ""}

        String.ends_with?(token, "/") ->
          {expanded, "", token}

        true ->
          {Path.dirname(expanded), Path.basename(expanded), parent_token(token)}
      end

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.starts_with?(&1, base))
        |> Enum.reject(&(base == "" and String.starts_with?(&1, ".")))
        |> Enum.flat_map(fn name ->
          absolute = Path.join(dir, name)
          shown = typed_dir <> name
          is_dir = File.dir?(absolute)

          cond do
            is_dir -> [shown <> "/"]
            dirs_only -> []
            true -> [shown]
          end
        end)

      _ ->
        []
    end
  end

  defp parent_token(token) do
    case Regex.run(~r/^(.*\/)/, token) do
      [_, dir] -> dir
      _ -> ""
    end
  end

  defp elixir(head, token, ctx) do
    case Code.Fragment.cursor_context(head) do
      {:alias, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)
        modules(partial) |> Enum.map(&(lead <> &1))

      {:local_or_var, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)

        ctx.binding
        |> Keyword.keys()
        |> Enum.map(&Atom.to_string/1)
        |> Enum.filter(&String.starts_with?(&1, partial))
        |> Enum.map(&(lead <> &1))

      {:dot, {:alias, mod}, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)
        exports(mod, partial) |> Enum.map(&(lead <> &1))

      {:dot, {:var, var_name}, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)
        map_keys(var_name, partial, ctx) |> Enum.map(&(lead <> &1))

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp map_keys(var_name, partial, ctx) do
    atom = String.to_existing_atom(to_string(var_name))

    case Keyword.fetch(ctx.binding, atom) do
      {:ok, map} when is_map(map) ->
        map
        |> Map.keys()
        |> Enum.filter(&is_atom/1)
        |> Enum.reject(&(&1 == :__struct__))
        |> Enum.map(&Atom.to_string/1)
        |> Enum.filter(&String.starts_with?(&1, partial))

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp token_lead(token, partial) do
    t_len = byte_size(token)
    p_len = byte_size(partial)

    if p_len <= t_len and binary_part(token, t_len - p_len, p_len) == partial do
      binary_part(token, 0, t_len - p_len)
    else
      ""
    end
  end

  defp modules(prefix) do
    :code.all_loaded()
    |> Enum.map(fn {mod, _} -> inspect(mod) end)
    |> Enum.filter(&String.starts_with?(&1, prefix))
  end

  defp exports(mod, prefix) do
    module =
      mod
      |> to_string()
      |> String.split(".")
      |> Module.concat()

    if Code.ensure_loaded?(module) do
      module.__info__(:functions)
      |> Enum.map(fn {name, _arity} -> Atom.to_string(name) end)
      |> Enum.uniq()
      |> Enum.filter(&String.starts_with?(&1, prefix))
    else
      []
    end
  rescue
    _ -> []
  end

  defp split_token(head) do
    case Regex.run(~r/^(.*\s)?(\S*)$/s, head) do
      [_, prefix, token] -> {prefix, token}
      _ -> {"", head}
    end
  end
end
