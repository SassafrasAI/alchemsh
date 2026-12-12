defmodule Alchemsh.ClusterTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Cluster

  test "name_type_for/1 distinguishes shortnames and longnames" do
    assert Cluster.name_type_for(:app@box) == :shortnames
    assert Cluster.name_type_for("app@alembic") == :shortnames
    assert Cluster.name_type_for("app.v1@box") == :shortnames
    assert Cluster.name_type_for(:"app@127.0.0.1") == :longnames
    assert Cluster.name_type_for("app@host.local") == :longnames
    assert Cluster.name_type_for(:"app@prod.internal") == :longnames
  end

  test "nodes/0 includes node()" do
    assert node() in Cluster.nodes()
  end

  test "rpc/4 executes on the local node and converts badrpc to error tuples" do
    assert Cluster.rpc(node(), Enum, :sum, [[1, 2, 3]]) == {:ok, 6}

    assert {:error, _reason} =
             Cluster.rpc(:"unreachable_alchemsh_test@127.0.0.1", Enum, :sum, [[1]])
  end

  test "remote_eval/2 evaluates Elixir code on the target node" do
    assert Cluster.remote_eval(node(), "21 * 2") == {:ok, 42}
    assert {:error, _reason} = Cluster.remote_eval(node(), "raise \"boom\"")
  end

  test "multicall/4 returns table-ready entries for each target node" do
    assert Cluster.multicall(Kernel, :+, [10, 5], nodes: [node()]) == [
             %{node: node(), ok: true, result: 15}
           ]
  end

  test "node_info/1 returns runtime metrics for the local node" do
    info = Cluster.node_info(node())

    assert %{
             node: info_node,
             memory_mb: memory_mb,
             processes: processes,
             schedulers: schedulers,
             run_queue: run_queue,
             uptime_s: uptime_s,
             otp: otp
           } = info

    assert info_node == node()
    assert is_float(memory_mb) and memory_mb > 0
    assert is_integer(processes) and processes > 0
    assert is_integer(schedulers) and schedulers > 0
    assert is_integer(run_queue) and run_queue >= 0
    assert uptime_s >= 0
    assert byte_size(otp) > 0
  end

  test "detach/1 returns error when not connected" do
    assert Cluster.detach(:"not_connected_alchemsh@127.0.0.1") == {:error, :not_connected}
  end
end
