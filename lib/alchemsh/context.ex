defmodule Alchemsh.Context do
  @moduledoc """
  Mutable session state for one shell: directory, environment, Elixir
  binding, aliases, and jobs.
  """

  defstruct cwd: nil,
            oldpwd: nil,
            env: %{},
            aliases: %{},
            abbrevs: %{},
            binding: [],
            lexical_env: nil,
            last_status: 0,
            last_result: nil,
            last_value: nil,
            last_shown: false,
            last_duration_ms: 0,
            dir_stack: [],
            history: [],
            history_meta: [],
            history_offset: 0,
            jobs: [],
            next_job: 1,
            autoenv: nil,
            prompt_fn: nil,
            rprompt_fn: nil,
            keybindings: %{},
            hooks: %{precmd: [], postcmd: [], chdir: [], not_found: []},
            config: %{
              auto_cd: true,
              raise_on_error: true,
              highlight: true,
              autosuggest: true,
              git_dirty: true,
              vi_mode: false,
              starship: :auto,
              shell_integration: true,
              transient_prompt: false,
              rprompt: true,
              external_completer: :auto,
              auto_venv: false
            }

  @type t :: %__MODULE__{}

  @doc """
  Build a session from the operating system environment.
  """
  def new(opts \\ []) do
    cwd = Keyword.get_lazy(opts, :cwd, fn -> logical_cwd(System.get_env("PWD"), File.cwd!()) end)
    env = Keyword.get_lazy(opts, :env, &from_system/0)

    %__MODULE__{
      cwd: cwd,
      oldpwd: cwd,
      env: env,
      lexical_env: :elixir.env_for_eval(file: "alchemsh", line: 1),
      binding: [],
      history: Keyword.get(opts, :history, [])
    }
  end

  @doc """
  Copy `System.get_env/0`. Variables whose names are `PATH` or end in `PATH`
  are stored as lists, the way xonsh treats `$PATH`.
  """
  def from_system do
    Map.new(System.get_env(), fn {key, value} ->
      if path_var?(key), do: {key, split_path(value)}, else: {key, value}
    end)
  end

  def path_var?("PATH"), do: true
  def path_var?(key) when is_binary(key), do: String.ends_with?(key, "PATH")
  def path_var?(_), do: false

  def split_path(value) when is_binary(value) do
    value |> String.split(":") |> Enum.reject(&(&1 == ""))
  end

  def split_path(value) when is_list(value), do: value

  def get_env(%__MODULE__{env: env}, name) when is_binary(name) do
    Map.get(env, name)
  end

  def put_env(%__MODULE__{} = ctx, name, value) when is_binary(name) do
    export_os(name, value)
    if name == "PATH", do: Alchemsh.Which.clear_cache()
    %{ctx | env: Map.put(ctx.env, name, value)}
  end

  def delete_env(%__MODULE__{} = ctx, name) when is_binary(name) do
    System.delete_env(name)
    if name == "PATH", do: Alchemsh.Which.clear_cache()
    %{ctx | env: Map.delete(ctx.env, name)}
  end

  @doc """
  Environment pairs suitable for `System.cmd/3` and ports. Lists are joined
  with `:`.
  """
  def export_env(%__MODULE__{env: env}) do
    Enum.map(env, fn {key, value} -> {key, export_string(key, value)} end)
  end

  def export_string(key, value) do
    cond do
      is_list(value) and path_var?(key) ->
        Enum.map_join(value, ":", &to_string/1)

      is_binary(value) ->
        value

      is_list(value) ->
        Enum.map_join(value, ":", &to_string/1)

      true ->
        to_string(value)
    end
  end

  def path(%__MODULE__{} = ctx) do
    case get_env(ctx, "PATH") do
      list when is_list(list) -> list
      bin when is_binary(bin) -> split_path(bin)
      _ -> []
    end
  end

  def sync_cwd(%__MODULE__{} = ctx) do
    case File.cwd() do
      {:ok, cwd} -> %{ctx | cwd: logical_cwd(ctx.cwd, cwd)}
      _ -> ctx
    end
  end

  @doc """
  Prefer the logical path `candidate` (for example `$PWD` or the path the user
  `cd`-ed through) over the physical `getcwd()` result when both name the same
  directory, like POSIX shells do. On macOS `/tmp` and `/var` are symlinks into
  `/private`, so the physical path would otherwise leak into `cwd` and the prompt.
  """
  def logical_cwd(candidate, physical) when is_binary(physical) do
    if candidate != physical and absolute?(candidate) and same_dir?(candidate, physical),
      do: candidate,
      else: physical
  end

  defp absolute?(path), do: is_binary(path) and Path.type(path) == :absolute

  defp same_dir?(a, b) do
    with {:ok, %File.Stat{inode: inode, major_device: dev}} <- File.stat(a),
         {:ok, %File.Stat{inode: ^inode, major_device: ^dev}} <- File.stat(b) do
      true
    else
      _ -> false
    end
  end

  def bound?(%__MODULE__{binding: binding}, name) when is_atom(name) do
    Keyword.has_key?(binding, name)
  end

  def imported?(%__MODULE__{lexical_env: nil}, _name, _arity), do: false

  def imported?(%__MODULE__{lexical_env: env}, name, arity)
      when is_atom(name) and is_integer(arity) do
    in_env?(env.functions, name, arity) or in_env?(env.macros, name, arity)
  end

  defp in_env?(groups, name, arity) do
    Enum.any?(groups, fn {_mod, funs} ->
      Enum.any?(funs, fn
        {^name, ^arity} -> true
        _ -> false
      end)
    end)
  end

  defp export_os(key, value) do
    System.put_env(key, export_string(key, value))
  end
end
