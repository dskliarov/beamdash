defmodule Beamdash.DistTest do
  # This test checks src/beamdash_dist.erl, the distribution carrier `make run`
  # starts beamdash with. The test VM itself can't switch carriers (Erlang
  # reads -proto_dist only when distribution starts, and test_helper.exs has
  # started it already), so the "beamdash" side here is a separate peer VM
  # started with the flag, the same way `make run` starts the real thing.
  use ExUnit.Case, async: false

  @cookie ~c"beamdash_dist_test_cookie"

  setup do
    short = start_peer(%{name: :peer.random_name()})
    long = start_peer(%{name: :peer.random_name(), host: ~c"127.0.0.1", longnames: true})
    %{short: short, long: long}
  end

  test "with beamdash_dist, one long-named VM holds short- and long-named nodes at once", ctx do
    ebin = :beamdash_dist |> :code.which() |> Path.dirname() |> String.to_charlist()
    dialler = start_dialler(["-proto_dist", "beamdash", "-pa", ebin])

    for target <- [ctx.short, ctx.long] do
      assert :peer.call(dialler, :net_kernel, :hidden_connect_node, [target])
    end

    # Both stay connected, and calls go through to each of them.
    connected = :peer.call(dialler, :erlang, :nodes, [:hidden])
    assert ctx.short in connected
    assert ctx.long in connected

    for target <- [ctx.short, ctx.long] do
      assert :peer.call(dialler, :erpc, :call, [target, :erlang, :node, []]) == target
    end
  end

  test "without it, a long-named VM can't reach a short-named node at all", ctx do
    dialler = start_dialler([])

    assert :peer.call(dialler, :net_kernel, :hidden_connect_node, [ctx.long])
    refute :peer.call(dialler, :net_kernel, :hidden_connect_node, [ctx.short])
  end

  # A VM started without a node name, which then starts distribution itself as
  # beamdash_N@127.0.0.1 in long names mode, just like Beamdash.Target does.
  defp start_dialler(extra_args) do
    dialler = start_peer(%{args: Enum.map(extra_args, &to_charlist/1)}, :peer)
    name = :"beamdash_#{System.unique_integer([:positive])}@127.0.0.1"
    assert {:ok, _} = :peer.call(dialler, :net_kernel, :start, [name, %{name_domain: :longnames}])
    dialler
  end

  # :standard_io keeps every peer from connecting to the test VM, so the only
  # distribution links are the ones the test makes.
  defp start_peer(opts, return \\ :node) do
    args = [~c"-setcookie", @cookie | Map.get(opts, :args, [])]
    {:ok, peer, node} = :peer.start(Map.merge(opts, %{args: args, connection: :standard_io}))

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end)

    if return == :peer, do: peer, else: node
  end
end
