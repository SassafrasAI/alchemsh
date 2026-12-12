defmodule Alchemsh.ForeignTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Builtins
  alias Alchemsh.Context
  alias Alchemsh.Foreign

  @test_env_keys ~w(
    ALCHEMSH_FOREIGN_A
    ALCHEMSH_FOREIGN_B
    ALCHEMSH_FOREIGN_EXISTING
    ALCHEMSH_FOREIGN_UNSET_ME
    ALCHEMSH_FOREIGN_MULTILINE
    ALCHEMSH_FOREIGN_ARG1
    ALCHEMSH_FOREIGN_ARG2
    ALCHEMSH_FOREIGN_ARGC
    ALCHEMSH_FOREIGN_EVAL_X
    ALCHEMSH_FOREIGN_EVAL_Y
    ALCHEMSH_FOREIGN_NOAPPLY
    ALCHEMSH_FOREIGN_CUSTOMPATH
    VIRTUAL_ENV
    PYTHONHOME
  )

  setup do
    orig_cwd = File.cwd!()
    orig_path = System.get_env("PATH")
    orig_virtual_env = System.get_env("VIRTUAL_ENV")
    orig_pythonhome = System.get_env("PYTHONHOME")

    id = System.unique_integer([:positive])
    tmp_root = Path.join(System.tmp_dir!(), "alchemsh-foreign-test-#{id}")
    work_dir = Path.join(tmp_root, "work")
    other_dir = Path.join(tmp_root, "other")
    home_dir = Path.join(tmp_root, "home")

    File.mkdir_p!(work_dir)
    File.mkdir_p!(other_dir)
    File.mkdir_p!(home_dir)

    on_exit(fn ->
      File.cd!(orig_cwd)
      Enum.each(@test_env_keys, &System.delete_env/1)
      if orig_path, do: System.put_env("PATH", orig_path)
      if orig_virtual_env, do: System.put_env("VIRTUAL_ENV", orig_virtual_env)
      if orig_pythonhome, do: System.put_env("PYTHONHOME", orig_pythonhome)
      Process.delete(:alchemsh_foreign_venv)
      Process.delete(:alchemsh_ctx)
      File.rm_rf!(tmp_root)
    end)

    base_env =
      Context.from_system()
      |> Map.put("HOME", home_dir)
      |> Map.put("ALCHEMSH_FOREIGN_EXISTING", "before")
      |> Map.put("ALCHEMSH_FOREIGN_UNSET_ME", "drop_me")
      |> Map.delete("VIRTUAL_ENV")
      |> Map.delete("PYTHONHOME")

    ctx = Context.new(cwd: work_dir, env: base_env)
    Alchemsh.commit(ctx)

    {:ok,
     ctx: ctx,
     tmp_root: tmp_root,
     work_dir: work_dir,
     other_dir: other_dir,
     home_dir: home_dir}
  end

  describe "source_sh/2" do
    test "exports new vars, modifies PATH and *PATH as lists, and unsets vars", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "env_setup.sh")

      File.write!(script_path, """
      echo "noisy stdout should not break capture"
      echo "noisy stderr should not break capture" >&2
      export ALCHEMSH_FOREIGN_A="hello world"
      export ALCHEMSH_FOREIGN_EXISTING="after"
      export ALCHEMSH_FOREIGN_CUSTOMPATH="/opt/one:/opt/two"
      export PATH="/custom/bin:$PATH"
      unset ALCHEMSH_FOREIGN_UNSET_ME
      """)

      assert {:ok, res} = Foreign.source_sh("env_setup.sh", ctx: ctx)

      assert "ALCHEMSH_FOREIGN_A" in res.added
      assert "ALCHEMSH_FOREIGN_CUSTOMPATH" in res.added
      assert "ALCHEMSH_FOREIGN_EXISTING" in res.changed
      assert "PATH" in res.changed
      assert "ALCHEMSH_FOREIGN_UNSET_ME" in res.removed

      refute "SHLVL" in res.added
      refute "BASH_VERSION" in res.added
      refute "_" in res.added
      refute "PWD" in res.changed

      next = res.ctx
      assert Context.get_env(next, "ALCHEMSH_FOREIGN_A") == "hello world"
      assert Context.get_env(next, "ALCHEMSH_FOREIGN_EXISTING") == "after"
      assert Context.get_env(next, "ALCHEMSH_FOREIGN_UNSET_ME") == nil
      assert Context.get_env(next, "ALCHEMSH_FOREIGN_CUSTOMPATH") == ["/opt/one", "/opt/two"]

      path_list = Context.get_env(next, "PATH")
      assert is_list(path_list)
      assert hd(path_list) == "/custom/bin"

      # Committed to Alchemsh.current/0 when apply: true (default)
      assert Context.get_env(Alchemsh.current(), "ALCHEMSH_FOREIGN_A") == "hello world"
    end

    test "preserves spaces, newlines, quotes, and equals signs in values", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "special.sh")

      File.write!(script_path, """
      export ALCHEMSH_FOREIGN_MULTILINE="line 1
      line 2 with spaces and 'quotes' and k=v"
      """)

      assert {:ok, res} = Foreign.source_sh(script_path, ctx: ctx)
      assert res.added == ["ALCHEMSH_FOREIGN_MULTILINE"]

      assert Context.get_env(res.ctx, "ALCHEMSH_FOREIGN_MULTILINE") ==
               "line 1\nline 2 with spaces and 'quotes' and k=v"
    end

    test "passes :args to sourced script under bash and /bin/sh", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "with_args.sh")

      File.write!(script_path, """
      export ALCHEMSH_FOREIGN_ARG1="$1"
      export ALCHEMSH_FOREIGN_ARG2="$2"
      export ALCHEMSH_FOREIGN_ARGC="$#"
      """)

      args = ["hello world", "it's ok"]

      assert {:ok, bash_res} = Foreign.source_sh(script_path, ctx: ctx, args: args)
      assert Context.get_env(bash_res.ctx, "ALCHEMSH_FOREIGN_ARG1") == "hello world"
      assert Context.get_env(bash_res.ctx, "ALCHEMSH_FOREIGN_ARG2") == "it's ok"
      assert Context.get_env(bash_res.ctx, "ALCHEMSH_FOREIGN_ARGC") == "2"

      assert {:ok, sh_res} =
               Foreign.source_sh(script_path, ctx: ctx, shell: "/bin/sh", args: args)

      assert Context.get_env(sh_res.ctx, "ALCHEMSH_FOREIGN_ARG1") == "hello world"
      assert Context.get_env(sh_res.ctx, "ALCHEMSH_FOREIGN_ARG2") == "it's ok"
      assert Context.get_env(sh_res.ctx, "ALCHEMSH_FOREIGN_ARGC") == "2"
    end

    test "resolves tilde paths and applies cwd changes when script runs cd", %{
      ctx: ctx,
      home_dir: home_dir,
      other_dir: other_dir
    } do
      script_path = Path.join(home_dir, "goto.sh")

      File.write!(script_path, """
      cd "#{other_dir}"
      export ALCHEMSH_FOREIGN_A="moved"
      """)

      assert {:ok, res} = Foreign.source_sh("~/goto.sh", ctx: ctx)
      assert res.ctx.cwd == Path.expand(other_dir)
      assert res.ctx.oldpwd == ctx.cwd
      assert Context.get_env(res.ctx, "ALCHEMSH_FOREIGN_A") == "moved"
    end

    test "apply: false computes diff and next ctx without mutating current session or OS env", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "dry.sh")
      File.write!(script_path, ~s[export ALCHEMSH_FOREIGN_NOAPPLY="dry_val"\n])

      assert {:ok, res} = Foreign.source_sh(script_path, ctx: ctx, apply: false)
      assert res.added == ["ALCHEMSH_FOREIGN_NOAPPLY"]
      assert Context.get_env(res.ctx, "ALCHEMSH_FOREIGN_NOAPPLY") == "dry_val"
      assert Context.get_env(Alchemsh.current(), "ALCHEMSH_FOREIGN_NOAPPLY") == nil
      assert System.get_env("ALCHEMSH_FOREIGN_NOAPPLY") == nil
    end

    test "does not leak internal variables when script enables set -a", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "allexport.sh")

      File.write!(script_path, """
      set -a
      ALCHEMSH_FOREIGN_A="auto_exported"
      """)

      assert {:ok, res} = Foreign.source_sh(script_path, ctx: ctx)
      assert res.added == ["ALCHEMSH_FOREIGN_A"]
      refute "__alchemsh_rc" in res.added
    end
  end

  describe "env_from/2" do
    test "captures export FOO=bar", %{ctx: ctx} do
      assert {:ok, res} = Foreign.env_from("export ALCHEMSH_FOREIGN_A=bar", ctx: ctx)
      assert res.added == ["ALCHEMSH_FOREIGN_A"]
      assert res.changed == []
      assert res.removed == []
      assert Context.get_env(res.ctx, "ALCHEMSH_FOREIGN_A") == "bar"
    end

    test "supports eval-style output via eval subshell and eval: true option", %{ctx: ctx} do
      assert {:ok, res1} =
               Foreign.env_from(~s[eval "$(echo 'export ALCHEMSH_FOREIGN_EVAL_X=1')"], ctx: ctx)

      assert res1.added == ["ALCHEMSH_FOREIGN_EVAL_X"]
      assert Context.get_env(res1.ctx, "ALCHEMSH_FOREIGN_EVAL_X") == "1"

      assert {:ok, res2} =
               Foreign.env_from(
                 ~s[echo "export ALCHEMSH_FOREIGN_EVAL_Y=42"],
                 ctx: res1.ctx,
                 eval: true
               )

      assert res2.added == ["ALCHEMSH_FOREIGN_EVAL_Y"]
      assert Context.get_env(res2.ctx, "ALCHEMSH_FOREIGN_EVAL_Y") == "42"
    end
  end

  describe "error handling" do
    test "source_sh returns error on missing file and directories", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      missing = Path.join(work_dir, "does_not_exist.sh")
      assert {:error, msg} = Foreign.source_sh(missing, ctx: ctx)
      assert msg =~ "file not found"
      assert msg =~ missing

      assert {:error, dir_msg} = Foreign.source_sh(work_dir, ctx: ctx)
      assert dir_msg =~ "directory"
    end

    test "returns error with exit status and stderr on non-zero exit", %{
      ctx: ctx,
      work_dir: work_dir
    } do
      script_path = Path.join(work_dir, "fail.sh")

      File.write!(script_path, """
      export ALCHEMSH_FOREIGN_A="should_not_apply"
      echo "something broke" >&2
      return 7 2>/dev/null || exit 7
      """)

      assert {:error, msg} = Foreign.source_sh(script_path, ctx: ctx)
      assert msg =~ "command exited with status 7"
      assert msg =~ "something broke"
      assert Context.get_env(Alchemsh.current(), "ALCHEMSH_FOREIGN_A") == nil

      assert {:error, env_err} =
               Foreign.env_from(~s[echo "bad cmd" >&2; exit 3], ctx: ctx)

      assert env_err =~ "command exited with status 3"
      assert env_err =~ "bad cmd"
    end

    test "returns error when configured shell does not exist", %{ctx: ctx} do
      assert {:error, msg} =
               Foreign.env_from("export ALCHEMSH_FOREIGN_A=1",
                 ctx: ctx,
                 shell: "/nonexistent/alchemsh_missing_shell"
               )

      assert msg =~ "shell not found"
    end
  end

  describe "virtualenv activation and chdir hook" do
    defp create_fake_venv!(project_dir, name, marker) do
      venv_dir = Path.join(project_dir, name)
      bin_dir = Path.join(venv_dir, "bin")
      File.mkdir_p!(bin_dir)
      File.write!(Path.join(bin_dir, marker), "# fake venv\n")
      {venv_dir, bin_dir}
    end

    test "activate_venv/2 and deactivate_venv/1 manage VIRTUAL_ENV, PATH, and PYTHONHOME", %{
      ctx: ctx,
      tmp_root: tmp_root
    } do
      proj_dir = Path.join(tmp_root, "py_app")
      {venv_dir, bin_dir} = create_fake_venv!(proj_dir, ".venv", "activate")

      ctx = Context.put_env(ctx, "PYTHONHOME", "/usr/local/python")
      orig_path = Context.path(ctx)

      assert {:ok, act} = Foreign.activate_venv(proj_dir, ctx: ctx)
      assert act.venv == venv_dir
      assert act.bin == bin_dir

      active_ctx = act.ctx
      assert Context.get_env(active_ctx, "VIRTUAL_ENV") == venv_dir
      assert Context.get_env(active_ctx, "PYTHONHOME") == nil
      assert Context.path(active_ctx) == [bin_dir | orig_path]

      assert {:ok, deact} = Foreign.deactivate_venv(ctx: active_ctx)
      assert deact.deactivated == venv_dir

      clean_ctx = deact.ctx
      assert Context.get_env(clean_ctx, "VIRTUAL_ENV") == nil
      assert Context.get_env(clean_ctx, "PYTHONHOME") == "/usr/local/python"
      assert Context.path(clean_ctx) == orig_path
    end

    test "activate_venv/2 supports venv dir with bin/python and errors when absent", %{
      ctx: ctx,
      tmp_root: tmp_root,
      other_dir: other_dir
    } do
      proj_dir = Path.join(tmp_root, "py_app_2")
      {venv_dir, bin_dir} = create_fake_venv!(proj_dir, "venv", "python")

      assert {:ok, act} = Foreign.activate_venv(proj_dir, ctx: ctx)
      assert act.venv == venv_dir
      assert hd(Context.path(act.ctx)) == bin_dir

      assert {:error, msg} = Foreign.activate_venv(other_dir, ctx: ctx)
      assert msg =~ "no virtualenv found"
    end

    test "venv_chdir_hook/2 activates on enter, persists in subdirs, switches, and deactivates on leave",
         %{ctx: ctx, tmp_root: tmp_root, other_dir: other_dir} do
      proj_a = Path.join(tmp_root, "proj_a")
      nested_a = Path.join(proj_a, "src/pkg")
      proj_b = Path.join(tmp_root, "proj_b")

      File.mkdir_p!(nested_a)
      File.mkdir_p!(proj_b)

      {venv_a, bin_a} = create_fake_venv!(proj_a, ".venv", "activate")
      {venv_b, bin_b} = create_fake_venv!(proj_b, "venv", "python")

      ctx =
        ctx
        |> Context.put_env("PYTHONHOME", "/opt/pyhome")
        |> Map.update!(:hooks, fn hooks ->
          Map.put(hooks, :chdir, [&Foreign.venv_chdir_hook/2])
        end)

      orig_path = Context.path(ctx)

      # Enter proj_a -> activates venv_a
      assert {:ok, %{status: 0}, ctx} = Builtins.dispatch("cd", [proj_a], ctx)
      assert Context.get_env(ctx, "VIRTUAL_ENV") == venv_a
      assert Context.get_env(ctx, "PYTHONHOME") == nil
      assert Context.path(ctx) == [bin_a | orig_path]

      # Descend into nested subdir -> stays on venv_a without duplicating PATH entry
      assert {:ok, %{status: 0}, ctx} = Builtins.dispatch("cd", [nested_a], ctx)
      assert Context.get_env(ctx, "VIRTUAL_ENV") == venv_a
      assert Context.path(ctx) == [bin_a | orig_path]

      # Move directly to proj_b -> deactivates venv_a and activates venv_b
      assert {:ok, %{status: 0}, ctx} = Builtins.dispatch("cd", [proj_b], ctx)
      assert Context.get_env(ctx, "VIRTUAL_ENV") == venv_b
      assert Context.path(ctx) == [bin_b | orig_path]
      refute bin_a in Context.path(ctx)

      # Leave to other_dir -> deactivates venv_b and restores PYTHONHOME and PATH
      assert {:ok, %{status: 0}, ctx} = Builtins.dispatch("cd", [other_dir], ctx)
      assert Context.get_env(ctx, "VIRTUAL_ENV") == nil
      assert Context.get_env(ctx, "PYTHONHOME") == "/opt/pyhome"
      assert Context.path(ctx) == orig_path
    end

    test "venv_chdir_hook/2 does not override manually or externally activated virtualenvs", %{
      ctx: ctx,
      tmp_root: tmp_root,
      other_dir: other_dir
    } do
      manual_proj = Path.join(tmp_root, "manual_proj")
      auto_proj = Path.join(tmp_root, "auto_proj")
      {manual_venv, manual_bin} = create_fake_venv!(manual_proj, ".venv", "activate")
      {_auto_venv, auto_bin} = create_fake_venv!(auto_proj, ".venv", "activate")

      # 1. Manually activated via activate_venv/2
      assert {:ok, %{ctx: ctx}} = Foreign.activate_venv(manual_proj, ctx: ctx)

      ctx_after_enter = Foreign.venv_chdir_hook(%{ctx | cwd: auto_proj}, manual_proj)
      assert Context.get_env(ctx_after_enter, "VIRTUAL_ENV") == manual_venv
      assert hd(Context.path(ctx_after_enter)) == manual_bin
      refute auto_bin in Context.path(ctx_after_enter)

      ctx_after_leave = Foreign.venv_chdir_hook(%{ctx_after_enter | cwd: other_dir}, auto_proj)
      assert Context.get_env(ctx_after_leave, "VIRTUAL_ENV") == manual_venv

      # Clean up manual venv
      assert {:ok, %{ctx: clean_ctx}} = Foreign.deactivate_venv(ctx: ctx_after_leave)
      assert Context.get_env(clean_ctx, "VIRTUAL_ENV") == nil

      # 2. Externally activated VIRTUAL_ENV (no process tracking state)
      ext_ctx = Context.put_env(clean_ctx, "VIRTUAL_ENV", "/external/custom/venv")
      ext_after = Foreign.venv_chdir_hook(%{ext_ctx | cwd: auto_proj}, other_dir)
      assert Context.get_env(ext_after, "VIRTUAL_ENV") == "/external/custom/venv"
      refute auto_bin in Context.path(ext_after)
    end
  end
end
