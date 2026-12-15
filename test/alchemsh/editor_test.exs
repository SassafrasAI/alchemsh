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

    # Kitty CSI-u and xterm modifyOtherKeys sequences
    assert {[:clear, :home, :search, :kill_word], ""} =
             Keys.decode_all("\e[108;5u\e[97;5u\e[114;5u\e[119;5u")

    assert {[:clear, :word_left, :word_right, :newline], ""} =
             Keys.decode_all("\e[27;5;108~\e[98;3u\e[102;3u\e[13;2u")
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

    # `lines` after `|` should not be highlighted in red as an unknown command
    {:shell, hl_pipe} = Alchemsh.Highlight.highlight("ls | lines |> Enum.take(3)", ctx)
    refute hl_pipe =~ IO.ANSI.red()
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

    # Flag completion from --help (a fake CLI: BSD/macOS `ls` has no --help)
    bin_dir = Path.join(System.tmp_dir!(), "alchemsh-flags-#{System.unique_integer([:positive])}")
    File.mkdir_p!(bin_dir)
    fake = Path.join(bin_dir, "fakecli")
    File.write!(fake, """
    #!/bin/sh
    printf '  -a, --all       show all\\n      --almost-all  almost\\n'
    """)
    File.chmod!(fake, 0o755)
    # run it once: macOS scans a new executable on first launch, which can exceed
    # the 250ms --help deadline used by flag completion
    System.cmd(fake, ["--help"])
    # set PATH on this ctx only: Context.put_env/3 would also export it to the OS env
    path = [bin_dir | List.wrap(Alchemsh.Context.get_env(ctx, "PATH"))]
    flags_ctx = %{ctx | env: Map.put(ctx.env, "PATH", path)}
    ls_flags = Alchemsh.Complete.candidates("fakecli --al", 12, flags_ctx)
    assert "--all" in ls_flags
    File.rm_rf!(bin_dir)

    # kill PID completion
    kill_cands = Alchemsh.Complete.candidates("kill ", 5, ctx)
    assert Enum.any?(kill_cands, &Regex.match?(~r/^\d+$/, &1))
  end

  test "interactive tab completion menu cycles, accepts, and cancels" do
    state = Editor.new() |> Editor.handle({:insert, "e"})
    {state, shown} = Editor.complete(state, ["echo", "env", "exit"])
    assert shown == ["echo", "env", "exit"]
    assert state.menu != nil

    # Second tab selects first item
    state = Editor.handle(state, :tab)
    assert state.buffer == "echo"
    assert state.menu.index == 0

    # Next tab cycles to second item
    state = Editor.handle(state, :tab)
    assert state.buffer == "env"
    assert state.menu.index == 1

    # Shift-tab cycles back
    state = Editor.handle(state, :shift_tab)
    assert state.buffer == "echo"

    # Escape cancels and restores original
    canceled = Editor.handle(state, :escape)
    assert canceled.buffer == "e"
    assert canceled.menu == nil

    # Enter accepts without immediately submitting the line
    accepted = Editor.handle(state, :enter)
    assert accepted.buffer == "echo"
    assert accepted.menu == nil
  end

  test "vi editing mode navigation and operators" do
    state =
      Editor.new([], vi_mode: true)
      |> Editor.handle({:insert, "hello world"})
      |> Editor.handle(:escape)

    assert state.mode == :normal
    state = Editor.handle(state, {:insert, "0"})
    assert state.cursor == 0

    # dw deletes first word
    state = state |> Editor.handle({:insert, "d"}) |> Editor.handle({:insert, "w"})
    assert state.buffer == " world"

    # dd clears whole line
    state = state |> Editor.handle({:insert, "d"}) |> Editor.handle({:insert, "d"})
    assert state.buffer == ""

    # i returns to insert mode
    state = state |> Editor.handle({:insert, "i"}) |> Editor.handle({:insert, "ok"})
    assert state.mode == :insert
    assert {:submit, "ok"} = Editor.handle(state, :enter)
  end

  test "prompt strips ANSI and splits multi-line starship output accurately" do
    sample = "\n\e[1;36malchemsh\e[0m \e[3;36mmain\e[0m \e[1;36m>\e[0m "
    {header, prompt} = Alchemsh.Prompt.split_starship_output(sample)
    assert header == ""
    assert Alchemsh.Prompt.strip_ansi(prompt) == "alchemsh main > "
    assert Alchemsh.Prompt.visible_width(prompt) == 16

    two_line = "\e[1;34m~/proj\e[0m (main)\n\e[1;32m>\e[0m "
    {h2, p2} = Alchemsh.Prompt.split_starship_output(two_line)
    assert Alchemsh.Prompt.strip_ansi(h2) == "~/proj (main)"
    assert Alchemsh.Prompt.visible_width(p2) == 2
  end

  test "fuzzy history picker ranks subsequence matches, toggles cwd filter, and supports Alt-C dir picker" do
    assert Editor.fuzzy_score("git status", "gst") > 0
    assert Editor.fuzzy_score("mix escript.build", "mix build") > 0
    assert Editor.fuzzy_score("echo hi", "zzz") == nil

    meta = [
      %{"cmd" => "git status", "cwd" => "/proj/a"},
      %{"cmd" => "mix test", "cwd" => "/proj/b"},
      %{"cmd" => "git diff", "cwd" => "/proj/b"}
    ]

    state =
      Editor.new(["git status", "mix test", "git diff"], history_meta: meta, cwd: "/proj/b")
      |> Editor.handle(:search)
      |> Editor.handle({:insert, "git"})

    assert state.search.matches == ["git diff", "git status"]

    # Toggle cwd-only filter (Ctrl-O)
    filtered = Editor.handle(state, :toggle_filter)
    assert filtered.search.cwd_only == true
    assert filtered.search.matches == ["git diff"]

    # Alt-C directory picker
    dir_state =
      Editor.new()
      |> Editor.open_dir_picker(["/var/tank/projects/sassafras", "/var/tank/projects/open_source/alchemsh"])
      |> Editor.handle({:insert, "alch"})

    assert dir_state.search.matches == ["/var/tank/projects/open_source/alchemsh"]
    assert {:submit, "cd '/var/tank/projects/open_source/alchemsh'"} = Editor.handle(dir_state, :enter)
  end
end
