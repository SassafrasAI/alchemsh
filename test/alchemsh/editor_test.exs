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
end
