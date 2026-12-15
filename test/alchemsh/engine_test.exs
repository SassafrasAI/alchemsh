defmodule Alchemsh.EngineTest do
  use ExUnit.Case

  alias Alchemsh.Classifier
  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.Result

  setup do
    cwd = File.cwd!()

    on_exit(fn ->
      File.cd!(cwd)
      System.delete_env("ALCHEMSH_TEST_FOO")
    end)

    {:ok, ctx: Context.new()}
  end

  test "elixir and shell share one session", %{ctx: ctx} do
    assert :elixir = Classifier.classify("1 + 2", ctx)
    assert :elixir = Classifier.classify("length([1, 2])", ctx)
    assert :shell = Classifier.classify("echo -n hi", ctx)
    assert {:continue, :elixir} = Classifier.classify("1 +", ctx)
    assert {:continue, :shell} = Classifier.classify(~s/echo "hi/, ctx)

    assert {:elixir, 3, ctx} = Engine.eval("1 + 2", ctx)
    assert {:elixir, 42, ctx} = Engine.eval("x = 40 + 2", ctx)
    assert {:elixir, 42, ctx} = Engine.eval("x", ctx)

    assert {:elixir, _, ctx} = Engine.eval("import Enum, only: [map: 2]", ctx)
    assert {:elixir, [2, 4], _ctx} = Engine.eval("map([1, 2], &(&1 * 2))", ctx)
  end

  test "runs programs, pipes, quotes, and logic", %{ctx: ctx} do
    assert {:shell, %Result{status: 0, out: "hi\n"}, ctx} = Engine.eval("echo hi", ctx)
    assert {:shell, %Result{out: "hello world\n"}, _} = Engine.eval(~s/echo "hello world"/, ctx)
    assert {:shell, %Result{out: "$HOME\n"}, _} = Engine.eval("echo '$HOME'", ctx)

    assert {:shell, %Result{status: 0, out: "HELLO\n"}, _} =
             Engine.eval("echo hello | tr a-z A-Z", ctx)

    assert {:shell, %Result{out: "a\nb\n"}, _} = Engine.eval("echo a && echo b", ctx)
    assert {:shell, %Result{status: 1}, ctx} = Engine.eval("false && echo no", ctx)
    assert ctx.last_status == 1
    assert {:shell, %Result{status: 0, out: "yes\n"}, _} = Engine.eval("false || echo yes", ctx)
    assert {:shell, %Result{out: "hi\n"}, _} = Engine.eval("echo hi # comment", ctx)
  end

  test "captures commands into elixir", %{ctx: ctx} do
    assert {:elixir, "hi", _ctx} = Engine.eval("$(echo hi)", ctx)
    assert {:elixir, "hi", _ctx} = Engine.eval("String.trim($(echo hi))", ctx)
    assert {:elixir, "hi", _ctx} = Engine.eval("echo hi |> String.trim()", ctx)
    assert {:elixir, "HI\n", _ctx} = Engine.eval("echo hi | String.upcase(input)", ctx)
    assert {:elixir, "HI", _ctx} = Engine.eval("echo hi | &String.trim/1 | &String.upcase/1", ctx)
    assert {:elixir, ["hi"], _ctx} = Engine.eval("echo hi | lines", ctx)
    assert {:elixir, "hi\n", _ctx} = Engine.eval("echo hi | input", ctx)
    assert {:elixir, ["hi"], _ctx} = Engine.eval("echo hi | lines |> Enum.take(1)", ctx)
    assert {:elixir, ["HI!"], _ctx} =
             Engine.eval("echo hi | lines |> Enum.map(fn s -> up = String.upcase(s); up <> \"!\" end)", ctx)
    assert {:elixir, "HI", ctx} = Engine.eval("greeting = echo hi |> String.trim() |> String.upcase()", ctx)
    assert {:elixir, "HI", _ctx} = Engine.eval("greeting", ctx)
  end

  test "environment, status, aliases, and redirects", %{ctx: ctx} do
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("ALCHEMSH_TEST_FOO=bar", ctx)
    assert Context.get_env(ctx, "ALCHEMSH_TEST_FOO") == "bar"
    assert {:shell, %Result{out: "bar\n"}, ctx} = Engine.eval("echo $ALCHEMSH_TEST_FOO", ctx)
    assert {:shell, %Result{out: "3\n"}, _} = Engine.eval("echo $?", %{ctx | last_status: 3})
    assert is_list(Context.get_env(ctx, "PATH"))

    dir = Path.join(System.tmp_dir!(), "alchemsh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "out.txt")
    assert {:shell, %Result{status: 0}, _} = Engine.eval("echo hi > #{file}", ctx)
    assert File.read!(file) == "hi\n"
    File.rm_rf!(dir)

    ctx = %{ctx | aliases: Map.put(ctx.aliases, "ll", {:cmd, "echo hello"})}
    assert {:shell, %Result{out: "hello there\n"}, _} = Engine.eval("ll there", ctx)

    ctx = %{
      ctx
      | aliases:
          Map.put(ctx.aliases, "hi", {:fun, fn %{args: args} -> Enum.join(args, ",") <> "\n" end})
    }

    assert {:shell, %Result{out: "a,b\n"}, _} = Engine.eval("hi a b", ctx)
  end

  test "changes directory and expands globs from that directory", %{ctx: ctx} do
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("cd /tmp", ctx)
    assert ctx.cwd == "/tmp"
    # the OS cwd is the physical path (/private/tmp on macOS); same directory either way
    assert File.stat!(File.cwd!()).inode == File.stat!("/tmp").inode

    dir = Path.join(System.tmp_dir!(), "alchemsh-glob-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "a.txt"), "1")
    File.write!(Path.join(dir, "b.txt"), "2")
    File.cd!(dir)
    ctx = %{ctx | cwd: dir}

    assert {:shell, %Result{status: 0, out: out}, ctx} = Engine.eval("echo *.txt", ctx)
    assert out =~ "a.txt"
    assert out =~ "b.txt"

    nested = Path.join(dir, "inbox")
    File.mkdir_p!(nested)
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval(nested, ctx)
    assert ctx.cwd == nested
    File.rm_rf!(dir)
  end

  test "replays bang history and sigils", %{ctx: ctx} do
    ctx = %{ctx | history: ["echo hi"]}
    assert {:shell, %Result{out: "hi\n"}, ctx} = Engine.eval("!!", ctx)
    assert List.last(ctx.history) == "echo hi"
    assert {:elixir, "hi", _} = Engine.eval("~o(echo hi)", ctx)
  end

  test "continues a multiline elixir block", %{ctx: ctx} do
    assert {:continue, :elixir, ctx} = Engine.eval("fn ->", ctx)
    assert {:elixir, 1, _} = Engine.eval("fn ->\n  1\nend.()", ctx)
  end

  test "classifies long flags, quoted keywords, operators, semicolons, and auto_cd", %{ctx: ctx} do
    assert :shell = Classifier.classify("ls --all", ctx)
    assert :shell = Classifier.classify("cat foo/bar", ctx)
    assert :shell = Classifier.classify("cat /etc/os-release", ctx)
    assert :shell = Classifier.classify("echo hi > out.txt", ctx)
    assert :shell = Classifier.classify(~s/echo "at the end"/, ctx)
    assert :shell = Classifier.classify(~s/echo "a |> b"/, ctx)
    assert :shell = Classifier.classify(~s/echo "do: 1"/, ctx)
    assert :shell = Classifier.classify("echo a; echo b", ctx)
    assert :elixir = Classifier.classify("a = 1; a + 2", ctx)

    assert {:shell, %Result{out: "at the end\n"}, _} = Engine.eval(~s/echo "at the end"/, ctx)
    assert {:shell, %Result{out: "a\nb\n"}, _} = Engine.eval("echo a; echo b", ctx)
    assert {:elixir, 3, _} = Engine.eval("a = 1; a + 2", ctx)

    # Direct exec fast path avoids /bin/sh for simple single commands
    assert {:shell, %Result{status: 0, out: "hi\n", argv: ["echo", "hi"]}, _} =
             Engine.eval("echo hi", ctx)
  end

  test "expands unquoted substitutions, elixir splices, and quoted assigns", %{ctx: ctx} do
    assert {:shell, %Result{out: "hi\n"}, ctx} = Engine.eval("echo $(echo hi)", ctx)
    assert {:shell, %Result{out: "3\n"}, ctx} = Engine.eval("echo \#{1 + 2}", ctx)
    assert {:shell, %Result{out: "a b\n"}, ctx} = Engine.eval(~s/echo @{["a", "b"]}/, ctx)
    assert {:shell, %Result{out: "foo#bar\n"}, ctx} = Engine.eval("echo foo#bar", ctx)

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval(~s/ALCHEMSH_TEST_FOO="hello world"/, ctx)
    assert Context.get_env(ctx, "ALCHEMSH_TEST_FOO") == "hello world"
  end

  test "function aliases can update the session like shell functions", %{ctx: ctx} do
    dir = Path.join(System.tmp_dir!(), "alchemsh-fnalias-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    setup = fn %{args: [value]} ->
      Alchemsh.put_env("ALCHEMSH_TEST_FOO", value)
      Alchemsh.cd(dir)
      Alchemsh.alias("defined_by_fn", "echo from-fn")
      nil
    end

    ctx = %{ctx | aliases: Map.put(ctx.aliases, "setup_env", {:fun, setup})}

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("setup_env bar", ctx)
    assert Context.get_env(ctx, "ALCHEMSH_TEST_FOO") == "bar"
    assert ctx.cwd == dir
    assert {:shell, %Result{out: "bar\n"}, ctx} = Engine.eval("echo $ALCHEMSH_TEST_FOO", ctx)
    assert {:shell, %Result{out: "from-fn\n"}, _} = Engine.eval("defined_by_fn", ctx)

    File.rm_rf!(dir)
  end

  test "function aliases that raise keep the session unchanged", %{ctx: ctx} do
    boom = fn _ ->
      Alchemsh.put_env("ALCHEMSH_TEST_FOO", "half-done")
      raise "boom"
    end

    ctx = %{ctx | aliases: Map.put(ctx.aliases, "boom", {:fun, boom})}
    assert {:error, "boom", ctx} = Engine.eval("boom", ctx)
    refute Context.get_env(ctx, "ALCHEMSH_TEST_FOO") == "half-done"
  end

  test "keeps the logical cwd through a symlinked directory across commands", %{ctx: ctx} do
    root = Path.join(System.tmp_dir!(), "alchemsh-logical-#{System.unique_integer([:positive])}")
    real = Path.join(root, "real")
    link = Path.join(root, "link")
    File.mkdir_p!(real)
    File.ln_s!(real, link)

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("cd #{link}", ctx)
    assert ctx.cwd == link
    # the next top-level command re-syncs with getcwd(); the logical path must survive
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("command true", ctx)
    assert ctx.cwd == link

    File.rm_rf!(root)
  end

  test "auto_cd works for .. and nested relative directories", %{ctx: ctx} do
    dir = Path.join(System.tmp_dir!(), "alchemsh-autocd-#{System.unique_integer([:positive])}")
    nested = Path.join([dir, "sub", "leaf"])
    File.mkdir_p!(nested)
    File.cd!(dir)
    ctx = %{ctx | cwd: dir}

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("sub/leaf", ctx)
    assert ctx.cwd == nested

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("..", ctx)
    assert ctx.cwd == Path.join(dir, "sub")

    File.rm_rf!(dir)
  end

  test "history escapes and unescapes multiline entries" do
    entry = "fn ->\n  1 + 2\nend"
    escaped = Alchemsh.History.escape(entry)
    refute String.contains?(escaped, "\n")
    assert Alchemsh.History.unescape(escaped) == entry
  end

  test "brace expansion, parameter defaults, here-strings, and globstar", %{ctx: ctx} do
    assert {:shell, %Result{out: "a.ex b.ex\n"}, ctx} = Engine.eval("echo {a,b}.ex", ctx)
    assert {:shell, %Result{out: "1 2 3 4\n"}, ctx} = Engine.eval("echo {1..4}", ctx)
    assert {:shell, %Result{out: "01 02 03\n"}, ctx} = Engine.eval("echo {01..03}", ctx)
    assert {:shell, %Result{out: "a b c\n"}, ctx} = Engine.eval("echo {a..c}", ctx)

    assert {:shell, %Result{out: "fallback\n"}, ctx} =
             Engine.eval("echo ${ALCHEMSH_UNSET_VAR:-fallback}", ctx)

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("ALCHEMSH_TEST_FOO=hello", ctx)
    assert {:shell, %Result{out: "5\n"}, ctx} = Engine.eval("echo ${#ALCHEMSH_TEST_FOO}", ctx)

    assert {:shell, %Result{out: "yes\n"}, ctx} =
             Engine.eval("echo ${ALCHEMSH_TEST_FOO:+yes}", ctx)

    assert {:shell, %Result{out: "HELLO\n"}, _ctx} =
             Engine.eval(~s/tr a-z A-Z <<< "hello"/, ctx)
  end

  test "lazy streaming pipe handles infinite producers with early take", %{ctx: ctx} do
    assert {:elixir, ["y", "y", "y"], _ctx} =
             Engine.eval("yes y | stream |> Enum.take(3)", ctx)
  end

  test "pushd, popd, dirs, abbr, and history designators", %{ctx: ctx} do
    start = ctx.cwd
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("pushd /tmp", ctx)
    assert ctx.cwd == "/tmp"
    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("popd", ctx)
    assert ctx.cwd == start

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("abbr eh echo hello", ctx)
    assert {:shell, %Result{out: "hello world\n"}, ctx} = Engine.eval("eh world", ctx)

    ctx = %{ctx | history: ["echo alpha beta"]}
    assert {:shell, %Result{out: "beta\n"}, ctx} = Engine.eval("echo !$", ctx)
    ctx = %{ctx | history: ["echo alpha beta"]}
    assert {:shell, %Result{out: "alpha beta\n"}, ctx} = Engine.eval("echo !*", ctx)
    ctx = %{ctx | history: ["echo foo"]}
    assert {:shell, %Result{out: "bar\n"}, _ctx} = Engine.eval("^foo^bar", ctx)
  end

  test "auto-imported Elixir helpers (v, from_json, to_json, table, lines)", %{ctx: ctx} do
    assert {:elixir, 42, ctx} = Engine.eval("40 + 2", ctx)
    assert {:elixir, 42, ctx} = Engine.eval("v()", ctx)
    assert {:elixir, %{"a" => 1}, ctx} = Engine.eval(~s/from_json("{\\"a\\":1}")/, ctx)
    assert {:elixir, ["a", "b"], ctx} = Engine.eval(~s/lines("a\\nb\\n")/, ctx)

    assert {:elixir, tbl, _ctx} = Engine.eval(~s/table([%{name: "x", n: 1}])/, ctx)
    assert tbl =~ "name"
    assert tbl =~ "x"
  end

  test "structured history filtering and z frecency jump", %{ctx: ctx} do
    now = System.os_time(:second)

    ctx = %{
      ctx
      | history: ["echo one", "false", "echo two"],
        history_meta: [
          %{"ts" => now - 10, "cwd" => "/tmp", "cmd" => "echo one", "status" => 0, "ms" => 5},
          %{"ts" => now - 5, "cwd" => ctx.cwd, "cmd" => "false", "status" => 1, "ms" => 2},
          %{"ts" => now, "cwd" => ctx.cwd, "cmd" => "echo two", "status" => 0, "ms" => 4}
        ]
    }

    assert {:shell, %Result{out: out_failed}, ctx} = Engine.eval("history --failed", ctx)
    assert out_failed =~ "false"
    refute out_failed =~ "echo one"

    assert {:shell, %Result{out: out_cwd}, ctx} = Engine.eval("history --cwd", ctx)
    assert out_cwd =~ "echo two"
    refute out_cwd =~ "echo one"

    assert {:shell, %Result{status: 0}, ctx} = Engine.eval("z tmp", ctx)
    assert ctx.cwd == "/tmp"
  end

  test "loads XDG init.exs and plugins/*.exs", %{ctx: ctx} do
    dir = Path.join(System.tmp_dir!(), "alchemsh-cfg-#{System.unique_integer([:positive])}")
    alchemsh_cfg = Path.join(dir, "alchemsh")
    plugins_dir = Path.join(alchemsh_cfg, "plugins")
    File.mkdir_p!(plugins_dir)

    File.write!(Path.join(alchemsh_cfg, "init.exs"), ~s/Alchemsh.abbr("gs", "git status")\n/)
    File.write!(Path.join(plugins_dir, "01_hi.exs"), ~s/Alchemsh.alias("hello_plug", "echo ok")\n/)

    ctx = Context.put_env(ctx, "XDG_CONFIG_HOME", dir)
    ctx = Alchemsh.REPL.load_rc(ctx)

    assert ctx.abbrevs["gs"] == "git status"
    assert {:shell, %Result{out: "ok\n"}, _ctx} = Engine.eval("hello_plug", ctx)

    System.delete_env("XDG_CONFIG_HOME")
    File.rm_rf!(dir)
  end

  test "supports unquoted, quoted, and tab-stripped heredocs", %{ctx: ctx} do
    assert {:continue, :shell, ctx} = Engine.eval("cat <<EOF", ctx)

    ctx = Context.put_env(ctx, "ALCHEMSH_TEST_FOO", "world")

    assert {:shell, %Result{status: 0, out: "hello world\n"}, ctx} =
             Engine.eval("cat <<EOF\nhello $ALCHEMSH_TEST_FOO\nEOF", ctx)

    assert {:shell, %Result{status: 0, out: "hello $ALCHEMSH_TEST_FOO\n"}, ctx} =
             Engine.eval("cat <<'EOF'\nhello $ALCHEMSH_TEST_FOO\nEOF", ctx)

    assert {:shell, %Result{status: 0, out: "indented\n"}, _ctx} =
             Engine.eval("cat <<-EOF\n\tindented\n\tEOF", ctx)
  end
end
