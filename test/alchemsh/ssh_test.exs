defmodule Alchemsh.SSHTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Context
  alias Alchemsh.Result
  alias Alchemsh.SSH

  defp tmp_dir(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "parse_args/1" do
    test "parses ssh flags, --no-config, --bundle, and target" do
      args = [
        "-p",
        "2222",
        "-i",
        "~/.ssh/id",
        "--no-config",
        "--bundle",
        "/tmp/out.tar.gz",
        "user@host"
      ]

      assert {:ok, parsed} = SSH.parse_args(args)
      assert parsed.target == "user@host"
      assert parsed.include_config == false
      assert parsed.bundle == "/tmp/out.tar.gz"
      assert parsed.ssh_flags == ["-p", "2222", "-i", "~/.ssh/id"]
      assert parsed.remote_args == []
      assert parsed.help == false
    end

    test "preserves standard ssh flags and --ssh-opt in order" do
      args = [
        "-l",
        "deploy",
        "-F",
        "/tmp/ssh_config",
        "-o",
        "StrictHostKeyChecking=no",
        "-J",
        "bastion",
        "-v",
        "-A",
        "-4",
        "-6",
        "--ssh-opt",
        "Compression=yes",
        "web01"
      ]

      assert {:ok, parsed} = SSH.parse_args(args)
      assert parsed.target == "web01"
      assert parsed.include_config == true
      assert parsed.bundle == nil

      assert parsed.ssh_flags == [
               "-l",
               "deploy",
               "-F",
               "/tmp/ssh_config",
               "-o",
               "StrictHostKeyChecking=no",
               "-J",
               "bastion",
               "-v",
               "-A",
               "-4",
               "-6",
               "-o",
               "Compression=yes"
             ]
    end

    test "returns errors for missing flag arguments and unknown flags" do
      assert {:error, _} = SSH.parse_args(["--bundle"])
      assert {:error, _} = SSH.parse_args(["-p"])
      assert {:error, _} = SSH.parse_args(["--unknown-flag", "host"])
    end
  end

  describe "bundle/3 and bundle_tag/2" do
    test "creates a valid tar.gz with core files and XDG config files" do
      base = tmp_dir("alchemsh_ssh_bundle")
      xdg_home = Path.join(base, "xdg")
      cfg_dir = Path.join(xdg_home, "alchemsh")
      plugins_dir = Path.join(cfg_dir, "plugins")
      File.mkdir_p!(plugins_dir)

      init_path = Path.join(cfg_dir, "init.exs")
      plugin_path = Path.join(plugins_dir, "hello.exs")
      File.write!(init_path, "Alchemsh.alias(\"ll\", \"ls -la\")\n")
      File.write!(plugin_path, "Alchemsh.abbr(\"gs\", \"git status\")\n")

      ctx =
        Context.new(
          cwd: base,
          env: Map.merge(Context.from_system(), %{"XDG_CONFIG_HOME" => xdg_home, "HOME" => base})
        )

      out_tar = Path.join(base, "bundle.tar.gz")
      assert {:ok, ^out_tar, tag} = SSH.bundle(out_tar, ctx)
      assert is_binary(tag)
      assert tag == SSH.bundle_tag(ctx)

      assert {:ok, entries} = :erl_tar.table(String.to_charlist(out_tar), [:compressed])
      names = Enum.map(entries, &List.to_string/1)

      assert "bin/alchemsh" in names
      assert "c_src/alchemsh_exec.c" in names
      assert "config/init.exs" in names
      assert "config/plugins/hello.exs" in names

      # Tag changes deterministically when config changes
      File.write!(init_path, "Alchemsh.alias(\"ll\", \"ls -lh\")\n")
      new_tag = SSH.bundle_tag(ctx)
      assert new_tag != tag

      # include_config: false omits config entries
      no_cfg_tar = Path.join(base, "no_cfg.tar.gz")
      assert {:ok, ^no_cfg_tar, _} = SSH.bundle(no_cfg_tar, ctx, include_config: false)
      assert {:ok, entries2} = :erl_tar.table(String.to_charlist(no_cfg_tar), [:compressed])
      names2 = Enum.map(entries2, &List.to_string/1)

      assert "bin/alchemsh" in names2
      assert "c_src/alchemsh_exec.c" in names2
      refute "config/init.exs" in names2
      refute "config/plugins/hello.exs" in names2
    end

    test "connect/2 handles --bundle flag" do
      base = tmp_dir("alchemsh_ssh_connect_bundle")
      ctx = Context.new(cwd: base, env: Map.put(Context.from_system(), "HOME", base))
      out_tar = Path.join(base, "out.tar.gz")

      assert {:ok, %Result{status: 0, out: out}, _ctx} =
               SSH.connect(["--no-config", "--bundle", out_tar], ctx)

      assert out =~ "wrote bundle #{out_tar}"
      assert File.regular?(out_tar)
    end
  end

  describe "control_args/1" do
    test "builds ControlMaster flags and creates cache dir with mode 0700" do
      base = tmp_dir("alchemsh_ssh_cm")
      cache_dir = Path.join([base, ".cache", "alchemsh", "ssh"])
      ctx = Context.new(cwd: base, env: Map.put(Context.from_system(), "HOME", base))

      args = SSH.control_args(ctx: ctx)

      assert args == [
               "-o",
               "ControlMaster=auto",
               "-o",
               "ControlPersist=60",
               "-o",
               "ControlPath=#{Path.join(cache_dir, "cm-%C")}",
               "-o",
               "BatchMode=yes"
             ]

      assert File.dir?(cache_dir)
      {:ok, stat} = File.stat(cache_dir)
      assert Bitwise.band(stat.mode, 0o777) == 0o700
    end

    test "respects multiplex: false" do
      base = tmp_dir("alchemsh_ssh_nomux")
      cache_dir = Path.join(base, "should_not_exist")

      assert SSH.control_args(multiplex: false, cache_dir: cache_dir) == []
      refute File.exists?(cache_dir)
    end
  end

  describe "run/3, stream/3, and map/3" do
    test "executes commands, streams lines, and maps across hosts in parallel" do
      base = tmp_dir("alchemsh_ssh_fake")
      fake_ssh = Path.join(base, "fake_ssh")

      File.write!(fake_ssh, """
      #!/bin/sh
      # Print the last two args: host and command
      host=""
      cmd=""
      for arg in "$@"; do
        host="$cmd"
        cmd="$arg"
      done
      printf "%s:%s\\nline2\\n" "$host" "$cmd"
      """)

      File.chmod!(fake_ssh, 0o755)
      cache_dir = Path.join(base, "cm")

      res = SSH.run("node1", "uptime", ssh: fake_ssh, cache_dir: cache_dir)
      assert %Result{status: 0, out: "node1:uptime\nline2\n"} = res
      assert hd(res.argv) == "ssh"

      lines =
        SSH.stream("node2", "date", ssh: fake_ssh, cache_dir: cache_dir)
        |> Enum.take(2)

      assert lines == ["node2:date", "line2"]

      results = SSH.map(["a", "b", "c"], "id", ssh: fake_ssh, cache_dir: cache_dir)

      assert results == [
               %{host: "a", status: 0, out: "a:id\nline2"},
               %{host: "b", status: 0, out: "b:id\nline2"},
               %{host: "c", status: 0, out: "c:id\nline2"}
             ]
    end
  end
end
