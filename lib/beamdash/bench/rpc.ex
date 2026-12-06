defmodule Beamdash.Bench.RPC do
  @moduledoc """
  Scenario driver for an Erlang RPC: `erpc:call(node, mod, fun, args)`
  over beamdash's connection to the node (`Beamdash.Target.rpc/5`).

  The call is ok when it returns a value, even one that means failure to
  the application. It is an error when the call raises, exits or times out.
  """

  @behaviour Beamdash.Bench.Driver

  alias Beamdash.Target

  @impl true
  def run(%{mod: mod, fun: fun, args: args, timeout: timeout} = step) do
    case Target.rpc(pick_node(step), mod, fun, args, timeout) do
      {:ok, _value} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The node a call goes to. A round robin step has `nodes` and a `rotor` (an
  atomics counter its workers share), so each call takes the next node in turn.
  """
  def pick_node(%{nodes: [_ | _] = nodes, rotor: rotor}),
    do: Enum.at(nodes, rem(:atomics.add_get(rotor, 1, 1) - 1, length(nodes)))

  def pick_node(%{node: node}), do: node
end
