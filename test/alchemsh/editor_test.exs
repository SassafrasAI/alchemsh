defmodule Alchemsh.EditorTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Editor
  alias Alchemsh.Keys

  test "edits a line" do
    state =
      Editor.new()
      |> Editor.handle({:insert, "ab cd"})
      |> Editor.handle(:backspace)

    assert state.buffer == "ab c"
    assert state.cursor == 4

    state = Editor.handle(state, :kill_word)
    assert state.buffer == "ab"
  end

  test "walks history" do
    state =
      Editor.new(["one", "two"])
      |> Editor.handle(:up)

    assert state.buffer == "two"

    state = state |> Editor.handle(:up) |> Editor.handle(:down)
    assert state.buffer == "two"

    state = Editor.handle(state, :down)
    assert state.buffer == ""
    assert state.index == nil
  end

  test "decodes keys" do
    assert {:ok, :up, ""} = Keys.decode("\e[A")
    assert {:ok, {:insert, "a"}, ""} = Keys.decode("a")
    assert {[:up, {:insert, "z"}], ""} = Keys.decode_all("\e[Az")
    assert {[], "\e["} = Keys.decode_all("\e[")
  end

  test "completes the common prefix" do
    state = Editor.new() |> Editor.handle({:insert, "ec"})
    {state, _shown} = Editor.complete(state, ["echo", "echoes"])
    assert state.buffer == "echo"

    state = Editor.new() |> Editor.handle({:insert, "e"})
    {state, shown} = Editor.complete(state, ["echo", "exit"])
    assert state.buffer == "e"
    assert shown == ["echo", "exit"]
  end

  test "unknown escape sequences do not jam key decoding" do
    assert {[:ignore, {:insert, "x"}], ""} = Keys.decode_all("\e[Ix")
    assert {[:ignore, {:insert, "y"}], ""} = Keys.decode_all("\e[5~y")
    assert {[:word_left, :word_right], ""} = Keys.decode_all("\e[1;5D\e[1;5C")
    assert {[:word_left, :word_right, :kill_word_forward], ""} = Keys.decode_all("\eb\ef\ed")
    assert {[{:insert, "hello"}], ""} = Keys.decode_all("hello")
  end

  test "decodes multi-byte UTF-8 even when split across reads" do
    bytes = "é"
    <<b1::binary-size(1), b2::binary-size(1)>> = bytes
    assert {[], ^b1} = Keys.decode_all(b1)
    assert {[{:insert, "é"}], ""} = Keys.decode_all(b1 <> b2)
  end

  test "word navigation, transpose, and reverse history search" do
    state =
      Editor.new(["git status", "echo hello", "git diff"])
      |> Editor.handle({:insert, "one two three"})
      |> Editor.handle(:word_left)

    assert state.cursor == 8
    state = Editor.handle(state, :kill_word_forward)
    assert state.buffer == "one two "

    state =
      Editor.new(["git status", "echo hello", "git diff"])
      |> Editor.handle(:search)
      |> Editor.handle({:insert, "git"})

    assert state.buffer == "git diff"

    state = Editor.handle(state, :search)
    assert state.buffer == "git status"

    assert {:submit, "git status"} = Editor.handle(state, :enter)
  end

  test "completes Elixir dot functions and commands after pipes" do
    ctx = Alchemsh.Context.new()
    cands = Alchemsh.Complete.candidates("String.upca", 11, ctx)
    assert "String.upcase" in cands

    pipe_cands = Alchemsh.Complete.candidates("echo hi | gr", 12, ctx)
    assert Enum.any?(pipe_cands, &String.starts_with?(&1, "gr"))
  end

  test "autosuggests from history and accepts full or single word" do
    state =
      Editor.new(["git status", "git commit -m fix"])
      |> Editor.handle({:insert, "git c"})

    assert Editor.suggestion(state) == "ommit -m fix"

    word_accepted = Editor.handle(state, :word_right)
    assert word_accepted.buffer == "git commit"

    full_accepted = Editor.handle(state, :right)
    assert full_accepted.buffer == "git commit -m fix"
  end

  test "navigates up and down within multiline buffer before walking history" do
    state =
      Editor.new(["prev"])
      |> Editor.handle({:insert, "line1\nline2\nline3"})

    assert state.cursor == 17
    state = Editor.handle(state, :up)
    assert state.cursor == 11
    state = Editor.handle(state, :up)
    assert state.cursor == 5
    # Another :up on line 0 walks history
    state = Editor.handle(state, :up)
    assert state.buffer == "prev"
  end

  test "syntax highlighter classifies and preserves exact visible text" do
    ctx = Alchemsh.Context.new()
    {:shell, hl_sh} = Alchemsh.Highlight.highlight(~s/echo "hi" | tr a-z A-Z/, ctx)
    assert Regex.replace(~r/\e\[[0-9;]*m/, hl_sh, "") == ~s/echo "hi" | tr a-z A-Z/

    {:elixir, hl_ex} = Alchemsh.Highlight.highlight("Enum.map([1, 2], &(&1 + 1))", ctx)
    assert Regex.replace(~r/\e\[[0-9;]*m/, hl_ex, "") == "Enum.map([1, 2], &(&1 + 1))"
  end

  test "context-aware completion for git, mix, env vars, cd dirs, flags, and map keys" do
    ctx = Alchemsh.Context.new()
    ctx = %{ctx | binding: [user: %{name: "alice", role: :admin}]}

    assert "status" in Alchemsh.Complete.candidates("git st", 6, ctx)
    assert "main" in Alchemsh.Complete.candidates("git checkout ma", 15, ctx)
    assert "test" in Alchemsh.Complete.candidates("mix te", 6, ctx)
    assert "$PATH" in Alchemsh.Complete.candidates("echo $PA", 8, ctx)
    assert "${PATH}" in Alchemsh.Complete.candidates("echo ${PA", 9, ctx)
    assert "user.name" in Alchemsh.Complete.candidates("user.na", 7, ctx)

    # cd completes directories only (lib/ is a dir, mix.exs is a file)
    cd_cands = Alchemsh.Complete.candidates("cd ", 3, ctx)
    assert "lib/" in cd_cands
    refute "mix.exs" in cd_cands

    # Flag completion from --help
    ls_flags = Alchemsh.Complete.candidates("ls --al", 7, ctx)
    assert "--all" in ls_flags
  end
end
