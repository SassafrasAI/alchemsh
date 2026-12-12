defmodule Alchemsh.DailyDriverTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Context
  alias Alchemsh.Editor
  alias Alchemsh.Engine
  alias Alchemsh.History
  alias Alchemsh.Keys
  alias Alchemsh.Prompt
  alias Alchemsh.Result

  setup do
    tmp = Path.join(System.tmp_dir!(), "alchemsh-dd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    ctx = Context.new(cwd: tmp) |> Context.put_env("HOME", tmp)
    Alchemsh.commit(ctx)

    on_exit(fn -> File.rm_rf!(tmp) end)
    %{ctx: ctx, tmp: tmp}
  end

  test "editor kill ring, yank, undo, last_arg cycling, and file picker" do
    # Kill ring + Ctrl-Y yank + Ctrl-_ undo
    state =
      Editor.new(["echo first_arg", "git diff README.md"])
      |> Editor.handle({:insert, "hello world"})
      |> Editor.handle(:kill_word)

    assert state.buffer == "hello"
    state = Editor.handle(state, :yank)
    assert state.buffer == "hello world"

    state = Editor.handle(state, :undo)
    assert state.buffer == "hello"

    # Alt-. cycles last arg backwards through history
    s2 =
      Editor.new(["echo first_arg", "git diff README.md"])
      |> Editor.handle({:insert, "cat "})
      |> Editor.handle(:last_arg)

    assert s2.buffer == "cat README.md"
    s2 = Editor.handle(s2, :last_arg)
    assert s2.buffer == "cat first_arg"

    # Ctrl-T file picker inserts selected file at cursor
    s3 =
      Editor.new()
      |> Editor.handle({:insert, "cat "})
      |> Editor.open_file_picker(["lib/alchemsh/editor.ex", "README.md"])
      |> Editor.handle({:insert, "read"})
      |> Editor.handle(:enter)

    assert s3.buffer == "cat README.md"
  end

  test "prefix history search, Fish wildcard globbing, and ok-only Ctrl-R filter" do
    # Prefix search on Up/Down
    state =
      Editor.new(["git status", "echo hi", "git diff"])
      |> Editor.handle({:insert, "git"})
      |> Editor.handle(:up)

    assert state.buffer == "git diff"
    state = Editor.handle(state, :up)
    assert state.buffer == "git status"
    state = Editor.handle(state, :down)
    assert state.buffer == "git diff"
    state = Editor.handle(state, :down)
    assert state.buffer == "git"

    # Fish 4.0 * globbing in Ctrl-R
    assert Editor.fuzzy_score("git log --oneline HEAD", "git*HEAD") != nil
    assert Editor.fuzzy_score("git status", "git*HEAD") == nil

    # Ctrl-S ok-status filter in Ctrl-R
    meta = [
      %{"cmd" => "deploy prod", "cwd" => "/app", "status" => 1},
      %{"cmd" => "deploy staging", "cwd" => "/app", "status" => 0}
    ]

    s =
      Editor.new(["deploy prod", "deploy staging"], history_meta: meta, cwd: "/app")
      |> Editor.handle(:search)
      |> Editor.handle({:insert, "deploy"})

    assert length(s.search.matches) == 2

    s = Editor.handle(s, :toggle_status_filter)
    assert s.search.status_ok_only == true
    assert s.search.matches == ["deploy staging"]
  end

  test "key normalization, Alchemsh.bind/2, and bind/unbind builtins", %{ctx: ctx} do
    assert Keys.normalize_spec("C-x C-e") == "ctrl-x ctrl-e"
    assert Keys.normalize_spec("M-.") == "alt-."
    assert {:ok, :last_arg, ""} = Keys.decode("\e.")
    assert {:ok, :edit_external, ""} = Keys.decode("\ee")
    assert {:ok, :edit_external, ""} = Keys.decode(<<24, 5>>)
    assert {:ok, :yank, ""} = Keys.decode(<<25>>)
    assert {:ok, :undo, ""} = Keys.decode(<<31>>)
    assert {:ok, :file_picker, ""} = Keys.decode(<<20>>)

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("bind alt-g git status", ctx)
    assert ctx.keybindings["alt-g"] == "git status"
    assert {:shell, %Result{status: 0, out: out}, ctx} = Engine.eval("bind", ctx)
    assert out =~ "bind alt-g git status"
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("unbind alt-g", ctx)
    refute Map.has_key?(ctx.keybindings, "alt-g")
  end

  test "OSC 7, OSC 133, OSC 0, and rprompt formatting", %{ctx: ctx} do
    assert Prompt.osc7("/tmp/my dir") =~ "\e]7;file://"
    assert Prompt.osc7("/tmp/my dir") =~ "/tmp/my%20dir\e\\"
    assert Prompt.osc133(:prompt_start) == "\e]133;A\e\\"
    assert Prompt.osc133(:input_start) == "\e]133;B\e\\"
    assert Prompt.osc133(:cmd_start) == "\e]133;C\e\\"
    assert Prompt.osc133_done(42) == "\e]133;D;42\e\\"
    assert Prompt.osc0("alchemsh: proj") == "\e]0;alchemsh: proj\a"

    rp = Prompt.rprompt(%{ctx | last_status: 2, last_duration_ms: 1500})
    assert rp =~ "exit 2"
    assert rp =~ "1.5s"
  end

  test "live cross-terminal History.sync/1 merges external appends", %{ctx: ctx} do
    ctx = History.append(ctx, "echo one", %{cwd: ctx.cwd, status: 0})
    ctx = %{ctx | history: ["echo one"], history_meta: [%{"cmd" => "echo one", "cwd" => ctx.cwd, "status" => 0}]}

    # Simulate another terminal appending to the same history.jsonl
    other = %{"ts" => System.os_time(:second), "cwd" => ctx.cwd, "cmd" => "echo two", "status" => 0, "ms" => 5}
    File.write!(History.path(ctx), (JSON.encode!(other) |> IO.iodata_to_binary()) <> "\n", [:append])

    synced = History.sync(ctx)
    assert "echo two" in synced.history
    assert List.last(synced.history) == "echo two"
  end

  test "process substitution <(cmd) runs and cleans up temp files", %{ctx: ctx} do
    assert {:shell, %Result{status: 0, out: "hello\n"}, _ctx} =
             Engine.eval("cat <(echo hello)", ctx)

    assert {:shell, %Result{status: 0, out: ""}, _ctx} =
             Engine.eval(~s/diff <(printf 'b\\na\\n' | sort) <(printf 'a\\nb\\n')/, ctx)

    # Double-quoted <(cmd) remains literal
    assert {:shell, %Result{status: 0, out: "<(echo hi)\n"}, _ctx} =
             Engine.eval(~s/echo "<(echo hi)"/, ctx)

    # Process dictionary cleaned up
    assert Process.get(:alchemsh_proc_sub_files) == nil
  end

  test "source-sh, set toggles, open/save helpers, and on_not_found hook", %{ctx: ctx, tmp: tmp} do
    script = Path.join(tmp, "env.sh")
    File.write!(script, "export DD_TEST_VAR=loaded_from_sh\n")

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("source-sh #{script}", ctx)
    assert Context.get_env(ctx, "DD_TEST_VAR") == "loaded_from_sh"

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("set transient_prompt on", ctx)
    assert ctx.config.transient_prompt == true
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("set external_completer fish", ctx)
    assert ctx.config.external_completer == :fish
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("set auto_venv on", ctx)
    assert ctx.config.auto_venv == true

    # Auto-format open/save via Engine.eval
    toml_path = Path.join(tmp, "cfg.toml")
    assert {:elixir, :ok, ctx} = Engine.eval(~s/save(%{"app" => %{"port" => 4000}}, "#{toml_path}")/, ctx)
    assert {:elixir, %{"app" => %{"port" => 4000}}, ctx} = Engine.eval(~s/open("#{toml_path}")/, ctx)

    # on_not_found hook fires on both bare unknown command and exit 127 shell command
    parent = self()
    ctx = %{ctx | hooks: Map.put(ctx.hooks, :not_found, [fn cmd, c -> send(parent, {:nf, cmd}); c end])}
    assert {:error, msg, _ctx} = Engine.eval("gti", ctx)
    assert msg =~ "did you mean"
    assert msg =~ "git"
    assert_received {:nf, "gti"}

    assert {:shell, %Result{status: 127}, _ctx} = Engine.eval("command definitely_not_a_real_cmd_xyz", ctx)
    assert_received {:nf, "definitely_not_a_real_cmd_xyz"}
  end
end
