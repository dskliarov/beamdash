defmodule Beamdash.Bench.HTTPTest do
  use ExUnit.Case, async: true

  alias Beamdash.Bench.HTTP

  test "an https URL gets the peer verification options in any letter case" do
    assert [ssl: opts] = HTTP.ssl("https://api.example.com/x")
    assert opts[:verify] == :verify_peer

    assert [ssl: upper] = HTTP.ssl("HTTPS://api.example.com/x")
    assert upper[:verify] == :verify_peer

    assert [] == HTTP.ssl("http://api.example.com/x")
  end

  test "runs that start together keep the largest session limit" do
    limits = Enum.to_list(1..40)

    limits
    |> Task.async_stream(&HTTP.ensure_profile/1, max_concurrency: 40)
    |> Stream.run()

    # the limit only grows and is shared by the whole VM, so it is at least the largest asked for
    assert {:ok, [max_sessions: limit]} = :httpc.get_options([:max_sessions], :beamdash_bench)
    assert limit >= 40
  end
end
