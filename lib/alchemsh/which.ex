defmodule Alchemsh.Which do
  @moduledoc false

  @builtins ~w(
    cd pwd pushd popd dirs z export unset alias unalias abbr unabbr
    bind unbind source-sh
    trust untrust allow deny
    history jobs fg bg disown exit quit which type source help set command true false
  )

  @cache_key :alchemsh_which_cache
  @cache_ttl_ms 3_000

  def builtins, do: @builtins

  def builtin?(name) when is_binary(name), do: name in @builtins
  def builtin?(_), do: false

  def find(name, ctx) when is_binary(name) do
    cond do
      name == "" ->
        nil

      String.contains?(name, "/") ->
        path = expand_path(name, ctx)
        if executable?(path), do: path

      true ->
        find_in_path(name, Alchemsh.Context.path(ctx))
    end
  end

  def clear_cache do
    Process.delete(@cache_key)
    :ok
  end

  @doc "Return sorted unique executable basenames across `$PATH`."
  def executables(ctx) do
    Alchemsh.Context.path(ctx)
    |> Enum.flat_map(fn dir ->
      case File.ls(dir) do
        {:ok, files} -> files
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp find_in_path(name, path_dirs) do
    now = System.monotonic_time(:millisecond)

    {cached_dirs, expires_at, entries} =
      case Process.get(@cache_key) do
        {^path_dirs, exp, map} when exp > now -> {path_dirs, exp, map}
        _ -> {path_dirs, now + @cache_ttl_ms, %{}}
      end

    case Map.fetch(entries, name) do
      {:ok, :miss} ->
        nil

      {:ok, found} ->
        found

      :error ->
        found =
          Enum.find_value(cached_dirs, fn dir ->
            path = Path.join(dir, name)
            if executable?(path), do: path
          end)

        Process.put(@cache_key, {cached_dirs, expires_at, Map.put(entries, name, found || :miss)})
        found
    end
  end

  def executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  def directory?(name, ctx) when is_binary(name) do
    path = expand_path(name, ctx)
    File.dir?(path)
  end

  def expand_path(path, ctx) do
    path =
      case path do
        "~" -> home(ctx)
        "~/" <> rest -> Path.join(home(ctx), rest)
        other -> other
      end

    if Path.type(path) == :absolute, do: path, else: Path.expand(path, ctx.cwd)
  end

  def home(ctx) do
    case Alchemsh.Context.get_env(ctx, "HOME") do
      home when is_binary(home) and home != "" -> home
      _ -> System.user_home!()
    end
  end
end
