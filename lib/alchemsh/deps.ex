defmodule Alchemsh.Deps do
  @moduledoc """
  Runtime Mix dependency loader backed by a local content-addressed cache.

  Dependencies are resolved and compiled once via the host `elixir` executable's
  `Mix.install/2` into `~/.cache/alchemsh/deps/<sha256>/install`, and their ebin
  paths and started OTP applications are recorded in `manifest.json`. Subsequent
  calls with the same specs hit the cache directly without spawning `elixir`.
  """

  @loaded_key {__MODULE__, :loaded}
  @marker "__ALCHEMSH_DEPS_JSON__"

  @install_script """
  install_dir = System.fetch_env!("MIX_INSTALL_DIR") |> Path.expand()
  # The script runs with cwd = install_dir; File.cwd!/0 is its physical path,
  # which is what :code.get_path/0 reports when the dir sits under a symlink
  # (macOS /var -> /private/var).
  install_prefixes = Enum.uniq([install_dir <> "/", File.cwd!() <> "/"])
  before_apps = Application.started_applications() |> Enum.map(&elem(&1, 0)) |> MapSet.new()
  deps = System.fetch_env!("ALCHEMSH_DEPS_B64") |> Base.decode64!() |> :erlang.binary_to_term()

  Mix.install(deps, consolidate_protocols: false)

  ebin_paths =
    :code.get_path()
    |> Enum.map(&List.to_string/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.filter(&String.starts_with?(&1, install_prefixes))
    |> Enum.uniq()

  install_apps =
    ebin_paths
    |> Enum.flat_map(fn dir ->
      case File.ls(dir) do
        {:ok, files} ->
          for f <- files, String.ends_with?(f, ".app"), do: String.trim_trailing(f, ".app")

        _ ->
          []
      end
    end)
    |> MapSet.new()

  base_apps =
    MapSet.new([
      :kernel,
      :stdlib,
      :compiler,
      :elixir,
      :logger,
      :iex,
      :mix,
      :eex,
      :ex_unit,
      :hex,
      :crypto,
      :asn1,
      :public_key,
      :ssl,
      :inets,
      :syntax_tools,
      :parsetools,
      :runtime_tools,
      :sasl,
      :xmerl,
      :tools,
      :erts
    ])

  apps =
    Application.started_applications()
    |> Enum.reverse()
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(fn app ->
      not MapSet.member?(base_apps, app) and
        not MapSet.member?(before_apps, app) and
        MapSet.member?(install_apps, Atom.to_string(app))
    end)
    |> Enum.map(&Atom.to_string/1)
    |> Enum.uniq()

  json = JSON.encode!(%{ebin_paths: ebin_paths, apps: apps}) |> IO.iodata_to_binary()
  IO.puts("#{@marker}" <> json)
  """

  @doc """
  Install and load Mix dependency specs at runtime.

  Options:
    * `:force` - bypass cache and reinstall (default `false`)
    * `:cache_dir` - override cache directory (default `~/.cache/alchemsh/deps`)
    * `:verbose` - print installer progress and output (default `false`)
  """
  def install(deps, opts \\ [])

  def install([], opts) when is_list(opts), do: :ok

  def install(deps, opts) when is_list(deps) and is_list(opts) do
    force = !!Keyword.get(opts, :force, false)
    verbose = !!Keyword.get(opts, :verbose, false)
    cache_dir = resolve_cache_dir(opts)
    normalized = Enum.map(deps, &normalize_dep/1)
    key = cache_key_normalized(normalized)
    entry_dir = Path.join(cache_dir, key)
    manifest_path = Path.join(entry_dir, "manifest.json")
    install_dir = Path.join(entry_dir, "install")

    case maybe_load_cached(manifest_path, force) do
      {:hit, ebin_paths, apps} ->
        if verbose, do: IO.puts("alchemsh: loaded cached deps (#{String.slice(key, 0, 12)})")
        activate(ebin_paths, apps, normalized)

      :miss ->
        if verbose, do: IO.puts("alchemsh: installing deps (#{String.slice(key, 0, 12)})")
        run_install(normalized, entry_dir, install_dir, manifest_path, force, verbose)
    end
  end

  @doc """
  Return the list of dependency names loaded in the current VM.
  """
  def loaded do
    :persistent_term.get(@loaded_key, [])
  end

  @doc """
  Remove the cached dependency directory.
  """
  def clear_cache(opts \\ []) when is_list(opts) do
    cache_dir = resolve_cache_dir(opts)

    case File.rm_rf(cache_dir) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        {:error, "failed to remove #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Locate the host Elixir's `lib/mix/ebin` directory and add it to `:code` if
  `Mix` is not already loaded.
  """
  def ensure_mix_loaded do
    mix_mod = :"Elixir.Mix"

    if Code.ensure_loaded?(mix_mod) do
      :ok
    else
      case find_host_mix_ebin() do
        {:ok, mix_ebin} ->
          maybe_add_sibling_ebin(mix_ebin, "eex")
          :code.add_pathz(String.to_charlist(mix_ebin))

          if Code.ensure_loaded?(mix_mod), do: :ok, else: :error

        :error ->
          :error
      end
    end
  end

  @doc """
  Compute the deterministic SHA-256 cache key for a list of Mix dep specs.
  """
  def cache_key(deps) when is_list(deps) do
    deps
    |> Enum.map(&normalize_dep/1)
    |> cache_key_normalized()
  end

  @doc """
  Return the default dependency cache directory (`~/.cache/alchemsh/deps`).
  """
  def default_cache_dir do
    case System.get_env("XDG_CACHE_HOME") do
      dir when is_binary(dir) and dir != "" ->
        Path.join([dir, "alchemsh", "deps"])

      _ ->
        Path.join([System.user_home!(), ".cache", "alchemsh", "deps"])
    end
  end

  defp resolve_cache_dir(opts) do
    case Keyword.get(opts, :cache_dir) do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.expand(default_cache_dir())
    end
  end

  defp cache_key_normalized(normalized) do
    path_fingerprints =
      normalized
      |> Enum.flat_map(&dep_path/1)
      |> Enum.map(fn dir -> {dir, path_fingerprint(dir)} end)

    payload = {
      System.version(),
      :erlang.system_info(:otp_release),
      normalized,
      path_fingerprints
    }

    payload
    |> :erlang.term_to_binary()
    |> sha256_hex()
  end

  defp normalize_dep({app, opts}) when is_atom(app) and is_list(opts) do
    {app, normalize_dep_opts(opts)}
  end

  defp normalize_dep({app, req, opts}) when is_atom(app) and is_list(opts) do
    {app, req, normalize_dep_opts(opts)}
  end

  defp normalize_dep(other), do: other

  defp normalize_dep_opts(opts) do
    if Keyword.keyword?(opts) and Keyword.has_key?(opts, :path) do
      Keyword.update!(opts, :path, &Path.expand/1)
    else
      opts
    end
  end

  defp dep_path({_app, opts}) when is_list(opts), do: extract_path_opt(opts)
  defp dep_path({_app, _req, opts}) when is_list(opts), do: extract_path_opt(opts)
  defp dep_path(_), do: []

  defp extract_path_opt(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.get(opts, :path) do
        path when is_binary(path) -> [path]
        _ -> []
      end
    else
      []
    end
  end

  defp path_fingerprint(dir) do
    mix_exs = Path.join(dir, "mix.exs")
    lib_dir = Path.join(dir, "lib")

    files =
      ([mix_exs] |> Enum.filter(&File.regular?/1)) ++
        collect_files(lib_dir)

    files
    |> Enum.sort()
    |> Enum.map(fn path ->
      rel = Path.relative_to(path, dir)

      case File.stat(path, time: :posix) do
        {:ok, %{mtime: mtime, size: size}} -> {rel, size, mtime}
        _ -> {rel, nil, nil}
      end
    end)
  end

  defp collect_files(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          full = Path.join(dir, entry)

          cond do
            File.dir?(full) -> collect_files(full)
            File.regular?(full) -> [full]
            true -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp maybe_load_cached(_manifest_path, true), do: :miss

  defp maybe_load_cached(manifest_path, false) do
    if File.regular?(manifest_path) do
      with {:ok, raw} <- File.read(manifest_path),
           {:ok, %{"ebin_paths" => ebin_paths, "apps" => apps}} <- decode_json(raw),
           true <- valid_manifest?(ebin_paths, apps) do
        {:hit, ebin_paths, apps}
      else
        _ -> :miss
      end
    else
      :miss
    end
  end

  defp valid_manifest?(ebin_paths, apps) do
    is_list(ebin_paths) and
      is_list(apps) and
      ebin_paths != [] and
      Enum.all?(ebin_paths, &(is_binary(&1) and File.dir?(&1))) and
      Enum.all?(apps, &is_binary/1)
  end

  defp run_install(deps, entry_dir, install_dir, manifest_path, force, verbose) do
    case System.find_executable("elixir") do
      nil ->
        {:error, "elixir executable not found in PATH"}

      elixir_bin ->
        if force, do: File.rm_rf(entry_dir)

        case File.mkdir_p(install_dir) do
          :ok ->
            exec_install(elixir_bin, deps, install_dir, manifest_path, verbose)

          {:error, reason} ->
            {:error, "failed to create cache dir #{install_dir}: #{:file.format_error(reason)}"}
        end
    end
  end

  defp exec_install(elixir_bin, deps, install_dir, manifest_path, verbose) do
    deps_b64 = deps |> :erlang.term_to_binary() |> Base.encode64()

    env = [
      {"MIX_INSTALL_DIR", install_dir},
      {"ALCHEMSH_DEPS_B64", deps_b64},
      {"MIX_ENV", nil},
      {"MIX_EXS", nil},
      {"MIX_BUILD_PATH", nil},
      {"MIX_DEPS_PATH", nil},
      {"MIX_LOCKFILE", nil}
    ]

    {output, status} =
      System.cmd(elixir_bin, ["-e", @install_script],
        env: env,
        cd: install_dir,
        stderr_to_stdout: true
      )

    if verbose do
      cleaned = strip_marker_lines(output)
      if cleaned != "", do: IO.puts(cleaned)
    end

    case status do
      0 ->
        handle_install_output(output, manifest_path, deps)

      code ->
        cleaned = output |> strip_marker_lines() |> String.trim()
        {:error, "Mix.install failed (exit #{code}): #{cleaned}"}
    end
  end

  defp handle_install_output(output, manifest_path, deps) do
    with {:ok, json} <- extract_marker_json(output),
         {:ok, %{"ebin_paths" => ebin_paths, "apps" => apps}} <- decode_json(json),
         true <- is_list(ebin_paths) and is_list(apps) do
      manifest = %{
        "ebin_paths" => ebin_paths,
        "apps" => apps,
        "deps" =>
          deps
          |> Enum.map(&dep_name/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&Atom.to_string/1)
      }

      encoded = JSON.encode!(manifest) |> IO.iodata_to_binary()

      case File.write(manifest_path, encoded <> "\n") do
        :ok ->
          activate(ebin_paths, apps, deps)

        {:error, reason} ->
          {:error, "failed to write manifest #{manifest_path}: #{:file.format_error(reason)}"}
      end
    else
      _ ->
        {:error, "Mix.install produced invalid manifest output: #{String.trim(output)}"}
    end
  end

  defp activate(ebin_paths, apps, deps) do
    charlist_paths = Enum.map(ebin_paths, &String.to_charlist/1)
    :code.add_paths(charlist_paths)

    case start_apps(apps) do
      :ok ->
        record_loaded(deps)
        :ok

      {:error, _} = err ->
        err
    end
  end

  defp start_apps(apps) do
    Enum.reduce_while(apps, :ok, fn app_name, :ok ->
      app = String.to_atom(app_name)

      case Application.ensure_all_started(app) do
        {:ok, _started} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, "failed to start application #{app}: #{inspect(reason)}"}}
      end
    end)
  end

  defp record_loaded(deps) do
    names =
      deps
      |> Enum.map(&dep_name/1)
      |> Enum.reject(&is_nil/1)

    updated = Enum.uniq(loaded() ++ names)
    :persistent_term.put(@loaded_key, updated)
    :ok
  end

  defp dep_name(app) when is_atom(app), do: app
  defp dep_name({app, _}) when is_atom(app), do: app
  defp dep_name({app, _, _}) when is_atom(app), do: app
  defp dep_name(_), do: nil

  defp extract_marker_json(output) do
    output
    |> String.split("\n")
    |> Enum.reverse()
    |> Enum.find_value(:error, fn line ->
      case String.trim_trailing(line, "\r") do
        @marker <> json -> {:ok, json}
        _ -> nil
      end
    end)
  end

  defp strip_marker_lines(output) do
    output
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(&1, @marker))
    |> Enum.join("\n")
  end

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end

  defp sha256_hex(data) when is_binary(data) do
    crypto = :erlang.binary_to_atom("crypto", :utf8)
    apply(crypto, :hash, [:sha256, data]) |> Base.encode16(case: :lower)
  end

  defp find_host_mix_ebin do
    case System.find_executable("elixir") do
      nil ->
        :error

      elixir_bin ->
        find_mix_ebin_from_paths(elixir_bin) || find_mix_ebin_via_elixir(elixir_bin) || :error
    end
  end

  defp find_mix_ebin_from_paths(elixir_bin) do
    real_bin = resolve_symlinks(elixir_bin)

    candidates =
      [elixir_bin, real_bin]
      |> Enum.uniq()
      |> Enum.flat_map(fn bin ->
        bin_dir = Path.dirname(bin)

        [
          Path.expand("../lib/mix/ebin", bin_dir),
          Path.expand("../lib/elixir/lib/mix/ebin", bin_dir),
          Path.expand("../share/elixir/lib/mix/ebin", bin_dir)
        ]
      end)
      |> Enum.uniq()

    case Enum.find(candidates, &mix_ebin_dir?/1) do
      nil -> nil
      dir -> {:ok, dir}
    end
  end

  defp find_mix_ebin_via_elixir(elixir_bin) do
    script =
      "IO.puts(Path.expand(\"../../mix/ebin\", Path.dirname(List.to_string(:code.which(Enum)))))"

    case System.cmd(elixir_bin, ["-e", script], stderr_to_stdout: true) do
      {output, 0} ->
        dir = output |> String.split("\n", trim: true) |> List.last() || ""
        if mix_ebin_dir?(dir), do: {:ok, dir}, else: nil

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp mix_ebin_dir?(""), do: false

  defp mix_ebin_dir?(dir) when is_binary(dir) do
    File.dir?(dir) and File.regular?(Path.join(dir, "Elixir.Mix.beam"))
  end

  defp maybe_add_sibling_ebin(mix_ebin, app_name) do
    sibling = Path.expand("../../#{app_name}/ebin", mix_ebin)
    if File.dir?(sibling), do: :code.add_pathz(String.to_charlist(sibling))
    :ok
  end

  defp resolve_symlinks(path, depth \\ 10)
  defp resolve_symlinks(path, 0), do: Path.expand(path)

  defp resolve_symlinks(path, depth) do
    expanded = Path.expand(path)

    case File.read_link(expanded) do
      {:ok, target} ->
        next =
          if Path.type(target) == :absolute do
            target
          else
            Path.expand(target, Path.dirname(expanded))
          end

        resolve_symlinks(next, depth - 1)

      {:error, _} ->
        expanded
    end
  end
end
