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
  def run(%{node: node, mod: mod, fun: fun, args: args, timeout: timeout}) do
    case Target.rpc(node, mod, fun, args, timeout) do
      {:ok, _value} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
