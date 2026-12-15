defmodule Alchemsh.Foreign do
  @moduledoc """
  Foreign POSIX shell sourcing (`source_sh/2`, `env_from/2`) and pure-Elixir
  Python virtualenv activation (`activate_venv/2`, `deactivate_venv/1`,
  `venv_chdir_hook/2`).
  """

  alias Alchemsh.Context
  alias Alchemsh.Quote
  alias Alchemsh.Which

  @venv_state_key :alchemsh_foreign_venv

  @ignored_vars MapSet.new([
                  "_",
                  "SHLVL",
                  "PWD",
                  "OLDPWD",
                  "PIPESTATUS",
                  "BASH_EXECUTION_STRING",
                  "ALCHEMSH_ENV_OUT",
                  "ALCHEMSH_PWD_OUT",
                  "ALCHEMSH_ENV_BEFORE",
                  "ALCHEMSH_PWD_BEFORE",
                  "__alchemsh_rc",
                  "__alchemsh_eval_out"
                ])

  @doc """
  Source a POSIX shell script at `path` in a foreign shell and import its
  environment and working directory changes into `ctx`.

  Options:
    * `:shell` - shell executable to use (defaults to `"bash"` if found in
      PATH, otherwise `"/bin/sh"`).
    * `:args` - optional list of string arguments passed as positional
      parameters to the sourced script.
    * `:ctx` - optional `%Alchemsh.Context{}` (defaults to `Alchemsh.current/0`).
    * `:apply` - whether to apply changes to OS environment/cwd and commit
      the updated context via `Alchemsh.commit/1` (defaults to `true`).
  """
  def source_sh(path, opts \\ []) when is_binary(path) and is_list(opts) do
    ctx = resolve_ctx(opts)
    full_path = Which.expand_path(path, ctx)

    cond do
      not File.exists?(full_path) ->
        {:error, "file not found: #{full_path}"}

      File.dir?(full_path) ->
        {:error, "cannot source directory: #{full_path}"}

      true ->
        shell = resolve_shell(ctx, opts)
        source_builtin = if supports_source_builtin?(shell), do: "source", else: "."
        args = Keyword.get(opts, :args, [])

        command = build_source_command(source_builtin, full_path, args)
        env_from(command, opts |> Keyword.put(:shell, shell) |> Keyword.put(:ctx, ctx))
    end
  end

  @doc """
  Run `command` in a foreign POSIX shell, diff the resulting environment and
  working directory against the initial state of that same shell, and return
  the diff along with the updated context.

  Options:
    * `:shell` - shell executable to use (defaults to `"bash"` if found in
      PATH, otherwise `"/bin/sh"`).
    * `:ctx` - optional `%Alchemsh.Context{}` (defaults to `Alchemsh.current/0`).
    * `:apply` - whether to apply env/cwd changes to the OS process and commit
      via `Alchemsh.commit/1` (defaults to `true`).
    * `:eval` - when `true`, captures stdout of `command` and `eval`s it inside
      the foreign shell (useful for tools like `brew shellenv` or `ssh-agent -s`,
      defaults to `false`).
  """
  def env_from(command, opts \\ []) when is_binary(command) and is_list(opts) do
    ctx = resolve_ctx(opts)
    apply? = Keyword.get(opts, :apply, true)
    eval? = Keyword.get(opts, :eval, false)
    shell = resolve_shell(ctx, opts)
    cwd = ctx.cwd || File.cwd!()

    cond do
      not File.dir?(cwd) ->
        {:error, "working directory not found: #{cwd}"}

      not executable_shell?(shell) ->
        {:error, "shell not found: #{shell}"}

      true ->
        run_foreign_capture(command, shell, cwd, ctx, apply?, eval?)
    end
  end

  @doc """
  Parse NUL-delimited `env -0` output into a map of string keys and values.
  """
  def parse_env_z(binary) when is_binary(binary) do
    binary
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce(%{}, fn entry, acc ->
      case String.split(entry, "=", parts: 2) do
        [key, value] when key != "" -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  @doc """
  Activate a Python virtualenv in `dir` (or `ctx.cwd` when `dir` is `nil`)
  using pure Elixir without spawning a subshell.

  Looks for `dir` itself being a virtualenv, or `dir/.venv`, or `dir/venv`
  containing `bin/activate` or `bin/python`.
  """
  def activate_venv(dir \\ nil, opts \\ [])

  def activate_venv(opts, []) when is_list(opts) do
    activate_venv(nil, opts)
  end

  def activate_venv(dir, opts) when (is_binary(dir) or is_nil(dir)) and is_list(opts) do
    ctx = resolve_ctx(opts)
    apply? = Keyword.get(opts, :apply, true)
    search_dir = resolve_search_dir(dir, ctx)

    case find_venv_in_dir(search_dir) do
      {:ok, venv_path, project_root} ->
        {next_ctx, bin_dir} = do_activate_venv(ctx, venv_path, project_root, :manual, apply?)
        {:ok, %{venv: venv_path, bin: bin_dir, ctx: next_ctx}}

      :error ->
        {:error, "no virtualenv found in #{search_dir}"}
    end
  end

  @doc """
  Deactivate the currently active Python virtualenv, removing its `bin`
  directory from `$PATH`, deleting `VIRTUAL_ENV` (or restoring a prior value),
  and restoring `PYTHONHOME` if it was previously set.
  """
  def deactivate_venv(opts \\ []) when is_list(opts) do
    ctx = resolve_ctx(opts)
    apply? = Keyword.get(opts, :apply, true)
    {next_ctx, deactivated} = do_deactivate_venv(ctx, apply?)
    {:ok, %{deactivated: deactivated, ctx: next_ctx}}
  end

  @doc """
  Safe `on_chdir` hook that automatically activates a `.venv` or `venv` when
  entering a project tree and deactivates it when leaving, without overriding
  manually activated virtualenvs.
  """
  def venv_chdir_hook(%Context{} = ctx, _old_cwd) do
    current_ve = Context.get_env(ctx, "VIRTUAL_ENV")
    state = Process.get(@venv_state_key)

    case {state, current_ve} do
      # Respect a venv manually activated via activate_venv/2.
      {%{mode: :manual, venv_path: ve}, ve} when is_binary(ve) and ve != "" ->
        ctx

      # Respect an externally activated venv (e.g. inherited or via source_sh).
      {nil, ve} when is_binary(ve) and ve != "" ->
        ctx

      # User externally switched VIRTUAL_ENV while an auto-venv was tracked.
      {%{mode: :auto, venv_path: active_ve}, ve}
      when is_binary(ve) and ve != "" and ve != active_ve ->
        Process.delete(@venv_state_key)
        ctx

      # Auto-venv is still active and matches VIRTUAL_ENV.
      {%{mode: :auto, venv_path: ve} = active_auto, ve} when is_binary(ve) and ve != "" ->
        sync_auto_venv(ctx, active_auto)

      # Stale state (e.g. user manually unset VIRTUAL_ENV).
      {%{}, _} ->
        Process.delete(@venv_state_key)
        sync_auto_venv(ctx, nil)

      _ ->
        sync_auto_venv(ctx, nil)
    end
  end

  # --- Foreign shell execution helpers ---

  defp run_foreign_capture(command, shell, cwd, ctx, apply?, eval?) do
    tmp_dir = make_temp_dir()
    before_env_file = Path.join(tmp_dir, "before.env")
    after_env_file = Path.join(tmp_dir, "after.env")
    before_pwd_file = Path.join(tmp_dir, "before.pwd")
    after_pwd_file = Path.join(tmp_dir, "after.pwd")

    env_bin = resolve_env_bin(ctx)

    script =
      build_wrapper_script(
        command,
        env_bin,
        before_env_file,
        after_env_file,
        before_pwd_file,
        after_pwd_file,
        eval?
      )

    child_env =
      build_child_env(ctx) ++
        [
          {"ALCHEMSH_ENV_OUT", after_env_file},
          {"ALCHEMSH_PWD_OUT", after_pwd_file},
          # lets `pwd -L` report the logical path (macOS /tmp -> /private/tmp)
          {"PWD", cwd}
        ]

    try do
      case run_shell_cmd(shell, script, cwd, child_env) do
        {:ok, _output, 0} ->
          finalize_capture(
            ctx,
            before_env_file,
            after_env_file,
            before_pwd_file,
            after_pwd_file,
            apply?
          )

        {:ok, output, status} ->
          {:error, format_exit_error(status, output)}

        {:error, reason} ->
          {:error, reason}
      end
    after
      File.rm_rf(tmp_dir)
    end
  end

  defp run_shell_cmd(shell, script, cwd, child_env) do
    {output, status} =
      System.cmd(shell, ["-c", script],
        cd: cwd,
        env: child_env,
        stderr_to_stdout: true
      )

    {:ok, output, status}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp finalize_capture(
         ctx,
         before_env_file,
         after_env_file,
         before_pwd_file,
         after_pwd_file,
         apply?
       ) do
    with {:ok, before_raw} <- File.read(before_env_file),
         {:ok, after_raw} <- File.read(after_env_file) do
      before_env = before_raw |> parse_env_z() |> drop_ignored()
      after_env = after_raw |> parse_env_z() |> drop_ignored()

      {added, changed, removed} = diff_env(before_env, after_env)

      next_ctx = apply_env_diff(ctx, added, changed, removed, after_env, apply?)
      next_ctx = maybe_apply_cwd(next_ctx, before_pwd_file, after_pwd_file, apply?)

      if apply?, do: Alchemsh.commit(next_ctx)

      {:ok, %{added: added, changed: changed, removed: removed, ctx: next_ctx}}
    else
      {:error, :enoent} ->
        if apply?, do: Alchemsh.commit(ctx)
        {:ok, %{added: [], changed: [], removed: [], ctx: ctx}}

      {:error, reason} ->
        {:error, "failed to read environment snapshot: #{:file.format_error(reason)}"}
    end
  end

  defp build_wrapper_script(
         command,
         env_bin,
         before_env_file,
         after_env_file,
         before_pwd_file,
         after_pwd_file,
         eval?
       ) do
    q_env = Quote.sh(env_bin)
    q_before_env = Quote.sh(before_env_file)
    q_after_env = Quote.sh(after_env_file)
    q_before_pwd = Quote.sh(before_pwd_file)
    q_after_pwd = Quote.sh(after_pwd_file)

    body =
      if eval? do
        """
        __alchemsh_eval_out="$(
        #{command}
        )"
        __alchemsh_rc=$?
        if [ "$__alchemsh_rc" -ne 0 ]; then exit "$__alchemsh_rc"; fi
        eval "$__alchemsh_eval_out"
        """
      else
        command
      end

    """
    #{q_env} -0 > #{q_before_env}
    pwd -L > #{q_before_pwd}
    #{body}
    __alchemsh_rc=$?
    if [ "$__alchemsh_rc" -ne 0 ]; then exit "$__alchemsh_rc"; fi
    #{q_env} -0 > #{q_after_env}
    pwd -L > #{q_after_pwd}
    """
  end

  defp build_source_command(source_builtin, full_path, []) do
    "#{source_builtin} #{Quote.sh(full_path)}"
  end

  defp build_source_command(source_builtin, full_path, nil) do
    "#{source_builtin} #{Quote.sh(full_path)}"
  end

  defp build_source_command(source_builtin, full_path, args) when is_list(args) do
    quoted_args = Enum.map_join(args, " ", &Quote.sh/1)
    "set -- #{quoted_args}; #{source_builtin} #{Quote.sh(full_path)}"
  end

  defp drop_ignored(env_map) do
    Map.reject(env_map, fn {k, _v} -> MapSet.member?(@ignored_vars, k) end)
  end

  defp diff_env(before_env, after_env) do
    before_keys = MapSet.new(Map.keys(before_env))
    after_keys = MapSet.new(Map.keys(after_env))

    added =
      after_keys
      |> MapSet.difference(before_keys)
      |> Enum.sort()

    removed =
      before_keys
      |> MapSet.difference(after_keys)
      |> Enum.sort()

    changed =
      before_keys
      |> MapSet.intersection(after_keys)
      |> Enum.filter(fn key -> Map.fetch!(before_env, key) != Map.fetch!(after_env, key) end)
      |> Enum.sort()

    {added, changed, removed}
  end

  defp apply_env_diff(ctx, added, changed, removed, after_env, apply?) do
    ctx =
      Enum.reduce(added ++ changed, ctx, fn key, acc ->
        raw_val = Map.fetch!(after_env, key)
        val = normalize_env_value(key, raw_val)
        set_env(acc, key, val, apply?)
      end)

    Enum.reduce(removed, ctx, fn key, acc ->
      unset_env(acc, key, apply?)
    end)
  end

  defp maybe_apply_cwd(ctx, before_pwd_file, after_pwd_file, apply?) do
    with {:ok, before_raw} <- File.read(before_pwd_file),
         {:ok, after_raw} <- File.read(after_pwd_file) do
      before_pwd = String.trim_trailing(before_raw, "\n")
      after_pwd = String.trim_trailing(after_raw, "\n")

      if after_pwd != "" and after_pwd != before_pwd and File.dir?(after_pwd) do
        old_cwd = ctx.cwd || before_pwd
        next_ctx = %{ctx | cwd: after_pwd, oldpwd: old_cwd}

        next_ctx =
          next_ctx
          |> set_env("PWD", after_pwd, apply?)
          |> set_env("OLDPWD", old_cwd, apply?)

        if apply? do
          _ = File.cd(after_pwd)
        end

        next_ctx
      else
        ctx
      end
    else
      _ -> ctx
    end
  end

  defp normalize_env_value(key, value) do
    if Context.path_var?(key), do: Context.split_path(value), else: value
  end

  defp set_env(ctx, key, value, true), do: Context.put_env(ctx, key, value)
  defp set_env(ctx, key, value, false), do: %{ctx | env: Map.put(ctx.env, key, value)}

  defp unset_env(ctx, key, true), do: Context.delete_env(ctx, key)
  defp unset_env(ctx, key, false), do: %{ctx | env: Map.delete(ctx.env, key)}

  defp build_child_env(ctx) do
    ctx_env = Context.export_env(ctx)
    ctx_keys = MapSet.new(ctx_env, fn {k, _v} -> k end)

    unset_os =
      System.get_env()
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(ctx_keys, &1))
      |> Enum.map(&{&1, nil})

    unset_os ++ ctx_env
  end

  defp resolve_ctx(opts) do
    ctx = Keyword.get_lazy(opts, :ctx, &Alchemsh.current/0)

    if is_nil(ctx.cwd) do
      %{ctx | cwd: File.cwd!()}
    else
      ctx
    end
  end

  defp resolve_shell(ctx, opts) do
    case Keyword.get(opts, :shell) do
      nil ->
        Which.find("bash", ctx) || System.find_executable("bash") || "/bin/sh"

      shell when is_binary(shell) ->
        if String.contains?(shell, "/") do
          shell
        else
          Which.find(shell, ctx) || System.find_executable(shell) || shell
        end
    end
  end

  defp resolve_env_bin(ctx) do
    Which.find("env", ctx) || System.find_executable("env") || "/usr/bin/env"
  end

  defp executable_shell?(shell) when is_binary(shell) do
    Which.executable?(shell)
  end

  defp supports_source_builtin?(shell) do
    Path.basename(shell) in ["bash", "zsh", "ksh"]
  end

  defp format_exit_error(status, output) do
    trimmed = String.trim(output || "")

    if trimmed == "" do
      "command exited with status #{status}"
    else
      "command exited with status #{status}: #{trimmed}"
    end
  end

  defp make_temp_dir do
    id = System.unique_integer([:positive])
    pid_hash = :erlang.phash2(self())
    dir = Path.join(System.tmp_dir!(), "alchemsh-foreign-#{id}-#{pid_hash}")
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    dir
  end

  # --- Virtualenv helpers ---

  defp sync_auto_venv(ctx, active_auto) do
    found = find_venv_upwards(ctx.cwd, Which.home(ctx))

    case {active_auto, found} do
      {nil, :error} ->
        ctx

      {%{venv_path: same}, {:ok, same, _root}} ->
        ctx

      {%{}, :error} ->
        {next_ctx, _} = do_deactivate_venv(ctx, true)
        next_ctx

      {nil, {:ok, venv_path, project_root}} ->
        {next_ctx, _bin} = do_activate_venv(ctx, venv_path, project_root, :auto, true)
        next_ctx

      {%{}, {:ok, venv_path, project_root}} ->
        {deactivated_ctx, _} = do_deactivate_venv(ctx, true)
        {next_ctx, _bin} = do_activate_venv(deactivated_ctx, venv_path, project_root, :auto, true)
        next_ctx
    end
  end

  defp do_activate_venv(ctx, venv_path, project_root, mode, apply?) do
    bin_dir = Path.join(venv_path, "bin")
    prev_state = Process.get(@venv_state_key)

    {ctx, prev_pythonhome, prev_virtual_env} =
      case prev_state do
        %{venv_path: ^venv_path, prev_pythonhome: prev_ph, prev_virtual_env: prev_ve} ->
          {ctx, prev_ph, prev_ve}

        %{venv_path: _other} ->
          # Deactivate prior tracked venv cleanly before activating the new one.
          {clean_ctx, _} = do_deactivate_venv(ctx, apply?)
          {clean_ctx, fetch_env_state(clean_ctx, "PYTHONHOME"), fetch_env_state(clean_ctx, "VIRTUAL_ENV")}

        nil ->
          {ctx, fetch_env_state(ctx, "PYTHONHOME"), fetch_env_state(ctx, "VIRTUAL_ENV")}
      end

    current_path = Context.path(ctx)
    next_path = [bin_dir | Enum.reject(current_path, &(&1 == bin_dir))]

    next_ctx =
      ctx
      |> set_env("VIRTUAL_ENV", venv_path, apply?)
      |> set_env("PATH", next_path, apply?)
      |> unset_env("PYTHONHOME", apply?)

    if apply? do
      Process.put(@venv_state_key, %{
        venv_path: venv_path,
        bin_dir: bin_dir,
        project_root: project_root,
        mode: mode,
        prev_pythonhome: prev_pythonhome,
        prev_virtual_env: prev_virtual_env
      })

      Alchemsh.commit(next_ctx)
    end

    {next_ctx, bin_dir}
  end

  defp do_deactivate_venv(ctx, apply?) do
    state = Process.get(@venv_state_key)
    current_ve = Context.get_env(ctx, "VIRTUAL_ENV")

    case {state, current_ve} do
      {%{venv_path: venv_path, bin_dir: bin_dir} = tracked, _} ->
        next_path = Enum.reject(Context.path(ctx), &(&1 == bin_dir))

        next_ctx =
          ctx
          |> set_env("PATH", next_path, apply?)
          |> restore_env_state("VIRTUAL_ENV", tracked.prev_virtual_env, apply?)
          |> restore_env_state("PYTHONHOME", tracked.prev_pythonhome, apply?)

        if apply? do
          Process.delete(@venv_state_key)
          Alchemsh.commit(next_ctx)
        end

        {next_ctx, venv_path}

      {nil, venv_path} when is_binary(venv_path) and venv_path != "" ->
        bin_dir = Path.join(venv_path, "bin")
        next_path = Enum.reject(Context.path(ctx), &(&1 == bin_dir))

        next_ctx =
          ctx
          |> set_env("PATH", next_path, apply?)
          |> unset_env("VIRTUAL_ENV", apply?)

        if apply? do
          Alchemsh.commit(next_ctx)
        end

        {next_ctx, venv_path}

      _ ->
        {ctx, nil}
    end
  end

  defp fetch_env_state(ctx, key) do
    case Map.fetch(ctx.env, key) do
      {:ok, val} -> {:ok, val}
      :error -> :unset
    end
  end

  defp restore_env_state(ctx, key, {:ok, val}, apply?), do: set_env(ctx, key, val, apply?)
  defp restore_env_state(ctx, key, :unset, apply?), do: unset_env(ctx, key, apply?)

  defp resolve_search_dir(nil, ctx), do: Path.expand(ctx.cwd || File.cwd!())

  defp resolve_search_dir(dir, ctx) when is_binary(dir) do
    dir
    |> Which.expand_path(ctx)
    |> Path.expand()
  end

  defp find_venv_in_dir(dir) do
    cond do
      valid_venv_dir?(dir) ->
        {:ok, dir, Path.dirname(dir)}

      valid_venv_dir?(Path.join(dir, ".venv")) ->
        {:ok, Path.join(dir, ".venv"), dir}

      valid_venv_dir?(Path.join(dir, "venv")) ->
        {:ok, Path.join(dir, "venv"), dir}

      true ->
        :error
    end
  end

  defp find_venv_upwards(nil, _home), do: :error
  defp find_venv_upwards("", _home), do: :error

  defp find_venv_upwards(cwd, home) do
    dir = Path.expand(cwd)
    stop_home = if non_empty_string?(home), do: Path.expand(home), else: nil
    walk_up_venv(dir, stop_home)
  end

  defp walk_up_venv(dir, stop_home) do
    cond do
      dir == "/" or dir == stop_home ->
        :error

      valid_venv_dir?(Path.join(dir, ".venv")) ->
        {:ok, Path.join(dir, ".venv"), dir}

      valid_venv_dir?(Path.join(dir, "venv")) ->
        {:ok, Path.join(dir, "venv"), dir}

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: :error, else: walk_up_venv(parent, stop_home)
    end
  end

  defp valid_venv_dir?(dir) do
    File.dir?(dir) and
      (venv_marker?(Path.join([dir, "bin", "activate"])) or
         venv_marker?(Path.join([dir, "bin", "python"])))
  end

  defp venv_marker?(path) do
    File.regular?(path) or match?({:ok, %{type: :symlink}}, File.lstat(path))
  end

  defp non_empty_string?(val), do: is_binary(val) and val != ""
end
