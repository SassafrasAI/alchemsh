defmodule Alchemsh.DepsTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Deps

  setup do
    id = System.unique_integer([:positive])
    tmp_root = Path.join(System.tmp_dir!(), "alchemsh-deps-test-#{id}")
    tmp_pkg = Path.join(tmp_root, "mini_dep")
    tmp_cache = Path.join(tmp_root, "cache")

    File.mkdir_p!(Path.join(tmp_pkg, "lib"))

    File.write!(Path.join(tmp_pkg, "mix.exs"), """
    defmodule MiniDep.MixProject do
      use Mix.Project

      def project do
        [
          app: :mini_dep,
          version: "0.1.0",
          elixir: "~> 1.15",
          deps: []
        ]
      end

      def application do
        [extra_applications: []]
      end
    end
    """)

    File.write!(Path.join([tmp_pkg, "lib", "mini_dep.ex"]), """
    defmodule MiniDep do
      def greet(name) when is_binary(name) do
        "hello " <> name
      end
    end
    """)

    on_exit(fn ->
      File.rm_rf(tmp_root)
    end)

    {:ok, tmp_pkg: tmp_pkg, tmp_cache: tmp_cache}
  end

  test "installs local path dep, hits cache on second call, tracks loaded, and clears cache", %{
    tmp_pkg: tmp_pkg,
    tmp_cache: tmp_cache
  } do
    deps = [{:mini_dep, path: tmp_pkg}]

    # 1. First install compiles, writes manifest.json, and loads MiniDep.
    assert :ok = Deps.install(deps, cache_dir: tmp_cache)

    key = Deps.cache_key(deps)
    manifest_path = Path.join([tmp_cache, key, "manifest.json"])
    assert File.regular?(manifest_path)

    manifest = manifest_path |> File.read!() |> JSON.decode!()
    assert is_list(manifest["ebin_paths"]) and manifest["ebin_paths"] != []
    assert Enum.all?(manifest["ebin_paths"], &File.dir?/1)
    assert "mini_dep" in manifest["apps"]

    assert apply(MiniDep, :greet, ["world"]) == "hello world"

    # 2. Second call hits cache without rewriting manifest.json and completes quickly.
    sentinel_manifest = Map.put(manifest, "cache_sentinel", true)
    File.write!(manifest_path, (JSON.encode!(sentinel_manifest) |> IO.iodata_to_binary()) <> "\n")

    t0 = System.monotonic_time(:millisecond)
    assert :ok = Deps.install(deps, cache_dir: tmp_cache)
    elapsed_ms = System.monotonic_time(:millisecond) - t0

    assert elapsed_ms < 1_000
    assert (manifest_path |> File.read!() |> JSON.decode!())["cache_sentinel"] == true

    # 3. loaded/0 includes :mini_dep.
    assert :mini_dep in Deps.loaded()

    # 4. clear_cache/1 removes the cache directory cleanly.
    assert :ok = Deps.clear_cache(cache_dir: tmp_cache)
    refute File.exists?(tmp_cache)
  end

  test "cache key changes when local path dep source changes", %{tmp_pkg: tmp_pkg} do
    deps = [{:mini_dep, path: tmp_pkg}]
    key1 = Deps.cache_key(deps)

    File.write!(Path.join([tmp_pkg, "lib", "mini_dep.ex"]), """
    defmodule MiniDep do
      def greet(name) when is_binary(name) do
        "hello again " <> name
      end
    end
    """)

    key2 = Deps.cache_key(deps)
    refute key1 == key2
  end

  test "handles empty dep list and ensure_mix_loaded", %{tmp_cache: tmp_cache} do
    assert :ok = Deps.install([], cache_dir: tmp_cache)
    refute File.exists?(tmp_cache)
    assert :ok = Deps.ensure_mix_loaded()
  end
end
