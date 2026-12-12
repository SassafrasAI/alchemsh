defmodule Alchemsh.SSH do
  @moduledoc """
  Portable SSH bootstrapper (`alchemsh ssh`) and ControlMaster-multiplexed
  multi-host SSH execution helpers (`run/3`, `stream/3`, `map/3`).
  """

  alias Alchemsh.Proc
  alias Alchemsh.Quote
  alias Alchemsh.REPL
  alias Alchemsh.Result
  alias Alchemsh.Which

  @version Mix.Project.config()[:version] || "0.0.0"
  @project_root Path.expand("../..", __DIR__)

  @ssh_value_flags ~w(-p -i -l -F -o -J -b -c -D -E -I -L -m -O -Q -R -S -W -w)
  @ssh_bool_flags ~w(-v -A -4 -6 -a -C -f -g -K -k -M -N -n -q -s -T -t -V -X -x -Y -y)

  @doc """
  Parse CLI arguments for `alchemsh ssh`.

  Extracts `--no-config`, `--bundle <path>`, `--ssh-opt <opt>`, standard SSH
  flags (`-p`, `-i`, `-l`, `-F`, `-o`, `-J`, `-v`, `-A`, `-4`, `-6`, etc.),
  and the connection `target` (`user@host` or `host`).
  """
  def parse_args(args) when is_list(args) do
    initial = %{
      target: nil,
      include_config: true,
      bundle: nil,
      ssh_flags: [],
      remote_args: [],
      help: false
    }

    do_parse(args, initial, false)
  end

  defp do_parse([], acc, _after_dd), do: {:ok, acc}

  defp do_parse(["--" | rest], acc, false) do
    do_parse(rest, acc, true)
  end

  defp do_parse([arg | rest], acc, true) do
    if acc.target == nil do
      do_parse(rest, %{acc | target: arg}, true)
    else
      do_parse(rest, %{acc | remote_args: acc.remote_args ++ [arg]}, true)
    end
  end

  defp do_parse(["-h" | _rest], acc, false), do: {:ok, %{acc | help: true}}
  defp do_parse(["--help" | _rest], acc, false), do: {:ok, %{acc | help: true}}

  defp do_parse(["--no-config" | rest], acc, false) do
    do_parse(rest, %{acc | include_config: false}, false)
  end

  defp do_parse(["--bundle", path | rest], acc, false) do
    do_parse(rest, %{acc | bundle: path}, false)
  end

  defp do_parse(["--bundle"], _acc, false) do
    {:error, "missing path after --bundle"}
  end

  defp do_parse(["--bundle=" <> path | rest], acc, false) when path != "" do
    do_parse(rest, %{acc | bundle: path}, false)
  end

  defp do_parse(["--bundle="], _acc, false) do
    {:error, "missing path after --bundle="}
  end

  defp do_parse(["--ssh-opt", opt | rest], acc, false) do
    flags = format_ssh_opt(opt)
    do_parse(rest, %{acc | ssh_flags: acc.ssh_flags ++ flags}, false)
  end

  defp do_parse(["--ssh-opt"], _acc, false) do
    {:error, "missing option after --ssh-opt"}
  end

  defp do_parse(["--ssh-opt=" <> opt | rest], acc, false) when opt != "" do
    flags = format_ssh_opt(opt)
    do_parse(rest, %{acc | ssh_flags: acc.ssh_flags ++ flags}, false)
  end

  defp do_parse(["--ssh-opt="], _acc, false) do
    {:error, "missing option after --ssh-opt="}
  end

  defp do_parse([flag, value | rest], acc, false) when flag in @ssh_value_flags do
    do_parse(rest, %{acc | ssh_flags: acc.ssh_flags ++ [flag, value]}, false)
  end

  defp do_parse([flag], _acc, false) when flag in @ssh_value_flags do
    {:error, "missing argument for #{flag}"}
  end

  defp do_parse([flag | rest], acc, false) when flag in @ssh_bool_flags do
    do_parse(rest, %{acc | ssh_flags: acc.ssh_flags ++ [flag]}, false)
  end

  defp do_parse(["-" <> _ = flag | rest], acc, false) do
    cond do
      verbose_flag?(flag) or attached_value_flag?(flag) ->
        do_parse(rest, %{acc | ssh_flags: acc.ssh_flags ++ [flag]}, false)

      acc.target != nil ->
        do_parse(rest, %{acc | remote_args: acc.remote_args ++ [flag]}, false)

      true ->
        {:error, "unknown option: #{flag}"}
    end
  end

  defp do_parse([arg | rest], acc, false) do
    if acc.target == nil do
      do_parse(rest, %{acc | target: arg}, false)
    else
      do_parse(rest, %{acc | remote_args: acc.remote_args ++ [arg]}, false)
    end
  end

  defp format_ssh_opt("-" <> _ = flag), do: [flag]
  defp format_ssh_opt(opt), do: ["-o", opt]

  defp verbose_flag?("-" <> rest) when rest != "" do
    rest |> String.graphemes() |> Enum.all?(&(&1 == "v"))
  end

  defp verbose_flag?(_), do: false

  defp attached_value_flag?(flag) when byte_size(flag) > 2 do
    prefix = binary_part(flag, 0, 2)
    prefix in @ssh_value_flags
  end

  defp attached_value_flag?(_), do: false

  @doc """
  Compute a short deterministic version+config SHA-256 tag for the portable bundle.
  """
  def bundle_tag(ctx, opts \\ []) do
    ctx
    |> collect_entries(opts)
    |> compute_tag()
  end

  @doc """
  Pack a portable `.tar.gz` bundle containing alchemsh runtime files and
  (by default) local `init.exs` and `plugins/*.exs` configuration.

  Returns `{:ok, out_path, tag}` or `{:error, reason}`.
  """
  def bundle(out_path, ctx, opts \\ []) when is_binary(out_path) do
    expanded = Which.expand_path(out_path, ctx)
    entries = collect_entries(ctx, opts)

    if entries == [] do
      {:error, "no alchemsh files found to bundle"}
    else
      tag = compute_tag(entries)

      tar_entries =
        Enum.map(entries, fn {arc, disk} ->
          {String.to_charlist(arc), String.to_charlist(disk)}
        end)

      with :ok <- File.mkdir_p(Path.dirname(expanded)),
           :ok <- :erl_tar.create(String.to_charlist(expanded), tar_entries, [:compressed]) do
        {:ok, expanded, tag}
      else
        {:error, reason} -> {:error, format_tar_error(reason)}
      end
    end
  end

  @doc """
  Run `alchemsh ssh` to either write a portable bundle (`--bundle <path>`) or
  bootstrap and launch an interactive remote `alchemsh` session over SSH.
  """
  def connect(args, ctx) when is_list(args) do
    case parse_args(args) do
      {:error, message} ->
        {:ok, %Result{status: 2, out: "alchemsh ssh: #{message}\n"}, %{ctx | last_status: 2}}

      {:ok, %{help: true}} ->
        {:ok, %Result{status: 0, out: usage()}, %{ctx | last_status: 0}}

      {:ok, %{bundle: bundle_path, include_config: include_config}} when is_binary(bundle_path) ->
        case bundle(bundle_path, ctx, include_config: include_config) do
          {:ok, path, tag} ->
            {:ok, %Result{status: 0, out: "wrote bundle #{path} (tag #{tag})\n"},
             %{ctx | last_status: 0}}

          {:error, reason} ->
            {:ok, %Result{status: 1, out: "alchemsh ssh: #{reason}\n"}, %{ctx | last_status: 1}}
        end

      {:ok, %{target: nil}} ->
        {:ok, %Result{status: 2, out: "alchemsh ssh: missing target\n" <> usage()},
         %{ctx | last_status: 2}}

      {:ok, parsed} ->
        connect_remote(parsed, ctx)
    end
  end

  @doc """
  Build SSH ControlMaster multiplexing flags.

  When `multiplex: true` (the default), ensures `~/.cache/alchemsh/ssh` (or the
  `:cache_dir` override) exists with mode `0o700` and returns ControlMaster flags.
  When `multiplex: false`, returns `[]`.
  """
  def control_args(opts \\ []) when is_list(opts) do
    if Keyword.get(opts, :multiplex, true) do
      dir = ssh_cache_dir(opts)
      persist = Keyword.get(opts, :persist, 60)
      ensure_control_dir(dir)

      [
        "-o",
        "ControlMaster=auto",
        "-o",
        "ControlPersist=#{persist}",
        "-o",
        "ControlPath=#{Path.join(dir, "cm-%C")}",
        "-o",
        "BatchMode=yes"
      ]
    else
      []
    end
  end

  @doc """
  Run `command` on `host` over SSH using ControlMaster multiplexing and return
  an `Alchemsh.Result`.
  """
  def run(host, command, opts \\ []) when is_binary(host) do
    ctx = Keyword.get(opts, :ctx) || Alchemsh.current()
    ssh_exe = Keyword.get(opts, :ssh) || find_ssh(ctx)
    args = build_ssh_args(host, command, opts)

    case ssh_exe do
      nil ->
        %Result{status: 127, out: "ssh executable not found in PATH\n", argv: ["ssh" | args]}

      exe ->
        stderr_to_stdout = Keyword.get(opts, :stderr_to_stdout, false)

        {out, status} =
          System.cmd(exe, args, stderr_to_stdout: stderr_to_stdout)

        %Result{status: status, out: out, argv: ["ssh" | args]}
    end
  end

  @doc """
  Return a lazy line-oriented `Alchemsh.Stream` running `command` on `host`
  over SSH.
  """
  def stream(host, command, opts \\ []) when is_binary(host) do
    ctx = Keyword.get(opts, :ctx) || Alchemsh.current()
    ssh_exe = Keyword.get(opts, :ssh) || find_ssh(ctx)

    if ssh_exe == nil do
      raise Alchemsh.Error, message: "ssh executable not found in PATH", status: 127
    end

    args = build_ssh_args(host, command, opts)
    Alchemsh.Stream.lines(ssh_exe, ["ssh" | args], ctx)
  end

  @doc """
  Run `command` across `hosts` in parallel via `Task.async_stream/3`.

  Returns a list of `%{host: host, status: status, out: trimmed_out}` maps
  preserving the order of `hosts`.
  """
  def map(hosts, command, opts \\ []) when is_list(hosts) do
    max_concurrency = Keyword.get(opts, :max_concurrency, 8)
    timeout = Keyword.get(opts, :timeout, 30_000)

    hosts
    |> Task.async_stream(
      fn host ->
        res = run(host, command, opts)
        %{host: host, status: res.status, out: String.trim_trailing(res.out || "")}
      end,
      max_concurrency: max_concurrency,
      timeout: timeout,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(hosts)
    |> Enum.map(fn
      {{:ok, entry}, _host} ->
        entry

      {{:exit, :timeout}, host} ->
        %{host: host, status: 124, out: "timeout"}

      {{:exit, reason}, host} ->
        %{host: host, status: 1, out: inspect(reason)}
    end)
  end

  # -- Remote bootstrap helpers --

  defp connect_remote(parsed, ctx) do
    case find_ssh(ctx) do
      nil ->
        {:ok, %Result{status: 127, out: "alchemsh ssh: ssh executable not found in PATH\n"},
         %{ctx | last_status: 127}}

      ssh_exe ->
        tag = bundle_tag(ctx, include_config: parsed.include_config)

        case ensure_remote_bundle(ssh_exe, parsed, tag, ctx) do
          :ok ->
            launch_cmd = remote_launch_command(tag, parsed.include_config, parsed.remote_args)
            tty_flag = if Enum.any?(parsed.ssh_flags, &(&1 in ["-t", "-T"])), do: [], else: ["-t"]
            argv = ["ssh"] ++ tty_flag ++ parsed.ssh_flags ++ [parsed.target, launch_cmd]

            Proc.run_direct(ssh_exe, argv, ctx,
              mode: :foreground,
              command: Enum.join(argv, " ")
            )

          {:error, status, message} ->
            out =
              if String.ends_with?(message, "\n"),
                do: "alchemsh ssh: bootstrap failed: #{message}",
                else: "alchemsh ssh: bootstrap failed: #{message}\n"

            {:ok, %Result{status: status, out: out}, %{ctx | last_status: status}}
        end
    end
  end

  defp ensure_remote_bundle(ssh_exe, parsed, tag, ctx) do
    check_cmd = "test -x \"$HOME/.cache/alchemsh/#{tag}/bin/alchemsh\""

    {_out, status} =
      System.cmd(ssh_exe, parsed.ssh_flags ++ [parsed.target, check_cmd], stderr_to_stdout: true)

    if status == 0 do
      :ok
    else
      upload_bundle(ssh_exe, parsed, tag, ctx)
    end
  end

  defp upload_bundle(ssh_exe, parsed, tag, ctx) do
    tmp_tar =
      Path.join(
        System.tmp_dir!(),
        "alchemsh-ssh-#{tag}-#{System.unique_integer([:positive])}.tar.gz"
      )

    try do
      case bundle(tmp_tar, ctx, include_config: parsed.include_config) do
        {:ok, tar_path, _tag} ->
          install_cmd = remote_install_script(tag)

          sh_args =
            ["-c", "exec \"$@\" < \"$ALCHEMSH_BUNDLE\"", "_", ssh_exe] ++
              parsed.ssh_flags ++ [parsed.target, install_cmd]

          {out, status} =
            System.cmd("/bin/sh", sh_args,
              env: [{"ALCHEMSH_BUNDLE", tar_path}],
              stderr_to_stdout: true
            )

          if status == 0, do: :ok, else: {:error, status, out}

        {:error, reason} ->
          {:error, 1, reason}
      end
    after
      File.rm(tmp_tar)
    end
  end

  defp remote_install_script(tag) do
    dir = "$HOME/.cache/alchemsh/#{tag}"

    [
      "set -e",
      "dir=\"#{dir}\"",
      "mkdir -p \"$dir\" \"$dir/xdg\" && tar -xzf - -C \"$dir\"",
      "chmod +x \"$dir/bin/alchemsh\" \"$dir/priv/alchemsh.escript\" 2>/dev/null || true",
      "if [ -d \"$dir/config\" ]; then ln -sfn \"$dir/config\" \"$dir/xdg/alchemsh\"; fi",
      "if [ -f \"$dir/c_src/alchemsh_exec.c\" ] && [ ! -x \"$dir/priv/alchemsh_exec\" ]; then",
      "  mkdir -p \"$dir/priv\"",
      "  if command -v gcc >/dev/null 2>&1; then",
      "    gcc -O2 -o \"$dir/priv/alchemsh_exec\" \"$dir/c_src/alchemsh_exec.c\" 2>/dev/null || true",
      "  elif command -v cc >/dev/null 2>&1; then",
      "    cc -O2 -o \"$dir/priv/alchemsh_exec\" \"$dir/c_src/alchemsh_exec.c\" 2>/dev/null || true",
      "  fi",
      "fi"
    ]
    |> Enum.join("\n")
  end

  defp remote_launch_command(tag, include_config, remote_args) do
    dir = "$HOME/.cache/alchemsh/#{tag}"
    bin = "\"#{dir}/bin/alchemsh\""

    extra =
      case remote_args do
        [] -> ""
        list -> " " <> Enum.map_join(list, " ", &Quote.sh/1)
      end

    if include_config do
      "XDG_CONFIG_HOME=\"#{dir}/xdg\" #{bin}#{extra}"
    else
      "#{bin} --no-rc#{extra}"
    end
  end

  # -- Bundle collection & hashing --

  defp collect_entries(ctx, opts) do
    root = resolve_root(ctx, opts)
    include_config = Keyword.get(opts, :include_config, true)

    core =
      if root do
        ["priv/alchemsh.escript", "c_src/alchemsh_exec.c", "bin/alchemsh"]
        |> Enum.map(fn rel -> {rel, Path.join(root, rel)} end)
        |> Enum.filter(fn {_rel, path} -> File.regular?(path) end)
      else
        []
      end

    config =
      if include_config do
        collect_config_entries(ctx)
      else
        []
      end

    (core ++ config)
    |> Enum.sort_by(fn {arc, _disk} -> arc end)
  end

  defp collect_config_entries(ctx) do
    cfg_dir = REPL.config_dir(ctx)
    xdg_init = Path.join(cfg_dir, "init.exs")
    legacy_rc = Path.join(Which.home(ctx), ".alchemsh.exs")

    init_entry =
      cond do
        File.regular?(xdg_init) -> [{"config/init.exs", xdg_init}]
        File.regular?(legacy_rc) -> [{"config/init.exs", legacy_rc}]
        true -> []
      end

    plugins_dir = Path.join(cfg_dir, "plugins")

    plugin_entries =
      case File.ls(plugins_dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.ends_with?(&1, ".exs"))
          |> Enum.sort()
          |> Enum.map(fn file -> {"config/plugins/#{file}", Path.join(plugins_dir, file)} end)
          |> Enum.filter(fn {_arc, path} -> File.regular?(path) end)

        _ ->
          []
      end

    init_entry ++ plugin_entries
  end

  defp compute_tag(entries) do
    hash =
      Enum.reduce(entries, :crypto.hash_init(:sha256), fn {arc_path, disk_path}, acc ->
        content =
          case File.read(disk_path) do
            {:ok, bin} -> bin
            _ -> ""
          end

        acc
        |> :crypto.hash_update(arc_path)
        |> :crypto.hash_update(<<0>>)
        |> :crypto.hash_update(content)
        |> :crypto.hash_update(<<0>>)
      end)

    digest =
      hash
      |> :crypto.hash_update(@version)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    "#{@version}-#{digest}"
  end

  defp resolve_root(ctx, opts) do
    candidates =
      [
        Keyword.get(opts, :root),
        escript_root(),
        ctx.cwd,
        File.cwd!(),
        Path.join([Which.home(ctx), ".local", "lib", "alchemsh"]),
        @project_root
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.filter(&File.dir?/1)

    Enum.find(candidates, fn dir ->
      File.regular?(Path.join(dir, "priv/alchemsh.escript"))
    end) ||
      Enum.find(candidates, fn dir ->
        File.regular?(Path.join(dir, "bin/alchemsh")) or
          File.regular?(Path.join(dir, "c_src/alchemsh_exec.c"))
      end)
  end

  defp escript_root do
    try do
      case :escript.script_name() do
        name when is_list(name) and name != [] ->
          path = name |> List.to_string() |> resolve_symlink(10)
          dir = Path.dirname(path)
          if Path.basename(dir) == "priv", do: Path.dirname(dir), else: dir

        _ ->
          nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  defp resolve_symlink(path, 0), do: Path.expand(path)

  defp resolve_symlink(path, depth) do
    expanded = Path.expand(path)

    case File.read_link(expanded) do
      {:ok, target} ->
        next = Path.expand(target, Path.dirname(expanded))
        resolve_symlink(next, depth - 1)

      {:error, _} ->
        expanded
    end
  end

  # -- SSH CLI argument helpers --

  defp build_ssh_args(host, command, opts) do
    control_args(opts) ++ extra_ssh_opts(opts) ++ [host | command_args(command)]
  end

  defp extra_ssh_opts(opts) do
    port =
      case Keyword.get(opts, :port) do
        nil -> []
        p -> ["-p", to_string(p)]
      end

    user =
      case Keyword.get(opts, :user) do
        nil -> []
        u -> ["-l", to_string(u)]
      end

    identity =
      case Keyword.get(opts, :identity) do
        nil -> []
        i -> ["-i", to_string(i)]
      end

    extra =
      Keyword.get(opts, :ssh_opts) ||
        Keyword.get(opts, :extra_opts) ||
        []

    port ++ user ++ identity ++ List.wrap(extra)
  end

  defp command_args(command) when is_binary(command), do: [command]
  defp command_args(command) when is_list(command), do: Enum.map(command, &to_string/1)

  defp ssh_cache_dir(opts) do
    case Keyword.get(opts, :cache_dir) do
      dir when is_binary(dir) and dir != "" ->
        dir

      _ ->
        home =
          case Keyword.get(opts, :ctx) do
            %Alchemsh.Context{} = ctx -> Which.home(ctx)
            _ -> System.get_env("HOME") || System.user_home!()
          end

        Path.join([home, ".cache", "alchemsh", "ssh"])
    end
  end

  defp ensure_control_dir(dir) do
    _ = File.mkdir_p(dir)
    _ = File.chmod(dir, 0o700)
    :ok
  end

  defp find_ssh(ctx) do
    Which.find("ssh", ctx) || System.find_executable("ssh")
  end

  defp format_tar_error(reason) do
    reason |> :erl_tar.format_error() |> List.to_string()
  end

  defp usage do
    """
    Usage: alchemsh ssh [options] [user@]host [-- remote-args...]
      --no-config         do not bundle local init.exs or plugins
      --bundle <path>     write portable tar.gz bundle to <path>
      --ssh-opt <opt>     forward extra SSH option (-o <opt> or flag)
      -p, -i, -l, -F, -o, -J, -v, -A, -4, -6   standard SSH flags
      -h, --help          show this help
    """
  end
end
