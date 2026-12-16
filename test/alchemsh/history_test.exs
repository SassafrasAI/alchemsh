defmodule Alchemsh.HistoryTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.History

  setup do
    home = Path.join(System.tmp_dir!(), "alchemsh-hist-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)
    ctx = Context.new(cwd: home, env: %{"HOME" => home, "PATH" => ["/usr/bin", "/bin"]})
    {:ok, home: home, ctx: ctx}
  end

  defp with_histfile(ctx, value), do: %{ctx | env: Map.put(ctx.env, "ALCHEMSH_HISTFILE", value)}

  test "defaults to ~/.alchemsh_history.jsonl", %{home: home, ctx: ctx} do
    assert History.path(ctx) == Path.join(home, ".alchemsh_history.jsonl")
    assert History.path(with_histfile(ctx, "")) == Path.join(home, ".alchemsh_history.jsonl")
  end

  test "ALCHEMSH_HISTFILE overrides the path; ~ and relative paths resolve against HOME", %{
    home: home,
    ctx: ctx
  } do
    assert History.path(with_histfile(ctx, "/var/tmp/h.jsonl")) == "/var/tmp/h.jsonl"
    assert History.path(with_histfile(ctx, "~/sub/h.jsonl")) == Path.join(home, "sub/h.jsonl")
    assert History.path(with_histfile(ctx, "rel/h.jsonl")) == Path.join(home, "rel/h.jsonl")

    # relative to HOME, not the cwd: cd must not move the history file
    elsewhere = %{with_histfile(ctx, "rel/h.jsonl") | cwd: "/tmp"}
    assert History.path(elsewhere) == Path.join(home, "rel/h.jsonl")
  end

  test "recorded commands go to ALCHEMSH_HISTFILE, not the default file", %{home: home, ctx: ctx} do
    file = Path.join(home, "custom/history.jsonl")
    ctx = with_histfile(ctx, file)

    assert {:shell, _, _ctx} = Engine.eval("command true", ctx, save_history: true)

    assert [%{"cmd" => "command true"}] =
             file |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    refute File.exists?(Path.join(home, ".alchemsh_history.jsonl"))
  end

  test "a custom history file never falls back to the legacy file", %{home: home, ctx: ctx} do
    File.write!(Path.join(home, ".alchemsh_history"), "legacy entry\n")

    assert History.load(ctx).history == ["legacy entry"]
    assert History.load(with_histfile(ctx, Path.join(home, "fresh.jsonl"))).history == []
  end
end
