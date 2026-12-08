defmodule Beamdash.Bench.SQL do
  @moduledoc """
  A PostgreSQL query step. `Beamdash.Bench.run/2` opens one connection pool
  per URL for the run, sized to the concurrency, and closes it when the run
  ends. A query that fails, or a connection that cannot be made, counts as an
  error for the step. Queries are not wrapped in a transaction, so a write
  scenario writes for real: point it at a database you can load.

  Only the user, password, host, port, database and `sslmode` of the URL are
  read. `sslmode=disable` (the default) turns TLS off. Any other known mode
  turns TLS on and checks the server certificate and host name, which is
  stricter than libpq's `require`. Other modes are refused.
  """
  @behaviour Beamdash.Bench.Driver

  @impl true
  def run(%{pool: {:error, reason}}), do: {:error, reason}

  def run(%{pool: pool, query: query, params: params, timeout: timeout}) do
    case Postgrex.query(pool, query, params, timeout: timeout) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  end
end
