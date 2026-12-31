defmodule Beamdash.EpmdRoutesTest do
  use ExUnit.Case, async: false

  alias Beamdash.EpmdRoutes

  setup do
    on_exit(fn ->
      for node <- [:"app@app-1.local", :"app@app-2.local"], do: EpmdRoutes.delete(node)
    end)
  end

  test "a route is kept per node, so nodes sharing a short name don't redirect each other" do
    :ok = EpmdRoutes.put(:"app@app-1.local", {172, 22, 0, 16}, 40_001)
    :ok = EpmdRoutes.put(:"app@app-2.local", {172, 22, 0, 17}, 40_002)

    assert {:ok, {172, 22, 0, 16}, 40_001, 6} =
             :beamdash_epmd.address_please(~c"app", ~c"app-1.local", :inet)

    assert {:ok, {172, 22, 0, 17}, 40_002, 6} =
             :beamdash_epmd.address_please(~c"app", ~c"app-2.local", :inet)

    :ok = EpmdRoutes.delete(:"app@app-1.local")
    assert EpmdRoutes.get(:"app@app-1.local") == nil
    assert EpmdRoutes.get(:"app@app-2.local") == {{172, 22, 0, 17}, 40_002}
  end

  test "installing a route makes :beamdash_epmd the EPMD module, loaded" do
    :ok = EpmdRoutes.put(:"app@app-1.local", {127, 0, 0, 1}, 40_001)
    assert Application.get_env(:kernel, :epmd_module) == :beamdash_epmd
    assert function_exported?(:beamdash_epmd, :address_please, 3)
  end

  test "parse_names/2 finds the node's port among the names EPMD lists" do
    reply = <<4369::32, "name other at port 1111\nname app at port 2222\n">>
    assert {:ok, 2222} = EpmdRoutes.parse_names(reply, "app")

    assert {:error, {:epmd_discovery_failed, {:not_found, "gone"}}} =
             EpmdRoutes.parse_names(reply, "gone")
  end
end
