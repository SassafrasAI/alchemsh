defmodule Alchemsh.AutoEnvTest do
  use ExUnit.Case

  import ExUnit.CaptureIO

  alias Alchemsh.AutoEnv
  alias Alchemsh.Context

  @test_env_keys ~w(
    ALCHEMSH_AUTOENV_FOO
    ALCHEMSH_AUTOENV_BAZ
    ALCHEMSH_AUTOENV_EXISTING
    ALCHEMSH_AUTOENV_EXS
  )

  setup do
    id = System.unique_integer([:positive])
    tmp_root = Path.join(System.tmp_dir!(), "alchemsh-autoenv-#{id}")
    project_dir = Path.join(tmp_root, "project")
    nested_dir = Path.join(project_dir, "lib/deep")
    outside_dir = Path.join(tmp_root, "outside")
    xdg_dir = Path.join(tmp_root, "xdg")

    File.mkdir_p!(nested_dir)
    File.mkdir_p!(outside_dir)
    File.mkdir_p!(xdg_dir)

    on_exit(fn ->
      Enum.each(@test_env_keys, &System.delete_env/1)
      File.rm_rf!(tmp_root)
    end)

    base_env =
      Context.from_system()
      |> Map.put("HOME", tmp_root)
      |> Map.put("XDG_CONFIG_HOME", xdg_dir)
      |> Map.put("ALCHEMSH_AUTOENV_EXISTING", "original")

    ctx =
      Context.new(cwd: project_dir, env: base_env)
      |> Map.put(:aliases, %{"existing_alias" => {:cmd, "echo before"}})

    {:ok,
     ctx: ctx,
     tmp_root: tmp_root,
     project_dir: project_dir,
     nested_dir: nested_dir,
     outside_dir: outside_dir,
     xdg_dir: xdg_dir}
  end

  test "parse_dotenv/1 parses plain, exported, quoted values, comments, and blank lines" do
    content = """
    # Leading comment

    FOO=bar
    export BAZ="hello world"
    SINGLE='a b'
      # Indented comment
    WITH_INLINE=value # inline comment
    HASH_IN_URL=http://example.com#section
    ESCAPED="line1\\nline2\\t\\"ok\\""
    EMPTY=
    NOT_A_PAIR
    """

    assert AutoEnv.parse_dotenv(content) == [
             {"FOO", "bar"},
             {"BAZ", "hello world"},
             {"SINGLE", "a b"},
             {"WITH_INLINE", "value"},
             {"HASH_IN_URL", "http://example.com#section"},
             {"ESCAPED", "line1\nline2\t\"ok\""},
             {"EMPTY", ""}
           ]
  end

  test "untrusted .env and .alchemsh.exs are not loaded on sync", %{
    ctx: ctx,
    project_dir: project_dir
  } do
    File.write!(Path.join(project_dir, ".env"), "ALCHEMSH_AUTOENV_FOO=secret\n")

    File.write!(
      Path.join(project_dir, ".alchemsh.exs"),
      ~s[Alchemsh.put_env("ALCHEMSH_AUTOENV_EXS", "loaded")\nAlchemsh.alias("proj", "echo hi")\n]
    )

    {synced, stderr} =
      with_io(:stderr, fn ->
        AutoEnv.sync(ctx)
      end)

    assert stderr =~ "alchemsh: untrusted env in #{project_dir} (run 'trust' to allow)"
    assert Context.get_env(synced, "ALCHEMSH_AUTOENV_FOO") == nil
    assert Context.get_env(synced, "ALCHEMSH_AUTOENV_EXS") == nil
    assert Map.get(synced.aliases, "proj") == nil
    assert AutoEnv.active(synced) == nil

    {quiet_synced, quiet_stderr} =
      with_io(:stderr, fn ->
        AutoEnv.sync(ctx, quiet: true)
      end)

    assert quiet_stderr == ""
    assert Context.get_env(quiet_synced, "ALCHEMSH_AUTOENV_FOO") == nil
  end

  test "trust/2 loads .env vars and .alchemsh.exs vars/aliases and lists trusted dirs", %{
    ctx: ctx,
    project_dir: project_dir,
    nested_dir: nested_dir,
    outside_dir: outside_dir
  } do
    assert {:error, msg, _ctx} = AutoEnv.trust(outside_dir, ctx)
    assert msg =~ "no .env or .alchemsh.exs"

    File.write!(
      Path.join(project_dir, ".env"),
      """
      ALCHEMSH_AUTOENV_FOO=from_dotenv
      export ALCHEMSH_AUTOENV_BAZ="hello world"
      ALCHEMSH_AUTOENV_EXISTING=overridden
      """
    )

    File.write!(
      Path.join(project_dir, ".alchemsh.exs"),
      """
      Alchemsh.put_env("ALCHEMSH_AUTOENV_EXS", "from_exs")
      Alchemsh.alias("dev", "mix test")
      Alchemsh.alias("existing_alias", "echo during")
      """
    )

    assert {:ok, trust_msg, ctx} = AutoEnv.trust(project_dir, ctx)
    assert trust_msg =~ project_dir
    assert AutoEnv.list_trusted(ctx) == [project_dir]

    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == "from_dotenv"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_BAZ") == "hello world"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_EXISTING") == "overridden"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_EXS") == "from_exs"
    assert ctx.aliases["dev"] == {:cmd, "mix test"}
    assert ctx.aliases["existing_alias"] == {:cmd, "echo during"}

    autoenv = AutoEnv.active(ctx)
    assert autoenv.dir == project_dir
    assert is_binary(autoenv.env_sha)
    assert is_binary(autoenv.exs_sha)
    assert autoenv.saved_env["ALCHEMSH_AUTOENV_FOO"] == :unset
    assert autoenv.saved_env["ALCHEMSH_AUTOENV_EXISTING"] == {:ok, "original"}
    assert autoenv.saved_aliases["dev"] == :unset
    assert autoenv.saved_aliases["existing_alias"] == {:ok, {:cmd, "echo before"}}

    # Moving into a nested subdir keeps the same active autoenv as a no-op
    nested_ctx = AutoEnv.sync(%{ctx | cwd: nested_dir})
    assert AutoEnv.active(nested_ctx) == autoenv
    assert Context.get_env(nested_ctx, "ALCHEMSH_AUTOENV_FOO") == "from_dotenv"
  end

  test "leaving a trusted project directory restores and unsets env vars and aliases", %{
    ctx: ctx,
    project_dir: project_dir
  } do
    File.write!(
      Path.join(project_dir, ".env"),
      """
      ALCHEMSH_AUTOENV_FOO=temp_val
      ALCHEMSH_AUTOENV_EXISTING=changed
      """
    )

    File.write!(
      Path.join(project_dir, ".alchemsh.exs"),
      """
      Alchemsh.alias("proj_cmd", "echo project")
      Alchemsh.alias("existing_alias", "echo overridden")
      """
    )

    {:ok, _msg, ctx} = AutoEnv.trust(project_dir, ctx)
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == "temp_val"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_EXISTING") == "changed"
    assert ctx.aliases["proj_cmd"] == {:cmd, "echo project"}
    assert ctx.aliases["existing_alias"] == {:cmd, "echo overridden"}

    left = AutoEnv.sync(%{ctx | cwd: "/tmp"})
    assert AutoEnv.active(left) == nil
    assert Context.get_env(left, "ALCHEMSH_AUTOENV_FOO") == nil
    assert Context.get_env(left, "ALCHEMSH_AUTOENV_EXISTING") == "original"
    assert Map.get(left.aliases, "proj_cmd") == nil
    assert left.aliases["existing_alias"] == {:cmd, "echo before"}
  end

  test "editing .env after trusting invalidates SHA-256 hash until re-trusted", %{
    ctx: ctx,
    project_dir: project_dir,
    outside_dir: outside_dir
  } do
    env_path = Path.join(project_dir, ".env")
    File.write!(env_path, "ALCHEMSH_AUTOENV_FOO=v1\n")

    {:ok, _msg, ctx} = AutoEnv.trust(project_dir, ctx)
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == "v1"

    # Edit .env while still inside project_dir; sync must refuse to load v2 and restore old env
    File.write!(env_path, "ALCHEMSH_AUTOENV_FOO=v2\n")

    {ctx, stderr} =
      with_io(:stderr, fn ->
        AutoEnv.sync(ctx)
      end)

    assert stderr =~ "alchemsh: untrusted env in #{project_dir}"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == nil
    assert AutoEnv.active(ctx) == nil

    # Leaving and re-entering also refuses to load v2
    ctx = AutoEnv.sync(%{ctx | cwd: outside_dir})

    {ctx, stderr2} =
      with_io(:stderr, fn ->
        AutoEnv.sync(%{ctx | cwd: project_dir})
      end)

    assert stderr2 =~ "alchemsh: untrusted env in #{project_dir}"
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == nil

    # Re-trusting accepts the new hash and loads v2
    {:ok, _msg, ctx} = AutoEnv.trust(project_dir, ctx)
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == "v2"
  end

  test "untrust/2 removes directory from trust store and restores active env", %{
    ctx: ctx,
    project_dir: project_dir
  } do
    File.write!(
      Path.join(project_dir, ".env"),
      """
      ALCHEMSH_AUTOENV_FOO=active
      ALCHEMSH_AUTOENV_EXISTING=modified
      """
    )

    File.write!(
      Path.join(project_dir, ".alchemsh.exs"),
      ~s[Alchemsh.alias("proj_a", "echo a")\n]
    )

    {:ok, _msg, ctx} = AutoEnv.trust(project_dir, ctx)
    assert AutoEnv.list_trusted(ctx) == [project_dir]
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == "active"
    assert ctx.aliases["proj_a"] == {:cmd, "echo a"}

    assert {:ok, msg, ctx} = AutoEnv.untrust(project_dir, ctx)
    assert msg =~ project_dir
    assert AutoEnv.list_trusted(ctx) == []
    assert AutoEnv.active(ctx) == nil
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_FOO") == nil
    assert Context.get_env(ctx, "ALCHEMSH_AUTOENV_EXISTING") == "original"
    assert Map.get(ctx.aliases, "proj_a") == nil
  end
end
