defmodule Beamdash.Bench.HTTP do
  @moduledoc """
  Scenario driver for an HTTP(S) request, made with `:httpc`.

  The request is ok when the status is in `:expect` (an integer, or a
  range; 2xx by default). Redirects are not followed, so a 3xx counts as
  a failure unless it is expected. Transport errors, timeouts and
  unexpected statuses are errors. Response bodies are discarded, unless the step has
  a check: then a body without the check text fails that check, which is not an error.

  HTTPS is verified against the system's CA certificates.
  """

  @behaviour Beamdash.Bench.Driver

  @connect_timeout 5_000
  @profile :beamdash_bench

  @doc """
  Gives the scenario HTTP calls a profile of their own with room for
  `max_sessions` connections per host. Otherwise they share httpc's default
  pool (two sessions per host), and calls queue for connections rather than
  reaching the server. `Beamdash.Bench.run/2` calls this.
  """
  def ensure_profile(max_sessions) do
    case :inets.start(:httpc, profile: @profile) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    # The profile is shared by every run, so the limit only grows: a run must not lower
    # the limit another run is using. The read and the write take a global lock, so two
    # runs starting together cannot each read the old limit and the smaller write land last.
    :global.trans(
      {{__MODULE__, :profile}, self()},
      fn ->
        {:ok, [max_sessions: current]} = :httpc.get_options([:max_sessions], @profile)
        limit = max(current, max_sessions)
        :httpc.set_options([max_sessions: limit, max_keep_alive_length: limit], @profile)
      end,
      [node()],
      :infinity
    )
  end

  # The scheme and host must be literal: a placeholder there is refused when the step is built.
  @impl true
  def run(%{url: url} = step) do
    if URI.parse(url).scheme in ["http", "https"],
      do: send_request(step),
      else: {:error, :not_http_url}
  end

  defp send_request(%{method: method, url: url, headers: headers, body: body} = step) do
    headers = Enum.map(headers, fn {k, v} -> {charlist(k), charlist(v)} end)
    request = request(url, headers, body, step)

    options = [
      timeout: step.timeout,
      connect_timeout: min(step.timeout, @connect_timeout),
      autoredirect: false
    ]

    case :httpc.request(method, request, options ++ ssl(url), [body_format: :binary], @profile) do
      {:ok, {{_, status, _}, _, body}} ->
        cond do
          not expected?(status, step.expect) -> {:error, {:status, status}}
          is_binary(Map.get(step, :check)) -> {:check, String.contains?(body, step.check)}
          true -> :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # httpc wants the 4-tuple (with a content type) for methods that send a
  # body, and rejects one for the rest. Bench.http/3 checks that already.
  defp request(url, headers, nil, %{method: method}) when method in [:post, :put, :patch],
    do: {charlist(url), headers, ~c"application/octet-stream", ""}

  defp request(url, headers, nil, _step), do: {charlist(url), headers}

  defp request(url, headers, body, step),
    do: {charlist(url), headers, charlist(step.content_type), body}

  defp expected?(status, expect) when is_integer(expect), do: status == expect
  defp expected?(status, %Range{} = range), do: Enum.member?(range, status)

  @doc false
  def ssl(url), do: ssl_options(URI.parse(url).scheme)

  defp ssl_options("https") do
    [
      ssl: [
        verify: :verify_peer,
        depth: 5,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]
  end

  defp ssl_options(_scheme), do: []

  defp charlist(value), do: value |> to_string() |> String.to_charlist()
end
