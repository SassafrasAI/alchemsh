defmodule Alchemsh.ExternalCompleteTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Context
  alias Alchemsh.ExternalComplete

  # Generous timeout for the mock completers. macOS (and endpoint security
  # tools) scan each newly written executable on first launch, which can take
  # longer than the 250ms production default and made these tests flaky. The
  # timeout behaviour itself is covered by the "timeout protection" test.
  @mock_timeout_ms 5_000

  setup do
    ExternalComplete.clear_cache()

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "alchemsh_ext_complete_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      ExternalComplete.clear_cache()
      File.rm_rf!(tmp_dir)
    end)

    ctx =
      Context.new(
        cwd: tmp_dir,
        env: %{"PATH" => [tmp_dir], "HOME" => tmp_dir}
      )

    {:ok, tmp_dir: tmp_dir, ctx: ctx}
  end

  defp write_script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  describe "carapace backend" do
    test "invokes carapace export protocol and parses sorted deduplicated candidates with metadata",
         %{tmp_dir: tmp_dir, ctx: ctx} do
      log_file = Path.join(tmp_dir, "carapace_args.log")

      carapace =
        write_script(tmp_dir, "mock_carapace", """
        printf '%s\\n' "$@" > "#{log_file}"
        printf '%s\\n' '{"values":[{"value":"status","description":"Show working tree status"},{"value":"checkout","description":"Switch branches"},{"value":"checkout","description":""},{"value":"commit"},{"value":"clone","description":null},{"value":""},"ignored_non_map",{"value":"branch","description":"  List or create branches  "}]}'
        """)

      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :carapace)}

      meta =
        ExternalComplete.candidates_with_meta(
          "git",
          ["--no-pager"],
          "c",
          ctx,
          carapace: carapace,
          timeout_ms: @mock_timeout_ms
        )

      assert meta == [
               {"branch", "List or create branches"},
               {"checkout", "Switch branches"},
               {"clone", ""},
               {"commit", ""},
               {"status", "Show working tree status"}
             ]

      assert ExternalComplete.candidates("git", ["--no-pager"], "c", ctx,
               carapace: carapace,
               timeout_ms: @mock_timeout_ms
             ) == [
               "branch",
               "checkout",
               "clone",
               "commit",
               "status"
             ]

      logged = File.read!(log_file) |> String.split("\n", trim: true)
      assert logged == ["git", "export", "git", "--no-pager", "c"]
    end

    test "degrades gracefully on malformed JSON, empty output, missing values, and non-zero exit",
         %{tmp_dir: tmp_dir, ctx: ctx} do
      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :carapace)}

      bad_json = write_script(tmp_dir, "bad_json", "printf '{not valid json'")
      empty_out = write_script(tmp_dir, "empty_out", "true")
      no_values = write_script(tmp_dir, "no_values", "printf '{\"other\": []}'")

      fail_exit =
        write_script(tmp_dir, "fail_exit", "printf '{\"values\": [{\"value\": \"x\"}]}'; exit 1")

      assert ExternalComplete.candidates("git", [], "a", ctx,
               carapace: bad_json,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []

      assert ExternalComplete.candidates("git", [], "b", ctx,
               carapace: empty_out,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []

      assert ExternalComplete.candidates("git", [], "c", ctx,
               carapace: no_values,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []

      assert ExternalComplete.candidates("git", [], "d", ctx,
               carapace: fail_exit,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []
    end
  end

  describe "fish backend" do
    test "invokes fish complete -C with quoted command line and parses TSV output", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      log_file = Path.join(tmp_dir, "fish_args.log")

      fish =
        write_script(tmp_dir, "mock_fish", """
        printf '%s\\n' "$@" > "#{log_file}"
        printf 'switch\\tSwitch branches\\n'
        printf 'status\\tShow status\\r\\n'
        printf 'stash\\n'
        printf '\\n'
        printf '\\tonly description\\n'
        printf 'status\\n'
        """)

      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :fish)}

      meta =
        ExternalComplete.candidates_with_meta(
          "git",
          ["commit", "-m", "hello world"],
          "st",
          ctx,
          fish: fish,
          timeout_ms: @mock_timeout_ms
        )

      assert meta == [
               {"stash", ""},
               {"status", "Show status"},
               {"switch", "Switch branches"}
             ]

      assert ExternalComplete.candidates(
               "git",
               ["commit", "-m", "hello world"],
               "st",
               ctx,
               fish: fish,
               timeout_ms: @mock_timeout_ms
             ) == ["stash", "status", "switch"]

      logged = File.read!(log_file) |> String.split("\n", trim: true)
      assert logged == ["--no-config", "-c", "complete -C 'git commit -m \\'hello world\\' st'"]
    end

    test "degrades gracefully on fish non-zero exit", %{tmp_dir: tmp_dir, ctx: ctx} do
      fish = write_script(tmp_dir, "fail_fish", "printf 'foo\\tbar\\n'; exit 2")
      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :fish)}

      assert ExternalComplete.candidates("git", [], "", ctx,
               fish: fish,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []
    end
  end

  describe "config modes and fallback" do
    test "returns empty list when external_completer is false", %{tmp_dir: tmp_dir, ctx: ctx} do
      carapace =
        write_script(tmp_dir, "carapace_disabled", """
        printf '{"values": [{"value": "checkout"}]}'
        """)

      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, false)}

      assert ExternalComplete.candidates("git", [], "ch", ctx,
               carapace: carapace,
               timeout_ms: @mock_timeout_ms
             ) == []
    end

    test "auto mode prefers carapace over fish and falls back to fish when carapace is absent", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      carapace =
        write_script(tmp_dir, "carapace_auto", """
        printf '{"values": [{"value": "from_carapace", "description": "carapace"}]}'
        """)

      fish =
        write_script(tmp_dir, "fish_auto", """
        printf 'from_fish\\tfish\\n'
        """)

      assert ExternalComplete.candidates("git", [], "from", ctx,
               carapace: carapace,
               fish: fish,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == ["from_carapace"]

      assert ExternalComplete.candidates("git", [], "from", ctx,
               carapace: nil,
               fish: fish,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == ["from_fish"]

      assert ExternalComplete.candidates("git", [], "from", ctx,
               carapace: nil,
               fish: nil,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == []
    end

    test "auto mode discovers carapace and fish via PATH when opts are omitted", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      dir_fish = Path.join(tmp_dir, "only_fish")
      dir_carapace = Path.join(tmp_dir, "with_carapace")
      File.mkdir_p!(dir_fish)
      File.mkdir_p!(dir_carapace)

      write_script(dir_fish, "fish", "printf 'fish_hit\\tdesc\\n'")

      write_script(
        dir_carapace,
        "carapace",
        "printf '{\"values\":[{\"value\":\"carapace_hit\"}]}'"
      )

      Alchemsh.Which.clear_cache()
      ctx_fish = %{ctx | env: Map.put(ctx.env, "PATH", [dir_fish])}

      assert ExternalComplete.candidates("git", [], "", ctx_fish,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == ["fish_hit"]

      Alchemsh.Which.clear_cache()
      ctx_carapace = %{ctx | env: Map.put(ctx.env, "PATH", [dir_carapace, dir_fish])}

      assert ExternalComplete.candidates("git", [], "", ctx_carapace,
               cache: false,
               timeout_ms: @mock_timeout_ms
             ) == ["carapace_hit"]
    end

    test "returns empty list when binary is missing or not executable", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      non_exec = Path.join(tmp_dir, "not_executable")
      File.write!(non_exec, "#!/bin/sh\nprintf '{\"values\":[{\"value\":\"x\"}]}'\n")
      File.chmod!(non_exec, 0o644)

      ctx_c = %{ctx | config: Map.put(ctx.config, :external_completer, :carapace)}

      assert ExternalComplete.candidates("git", [], "", ctx_c,
               carapace: non_exec,
               timeout_ms: @mock_timeout_ms
             ) == []

      assert ExternalComplete.candidates("git", [], "", ctx_c,
               carapace: Path.join(tmp_dir, "missing"),
               timeout_ms: @mock_timeout_ms
             ) == []
    end
  end

  describe "timeout protection" do
    test "aborts slow completer within timeout_ms and returns empty list", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      sleep_bin = System.find_executable("sleep") || "/bin/sleep"

      slow =
        write_script(tmp_dir, "slow_carapace", """
        "#{sleep_bin}" 5
        printf '{"values": [{"value": "never"}]}'
        """)

      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :carapace)}

      t0 = System.monotonic_time(:millisecond)

      result =
        ExternalComplete.candidates("git", [], "n", ctx,
          carapace: slow,
          timeout_ms: 80,
          cache: false
        )

      elapsed = System.monotonic_time(:millisecond) - t0

      assert result == []
      assert elapsed < 1_000
    end
  end

  describe "ETS memoization" do
    test "caches results in :alchemsh_ext_complete keyed by {backend, cmd, args, prefix} with TTL",
         %{tmp_dir: tmp_dir, ctx: ctx} do
      count_file = Path.join(tmp_dir, "calls.count")

      carapace =
        write_script(tmp_dir, "counting_carapace", """
        printf 'x\\n' >> "#{count_file}"
        printf '{"values": [{"value": "checkout", "description": "Switch branches"}]}'
        """)

      ctx = %{ctx | config: Map.put(ctx.config, :external_completer, :carapace)}

      assert ExternalComplete.candidates_with_meta("git", ["diff"], "ch", ctx,
               carapace: carapace,
               ttl_ms: 5_000,
               timeout_ms: @mock_timeout_ms
             ) == [{"checkout", "Switch branches"}]

      # Second call hits ETS cache without running the script again.
      assert ExternalComplete.candidates("git", ["diff"], "ch", ctx,
               carapace: carapace,
               ttl_ms: 5_000,
               timeout_ms: @mock_timeout_ms
             ) == ["checkout"]

      assert count_lines(count_file) == 1

      # Verify ETS table name and key shape directly.
      key = {:carapace, "git", ["diff"], "ch"}

      assert [{^key, _expires_at, [{"checkout", "Switch branches"}]}] =
               :ets.lookup(:alchemsh_ext_complete, key)

      # Different prefix triggers a fresh invocation.
      assert ExternalComplete.candidates("git", ["diff"], "co", ctx,
               carapace: carapace,
               ttl_ms: 5_000,
               timeout_ms: @mock_timeout_ms
             ) == ["checkout"]

      assert count_lines(count_file) == 2

      # Clearing cache forces re-execution.
      assert :ok == ExternalComplete.clear_cache()

      assert ExternalComplete.candidates("git", ["diff"], "ch", ctx,
               carapace: carapace,
               ttl_ms: 40,
               timeout_ms: @mock_timeout_ms
             ) == ["checkout"]

      assert count_lines(count_file) == 3

      # After TTL expires, next call re-executes the script.
      Process.sleep(60)

      assert ExternalComplete.candidates("git", ["diff"], "ch", ctx,
               carapace: carapace,
               ttl_ms: 5_000,
               timeout_ms: @mock_timeout_ms
             ) == ["checkout"]

      assert count_lines(count_file) == 4
    end
  end

  defp count_lines(path) do
    case File.read(path) do
      {:ok, content} -> content |> String.split("\n", trim: true) |> length()
      _ -> 0
    end
  end
end
