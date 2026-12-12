defmodule Alchemsh.StoreTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Context
  alias Alchemsh.Helpers
  alias Alchemsh.Result
  alias Alchemsh.Store

  setup do
    Store.clear_all()
    on_exit(fn -> Store.clear_all() end)
    :ok
  end

  describe "stash/fetch/stashed/unstash" do
    test "stores, fetches, lists, and deletes structured Elixir terms" do
      map_val = %{env: "prod", count: 3}
      struct_val = %Result{status: 0, out: "ok\n", argv: ["echo", "ok"]}
      list_val = [1, 2, 3, :four]

      assert Store.stash(:z_list, list_val) == list_val
      assert Store.stash(:a_map, map_val) == map_val
      assert Store.stash(:m_struct, struct_val) == struct_val

      assert Store.fetch(:a_map) == map_val
      assert Store.fetch(:m_struct) == struct_val
      assert Store.fetch(:z_list) == list_val
      assert Store.fetch(:missing) == nil
      assert Store.fetch(:missing, :fallback) == :fallback

      rows = Store.stashed()
      assert Enum.map(rows, & &1.key) == [:a_map, :m_struct, :z_list]
      assert Enum.map(rows, & &1.type) == ["map", "Alchemsh.Result", "list"]
      assert Enum.all?(rows, fn row -> is_binary(row.preview) and row.preview != "" end)

      rendered = Helpers.table(rows)
      assert rendered =~ "a_map"
      assert rendered =~ "Alchemsh.Result"
      assert rendered =~ "z_list"

      assert :ok == Store.unstash(:m_struct)
      assert Store.fetch(:m_struct) == nil
      assert Enum.map(Store.stashed(), & &1.key) == [:a_map, :z_list]
    end
  end

  describe "memo/2 and memo/3" do
    test "caches calls, respects ttl expiration, force: true, unmemo, and clear_memo" do
      counter = :counters.new(1, [])

      compute = fn ->
        :counters.add(counter, 1, 1)
        {:computed, :counters.get(counter, 1)}
      end

      assert Store.memo(:answer, compute) == {:computed, 1}
      assert Store.memo(:answer, compute) == {:computed, 1}
      assert :counters.get(counter, 1) == 1

      # Force bypasses cache and updates the cached value.
      assert Store.memo(:answer, [force: true], compute) == {:computed, 2}
      assert Store.memo(:answer, compute) == {:computed, 2}
      assert :counters.get(counter, 1) == 2

      # unmemo evicts the single key.
      assert :ok == Store.unmemo(:answer)
      assert Store.memo(:answer, compute) == {:computed, 3}
      assert :counters.get(counter, 1) == 3

      # Short TTL expires after waiting.
      assert Store.memo(:short, [ttl: 40], compute) == {:computed, 4}
      assert Store.memo(:short, [ttl: 40], compute) == {:computed, 4}
      Process.sleep(60)
      assert Store.memo(:short, [ttl: 40], compute) == {:computed, 5}

      # Infinite TTL remains cached.
      assert Store.memo(:forever, [ttl: :infinity], compute) == {:computed, 6}
      assert Store.memo(:forever, [ttl: :infinity], compute) == {:computed, 6}

      # clear_memo clears memoized values without touching stash.
      Store.stash(:keep_me, "still here")
      assert :ok == Store.clear_memo()
      assert Store.fetch(:keep_me) == "still here"
      assert Store.memo(:forever, [ttl: :infinity], compute) == {:computed, 7}
    end
  end

  describe "pmap/3" do
    test "executes in parallel and preserves input order" do
      # Earlier items sleep longer so completion order differs from input order.
      items = [{1, 90}, {2, 60}, {3, 30}, {4, 10}]

      t0 = System.monotonic_time(:millisecond)

      results =
        Store.pmap(
          items,
          fn {id, delay_ms} ->
            Process.sleep(delay_ms)
            id * 10
          end,
          concurrency: 4
        )

      elapsed = System.monotonic_time(:millisecond) - t0

      assert results == [10, 20, 30, 40]
      # Sequential sum is 190ms; parallel should complete close to 90ms.
      assert elapsed < 170
    end

    test "handles on_error: :tuple for raised exceptions and timeouts" do
      res =
        Store.pmap(
          [1, 2, 3],
          fn
            2 -> raise "bad item"
            n -> n * 2
          end,
          on_error: :tuple
        )

      assert [2, {:error, %RuntimeError{message: "bad item"}}, 6] = res

      timeout_res =
        Store.pmap(
          [1, 2, 3],
          fn
            2 ->
              Process.sleep(200)
              :late

            n ->
              n * 3
          end,
          timeout: 40,
          on_error: :tuple
        )

      assert timeout_res == [3, {:error, :timeout}, 9]
    end

    test "raises by default on task failure" do
      assert_raise RuntimeError, "explode", fn ->
        Store.pmap([1, 2], fn
          2 -> raise "explode"
          n -> n
        end)
      end

      assert_raise Alchemsh.Error, ~r/pmap task failed/, fn ->
        Store.pmap(
          [1],
          fn _ -> Process.sleep(200) end,
          timeout: 30
        )
      end
    end
  end

  describe "retry/2 and retry/3" do
    test "retries {:error, _} tuples and succeeds on later attempt" do
      counter = :counters.new(1, [])

      result =
        Store.retry(4, [backoff: 1], fn ->
          :counters.add(counter, 1, 1)

          case :counters.get(counter, 1) do
            n when n < 3 -> {:error, {:attempt, n}}
            n -> {:ok, n}
          end
        end)

      assert result == {:ok, 3}
      assert :counters.get(counter, 1) == 3

      exhausted =
        Store.retry(2, [backoff: 1], fn ->
          {:error, :still_failing}
        end)

      assert exhausted == {:error, :still_failing}
    end

    test "retries raised exceptions and re-raises when attempts are exhausted" do
      counter = :counters.new(1, [])

      result =
        Store.retry(3, [backoff: 1, factor: 2, jitter: true], fn ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) < 3 do
            raise "transient failure"
          else
            :recovered
          end
        end)

      assert result == :recovered
      assert :counters.get(counter, 1) == 3

      assert_raise RuntimeError, "permanent failure", fn ->
        Store.retry(2, [backoff: 1], fn ->
          raise "permanent failure"
        end)
      end
    end

    test "retries non-zero %Alchemsh.Result{} and stops on status 0 or final attempt" do
      counter = :counters.new(1, [])

      ok_res =
        Store.retry(3, [backoff: 1], fn ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) < 2 do
            %Result{status: 1, out: "retry me\n"}
          else
            %Result{status: 0, out: "done\n"}
          end
        end)

      assert ok_res == %Result{status: 0, out: "done\n"}
      assert :counters.get(counter, 1) == 2

      fail_res =
        Store.retry(2, [backoff: 1], fn ->
          %Result{status: 2, out: "failed\n"}
        end)

      assert fail_res == %Result{status: 2, out: "failed\n"}
    end
  end

  describe "lib_dir/1 and reload/1" do
    setup do
      id = System.unique_integer([:positive])
      tmp_lib = Path.join(System.tmp_dir!(), "alchemsh-store-reload-#{id}")
      File.mkdir_p!(tmp_lib)

      mod_name = String.to_atom("Elixir.AlchemshStoreHotReloadTest#{id}")

      on_exit(fn ->
        :code.purge(mod_name)
        :code.delete(mod_name)
        File.rm_rf(tmp_lib)
      end)

      {:ok, tmp_lib: tmp_lib, mod_name: mod_name, id: id}
    end

    test "resolves lib_dir from context XDG_CONFIG_HOME" do
      ctx = Context.put_env(Context.new(), "XDG_CONFIG_HOME", "/tmp/custom-xdg")
      assert Store.lib_dir(ctx) == "/tmp/custom-xdg/alchemsh/lib"
    end

    test "compiles a .ex file, hot-reloads after editing, and reports compile errors", %{
      tmp_lib: tmp_lib,
      mod_name: mod_name,
      id: id
    } do
      short_mod = "AlchemshStoreHotReloadTest#{id}"
      nested_dir = Path.join(tmp_lib, "tools")
      File.mkdir_p!(nested_dir)
      file = Path.join(nested_dir, "hot.ex")

      File.write!(file, """
      defmodule #{short_mod} do
        def greeting, do: "v1"
      end
      """)

      assert {:ok, [^mod_name]} = Store.reload(dir: tmp_lib)
      assert apply(mod_name, :greeting, []) == "v1"

      # Edit the file and reload again; BEAM hot-swaps with zero conflict warnings.
      File.write!(file, """
      defmodule #{short_mod} do
        def greeting, do: "v2"
      end
      """)

      assert {:ok, [^mod_name]} = Store.reload(dir: tmp_lib)
      assert apply(mod_name, :greeting, []) == "v2"

      # Broken file returns {:error, message}.
      bad_file = Path.join(tmp_lib, "broken.ex")
      File.write!(bad_file, "defmodule Broken#{id} do\n  def oops( do\nend\n")
      assert {:error, message} = Store.reload(dir: tmp_lib)
      assert is_binary(message) and message != ""
    end

    test "returns {:ok, []} for nonexistent directory" do
      missing = Path.join(System.tmp_dir!(), "alchemsh-no-such-lib-#{System.unique_integer([:positive])}")
      assert {:ok, []} = Store.reload(dir: missing)
    end
  end
end
