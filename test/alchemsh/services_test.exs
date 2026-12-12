defmodule Alchemsh.ServicesTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Services

  setup do
    on_exit(fn -> Services.stop_all() end)
    :ok
  end

  defp tmp_dir(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp wait_until(timeout_ms \\ 2_000, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        Process.sleep(20)
        do_wait_until(fun, deadline)
      end
    end
  end

  describe "supervised shell services" do
    test "starts a service, captures logs, lists it, and stops it cleanly" do
      assert {:ok, _pid} = Services.start(:echo_srv, "echo line1; echo line2; sleep 5")
      assert {:error, :already_started} = Services.start(:echo_srv, "sleep 5")
      assert {:error, :already_started} = Services.start("echo_srv", "sleep 5")

      assert :ok ==
               wait_until(fn ->
                 out = Services.logs(:echo_srv)
                 is_binary(out) and String.contains?(out, "line1") and String.contains?(out, "line2")
               end)

      logs = Services.logs(:echo_srv)
      assert logs =~ "line1"
      assert logs =~ "line2"
      assert Services.logs(:echo_srv, tail: 1) == "line2"

      services = Services.list()
      assert [entry] = Enum.filter(services, &(&1.name == :echo_srv))
      assert entry.status == :running
      assert entry.restarts == 0
      assert is_integer(entry.os_pid)
      assert entry.command == "echo line1; echo line2; sleep 5"

      os_pid = entry.os_pid
      assert :ok = Services.stop(:echo_srv)
      assert {:error, :not_found} = Services.stop(:echo_srv)
      refute Enum.any?(Services.list(), &(&1.name == :echo_srv))

      # Confirm the OS process was terminated and did not leak.
      if kill = System.find_executable("kill") do
        assert :ok ==
                 wait_until(500, fn ->
                   match?({_, code} when code != 0, System.cmd(kill, ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true))
                 end)
      end
    end

    test "auto-restarts on failure up to max_restarts and restart/1 resets counter" do
      assert {:ok, _pid} =
               Services.start(:flaky, "echo boot; exit 1",
                 restart: :on_failure,
                 backoff_ms: 50,
                 max_restarts: 2
               )

      assert :ok ==
               wait_until(3_000, fn ->
                 case Enum.find(Services.list(), &(&1.name == :flaky)) do
                   %{restarts: r, status: :crashed} when r >= 2 -> true
                   _ -> false
                 end
               end)

      [entry] = Enum.filter(Services.list(), &(&1.name == :flaky))
      assert entry.restarts == 2
      assert entry.status == :crashed

      boot_lines =
        Services.logs(:flaky, tail: :all)
        |> String.split("\n", trim: true)
        |> Enum.count(&(&1 == "boot"))

      assert boot_lines >= 2

      # Manual restart resets the crash counter and triggers another cycle.
      assert :ok = Services.restart(:flaky)

      assert :ok ==
               wait_until(3_000, fn ->
                 case Enum.find(Services.list(), &(&1.name == :flaky)) do
                   %{restarts: 2, status: :crashed} ->
                     Services.logs(:flaky, tail: :all)
                     |> String.split("\n", trim: true)
                     |> Enum.count(&(&1 == "boot")) >= 5

                   _ ->
                     false
                 end
               end)
    end

    test "respects max_logs ring buffer limit" do
      cmd = "for i in 1 2 3 4 5 6; do echo msg-$i; done"
      assert {:ok, _pid} = Services.start(:bounded, cmd, restart: :never, max_logs: 3)

      assert :ok ==
               wait_until(fn ->
                 case Enum.find(Services.list(), &(&1.name == :bounded)) do
                   %{status: :stopped} -> true
                   _ -> false
                 end
               end)

      assert Services.logs(:bounded, tail: :all) == "msg-4\nmsg-5\nmsg-6"
    end
  end

  describe "file watchers" do
    test "on_change fires callback when a file is created and updated" do
      dir = tmp_dir("alchemsh_watch_cb")
      parent = self()
      glob = Path.join(dir, "*.txt")

      assert {:ok, _pid} =
               Services.on_change(
                 :w1,
                 glob,
                 fn files -> send(parent, {:changed, files}) end,
                 interval_ms: 50
               )

      assert [%{name: :w1, glob: ^glob, runs: 0, status: :watching}] = Services.watchers()

      file_path = Path.join(dir, "hello.txt")
      File.write!(file_path, "first")

      assert_receive {:changed, [^file_path]}, 2_000

      File.write!(file_path, "second version longer")
      assert_receive {:changed, [^file_path]}, 2_000

      assert [%{name: :w1, runs: runs}] = Services.watchers()
      assert runs >= 2

      assert :ok = Services.stop_watcher(:w1)
      assert {:error, :not_found} = Services.stop_watcher(:w1)
      assert Services.watchers() == []
    end

    test "on_change supports auto-named glob with shell command action and logs output" do
      dir = tmp_dir("alchemsh_watch_cmd")
      glob = Path.join(dir, "*.log")

      assert {:ok, _pid} = Services.on_change(glob, "echo rebuilt", interval_ms: 50)
      assert [%{name: ^glob, glob: ^glob, status: :watching}] = Services.watchers()

      File.write!(Path.join(dir, "app.log"), "data")

      assert :ok ==
               wait_until(2_000, fn ->
                 Services.logs(glob) == "rebuilt"
               end)

      assert [%{name: ^glob, runs: runs}] = Services.watchers()
      assert runs >= 1

      assert :ok = Services.stop_watcher(glob)
    end
  end
end
