defmodule Beamdash.Bench.Driver do
  @moduledoc """
  The behaviour a scenario step's driver implements.

  A step is a map with a `:driver` (a module implementing this behaviour),
  a `:label` shown in results, and whatever the driver needs. `run/1`
  performs one call and returns `:ok` when it succeeded, or
  `{:error, reason}` when it failed. Anything it raises or throws is
  counted as an error by `Beamdash.Bench`.

  Built in: `Beamdash.Bench.RPC`, `Beamdash.Bench.HTTP` and
  `Beamdash.Bench.SQL`. A plugin (say riak_core's) supplies more by declaring
  them with the `:bench_drivers` option of `Beamdash.Plugin`; the step's
  `:args` are the JSON object typed on the Bench page.
  """

  @callback run(step :: map()) :: :ok | {:error, term()}
end
