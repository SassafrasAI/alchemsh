defmodule Alchemsh.HelpersTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.Helpers

  setup do
    orig = File.cwd!()
    tmp = Path.join(System.tmp_dir!(), "alchemsh-helpers-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "sub"))
    File.write!(Path.join(tmp, "small.txt"), "hi")
    File.write!(Path.join(tmp, "big.ex"), String.duplicate("a", 500))
    File.write!(Path.join(tmp, "sub/nested.ex"), String.duplicate("b", 1200))

    File.cd!(tmp)
    ctx = Context.new(cwd: tmp)
    Alchemsh.commit(ctx)

    on_exit(fn ->
      File.cd!(orig)
      File.rm_rf!(tmp)
    end)

    %{ctx: ctx, tmp: tmp}
  end

  test "stat/0 and stat/1 inspect files, globs, and path lists" do
    cwd_entries = Helpers.stat()
    names = Enum.map(cwd_entries, & &1.name)
    assert "small.txt" in names
    assert "big.ex" in names
    assert "sub" in names

    single = Helpers.stat("big.ex")
    assert single.name == "big.ex"
    assert single.type == :regular
    assert single.size == 500
    assert String.match?(single.mode, ~r/^[0-7]{4}$/)
    assert String.match?(single.mtime, ~r/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$/)

    ex_files = Helpers.stat("**/*.ex")
    assert Enum.map(ex_files, & &1.name) == ["big.ex", "sub/nested.ex"]

    from_list = Helpers.stat(["small.txt", "big.ex", "does-not-exist"])
    assert Enum.map(from_list, & &1.name) == ["small.txt", "big.ex"]
  end

  test "where/2,3, pick/2, pluck/2, top/2,3, bottom/2,3, and tally/1,2" do
    rows = [
      %{"user" => "root", "mem" => "2.5", "use" => "8%", "cmd" => "init"},
      %{"user" => "alice", "mem" => "10.0", "use" => "45%", "cmd" => "beam.smp"},
      %{"user" => "alice", "mem" => "1.2", "use" => "12%", "cmd" => "rg foo"}
    ]

    assert length(Helpers.where(rows, "user", "alice")) == 2
    assert length(Helpers.where(rows, :user, "alice")) == 2
    assert length(Helpers.where(rows, "cmd", ~r/beam/)) == 1
    assert length(Helpers.where(["a.ex", "b.txt", "c.ex"], ~r/\.ex$/)) == 2
    assert Helpers.where([1, 2, 3, 4], &(&1 > 2)) == [3, 4]

    assert Helpers.pick(rows, ["user", "cmd"]) == [
             %{"user" => "root", "cmd" => "init"},
             %{"user" => "alice", "cmd" => "beam.smp"},
             %{"user" => "alice", "cmd" => "rg foo"}
           ]

    assert Helpers.pick(%{"a" => 1, "b" => 2, "c" => 3}, ["a", "c"]) == %{"a" => 1, "c" => 3}
    assert Helpers.pluck(rows, "user") == ["root", "alice", "alice"]

    # Numeric string sorting: 10.0 > 2.5 > 1.2 (not lexicographic "2.5" > "10.0")
    assert Helpers.top(rows, 2, "mem") |> Helpers.pluck("cmd") == ["beam.smp", "init"]
    assert Helpers.bottom(rows, 2, "use") |> Helpers.pluck("use") == ["8%", "12%"]
    assert Helpers.top([3, 1, 9, 2], 2) == [9, 3]
    assert Helpers.bottom([3, 1, 9, 2], 2) == [1, 2]

    assert Helpers.tally(rows, "user") == [
             %{value: "alice", count: 2},
             %{value: "root", count: 1}
           ]

    assert Helpers.tally(["x", "y", "x"]) == [
             %{value: "x", count: 2},
             %{value: "y", count: 1}
           ]
  end

  test "show/1 prints formatted output, preserves value in v(), and marks last_shown", %{ctx: ctx} do
    output =
      capture_io(fn ->
        {:elixir, val, next_ctx} =
          Engine.eval("res = stat() |> where(:type, :regular) |> top(1, :size) |> show()", ctx)

        assert [%{name: "big.ex", size: 500}] = val
        assert next_ctx.last_shown == true
        assert next_ctx.last_value == val
        assert {:elixir, ["big.ex"], after_ctx} = Engine.eval("v() |> pluck(:name)", next_ctx)
        assert after_ctx.last_shown == false
      end)

    assert output =~ "big.ex"
    assert output =~ "500"
  end

  test "shell stat command still runs as shell while stat() runs Elixir", %{ctx: ctx} do
    assert {:shell, %Alchemsh.Result{status: 0}, _ctx} = Engine.eval("stat big.ex", ctx)
    assert {:elixir, %{name: "big.ex", size: 500}, _ctx} = Engine.eval("stat(\"big.ex\")", ctx)
  end
end
