defmodule Alchemsh.HelpTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Alchemsh.Complete
  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.Help
  alias Alchemsh.Result

  test "every shell builtin and every auto-imported helper has a help topic" do
    topics = MapSet.new(Help.topics())

    for builtin <- Alchemsh.Which.builtins() do
      assert MapSet.member?(topics, builtin), "missing help topic for builtin #{inspect(builtin)}"
    end

    helper_names =
      Alchemsh.Helpers.__info__(:functions)
      |> Enum.map(fn {name, _arity} -> Atom.to_string(name) end)
      |> Enum.uniq()

    for helper <- helper_names do
      assert MapSet.member?(topics, helper), "missing help topic for helper #{inspect(helper)}"
    end
  end

  test "help builtin shows overview, per-topic info, and typo suggestions" do
    ctx = Context.new()

    assert {:shell, %Result{status: 0, out: overview}, ctx} = Engine.eval("help", ctx)
    assert overview =~ "help <name>"
    assert overview =~ "memo"
    assert overview =~ "supervise"

    assert {:shell, %Result{status: 0, out: memo_help}, ctx} = Engine.eval("help memo", ctx)
    assert memo_help =~ "memo (auto-imported Elixir helper)"
    assert memo_help =~ "Usage: memo(key, fun) | memo(key, opts, fun)"
    assert memo_help =~ "ttl:"
    assert memo_help =~ "Examples:"
    assert memo_help =~ "See also:"

    # Strips trailing /arity or () if passed
    assert {:shell, %Result{status: 0, out: cols_help}, ctx} = Engine.eval("help cols/2", ctx)
    assert cols_help =~ "cols (auto-imported Elixir helper)"

    assert {:shell, %Result{status: 1, out: bad}, _ctx} = Engine.eval("help mmeo", ctx)
    assert bad =~ "unknown topic 'mmeo'"
    assert bad =~ "did you mean: memo?"
  end

  test "Elixir help(:memo) prints cleanly via show() and Tab completes help topics" do
    ctx = Context.new()

    output =
      capture_io(fn ->
        assert {:elixir, text, next_ctx} = Engine.eval("help(:memo)", ctx)
        assert text =~ "memo (auto-imported Elixir helper)"
        assert next_ctx.last_shown == true
      end)

    assert output =~ "memo (auto-imported Elixir helper)"

    cands = Complete.candidates("help me", 7, ctx)
    assert "memo" in cands

    cands2 = Complete.candidates("help sup", 8, ctx)
    assert "supervise" in cands2
  end
end
